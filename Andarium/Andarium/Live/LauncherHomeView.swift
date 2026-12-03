// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Where an app's icon is: on Home, in an open folder, in the drawer.
enum LauncherPlace: Equatable {
    case home
    case folder(String)
    case drawer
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
}

/// What the native Home shows and does, which `NativeLauncher` keeps.
@Observable
final class LauncherHomeModel {
    /// Every app the launcher lists, in its order.
    var apps: [LauncherApp] = []
    /// Home: the layout with the apps it does not place at its end
    /// (`LauncherArrangement.effective`).
    var layout = LauncherLayout() {
        didSet {
            updateWeather()
            // A folder that dissolved, or went, closes.
            if let id = openFolder, LauncherArrangement.folder(id, in: layout) == nil {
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
    /// Whether the guest performs a web search (`launcher.search`).
    var offersSearch = false
    /// Whether Home shows, with Andarium in front: the weather is read only then.
    var shown = false {
        didSet { weather?.shown = shown }
    }

    /// The screen the pager shows.
    var page: Int? = 0
    var drawerOpen = false {
        didSet { if drawerOpen != oldValue { panelChanged() } }
    }
    var query = ""
    /// The drawer's search field takes the keyboard as it opens.
    var searchOnOpen = false
    var openFolder: String? {
        didSet { if (openFolder != nil) != (oldValue != nil) { panelChanged() } }
    }
    var renaming = false
    var pickerOpen = false {
        didSet { if pickerOpen != oldValue { panelChanged() } }
    }
    /// Whether a panel is over Home's screens: the drawer, a folder or the widget picker.
    var panelOpen: Bool { drawerOpen || openFolder != nil || pickerOpen }
    /// A drag is over Home: a new page follows the last.
    var dragging = false
    /// The dragged app left the open folder, which hides until the drop.
    var leftFolder = false
    /// An app dragged out of the drawer: it hides, and closes at the drop.
    var leftDrawer = false
    /// Where the drag would land now, for the highlight of a folder to be.
    var hover: LauncherDrop?
    /// The weather widget's forecast, while a weather widget is on Home.
    private(set) var weather: LauncherWeatherSource?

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
    /// Applies an edit to Home's layout (`LauncherArrangement`).
    @ObservationIgnored var edit: ((LauncherLayout) -> LauncherLayout) -> Void = { _ in }
    @ObservationIgnored var search: (String) -> Void = { _ in }
    /// A panel opened over Home, or the last one closed (`panelOpen`).
    @ObservationIgnored var panelChanged: () -> Void = {}

    // MARK: What shows

    /// Home's screens on `grid`; while a drag is over Home, an empty one after them.
    func screens(on grid: LauncherGrid) -> [LauncherScreen] {
        var screens = LauncherArrangement.screens(layout, apps: apps, grid: grid)
        if dragging, rich, screens.last?.cells.isEmpty == false {
            screens.append(LauncherScreen(page: layout.pages.count, cells: []))
        }
        return screens
    }

    /// A folder as it shows: the folder and the apps of it that show.
    func folder(_ id: String) -> (LauncherFolder, [LauncherApp])? {
        for screen in screens(on: grid) {
            for cell in screen.cells {
                if case let .folder(folder, apps) = cell.item, folder.id == id { return (folder, apps) }
            }
        }
        return nil
    }

    /// Whether the app is on Home, alone or in a folder.
    func onHome(_ key: LauncherAppKey) -> Bool {
        !layout.hidden.contains(key) && layout.pages.contains { $0.contains { $0.apps.contains(key) } }
    }

    // MARK: Panels

    func launch(_ app: LauncherApp) {
        endDrag()
        open(app)
        closePanels()
    }

    func openDrawer(searching: Bool = false) {
        searchOnOpen = searching
        openFolder = nil
        pickerOpen = false
        withAnimation(.spring(duration: 0.35)) { drawerOpen = true }
    }

    func closeDrawer() {
        withAnimation(.spring(duration: 0.3)) { drawerOpen = false }
        query = ""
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

    /// Home again, as Android's Home gesture over it leaves it.
    func closePanels() {
        if drawerOpen { closeDrawer() }
        if openFolder != nil { closeFolder() }
        pickerOpen = false
    }

    /// Android's Back over Home: the panel in front closes. False when none is open.
    func closeFrontPanel() -> Bool {
        if pickerOpen {
            pickerOpen = false
        } else if openFolder != nil {
            closeFolder()
        } else if drawerOpen {
            closeDrawer()
        } else {
            return false
        }
        return true
    }

    /// The drawer's search, submitted: the first app found, or a web search.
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
        edit { LauncherArrangement.removing(id, in: $0) }
        if case let .folder(folder) = id, folder == openFolder { closeFolder() }
    }

    func addToHome(_ key: LauncherAppKey) {
        let apps = apps, grid = grid
        edit { LauncherArrangement.adding(key, in: $0, apps: apps, grid: grid) }
    }

    func takeOut(_ key: LauncherAppKey, of folder: String) {
        edit { LauncherArrangement.takingOut(key, of: folder, in: $0) }
    }

    func rename(_ folder: String, to name: String) {
        edit { LauncherArrangement.renaming(folder, to: name, in: $0) }
    }

    /// A new widget on the screen shown; the weather widget then asks for
    /// the location.
    func addWidget(_ kind: LauncherWidgetKind, span: LauncherSpan) {
        let apps = apps, grid = grid
        let screens = screens(on: grid)
        let page = screens[min(max(self.page ?? 0, 0), screens.count - 1)].page
        edit { layout in
            let widget = LauncherWidget(id: layout.newID(), kind: kind, span: span)
            return LauncherArrangement.adding(widget, page: page, in: layout, apps: apps, grid: grid)
        }
        pickerOpen = false
        if kind == .weather { weather?.ask() }
    }

    private func updateWeather() {
        let wanted = layout.pages.contains { $0.contains { item in
            if case let .widget(widget) = item { return widget.kind == .weather }
            return false
        } }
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
        if drawerOpen, !leftDrawer, dragged?.place == .drawer { leftDrawer = true }
        let target = hit(at: point)
        if case .screen = target, openFolder != nil, !leftFolder { leftFolder = true }
        var drop: LauncherDrop?
        if case let .screen(screen, column, row) = target, let dragged, rich {
            drop = LauncherArrangement.drop(dragged.id, column: column, row: row, on: screen, grid: grid, layout: layout)
        }
        if hover != drop { hover = drop }
        followEdge(point)
    }

    func dragExited() {
        endDrag()
        if leftFolder { closeFolder() }
    }

    /// The drop of a drag that carries `token` at `target`.
    func drop(_ token: String?, at target: LauncherHomeHit) {
        defer { if leftFolder || openFolder == nil { closeFolder() } }
        guard let token, let id = LauncherDragToken.id(token) else { return }
        switch target {
        case let .folder(folderID, cell):
            guard case let .app(key) = id, let (folder, shown) = self.folder(folderID) else { return }
            // The place of the app shown in that cell, in the folder's own list.
            var index = shown.indices.contains(cell) ? folder.apps.firstIndex(of: shown[cell].key) ?? folder.apps.count
                : folder.apps.count
            if let at = folder.apps.firstIndex(of: key), at < index { index += 1 }
            edit { LauncherArrangement.inserting(key, intoFolder: folderID, at: index, in: $0) }
        case let .screen(screen, column, row):
            let grid = grid
            guard var drop = LauncherArrangement.drop(id, column: column, row: row, on: screen, grid: grid, layout: layout)
            else { return }
            if !rich, case let .combine(target) = drop { drop = .onto(target) }
            edit { LauncherArrangement.dropping(id, drop, in: $0, newID: $0.newID()) }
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
        if leftDrawer {
            leftDrawer = false
            closeDrawer()
        }
    }

    /// What a point of the home view is over: a place in the open folder, or
    /// a cell of the screen shown.
    func hit(at point: CGPoint) -> LauncherHomeHit {
        if let id = openFolder, !leftFolder, geometry.folderPanel.contains(point) {
            let grid = geometry.folderGrid
            guard grid.width > 0 else { return .none }
            let columns = geometry.folderColumns
            let column = min(max(Int((point.x - grid.minX) / (grid.width / CGFloat(columns))), 0), columns - 1)
            let row = max(Int((point.y - grid.minY) / LauncherHomeGeometry.folderRow), 0)
            return .folder(id, cell: row * columns + column)
        }
        let screens = screens(on: grid)
        let area = geometry.grid
        guard area.width > 0, area.height > 0 else { return .none }
        let index = min(max(page ?? 0, 0), screens.count - 1)
        let column = (point.x - area.minX) / (area.width / CGFloat(grid.columns))
        let row = (point.y - area.minY) / (area.height / CGFloat(grid.rows))
        return .screen(screens[index], column: Double(column), row: Double(row))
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
                guard self.dragging, self.edge != 0 else { continue }
                let count = self.screens(on: self.grid).count
                let next = min(max((self.page ?? 0) + self.edge, 0), count - 1)
                if next != self.page { withAnimation(.easeInOut(duration: 0.3)) { self.page = next } }
            }
        }
    }
}

/// What a drop's location is over.
enum LauncherHomeHit {
    /// A cell of the open folder's grid, by its place in the apps shown.
    case folder(String, cell: Int)
    /// A point of a screen, in cells from its top left.
    case screen(LauncherScreen, column: Double, row: Double)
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

/// The view in Home's display-layer region: the SwiftUI Home, laid out over
/// the whole region and told when the region moves or the appearance
/// changes.
final class LauncherHomeContainer: UIView {
    private let hosting: UIHostingController<LauncherHomeView>
    private let laidOut: () -> Void
    /// The cards' backdrop over Home while they are open, so the part of the
    /// screen they leave to Android's navigation bar matches them.
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))

    var dimmed = false {
        didSet { backdrop.isHidden = !dimmed }
    }

    init(model: LauncherHomeModel, laidOut: @escaping () -> Void) {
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
        laidOut()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { laidOut() }
    }
}

/// The native Home: screens of the launcher's apps, folders and widgets in
/// a grid, paged sideways, with the page dots and the drawer's button below;
/// a swipe up opens the drawer of every app, and a long press on an empty
/// place the widget picker. An item dragged onto another app makes a folder
/// with it, onto a folder joins it, elsewhere moves there; held at a side,
/// the drag turns the page.
struct LauncherHomeView: View {
    @Bindable var model: LauncherHomeModel
    @Environment(\.colorScheme) private var colorScheme
    /// The height of the page dots' and the drawer button's bar.
    private static let bar: CGFloat = 44

