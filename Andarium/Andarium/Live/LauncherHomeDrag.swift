// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// What is over Home, of which only the front one takes a long press.
enum LauncherLayer {
    case home
    case folder
    case libraryFolder
    case search
}

extension LauncherPlace {
    var layer: LauncherLayer {
        switch self {
        case .home, .dock, .recent, .library: .home
        case .folder: .folder
        case .libraryFolder: .libraryFolder
        case .found: .search
        }
    }

    /// Whether what is dragged from here stays here too: only Home's own
    /// items move.
    var keeps: Bool {
        switch self {
        case .home, .folder, .dock: false
        case .recent, .library, .libraryFolder, .found: true
        }
    }
}

/// An item and where it is, as a finger lifted it.
struct LauncherLifted: Equatable {
    let id: LauncherItemID
    let place: LauncherPlace
}

/// An entry of an item's menu, which is VoiceOver's action on it too.
struct LauncherItemAction: Identifiable {
    let title: String
    let symbol: String
    var removes = false
    let perform: () -> Void
    var id: String { title }
}

/// The picture of an item that leaves with the finger.
enum LauncherItemPicture {
    /// An app's icon, drawn by itself.
    case drawn(() -> LauncherIconImage)
    /// As it is seen on Home, within these rounded corners: a tile over
    /// Home's background.
    case seen(corner: CGFloat)
}

/// What a long press finds of an app, a folder or a widget: the menu it opens
/// and the picture that leaves with the finger.
struct LauncherItemHandle {
    let item: LauncherLifted
    /// How far around its picture a finger still finds it, in points.
    let reach: UIEdgeInsets
    let picture: LauncherItemPicture
    /// Whether the edit mode's button on it takes it off Home.
    var removes = false
    let actions: () -> [LauncherItemAction]

    /// An icon's without a name, and with one below it.
    static let bare = UIEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
    static let named = UIEdgeInsets(top: 12, left: 22, bottom: 28, right: 22)
    /// A whole row's of a list, from its icon.
    static let row = UIEdgeInsets(top: 8, left: 20, bottom: 8, right: 2000)
}

/// Where an item's picture is, kept by a view behind it, which moves with it
/// through every scroll and animation (`LauncherHomeModel.marks`).
final class LauncherItemMark: UIView {
    var handle: LauncherItemHandle?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct LauncherItemMarking: UIViewRepresentable {
    let model: LauncherHomeModel
    let handle: LauncherItemHandle

    func makeUIView(context: Context) -> LauncherItemMark {
        let mark = LauncherItemMark()
        mark.handle = handle
        model.marks.add(mark)
        return mark
    }

    func updateUIView(_ mark: LauncherItemMark, context: Context) {
        mark.handle = handle
    }
}

extension View {
    /// Marks an item's picture, for Home's long press and its drags.
    func launcherMarked(_ handle: LauncherItemHandle, in model: LauncherHomeModel) -> some View {
        background { LauncherItemMarking(model: model, handle: handle).accessibilityHidden(true) }
    }

    /// An item's menu, as VoiceOver's actions on it.
    func launcherActions(_ handle: LauncherItemHandle) -> some View {
        accessibilityActions {
            ForEach(handle.actions()) { action in
                Button(action.title) { action.perform() }
            }
        }
    }
}

/// The long press on Home's items and their drags, over the whole home view:
/// the press opens an item's menu, and a finger that moves on takes the item
/// with it. Its place is empty meanwhile, and let go the icon glides into the
/// cell it lands in, as on iOS: there is one icon all the time. UIKit's drag
/// says where the finger is; the icon under it is drawn here, as UIKit's own
/// preview is see-through and fades as it lands.
final class LauncherHomeDrag: NSObject {
    private let model: LauncherHomeModel
    private unowned let view: LauncherHomeContainer
    private let haptics = InterfaceImpact { !HapticsLaunch.silences(in: ProcessInfo.processInfo.environment) }
    /// What the finger lifted last.
    private var lift: Lift?
    /// The picture over the menu that is open or about to.
    private weak var held: UIImageView?
    private var menuOpen = false
    /// How much larger an icon is in the finger.
    private static let raised: CGFloat = 1.1
    /// The edit mode's gestures: a finger that slides on an item, or rests on
    /// one for a moment, has it, and a tap on its button takes it off Home.
    private let slide = UIPanGestureRecognizer()
    private let rest = UILongPressGestureRecognizer()
    private let strike = UITapGestureRecognizer()
    /// When the finger took the item, which rises to it for a moment.
    private var taken: TimeInterval = 0

