// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// The multitasking cards: one per recent task, the most recent on the
/// right, each the last frame shown while its task was in front, or its
/// app's icon when there is none (after a reboot, say). A tap brings the
/// task to the front, a swipe up removes it, Clear All removes them all, and
/// a tap beside the cards goes back to what was shown.
final class LauncherOverviewView: UIView, UIScrollViewDelegate {
    static let cardCorner: CGFloat = 18
    private static let spacing: CGFloat = 22
    private static let header: CGFloat = 34

    private weak var launcher: NativeLauncher?
    private let close: (LauncherOverviewView) -> Void
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
    private let scroll = UIScrollView()
    private let empty = UILabel()
    private let clearAll = UIButton(configuration: .gray())
    private var cards: [LauncherCardView] = []
    private var shownForeground: Int?
    private var placedOnce = false
    /// The guest's screen in this view's superview's points: the cards take its shape.
    var guestScreen = CGRect.zero { didSet { setNeedsLayout() } }
    /// The gesture inset the cards keep clear of.
    var bottomInset: CGFloat = 0 { didSet { setNeedsLayout() } }

    init(launcher: NativeLauncher, close: @escaping (LauncherOverviewView) -> Void) {
        self.launcher = launcher
        self.close = close
        super.init(frame: .zero)
        alpha = 0
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(backdrop)
        scroll.showsHorizontalScrollIndicator = false
        scroll.decelerationRate = .fast
        scroll.alwaysBounceHorizontal = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delegate = self
        addSubview(scroll)
        empty.text = String(localized: "No Recent Items")
        empty.textColor = .secondaryLabel
        empty.font = .preferredFont(forTextStyle: .title3)
        empty.adjustsFontForContentSizeCategory = true
        empty.textAlignment = .center
        addSubview(empty)
        clearAll.configuration?.title = String(localized: "Clear All")
        clearAll.configuration?.cornerStyle = .capsule
        clearAll.addAction(UIAction { [weak self] _ in self?.removeAll() }, for: .primaryActionTriggered)
        addSubview(clearAll)
        overrideUserInterfaceStyle = .dark
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedBeside(_:)))
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)
        accessibilityViewIsModal = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func dismiss() {
        close(self)
    }

    func appear() {
        layoutIfNeeded()
        UIView.animate(withDuration: 0.18) { self.alpha = 1 }
        let focus: UIView = cards.first { $0.task.id == focusID } ?? empty
        UIAccessibility.post(notification: .screenChanged, argument: focus)
    }

    /// The cards of the tasks as they are now; a task that came to the front
    /// meanwhile, from elsewhere, closes them.
    func reload() {
        guard let launcher else { return }
        let list = launcher.tasks
        if placedOnce, list.foreground != shownForeground, list.foregroundTask != nil {
            dismiss()
            return
        }
        shownForeground = list.foreground
        var kept: [Int: LauncherCardView] = [:]
        for card in cards { kept[card.task.id] = card }
        cards = list.tasks.map { task in
            if let card = kept.removeValue(forKey: task.id) {
                if card.task == task {
                    card.update(thumbnail: launcher.thumbnail(for: task), icon: launcher.icon(for: task.component))
                    return card
                }
                card.removeFromSuperview()
            }
            let card = LauncherCardView(task: task, thumbnail: launcher.thumbnail(for: task),
                                        icon: launcher.icon(for: task.component))
            card.selected = { [weak self] card in self?.select(card) }
            card.removed = { [weak self] card in self?.remove(card) }
            scroll.addSubview(card)
            return card
        }
        for (_, card) in kept { card.removeFromSuperview() }
        empty.isHidden = !cards.isEmpty
        clearAll.isHidden = cards.isEmpty
        if placedOnce {
            UIView.animate(withDuration: 0.25) { self.layoutCards() }
        } else {
            setNeedsLayout()
        }
    }

    /// The card first in view: the task in front, else the most recent.
    private var focusID: Int? {
        launcher?.tasks.foregroundTask?.id ?? cards.first?.task.id
    }

    /// Where the focused card is, in this view's points.
    func focusedCardFrame() -> CGRect? {
        layoutIfNeeded()
        guard let card = cards.first(where: { $0.task.id == focusID }) else { return nil }
        return convert(card.imageFrame, from: card)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        layoutCards()
    }

    private var cardSize: CGSize {
        let shape = guestScreen.width > 0 && guestScreen.height > 0 ? guestScreen.size : bounds.size
        let aspect = shape.height > 0 ? shape.width / shape.height : 0.5
        let room = max(100, bounds.height - safeAreaInsets.top - bottomInset - 160)
        let width = min(bounds.width * 0.64, 380, room * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    private func layoutCards() {
        let size = cardSize
        let step = size.width + Self.spacing
        let padding = (bounds.width - size.width) / 2
        let count = CGFloat(cards.count)
        let top = max(safeAreaInsets.top + 12, (bounds.height - bottomInset - size.height - Self.header - 70) / 2)
        scroll.frame = CGRect(x: 0, y: top, width: bounds.width, height: size.height + Self.header)
        let width = padding * 2 + count * size.width + max(0, count - 1) * Self.spacing
        scroll.contentSize = CGSize(width: max(bounds.width, width), height: scroll.frame.height)
        for (index, card) in cards.enumerated() {
            // The most recent on the right.
            let place = CGFloat(cards.count - 1 - index)
            card.transform = .identity
            card.frame = CGRect(x: padding + place * step, y: 0, width: size.width, height: size.height + Self.header)
        }
        if !placedOnce, !cards.isEmpty, bounds.width > 0 {
            placedOnce = true
            let focus = cards.firstIndex { $0.task.id == focusID } ?? 0
            scroll.contentOffset = CGPoint(x: CGFloat(cards.count - 1 - focus) * step, y: 0)
        } else if cards.isEmpty {
            placedOnce = true
        }
        let maximum = max(0, scroll.contentSize.width - scroll.bounds.width)
        if scroll.contentOffset.x > maximum { scroll.contentOffset.x = maximum }
        empty.frame = bounds.inset(by: UIEdgeInsets(top: 0, left: 20, bottom: bottomInset, right: 20))
        let button = clearAll.intrinsicContentSize
        clearAll.frame = CGRect(x: (bounds.width - button.width) / 2, y: scroll.frame.maxY + 24,
                                width: button.width, height: button.height)
    }

    /// The cards stop with one in the middle.
    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let step = cardSize.width + Self.spacing
        guard step > 0, !cards.isEmpty else { return }
        let index = min(max((targetContentOffset.pointee.x / step).rounded(), 0), CGFloat(cards.count - 1))
        targetContentOffset.pointee.x = index * step
    }

    @objc private func tappedBeside(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: self)
        guard !cards.contains(where: { $0.bounds.contains($0.convert(point, from: self)) }),
              !clearAll.frame.contains(point)
        else { return }
        dismiss()
    }

    /// The task comes to the front, its card growing into the screen.
    private func select(_ card: LauncherCardView) {
        guard let launcher else { return }
        launcher.bringToFront(card.task)
        shownForeground = card.task.id
        let target = superview.map { convert(guestScreen, from: $0) } ?? bounds
        let start = convert(card.imageFrame, from: card)
        let image = card.makeImageCopy()
        image.frame = start
        addSubview(image)
        card.alpha = 0
        UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.95, initialSpringVelocity: 0) {
            image.frame = target
            image.layer.cornerRadius = 0
            self.backdrop.alpha = 0
        } completion: { _ in
            // The guest draws the task meanwhile; the copy covers it until then.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.dismiss() }
        }
    }

    private func remove(_ card: LauncherCardView) {
        launcher?.remove(card.task)
    }

    private func removeAll() {
        guard let launcher else { return }
        launcher.removeAll()
        dismiss()
    }
}