    var body: some View {
        GeometryReader { geometry in
            let area = gridArea(geometry.size)
            let grid = LauncherGrid.fitting(width: area.width, height: area.height)
            let screens = model.screens(on: grid)
            ZStack(alignment: .topLeading) {
                LauncherBackground.view(dark: colorScheme == .dark)
                pager(screens, grid: grid, area: area, size: geometry.size)
                bottomBar(screens.count, size: geometry.size)
                if let id = model.openFolder, let (folder, apps) = model.folder(id) {
                    LauncherFolderPanel(model: model, folder: folder, apps: apps, size: geometry.size, grid: grid)
                        .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
                if model.drawerOpen {
                    LauncherDrawerView(model: model, columns: grid.columns)
                        .opacity(model.leftDrawer ? 0 : 1)
                        .allowsHitTesting(!model.leftDrawer)
                        .transition(.move(edge: .bottom))
                }
                if model.pickerOpen {
                    LauncherWidgetPicker(model: model, size: geometry.size)
                        .transition(.opacity)
                }
            }
            .coordinateSpace(.named(LauncherHomeGeometry.space))
            .onDrop(of: [.text], delegate: LauncherHomeDrop(model: model))
            .onChange(of: grid, initial: true) { model.grid = grid }
            .onChange(of: area, initial: true) {
                model.geometry.grid = area
                model.geometry.bounds = CGRect(origin: .zero, size: geometry.size)
            }
            .onChange(of: screens.count) {
                if let page = model.page, page >= screens.count { model.page = screens.count - 1 }
            }
        }
        .ignoresSafeArea()
    }

    /// The grid's part of the view: inside Android's bars, above the page dots.
    private func gridArea(_ size: CGSize) -> CGRect {
        let top = model.insets.top
        let bottom = model.insets.bottom + Self.bar
        return CGRect(x: 8, y: top, width: max(size.width - 16, 1), height: max(size.height - top - bottom, 1))
    }

    private func pager(_ screens: [LauncherScreen], grid: LauncherGrid, area: CGRect, size: CGSize) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(screens.indices, id: \.self) { index in
                    LauncherScreenView(model: model, screen: screens[index], grid: grid, area: area)
                        .frame(width: size.width, height: size.height)
                        .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $model.page)
        .scrollIndicators(.hidden)
        .scrollDisabled(screens.count < 2)
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
            // Up, and more up than sideways: the drawer.
            let up = -value.translation.height
            if up > 60, up > abs(value.translation.width) * 1.5, !model.dragging { model.openDrawer() }
        })
    }

    private func bottomBar(_ count: Int, size: CGSize) -> some View {
        let current = min(max(model.page ?? 0, 0), max(count - 1, 0))
        return HStack(spacing: 8) {
            if count > 1 {
                ForEach(0..<count, id: \.self) { index in
                    Circle()
                        .fill(.primary.opacity(index == current ? 0.8 : 0.3))
                        .frame(width: 7, height: 7)
                }
            }
        }
        .accessibilityHidden(true)
        .frame(width: size.width, height: Self.bar)
        .overlay(alignment: .trailing) {
            Button { model.openDrawer() } label: {
                Image(systemName: "square.grid.3x3.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(.ultraThinMaterial, in: Circle())
                    .padding(.trailing, 16)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "All Apps"))
        }
        .offset(y: size.height - model.insets.bottom - Self.bar)
    }
}

