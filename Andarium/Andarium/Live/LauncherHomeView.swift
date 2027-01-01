// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// Where an app's icon is: on a page of Home, in an open folder, in the
/// dock (pinned, or a tablet's recent app), in the App Library (its page or
/// an open folder of it), or found by a search or in the App Library's list.
enum LauncherPlace: Equatable {
    case home
    case folder(String)
    case dock
    case recent
    case library
    case libraryFolder
    case found
}

/// The pages of Home's pager: the Today page of widgets, Home's screens and
/// the App Library, always the last.
enum LauncherPagerPage: Hashable {
    case today
    case screen(Int)
    case library
}

/// An icon whose frame Home keeps for the launcher's motion
/// (`LauncherHomeAnchoring`): an item of a screen, or of the dock.
enum LauncherAnchor: Hashable {
    case screen(Int, LauncherItemID)
    case dock(LauncherItemID)
    case recent(LauncherAppKey)
}

/// Where Home's parts are, in the home view's coordinate space, as the views
/// last laid them out: what a drop's location is over.
struct LauncherHomeGeometry {
    static let space = "launcher.home"

    var bounds = CGRect.zero
    /// The grid of Home's screens.
    var grid = CGRect.zero
    /// The open folder's panel, and its grid of apps as it is scrolled.
    var folderPanel = CGRect.zero
    var folderGrid = CGRect.zero
    var folderColumns = 3
    static let folderRow: CGFloat = 96
    /// The dock's bar, and its pinned items by place.
    var dock = CGRect.zero
    var dockItems: [Int: CGRect] = [:]
    /// The Today page's widgets, by id.
    var today: [String: CGRect] = [:]
    /// The field of the search that is open.
    var searchBar = CGRect.zero
    /// The icons' frames, as they last moved.
    var anchors: [LauncherAnchor: CGRect] = [:]
}

/// What the native Home shows and does, which `NativeLauncher` keeps.
@Observable
final class LauncherHomeModel {
    /// Every app the launcher lists, in its order.
    var apps: [LauncherApp] = [] {
        didSet { updateLibrary() }
    }
    /// Home: the layout with the apps it does not place
    /// (`LauncherPlacement.effective`, or for an older launcher
    /// `LauncherArrangement.effective`).
    var layout = LauncherLayout() {
        didSet {
            updateWeather()
            // A folder that dissolved, or went, closes.
            if let id = openFolder, folderItem(id) == nil {
                openFolder = nil
                renaming = false
                leftFolder = false
            }
        }
    }
    /// Icons by component.
    var icons: [String: UIImage] = [:]
    /// The parts of the region Android's bars cover.
    var insets = UIEdgeInsets.zero
    /// Whether the guest opens an app's details.
    var offersInfo = false
    /// Whether the guest opens an app in Slide Over (tablet mode, `launcher.slideover`).
    var offersSlideOver = false
    /// Whether the guest's launcher takes pages, folders and widgets
    /// (`launcher.layout2`); without, Home is one list of apps.
    var rich = false
    /// Whether it takes version 3 (`launcher.layout3`): items at cells, the
    /// dock and the Today page.
    var placed = false
    /// Whether the guest performs a web search (`launcher.search`).
    var offersSearch = false
    /// The screen's mode: a phone's Home, a tablet's (with its dock's recent
    /// apps), or PC mode's (whose taskbar is the dock).
    var mode = LauncherMode.phone
    /// Android's recent tasks, most recent first, for the tablet's dock and
    /// the suggestions.
    var tasks: [LauncherTask] = [] {
        didSet { if tasks != oldValue { updateLibrary() } }
    }
    /// The on-device model's categories, by package and version.
    var categories = LauncherCategoryCache() {
        didSet { if categories != oldValue { updateLibrary() } }
    }
    /// Whether Home shows, with Andarium in front: the weather is read only then.
    var shown = false {
        didSet {
            weather?.shown = shown
            if !shown, editing { endEditing() }
        }
    }

    /// The page the pager shows.
    var page: LauncherPagerPage? = .screen(0)
    /// The pager is moving: a field that takes the keyboard now would stop it
    /// between two pages, as UIKit scrolls to show it.
    @ObservationIgnored var pageTurning = false
    /// A search is open: Home's, or the App Library's with its list.
    var searchOpen = false {
        didSet { if searchOpen != oldValue { panelChanged() } }
    }
    var query = ""
    /// The search is the App Library's, not Home's.
    var searchesLibrary = false
    /// The finger that pulls a search out. Once it is ready, Home's button
    /// has become the field.
    private(set) var pull = LauncherSearchPull()
    /// What the keyboard covers of the screen's foot while a search has it.
    var searchKeyboard: CGFloat = 0
    /// Spotlight's own spring (stiffness 178.7, damping 21.4).
    static let searchSpring = Animation.interpolatingSpring(stiffness: 178.7, damping: 21.4)
    /// Whether a search is out, and not hidden by an app dragged out of it.
    private var searchOut: Bool { searchOpen && !leftLibrary }
    /// Whether Home's search, or the App Library's, is out or on its way.
    var showsSearch: Bool { !searchesLibrary && (searchOpen || pull.distance > 0) }
    var showsList: Bool { searchesLibrary && (searchOpen || pull.distance > 0) }
    /// How far Home, or the App Library's page, has gone out of focus behind
    /// its search, 0 to 1.
    private var blurred: Double { leftLibrary ? 0 : searchOpen ? 1 : pull.blur }
    var homeBlurred: Double { searchesLibrary ? 0 : blurred }
    var libraryBlurred: Double { searchesLibrary ? blurred : 0 }
    /// How much of Home's suggestions shows, and of the App Library's list:
    /// all of it once it is open.
    var suggestionsShown: Double { leftLibrary ? 0 : searchOpen ? 1 : 0.75 * pull.progress }
    var listShown: Double {
        leftLibrary ? 0 : searchOpen ? 1 : LauncherHomeMetrics.ramp(pull.distance, from: 60, to: 240)
    }
    /// Whether Home's search button is its field.
    var searchWide: Bool { !searchesLibrary && (searchOut || pull.ready) }
    /// How far down Home and its search button are.
    var homeDrop: CGFloat { searchesLibrary ? 0 : searchOut ? 40 : pull.home }
    /// The pages whose content is scrolled down from its top, where a finger
    /// going down scrolls it back.
    @ObservationIgnored private(set) var scrolledDown: Set<LauncherPagerPage> = []

