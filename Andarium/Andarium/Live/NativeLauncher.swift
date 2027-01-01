// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import ImageIO
import UIKit

/// The host services' end of the native launcher (capability `launcher`):
/// it keeps what the guest last said and makes the run's `NativeLauncher`
/// when iDroidLauncher's Home first shows, and releases it when another app
/// takes Android's Home role or the run ends.
@MainActor
final class LauncherHost {
    private let send: (LauncherMessage) -> Void
    private let screen: () -> GuestMetalView?
    private let dataFolder: () -> URL?
    private var launcher: NativeLauncher?
    /// Whether Home's region was on the display in this run, Home has its
    /// icons, and both were told of.
    private var regionSeen = false
    private var iconsDrawn = false
    private var toldDrawn = false
    /// Home showed before the guest's host services answered, which are there by then.
    var homeShown: (() -> Void)?
    /// Home is drawn, icons and all, for the first time in this run.
    var homeDrawn: (() -> Void)?
    /// Whether iDroidLauncher holds the Home role, until the guest says otherwise.
    private var holdsHome = true
    private var tasks = LauncherTaskList()
    /// Whether the guest's host services have answered and are there still.
    private var answered = false
    private var offersInfo = false
    private var offersCards = false
    private var homeOffers = LauncherHomeOffers()
    /// The room of Android's navigation bar a Home that showed early was laid
    /// out with, until the guest says one, and what it said meanwhile.
    private var expectedInset: Int?
    private var unsettledHome: LauncherHomeState?
    private var offersSplit = false
    private var offersSplitOpen = false
    private var offersBar = false
    private var offersDesktop = false
    private var offersMotion = false
    private var offersSlideOver = false
    /// The guest's last `launcher.bar`, and the mode last sent for it.
    private var bar: LauncherBar?
    private var sentMode: LauncherMode?
    /// Whether the guest was last asked for Slide Over, and its bubbles.
    private var sentSlideOver: Bool?
    private var bubbles = LauncherBubbles()
    private var active = false

    private var defaultsObserver: NSObjectProtocol?
    /// Whether the running guest's screen offers tablet and PC mode
    /// (`LauncherMode.offersChoice`), as last told.
    private var choiceOffered = false
    /// The running guest's screen came to offer the choice of PC mode, or no longer does.
    var choiceChanged: (Bool) -> Void = { _ in }

    /// The run's host, for a Home that shows before the guest says so.
    fileprivate static weak var current: LauncherHost?
    /// How Home was laid out when it last showed, and what the guest offered
    /// for it, for the next start.
    private static let offersKey = "NativeHomeOffers"
    private static let navigationKey = "NativeHomeNavigation"
    private static let gestureInsetKey = "NativeHomeGestureInset"

