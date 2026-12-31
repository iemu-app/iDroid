// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// The multitasking cards: one per recent task, the most recent on the
/// right, each the last frame shown while its task was in front, or its
/// app's icon when there is none (after a reboot, say); the two tasks of a
/// split screen share one. A tap brings the task to the front, a swipe up
/// removes it, Clear All removes them all, and a tap beside the cards goes to
/// Android's Home (`NativeLauncher.overviewTappedBeside`). With no card, or
/// none left, Home is back by itself, as iOS's app switcher leaves nothing to
/// look at. The menu of a card's icon splits the screen: the next card tapped
/// is shown beside it.
final class LauncherOverviewView: UIView, UIScrollViewDelegate {
    static let cardCorner: CGFloat = 18
    private static let spacing: CGFloat = 22
    private static let header: CGFloat = 34

    private weak var launcher: NativeLauncher?
    private let close: (LauncherOverviewView) -> Void
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
    private let scroll = UIScrollView()
    private let clearAll = UIButton(configuration: .gray())
    /// What the cards ask while a split screen waits for its second task.
    private let prompt = UILabel()
    private var cards: [LauncherCardView] = []
    /// The task whose card's menu chose Split Screen, or that asked for it
    /// itself; the next card tapped goes beside it.
    private var splitFirst: LauncherTask?
    /// The side of Android's split screen `splitFirst` goes to.
    private var splitPosition = LauncherSplitPosition.first
    private var shownForeground: Int?
    private var placedOnce = false
    /// The way back to Home that no card begins.
    private var leaving: Task<Void, Never>?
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
        // The cards lie on a backdrop of their own, under no bar: an edge's blur would only fall on them, and where
        // the overlay is turned it does.
        for edge in [scroll.topEdgeEffect, scroll.leftEdgeEffect, scroll.bottomEdgeEffect, scroll.rightEdgeEffect] {
            edge.isHidden = true
        }
        addSubview(scroll)
        clearAll.configuration?.title = String(localized: "Clear All")
        clearAll.configuration?.cornerStyle = .capsule
        clearAll.addAction(UIAction { [weak self] _ in self?.removeAll() }, for: .primaryActionTriggered)
        addSubview(clearAll)
        prompt.textColor = .white
        prompt.font = .preferredFont(forTextStyle: .headline)
        prompt.adjustsFontForContentSizeCategory = true
        prompt.textAlignment = .center
        prompt.numberOfLines = 2
        prompt.isHidden = true
        addSubview(prompt)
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

    /// Shows the cards: faded in, or at once where a motion covers the screen.
    func appear(animated: Bool = true) {
        layoutIfNeeded()
        if animated {
            UIView.animate(withDuration: 0.18) { self.alpha = 1 }
        } else {
            alpha = 1
        }
        UIAccessibility.post(notification: .screenChanged, argument: cards.first { $0.holds(focusID) })
    }