    func scrolled(_ page: LauncherPagerPage, down: Bool) {
        if down { scrolledDown.insert(page) } else { scrolledDown.remove(page) }
    }

    var openFolder: String? {
        didSet { if (openFolder != nil) != (oldValue != nil) { panelChanged() } }
    }
    var renaming = false
    /// A folder of the App Library that is open.
    var openLibraryFolder: LauncherLibraryPanel? {
        didSet { if (openLibraryFolder != nil) != (oldValue != nil) { panelChanged() } }
    }
    /// The widget gallery, for a page of Home (its layout page) or the Today page.
    var picker: LauncherWidgetTarget? {
        didSet {
            guard (picker != nil) != (oldValue != nil) else { return }
            panelChanged()
            pickerChanged(picker != nil)
        }
    }
    /// Home is being edited (`startEditing`).
    var editing = false {
        didSet {
            guard editing != oldValue else { return }
            panelChanged()
            editingChanged()
        }
    }
    /// What the edit mode's menu opened.
    var editor: LauncherEditor? {
        didSet {
            guard editor != oldValue else { return }
            if editor == .wallpaper { wallpapers.edit() } else if oldValue == .wallpaper { wallpapers.end(keep: false) }
            panelChanged()
            editingChanged()
        }
    }
    /// The item whose picture is taken just now: without the edit mode's button, and still.
    var posing: LauncherItemID?
    /// Whether Home's icons are large, without their names.
    var largeIcons = UserDefaults.standard.bool(forKey: LauncherHomeModel.largeIconsKey) {
        didSet { UserDefaults.standard.set(largeIcons, forKey: Self.largeIconsKey) }
    }
    private static let largeIconsKey = "LauncherLargeIcons"
    /// What is behind Home's icons.
    @ObservationIgnored let wallpapers = LauncherWallpaperStore.shared
    /// Android's own widgets, once something in the guest hosts them.
    @ObservationIgnored weak var androidWidgets: (any LauncherWidgetHosting)?
    /// Whether a panel is over Home's pages, or they are being edited:
    /// Android's Back and Home come to Home first.
    var panelOpen: Bool {
        searchOpen || openFolder != nil || picker != nil || openLibraryFolder != nil || editing || editor != nil
    }
    /// A drag is over Home: a new page follows the last.
    var dragging = false
    /// The dragged app left the open folder, which hides until the drop.
    var leftFolder = false
    /// An app dragged out of a search, the App Library's list or one of its
    /// folders: that hides, and closes at the drop.
    var leftLibrary = false
    /// The item whose menu is open or that a finger just lifted, and the one
    /// that moves with it until it has landed: its place on Home is empty, as
    /// the picture is the icon itself (`LauncherHomeDrag`).
    var lifted: LauncherLifted?
    var carried: LauncherItemID?
    /// How far the page beside the one shown looks in while a drag waits at
    /// that side, in points.
    private(set) var peek: CGFloat = 0
    /// Where the drag would land now, for the highlight of a folder to be.
    var hover: LauncherDrop?
    /// The icon of the app whose card is out over Home, which Home leaves
    /// out until the card is back on it, as iOS's does
    /// (`LauncherHomeAnchoring.leaveOutIcon`).
    var leftOut: LauncherAnchor?
    /// The dock is out over the app in front (`LauncherFloatingDock`): it
    /// stands where Home's own is, which Home leaves out behind the app.
    var dockOut = false
    /// The weather widget's forecast, while a weather widget is on Home.
    private(set) var weather: LauncherWeatherSource?
    /// The App Library's suggestions, recently added apps and folders.
    private(set) var library = LauncherLibrary()

    /// The grid the screen shown is on.
    @ObservationIgnored var grid = LauncherGrid(columns: 4, rows: 6)
    @ObservationIgnored var geometry = LauncherHomeGeometry()
    /// Where the pictures of Home's items are (`LauncherItemMark`).
    @ObservationIgnored let marks = NSHashTable<LauncherItemMark>.weakObjects()
    /// Whether pages go from the right to the left.
    @ObservationIgnored var rightToLeft = false
    /// What the drag that started last carries, and from where.
    @ObservationIgnored var dragged: LauncherLifted?
    @ObservationIgnored private var flip: Task<Void, Never>?
    @ObservationIgnored private var edge = 0

    @ObservationIgnored var open: (LauncherApp) -> Void = { _ in }
    @ObservationIgnored var info: (LauncherAppKey) -> Void = { _ in }
    @ObservationIgnored var slideOver: (LauncherAppKey) -> Void = { _ in }
    /// Applies an edit to Home's layout.
    @ObservationIgnored var edit: ((LauncherLayout) -> LauncherLayout) -> Void = { _ in }
    @ObservationIgnored var search: (String) -> Void = { _ in }
    /// A panel opened over Home, or the last one closed (`panelOpen`).
    @ObservationIgnored var panelChanged: () -> Void = {}
    /// Android's Home, from the dock over an app.
    @ObservationIgnored var goHome: () -> Void = {}
    /// An app opened from the dock over an app: the dock goes.
    @ObservationIgnored var launched: () -> Void = {}
    /// The haptics: one is near, as a drag waits at a side for the page
    /// there, and one is felt, as that page came.
    @ObservationIgnored var impactNears: () -> Void = {}
    @ObservationIgnored var impact: () -> Void = {}
    /// The edit mode, or what its menu opened, came or went.
    @ObservationIgnored var editingChanged: () -> Void = {}
    /// The widget gallery opens or closes, a question comes, and a photo is
    /// to be chosen: each a sheet or an alert of the system's.
    @ObservationIgnored var pickerChanged: (Bool) -> Void = { _ in }
    @ObservationIgnored var confirm: (LauncherConfirmation) -> Void = { _ in }
    @ObservationIgnored var pickPhoto: () -> Void = {}