/// One screen of Home: its items at their cells, over a background whose
/// long press opens the widget picker.
private struct LauncherScreenView: View {
    let model: LauncherHomeModel
    let screen: LauncherScreen
    let grid: LauncherGrid
    let area: CGRect

    var body: some View {
        let width = area.width / CGFloat(grid.columns)
        let height = area.height / CGFloat(grid.rows)
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.5) {
                    if model.rich { model.pickerOpen = true }
                }
            ForEach(screen.cells) { cell in
                LauncherCellView(model: model, cell: cell)
                    .frame(width: width * CGFloat(cell.span.columns), height: height * CGFloat(cell.span.rows))
                    .offset(x: area.minX + width * CGFloat(cell.column), y: area.minY + height * CGFloat(cell.row))
            }
        }
    }
}

private struct LauncherCellView: View {
    let model: LauncherHomeModel
    let cell: LauncherCell

    var body: some View {
        let target = model.hover == .combine(cell.id)
        switch cell.item {
        case let .app(app):
            LauncherAppIcon(model: model, app: app, place: .home, target: target)
        case let .folder(folder, apps):
            LauncherFolderIcon(model: model, folder: folder, apps: apps, target: target)
        case let .widget(widget):
            LauncherWidgetView(model: model, widget: widget)
                .padding(6)
        }
    }
}