    /// Closes the cards while there are none: a moment after they opened so,
    /// or at once after the last one went, when Android's Home shows under them.
    private func leaveIfEmpty() {
        guard cards.isEmpty else {
            leaving?.cancel()
            leaving = nil
            return
        }
        guard leaving == nil else { return }
        let opening = !placedOnce
        leaving = Task { [weak self] in
            if opening { try? await Task.sleep(for: .milliseconds(250)) }
            // The last app's Home may be on its way still; it is not waited for long.
            for _ in 0..<20 where self?.launcher?.homeRegionShown == false {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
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
        cards = list.cards.map { tasks in
            let icons = tasks.map { launcher.icon(for: $0.component) }
            if let card = kept.removeValue(forKey: tasks[0].id) {
                if card.tasks == tasks {
                    card.update(thumbnail: thumbnail(of: tasks), icons: icons)
                    return card
                }
                card.removeFromSuperview()
            }
            let card = LauncherCardView(tasks: tasks, thumbnail: thumbnail(of: tasks), icons: icons)
            card.selected = { [weak self] card in self?.select(card) }
            card.removed = { [weak self] card in self?.remove(card) }
            card.splitAction = { [weak self] card in self?.offerSplit(for: card) }
            scroll.addSubview(card)
            return card
        }
        for (_, card) in kept { card.removeFromSuperview() }
        if let first = splitFirst, !cards.contains(where: { $0.tasks.map(\.id) == [first.id] }) { splitFirst = nil }
        leaveIfEmpty()
        updateSplitChoice()
        if placedOnce {
            UIView.animate(withDuration: 0.25) { self.layoutCards() }
        } else {
            setNeedsLayout()
        }
    }

    /// A card's frame: its first task's, else its other's.
    private func thumbnail(of tasks: [LauncherTask]) -> UIImage? {
        tasks.lazy.compactMap { self.launcher?.thumbnail(for: $0) }.first
    }

    /// The card first in view: the task in front, else the most recent.
    private var focusID: Int? {
        launcher?.tasks.foregroundTask?.id ?? cards.first?.task.id
    }

    /// Where the focused card is, in this view's points.
    func focusedCardFrame() -> CGRect? {
        layoutIfNeeded()
        guard let card = cards.first(where: { $0.holds(focusID) }) else { return nil }
        return convert(card.imageFrame, from: card)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        layoutCards()
    }

    /// The height the prompt and its gap take above the cards while it shows.
    private var promptRoom: CGFloat {
        prompt.isHidden ? 0 : prompt.sizeThatFits(CGSize(width: bounds.width - 40, height: 200)).height + 16
    }

    private var cardSize: CGSize {
        let shape = guestScreen.width > 0 && guestScreen.height > 0 ? guestScreen.size : bounds.size
        let aspect = shape.height > 0 ? shape.width / shape.height : 0.5
        let room = max(100, bounds.height - safeAreaInsets.top - bottomInset - 160 - promptRoom)
        let width = min(bounds.width * 0.64, 380, room * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    private func layoutCards() {
        let size = cardSize
        let step = size.width + Self.spacing
        let padding = (bounds.width - size.width) / 2
        let count = CGFloat(cards.count)
        let above = promptRoom
        let top = max(safeAreaInsets.top + 12 + above,
                      (bounds.height - bottomInset - size.height - Self.header - 70 - above) / 2 + above)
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
            let focus = cards.firstIndex { $0.holds(focusID) } ?? 0
            scroll.contentOffset = CGPoint(x: CGFloat(cards.count - 1 - focus) * step, y: 0)
        } else if cards.isEmpty {
            placedOnce = true
        }
        let maximum = max(0, scroll.contentSize.width - scroll.bounds.width)
        if scroll.contentOffset.x > maximum { scroll.contentOffset.x = maximum }
        let button = clearAll.intrinsicContentSize
        clearAll.frame = CGRect(x: (bounds.width - button.width) / 2, y: scroll.frame.maxY + 24,
                                width: button.width, height: button.height)
        prompt.frame = CGRect(x: 20, y: scroll.frame.minY - above, width: bounds.width - 40, height: max(0, above - 16))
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
        // Beside the cards, a split screen waiting for its second task is called off.
        if splitFirst != nil {
            splitFirst = nil
            updateSplitChoice()
            return
        }
        launcher?.overviewTappedBeside()
    }

    // MARK: Split screen

    /// Whether a card's menu offers Split Screen: a card of one task, with
    /// another such card to go beside it.
    private func offersSplit(for card: LauncherCardView) -> Bool {
        guard launcher?.offersSplit == true, card.tasks.count == 1 else { return false }
        return cards.contains { $0 !== card && $0.tasks.count == 1 }
    }

    private func offerSplit(for card: LauncherCardView) {
        guard offersSplit(for: card) else { return }
        splitFirst = card.task
        splitPosition = .first
        updateSplitChoice()
        UIAccessibility.post(notification: .screenChanged, argument: prompt)
    }

    /// The cards wait for the task beside `task`, which asked to be the
    /// `position` side of Android's split screen; a task without a card of
    /// its own cannot.
    func chooseSplit(for task: LauncherTask, at position: LauncherSplitPosition) {
        guard launcher?.offersSplit == true, cards.contains(where: { $0.tasks.map(\.id) == [task.id] }) else { return }
        splitFirst = task
        splitPosition = position
        updateSplitChoice()
        UIAccessibility.post(notification: .screenChanged, argument: prompt)
    }

    /// The cards while a split screen waits for its second task: the first
    /// one marked, the ones that cannot go beside it dimmed, and the prompt.
    private func updateSplitChoice() {
        for card in cards {
            card.splitAvailable = splitFirst == nil && offersSplit(for: card)
            card.choice = splitFirst.map { first in
                card.tasks.map(\.id) == [first.id] ? .first : card.tasks.count == 1 ? .candidate : .unavailable
            }
        }
        if let first = splitFirst {
            prompt.text = String(localized: "Choose the app to show beside \(first.label)")
        }
        prompt.isHidden = splitFirst == nil
        clearAll.isHidden = cards.isEmpty || splitFirst != nil
        setNeedsLayout()
    }

    /// The task comes to the front, its card growing into the screen; while
    /// a split screen waits for its second task, the card's task goes beside
    /// the first.
    private func select(_ card: LauncherCardView) {
        guard let launcher else { return }
        if let first = splitFirst {
            if card.tasks.map(\.id) == [first.id] {
                splitFirst = nil
                updateSplitChoice()
            } else if card.tasks.count == 1 {
                splitFirst = nil
                if splitPosition == .first {
                    launcher.split(first, with: card.task)
                } else {
                    launcher.split(card.task, with: first)
                }
                dismiss()
            }
            return
        }
        // The card growing into the screen covers Android's change.
        launcher.bringToFront(card.task, hostMotion: true)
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
        for task in card.tasks { launcher?.remove(task) }
    }

    private func removeAll() {
        guard let launcher else { return }
        launcher.removeAll()
        dismiss()
    }
}

/// One task's card, or the card of the two tasks a split screen shows: the
/// apps' icons and names above the frame. The icon's menu splits the screen.
final class LauncherCardView: UIView {
    /// Where a card stands while a split screen waits for its second task.
    enum Choice {
        /// The task the split screen was chosen for.
        case first
        /// A task that can go beside it.
        case candidate
        /// A card that cannot: a split screen's already.
        case unavailable
    }

    let tasks: [LauncherTask]
    /// The card's first task, the one a tap brings to the front.
    var task: LauncherTask { tasks[0] }
    var selected: ((LauncherCardView) -> Void)?
    var removed: ((LauncherCardView) -> Void)?
    var splitAction: ((LauncherCardView) -> Void)?
    private let image = UIImageView()
    private let tile = UIImageView()
    private let icon = UIButton(type: .custom)
    private let secondIcon = UIImageView()
    private let title = UILabel()
    private let header: CGFloat = 34
    private weak var pan: UIPanGestureRecognizer?

    /// Whether the icon's menu offers Split Screen.
    var splitAvailable = false {
        didSet {
            guard splitAvailable != oldValue else { return }
            updateMenu()
        }
    }

    var choice: Choice? {
        didSet {
            guard choice != oldValue else { return }
            image.layer.borderWidth = choice == .first ? 3 : 0
            image.layer.borderColor = UIColor.white.cgColor
            alpha = choice == .unavailable ? 0.4 : 1
            accessibilityTraits = choice == .first ? [.button, .selected] : .button
        }
    }

    func holds(_ id: Int?) -> Bool {
        tasks.contains { $0.id == id }
    }

    init(tasks: [LauncherTask], thumbnail: UIImage?, icons: [UIImage?]) {
        precondition(!tasks.isEmpty)
        self.tasks = tasks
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
        icon.imageView?.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 6
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.showsMenuAsPrimaryAction = true
        icon.isAccessibilityElement = false
        addSubview(icon)
        secondIcon.contentMode = .scaleAspectFit
        secondIcon.layer.cornerRadius = 6
        secondIcon.layer.cornerCurve = .continuous
        secondIcon.clipsToBounds = true
        secondIcon.isHidden = tasks.count < 2
        addSubview(secondIcon)
        title.text = tasks.map(\.label).joined(separator: " | ")
        title.textColor = .white
        title.font = .preferredFont(forTextStyle: .subheadline)
        title.adjustsFontForContentSizeCategory = true
        addSubview(title)
        update(thumbnail: thumbnail, icons: icons)
        updateMenu()
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        addGestureRecognizer(tap)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        addGestureRecognizer(pan)
        self.pan = pan
        isAccessibilityElement = true
        accessibilityLabel = title.text
        accessibilityTraits = .button
    }

    /// The icon's menu, and the same actions for VoiceOver.
    private func updateMenu() {
        var actions = [UIAccessibilityCustomAction(name: String(localized: "Remove")) { [weak self] _ in
            guard let self else { return false }
            self.removed?(self)
            return true
        }]
        if splitAvailable {
            let split = String(localized: "Split Screen")
            icon.menu = UIMenu(children: [
                UIAction(title: split, image: UIImage(systemName: "rectangle.split.2x1")) { [weak self] _ in
                    guard let self else { return }
                    self.splitAction?(self)
                },
            ])
            actions.append(UIAccessibilityCustomAction(name: split) { [weak self] _ in
                guard let self else { return false }
                self.splitAction?(self)
                return true
            })
        } else {
            icon.menu = nil
        }
        icon.isUserInteractionEnabled = icon.menu != nil
        accessibilityCustomActions = actions
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(thumbnail: UIImage?, icons: [UIImage?]) {
        let appIcon = icons.first ?? nil
        image.image = thumbnail
        icon.setImage(appIcon, for: .normal)
        secondIcon.image = icons.count > 1 ? icons[1] : nil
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
        secondIcon.frame = CGRect(x: 30, y: 3, width: 24, height: 24)
        let titleX: CGFloat = tasks.count > 1 ? 62 : 34
        title.frame = CGRect(x: titleX, y: 0, width: bounds.width - titleX - 2, height: 30)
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