    private struct Lift {
        let item: LauncherLifted
        let picture: UIView
        /// From the finger to the middle of the picture as it was lifted.
        let offset: CGVector
    }

    init(model: LauncherHomeModel, view: LauncherHomeContainer) {
        self.model = model
        self.view = view
        super.init()
        let drag = UIDragInteraction(delegate: self)
        // Off on an iPhone unless told.
        drag.isEnabled = true
        view.addInteraction(drag)
        view.addInteraction(UIDropInteraction(delegate: self))
        view.addInteraction(UIContextMenuInteraction(delegate: self))
        model.impactNears = { [haptics] in haptics.prepare() }
        model.impact = { [haptics] in haptics.occur() }
        slide.maximumNumberOfTouches = 1
        slide.addTarget(self, action: #selector(slid(_:)))
        rest.minimumPressDuration = 0.25
        rest.addTarget(self, action: #selector(slid(_:)))
        strike.addTarget(self, action: #selector(struck(_:)))
        for gesture in [slide, rest, strike] {
            gesture.delegate = self
            view.addGestureRecognizer(gesture)
        }
    }

    // MARK: What is where

    private func marks(where matches: (LauncherLifted) -> Bool) -> [LauncherItemMark] {
        model.marks.allObjects.filter { mark in
            guard let item = mark.handle?.item, matches(item) else { return false }
            return mark.window != nil && mark.isDescendant(of: view)
        }
    }

    private func frame(_ mark: LauncherItemMark) -> CGRect { mark.convert(mark.bounds, to: view) }

    /// The item of the front layer under a point, the nearest of several;
    /// `close` to its picture, or anywhere in its place.
    private func mark(at point: CGPoint, close: Bool = false) -> LauncherItemMark? {
        guard let layer = model.frontLayer else { return nil }
        // What scrolled under the search's field is not what the finger is on.
        if layer == .search, model.geometry.searchBar.contains(point) { return nil }
        let onScreen = if case .screen = model.page ?? .screen(0) { true } else { false }
        let near = marks { $0.place.layer == layer && (onScreen || ($0.place != .dock && $0.place != .recent)) }
            .compactMap { mark -> (LauncherItemMark, CGFloat)? in
                guard var reach = mark.handle?.reach else { return nil }
                if close { reach = UIEdgeInsets(top: 6, left: 6, bottom: min(reach.bottom, 22), right: 6) }
                let frame = frame(mark)
                let reached = frame.inset(by: UIEdgeInsets(top: -reach.top, left: -reach.left, bottom: -reach.bottom,
                                                           right: -reach.right))
                return reached.contains(point) ? (mark, hypot(frame.midX - point.x, frame.midY - point.y)) : nil
            }
        return near.min { $0.1 < $1.1 }?.0
    }

    /// An item's picture by itself, as large as it is on Home.
    private func picture(of mark: LauncherItemMark) -> UIImageView {
        let size = mark.bounds.size
        // Under its menu it cannot be seen: the menu has its picture.
        let away = mark.handle.map { model.lifted == $0.item } ?? false
        let image: UIImage? = switch mark.handle?.picture {
        case .seen where away && held?.image != nil:
            held?.image
        case let .drawn(icon):
            {
                let renderer = ImageRenderer(content: icon())
                renderer.scale = view.traitCollection.displayScale
                return renderer.uiImage
            }()
        case let .seen(corner):
            seen(mark, corner: corner)
        case nil:
            nil
        }
        let picture = UIImageView(image: image)
        picture.frame = CGRect(origin: .zero, size: size)
        return picture
    }

    /// An item as it is on Home. While Home is edited it holds still for it,
    /// without its button.
    private func seen(_ mark: LauncherItemMark, corner: CGFloat) -> UIImage {
        guard model.editing, let id = mark.handle?.item.id else { return view.picture(of: frame(mark), corner: corner) }
        model.posing = id
        view.drawNow()
        defer { model.posing = nil }
        return view.picture(of: frame(mark), corner: corner, new: true)
    }

    private func bare<Parameters: UIPreviewParameters>(_ parameters: Parameters) -> Parameters {
        parameters.backgroundColor = .clear
        parameters.shadowPath = UIBezierPath()
        return parameters
    }

    private func middle(_ rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    /// Where the dropped item's picture belongs on the page shown, whatever
    /// still moves there: its own icon's place, or for an app that went into
    /// a closed folder its place on the folder's tile.
    private func place(of id: LauncherItemID) -> CGRect? {
        guard !model.layout.allItems.contains(where: { $0.id == id }), case let .app(key) = id else {
            return place { $0.id == id && $0.place.layer == .home && !$0.place.keeps }
        }
        let folder = model.layout.allItems.lazy.compactMap { item -> LauncherFolder? in
            if case let .folder(folder) = item, folder.apps.contains(key) { return folder }
            return nil
        }.first
        guard let folder else { return nil }
        if model.openFolder == folder.id { return place { $0.id == id && $0.place == .folder(folder.id) } }
        guard let tile = place(where: { $0.id == .folder(folder.id) && $0.place.layer == .home }) else { return nil }
        let index = model.folder(folder.id)?.1.firstIndex { $0.key == key } ?? 0
        return LauncherFolderTile.slot(min(index, 8), in: tile)
    }

    /// Where the marked item is once the pager rests on the page shown, which
    /// it may still be on its way to. Of two, the one on that page counts: an
    /// item's place on the page it left takes a moment to go.
    private func place(where matches: (LauncherLifted) -> Bool) -> CGRect? {
        let places = marks(where: matches).map { mark -> (frame: CGRect, shown: Bool) in
            var frame = frame(mark)
            var above = mark.superview
            while let next = above, next !== view {
                if let pager = next as? UIScrollView, pager.contentSize.width > pager.bounds.width * 1.5 {
                    let width = pager.bounds.width
                    let x = mark.convert(mark.bounds, to: pager).minX
                    let page = (x / width).rounded(.down)
                    frame.origin.x = x - page * width
                    return (frame, Int(page) == model.pageShown)
                }
                above = next.superview
            }
            return (frame, true)
        }
        return (places.first { $0.shown } ?? places.first)?.frame
    }

    // MARK: The picture in the finger

    /// Puts the lifted picture with its middle at a point of the view, over
    /// everything in the window, the menu that goes away included.
    private func show(_ lift: Lift, at point: CGPoint, scale: CGFloat) {
        guard let window = view.window else { return }
        if lift.picture.superview !== window { window.addSubview(lift.picture) }
        lift.picture.isHidden = false
        lift.picture.center = view.convert(point, to: window)
        // The view may be turned in the window, as Android's picture is.
        let origin = view.convert(CGPoint.zero, to: window)
        let along = view.convert(CGPoint(x: 1, y: 0), to: window)
        let (x, y) = (along.x - origin.x, along.y - origin.y)
        lift.picture.transform = CGAffineTransform(rotationAngle: atan2(y, x)).scaledBy(x: scale * hypot(x, y),
                                                                                       y: scale * hypot(x, y))
    }

    /// The middle of the picture that a finger there carries.
    private func carried(_ finger: CGPoint) -> CGPoint {
        CGPoint(x: finger.x + (lift?.offset.dx ?? 0), y: finger.y + (lift?.offset.dy ?? 0))
    }

    /// The finger let go: the picture glides into its place and becomes the
    /// icon there, or fades where it has none.
    private func settle(into place: CGRect?) {
        guard let lift else { return land() }
        let glide = { [self] in
            if let place {
                show(lift, at: middle(place), scale: place.width / max(lift.picture.bounds.width, 1))
            } else {
                lift.picture.alpha = 0
            }
        }
        UIView.animate(springDuration: 0.35, bounce: 0.15, initialSpringVelocity: 0, delay: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState], animations: glide) { [weak self] _ in
            if self?.lift?.picture === lift.picture { self?.land() }
        }
    }

    /// The finger that had an item let go of it there.
    private func put(_ item: LauncherLifted, by finger: CGPoint) {
        // The items it pushes aside glide; its own place is there at once, for the picture to go to.
        model.drop(item.id, at: model.hit(at: carried(finger)))
        view.drawNow()
        settle(into: place(of: item.id))
    }

    /// The finger lost it: it goes back to where it was.
    private func giveUp(_ lift: Lift) {
        model.dragExited()
        let back = marks { $0 == lift.item }.first.map(frame)
        settle(into: back.flatMap { view.bounds.intersects($0) ? $0 : nil })
    }

    /// The icon is where the picture came to rest: it takes its place.
    private func land() {
        let picture = lift?.picture
        lift = nil
        model.lifted = nil
        model.carried = nil
        view.drawNow()
        picture?.removeFromSuperview()
    }
}

// The edit mode's gestures.
extension LauncherHomeDrag: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let point = touch.location(in: view)
        if gesture === strike { return struckItem(at: point) != nil }
        return model.slides && model.carried == nil && mark(at: point, close: true)?.handle?.item.place.keeps == false
    }

    /// The pager and a scrolling folder wait for a finger on an item, which
    /// moves that; everything waits for a tap on an item's button, which is
    /// not one on what is behind it.
    func gestureRecognizer(
        _ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
        if gesture === strike { return other !== slide && other !== rest }
        return gesture === slide && other is UIPanGestureRecognizer && other.view is UIScrollView
    }

    /// The item whose button to take it off Home is at a point.
    private func struckItem(at point: CGPoint) -> LauncherItemID? {
        guard model.slides, let layer = model.frontLayer else { return nil }
        let onScreen = if case .screen = model.page ?? .screen(0) { true } else { false }
        let near = marks { $0.place.layer == layer && (onScreen || $0.place != .dock) }
            .compactMap { mark -> (LauncherItemID, CGFloat)? in
                guard let handle = mark.handle, handle.removes else { return nil }
                let frame = frame(mark)
                let corner = if case let .seen(corner) = handle.picture { corner } else { frame.width * 0.2237 }
                let inset = LauncherMinus.inset(corner: corner)
                let away = hypot(frame.minX + inset - point.x, frame.minY + inset - point.y)
                return away <= 22 ? (handle.item.id, away) : nil
            }
        return near.min { $0.1 < $1.1 }?.0
    }

    @objc private func struck(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended, let id = struckItem(at: tap.location(in: view)) else { return }
        model.askToRemove(id)
    }

    @objc private func slid(_ gesture: UIGestureRecognizer) {
        let finger = gesture.location(in: view)
        switch gesture.state {
        case .began:
            let way = (gesture as? UIPanGestureRecognizer)?.translation(in: view) ?? .zero
            take(at: CGPoint(x: finger.x - way.x, y: finger.y - way.y))
            follow(finger)
        case .changed:
            follow(finger)
        case .ended:
            guard let lift, model.carried == lift.item.id else { return }
            put(lift.item, by: finger)
        case .cancelled, .failed:
            guard let lift, model.carried == lift.item.id else { return }
            giveUp(lift)
        default:
            break
        }
    }

    /// The finger that came down at a point has the item there.
    private func take(at point: CGPoint) {
        guard model.slides, model.carried == nil, let mark = mark(at: point, close: true), let handle = mark.handle
        else { return }
        let middle = middle(frame(mark))
        lift?.picture.removeFromSuperview()
        let lift = Lift(item: handle.item, picture: picture(of: mark),
                        offset: CGVector(dx: middle.x - point.x, dy: middle.y - point.y))
        self.lift = lift
        show(lift, at: middle, scale: 1)
        model.carry(lift.item)
        haptics.occur()
        taken = CACurrentMediaTime()
    }

    private func follow(_ finger: CGPoint) {
        guard let lift, model.carried == lift.item.id else { return }
        let rises = CACurrentMediaTime() - taken < 0.15
        UIView.animate(withDuration: rises ? 0.12 : 0, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) { [self] in
            show(lift, at: carried(finger), scale: Self.raised)
        }
        model.dragMoved(to: carried(finger), finger: finger)
    }
}

extension LauncherHomeDrag: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard !model.slides, let mark = mark(at: location), let handle = mark.handle else { return nil }
        let actions = handle.actions()
        guard !actions.isEmpty else { return nil }
        let held = Held(handle.item, picture: picture(of: mark))
        return UIContextMenuConfiguration(identifier: held, previewProvider: nil) { _ in
            UIMenu(children: actions.map { action in
                UIAction(title: action.title, image: UIImage(systemName: action.symbol),
                         attributes: action.removes ? .destructive : []) { _ in action.perform() }
            })
        }
    }

