// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// Home's dock (`LauncherDock`): on a phone, a bar across the foot of
/// Home with its pinned apps and folders; on a tablet, a bar in the middle
/// with the pinned ones, a divider, the recent apps and the App Library's
/// button. Its pinned items take drops (`LauncherHomeModel.hit`). Floating,
/// over an app, it is the tablet's bar alone: a tap opens an app, a folder
/// or the App Library on Home, and a long press lifts an app to drag it
/// (`LauncherFloatingDock`), which VoiceOver's actions on it stand in for.
struct LauncherDockBar: View {
    let model: LauncherHomeModel
    let floating: Bool
    /// The floating bar's: where its apps' icons are, and where VoiceOver's
    /// actions on them (`actions`) send an app.
    var icons: LauncherFloatingIcons?
    var actions = LauncherDockActions()

    var body: some View {
        let content = model.dock
        let icon = LauncherHomeMetrics.dockIcon(model)
        Group {
            if floating {
                tablet(content, icon: icon)
            } else if model.mode == .tablet {
                tablet(content, icon: icon)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            } else {
                phone(content, icon: icon)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Dock"))
        .coordinateSpace(.named(LauncherFloatingDock.space))
    }

    private func phone(_ content: LauncherDockContent, icon: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(content.pinned.enumerated()), id: \.element.id) { index, item in
                pinned(item, index: index, icon: icon)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: icon + 28)
        .padding(.horizontal, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 34, style: .continuous))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(LauncherHomeGeometry.space)) } action: { frame in
            model.geometry.dock = frame
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private func tablet(_ content: LauncherDockContent, icon: CGFloat) -> some View {
        HStack(spacing: 16) {
            ForEach(Array(content.pinned.enumerated()), id: \.element.id) { index, item in
                pinned(item, index: index, icon: icon)
            }
            if !content.pinned.isEmpty, !content.recents.isEmpty || content.library {
                Capsule()
                    .fill(.primary.opacity(0.25))
                    .frame(width: 1, height: icon * 0.8)
                    .accessibilityHidden(true)
            }
            ForEach(content.recents) { app in
                if floating {
                    button(app, icon: icon, anchor: .recent(app.key))
                } else {
                    LauncherAppIcon(model: model, app: app, place: .recent, size: icon, anchor: .recent(app.key),
                                    labeled: false)
                        .frame(width: icon, height: icon)
                }
            }
            if content.library {
                LauncherLibraryButton(size: icon) {
                    if floating { model.goHome() }
                    model.showLibrary()
                    model.launched()
                }
            }
        }
        .padding(12)
        .frame(minWidth: icon + 24, minHeight: icon + 24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
        .shadow(color: .black.opacity(floating ? 0.25 : 0.1), radius: floating ? 16 : 6, y: 4)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(LauncherHomeGeometry.space)) } action: { frame in
            if !floating { model.geometry.dock = frame }
        }
        .padding(.bottom, floating ? 0 : 12)
    }

    @ViewBuilder
    private func pinned(_ item: LauncherShownItem, index: Int, icon: CGFloat) -> some View {
        let target = model.hover == .combine(item.id)
        Group {
            switch item {
            case let .app(app):
                if floating {
                    button(app, icon: icon, anchor: .dock(item.id))
                } else {
                    LauncherAppIcon(model: model, app: app, place: .dock, target: target, size: icon,
                                    anchor: .dock(item.id), labeled: false)
                }
            case let .folder(folder, apps):
                if floating {
                    Button {
                        model.goHome()
                        model.showFolder(folder.id)
                        model.launched()
                    } label: {
                        LauncherFolderIcon(model: model, folder: folder, apps: apps, place: .dock, size: icon,
                                           labeled: false)
                            .allowsHitTesting(false)
                    }
                    .buttonStyle(.plain)
                } else {
                    LauncherFolderIcon(model: model, folder: folder, apps: apps, place: .dock, target: target,
                                       size: icon, anchor: .dock(item.id), labeled: false)
                }
            case .widget:
                EmptyView()
            }
        }
        .frame(width: icon, height: icon)
        .launcherStill(model.carried == item.id)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(LauncherHomeGeometry.space)) } action: { frame in
            if !floating { model.geometry.dockItems[index] = frame }
        }
    }

    /// An app of the floating dock: a tap opens it. Its icon is left out
    /// while its card is out, as Home's is.
    private func button(_ app: LauncherApp, icon: CGFloat, anchor: LauncherAnchor) -> some View {
        Button { model.launch(app) } label: {
            LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: icon)
                .opacity(model.leftOut == anchor ? 0 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.label)
        .accessibilityActions { dropActions(app) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(LauncherFloatingDock.space)) } action: {
            [icons] frame in icons?.frames[app.key] = frame
        }
    }

    /// Where VoiceOver sends an app of the floating dock, as a drag does.
    @ViewBuilder
    private func dropActions(_ app: LauncherApp) -> some View {
        if let axis = actions.split {
            Button(LauncherDockActions.name(.first, on: axis)) { icons?.drop(app, .split(.first)) }
            Button(LauncherDockActions.name(.second, on: axis)) { icons?.drop(app, .split(.second)) }
        }
        if actions.slideOver {
            Button(String(localized: "Open in Slide Over")) { icons?.drop(app, .slideOver(nil)) }
        }
    }
}

