// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// The native launcher's views over the guest's display, a subview of it
/// that covers it and takes no touch of its own but these: in gesture
/// navigation, every swipe that starts in the bottom gesture inset
/// (`LauncherGesture`; until a touch there is one it is Android's as well, so
/// that a button of an application's under the bar can be tapped), and there
/// on the device's keyboard a swipe (`KeyboardSwipes`); the multitasking cards while
/// they show (`LauncherOverviewView`); a large screen's navigation bar,
/// which it draws (`LauncherBarView`); and Slide Over's handle and tab in
/// tablet mode (`LauncherSlideOverView`). In three-button navigation the cards
/// leave the navigation bar to Android, or to the bar drawn here. The parts it
/// takes are reserved on the display, so a region showing through the frame
/// there does not take them instead; so are, for the guest, Android's status
/// bar and three-button navigation bar over Home, where the frame between
/// their icons is transparent, and Slide Over's panel. Its coordinates are
/// those of Android's picture, which `LauncherOverlayFrame` turns it to.
final class LauncherOverlayView: UIView, KeyboardSwipeTaking {
    private weak var launcher: NativeLauncher?
    private var gesture = LauncherGesture()
    private weak var tracked: UITouch?
    /// The touches of the bar that Android has as well.
    private var passed = Set<UITouch>()
    private var ticker: CADisplayLink?
    /// The app's card as a swipe, an opening or Home moves it.
    private var motion: LauncherMotionView?
    /// Whether an app opens, closes or follows a swipe.
    var inMotion: Bool { motion != nil }
    /// What the display showed as the finger went down, for a swipe's card.
    private var shown: UIView?
    /// The device's keyboard while a swipe that began on it goes, and until
    /// the app it was over is back.
    private var keyboard: LauncherHeldKeyboard?
    /// Whether the swipe was holding at its last move, for the haptic as it begins.
    private var held = false
    private let haptics = InterfaceImpact { !HapticsLaunch.silences(in: ProcessInfo.processInfo.environment) }
    private var overview: LauncherOverviewView?
    private var barView: LauncherBarView?
    private let slideOver: LauncherSlideOverView
    /// PC mode's menu of every app, over a layer that closes it at a touch beside it.
    private var appMenu: LauncherAppMenuView?
    private var appMenuShade: UIView?
    /// The edit mode's buttons over Android's status bar.
    private var strip: LauncherEditStrip?
    /// The bottom gesture inset, in this view's points.
    private var band = CGRect.zero
    /// The quarter turns its frame gives it: Android's picture's.
    private(set) var turns = 0

    init(launcher: NativeLauncher) {
        self.launcher = launcher
        slideOver = LauncherSlideOverView(launcher: launcher)
        super.init(frame: .zero)
        backgroundColor = .clear
        isMultipleTouchEnabled = true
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
        // A motion made for other bounds ends.
        if let motion, motion.frame != bounds { endMotion() }
        stateChanged()
    }

    /// Its frame turned it: a motion made for the picture before ends, and
    /// what it takes moves with the picture.
    func turned(_ quarterTurns: Int) {
        guard quarterTurns != turns else { return stateChanged() }
        turns = quarterTurns
        cancelGesture()
        endMotion()
        hideAppMenu()
        stateChanged()
    }