    /// Home's shape on this screen.
    var shape: LauncherHomeShape { .of(mode) }

    /// Whether the dock shows: a guest that pins apps, or a tablet's recent
    /// apps and App Library; PC mode's taskbar stands in for it.
    var showsDock: Bool { mode != .pc && (placed || mode == .tablet) }

    /// Whether the Today page is there: a guest that keeps its widgets.
    var showsToday: Bool { placed }

    // MARK: What shows

    /// What takes a long press: the panel in front, else Home's pages and dock.
    var frontLayer: LauncherLayer? {
        if picker != nil || editor != nil { return nil }
        if openFolder != nil { return .folder }
        if openLibraryFolder != nil { return .libraryFolder }
        if searchOpen { return .search }
        return pull.distance > 0 ? nil : .home
    }

    /// Whether an item's own place is empty: a finger has it.
    func isAway(_ id: LauncherItemID, from place: LauncherPlace) -> Bool {
        (carried == id && !place.keeps) || lifted == LauncherLifted(id: id, place: place)
    }

    /// Home's screens on `grid`; while Home is edited or a drag is over it,
    /// an empty one after them.
    func screens(on grid: LauncherGrid) -> [LauncherScreen] {
        var screens = placed ? LauncherPlacement.screens(layout, apps: apps, grid: grid)
            : LauncherArrangement.screens(layout, apps: apps, grid: grid)
        if dragging || editing, rich, screens.last?.cells.isEmpty == false {
            screens.append(LauncherScreen(page: layout.pages.count, cells: []))
        }
        return screens
    }

    /// The pager's pages, in order.
    func pages(_ count: Int) -> [LauncherPagerPage] {
        (showsToday ? [.today] : []) + (0..<count).map(LauncherPagerPage.screen) + [.library]
    }

    /// The place of the page shown in the pager, from its left.
    var pageShown: Int {
        let all = pages(screens(on: grid).count)
        let index = all.firstIndex(of: page ?? .screen(0)) ?? 0
        return rightToLeft ? all.count - 1 - index : index
    }

    /// The dock's pinned items, recent apps and App Library button.
    var dock: LauncherDockContent {
        LauncherDock.content(layout, apps: apps, tasks: tasks, tablet: mode == .tablet)
    }

    private func folderItem(_ id: String) -> LauncherFolder? {
        placed ? LauncherPlacement.folder(id, in: layout) : LauncherArrangement.folder(id, in: layout)
    }

    /// A folder as it shows: the folder and the apps of it that show.
    func folder(_ id: String) -> (LauncherFolder, [LauncherApp])? {
        guard let folder = folderItem(id) else { return nil }
        let hidden = Set(layout.hidden)
        let byKey = Dictionary(apps.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = folder.apps.compactMap { hidden.contains($0) ? nil : byKey[$0] }
        return shown.isEmpty ? nil : (folder, shown)
    }

    /// Whether the app is on Home, alone or in a folder, on a page that is not
    /// left out or in the dock.
    func onHome(_ key: LauncherAppKey) -> Bool {
        !layout.hidden.contains(key) && (layout.pages.enumerated().contains { page, items in
            !layout.hiddenPages.contains(page) && items.contains { $0.apps.contains(key) }
        } || layout.dock.contains { $0.apps.contains(key) })
    }

    private func updateLibrary() {
        let made = LauncherLibrary.make(apps, cache: categories, tasks: tasks)
        if made != library { library = made }
    }

    // MARK: Panels

    func launch(_ app: LauncherApp) {
        endDrag()
        endEditing()
        open(app)
        closePanels()
        launched()
    }

    /// Home's search, as Spotlight's, or the App Library's with its list
    /// (`library`); its field takes the keyboard.
    func openSearch(library: Bool = false) {
        endEditing()
        searchesLibrary = library
        openFolder = nil
        picker = nil
        openLibraryFolder = nil
        withAnimation(Self.searchSpring) {
            searchOpen = true
            pull = LauncherSearchPull()
        }
    }

    func closeSearch() {
        withAnimation(Self.searchSpring) { searchOpen = false }
        query = ""
    }

    /// A finger sets out downwards: whether it pulls the search of the page
    /// out, which it does at the page's top with nothing over it.
    func beginSearchPull() -> Bool {
        let page = page ?? .screen(0)
        guard !editing, !panelOpen, !dragging, lifted == nil, carried == nil, !scrolledDown.contains(page) else { return false }
        searchesLibrary = page == .library
        return true
    }

    /// The finger has pulled the search out this far.
    func pullSearch(to distance: CGFloat) {
        var next = pull
        next.move(to: distance)
        if next.ready == pull.ready {
            pull = next
        } else {
            withAnimation(Self.searchSpring) { pull = next }
        }
    }

    /// The finger that pulled the search out let go of it: it opens where it
    /// was ready, or would be by the finger's speed (`projected`), or goes back.
    func endSearchPull(projected: CGFloat) {
        guard pull.distance > 0 else { return }
        if pull.opens(projected: projected) {
            openSearch(library: searchesLibrary)
        } else {
            withAnimation(Self.searchSpring) { pull = LauncherSearchPull() }
        }
    }

    /// The App Library, the last page.
    func showLibrary() {
        closePanels()
        withAnimation(.spring(duration: 0.4)) { page = .library }
    }

    func showFolder(_ id: String, renaming: Bool = false) {
        self.renaming = renaming
        leftFolder = false
        withAnimation(.spring(duration: 0.3)) { openFolder = id }
    }

    func closeFolder() {
        withAnimation(.spring(duration: 0.25)) { openFolder = nil }
        renaming = false
        leftFolder = false
    }

    func showLibraryFolder(_ panel: LauncherLibraryPanel) {
        withAnimation(.spring(duration: 0.3)) { openLibraryFolder = panel }
    }

    func closeLibraryFolder() {
        withAnimation(.spring(duration: 0.25)) { openLibraryFolder = nil }
    }

    /// Home again, as Android's Home gesture over it leaves it.
    /// Closes every panel; false when none was open.
    @discardableResult
    func closePanels() -> Bool {
        let open = searchOpen || openFolder != nil || openLibraryFolder != nil || picker != nil
        if searchOpen { closeSearch() }
        if openFolder != nil { closeFolder() }
        if openLibraryFolder != nil { closeLibraryFolder() }
        picker = nil
        return open
    }

    /// Home again over Home, as on iOS: what the edit mode's menu opened
    /// closes, the edit mode ends, the panels close, or with none of these the
    /// first page of apps comes.
    func homeAgain() {
        if editor != nil { return closeEditor() }
        if picker != nil {
            picker = nil
            return
        }
        if editing { return endEditing() }
        guard !closePanels(), page != .screen(0) else { return }
        withAnimation(.spring(duration: 0.4)) { page = .screen(0) }
    }

    /// Android's Back over Home: the panel in front closes. False when none is open.
    func closeFrontPanel() -> Bool {
        if picker != nil {
            picker = nil
        } else if editor != nil {
            closeEditor()
        } else if openFolder != nil {
            closeFolder()
        } else if openLibraryFolder != nil {
            closeLibraryFolder()
        } else if searchOpen {
            closeSearch()
        } else if editing {
            endEditing()
        } else {
            return false
        }
        return true
    }

    /// The search, submitted: the first app found, or a web search.
    func submitSearch() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let app = LauncherDrawer.apps(apps, matching: text).first {
            launch(app)
        } else if offersSearch {
            webSearch()
        }
    }