    init(send: @escaping (LauncherMessage) -> Void, screen: @escaping () -> GuestMetalView?,
         dataFolder: @escaping () -> URL?) {
        self.send = send
        self.screen = screen
        self.dataFolder = dataFolder
        Self.current = self
        // PC mode is the person's choice on Home; it takes effect at once.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendMode() }
        }
    }

    /// The display's view is another one now.
    func attach(_ screen: GuestMetalView) {
        launcher?.attach(screen)
    }

    func connected(capabilities: Set<String>) {
        answered = true
        offersInfo = capabilities.contains("launcher.info")
        offersCards = capabilities.contains("launcher.cards")
        homeOffers = LauncherHomeOffers(capabilities: capabilities)
        let offered = capabilities.filter { $0.hasPrefix("launcher.") }.sorted()
        if UserDefaults.standard.stringArray(forKey: Self.offersKey) != offered {
            UserDefaults.standard.set(offered, forKey: Self.offersKey)
        }
        offersSplit = capabilities.contains("launcher.split")
        offersSplitOpen = capabilities.contains(LauncherMessage.splitOpenCapability)
        offersBar = capabilities.contains("launcher.bar")
        offersDesktop = capabilities.contains("launcher.desktop")
        offersMotion = capabilities.contains(LauncherMessage.motionCapability)
        offersSlideOver = capabilities.contains("launcher.slideover")
        // The guest says its bar again, and hears its mode again.
        bar = nil
        sentMode = nil
        launcher?.bar = nil
        sentSlideOver = nil
        bubbles = LauncherBubbles()
        launcher?.bubbles = bubbles
        launcher?.slideOverEnabled = false
        launcher?.offersInfo = offersInfo
        launcher?.offersCards = offersCards
        launcher?.homeOffers = homeOffers
        launcher?.offersSplit = offersSplit
        launcher?.offersSplitOpen = offersSplitOpen
        launcher?.offersMotion = offersMotion
        launcher?.connected()
        updateChoice()
    }

    /// Nothing the person does on the cards or the gesture bar can reach the
    /// guest until it greets again, which tells the state anew.
    func disconnected() {
        answered = false
        launcher?.disconnected()
    }

    func update(active: Bool) {
        self.active = active
        launcher?.active = active
    }

    /// The run is over.
    func end() {
        release()
        answered = false
        holdsHome = true
        tasks = LauncherTaskList()
        bar = nil
        sentMode = nil
        offersDesktop = false
        sentSlideOver = nil
        bubbles = LauncherBubbles()
        updateChoice()
    }

    private func updateChoice() {
        let offered = LauncherMode.offersChoice(smallestWidth: bar?.smallestWidth ?? 0, desktopOffered: offersDesktop)
        guard offered != choiceOffered else { return }
        choiceOffered = offered
        choiceChanged(offered)
    }

    func handle(_ message: LauncherMessage) {
        switch message {
        case let .role(home):
            holdsHome = home
            if !home { release() }
        case let .home(said):
            let state = settled(said)
            if launcher == nil, state.visible, holdsHome, let screen = screen() {
                make(on: screen, home: state, connected: true).start()
                sendMode()
            } else {
                launcher?.home = state
            }
            if state.visible { remember(state) }
        case let .files(changed, _):
            launcher?.reload(Set(changed))
        case let .tasks(list):
            tasks = list
            launcher?.tasks = list
        case let .overview(action):
            launcher?.overview(action)
        case let .bar(state):
            bar = state
            launcher?.bar = state
            sendMode()
            updateChoice()
        case let .bubbles(state):
            bubbles = state
            launcher?.bubbles = state
        case let .splitSelect(task, position):
            launcher?.splitSelect(task: task, position: position)
        case .open, .task, .split, .splitOpen, .goHome, .mode, .back, .panel, .cards, .layout, .appearance, .info, .search,
             .slideOver, .bubble:
            break
        }
    }

    private func make(on screen: GuestMetalView, home: LauncherHomeState, connected: Bool) -> NativeLauncher {
        print("Andarium: the native launcher draws Home\(connected ? "" : ", before the guest's host services answered")")
        let made = NativeLauncher(send: send, screen: screen, dataFolder: dataFolder(), home: home,
                                  tasks: tasks, offersInfo: offersInfo, active: active, connected: connected)
        launcher = made
        NativeLauncher.current = made
        made.offersCards = offersCards
        made.homeOffers = homeOffers
        made.offersSplit = offersSplit
        made.offersSplitOpen = offersSplitOpen
        made.offersMotion = offersMotion
        made.bar = bar
        made.bubbles = bubbles
        return made
    }

    /// The guest starts its screen, a second or more before Home is on it: Home
    /// is made and laid out now, out of sight, from its files, which are on the
    /// device. It shows whole, icons and all, the moment its region does. Only a
    /// Home that showed at an earlier start is known well enough.
    func prepare() {
        guard launcher == nil, holdsHome, !answered, let screen = screen(), screen.window != nil,
              UserDefaults.standard.string(forKey: Self.navigationKey) != nil else { return }
        let made = makeEarly(on: screen)
        made.start()
        made.layOutAhead()
        StartTimes.note("home prepared")
    }

    /// Home's region is on the guest's display. At a start it is mostly there
    /// before the guest's host services have said so, which takes a busy guest a
    /// second: the launcher draws Home from its files at once, as it was
    /// prepared, or laid out as when it last showed, and hears the rest as it
    /// comes. Where they answered first, nothing tells the launcher so again.
    fileprivate func homeAppeared() {
        guard !regionSeen, holdsHome else { return }
        if launcher == nil {
            guard let screen = screen() else { return }
            regionSeen = true
            StartTimes.note("home region")
            let made = makeEarly(on: screen)
            // The display is placing its views now; starting asks it to do so again.
            Task { [weak self, weak made] in
                guard let self, let made, launcher === made else { return }
                made.start()
                if answered {
                    StartTimes.note("home connected")
                    sendMode()
                }
                StartTimes.note("home placed")
            }
        } else {
            regionSeen = true
            StartTimes.note("home region")
        }
        homeShown?()
        tellDrawn()
    }

    /// A launcher for a Home the guest has said nothing of yet.
    private func makeEarly(on screen: GuestMetalView) -> NativeLauncher {
        let defaults = UserDefaults.standard
        let navigation = defaults.string(forKey: Self.navigationKey).flatMap(LauncherHomeState.Navigation.init) ?? .gestures
        let inset = min(max(defaults.integer(forKey: Self.gestureInsetKey), 0), LauncherHomeState.largestInset)
        if !answered {
            homeOffers = LauncherHomeOffers(capabilities: Set(defaults.stringArray(forKey: Self.offersKey) ?? []))
        }
        expectedInset = inset > 0 ? inset : nil
        let made = make(on: screen, home: LauncherHomeState(visible: true, region: LauncherHomeState.homeRegion,
                                                            navigation: navigation, gestureInset: inset),
                        connected: answered)
        made.readArrangement()
        made.drawn = { [weak self] in
            self?.iconsDrawn = true
            self?.tellDrawn()
        }
        return made
    }

    /// Home counts as drawn once it has its icons and its region.
    private func tellDrawn() {
        guard regionSeen, iconsDrawn, !toldDrawn else { return }
        toldDrawn = true
        homeDrawn?()
    }

    /// Android's navigation bar comes a second after Home, and until then the
    /// guest says it takes no room: a Home that showed early keeps the room it
    /// was laid out with, so that its dock stays where it is.
    private func settled(_ state: LauncherHomeState) -> LauncherHomeState {
        guard let expectedInset else { return state }
        guard state.gestureInset == 0, state.navigation == .gestures else {
            self.expectedInset = nil
            return state
        }
        if unsettledHome == nil {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.expectedInset != nil, let said = self.unsettledHome else { return }
                self.expectedInset = nil
                self.launcher?.home = said
                self.remember(said)
            }
        }
        unsettledHome = state
        var kept = state
        kept.gestureInset = expectedInset
        return kept
    }

    private func remember(_ state: LauncherHomeState) {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.navigationKey) != state.navigation.rawValue {
            defaults.set(state.navigation.rawValue, forKey: Self.navigationKey)
        }
        if defaults.integer(forKey: Self.gestureInsetKey) != state.gestureInset {
            defaults.set(state.gestureInset, forKey: Self.gestureInsetKey)
        }
    }

    /// The boot screen, which has its window dark, is on its way out.
    func bootScreenClosed() {
        launcher?.bootScreenClosed()
    }

    /// The mode of the guest's screen, from its smallest width. It is sent
    /// once the launcher is there to draw the bar it hands the host.
    private func sendMode() {
        guard offersBar, launcher != nil, let bar else { return }
        let mode = LauncherMode.of(
            smallestWidth: bar.smallestWidth, desktopChosen: UserDefaults.standard.bool(forKey: LauncherMode.desktopKey),
            desktopOffered: offersDesktop)
        if mode != sentMode {
            sentMode = mode
            send(.mode(mode))
        }
        sendSlideOver(mode)
    }

    /// Asks a guest that offers Slide Over for it in tablet mode, after the
    /// mode, and lets it go in any other.
    private func sendSlideOver(_ mode: LauncherMode) {
        guard offersSlideOver else { return }
        let enabled = LauncherSlideOver.enabled(mode: mode, offered: true)
        guard enabled != sentSlideOver else { return }
        sentSlideOver = enabled
        send(.slideOver(enabled: enabled))
        launcher?.slideOverEnabled = enabled
    }

    private func release() {
        sentMode = nil
        sentSlideOver = nil
        regionSeen = false
        iconsDrawn = false
        toldDrawn = false
        guard let launcher else { return }
        self.launcher = nil
        if NativeLauncher.current === launcher { NativeLauncher.current = nil }
        launcher.stop()
    }
}

/// The native launcher of a run: Home in iDroidLauncher's display-layer
/// region (`LauncherHomeContainer`), drawn from the launcher's files in the
/// instance's data folder, and the multitasking cards and the gesture bar
/// over the guest's display (`LauncherOverlayView`). Android keeps its own
/// status bar, shade, dialogs and keyboard over Home; the person's actions
/// go to the guest as `LauncherMessage`s. Apps open out of their icons and
/// close onto them (`LauncherMotionView`), where Home says where they are
/// (`homeAnchors`).
@MainActor
final class NativeLauncher {
    /// The run's launcher, for the display's region views.
    static weak var current: NativeLauncher?