    /// What the display shows now, upright in this view's points: a copy of
    /// the display, turned back as this view is turned.
    private func copyShown() -> UIView? {
        guard let copy = launcher?.displayView?.snapshotShownFrame() else { return nil }
        return turns == 0 ? copy : LauncherTurnedCopy(copy, turns: turns)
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
        if let navigation = launcher.navigationBand {
            reserved.append(CGRect(x: guest.minX, y: guest.maxY - navigation, width: guest.width, height: navigation))
        }
        if let overview { reserved.append(overview.frame) }
        strip?.place(over: guest, height: launcher.homeModel.insets.top)
        let placedBar = placeBar(in: guest, screen: screen)
        if let bar = placedBar, bar.takesTouches { reserved.append(bar.frame) }
        // Slide Over's panel stands above the bar, or the gesture inset.
        slideOver.frame = bounds
        slideOver.update(screen: screen, guest: guest,
                         floor: min(placedBar?.frame.minY ?? guest.maxY, gestures ? band.minY : guest.maxY),
                         overCards: overview != nil)
        reserved.append(contentsOf: slideOver.touchRects)
        reserved.append(contentsOf: slideOver.guestRects)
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

    /// Home's edit mode came or went, and the strip for it with it.
    func editingChanged() {
        guard let launcher else { return }
        if launcher.homeModel.showsStrip {
            guard strip == nil else { return }
            let strip = LauncherEditStrip(model: launcher.homeModel)
            self.strip = strip
            addSubview(strip)
            stateChanged()
            strip.alpha = 0
            UIView.animate(withDuration: 0.2) { strip.alpha = 1 }
        } else if let strip {
            self.strip = nil
            UIView.animate(withDuration: 0.2) { strip.alpha = 0 } completion: { _ in strip.removeFromSuperview() }
        }
    }

    func appsChanged() {
        appMenu?.reload()
    }

    func connectionLost() {
        cancelGesture()
        endMotion()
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
        if let strip, strip.frame.contains(point) {
            return strip.hitTest(convert(point, to: strip), with: event) ?? strip
        }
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

    /// Shows the cards, faded in unless a motion covers the screen
    /// (`animated` false), with a tablet's dock in them.
    func showOverview(animated: Bool = true) {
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
        view.appear(animated: animated)
        launcher.overviewDidChange(shown: true)
        launcher.dockJoinsCards(view)
    }

    /// The cards wait for the task beside `task`, which goes at `position`
    /// of Android's split screen (a request of the task's own).
    func chooseSplit(for task: LauncherTask, at position: LauncherSplitPosition) {
        overview?.chooseSplit(for: task, at: position)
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
        guard gestures else { return }
        if tracked == nil, let touch = touches.first {
            begin(touch, at: touch.location(in: self), time: touch.timestamp)
        }
        // Another finger beside it is Android's alone.
        if gesture.leavesTouchToAndroid, overview == nil, motion == nil { pass(touches, with: event) }
    }

    /// Android has `touches`, which begin, as if they were the display's.
    private func pass(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let screen = launcher?.displayView else { return }
        passed.formUnion(touches)
        screen.touchesBegan(touches, with: event)
    }

    /// The touches are a swipe's now, or the bar's no more: Android's
    /// applications hear that theirs were taken away, and do nothing of a tap.
    private func takeBack(with event: UIEvent? = nil) {
        guard !passed.isEmpty else { return }
        let taken = passed
        passed.removeAll()
        launcher?.displayView?.touchesCancelled(taken, with: event)
    }

    /// A swipe of `touch`, from `point`; one that began on the device's
    /// keyboard, in `window`, holds it.
    private func begin(_ touch: UITouch, at point: CGPoint, time: TimeInterval, on window: UIWindow? = nil) {
        guard let launcher else { return }
        tracked = touch
        let guest = guestRect
        gesture.track = LauncherGestureTrack(dockStage: overview == nil && launcher.dockStage, size: guest.size)
        // A finger catches an app springing back to full size where it is,
        // and a dock left out goes on from out; any other motion still
        // covering the guest ends at once.
        var caught: CGPoint?
        if let motion, motion.catchable, overview == nil {
            caught = gesture.track.caught(motion.stop(), in: guest, dockShown: launcher.dockShown)
        } else {
            endMotion()
            if gesture.track.dockStage, launcher.dockShown { caught = CGPoint(x: 0, y: gesture.track.cardStart) }
        }
        gesture.begin(at: point, time: time, caught: caught)
        held = false
        if motion == nil, overview == nil {
            // The frame of the task in front, before the swipe moves it.
            if !launcher.home.visible, let task = launcher.tasks.foregroundTask { launcher.capture(task.id) }
            shown = copyShown()
        }
        if let window, keyboard == nil {
            keyboard = LauncherHeldKeyboard(window, of: touch, under: self)
            if let copy = shown {
                // A copy of the display takes no views of its own.
                let app = UIView(frame: copy.frame)
                app.addSubview(copy)
                shown = app
            }
        }
        haptics.prepare()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        ticker = link
    }

    /// A swipe up from the keyboard's foot is the gesture bar's, which the
    /// keyboard lies over.
    func takeKeyboardSwipe(_ touch: UITouch, from start: CGPoint, at time: TimeInterval, on keyboard: UIWindow) -> Bool {
        guard tracked == nil, gestures, turns == 0 else { return false }
        begin(touch, at: start, time: time, on: keyboard)
        return true
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = tracked, touches.contains(touch) {
            for sample in event?.coalescedTouches(for: touch) ?? [touch] {
                gesture.move(to: sample.location(in: self), time: sample.timestamp)
            }
            if !gesture.leavesTouchToAndroid { takeBack(with: event) }
            follow()
        }
        let moving = passed.intersection(touches)
        if !moving.isEmpty { launcher?.displayView?.touchesMoved(moving, with: event) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = tracked, touches.contains(touch) {
            // The last move may be the one that makes it a swipe.
            gesture.move(to: touch.location(in: self), time: touch.timestamp)
            if !gesture.leavesTouchToAndroid { takeBack(with: event) }
            let outcome = gesture.end(at: touch.location(in: self), time: touch.timestamp)
            endTracking()
            finish(outcome)
        }
        let ending = passed.intersection(touches)
        passed.subtract(ending)
        if !ending.isEmpty { launcher?.displayView?.touchesEnded(ending, with: event) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let ending = passed.intersection(touches)
        passed.subtract(ending)
        if !ending.isEmpty { launcher?.displayView?.touchesCancelled(ending, with: event) }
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
        takeBack()
        guard tracked != nil else { return }
        gesture.cancel()
        endTracking()
        finish(.cancel)
    }

    /// The guest's screen in this view's points.
    private var guestRect: CGRect {
        guard let screen = launcher?.displayView else { return bounds }
        return screen.guestScreenRect.map { convert($0, from: screen) } ?? bounds
    }

    private var dark: Bool { traitCollection.userInterfaceStyle == .dark }

    /// What shows follows the finger (`LauncherGestureTrack`): on a large
    /// screen the dock first, then the app shrinking toward its card, its
    /// foot under the finger; sideways, the app and the task it goes to side
    /// by side. Over the cards only a swipe up does anything.
    private func follow() {
        guard overview == nil, let launcher else { return }
        switch gesture.phase {
        case .vertical:
            if gesture.track.dockStage { launcher.revealDock(gesture.dock) }
            // A pause that would open the cards is felt, as on iOS.
            if gesture.holding, !held { haptics.occur() }
            held = gesture.holding
            guard gesture.card > 0 || motion != nil, let motion = swipeMotion() else { return }
            motion.show(card: gesture.track.frame(distance: gesture.distance, sideways: gesture.sideways,
                                                  in: motion.screen),
                        progress: gesture.card)
        case .horizontal:
            guard let motion = swipeMotion() else { return }
            motion.slide(by: CGFloat(gesture.sideways)) { [weak self] fromLeft in
                guard let self, let task = launcher.tasks.target(of: fromLeft ? .previous : .next) else { return nil }
                return self.card(of: task)
            }
        case .idle, .pending:
            break
        }
    }

    /// The motion of a swipe, made the first time the app moves: a card of
    /// what showed as the finger went down, over Home where Home's view is
    /// free to lend. SystemUI's shade over the app is not the app's: its
    /// card is then the app's last frame before the shade came.
    private func swipeMotion() -> LauncherMotionView? {
        if let motion { return motion }
        guard let launcher, let copy = shown else { return nil }
        let guest = guestRect
        let task = launcher.tasks.foregroundTask
        let card: LauncherMotionCard
        if launcher.home.shade, let task {
            card = self.card(of: task)
        } else {
            card = LauncherMotionCard(content: copy, size: bounds.size, screen: guest,
                                      icon: launcher.icon(for: task?.component))
        }
        let made = LauncherMotionView(frame: bounds, screen: guest, card: card, dark: dark)
        // A phone's Home is upright: behind a turned picture it would not be.
        // The app's icon is out of it while the card, which becomes it, is
        // the app.
        if turns == 0, let home = launcher.lendableHome {
            if card.hasIcon { launcher.leaveOutCloseIcon(true) }
            made.lend(home)
        }
        addSubview(made)
        // The keyboard over the app goes with it.
        if made.card.shows(copy) { keyboard?.join(copy) }
        motion = made
        launcher.gestureDidChange(moving: true)
        return made
    }

    /// A card of `task`: its last frame, or its icon on a plain screen.
    private func card(of task: LauncherTask) -> LauncherMotionCard {
        let size = guestRect.size
        let screen = CGRect(origin: .zero, size: size)
        let icon = launcher?.icon(for: task.component)
        if let thumbnail = launcher?.thumbnail(for: task) {
            let image = UIImageView(image: thumbnail)
            image.contentMode = .scaleAspectFill
            image.clipsToBounds = true
            return LauncherMotionCard(content: image, size: size, screen: screen, icon: icon)
        }
        return LauncherMotionCard(content: LauncherMotionCard.splash(size: size, icon: icon, dark: dark), size: size,
                                  screen: screen, icon: icon)
    }

    /// What the release does (`LauncherGesture.outcome`), the motion going
    /// on from where the finger left it with the finger's velocity.
    private func finish(_ outcome: LauncherGesture.Outcome) {
        guard let launcher else { return }
        let velocity = gesture.release?.velocity ?? .zero
        let dockStage = gesture.track.dockStage
        held = false
        defer { shown = nil }
        if overview != nil {
            if outcome == .home {
                putKeyboardAway(.sliding)
                launcher.goHome()
                hideOverview(animated: true)
            }
            endMotion()
            giveKeyboardBack()
            return
        }
        // The app comes back with its keyboard (`motionEnded`), or without a
        // motion has it now; anything else puts the keyboard away.
        defer { if motion == nil { giveKeyboardBack() } }
        switch outcome {
        case .home where launcher.home.visible:
            putKeyboardAway(.sliding)
            launcher.homeAgain()
            settleBack(velocity: velocity)
        case .home:
            goHome(velocity: velocity)
            putKeyboardAway(.withCard)
            if dockStage {
                if let motion { launcher.leaveDock(to: motion) } else { launcher.settleDock(shown: false) }
            }
        case .overview:
            // The cards have the dock in them.
            if dockStage { launcher.settleDock(shown: true) }
            openCards(velocity: velocity)
            putKeyboardAway(.fading)
        case .dock:
            putKeyboardAway(.sliding)
            launcher.settleDock(shown: true)
            settleBack(velocity: velocity)
        case let .switchTask(direction):
            if dockStage { launcher.settleDock(shown: false) }
            switchTask(direction, velocity: velocity)
        case .cancel:
            if dockStage { launcher.settleDock(shown: false) }
            settleBack(velocity: velocity)
        }
    }

    private func giveKeyboardBack() {
        keyboard?.giveBack()
        keyboard = nil
    }

    private func putKeyboardAway(_ leaving: LauncherHeldKeyboard.Leaving) {
        keyboard?.putAway(from: self, leaving: leaving)
        keyboard = nil
    }

    /// The app springs back to full size; a finger may catch it on the way.
    private func settleBack(velocity: CGPoint) {
        guard let motion else { return }
        let from = motion.card.frame
        let sideways = abs(from.midX - motion.screen.midX) > abs(from.maxY - motion.screen.maxY)
        let relative = sideways
            ? LauncherSpring.relativeVelocity(Double(velocity.x), from: Double(from.midX), to: Double(motion.screen.midX))
            : LauncherSpring.relativeVelocity(Double(velocity.y), from: Double(from.maxY), to: Double(motion.screen.maxY))
        motion.settle(to: motion.screen, progress: 0, spring: .settle, velocity: relative, catchable: true) {
            [weak self, weak motion] in self?.motionEnded(motion)
        }
    }

    /// Home: the app goes onto its icon on Home's page or dock in front, for
    /// one app's scene, or shrinks away into the middle of the screen; what
    /// Home showed covers the guest until its Home shows, with SystemUI's
    /// shade, which Android's Home closes, gone.
    private func goHome(velocity: CGPoint, lentNow: Bool = false) {
        guard let launcher else { return }
        guard let motion = swipeMotion() else {
            launcher.goHome()
            return
        }
        // Home's view is lent and in the window: its icon's frame is now.
        // An app turned from Home's way goes into the middle.
        let anchor = turns == 0 ? launcher.closeAnchor(in: self) : nil
        let target = LauncherZoom.anchor(icon: anchor, in: motion.screen)
        motion.freezeBehind(render: lentNow)
        launcher.goHome(hostMotion: true)
        let relative = LauncherSpring.relativeVelocity(Double(velocity.y), from: Double(motion.card.frame.midY),
                                                       to: Double(target.midY))
        let done: () -> Void = { [weak self, weak motion, weak launcher] in
            // The card is on its icon: Home's own takes its place under it.
            launcher?.leaveOutCloseIcon(false)
            self?.cover(motion) { launcher.map { $0.homeRegionShown && !$0.home.shade } ?? true }
        }
        if let anchor {
            motion.zoom(onto: target, closing: true, corner: anchor.width * LauncherZoom.iconCornerShare,
                        spring: .home, velocity: relative, completion: done)
        } else {
            motion.settle(to: target, progress: 0, corner: LauncherMotionView.corner, alpha: 0,
                          spring: .home, velocity: relative, catchable: false, completion: done)
        }
    }

    /// The cards: the app becomes the card of its task.
    private func openCards(velocity: CGPoint) {
        guard let launcher else { return }
        launcher.showOverviewFromGesture()
        guard let motion else { return }
        guard let card = overview?.focusedCardFrame() else { return settleBack(velocity: velocity) }
        let target = convert(card, from: overview)
        motion.clearBehind()
        bringSubviewToFront(motion)
        let relative = LauncherSpring.relativeVelocity(Double(velocity.y), from: Double(motion.card.frame.midY),
                                                       to: Double(target.midY))
        motion.settle(to: target, progress: 1, corner: LauncherOverviewView.cardCorner, spring: .cards,
                      velocity: relative, catchable: false) { [weak self, weak motion] in self?.motionEnded(motion) }
    }

    /// The previous or next task takes the screen from the side it was
    /// swiped from, and covers the guest until it is in front.
    private func switchTask(_ direction: LauncherSwitch, velocity: CGPoint) {
        guard let launcher else { return }
        guard let target = launcher.tasks.target(of: direction) else { return settleBack(velocity: velocity) }
        launcher.bringToFront(target, hostMotion: true)
        putKeyboardAway(.withCard)
        guard let motion else { return }
        let slid = motion.slideAway(spring: .switchTask, velocity: velocity.x) { [weak self, weak motion, weak launcher] in
            self?.cover(motion) { launcher?.tasks.foreground == target.id }
        }
        if !slid { motionEnded(motion) }
    }

    /// The motion's last frame covers the guest until `ready`, and then
    /// fades. The guest's own animation, where it plays one, begins with
    /// `ready` and is given the time it runs.
    private func cover(_ motion: LauncherMotionView?, until ready: @escaping () -> Bool) {
        guard let motion, let launcher else { return }
        motion.cover(until: ready,
                     allowance: launcher.offersMotion ? LauncherMotionTiming.frameLag : LauncherMotionTiming.guestAnimation,
                     longest: LauncherMotionTiming.longestWait, fade: LauncherMotionTiming.fade) {
            [weak self, weak motion] in self?.motionEnded(motion)
        }
    }

    private func motionEnded(_ ended: LauncherMotionView?) {
        guard let ended else { return }
        ended.end()
        guard motion === ended else { return }
        motion = nil
        giveKeyboardBack()
        launcher?.leaveOutCloseIcon(false)
        launcher?.gestureDidChange(moving: false)
    }

    /// Any motion stops and goes at once.
    private func endMotion() {
        motionEnded(motion)
    }

    // MARK: Opening and closing apps

    /// An app opening: it grows out of its icon (`anchor`), or out of the
    /// middle of the screen, over a copy of what showed, which recedes; the
    /// motion covers the guest until `ready` says the app shows, for `longest`
    /// seconds at most. The app comes in as soon as the card looks arrived,
    /// not after the spring's tail. False where there is none (a swipe is
    /// going, or nothing shows).
    func zoomOpen(icon: UIImage?, anchor: CGRect?, thumbnail: UIImage?, longest: TimeInterval,
                  ready: @escaping () -> Bool) -> Bool {
        guard tracked == nil, let launcher, let copy = copyShown() else { return false }
        endMotion()
        let guest = guestRect
        let size = guest.size
        let content: UIView
        if let thumbnail {
            let image = UIImageView(image: thumbnail)
            image.contentMode = .scaleAspectFill
            image.clipsToBounds = true
            content = image
        } else {
            content = LauncherMotionCard.splash(size: size, icon: icon, dark: dark)
        }
        let card = LauncherMotionCard(content: content, size: size, screen: CGRect(origin: .zero, size: size), icon: icon)
        let made = LauncherMotionView(frame: bounds, screen: guest, card: card, dark: dark)
        made.showBehind(copy)
        let start = LauncherZoom.anchor(icon: anchor, in: guest)
        made.show(card: start, progress: 0)
        made.card.layer.cornerRadius = start.width * LauncherZoom.iconCornerShare
        // From its icon the card is the icon alone at first, and the app comes
        // in as it grows; from the middle it fades in.
        made.card.iconShown = anchor == nil ? 0 : 1
        made.card.appShown = anchor == nil ? 1 : 0
        made.card.alpha = anchor == nil ? 0 : 1
        addSubview(made)
        motion = made
        // No frame is copied for the cards while the motion covers the guest.
        launcher.gestureDidChange(moving: true)
        if anchor != nil {
            made.zoom(onto: start, closing: false, corner: 0, spring: .open, velocity: 0, completion: {})
        } else {
            made.run(.open, velocity: 0, catchable: false, {
                made.card.frame = guest
                made.card.layer.cornerRadius = 0
                made.card.alpha = 1
                made.card.layoutIfNeeded()
                made.recede(1)
            }, completion: {})
        }
        made.cover(until: ready, allowance: LauncherMotionTiming.openingLag, longest: longest,
                   fade: LauncherMotionTiming.openingFade,
                   earliest: LauncherSpring.open.time(reaching: LauncherMotionTiming.arrival)) {
            [weak self, weak made] in self?.motionEnded(made)
        }
        return true
    }

    /// The bar's Home over an app: the app goes onto its icon as the swipe's
    /// Home does. False where it does not (Home or the cards show, or a
    /// swipe or motion is going).
    func zoomHome() -> Bool {
        guard tracked == nil, motion == nil, overview == nil, let launcher, !launcher.home.visible,
              let copy = copyShown()
        else { return false }
        shown = copy
        defer { shown = nil }
        guard swipeMotion() != nil else { return false }
        goHome(velocity: .zero, lentNow: true)
        return true
    }
}

/// Holds the launcher's overlay over the guest's display, turned as Android's
/// picture is (`LauncherHomeState.rotation`): where the display does not turn
/// with the device (an iPhone's interface is upright), Android turns its
/// picture inside it, and the overlay's own coordinates are then the
/// picture's, its bottom Android's bottom, whichever way the device is held
/// and whatever iOS's or Android's rotation lock says. A touch the overlay
/// does not take goes to the display.
final class LauncherOverlayFrame: UIView {
    let overlay: LauncherOverlayView
    /// The quarter turns, clockwise, of Android's picture.
    var turns = 0 {
        didSet { if turns != oldValue { setNeedsLayout() } }
    }

    init(overlay: LauncherOverlayView) {
        self.overlay = overlay
        super.init(frame: .zero)
        backgroundColor = .clear
        addSubview(overlay)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let quarter = ((turns % 4) + 4) % 4
        overlay.transform = .identity
        overlay.bounds = CGRect(origin: .zero, size: Self.turned(bounds.size, quarter))
        overlay.center = CGPoint(x: bounds.midX, y: bounds.midY)
        overlay.transform = CGAffineTransform(rotationAngle: CGFloat(quarter) * .pi / 2)
        overlay.turned(quarter)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    /// A size as it stands after `quarterTurns`.
    static func turned(_ size: CGSize, _ quarterTurns: Int) -> CGSize {
        quarterTurns % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    /// An image of the display turned back upright: the picture as Android
    /// draws it, before its `turns`.
    static func upright(_ image: UIImage, turns: Int) -> UIImage {
        let quarter = ((turns % 4) + 4) % 4
        guard quarter != 0 else { return image }
        let size = turned(image.size, quarter)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.translateBy(x: size.width / 2, y: size.height / 2)
            context.cgContext.rotate(by: -CGFloat(quarter) * .pi / 2)
            image.draw(in: CGRect(x: -image.size.width / 2, y: -image.size.height / 2,
                                  width: image.size.width, height: image.size.height))
        }
    }
}

/// A copy of the display turned back upright, for a turned overlay's motion:
/// it takes the picture's size, and the copy in it the display's.
final class LauncherTurnedCopy: UIView {
    private let copy: UIView
    private let quarterTurns: Int

    init(_ copy: UIView, turns: Int) {
        self.copy = copy
        quarterTurns = ((turns % 4) + 4) % 4
        super.init(frame: CGRect(origin: .zero, size: LauncherOverlayFrame.turned(copy.bounds.size, quarterTurns)))
        isUserInteractionEnabled = false
        addSubview(copy)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        copy.transform = .identity
        copy.bounds = CGRect(origin: .zero, size: LauncherOverlayFrame.turned(bounds.size, quarterTurns))
        copy.center = CGPoint(x: bounds.midX, y: bounds.midY)
        copy.transform = CGAffineTransform(rotationAngle: -CGFloat(quarterTurns) * .pi / 2)
    }
}