/// One task's card: its app's icon and name above the frame.
final class LauncherCardView: UIView {
    let task: LauncherTask
    var selected: ((LauncherCardView) -> Void)?
    var removed: ((LauncherCardView) -> Void)?
    private let image = UIImageView()
    private let tile = UIImageView()
    private let icon = UIImageView()
    private let title = UILabel()
    private let header: CGFloat = 34
    private weak var pan: UIPanGestureRecognizer?

    init(task: LauncherTask, thumbnail: UIImage?, icon appIcon: UIImage?) {
        self.task = task
        super.init(frame: .zero)
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        image.layer.cornerRadius = LauncherOverviewView.cardCorner
        image.layer.cornerCurve = .continuous
        image.backgroundColor = .secondarySystemBackground
        addSubview(image)
        tile.contentMode = .scaleAspectFit
        tile.layer.cornerRadius = 22
        tile.layer.cornerCurve = .continuous
        tile.clipsToBounds = true
        image.addSubview(tile)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 6
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        addSubview(icon)
        title.text = task.label
        title.textColor = .white
        title.font = .preferredFont(forTextStyle: .subheadline)
        title.adjustsFontForContentSizeCategory = true
        addSubview(title)
        update(thumbnail: thumbnail, icon: appIcon)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        addGestureRecognizer(pan)
        self.pan = pan
        isAccessibilityElement = true
        accessibilityLabel = task.label
        accessibilityTraits = .button
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: String(localized: "Remove")) { [weak self] _ in
            guard let self else { return false }
            self.removed?(self)
            return true
        }]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(thumbnail: UIImage?, icon appIcon: UIImage?) {
        image.image = thumbnail
        icon.image = appIcon
        tile.image = appIcon
        tile.isHidden = thumbnail != nil || appIcon == nil
    }

    /// The frame's part of the card, in its points.
    var imageFrame: CGRect { image.frame }

    /// A view showing what the card's frame shows, for an animation.
    func makeImageCopy() -> UIView {
        let copy = UIImageView(image: image.image)
        copy.contentMode = .scaleAspectFill
        copy.clipsToBounds = true
        copy.backgroundColor = image.backgroundColor
        copy.layer.cornerRadius = LauncherOverviewView.cardCorner
        copy.layer.cornerCurve = .continuous
        if image.image == nil, let snapshot = image.snapshotView(afterScreenUpdates: false) {
            snapshot.frame = copy.bounds
            snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            copy.addSubview(snapshot)
        }
        return copy
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        icon.frame = CGRect(x: 2, y: 3, width: 24, height: 24)
        title.frame = CGRect(x: 34, y: 0, width: bounds.width - 36, height: 30)
        image.frame = CGRect(x: 0, y: header, width: bounds.width, height: bounds.height - header)
        let side = min(72, image.bounds.width * 0.4)
        tile.frame = CGRect(x: (image.bounds.width - side) / 2, y: (image.bounds.height - side) / 2,
                            width: side, height: side)
    }

    override func accessibilityActivate() -> Bool {
        selected?(self)
        return true
    }

    @objc private func tapped() {
        selected?(self)
    }

    /// A swipe up takes the card away; a sideways one is the cards' scroll.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard let pan, recognizer === pan else { return super.gestureRecognizerShouldBegin(recognizer) }
        let velocity = pan.velocity(in: self)
        return abs(velocity.y) > abs(velocity.x) && velocity.y < 0
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        let moved = min(0, pan.translation(in: self).y)
        switch pan.state {
        case .changed:
            transform = CGAffineTransform(translationX: 0, y: moved)
            alpha = 1 - min(0.7, -moved / max(bounds.height, 1))
        case .ended where -moved > bounds.height * 0.25 || pan.velocity(in: self).y < -600:
            UIView.animate(withDuration: 0.2, animations: {
                self.transform = CGAffineTransform(translationX: 0, y: -(self.window?.bounds.height ?? 1000))
                self.alpha = 0
            }, completion: { _ in self.removed?(self) })
        case .ended, .cancelled, .failed:
            UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0) {
                self.transform = .identity
                self.alpha = 1
            }
        default:
            break
        }
    }
}