/// The App Library's button: four small tiles on a tile, as iPadOS draws it.
struct LauncherLibraryButton: View {
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let small = size * 0.3
            VStack(spacing: size * 0.08) {
                ForEach(0..<2, id: \.self) { _ in
                    HStack(spacing: size * 0.08) {
                        ForEach(0..<2, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: small * 0.25, style: .continuous)
                                .fill(.primary.opacity(0.55))
                                .frame(width: small, height: small)
                        }
                    }
                }
            }
            .frame(width: size, height: size)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "App Library"))
    }
}

/// The tablet's dock over the app in front, from the bottom edge
/// (`LauncherHomeAnchoring.revealDock`): the bar in the middle above the
/// display's foot, moved down out of sight as it hides. A long press on one
/// of its apps lifts it over the app in front (`LauncherDockDragView`), for
/// Android's split screen or Slide Over (`LauncherDockDrop`), where the
/// guest offers either.
final class LauncherFloatingDock: UIView {
    /// The bar's own coordinate space, which its icons' frames are in.
    static let space = "launcher.floatingDock"
    private let model: LauncherHomeModel
    private weak var drops: LauncherDockDropping?
    private let icons: LauncherFloatingIcons
    private var actions = LauncherDockActions()
    private let hosting: UIHostingController<LauncherDockBar>
    private var progress: CGFloat = 0
    private let press = UILongPressGestureRecognizer()
    /// The app a finger holds lifted out of the bar.
    private var drag: LauncherDockDragView?
    /// The gap below the bar, Home's dock's.
    private static let gap: CGFloat = 12

    init(model: LauncherHomeModel, drops: LauncherDockDropping?) {
        self.model = model
        self.drops = drops
        let icons = LauncherFloatingIcons()
        self.icons = icons
        hosting = UIHostingController(rootView: LauncherDockBar(model: model, floating: true, icons: icons))
        super.init(frame: .zero)
        backgroundColor = .clear
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(hosting.view)
        icons.drop = { [weak self] app, target in self?.drops?.dockDrop(app, at: target) }
        press.addTarget(self, action: #selector(pressed(_:)))
        press.minimumPressDuration = LauncherDockDragView.liftDelay
        press.delegate = self
        addGestureRecognizer(press)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Sizes the bar to its content and stands it in the middle of `host`,
    /// `bottom` points above its foot.
    func place(in host: UIView, bottom: CGFloat) {
        let actions = LauncherDockActions(drops?.dockDrop(in: host))
        if actions != self.actions {
            self.actions = actions
            hosting.rootView = LauncherDockBar(model: model, floating: true, icons: icons, actions: actions)
        }
        let size = hosting.sizeThatFits(in: CGSize(width: host.bounds.width - 32, height: 200))
        let width = min(size.width, host.bounds.width - 32)
        bounds = CGRect(x: 0, y: 0, width: width, height: size.height)
        center = CGPoint(x: host.bounds.midX, y: host.bounds.maxY - bottom - Self.gap - size.height / 2)
        hosting.view.frame = bounds
        follow(progress)
    }

    /// `progress` of the way up, 0 out of sight below the display's foot.
    func follow(_ progress: CGFloat) {
        self.progress = min(max(progress, 0), 1)
        let away = bounds.height + Self.gap + 40
        transform = CGAffineTransform(translationX: 0, y: (1 - self.progress) * away)
        alpha = min(1, self.progress * 3)
    }

    // MARK: An app dragged out

    /// A long press lifts an app of the bar where something can come of it.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === press else { return super.gestureRecognizerShouldBegin(recognizer) }
        guard drag == nil, let host = superview, drops?.dockDrop(in: host) != nil else { return false }
        return app(at: recognizer.location(in: hosting.view)) != nil
    }

    /// The app whose icon is at `point` of the bar.
    private func app(at point: CGPoint) -> LauncherApp? {
        let dock = model.dock
        let apps = dock.pinned.compactMap { item -> LauncherApp? in
            if case let .app(app) = item { return app }
            return nil
        } + dock.recents
        return apps.first { icons.frames[$0.key]?.contains(point) == true }
    }

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        switch press.state {
        case .began:
            lift(at: press.location(in: hosting.view))
        case .changed:
            if let drag { drag.move(to: press.location(in: drag)) }
        case .ended:
            if let drag { land(drag.move(to: press.location(in: drag))) }
        case .cancelled, .failed:
            land(.none)
        default:
            break
        }
    }