    /// The item a menu is for, as its configuration names it, and its
    /// picture, as Home's own is gone while the menu is open.
    private final class Held: NSObject, NSCopying {
        let item: LauncherLifted
        let picture: UIImageView
        init(_ item: LauncherLifted, picture: UIImageView) {
            self.item = item
            self.picture = picture
        }
        func copy(with zone: NSZone? = nil) -> Any { self }
    }

    private func preview(_ identifier: any NSCopying) -> UITargetedPreview? {
        guard let held = identifier as? Held, let mark = marks(where: { $0 == held.item }).first else { return nil }
        return UITargetedPreview(view: held.picture, parameters: bare(UIPreviewParameters()),
                                 target: UIPreviewTarget(container: view, center: middle(frame(mark))))
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        // It grows before the menu is there, and a finger may take it along from then on.
        held = (identifier as? Held)?.picture
        return preview(identifier)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        // An item that moves with the finger has left, and one the menu removed is gone.
        model.carried == nil ? preview(identifier) : nil
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        guard let item = (configuration.identifier as? Held)?.item else { return }
        model.lifted = item
        menuOpen = true
        // The menu shows one of its own.
        lift?.picture.isHidden = true
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        let back = { [weak self] in
            guard let self else { return }
            menuOpen = false
            guard model.carried == nil else { return }
            model.lifted = nil
            view.drawNow()
        }
        if let animator { animator.addCompletion(back) } else { back() }
    }
}