    func webSearch() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard offersSearch, !text.isEmpty else { return }
        search(text)
        closePanels()
    }

    // MARK: Edits

    func remove(_ id: LauncherItemID) {
        if placed {
            let shape = shape
            edit { LauncherPlacement.removing(id, in: $0, shape: shape) }
        } else {
            edit { LauncherArrangement.removing(id, in: $0) }
        }
        if case let .folder(folder) = id, folder == openFolder { closeFolder() }
    }

    func addToHome(_ key: LauncherAppKey) {
        if placed {
            let shape = shape
            edit { LauncherPlacement.adding(key, in: $0, shape: shape) }
        } else {
            let apps = apps, grid = grid
            edit { LauncherArrangement.adding(key, in: $0, apps: apps, grid: grid) }
        }
    }

    func takeOut(_ key: LauncherAppKey, of folder: String) {
        if placed {
            let shape = shape
            edit { LauncherPlacement.takingOut(key, of: folder, in: $0, shape: shape) }
        } else {
            edit { LauncherArrangement.takingOut(key, of: folder, in: $0) }
        }
    }

    func rename(_ folder: String, to name: String) {
        if placed {
            let shape = shape
            edit { LauncherPlacement.renaming(folder, to: name, in: $0, shape: shape) }
        } else {
            edit { LauncherArrangement.renaming(folder, to: name, in: $0) }
        }
    }

    /// The widget gallery for the page shown: a page of Home, or the Today page.
    func openPicker() {
        guard rich else { return }
        if page == .today {
            picker = .today
            return
        }
        let screens = screens(on: grid)
        let index = if case let .screen(index) = page ?? .screen(0) { index } else { screens.count - 1 }
        picker = .page(screens[min(max(index, 0), screens.count - 1)].page)
    }

    /// A new widget where the gallery was opened; the weather widget then
    /// asks for the location.
    func addWidget(_ offer: LauncherWidgetOffer, span: LauncherSpan) {
        guard let target = picker else { return }
        if placed {
            let shape = shape
            let page: Int? = if case let .page(page) = target { page } else { nil }
            edit { layout in
                let widget = offer.widget(id: layout.newID(), span: span)
                return LauncherPlacement.adding(widget, page: page, in: layout, shape: shape)
            }
        } else if case let .page(page) = target {
            let apps = apps, grid = grid
            edit { layout in
                let widget = offer.widget(id: layout.newID(), span: span)
                return LauncherArrangement.adding(widget, page: page, in: layout, apps: apps, grid: grid)
            }
        }
        picker = nil
        if offer.kind == .weather { weather?.ask() }
    }

    private func updateWeather() {
        let wanted = layout.allItems.contains { item in
            if case let .widget(widget) = item { return widget.kind == .weather }
            return false
        }
        if wanted, weather == nil {
            weather = LauncherWeatherSource()
            weather?.shown = shown
        } else if !wanted, let weather {
            weather.shown = false
            self.weather = nil
        }
    }

    /// The menu of an app, by where it is.
    func actions(on app: LauncherApp, at place: LauncherPlace) -> [LauncherItemAction] {
        var actions: [LauncherItemAction] = []
        if offersInfo {
            actions.append(LauncherItemAction(title: String(localized: "App Info"), symbol: "info.circle") { [info] in
                info(app.key)
            })
        }
        if offersSlideOver {
            actions.append(LauncherItemAction(title: String(localized: "Open in Slide Over"),
                                              symbol: "rectangle.righthalf.inset.filled") { [slideOver] in slideOver(app.key) })
        }
        if case let .folder(id) = place {
            actions.append(LauncherItemAction(title: String(localized: "Remove from Folder"), symbol: "folder.badge.minus") {
                [weak self] in self?.takeOut(app.key, of: id)
            })
        }
        if !place.keeps {
            actions += editAction
            actions.append(removal(of: .app(app.key)))
        } else if !onHome(app.key) {
            actions.append(LauncherItemAction(title: String(localized: "Add to Home Screen"), symbol: "plus.square") {
                [weak self] in self?.addToHome(app.key)
            })
        }
        return actions
    }

    func actions(on folder: LauncherFolder) -> [LauncherItemAction] {
        [LauncherItemAction(title: String(localized: "Rename"), symbol: "pencil") { [weak self] in
            self?.showFolder(folder.id, renaming: true)
        }] + editAction + [removal(of: .folder(folder.id))]
    }

    func actions(on widget: LauncherWidget) -> [LauncherItemAction] {
        editAction + [removal(of: .widget(widget.id), title: String(localized: "Remove Widget"))]
    }

    /// The edit mode from an item's menu, as on iOS; an open folder stays open.
    private var editAction: [LauncherItemAction] {
        guard rich, !editing else { return [] }
        return [LauncherItemAction(title: String(localized: "Edit Home Screen"),
                                   symbol: mode == .phone ? "apps.iphone" : "apps.ipad") { [weak self] in self?.editing = true }]
    }

    private func removal(
        of id: LauncherItemID, title: String = String(localized: "Remove from Home Screen")
    ) -> LauncherItemAction {
        LauncherItemAction(title: title, symbol: "minus.circle", removes: true) { [weak self] in
            withAnimation(.spring(duration: 0.35)) { self?.remove(id) }
        }
    }

    // MARK: Drags

    /// A finger took an item with it, which starts the edit mode, as on iOS.
    func carry(_ item: LauncherLifted) {
        dragged = item
        carried = item.id
        lifted = nil
        leaveLibrary()
        if rich { editing = true }
    }

    /// An app that a finger took out of the App Library or a search goes onto
    /// Home: the App Library slides away to Home's last screen, and its list
    /// and folders, or the search, hide.
    private func leaveLibrary() {
        guard dragged?.place.keeps == true else { return }
        if searchOpen || openLibraryFolder != nil, !leftLibrary {
            withAnimation(.easeOut(duration: 0.25)) { leftLibrary = true }
        }
        if page == .library {
            let last = max(screens(on: grid).count - 1, 0)
            withAnimation(.easeInOut(duration: 0.3)) { page = .screen(last) }
        }
    }

    /// The middle of the dragged icon is at `point`, the finger that has it at `finger`.
    func dragMoved(to point: CGPoint, finger: CGPoint) {
        if !dragging { dragging = true }
        // Again after it left Home, which closes them, and came back.
        leaveLibrary()
        let target = hit(at: point)
        switch target {
        case .screen, .dock, .today:
            if openFolder != nil, !leftFolder { leftFolder = true }
        case .folder, .none:
            break
        }
        let drop = proposal(at: target)
        if hover != drop { hover = drop }
        followEdge(finger)
    }

    /// Where the dragged item would land at `target`.
    private func proposal(at target: LauncherHomeHit) -> LauncherDrop? {
        guard let dragged, rich else { return nil }
        switch target {
        case let .screen(screen, column, row):
            return placed
                ? LauncherPlacement.drop(dragged.id, column: column, row: row, on: screen, grid: grid, layout: layout)
                : LauncherArrangement.drop(dragged.id, column: column, row: row, on: screen, grid: grid, layout: layout)
        case let .dock(index, over):
            guard placed else { return nil }
            if let over, case .app = dragged.id, over != dragged.id { return .combine(over) }
            return .dock(index: index)
        case let .today(index):
            return placed ? .today(index: index) : nil
        case .folder, .none:
            return nil
        }
    }

    func dragExited() {
        endDrag()
        if leftFolder { closeFolder() }
    }

    /// The drag ended at `target`: its item goes there, and what it pushes
    /// aside glides.
    func drop(_ id: LauncherItemID, at target: LauncherHomeHit) {
        peek = 0
        withAnimation(.spring(duration: 0.35)) {
            place(id, at: target)
            endDrag()
            if leftFolder || openFolder == nil { closeFolder() }
        }
    }

    private func place(_ id: LauncherItemID, at target: LauncherHomeHit) {
        let shape = shape
        switch target {
        case let .folder(folderID, cell):
            guard case let .app(key) = id, let (folder, shown) = self.folder(folderID) else { return }
            // The place of the app shown in that cell, in the folder's own list.
            var index = shown.indices.contains(cell) ? folder.apps.firstIndex(of: shown[cell].key) ?? folder.apps.count
                : folder.apps.count
            if let at = folder.apps.firstIndex(of: key), at < index { index += 1 }
            if placed {
                edit { LauncherPlacement.inserting(key, intoFolder: folderID, at: index, in: $0, shape: shape) }
            } else {
                edit { LauncherArrangement.inserting(key, intoFolder: folderID, at: index, in: $0) }
            }
        case .screen, .dock, .today:
            let saved = dragged
            dragged = LauncherLifted(id: id, place: saved?.place ?? .home)
            defer { dragged = saved }
            guard var drop = proposal(at: target) else { return }
            if placed {
                edit { LauncherPlacement.dropping(id, drop, in: $0, shape: shape, newID: $0.newID()) }
            } else {
                if !rich, case let .combine(target) = drop { drop = .onto(target) }
                edit { LauncherArrangement.dropping(id, drop, in: $0, newID: $0.newID()) }
            }
        case .none:
            break
        }
    }

    func endDrag() {
        dragging = false
        hover = nil
        flip?.cancel()
        flip = nil
        edge = 0
        if peek != 0 { withAnimation(.spring(duration: 0.3)) { peek = 0 } }
        if leftLibrary {
            // Closed first: it does not come back for a moment.
            if searchOpen { closeSearch() }
            if openLibraryFolder != nil { closeLibraryFolder() }
            leftLibrary = false
        }
    }

    /// What a point of the home view is over: a place in the open folder,
    /// the dock, a widget's place on the Today page, or a cell of the screen
    /// shown.
    func hit(at point: CGPoint) -> LauncherHomeHit {
        if let id = openFolder, !leftFolder, geometry.folderPanel.contains(point) {
            let grid = geometry.folderGrid
            guard grid.width > 0 else { return .none }
            let columns = geometry.folderColumns
            let column = min(max(Int((point.x - grid.minX) / (grid.width / CGFloat(columns))), 0), columns - 1)
            let row = max(Int((point.y - grid.minY) / LauncherHomeGeometry.folderRow), 0)
            return .folder(id, cell: row * columns + column)
        }
        if showsDock, page != .today, page != .library, geometry.dock.insetBy(dx: -8, dy: -8).contains(point) {
            let pinned = dock.pinned
            let items = pinned.indices.compactMap { geometry.dockItems[$0] }
            // Over the middle of a pinned icon, on it; else between the ones beside the point.
            if let index = items.firstIndex(where: { $0.insetBy(dx: $0.width * 0.2, dy: $0.height * 0.2).contains(point) }),
               pinned.indices.contains(index) {
                return .dock(index: index, over: pinned[index].id)
            }
            return .dock(index: items.filter { $0.midX < point.x }.count, over: nil)
        }
        switch page ?? .screen(0) {
        case .today:
            let ids = layout.today.map(\.id)
            let index = ids.firstIndex { id in
                guard let frame = geometry.today[id] else { return false }
                return frame.minY > point.y || (frame.minY...frame.maxY).contains(point.y) && frame.midX > point.x
            } ?? ids.count
            return .today(index: index)
        case .library:
            return .none
        case let .screen(index):
            let screens = screens(on: grid)
            let area = geometry.grid
            guard area.width > 0, area.height > 0 else { return .none }
            let column = (point.x - area.minX) / (area.width / CGFloat(grid.columns))
            let row = (point.y - area.minY) / (area.height / CGFloat(grid.rows))
            return .screen(screens[min(max(index, 0), screens.count - 1)], column: Double(column), row: Double(row))
        }
    }

    /// The page beside `page` that a drag held at a side turns to: Home's
    /// screens, and the Today page for a widget.
    private func neighbour(_ step: Int) -> LauncherPagerPage? {
        let count = screens(on: grid).count
        switch page ?? .screen(0) {
        case .today:
            return step > 0 ? .screen(0) : nil
        case .library:
            return nil
        case let .screen(index):
            let next = index + step
            if next >= 0, next < count { return .screen(next) }
            if next < 0, showsToday, case .widget = dragged?.id { return .today }
            return nil
        }
    }

    /// Held at a side of Home, the drag turns the page that way, as on iOS
    /// (`LauncherPageTurn`): after a second, during which the page there looks
    /// in, with a tap of the haptics; the next page takes another second.
    private func followEdge(_ finger: CGPoint) {
        let side = LauncherPageTurn.side(finger.x, from: geometry.bounds.minX, to: geometry.bounds.maxX)
        let step = openFolder != nil && !leftFolder ? 0 : rightToLeft ? -side : side
        guard step != edge else { return }
        edge = step
        flip?.cancel()
        flip = nil
        if peek != 0 { withAnimation(.spring(duration: 0.3)) { peek = 0 } }
        guard step != 0 else { return }
        // It runs until the drag leaves the side or ends, which cancel it.
        flip = Task { [weak self] in
            while true {
                if let self, neighbour(step) != nil {
                    impactNears()
                    withAnimation(.timingCurve(0.6, 0.1, 0.9, 0.5, duration: LauncherPageTurn.delay)) {
                        self.peek = CGFloat(-side) * LauncherPageTurn.peek
                    }
                }
                try? await Task.sleep(for: .seconds(LauncherPageTurn.delay))
                guard let self, !Task.isCancelled else { return }
                guard dragging, let next = neighbour(step) else { continue }
                impact()
                withAnimation(Self.searchSpring) {
                    self.page = next
                    self.peek = 0
                }
            }
        }
    }
}