    /// The view for display-layer region `id`, if it is Home's.
    static func regionView(_ id: Int) -> UIView? {
        if id == LauncherHomeState.homeRegion { LauncherHost.current?.homeAppeared() }
        guard let current, current.home.region == id else { return nil }
        return current.homeContainer
    }

    private let send: (LauncherMessage) -> Void
    private weak var screen: GuestMetalView?
    /// Holds Home until its region is on the display (`layOutAhead`).
    private var aheadView: UIView?
    private let dataFolder: URL?
    let homeModel = LauncherHomeModel()
    private lazy var homeContainer = LauncherHomeContainer(model: homeModel) { [weak self] in self?.homeLaidOut() }
    private lazy var overlay = LauncherOverlayView(launcher: self)
    /// Holds the overlay over the display, turned as Android's picture is.
    private lazy var overlayFrame = LauncherOverlayFrame(overlay: overlay)
    private var connectedNow: Bool
    /// Called once, as Home has its icons.
    var drawn: (() -> Void)?
    /// The app tapped on a Home that shows before the guest answers, and
    /// whether it is shown opening already.
    private var openOnceConnected: (app: LauncherApp, zoomed: Bool)?
    /// The app Home opened last.
    private var opening: LauncherAppKey?
    private var apps = LauncherApps(generation: 0, apps: [])
    private var layout = LauncherLayout()
    /// Where `layout` came from: nothing read yet, no file, or the file.
    private var layoutSource = LayoutSource.none
    /// A version 1 or 2 layout went to the guest as version 3; it goes once
    /// a read, or again on another connection.
    private var migrationSent = false
    private var categorizing = false
    /// The apps changed while the model was asked about the ones before.
    private var categorizeAgain = false
    private var icons: [String: UIImage] = [:]
    private var thumbnails = LauncherThumbnails<UIImage>()
    private var sentDarkIcons: Bool?
    /// Tell a read of a file that a later one replaced it.
    private var appsReads = 0
    private var layoutReads = 0
    private var captureTask: Task<Void, Never>?
    private var capturing: Int?
    private(set) var overviewShown = false {
        didSet { if overviewShown != oldValue { returnSlideOver() } }
    }
    /// The task in front when the cards opened, which Back over them and the
    /// Recents button return to.
    private var returnTask: Int?
    /// Whether the guest's Home hands Android's Back and Home to the host
    /// (`launcher.cards`): while the cards or a panel of Home show.
    private var holdsBack = false
    private(set) var gestureMoving = false

    /// Home's side of the motion: its icons' frames, and the dock a swipe
    /// brings out over an app. Without it apps open from and close to the
    /// screen's middle and a swipe has no dock stage.
    weak var homeAnchors: LauncherHomeAnchoring?
    /// Whether Home's dock is out over the app in front.
    private(set) var dockShown = false
    /// The guest plays no window animation of its own where the host asks
    /// (`launcher.motion`).
    var offersMotion = false

    var home: LauncherHomeState {
        didSet {
            guard home != oldValue else { return }
            if home.region != oldValue.region { screen?.reloadDisplayLayerViews() }
            overlayFrame.turns = home.rotation
            updateInsets()
            overlay.stateChanged()
            updateCapture()
            // Android went Home over the cards; a guest that takes `cards` says so itself.
            if home.visible, !oldValue.visible, overviewShown, !offersCards { overlay.hideOverview(animated: true) }
            if !home.visible, oldValue.visible { homeModel.closePanels() }
            // The dock out over an app goes as Home comes, unless the cards have it.
            if home.visible, !oldValue.visible, !overviewShown { putDockAway() }
            updateHeldBack()
            updateShown()
            returnSlideOver()
        }
    }

    var tasks: LauncherTaskList {
        didSet {
            guard tasks != oldValue else { return }
            if homeModel.tasks != tasks.tasks { homeModel.tasks = tasks.tasks }
            if tasks.foreground != oldValue.foreground, !overviewShown { putDockAway() }
            thumbnails.retain(Set(tasks.tasks.map(\.id)))
            overlay.tasksChanged()
            updateCapture()
            returnSlideOver()
        }
    }

    var offersInfo: Bool {
        didSet { homeModel.offersInfo = offersInfo }
    }

    /// What the guest's launcher takes beyond version 1: pages, folders and
    /// widgets, items at cells with the dock and the Today page, the apps'
    /// details, and the web search.
    var homeOffers = LauncherHomeOffers() {
        didSet {
            homeModel.rich = homeOffers.layout2
            homeModel.placed = homeOffers.layout3
            homeModel.offersSearch = homeOffers.search
            if homeOffers != oldValue { arrange() }
        }
    }

    /// The guest brings its Home to the front while the cards are open.
    var offersCards = false

    /// The guest shows two tasks in Android's split screen.
    var offersSplit = false {
        didSet { if offersSplit != oldValue { overlay.tasksChanged() } }
    }

    /// The guest opens an app in Android's split screen beside the app in
    /// front, and says the split's axis (`launcher.split.open`).
    var offersSplitOpen = false

    /// Slide Over's bubbles, while the guest is Android's bubble bar.
    var bubbles = LauncherBubbles() {
        didSet {
            guard bubbles != oldValue else { return }
            overlay.stateChanged()
            if let key = slideOverReturn.bubblesChanged(bubbles) { bubble(.show(key: key)) }
        }
    }
    /// Brings Slide Over back after Home or the cards put it away.
    private var slideOverReturn = LauncherSlideOverReturn()

    /// The guest was asked for Slide Over (tablet mode): Home's apps open
    /// in it, and the overlay draws its handle and tab.
    var slideOverEnabled = false {
        didSet {
            guard slideOverEnabled != oldValue else { return }
            homeModel.offersSlideOver = slideOverEnabled
            overlay.stateChanged()
        }
    }

    /// The navigation bar of a large screen, which the host draws
    /// (`LauncherBarView`); nil on a phone's, or before the guest says.
    var bar: LauncherBar? {
        didSet {
            guard bar != oldValue else { return }
            overlay.stateChanged()
            updateInsets()
            updateMode()
        }
    }

    var active: Bool {
        didSet {
            guard active != oldValue else { return }
            // What shows as Andarium leaves is the task's last frame.
            if !active, let id = captureTarget(active: true) { capture(id) }
            // The cards over an app close as Andarium leaves, as iOS's app
            // switcher leaves an app in front: the app is what it comes back
            // to, and a video it plays is in view to go into picture in picture.
            if !active, overviewShown, !home.visible { overlay.hideOverview(animated: false) }
            updateCapture()
            updateShown()
        }
    }

