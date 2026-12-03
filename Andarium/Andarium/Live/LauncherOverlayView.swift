// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// The native launcher's views over the guest's display, a subview of it
/// that covers it and takes no touch of its own but these: in gesture
/// navigation, every touch that starts in the bottom gesture inset, which
/// Android never sees (`LauncherGesture`); the multitasking cards while
/// they show (`LauncherOverviewView`); a large screen's navigation bar,
/// which it draws (`LauncherBarView`); and Slide Over's handle and tab in
/// tablet mode (`LauncherSlideOverView`). In three-button navigation the cards
/// leave the navigation bar to Android, or to the bar drawn here. The parts it
/// takes are reserved on the display, so a region showing through the frame
/// there does not take them instead.
final class LauncherOverlayView: UIView {
    private weak var launcher: NativeLauncher?
    private var gesture = LauncherGesture()
    private weak var tracked: UITouch?
    private var ticker: CADisplayLink?
    private var drag: LauncherFrameDrag?
    private var overview: LauncherOverviewView?
    private var barView: LauncherBarView?
    private let slideOver: LauncherSlideOverView
    /// PC mode's menu of every app, over a layer that closes it at a touch beside it.
    private var appMenu: LauncherAppMenuView?
    private var appMenuShade: UIView?
    /// The bottom gesture inset, in this view's points.
    private var band = CGRect.zero

    init(launcher: NativeLauncher) {
        self.launcher = launcher
        slideOver = LauncherSlideOverView(launcher: launcher)
        super.init(frame: .zero)
        backgroundColor = .clear
        isMultipleTouchEnabled = false
        addSubview(slideOver)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The gesture bar takes the bottom of the screen: not in PC mode, whose
    /// taskbar has the buttons.
    private var gestures: Bool {
        guard let launcher else { return false }
        return launcher.home.navigation == .gestures && launcher.connectedToGuest && launcher.bar?.kind != .taskbar
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stateChanged()
    }

    /// The navigation mode, the inset or the connection changed.
    func stateChanged() {
        guard let launcher, let screen = launcher.displayView else { return }
        let guest = screen.guestScreenRect.map { convert($0, from: screen) } ?? bounds
        let inset = max(launcher.bottomInset, Self.leastBand)
        band = CGRect(x: guest.minX, y: guest.maxY - inset, width: guest.width, height: inset)
        if let overview {
            // The cards leave the bar of three buttons (Android's, or one drawn here) and the taskbar.
            overview.frame = gestures ? bounds : CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width,
                                                       height: max(0, band.minY - bounds.minY))
            overview.guestScreen = guest
            overview.bottomInset = gestures ? inset : 0
        }
        var reserved: [CGRect] = []
        if gestures { reserved.append(band) }
        if let status = launcher.statusBand {
            reserved.append(CGRect(x: guest.minX, y: guest.minY, width: guest.width, height: status))
        }
        if let overview { reserved.append(overview.frame) }
        let placedBar = placeBar(in: guest, screen: screen)
        if let bar = placedBar, bar.takesTouches { reserved.append(bar.frame) }
        // Slide Over's panel stands above the bar, or the gesture inset.
        slideOver.frame = bounds
        slideOver.update(screen: screen, guest: guest,
                         floor: min(placedBar?.frame.minY ?? guest.maxY, gestures ? band.minY : guest.maxY),
                         overCards: overview != nil)
        reserved.append(contentsOf: slideOver.touchRects)
        if appMenu != nil, barView?.appMenuAnchor == nil { hideAppMenu() }
        if let appMenu, let shade = appMenuShade {
            shade.frame = bounds
            appMenu.frame = appMenuFrame(in: guest)
            reserved.append(bounds)
        }
        screen.reservedTouchRects = reserved.map { screen.convert($0, from: self) }
    }

    /// The navigation bar the guest leaves to the host, at the bottom of its
    /// screen, while it shows; nil while there is none.
    private func placeBar(in guest: CGRect, screen: GuestMetalView) -> LauncherBarView? {
        guard let launcher, let bar = launcher.bar, bar.drawn, launcher.connectedToGuest,
              let height = screen.viewRect(forGuestPixels: CGRect(x: 0, y: 0, width: 1, height: bar.height))?.height
        else {
            barView?.removeFromSuperview()
            barView = nil
            return nil
        }
        let view = barView ?? LauncherBarView(launcher: launcher)
        if view.superview !== self { addSubview(view) }
        barView = view
        view.frame = CGRect(x: guest.minX, y: guest.maxY - height, width: guest.width, height: height)
        view.bar = bar
        view.overCards = overview != nil
        return view
    }

    /// The thinnest band the bar takes, in points.
    private static let leastBand: CGFloat = 20

