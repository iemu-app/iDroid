// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// Slide Over's chrome over the guest's display (`LauncherSlideOver`): the
/// handle under the panel Android shows for the selected bubble, and the tab
/// at the edge of the screen while the panel is put away. It covers the
/// overlay and takes touches only on the handle's room and on the tab; the
/// panel's frame is the guest's, and the rest of the screen the app's under
/// the panel, which stays usable. On
/// the handle, a quick swipe sideways switches bubbles, a swipe up puts the
/// panel away, and a finger held, or pulled slowly, lifts the panel: its
/// picture follows the finger and goes down at the side it is let go over
/// (`LauncherSlideOverGesture`). A tap or a swipe in on the tab shows the
/// panel again.
final class LauncherSlideOverView: UIView {
    private weak var launcher: NativeLauncher?
    private let handleArea = LauncherSlideOverArea()
    private let handlePill = UIView()
    private let tabArea = LauncherSlideOverArea()
    private let tabPill = UIView()
    private var gesture = LauncherSlideOverGesture()
    private weak var tracked: UITouch?
    private var trackingTab = false
    private var tabStart = CGPoint.zero
    private var ticker: CADisplayLink?
    /// The lifted panel's picture, which follows the finger, and where the panel was.
    private var ghost: UIView?
    private var liftedFrame = CGRect.zero
    private var guest = CGRect.zero
    private var panelFrame = CGRect.zero

