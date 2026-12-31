// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Where an app's icon is: on a page of Home, in an open folder, in the
/// dock (pinned, or a tablet's recent app), or in the App Library (its page,
/// a folder of it, its list).
enum LauncherPlace: Equatable {
    case home
    case folder(String)
    case dock
    case recent
    case library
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
        didSet { weather?.shown = shown }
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
    /// How far down a finger has pulled a search out, in points; 0 without one.
    var searchPull: CGFloat = 0
    /// The pull that has a search all the way out.
    static let searchTravel: CGFloat = 200
    /// How far a search is out, 0 to 1: as the finger pulls it, or open. An app
    /// dragged out of it onto Home hides it.
    private var out: Double {
        leftLibrary ? 0 : searchOpen ? 1 : min(1, Double(searchPull / Self.searchTravel))
    }
    /// Home's search over it, and the App Library's over its page.
    var searchOut: Double { searchesLibrary ? 0 : out }
    var libraryOut: Double { searchesLibrary ? out : 0 }
    /// The pages whose content is scrolled down from its top, where a finger
    /// going down scrolls it back.
    @ObservationIgnored private(set) var scrolledDown: Set<LauncherPagerPage> = []

    func scrolled(_ page: LauncherPagerPage, down: Bool) {
        if down { scrolledDown.insert(page) } else { scrolledDown.remove(page) }
    }

    /// How far what the finger pulls has come down, ever less of its way.
    var searchDrop: CGFloat { 110 * (1 - 1 / (1 + searchPull * 0.0045)) }
    var openFolder: String? {
        didSet { if (openFolder != nil) != (oldValue != nil) { panelChanged() } }
    }
    var renaming = false
    /// A folder of the App Library that is open.
    var openLibraryFolder: LauncherLibraryPanel? {
        didSet { if (openLibraryFolder != nil) != (oldValue != nil) { panelChanged() } }
    }
    /// The widget picker, for a page of Home (its layout page) or the Today page (nil).
    var picker: LauncherWidgetTarget? {
        didSet { if (picker != nil) != (oldValue != nil) { panelChanged() } }
    }
    /// Whether a panel is over Home's pages.
    var panelOpen: Bool { searchOpen || openFolder != nil || picker != nil || openLibraryFolder != nil }
    /// A drag is over Home: a new page follows the last.
    var dragging = false
    /// The dragged app left the open folder, which hides until the drop.
    var leftFolder = false
    /// An app dragged out of the App Library's list or one of its folders:
    /// that hides, and closes at the drop.
    var leftLibrary = false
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
    /// What the drag that started last carries, and from where; the drop
    /// itself reads the token it carries.
    @ObservationIgnored var dragged: (id: LauncherItemID, place: LauncherPlace)?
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

    /// Home's shape on this screen.
    var shape: LauncherHomeShape { .of(mode) }

    /// Whether the dock shows: a guest that pins apps, or a tablet's recent
    /// apps and App Library; PC mode's taskbar stands in for it.
    var showsDock: Bool { mode != .pc && (placed || mode == .tablet) }

    /// Whether the Today page is there: a guest that keeps its widgets.
    var showsToday: Bool { placed }

    // MARK: What shows

    /// Home's screens on `grid`; while a drag is over Home, an empty one after them.
    func screens(on grid: LauncherGrid) -> [LauncherScreen] {
        var screens = placed ? LauncherPlacement.screens(layout, apps: apps, grid: grid)
            : LauncherArrangement.screens(layout, apps: apps, grid: grid)
        if dragging, rich, screens.last?.cells.isEmpty == false {
            screens.append(LauncherScreen(page: layout.pages.count, cells: []))
        }
        return screens
    }