    func tasksChanged() {
        overview?.reload()
        barView?.tasksChanged()
    }

    func appsChanged() {
        appMenu?.reload()
    }

    func connectionLost() {
        cancelGesture()
        slideOver.cancelTouch()
        hideOverview(animated: false)
        hideAppMenu()
    }

    // MARK: PC mode's app menu

    func toggleAppMenu() {
        if appMenu != nil {
            hideAppMenu()
            return
        }
        guard let launcher, barView?.appMenuAnchor != nil else { return }
        let shade = UIView()
        shade.backgroundColor = .clear
        shade.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tappedBesideAppMenu)))
        let menu = LauncherAppMenuView(launcher: launcher)
        if let barView { insertSubview(shade, belowSubview: barView) } else { addSubview(shade) }
        addSubview(menu)
        appMenuShade = shade
        appMenu = menu
        stateChanged()
        UIAccessibility.post(notification: .screenChanged, argument: menu)
    }

    func hideAppMenu() {
        appMenu?.removeFromSuperview()
        appMenuShade?.removeFromSuperview()
        let wasShown = appMenu != nil
        appMenu = nil
        appMenuShade = nil
        if wasShown { stateChanged() }
    }

    @objc private func tappedBesideAppMenu() {
        hideAppMenu()
    }

    /// The menu stands on the taskbar above its button.
    private func appMenuFrame(in guest: CGRect) -> CGRect {
        guard let barView, let anchor = barView.appMenuAnchor else { return .zero }
        let button = convert(anchor, from: barView)
        let width = min(340, guest.width - 16)
        let height = min(520, max(160, barView.frame.minY - guest.minY - 60))
        let x = min(max(guest.minX + 8, button.minX), guest.maxX - width - 8)
        return CGRect(x: x, y: barView.frame.minY - height - 8, width: width, height: height)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if gestures, band.contains(point) { return self }
        if let hit = slideOver.hitTest(convert(point, to: slideOver), with: event) { return hit }
        if let barView, barView.frame.contains(point), let hit = barView.hitTest(convert(point, to: barView), with: event) {
            return hit
        }
        if let appMenu, let shade = appMenuShade {
            return appMenu.frame.contains(point) ? appMenu.hitTest(convert(point, to: appMenu), with: event) : shade
        }
        if let overview, overview.frame.contains(point) {
            return overview.hitTest(convert(point, to: overview), with: event) ?? overview
        }
        return nil
    }

    // MARK: The cards

    func showOverview() {
        guard overview == nil, let launcher else { return }
        let view = LauncherOverviewView(launcher: launcher) { [weak self] closing in
            // A late call of cards that closed already leaves newer ones open.
            guard self?.overview === closing else { return }
            self?.hideOverview(animated: true)
        }
        overview = view
        insertSubview(view, at: 0)
        stateChanged()
        view.reload()
        view.appear()
        launcher.overviewDidChange(shown: true)
    }

    func hideOverview(animated: Bool) {
        guard let view = overview else { return }
        overview = nil
        stateChanged()
        launcher?.overviewDidChange(shown: false)
        guard animated else { return view.removeFromSuperview() }
        UIView.animate(withDuration: 0.2) { view.alpha = 0 } completion: { _ in view.removeFromSuperview() }
    }

    // MARK: The gesture bar

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard tracked == nil, let touch = touches.first, gestures, let launcher else { return }
        tracked = touch
        gesture.begin(at: touch.location(in: self), time: touch.timestamp)
        // The frame of the task in front, before the drag moves it.
        if overview == nil, !launcher.home.visible, let task = launcher.tasks.foregroundTask {
            launcher.capture(task.id)
        }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        ticker = link
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        for sample in event?.coalescedTouches(for: touch) ?? [touch] {
            gesture.move(to: sample.location(in: self), time: sample.timestamp)
        }
        follow()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        let outcome = gesture.end(at: touch.location(in: self), time: touch.timestamp)
        endTracking()
        finish(outcome)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = tracked, touches.contains(touch) else { return }
        cancelGesture()
    }

    @objc private func tick(_ link: CADisplayLink) {
        gesture.tick(at: CACurrentMediaTime())
        follow()
    }

    private func endTracking() {
        tracked = nil
        ticker?.invalidate()
        ticker = nil
    }

    private func cancelGesture() {
        guard tracked != nil || drag != nil else { return }
        gesture.cancel()
        endTracking()
        finish(.cancel)
    }

    /// The frame follows the finger once the gesture has a direction; over
    /// the cards, only a swipe up does anything.
    private func follow() {
        guard overview == nil, let launcher else { return }
        switch gesture.phase {
        case .vertical, .horizontal:
            if drag == nil, let screen = launcher.displayView, let snapshot = screen.snapshotShownFrame() {
                let made = LauncherFrameDrag(snapshot: snapshot, frame: bounds,
                                             dark: traitCollection.userInterfaceStyle == .dark)
                addSubview(made)
                drag = made
                launcher.gestureDidChange(moving: true)
            }
            drag?.follow(translation: gesture.translation, progress: gesture.progress, holding: gesture.holding,
                         vertical: gesture.phase == .vertical)
        case .idle, .pending:
            break
        }
    }

    private func finish(_ outcome: LauncherGesture.Outcome) {
        guard let launcher else { return }
        let drag = self.drag
        self.drag = nil
        defer { if drag != nil { launcher.gestureDidChange(moving: false) } }
        if overview != nil {
            if outcome == .home {
                launcher.goHome()
                hideOverview(animated: true)
            }
            drag?.removeFromSuperview()
            return
        }
        switch outcome {
        case .home where launcher.home.visible:
            launcher.closeHomePanels()
            drag?.restore()
        case .home:
            launcher.goHome()
            drag?.leave(toward: CGPoint(x: bounds.midX, y: bounds.maxY * 0.6))
        case .overview:
            showOverview()
            if let drag, let card = overview?.focusedCardFrame() {
                bringSubviewToFront(drag)
                drag.settle(into: convert(card, from: overview))
            } else {
                drag?.removeFromSuperview()
            }
        case let .switchTask(direction):
            if let target = launcher.tasks.target(of: direction) {
                launcher.bringToFront(target)
                drag?.slide(right: direction == .previous)
            } else {
                drag?.restore()
            }
        case .cancel:
            drag?.restore()
        }
    }
}