    init(launcher: NativeLauncher) {
        self.launcher = launcher
        super.init(frame: .zero)
        backgroundColor = .clear
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        for (area, pill, corner) in [(handleArea, handlePill, LauncherSlideOver.handleHeight / 2),
                                     (tabArea, tabPill, LauncherSlideOver.tabSize.width / 2)] {
            area.backgroundColor = .clear
            area.isHidden = true
            pill.backgroundColor = .white
            pill.layer.cornerRadius = corner
            pill.layer.shadowColor = UIColor.black.cgColor
            pill.layer.shadowOpacity = 0.35
            pill.layer.shadowRadius = 3
            pill.layer.shadowOffset = .zero
            area.addSubview(pill)
            addSubview(area)
        }
        handleArea.accessibilityTraits = .adjustable
        handleArea.increment = { [weak self] in self?.switchBubble(.next) }
        handleArea.decrement = { [weak self] in self?.switchBubble(.previous) }
        tabArea.accessibilityLabel = String(localized: "Slide Over")
        tabArea.accessibilityTraits = .button
        tabArea.activate = { [weak self] in self?.reveal() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The parts that take touches now, in this view's points.
    var touchRects: [CGRect] {
        [handleArea, tabArea].filter { !$0.isHidden }.map(\.frame)
    }

    /// The panel's frame while its handle shows, in this view's points: the
    /// guest's for touches even where the panel's picture is transparent
    /// (its corners, over Home).
    var guestRects: [CGRect] {
        handleArea.isHidden ? [] : [panelFrame]
    }

    /// Places the handle or the tab for the guest's bubbles over its screen
    /// `guest` (this view's points); `floor` is where the room under a panel
    /// ends: the navigation bar's top, or the screen's foot.
    func update(screen: GuestMetalView, guest: CGRect, floor: CGFloat, overCards: Bool) {
        guard let launcher else { return }
        self.guest = guest
        let enabled = launcher.slideOverEnabled && launcher.connectedToGuest
        let chrome = enabled ? LauncherSlideOver.chrome(launcher.bubbles, overCards: overCards) : .none
        var handleShown = false
        var tabShown = false
        switch chrome {
        case let .handle(panel):
            if let rect = screen.viewRect(forGuestPixels: panel).map({ convert($0, from: screen) }),
               let placed = LauncherSlideOver.handle(under: rect, floor: floor) {
                panelFrame = rect
                handleArea.frame = placed.touch
                handlePill.frame = placed.pill.offsetBy(dx: -placed.touch.minX, dy: -placed.touch.minY)
                handleShown = true
            }
        case let .tab(side):
            let placed = LauncherSlideOver.tab(at: side, of: guest)
            tabArea.frame = placed.touch
            tabPill.frame = placed.pill.offsetBy(dx: -placed.touch.minX, dy: -placed.touch.minY)
            tabShown = true
        case .none:
            break
        }
        // While the panel is lifted its picture stands for it.
        if ghost != nil { handleShown = false }
        handleArea.isHidden = !handleShown
        tabArea.isHidden = !tabShown
        updateAccessibility()
        // A touch on chrome that went away ends; a lifted panel stays with the finger.
        if tracked != nil, ghost == nil, trackingTab ? !tabShown : !handleShown { cancelTouch() }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        [handleArea, tabArea].contains { !$0.isHidden && $0.frame.contains(point) } ? self : nil
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard tracked == nil, let touch = touches.first else { return }
        let point = touch.location(in: self)
        if !tabArea.isHidden, tabArea.frame.contains(point) {
            tracked = touch
            trackingTab = true
            tabStart = point
            return
        }
        guard !handleArea.isHidden, handleArea.frame.contains(point) else { return }
        tracked = touch
        trackingTab = false
        gesture.begin(at: point, time: touch.timestamp)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        ticker = link
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch), !trackingTab else { return }
        for sample in event?.coalescedTouches(for: touch) ?? [touch] {
            if gesture.move(to: sample.location(in: self), time: sample.timestamp) { lift() }
        }
        follow()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        let point = touch.location(in: self)
        if trackingTab {
            endTracking()
            if let side = launcher?.bubbles.side,
               LauncherSlideOver.tabReveals(translationX: point.x - tabStart.x, side: side) { reveal() }
            return
        }
        let outcome = gesture.end(at: point, time: touch.timestamp)
        endTracking()
        finish(outcome)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        cancelTouch()
    }

    /// Ends a touch on the chrome; a lifted panel goes back where it was.
    func cancelTouch() {
        guard tracked != nil else { return }
        let outcome = trackingTab ? .cancel : gesture.cancel()
        endTracking()
        finish(outcome)
    }

    @objc private func tick(_ link: CADisplayLink) {
        if gesture.tick(at: CACurrentMediaTime()) { lift() }
    }

    private func endTracking() {
        tracked = nil
        trackingTab = false
        ticker?.invalidate()
        ticker = nil
    }

    // MARK: What a gesture does

    private func finish(_ outcome: LauncherSlideOverGesture.Outcome) {
        guard let launcher else { return }
        switch outcome {
        case let .switchBubble(direction):
            switchBubble(direction)
        case .putAway:
            launcher.bubble(.collapse)
        case let .drop(x):
            // Only a panel Android was asked to lift goes down.
            guard ghost != nil else { break }
            let side = LauncherSlideOver.side(forDropAt: x, on: guest)
            launcher.bubble(.drop(side))
            settleGhost(at: side)
        case .cancel:
            break
        }
    }

    private func switchBubble(_ direction: LauncherSwitch) {
        guard let launcher, let target = launcher.bubbles.target(of: direction) else { return }
        launcher.bubble(.show(key: target.key))
        // The handle nods the way the swipe went.
        let nudge: CGFloat = direction == .previous ? 10 : -10
        UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut]) {
            self.handlePill.transform = CGAffineTransform(translationX: nudge, y: 0)
        } completion: { _ in
            UIView.animate(withDuration: 0.2) { self.handlePill.transform = .identity }
        }
    }

    private func reveal() {
        guard let launcher, let key = launcher.bubbles.selected ?? launcher.bubbles.bubbles.first?.key else { return }
        launcher.bubble(.show(key: key))
    }

    /// The panel lifts: its picture takes its place and Android hides it.
    private func lift() {
        guard ghost == nil, let launcher, let key = launcher.bubbles.selected else { return }
        liftedFrame = panelFrame
        let holder = UIView(frame: panelFrame)
        holder.isUserInteractionEnabled = false
        holder.layer.shadowColor = UIColor.black.cgColor
        holder.layer.shadowOpacity = 0.3
        holder.layer.shadowRadius = 18
        holder.layer.shadowOffset = CGSize(width: 0, height: 6)
        if let container = launcher.displayView?.superview,
           let picture = container.resizableSnapshotView(from: convert(panelFrame, to: container),
                                                         afterScreenUpdates: false, withCapInsets: .zero) {
            picture.frame = holder.bounds
            picture.layer.cornerRadius = Self.ghostCorner
            picture.layer.cornerCurve = .continuous
            picture.layer.masksToBounds = true
            holder.addSubview(picture)
        } else {
            holder.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.6)
            holder.layer.cornerRadius = Self.ghostCorner
        }
        addSubview(holder)
        ghost = holder
        handleArea.isHidden = true
        UIView.animate(withDuration: 0.18) { holder.transform = CGAffineTransform(scaleX: 1.03, y: 1.03) }
        launcher.bubble(.drag(key: key))
    }

    private static let ghostCorner: CGFloat = 16

    /// The picture follows the finger sideways.
    private func follow() {
        guard let ghost, gesture.phase == .moving else { return }
        ghost.transform = CGAffineTransform(translationX: gesture.translation.x, y: 0).scaledBy(x: 1.03, y: 1.03)
    }

    /// The picture goes down at `side`, where Android shows the panel again, and fades.
    private func settleGhost(at side: LauncherBubbles.Side) {
        guard let ghost else { return }
        self.ghost = nil
        let lifted = liftedFrame
        let mirrored = CGRect(x: guest.minX + guest.maxX - lifted.maxX, y: lifted.minY,
                              width: lifted.width, height: lifted.height)
        let wasLeft = lifted.midX < guest.midX
        let target = (side == .left) == wasLeft ? lifted : mirrored
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            ghost.transform = .identity
            ghost.frame = target
        } completion: { _ in
            UIView.animate(withDuration: 0.2, delay: 0.15) { ghost.alpha = 0 } completion: { _ in
                ghost.removeFromSuperview()
            }
        }
    }

    // MARK: Accessibility

    private func updateAccessibility() {
        guard let launcher else { return }
        let bubbles = launcher.bubbles
        handleArea.accessibilityLabel = bubbles.selectedBubble.map(\.label) ?? String(localized: "Slide Over")
        guard let key = bubbles.selected else {
            handleArea.accessibilityCustomActions = nil
            return
        }
        let other: LauncherBubbles.Side = bubbles.side == .left ? .right : .left
        handleArea.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Put Away")) { [weak self] _ in
                self?.launcher?.bubble(.collapse)
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Move to Other Side")) { [weak self] _ in
                self?.launcher?.bubble(.drag(key: key))
                self?.launcher?.bubble(.drop(other))
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Full Screen")) { [weak self] _ in
                self?.launcher?.bubble(.fullscreen(key: key))
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Close")) { [weak self] _ in
                self?.launcher?.bubble(.dismiss(key: key))
                return true
            },
        ]
    }
}

/// The handle's or the tab's area: the element VoiceOver reads for it, which
/// the swipes of an adjustable element and a double tap reach.
private final class LauncherSlideOverArea: UIView {
    var increment: () -> Void = {}
    var decrement: () -> Void = {}
    var activate: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func accessibilityIncrement() {
        increment()
    }

    override func accessibilityDecrement() {
        decrement()
    }

    override func accessibilityActivate() -> Bool {
        guard let activate else { return false }
        activate()
        return true
    }
}