    init(send: @escaping (LauncherMessage) -> Void, screen: GuestMetalView, dataFolder: URL?, home: LauncherHomeState,
         tasks: LauncherTaskList, offersInfo: Bool, active: Bool, connected: Bool) {
        self.send = send
        connectedNow = connected
        self.screen = screen
        self.dataFolder = dataFolder
        self.home = home
        self.tasks = tasks
        self.offersInfo = offersInfo
        self.active = active
        homeModel.offersInfo = offersInfo
        homeModel.tasks = tasks.tasks
        homeModel.open = { [weak self] app in self?.openFromHome(app) }
        homeModel.goHome = { [weak self] in self?.goHome() }
        homeModel.info = { [weak self] key in self?.send(.info(key)) }
        homeModel.slideOver = { [weak self] key in self?.bubble(.open(key, side: nil)) }
        homeModel.edit = { [weak self] change in self?.edit(change) }
        homeModel.search = { [weak self] query in
            guard self?.homeOffers.search == true else { return }
            self?.send(.search(query: LauncherArrangement.clip(query, utf16: LauncherMessage.longestQuery)))
        }
        homeModel.panelChanged = { [weak self] in self?.updateHeldBack() }
        homeModel.editingChanged = { [weak self] in self?.overlay.editingChanged() }
        homeContainer.floatingHost = { [weak self] in self?.screen }
        homeContainer.dockDrops = self
        homeContainer.floatingBottom = { [weak self] in
            guard let self, let screen = self.screen else { return 0 }
            let guest = screen.guestScreenRect ?? screen.bounds
            return screen.bounds.maxY - guest.maxY + self.homeFoot
        }
        // The motion finds icons and the tablet's dock on Home, which this
        // launcher keeps for as long as it lives.
        homeAnchors = homeAnchoring
        updateShown()
    }

    /// What Home offers the launcher's motion: its icons' frames and the
    /// tablet's dock over an app.
    var homeAnchoring: LauncherHomeAnchoring { homeContainer }

    /// Reads the files, puts Home in its region and the overlay over the display.
    func start() {
        if dataFolder == nil { print("Andarium: the guest's data is in no folder; the native launcher has no apps") }
        reload(["apps", "layout"])
        if let screen {
            overlayFrame.turns = home.rotation
            overlayFrame.frame = screen.bounds
            overlayFrame.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            screen.addSubview(overlayFrame)
            screen.reloadDisplayLayerViews()
            // Under the boot screen, which has its window dark, Home looks as it will once that is gone.
            if !connectedNow, let window = screen.window {
                homeContainer.overrideUserInterfaceStyle = appearanceUnderBootScreen(of: window)
                overlayFrame.overrideUserInterfaceStyle = homeContainer.overrideUserInterfaceStyle
            }
        }
        updateInsets()
        sendAppearance()
        updateCapture()
    }

    /// Home is laid out at the size it will have, where nobody sees it, until
    /// its region takes it.
    func layOutAhead() {
        guard let screen, homeContainer.superview == nil else { return }
        let ahead = UIView(frame: screen.guestScreenRect ?? screen.bounds)
        ahead.alpha = 0
        ahead.isUserInteractionEnabled = false
        ahead.accessibilityElementsHidden = true
        homeContainer.frame = ahead.bounds
        ahead.addSubview(homeContainer)
        screen.insertSubview(ahead, at: 0)
        homeContainer.layoutIfNeeded()
        homeContainer.drawNow()
        aheadView = ahead
    }

    /// Moves the overlay to the display's new view.
    func attach(_ screen: GuestMetalView) {
        guard screen !== self.screen else { return }
        self.screen?.reservedTouchRects = []
        overlayFrame.removeFromSuperview()
        self.screen = screen
        overlayFrame.frame = screen.bounds
        screen.addSubview(overlayFrame)
        screen.reloadDisplayLayerViews()
        overlay.stateChanged()
    }

    /// Takes everything off the display; the region shows nothing of the launcher's.
    func stop() {
        captureTask?.cancel()
        captureTask = nil
        homeContainer.settleDock(shown: false)
        overlayFrame.removeFromSuperview()
        screen?.reservedTouchRects = []
        homeContainer.removeFromSuperview()
        aheadView?.removeFromSuperview()
        aheadView = nil
        screen?.reloadDisplayLayerViews()
        thumbnails.removeAll()
    }

    func connected() {
        StartTimes.note("home connected")
        connectedNow = true
        migrationSent = false
        sentDarkIcons = nil
        sendAppearance()
        overlay.stateChanged()
        arrange()
        if let waiting = openOnceConnected {
            openOnceConnected = nil
            StartTimes.note("open")
            send(.open(waiting.app.key, animate: !(waiting.zoomed && offersMotion)))
        }
    }

    /// Home follows its window again once the boot screen has faded and given the window back.
    func bootScreenClosed() {
        if homeContainer.superview !== aheadView {
            aheadView?.removeFromSuperview()
            aheadView = nil
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            homeContainer.overrideUserInterfaceStyle = .unspecified
            overlayFrame.overrideUserInterfaceStyle = .unspecified
            sendAppearance()
        }
    }

    func disconnected() {
        putDockAway()
        connectedNow = false
        openOnceConnected = nil
        homeContainer.settleDock(shown: false)
        overlay.connectionLost()
        overlay.stateChanged()
    }

    // MARK: Files