/// An app's icon image, or its placeholder.
struct LauncherIconImage: View {
    let image: UIImage?
    let app: LauncherApp
    var size: CGFloat = LauncherAppIcon.size

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                AndroidAppPlaceholder(id: app.component.identifier, label: app.label)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}

/// One app: its icon, its name and its count. A tap opens it; a long press
/// offers its details, Slide Over and its removal, or in the drawer its place
/// on Home.
struct LauncherAppIcon: View {
    let model: LauncherHomeModel
    let app: LauncherApp
    let place: LauncherPlace
    /// An app dragged here would make a folder with it.
    var target = false
    static let size: CGFloat = 60

    var body: some View {
        Button { model.launch(app) } label: {
            VStack(spacing: 6) {
                LauncherIconImage(image: model.icons[app.component.identifier], app: app)
                    .overlay(alignment: .topTrailing) { badge }
                    .background {
                        if target {
                            RoundedRectangle(cornerRadius: Self.size * 0.3, style: .continuous)
                                .fill(.ultraThinMaterial)
                                .frame(width: Self.size * 1.3, height: Self.size * 1.3)
                        }
                    }
                    .scaleEffect(target ? 1.08 : 1)
                    .animation(.spring(duration: 0.2), value: target)
                Text(app.label)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.label)
        .accessibilityValue(app.badge > 0 ? String(localized: "\(app.badge) notifications") : "")
        .contextMenu { menu }
        .onDrag { model.provider(.app(app.key), from: place) } preview: {
            LauncherIconImage(image: model.icons[app.component.identifier], app: app)
        }
    }

    @ViewBuilder
    private var menu: some View {
        if model.offersInfo {
            Button(String(localized: "App Info"), systemImage: "info.circle") { model.info(app.key) }
        }
        if model.offersSlideOver {
            Button(String(localized: "Open in Slide Over"), systemImage: "rectangle.righthalf.inset.filled") {
                model.slideOver(app.key)
            }
        }
        switch place {
        case .home:
            Button(String(localized: "Remove from Home Screen"), systemImage: "minus.circle", role: .destructive) {
                model.remove(.app(app.key))
            }
        case let .folder(id):
            Button(String(localized: "Remove from Folder"), systemImage: "folder.badge.minus") {
                model.takeOut(app.key, of: id)
            }
            Button(String(localized: "Remove from Home Screen"), systemImage: "minus.circle", role: .destructive) {
                model.remove(.app(app.key))
            }
        case .drawer:
            if !model.onHome(app.key) {
                Button(String(localized: "Add to Home Screen"), systemImage: "plus.square") { model.addToHome(app.key) }
            }
        }
    }

    @ViewBuilder
    private var badge: some View {
        if app.badge > 0 {
            Text(verbatim: app.badge > 99 ? "99+" : "\(app.badge)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(minWidth: 20, minHeight: 20)
                .background(Capsule().fill(.red))
                .offset(x: 6, y: -6)
                .accessibilityHidden(true)
        }
    }
}

/// A folder on Home: its first apps' icons on a tile, and its name. A tap
/// opens it; a long press renames it or takes it off Home.
private struct LauncherFolderIcon: View {
    let model: LauncherHomeModel
    let folder: LauncherFolder
    let apps: [LauncherApp]
    var target = false

    var body: some View {
        Button { model.showFolder(folder.id) } label: {
            VStack(spacing: 6) {
                tile
                    .scaleEffect(target ? 1.12 : 1)
                    .animation(.spring(duration: 0.2), value: target)
                Text(LauncherFolderPanel.name(of: folder))
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LauncherFolderPanel.name(of: folder))
        .accessibilityValue(String(localized: "Folder"))
        .contextMenu {
            Button(String(localized: "Rename"), systemImage: "pencil") { model.showFolder(folder.id, renaming: true) }
            Button(String(localized: "Remove from Home Screen"), systemImage: "minus.circle", role: .destructive) {
                model.remove(.folder(folder.id))
            }
        }
        .onDrag { model.provider(.folder(folder.id), from: .home) } preview: { tile }
    }

    private var tile: some View {
        let size = LauncherAppIcon.size
        let small = (size - 18) / 2
        return LazyVGrid(columns: [GridItem(.fixed(small), spacing: 6), GridItem(.fixed(small), spacing: 6)], spacing: 6) {
            ForEach(apps.prefix(4)) { app in
                LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: small)
            }
        }
        .frame(width: size, height: size)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        .accessibilityHidden(true)
    }
}