    /// The pager's pages, in order.
    func pages(_ count: Int) -> [LauncherPagerPage] {
        (showsToday ? [.today] : []) + (0..<count).map(LauncherPagerPage.screen) + [.library]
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

    /// Whether the app is on Home, alone or in a folder, on a page or in the dock.
    func onHome(_ key: LauncherAppKey) -> Bool {
        !layout.hidden.contains(key) && (layout.pages.contains { $0.contains { $0.apps.contains(key) } }
            || layout.dock.contains { $0.apps.contains(key) })
    }

    private func updateLibrary() {
        let made = LauncherLibrary.make(apps, cache: categories, tasks: tasks)
        if made != library { library = made }
    }

    // MARK: Panels

    func launch(_ app: LauncherApp) {
        endDrag()
        open(app)
        closePanels()
        launched()
    }

    /// Home's search, as Spotlight's, or the App Library's with its list
    /// (`library`); its field takes the keyboard.
    func openSearch(library: Bool = false) {
        searchesLibrary = library
        openFolder = nil
        picker = nil
        openLibraryFolder = nil
        withAnimation(.spring(duration: 0.35)) {
            searchOpen = true
            searchPull = 0
        }
    }

    func closeSearch() {
        withAnimation(.spring(duration: 0.3)) { searchOpen = false }
        query = ""
    }

    /// The finger that pulled the search out let go of it: it opens where the
    /// pull went far enough, or would by its speed (`projected`), or goes back.
    func endSearchPull(projected: CGFloat) {
        guard searchPull > 0 else { return }
        if searchPull >= Self.searchTravel * 0.6 || projected >= Self.searchTravel * 1.4 {
            openSearch(library: searchesLibrary)
        } else {
            withAnimation(.spring(duration: 0.3)) { searchPull = 0 }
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

    /// Home again over Home, as on iOS: the panels close, or with none open
    /// the first page of apps comes.
    func homeAgain() {
        guard !closePanels(), page != .screen(0) else { return }
        withAnimation(.spring(duration: 0.4)) { page = .screen(0) }
    }

    /// Android's Back over Home: the panel in front closes. False when none is open.
    func closeFrontPanel() -> Bool {
        if picker != nil {
            picker = nil
        } else if openFolder != nil {
            closeFolder()
        } else if openLibraryFolder != nil {
            closeLibraryFolder()
        } else if searchOpen {
            closeSearch()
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

    /// The widget picker for the page shown: a page of Home, or the Today page.
    func openPicker() {
        guard rich else { return }
        if page == .today {
            picker = .today
            return
        }
        let screens = screens(on: grid)
        guard case let .screen(index) = page ?? .screen(0) else { return }
        picker = .page(screens[min(max(index, 0), screens.count - 1)].page)
    }

    /// A new widget where the picker was opened; the weather widget then
    /// asks for the location.
    func addWidget(_ kind: LauncherWidgetKind, span: LauncherSpan) {
        guard let target = picker else { return }
        if placed {
            let shape = shape
            let page: Int? = if case let .page(page) = target { page } else { nil }
            edit { layout in
                let widget = LauncherWidget(id: layout.newID(), kind: kind, span: span)
                return LauncherPlacement.adding(widget, page: page, in: layout, shape: shape)
            }
        } else if case let .page(page) = target {
            let apps = apps, grid = grid
            edit { layout in
                let widget = LauncherWidget(id: layout.newID(), kind: kind, span: span)
                return LauncherArrangement.adding(widget, page: page, in: layout, apps: apps, grid: grid)
            }
        }
        picker = nil
        if kind == .weather { weather?.ask() }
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

    // MARK: Drags

    /// What a drag of an item carries, its token as text, made as the drag
    /// starts; it records what is dragged.
    func provider(_ id: LauncherItemID, from place: LauncherPlace) -> NSItemProvider {
        dragged = (id, place)
        return NSItemProvider(object: LauncherDragToken.token(id) as NSString)
    }

    func dragMoved(to point: CGPoint) {
        if !dragging { dragging = true }
        if dragged?.place == .library || dragged?.place == .recent {
            // The App Library slides away to Home's last screen, as its list and folders do.
            if searchOpen || openLibraryFolder != nil, !leftLibrary { leftLibrary = true }
            if page == .library {
                let last = max(screens(on: grid).count - 1, 0)
                withAnimation(.easeInOut(duration: 0.3)) { page = .screen(last) }
            }
        }
        let target = hit(at: point)
        switch target {
        case .screen, .dock, .today:
            if openFolder != nil, !leftFolder { leftFolder = true }
        case .folder, .none:
            break
        }
        let drop = proposal(at: target)
        if hover != drop { hover = drop }
        followEdge(point)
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

    /// The drop of a drag that carries `token` at `target`.
    func drop(_ token: String?, at target: LauncherHomeHit) {
        defer { if leftFolder || openFolder == nil { closeFolder() } }
        guard let token, let id = LauncherDragToken.id(token) else { return }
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
            dragged = (id, saved?.place ?? .home)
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
        if leftLibrary {
            leftLibrary = false
            if searchOpen { closeSearch() }
            if openLibraryFolder != nil { closeLibraryFolder() }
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

    /// Held at a side of Home, the drag turns the page that way.
    private func followEdge(_ point: CGPoint) {
        let bounds = geometry.bounds
        let margin: CGFloat = 28
        edge = point.x < bounds.minX + margin ? -1 : point.x > bounds.maxX - margin ? 1 : 0
        guard edge != 0, openFolder == nil || leftFolder else {
            flip?.cancel()
            flip = nil
            return
        }
        guard flip == nil else { return }
        // It runs until the drag leaves the side or ends, which cancel it.
        flip = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(650))
                guard let self, !Task.isCancelled else { return }
                guard self.dragging, self.edge != 0, let next = self.neighbour(self.edge) else { continue }
                withAnimation(.easeInOut(duration: 0.3)) { self.page = next }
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

/// Home's background, behind Android's transparent HomeActivity, following
/// the device's appearance as Android's night mode does.
enum LauncherBackground {
    private static let light: [(Double, Double, Double)] = [(0.80, 0.87, 0.94), (0.60, 0.72, 0.85)]
    private static let dark: [(Double, Double, Double)] = [(0.10, 0.14, 0.21), (0.03, 0.05, 0.09)]

    static func colors(dark: Bool) -> [Color] {
        (dark ? Self.dark : light).map { Color(red: $0.0, green: $0.1, blue: $0.2) }
    }

    /// Whether the status bar's icons over it are dark.
    static func darkIcons(for traits: UITraitCollection) -> Bool {
        let stops = traits.userInterfaceStyle == .dark ? dark : light
        return LauncherAppearance.darkIcons(luminances: stops.map {
            LauncherAppearance.luminance(red: $0.0, green: $0.1, blue: $0.2)
        })
    }

    static func view(dark: Bool) -> some View {
        LinearGradient(colors: colors(dark: dark), startPoint: .top, endPoint: .bottom)
    }
}

/// The native Home: the Today page of widgets, the screens of the launcher's
/// apps, folders and widgets on a grid, and the App Library, paged sideways,
/// with the search button, which is the page dots while the page turns, and
/// the dock below the screens. The button and a pull down on a screen or the
/// Today page open the search, over Home blurred; a long press on an
/// empty place opens the widget picker. An app dragged onto another makes a
/// folder with it (on a screen or in the dock), onto a folder joins it;
/// anything dragged elsewhere goes to the cell, the dock's place or the
/// Today page's place it is over; held at a side, the drag turns the page.
struct LauncherHomeView: View {
    @Bindable var model: LauncherHomeModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    /// A finger is on the pager, and whether it pulls the search out; nil
    /// before it is known.
    @GestureState private var pulling = false
    @State private var pullTaken: Bool?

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
            let out = model.searchOut
            ZStack(alignment: .topLeading) {
                LauncherBackground.view(dark: colorScheme == .dark)
                ZStack(alignment: .topLeading) {
                    pager(screens, grid: grid, area: area, size: size)
                        .blur(radius: 24 * out)
                        .accessibilityHidden(searching)
                    // The dots and the dock stay in the view and follow the page,
                    // so what shows is the page's whatever animation was cut short.
                    LauncherPageDots(model: model, count: screens.count)
                        .frame(width: size.width, height: LauncherHomeMetrics.dots)
                        .offset(y: LauncherHomeMetrics.dotsTop(size, model: model))
                        // The button becomes the search's field.
                        .opacity(onScreen ? 1 - LauncherHomeMetrics.ramp(out, from: 0.6, to: 0.85) : 0)
                        .allowsHitTesting(onScreen)
                        .accessibilityHidden(!onScreen || searching)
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
                .scaleEffect(1 - 0.06 * out)
                .offset(y: model.searchesLibrary ? 0 : model.searchDrop * 0.4)
                .allowsHitTesting(!searching)
                (colorScheme == .dark ? Color.black : Color.white)
                    .opacity(0.35 * out)
                    .allowsHitTesting(false)
                panels(size: size, grid: grid)
            }
            .animation(.easeInOut(duration: 0.25), value: onScreen)
            .coordinateSpace(.named(LauncherHomeGeometry.space))
            .onDrop(of: [.text], delegate: LauncherHomeDrop(model: model))
            .onChange(of: grid, initial: true) { model.grid = grid }
            .onChange(of: area, initial: true) {
                model.geometry.grid = area
                model.geometry.bounds = CGRect(origin: .zero, size: size)
            }
            .onChange(of: screens.count) {
                if case let .screen(index) = model.page, index >= screens.count { model.page = .screen(screens.count - 1) }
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
        if model.searchOpen || model.searchPull > 0, !model.searchesLibrary {
            LauncherSpotlightView(model: model, size: size)
                .opacity(model.leftLibrary ? 0 : 1)
                .allowsHitTesting(model.searchOpen && !model.leftLibrary)
                .transition(.opacity)
        }
        if model.picker != nil {
            LauncherWidgetPicker(model: model, size: size)
                .transition(.opacity)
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
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $model.page)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        // The App Library's search goes with its page, as iOS's does; a drag
        // out of its list needs it until the drop.
        .onChange(of: model.page) { _, page in
            if page != .library, model.searchOpen, model.searchesLibrary, !model.dragging { model.closeSearch() }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 10)
            .updating($pulling) { _, pulling, _ in pulling = true }
            .onChanged { pullSearch(by: $0.translation) }
            .onEnded { value in
                pullTaken = nil
                model.endSearchPull(projected: value.predictedEndTranslation.height)
            })
        .onChange(of: pulling) { _, pulling in
            // A drag that UIKit took away ends without a word.
            if !pulling, pullTaken != nil {
                pullTaken = nil
                model.endSearchPull(projected: 0)
            }
        }
    }

    /// A finger that goes down on a page at its top, and more down than
    /// sideways as it sets out, pulls the search out, as it does Spotlight: the
    /// App Library's on its page, Home's on a screen and the Today page.
    private func pullSearch(by translation: CGSize) {
        let page = model.page ?? .screen(0)
        guard !model.dragging, !model.searchOpen else {
            if model.searchPull > 0 { model.endSearchPull(projected: 0) }
            pullTaken = false
            return
        }
        if pullTaken == nil {
            pullTaken = translation.height > abs(translation.width) * 1.5 && !model.scrolledDown.contains(page)
            if pullTaken == true { model.searchesLibrary = page == .library }
        }
        guard pullTaken == true else { return }
        model.searchPull = max(translation.height - 10, 0)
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

    /// An icon's size in a cell of this size.
    static func icon(cell: CGSize, model: LauncherHomeModel) -> CGFloat {
        let largest: CGFloat = model.mode == .phone ? 64 : 80
        return max(40, min(cell.width * 0.66, cell.height * 0.6, largest))
    }
}

/// The search button above the dock, which is the dots of Home's screens, the
/// one shown bright, for a moment after the page turned and while a drag is
/// over Home, as iOS's is.
private struct LauncherPageDots: View {
    let model: LauncherHomeModel
    let count: Int
    @State private var turned = false
    @State private var rest: Task<Void, Never>?

    var body: some View {
        let current = if case let .screen(index) = model.page ?? .screen(0) { index } else { -1 }
        let dots = count > 1 && (turned || model.dragging)
        ZStack {
            if dots {
                HStack(spacing: 8) {
                    ForEach(0..<count, id: \.self) { index in
                        Circle()
                            .fill(.primary.opacity(index == current ? 0.8 : 0.3))
                            .frame(width: 7, height: 7)
                    }
                }
                .frame(height: LauncherHomeMetrics.dots)
                .padding(.horizontal, 12)
                .background(.ultraThinMaterial, in: Capsule())
                .accessibilityHidden(true)
                .transition(.opacity)
            } else {
                Button { model.openSearch() } label: {
                    Label(String(localized: "Search"), systemImage: "magnifyingglass")
                        .font(.footnote)
                        .imageScale(.small)
                        .labelIconToTitleSpacing(4)
                        .frame(height: LauncherHomeMetrics.dots)
                        .padding(.horizontal, 12)
                        .background(.ultraThinMaterial, in: Capsule())
                        .contentShape(Rectangle().inset(by: -8))
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: dots)
        .onChange(of: model.page) {
            turned = true
            rest?.cancel()
            rest = Task {
                try? await Task.sleep(for: .seconds(1.2))
                if !Task.isCancelled { turned = false }
            }
        }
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

    /// A rectangle of the home view in `view`'s coordinates, also while the
    /// region is off the display.
    func convertHome(_ rect: CGRect, to view: UIView) -> CGRect? {
        if window != nil, view.window === window { return convert(rect, to: view) }
        guard let host = lastHost, host.window != nil, view.window === host.window else { return nil }
        return host.convert(rect.offsetBy(dx: lastFrame.minX, dy: lastFrame.minY), to: view)
    }
}