/// Where the widget picker adds a widget.
enum LauncherWidgetTarget: Equatable {
    /// A layout page of Home.
    case page(Int)
    case today
}

/// A folder of the App Library that is open: a category's, or the recently
/// added apps.
enum LauncherLibraryPanel: Hashable {
    case category(LauncherCategory)
    case recentlyAdded
}

/// What a drop's location is over.
enum LauncherHomeHit {
    /// A cell of the open folder's grid, by its place in the apps shown.
    case folder(String, cell: Int)
    /// A point of a screen, in cells from its top left.
    case screen(LauncherScreen, column: Double, row: Double)
    /// A place of the dock between its pinned items, or the middle of one.
    case dock(index: Int, over: LauncherItemID?)
    /// A place among the Today page's widgets.
    case today(index: Int)
    case none
}

/// The native Home: the Today page of widgets, the screens of the launcher's
/// apps, folders and widgets on a grid, and the App Library, paged sideways,
/// with the search button, which is the page dots while the page turns, and
/// the dock below the screens. The button and a pull down on a screen or the
/// Today page open the search, over Home blurred, whose field the button
/// becomes; a long press on an empty place starts the edit mode
/// (`LauncherHomeModel.startEditing`). An app dragged onto another makes a
/// folder with it (on a screen or in the dock), onto a folder joins it;
/// anything dragged elsewhere goes to the cell, the dock's place or the
/// Today page's place it is over; held at a side, the drag turns the page.
struct LauncherHomeView: View {
    @Bindable var model: LauncherHomeModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let area = LauncherHomeMetrics.gridArea(size, model: model)
            let grid = model.placed ? model.shape.grid(width: Double(size.width), height: Double(size.height))
                : LauncherGrid.fitting(width: area.width, height: area.height)
            let screens = model.screens(on: grid)
            let onScreen = if case .screen = model.page ?? .screen(0) { true } else { false }
            // Under its search Home is only a blur, but for an app dragged out
            // of it onto Home. The App Library's search is on its own page.
            let searching = model.searchOpen && !model.searchesLibrary && !model.leftLibrary
            let out = model.homeBlurred
            let pages = model.editor == .pages
            let small = model.editor == .wallpaper
            ZStack(alignment: .topLeading) {
                LauncherBackgroundView(store: model.wallpapers)
                ZStack(alignment: .topLeading) {
                    pager(screens, grid: grid, area: area, size: size)
                        .blur(radius: 24 * out)
                        .accessibilityHidden(searching)
                    // The dock stays in the view and follows the page, so what
                    // shows is the page's whatever animation was cut short.
                    if model.showsDock {
                        let height = LauncherHomeMetrics.dockHeight(model)
                        LauncherDockBar(model: model, floating: false)
                            .frame(width: size.width, height: height)
                            .offset(y: size.height - model.insets.bottom - (onScreen ? height : 0))
                            .opacity(onScreen && !model.dockOut ? 1 : 0)
                            .blur(radius: 24 * out)
                            .allowsHitTesting(onScreen)
                            .accessibilityHidden(!onScreen || searching)
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .scaleEffect(1 - 0.02 * out)
                .offset(y: model.homeDrop)
                .opacity(pages ? 0 : 1)
                .allowsHitTesting(!searching && !pages)
                .accessibilityHidden(pages)
                (colorScheme == .dark ? Color.black : Color.white)
                    .opacity(0.35 * out)
                    .allowsHitTesting(false)
                if model.showsSearch {
                    LauncherSpotlightView(model: model, size: size)
                        .allowsHitTesting(searching)
                        .transition(.opacity)
                }
                LauncherHomeSearchBar(model: model, count: screens.count, size: size)
                    .opacity(pages ? 0 : 1)
                    .allowsHitTesting((searching || onScreen) && !pages)
                    .accessibilityHidden(pages)
                panels(size: size, grid: grid)
            }
            .animation(.easeInOut(duration: 0.25), value: onScreen)
            .coordinateSpace(.named(LauncherHomeGeometry.space))
            .onChange(of: layoutDirection, initial: true) { model.rightToLeft = layoutDirection == .rightToLeft }
            .onChange(of: grid, initial: true) { model.grid = grid }
            .onChange(of: area, initial: true) {
                model.geometry.grid = area
                model.geometry.bounds = CGRect(origin: .zero, size: size)
            }
            .onChange(of: screens.count) {
                guard case let .screen(index) = model.page, index >= screens.count else { return }
                withAnimation(.easeInOut(duration: 0.3)) { model.page = .screen(screens.count - 1) }
            }
            // The wallpaper's editor shows Home as a picture over its choices.
            .clipShape(RoundedRectangle(cornerRadius: small ? 54 : 0, style: .continuous))
            .scaleEffect(small ? 0.7 : 1)
            .allowsHitTesting(!small)
            .accessibilityHidden(small)
            .background { if small { Color.black } }
            .overlay {
                if small {
                    LauncherWallpaperEditor(model: model, size: size)
                        .transition(.opacity)
                }
            }
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func panels(size: CGSize, grid: LauncherGrid) -> some View {
        if let id = model.openFolder, let (folder, apps) = model.folder(id) {
            LauncherFolderPanel(model: model, folder: folder, apps: apps, size: size, grid: grid)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
        if let panel = model.openLibraryFolder {
            LauncherLibraryFolderPanel(model: model, panel: panel, size: size)
                .opacity(model.leftLibrary ? 0 : 1)
                .allowsHitTesting(!model.leftLibrary)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
        if model.editor == .pages {
            LauncherPagesEditor(model: model, size: size, grid: grid)
                .transition(.opacity.combined(with: .scale(scale: 1.1)))
        }
        if model.editor == .customize {
            LauncherCustomizePanel(model: model, size: size)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func pager(_ screens: [LauncherScreen], grid: LauncherGrid, area: CGRect, size: CGSize) -> some View {
        ScrollViewReader { proxy in
            pages(screens, grid: grid, area: area, size: size)
                // The Today page comes first: Home opens on its first screen.
                .onAppear { proxy.scrollTo(model.page ?? .screen(0)) }
                // A scroll that Home's going away cut short, or a new size,
                // ends on its page.
                .onChange(of: model.shown) { _, shown in
                    if shown, !model.dragging { proxy.scrollTo(model.page ?? .screen(0)) }
                }
                .onChange(of: size) { proxy.scrollTo(model.page ?? .screen(0)) }
                .onScrollPhaseChange { before, phase, context in
                    model.pageTurning = phase != .idle
                    guard phase == .idle, size.width > 0 else { return }
                    let all = model.pages(screens.count)
                    let offset = context.geometry.contentOffset.x / size.width
                    let turned = Int(offset.rounded())
                    let index = layoutDirection == .rightToLeft ? all.count - 1 - turned : turned
                    guard all.indices.contains(index) else { return }
                    if abs(offset - CGFloat(turned)) > 0.01 {
                        // Something stopped the pager between two pages.
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(model.page ?? all[index]) }
                    } else if before == .decelerating || before == .interacting, model.page != all[index] {
                        // The page is the one a finger left the pager on.
                        model.page = all[index]
                    }
                }
                // A guest whose offer brings the Today page in front of the
                // screens, or takes it away, leaves Home on its page.
                .onChange(of: model.showsToday) {
                    let page = model.page == .today ? .screen(0) : model.page ?? .screen(0)
                    model.page = page
                    proxy.scrollTo(page)
                }
        }
    }

    private func pages(_ screens: [LauncherScreen], grid: LauncherGrid, area: CGRect, size: CGSize) -> some View {
        ScrollView(.horizontal) {
            // Every page is laid out at its width: a lazy stack places a page
            // after ones it has not made at a guess, off the paging.
            HStack(spacing: 0) {
                ForEach(model.pages(screens.count), id: \.self) { page in
                    Group {
                        switch page {
                        case .today:
                            LauncherTodayView(model: model, size: size, grid: grid)
                        case let .screen(index):
                            LauncherScreenView(model: model, screen: screens[index], index: index, grid: grid, area: area)
                        case .library:
                            LauncherLibraryView(model: model, size: size)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .id(page)
                }
            }
            .scrollTargetLayout()
            .offset(x: model.peek)
        }
        // An item in the finger turns the pages itself (`followEdge`): UIKit
        // would scroll them along, past the last one too.
        .scrollDisabled(model.dragging || model.carried != nil)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $model.page)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        // The App Library's search goes with its page, as iOS's does; a drag
        // out of its list needs it until the drop.
        .onChange(of: model.page) { _, page in
            if page != .library, model.searchOpen, model.searchesLibrary, !model.dragging { model.closeSearch() }
        }
        .gesture(LauncherPull(model: model))
    }
}

/// A finger that goes down on a page at its top, and more down than sideways
/// as it sets out, pulls the search out, as it does Spotlight: the App
/// Library's on its page, Home's on a screen and the Today page. It is UIKit's
/// pan: the pager holds touches back from SwiftUI's gestures at first, which
/// leaves a slow finger's first stretch out. For the same reason the way counts
/// from where the finger came down, and not from where it was known to pull.
private struct LauncherPull: UIGestureRecognizerRepresentable {
    let model: LauncherHomeModel

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(model: model) }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let distance = pan.location(in: pan.view).y - context.coordinator.start - Coordinator.slack
        switch pan.state {
        case .began, .changed:
            model.pullSearch(to: distance)
        case .ended:
            model.endSearchPull(projected: distance + LauncherProjection.distance(of: pan.velocity(in: pan.view).y))
        case .cancelled, .failed:
            model.endSearchPull(projected: 0)
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private let model: LauncherHomeModel
        /// Where the finger came down.
        private(set) var start: CGFloat = 0
        /// A finger that only trembles does not pull yet.
        static let slack: CGFloat = 10

        init(model: LauncherHomeModel) { self.model = model }

        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if gesture.state == .possible { start = touch.location(in: gesture.view).y }
            return true
        }

        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard let pan = gesture as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.y > abs(velocity.x) * 1.5 && model.beginSearchPull()
        }

        /// The page under the finger scrolls along, to bounce.
        func gestureRecognizer(
            _ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

/// Home's measures, in points.
enum LauncherHomeMetrics {
    static let dots: CGFloat = 28

    /// 0 up to `from`, 1 past `to`, and evenly between.
    static func ramp(_ value: Double, from: Double, to: Double) -> Double {
        min(max((value - from) / (to - from), 0), 1)
    }

    /// The dock's height, with its margin below.
    static func dockHeight(_ model: LauncherHomeModel) -> CGFloat {
        guard model.showsDock else { return 0 }
        return model.mode == .tablet ? 112 : 108
    }

    static func dockIcon(_ model: LauncherHomeModel) -> CGFloat {
        model.mode == .tablet ? 64 : 60
    }

    /// The grid's part of the view: inside Android's bars, above the page
    /// dots and the dock.
    static func gridArea(_ size: CGSize, model: LauncherHomeModel) -> CGRect {
        let top = model.insets.top + (model.mode == .phone ? 4 : 16)
        let bottom = model.insets.bottom + dockHeight(model) + dots
        let side: CGFloat = model.mode == .phone ? 12 : max(24, size.width * 0.04)
        return CGRect(x: side, y: top, width: max(size.width - side * 2, 1), height: max(size.height - top - bottom, 1))
    }

    static func dotsTop(_ size: CGSize, model: LauncherHomeModel) -> CGFloat {
        size.height - model.insets.bottom - dockHeight(model) - dots
    }

    /// The lower edge of the search's field: above the keyboard, and without
    /// one the search button's.
    static func fieldFoot(_ size: CGSize, model: LauncherHomeModel) -> CGFloat {
        model.searchKeyboard > 0 ? size.height - model.searchKeyboard - 8 : dotsTop(size, model: model) + dots
    }

    /// An icon's size in a cell of this size.
    static func icon(cell: CGSize, model: LauncherHomeModel) -> CGFloat {
        let largest: CGFloat = model.mode == .phone ? 64 : 80
        guard model.largeIcons else { return max(40, min(cell.width * 0.66, cell.height * 0.6, largest)) }
        return max(44, min(cell.width * 0.8, cell.height * 0.78, largest * 1.2))
    }
}

/// The view in Home's display-layer region: the SwiftUI Home, laid out over
/// the whole region and told when the region moves or the appearance
/// changes. It is what Home offers the launcher's motion
/// (`LauncherHomeAnchoring`), the floating dock included.
final class LauncherHomeContainer: UIView {
    private let hosting: UIHostingController<LauncherHomeView>
    let model: LauncherHomeModel
    private let laidOut: () -> Void
    /// The cards' backdrop over Home while they are open, so the part of the
    /// screen they leave to Android's navigation bar matches them.
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
    /// Where the region was last, for icons asked about while it is off the
    /// display (an app in front).
    private weak var lastHost: UIView?
    private var lastFrame = CGRect.zero
    /// The view over the guest's display a floating dock goes in, and the
    /// height at its foot to keep clear.
    var floatingHost: () -> UIView? = { nil }
    var floatingBottom: () -> CGFloat = { 0 }
    var floatingDock: LauncherFloatingDock?
    private var drag: LauncherHomeDrag?
    private var sheets: LauncherHomeSheets?
    /// Where an app dragged out of the floating dock goes.
    weak var dockDrops: LauncherDockDropping?

    var dimmed = false {
        didSet { backdrop.isHidden = !dimmed }
    }

    init(model: LauncherHomeModel, laidOut: @escaping () -> Void) {
        self.model = model
        hosting = UIHostingController(rootView: LauncherHomeView(model: model))
        self.laidOut = laidOut
        super.init(frame: .zero)
        backgroundColor = .clear
        // The region is a part of the guest's screen: the insets are Android's bars, not the device's.
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        hosting.view.frame = bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(hosting.view)
        backdrop.frame = bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.isHidden = true
        addSubview(backdrop)
        drag = LauncherHomeDrag(model: model, view: self)
        sheets = LauncherHomeSheets(model: model, view: self)
        // Android's status bar follows what is behind it.
        model.wallpapers.changed = { [weak self] in self?.laidOut() }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Self, _: UITraitCollection) in
            view.laidOut()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let superview {
            lastHost = superview
            lastFrame = frame
        }
        laidOut()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { laidOut() }
    }

    /// SwiftUI draws a change of the model now, for a copy taken at once.
    func drawNow() {
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
    }

    /// What Home shows within `frame` and these rounded corners; `new` with
    /// what changed in it just now.
    func picture(of frame: CGRect, corner: CGFloat, new: Bool = false) -> UIImage {
        UIGraphicsImageRenderer(size: frame.size).image { _ in
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: frame.size), cornerRadius: corner).addClip()
            hosting.view.drawHierarchy(in: bounds.offsetBy(dx: -frame.minX, dy: -frame.minY), afterScreenUpdates: new)
        }
    }

    /// A rectangle of the home view in `view`'s coordinates, also while the
    /// region is off the display.
    func convertHome(_ rect: CGRect, to view: UIView) -> CGRect? {
        if window != nil, view.window === window { return convert(rect, to: view) }
        guard let host = lastHost, host.window != nil, view.window === host.window else { return nil }
        return host.convert(rect.offsetBy(dx: lastFrame.minX, dy: lastFrame.minY), to: view)
    }
}