    /// Reads again the files the launcher named (`apps`, `icons`, `layout`),
    /// off the main thread; a later read of a file replaces an earlier one
    /// still going.
    func reload(_ changed: Set<String>) {
        guard let dataFolder else { return }
        let readsApps = changed.contains("apps") || changed.contains("icons")
        let readsLayout = changed.contains("layout")
        guard readsApps || readsLayout else { return }
        if readsApps { appsReads += 1 }
        if readsLayout { layoutReads += 1 }
        let appsRead = readsApps ? appsReads : nil
        let layoutRead = readsLayout ? layoutReads : nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let read = Self.read(dataFolder, apps: readsApps, layout: readsLayout)
            await self?.loaded(read, apps: appsRead, layout: layoutRead)
        }
    }

    /// Reads the apps and their places now, before Home is on the display: it
    /// opens on the page they are on. Their icons, which take longer, follow
    /// with the read of `start`.
    func readArrangement() {
        guard let dataFolder else { return }
        loaded(Self.read(dataFolder, apps: true, layout: true, icons: false), apps: appsReads, layout: layoutReads)
    }

    private nonisolated struct Read: Sendable {
        var apps: LauncherApps?
        var layout: LauncherLayout?
        var layoutSource = LayoutSource.none
        var icons: [String: UIImage]?
    }

    private nonisolated enum LayoutSource: Sendable {
        case none
        case missing
        case file
    }

    /// The files' content; a file that is refused or malformed leaves what
    /// was read before (nil), and a missing layout is an empty one.
    private nonisolated static func read(
        _ root: URL, apps readsApps: Bool, layout readsLayout: Bool, icons readsIcons: Bool = true
    ) -> Read {
        var read = Read()
        if readsApps {
            do {
                let apps = try LauncherApps.decode(
                    try LauncherFiles.read([LauncherFiles.apps], in: root, limit: LauncherApps.maximumBytes))
                read.apps = apps
                if readsIcons { read.icons = icons(for: apps, in: root) }
            } catch {
                print("Andarium: the launcher's apps were not read: \(error)")
            }
        }
        if readsLayout {
            do {
                read.layout = try LauncherLayout.decode(
                    try LauncherFiles.read([LauncherFiles.layout], in: root, limit: LauncherLayout.maximumBytes))
                read.layoutSource = .file
            } catch LauncherFileError.missing {
                read.layout = LauncherLayout()
                read.layoutSource = .missing
            } catch {
                print("Andarium: the launcher's layout was not read: \(error)")
            }
        }
        return read
    }

    /// The icons of the first apps, decoded at the size Home draws them.
    private nonisolated static func icons(for apps: LauncherApps, in root: URL) -> [String: UIImage] {
        var icons: [String: UIImage] = [:]
        for app in apps.apps.prefix(Self.mostIcons) where icons[app.component.identifier] == nil {
            let name = LauncherFiles.iconName(for: app.component)
            guard let data = try? LauncherFiles.read([LauncherFiles.icons, name], in: root,
                                                     limit: LauncherFiles.maximumIconBytes),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: Self.iconPixels,
                      kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary)
            else { continue }
            icons[app.component.identifier] = UIImage(cgImage: image)
        }
        return icons
    }

    /// The most icons decoded, and their size in pixels.
    private nonisolated static let mostIcons = 400
    private nonisolated static let iconPixels = 192

    private func loaded(_ read: Read, apps appsRead: Int?, layout layoutRead: Int?) {
        if appsRead == appsReads, let apps = read.apps {
            self.apps = apps
            icons = read.icons ?? [:]
        }
        if layoutRead == layoutReads, let layout = read.layout {
            self.layout = layout
            layoutSource = read.layoutSource
            if layout.version >= 3 { migrationSent = false }
        }
        arrange()
        if appsRead == appsReads, read.apps != nil { categorize() }
        if read.icons != nil, let drawn {
            self.drawn = nil
            drawn()
        }
    }

    private func arrange() {
        if homeModel.apps != apps.apps { homeModel.apps = apps.apps }
        migrate()
        let effective = effectiveLayout()
        if homeModel.layout != effective { homeModel.layout = effective }
        if homeModel.icons != icons { homeModel.icons = icons }
        overlay.tasksChanged()
        overlay.appsChanged()
    }

    /// Home as it shows: for a launcher that takes version 3, on the grid of
    /// the screen's kind.
    private func effectiveLayout() -> LauncherLayout {
        homeOffers.layout3 ? LauncherPlacement.effective(layout, apps: apps.apps, shape: homeModel.shape)
            : LauncherArrangement.effective(layout, apps: apps.apps)
    }

    /// A version 1 or 2 layout read from the launcher's file goes to a guest
    /// that takes version 3 as that version, once the screen's kind is known
    /// (`LauncherPlacement.migrated`); the guest writes it.
    private func migrate() {
        guard homeOffers.layout3, connectedNow, layoutSource == .file, layout.version < 3, !migrationSent,
              modeKnown else { return }
        let migrated = LauncherPlacement.migrated(layout, shape: homeModel.shape)
        migrationSent = true
        layout = migrated
        send(.layout(migrated))
    }

    /// Asks the on-device model, off the main thread, for the categories of
    /// the apps it has not sorted (`LauncherCategorizer`); Home's App Library
    /// takes its answers.
    private func categorize() {
        guard !categorizing else {
            categorizeAgain = true
            return
        }
        categorizing = true
        let apps = apps.apps
        Task.detached(priority: .utility) { [weak self] in
            let categorizer = LauncherCategoryStore.categorizer
            let known = await categorizer.answers
            await self?.categorized(known, done: false)
            let added = await categorizer.categorize(apps)
            if let added { LauncherCategoryStore.save(added) }
            await self?.categorized(added ?? known, done: true)
        }
    }

    private func categorized(_ cache: LauncherCategoryCache, done: Bool) {
        if homeModel.categories != cache { homeModel.categories = cache }
        guard done else { return }
        categorizing = false
        if categorizeAgain {
            categorizeAgain = false
            categorize()
        }
    }

    /// The screen's kind, which Home's grid and dock follow: PC mode while
    /// the bar is the taskbar, else a tablet from 600 points of smallest
    /// width, the guest's when it said it, the region's before.
    private func updateMode() {
        let mode: LauncherMode
        if let bar, bar.kind == .taskbar {
            mode = .pc
        } else if let bar, bar.smallestWidth > 0 {
            mode = bar.smallestWidth >= LauncherMode.largeScreenWidth ? .tablet : .phone
        } else {
            let size = homeContainer.bounds.size
            guard size.width > 0, size.height > 0 else { return }
            mode = min(size.width, size.height) >= CGFloat(LauncherMode.largeScreenWidth) ? .tablet : .phone
        }
        let changed = mode != homeModel.mode || !modeKnown
        modeKnown = true
        guard changed else { return }
        homeModel.mode = mode
        if mode != .tablet { homeContainer.settleDock(shown: false) }
        arrange()
    }

    /// Whether `updateMode` decided the screen's kind.
    private var modeKnown = false

    /// Every app of the launcher's, as PC mode's app menu lists them.
    var allApps: [LauncherApp] { apps.apps }

    /// An edit of Home, from the layout it shows: the guest writes the new
    /// layout, in the version it takes, and Home shows it at once.
    private func edit(_ change: (LauncherLayout) -> LauncherLayout) {
        let current = effectiveLayout()
        var edited: LauncherLayout
        let before: LauncherLayout
        if homeOffers.layout3 {
            edited = LauncherPlacement.normalized(change(current), shape: homeModel.shape)
            before = current
        } else {
            edited = LauncherArrangement.normalized(change(current))
            if !homeOffers.layout2 { edited = edited.flattened() }
            edited.version = homeOffers.layoutVersion
            before = LauncherArrangement.normalized(current)
        }
        guard connectedNow, !edited.arranges(like: before) else { return }
        layout = edited
        arrange()
        send(.layout(edited))
    }

    /// Whether Home shows with Andarium in front, for what reads only then.
    private func updateShown() {
        let shown = home.visible && active && !overviewShown
        if homeModel.shown != shown { homeModel.shown = shown }
        // Home has its own dock; the cards keep theirs.
        if home.visible, !overviewShown {
            homeContainer.settleDock(shown: false)
            dockShown = false
        }
    }

    /// Android's Home gesture over Home: SystemUI's shade over it closes, as
    /// Android's Home closes it; else Home's panels close, or the first page
    /// comes.
    func homeAgain() {
        if home.shade { return goHome() }
        homeModel.homeAgain()
    }

    /// An app's icon, by its component.
    /// `component`'s icon, or the icon of its package's first app where the
    /// launcher lists no such activity: a task its app's launcher activity
    /// started in a task of its own (Files') names another.
    func icon(for component: AndroidComponent?) -> UIImage? {
        guard let component else { return nil }
        if let icon = icons[component.identifier] { return icon }
        return apps.apps.first { $0.component.packageName == component.packageName }
            .flatMap { icons[$0.component.identifier] }
    }

    // MARK: Home

    private func homeLaidOut() {
        updateInsets()
        sendAppearance()
        if bar == nil { updateMode() }
    }

    /// Home keeps clear of Android's status bar and of the navigation bar or
    /// gesture inset.
    private func updateInsets() {
        let window = homeContainer.window ?? screen?.window
        let top = max(window?.safeAreaInsets.top ?? 0, 28) + 8
        let insets = UIEdgeInsets(top: top, left: 0, bottom: homeFoot, right: 0)
        guard homeModel.insets != insets else { return }
        homeModel.insets = insets
        overlay.stateChanged()
    }

    /// The strip at the top of a Home that shows where Android's status bar
    /// is, in the view's points: SystemUI's pull-down starts there, though
    /// the frame is transparent over Home.
    var statusBand: CGFloat? {
        home.visible && connectedNow ? homeModel.insets.top : nil
    }

    /// The strip at the bottom of a Home that shows where three-button
    /// navigation's bar is, in the view's points: Android's buttons take every
    /// touch there, though the frame between them is transparent over Home
    /// (`LauncherHomeState.navigationBar`).
    var navigationBand: CGFloat? {
        guard let pixels = home.navigationBar,
              let rect = screen?.viewRect(forGuestPixels: CGRect(x: 0, y: 0, width: 1, height: pixels))
        else { return nil }
        return rect.height
    }

    /// What Home's foot keeps clear of: the gesture inset, or on a large
    /// screen the bar the host draws over the display while it shows.
    private var homeBottomInset: CGFloat {
        guard let bar, bar.kind != .none, bar.shown, bar.height > 0,
              let rect = screen?.viewRect(forGuestPixels: CGRect(x: 0, y: 0, width: 1, height: bar.height))
        else { return bottomInset }
        return max(bottomInset, rect.height)
    }

    /// The height at Home's foot under its dock's margin, on Home and over
    /// an app alike: the dock out over an app becomes Home's own in place.
    private var homeFoot: CGFloat { homeBottomInset + 8 }

    /// The bottom gesture inset in the view's points.
    var bottomInset: CGFloat {
        guard home.gestureInset > 0,
              let rect = screen?.viewRect(forGuestPixels: CGRect(x: 0, y: 0, width: 1, height: home.gestureInset))
        else { return 0 }
        return rect.height
    }

    /// Light or dark status bar icons over Home's background.
    private func sendAppearance() {
        guard connectedNow else { return }
        // Home's own look, which is not its window's while that is dark for the boot screen.
        let traits = homeContainer.window == nil ? screen?.traitCollection ?? UITraitCollection.current
            : homeContainer.traitCollection
        let dark = homeModel.wallpapers.darkIcons(dark: traits.userInterfaceStyle == .dark)
        guard dark != sentDarkIcons else { return }
        sentDarkIcons = dark
        send(.appearance(darkIcons: dark))
    }

    // MARK: Tasks and the cards

    func overview(_ action: LauncherOverviewAction) {
        switch action {
        case .show: showOverview()
        case .hide:
            // Android's Home: the guest let go of Back and Home, and the cards
            // and Home's panels close; over Home alone, the first page comes.
            holdsBack = false
            if overviewShown {
                overlay.hideOverview(animated: true)
                homeModel.closePanels()
            } else if home.visible {
                homeModel.homeAgain()
            } else {
                homeModel.closePanels()
            }
            updateHeldBack()
        // As under Launcher3: Recents again switches to the last task.
        case .toggle: if overviewShown { leaveOverview(to: returnTask ?? tasks.tasks.first?.id) } else { showOverview() }
        case .back:
            holdsBack = false
            if overviewShown { leaveOverview(to: returnTask) } else { _ = homeModel.closeFrontPanel() }
            updateHeldBack()
        }
    }

    func showOverview() {
        guard !overviewShown else { return }
        if let id = captureTarget(active: active) { capture(id) }
        showOverviewFromGesture()
    }

    /// The cards a swipe opened, whose frame was copied as the finger went down.
    /// The app in front keeps running under them, as an app does in iOS's app
    /// switcher, until a card, a tap beside them, Home or a removal takes
    /// Android elsewhere.
    func showOverviewFromGesture() {
        guard !overviewShown else { return }
        returnTask = home.visible ? nil : tasks.foregroundTask?.id
        // The motion covers the screen: the cards show at once under it. With
        // no card, Home only dims for a moment (`LauncherOverviewView`).
        overlay.showOverview(animated: tasks.cards.isEmpty)
        updateHeldBack(cards: true)
    }

    /// Tells the guest whether Android's Back and Home over its Home come to
    /// the host: while the cards show (`cards`, before the overlay says so)
    /// or, for a guest that names `launcher.panels`, a panel is open over a
    /// Home that shows.
    private func updateHeldBack(cards: Bool? = nil) {
        let held = (cards ?? overviewShown) || (homeOffers.panels && home.visible && homeModel.panelOpen)
        guard held != holdsBack else { return }
        holdsBack = held
        if offersCards { send(.cards(shown: held)) }
    }

    /// A tap beside the cards: Android's Home, as iOS's app switcher goes to
    /// the Home Screen. Over Home itself the cards only close, so Home stays on
    /// its page.
    func overviewTappedBeside() {
        if !home.visible { goHome(hostMotion: true) }
        overlay.hideOverview(animated: true)
    }

    /// Closes the cards and brings task `id` to the front, or stays Home;
    /// the cards fade over Android's change.
    private func leaveOverview(to id: Int?) {
        overlay.hideOverview(animated: true)
        if let task = tasks.tasks.first(where: { $0.id == id }) { bringToFront(task, hostMotion: true) }
    }

    func overviewDidChange(shown: Bool) {
        overviewShown = shown
        // A swipe up over the cards leaves Andarium, as one over iOS's app
        // switcher does; the app under them keeps running.
        (screen?.window?.rootViewController as? ScreenEdgeReleases)?.overlayReleases(shown ? .bottom : [])
        updateShown()
        homeContainer.dimmed = shown
        if !shown {
            returnTask = nil
            putDockAway()
        }
        updateHeldBack()
        updateCapture()
    }

    func gestureDidChange(moving: Bool) {
        gestureMoving = moving
        updateCapture()
    }

    /// Brings `task` to the front; `hostMotion` where the host's motion
    /// covers Android's change, which then plays no animation of its own.
    func bringToFront(_ task: LauncherTask, hostMotion: Bool = false) {
        send(.task(id: task.id, action: .front, animate: !(hostMotion && offersMotion)))
    }

    /// Android's split screen shows `first` on the left (or the top) and
    /// `second` beside it.
    func split(_ first: LauncherTask, with second: LauncherTask) {
        guard offersSplit else { return }
        send(.split(first: first.id, second: second.id))
    }

    /// Task `id` asked to be the `position` side of Android's split screen
    /// (its window handle's menu): the cards open for the person to choose
    /// the task beside it, as Launcher3's overview does.
    func splitSelect(task id: Int, position: LauncherSplitPosition) {
        guard offersSplit, let task = tasks.tasks.first(where: { $0.id == id }) else { return }
        // What shows now has the handle's menu over the task: no frame is copied for its card.
        showOverviewFromGesture()
        overlay.chooseSplit(for: task, at: position)
    }

    func remove(_ task: LauncherTask) {
        // The app running under the cards gives way to Home, not to the task
        // Android has behind it, and the cards stay open over it.
        if overviewShown, tasks.foreground == task.id { send(.goHome(animate: !offersMotion, cards: true)) }
        send(.task(id: task.id, action: .remove))
        tasks = tasks.removing(task.id)
    }

    func removeAll() {
        goHome()
        for task in tasks.tasks { send(.task(id: task.id, action: .remove)) }
        tasks = LauncherTaskList()
    }

    /// Android's Home; `hostMotion` as for `bringToFront`.
    func goHome(hostMotion: Bool = false) {
        send(.goHome(animate: !(hostMotion && offersMotion)))
    }

    /// The bar's Home: the cards and Home's panels close too, and an app in
    /// front goes onto its icon.
    func pressHome() {
        putDockAway()
        if overviewShown {
            overlay.hideOverview(animated: true)
            homeModel.closePanels()
        } else if overlay.zoomHome() {
            return
        } else if home.visible {
            homeModel.homeAgain()
        } else {
            homeModel.closePanels()
        }
        goHome()
    }

    /// Android's Back; over Home, it closes the panel in front first. Over
    /// the app that runs under the cards it closes them, which Android's Back
    /// would not: the app would take it.
    func back() {
        if overviewShown, !home.visible {
            leaveOverview(to: returnTask)
            return
        }
        if home.visible, !overviewShown, homeModel.closeFrontPanel() { return }
        send(.back)
    }

    // MARK: Motion

    /// An app tapped on Home (its page, dock, a folder or search) opens
    /// out of its icon where Home shows it in front, else out of the
    /// screen's middle; in PC mode it opens as Android's desktop window does.
    /// Before the guest is connected the app opens the same way, and Android
    /// hears of it as soon as it is.
    private func openFromHome(_ app: LauncherApp) {
        // A second tap while it opens is the first one's again.
        guard openOnceConnected == nil, !(overlay.inMotion && opening == app.key) else { return }
        opening = app.key
        StartTimes.note(connectedNow ? "open" : "open waits")
        putDockAway()
        var zoomed = false
        let windows = bar.map { $0.kind == .taskbar } ?? UserDefaults.standard.bool(forKey: LauncherMode.desktopKey)
        if active, !overviewShown, !windows {
            let package = app.key.component.packageName
            // Search, the widget picker and an App Library folder cover the
            // page: the app opens out of the middle.
            let covered = homeModel.searchOpen || homeModel.picker != nil || homeModel.openLibraryFolder != nil
            let anchor = covered ? nil : homeAnchors?.iconFrame(forPackage: package, in: overlay)
            let task = tasks.tasks.first { $0.component == app.key.component && $0.user == app.key.user }
            zoomed = overlay.zoomOpen(
                icon: icons[app.key.component.identifier], anchor: anchor, thumbnail: task.flatMap { thumbnails[$0.id] },
                longest: connectedNow ? LauncherMotionTiming.longestWait : LauncherMotionTiming.longestStart
            ) { [weak self] in
                guard let self else { return true }
                return !self.homeRegionShown && self.tasks.foregroundTask?.component?.packageName == package
            }
        }
        guard connectedNow else {
            openOnceConnected = (app, zoomed)
            return
        }
        send(.open(app.key, animate: !(zoomed && offersMotion)))
    }

    /// Where the app in front closes to: its icon on Home's page or dock in
    /// front, in `view`'s points, for one app's scene outside PC mode; nil
    /// for the middle of the screen.
    func closeAnchor(in view: UIView) -> CGRect? {
        closingPackage.flatMap { homeAnchors?.iconFrame(forPackage: $0, in: view) }
    }

    /// Home leaves out the icon the app in front closes onto while its card
    /// is out over Home (`out`), or puts it back.
    func leaveOutCloseIcon(_ out: Bool) {
        homeAnchors?.leaveOutIcon(forPackage: out ? closingPackage : nil)
    }

    /// The package of the app in front where it closes onto its icon.
    private var closingPackage: String? {
        let task = tasks.foregroundTask
        guard bar?.kind != .taskbar, LauncherZoom.closesOntoIcon(task) else { return nil }
        return task?.component?.packageName
    }

    /// Whether the frame shown has Home's region in it: Home shows.
    var homeRegionShown: Bool {
        screen?.displayLayers.contains { Int($0.id) == home.region } ?? false
    }

    /// Home's view while its region is not shown, for the motion to show
    /// behind an app; the region takes it back as it shows.
    var lendableHome: UIView? {
        homeContainer.superview == nil ? homeContainer : nil
    }

    /// Whether a swipe up from the gesture bar brings Home's dock out before
    /// the app shrinks: on a large screen in gesture navigation (the host
    /// draws the pill), with an app in front and a Home that has the dock.
    var dockStage: Bool {
        homeAnchors != nil && bar?.kind == .gestures && !home.visible && !overviewShown && tasks.foregroundTask != nil
    }

    func revealDock(_ progress: Double) {
        homeAnchors?.revealDock(CGFloat(min(max(progress, 0), 1)))
    }

    func settleDock(shown: Bool) {
        guard let homeAnchors else { return }
        dockShown = shown
        homeAnchors.settleDock(shown: shown)
    }

    /// The app goes Home under `motion`: the dock out over it is Home's.
    func leaveDock(to motion: LauncherMotionView) {
        dockShown = false
        homeAnchors?.leaveDock(to: motion)
    }

    /// A tablet's cards have its dock in them, as iPadOS's app switcher has:
    /// the dock out over the app moves into them, or comes up there.
    func dockJoinsCards(_ cards: UIView) {
        guard homeAnchors != nil, bar?.kind == .gestures || bar?.kind == .buttons else { return }
        if homeContainer.showDock(in: cards) { dockShown = true }
    }

    /// The dock left out over an app goes.
    private func putDockAway() {
        if dockShown { settleDock(shown: false) }
    }

    /// A touch on Android's screen, not on the launcher's own views over it
    /// (`SessionTouches`): a dock left out over the app goes.
    func screenTouched() {
        if !overviewShown { putDockAway() }
    }

    // MARK: An app dragged out of the dock

    /// Where an app dragged out of the dock floating over the app in front
    /// can go, in `view`'s points (`LauncherDockDrop`, without the dock); nil
    /// where nothing comes of a drag: no app in front, Home or the cards
    /// showing, a mode other than tablet's, or a guest that offers neither
    /// split screen nor Slide Over.
    func dockDrop(in view: UIView) -> LauncherDockDrop? {
        guard connectedNow, homeModel.mode == .tablet, bar?.kind != .taskbar, !home.visible, !overviewShown,
              tasks.foregroundTask != nil, let screen
        else { return nil }
        let guest = screen.guestScreenRect ?? screen.bounds
        let rect = view.convert(guest, from: screen)
        let floor = view.convert(CGPoint(x: guest.minX, y: guest.maxY - homeBottomInset), from: screen).y
        let drop = LauncherDockDrop(screen: rect, floor: floor, axis: .of(bar?.split, screen: rect.size),
                                    splits: offersSplitOpen, slideOver: slideOverEnabled)
        return drop.offered ? drop : nil
    }

    /// An app dragged out of the dock let go over the app in front at
    /// `target`, or sent there by VoiceOver: Android's split screen shows it
    /// at that side, or Slide Over at its side; the dock goes.
    func dockDrop(_ app: LauncherApp, at target: LauncherDockDrop.Target) {
        switch target {
        case .none:
            return
        case let .split(position):
            guard offersSplitOpen, connectedNow else { return }
            send(.splitOpen(app.key, position: position))
        case let .slideOver(side):
            bubble(.open(app.key, side: side))
        }
        putDockAway()
    }

    // MARK: PC mode's taskbar

    /// A click on an open window: the one in front minimizes, any other
    /// comes to the front.
    func taskbarSelect(_ task: LauncherTask) {
        overlay.hideAppMenu()
        send(.task(id: task.id, action: tasks.taskbarAction(for: task)))
    }

    func toggleAppMenu() {
        overlay.toggleAppMenu()
    }

    /// An app of the menu opens; in PC mode the guest opens it in a desktop window.
    func openFromAppMenu(_ app: LauncherApp) {
        overlay.hideAppMenu()
        send(.open(app.key))
    }

    func panel(_ panel: LauncherPanel) {
        overlay.hideAppMenu()
        send(.panel(panel))
    }

    // MARK: Slide Over

    /// A request of Slide Over's bubbles, while the guest is the bubble bar.
    func bubble(_ command: LauncherBubbleCommand) {
        guard slideOverEnabled, connectedNow else { return }
        slideOverReturn.hostAsks(command)
        send(.bubble(command))
    }

    /// Shows again the panel Home or the cards put away once an app is in
    /// front (`LauncherSlideOverReturn`).
    private func returnSlideOver() {
        let app = !home.visible && !overviewShown && tasks.foregroundTask != nil
        if let key = slideOverReturn.screenChanged(appInFront: app) { bubble(.show(key: key)) }
    }

    var connectedToGuest: Bool { connectedNow }

    var displayView: GuestMetalView? { screen }

    func thumbnail(for task: LauncherTask) -> UIImage? {
        thumbnails[task.id]
    }

    /// The task whose frame shows now, when it is one.
    private func captureTarget(active: Bool) -> Int? {
        LauncherCapture.task(tasks, homeVisible: home.visible, overviewShown: overviewShown, shade: home.shade,
                             active: active, gesture: gestureMoving)
    }

    /// Copies the frame shown for task `id`, upright as Android draws it;
    /// none while SystemUI's shade is over it.
    func capture(_ id: Int) {
        guard !home.shade, let image = screen?.copyShownFrame(pixelWidth: LauncherCapture.pixelWidth) else { return }
        thumbnails.record(LauncherOverlayFrame.upright(image, turns: home.rotation), for: id)
    }

    /// The frame of the task in front is copied a moment after it comes to
    /// the front and then every few seconds while it stays.
    private func updateCapture() {
        let target = captureTarget(active: active)
        guard target != capturing else { return }
        captureTask?.cancel()
        captureTask = nil
        capturing = target
        guard let target else { return }
        captureTask = Task { [weak self] in
            try? await Task.sleep(for: LauncherCapture.firstDelay)
            while !Task.isCancelled, self?.captureStep(target) == true {
                try? await Task.sleep(for: LauncherCapture.interval)
            }
        }
    }

    /// Copies the frame of task `target` if it is still the one in front.
    private func captureStep(_ target: Int) -> Bool {
        guard capturing == target else { return false }
        capture(target)
        return true
    }
}