extension LauncherHomeDrag: UIDragInteractionDelegate {
    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
        let point = session.location(in: view)
        // One at a time: the one before may still be on its way to its cell.
        guard !model.slides, model.carried == nil, let mark = mark(at: point), let handle = mark.handle else { return [] }
        let middle = middle(frame(mark))
        lift?.picture.removeFromSuperview()
        lift = Lift(item: handle.item, picture: picture(of: mark),
                    offset: CGVector(dx: middle.x - point.x, dy: middle.y - point.y))
        // Nothing that another application, or a text field, would take.
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = handle.item
        item.previewProvider = { nil }
        return [item]
    }

    func dragInteraction(
        _ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: any UIDragSession
    ) -> UITargetedDragPreview? {
        guard let lift, let mark = marks(where: { $0 == lift.item }).first else { return nil }
        let nothing = UIView(frame: lift.picture.bounds)
        return UITargetedDragPreview(view: nothing, parameters: bare(UIDragPreviewParameters()),
                                     target: UIDragPreviewTarget(container: view, center: middle(frame(mark))))
    }

    func dragInteraction(
        _ interaction: UIDragInteraction, willAnimateLiftWith animator: any UIDragAnimating, session: any UIDragSession
    ) {
        guard let lift, let mark = marks(where: { $0 == lift.item }).first else { return }
        let middle = middle(frame(mark))
        show(lift, at: middle, scale: 1)
        // Under an open menu, its own picture is the one to see.
        lift.picture.isHidden = model.lifted == lift.item
        model.lifted = lift.item
        animator.addAnimations { [weak self] in
            let hidden = lift.picture.isHidden
            self?.show(lift, at: middle, scale: Self.raised)
            lift.picture.isHidden = hidden
        }
        animator.addCompletion { [weak self] position in
            // Let go before it moved; its place stays empty under a menu that is open.
            guard let self, position == .start, model.carried == nil else { return }
            lift.picture.removeFromSuperview()
            guard !menuOpen else { return }
            model.lifted = nil
            view.drawNow()
        }
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: any UIDragSession) {
        guard let lift else { return }
        model.carry(lift.item)
        // The one under the finger is the icon: the menu's goes at once.
        held?.isHidden = true
        show(lift, at: carried(session.location(in: view)), scale: Self.raised)
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionDidMove session: any UIDragSession) {
        guard let lift, model.carried == lift.item.id else { return }
        show(lift, at: carried(session.location(in: view)), scale: Self.raised)
    }

    func dragInteraction(
        _ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: any UIDragSession
    ) -> Bool {
        true
    }

    func dragInteraction(
        _ interaction: UIDragInteraction, session: any UIDragSession, didEndWith operation: UIDropOperation
    ) {
        // Let go off Home it goes back to where it was; the drop has sent it to its cell already.
        guard operation != .move, let lift else { return }
        giveUp(lift)
    }
}

extension LauncherHomeDrag: UIDropInteractionDelegate {
    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        session.items.first?.localObject is LauncherLifted
    }

    private func follow(_ session: any UIDropSession) {
        let finger = session.location(in: view)
        model.dragMoved(to: carried(finger), finger: finger)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnter session: any UIDropSession) {
        follow(session)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        follow(session)
        return UIDropProposal(operation: .move)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: any UIDropSession) {
        model.dragExited()
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        guard let item = session.items.first?.localObject as? LauncherLifted else { return }
        put(item, by: session.location(in: view))
    }

    func dropInteraction(
        _ interaction: UIDropInteraction, previewForDropping item: UIDragItem, withDefault preview: UITargetedDragPreview
    ) -> UITargetedDragPreview? {
        nil
    }
}