    private func lift(at point: CGPoint) {
        guard drag == nil, let host = superview, var drop = drops?.dockDrop(in: host), let app = app(at: point),
              let frame = icons.frames[app.key]
        else {
            // Nothing to lift any more: the press ends here.
            press.isEnabled = false
            press.isEnabled = true
            return
        }
        drop.dock = self.frame
        let view = LauncherDockDragView(app: app, icon: model.icons[app.component.identifier],
                                        from: hosting.view.convert(frame, to: host), drop: drop, host: host, dock: self)
        drag = view
        // The icon's button follows the same finger: lifted, the app is not
        // also opened where the finger lets go.
        for recognizer in Self.recognizers(in: hosting.view) {
            recognizer.isEnabled = false
            recognizer.isEnabled = true
        }
        view.lift(to: press.location(in: view))
    }

    private static func recognizers(in view: UIView) -> [UIGestureRecognizer] {
        (view.gestureRecognizers ?? []) + view.subviews.flatMap { recognizers(in: $0) }
    }

    /// The finger let go, at `target`: the app goes there, the dock with it.
    private func land(_ target: LauncherDockDrop.Target) {
        guard let drag else { return }
        self.drag = nil
        drag.land(target)
        if target != .none { drops?.dockDrop(drag.app, at: target) }
    }

    /// A dock taken off the display lets go of the app it lifted.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { land(.none) }
    }
}

extension LauncherFloatingDock: UIGestureRecognizerDelegate {
    /// The press lifts an app while the icon's button tracks the same touch.
    func gestureRecognizer(
        _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        recognizer === press
    }
}

extension LauncherHomeContainer: LauncherHomeAnchoring {
    func iconFrame(forPackage package: String, in view: UIView) -> CGRect? {
        guard let anchor = model.anchor(forPackage: package), let frame = model.geometry.anchors[anchor],
              model.geometry.bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
        else { return nil }
        return convertHome(frame, to: view)
    }

    func leaveOutIcon(forPackage package: String?) {
        let anchor = package.flatMap { model.anchor(forPackage: $0) }
        guard model.leftOut != anchor else { return }
        model.leftOut = anchor
        drawNow()
    }

    func revealDock(_ progress: CGFloat) {
        // Home shows its own dock.
        guard model.mode == .tablet, !model.shown, let host = floatingHost() else { return }
        let dock = floatingDock ?? LauncherFloatingDock(model: model, drops: dockDrops)
        if dock.superview !== host {
            host.addSubview(dock)
            dock.follow(0)
        }
        floatingDock = dock
        model.dockOut = true
        dock.place(in: host, bottom: floatingBottom())
        dock.follow(progress)
    }

    /// The dock in `host` (the cards), shown: the one out over the app
    /// moves there, or one comes up from below. False where Home has no
    /// such dock (not a tablet's).
    func showDock(in host: UIView) -> Bool {
        guard model.mode == .tablet else { return false }
        let dock = floatingDock ?? LauncherFloatingDock(model: model, drops: dockDrops)
        let fresh = dock.superview == nil
        if dock.superview !== host { host.addSubview(dock) }
        floatingDock = dock
        // Home is behind the cards, with its own dock as they go.
        model.dockOut = false
        dock.place(in: host, bottom: floatingBottom())
        if fresh { dock.follow(0) }
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) { dock.follow(1) }
        return true
    }

    func settleDock(shown: Bool) {
        guard let dock = floatingDock else { return }
        if shown, model.mode == .tablet {
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) { dock.follow(1) }
            UIAccessibility.post(notification: .screenChanged, argument: dock)
            return
        }
        floatingDock = nil
        model.dockOut = false
        UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
            dock.follow(0)
        } completion: { _ in
            dock.removeFromSuperview()
        }
    }

    func leaveDock(to motion: LauncherMotionView) {
        guard let dock = floatingDock else { return }
        floatingDock = nil
        motion.keep(dock)
        // One a quick swipe caught on its way up goes on up.
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) { dock.follow(1) }
        // The motion has its copy of Home by now: Home comes back with its own.
        model.dockOut = false
        drawNow()
    }
}

extension LauncherHomeModel {
    /// The icon of `package`'s app on the screen shown, else in the dock: the
    /// app's own, or the folder it is in. Nil off Home's screens, whose
    /// dock does not show.
    func anchor(forPackage package: String) -> LauncherAnchor? {
        guard case let .screen(index) = page ?? .screen(0) else { return nil }
        func app(_ item: LauncherShownItem) -> Bool {
            if case let .app(app) = item { return app.component.packageName == package }
            return false
        }
        func folder(_ item: LauncherShownItem) -> Bool {
            if case let .folder(_, apps) = item { return apps.contains { $0.component.packageName == package } }
            return false
        }
        let screens = screens(on: grid)
        if screens.indices.contains(index) {
            let cells = screens[index].cells
            if let cell = cells.first(where: { app($0.item) }) ?? cells.first(where: { folder($0.item) }) {
                return .screen(index, cell.id)
            }
        }
        guard showsDock else { return nil }
        let dock = dock
        if let item = dock.pinned.first(where: app) ?? dock.pinned.first(where: folder) { return .dock(item.id) }
        if let recent = dock.recents.first(where: { $0.component.packageName == package }) { return .recent(recent.key) }
        return nil
    }
}