/// The guest's frame as the gesture bar drags it: a snapshot over Home's
/// background, shrinking as it goes up and moving with the finger.
private final class LauncherFrameDrag: UIView {
    private let snapshot: UIView
    private let backdrop = UIView()

    init(snapshot: UIView, frame: CGRect, dark: Bool) {
        self.snapshot = snapshot
        super.init(frame: frame)
        isUserInteractionEnabled = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.frame = bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.backgroundColor = dark ? UIColor(white: 0.04, alpha: 1) : UIColor(white: 0.2, alpha: 1)
        backdrop.alpha = 0
        addSubview(backdrop)
        snapshot.frame = bounds
        snapshot.layer.cornerCurve = .continuous
        snapshot.layer.masksToBounds = true
        addSubview(snapshot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func follow(translation: CGPoint, progress: Double, holding: Bool, vertical: Bool) {
        if vertical {
            let shrink = holding ? 0.55 : max(0.5, 1 - 0.4 * progress)
            let lift = min(0, translation.y) * 0.5
            let options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
            UIView.animate(withDuration: holding ? 0.18 : 0, delay: 0, options: options) {
                self.snapshot.transform = CGAffineTransform(translationX: translation.x * 0.3, y: lift)
                    .scaledBy(x: shrink, y: shrink)
                self.snapshot.layer.cornerRadius = 40 * (1 - shrink) / 0.5
                self.backdrop.alpha = min(1, progress * 1.5)
            }
        } else {
            snapshot.transform = CGAffineTransform(translationX: translation.x, y: 0)
            backdrop.alpha = min(1, abs(translation.x) / bounds.width * 2)
        }
    }

    /// Home: the frame shrinks away.
    func leave(toward point: CGPoint) {
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseIn]) {
            self.snapshot.center = point
            self.snapshot.transform = CGAffineTransform(scaleX: 0.15, y: 0.15)
            self.snapshot.alpha = 0
        } completion: { _ in
            UIView.animate(withDuration: 0.15) { self.alpha = 0 } completion: { _ in self.removeFromSuperview() }
        }
    }

    /// The cards: the frame becomes the card of its task.
    func settle(into card: CGRect) {
        backdrop.isHidden = true
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0) {
            self.snapshot.transform = .identity
            self.snapshot.frame = card
            self.snapshot.layer.cornerRadius = LauncherOverviewView.cardCorner
        } completion: { _ in
            self.removeFromSuperview()
        }
    }

    /// Another task: the frame goes off the side it was swiped toward.
    func slide(right: Bool) {
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.snapshot.transform = CGAffineTransform(translationX: (right ? 1 : -1) * self.bounds.width, y: 0)
        } completion: { _ in
            UIView.animate(withDuration: 0.12) { self.alpha = 0 } completion: { _ in self.removeFromSuperview() }
        }
    }

    /// Back to what was shown.
    func restore() {
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            self.snapshot.transform = .identity
            self.snapshot.layer.cornerRadius = 0
            self.backdrop.alpha = 0
        } completion: { _ in
            self.removeFromSuperview()
        }
    }
}
