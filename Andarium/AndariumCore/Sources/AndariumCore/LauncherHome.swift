// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Home's grid: how many cells a screen has across and down.
public struct LauncherGrid: Hashable, Sendable {
    public let columns: Int
    public let rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = max(1, columns)
        self.rows = max(1, rows)
    }

    /// The grid of an area this size, in points: 4 to 8 cells across, at
    /// least 92 points wide, and 3 to 7 down, at least 100 points tall.
    public static func fitting(width: Double, height: Double) -> LauncherGrid {
        func cells(_ length: Double, _ least: Double, _ range: ClosedRange<Int>) -> Int {
            let count = length.isFinite && length > 0 ? Int(length / least) : range.lowerBound
            return min(max(count, range.lowerBound), range.upperBound)
        }
        return LauncherGrid(columns: cells(width, 92, 4...8), rows: cells(height, 100, 3...7))
    }

    /// A widget's span on this grid, no larger than a screen.
    public func clamp(_ span: LauncherSpan) -> LauncherSpan {
        LauncherSpan(columns: min(max(span.columns, 1), columns), rows: min(max(span.rows, 1), rows))
    }
}

/// An item of Home as it shows: an app as the launcher lists it, a folder
/// with the apps of it that show, a widget.
public enum LauncherShownItem: Equatable, Sendable {
    case app(LauncherApp)
    case folder(LauncherFolder, apps: [LauncherApp])
    case widget(LauncherWidget)

    public var id: LauncherItemID {
        switch self {
        case let .app(app): .app(app.key)
        case let .folder(folder, _): .folder(folder.id)
        case let .widget(widget): .widget(widget.id)
        }
    }

    var span: LauncherSpan {
        if case let .widget(widget) = self { return widget.span }
        return .one
    }
}

/// An item's place on a screen.
public struct LauncherCell: Equatable, Sendable, Identifiable {
    public var item: LauncherShownItem
    /// Its place in its page of the layout.
    public var index: Int
    public var column: Int
    public var row: Int
    public var span: LauncherSpan

    public var id: LauncherItemID { item.id }

    func covers(column: Int, row: Int) -> Bool {
        (self.column..<(self.column + span.columns)).contains(column) && (self.row..<(self.row + span.rows)).contains(row)
    }
}

/// One screen of Home: a page of the layout, or the part of one that
/// follows what the screens before it hold when the page has more than a
/// screen fits.
public struct LauncherScreen: Equatable, Sendable {
    public var page: Int
    public var cells: [LauncherCell]

    public init(page: Int, cells: [LauncherCell]) {
        self.page = page
        self.cells = cells
    }
}

/// Where a dragged item lands.
public enum LauncherDrop: Equatable, Sendable {
    /// With this app into a new folder, or into this folder.
    case combine(LauncherItemID)
    /// In this item's place, which moves along.
    case onto(LauncherItemID)
    /// At this place of layout page `page`, counted before the dragged item
    /// leaves it; a page past the last is a new one.
    case place(page: Int, index: Int)
    /// Version 3: at this cell of layout page `page` (`LauncherPlacement`).
    case cell(page: Int, slot: LauncherSlot)
    /// Version 3: at this place of the dock, counted before the dragged item
    /// leaves it.
    case dock(index: Int)
    /// Version 3: at this place of the Today page, counted before the
    /// dragged widget leaves it.
    case today(index: Int)
}

/// Home as the native launcher shows it, and the edits the person makes,
/// each a whole new layout for the launcher to write. An edit takes the
/// effective layout and gives a normalized one.
public enum LauncherArrangement {
    /// The layout as Home shows it: the file's pages, the apps it neither
    /// places nor hides at the end of the last, in the launcher's order.
    public static func effective(_ layout: LauncherLayout, apps: [LauncherApp]) -> LauncherLayout {
        let placed = Set(layout.pages.flatMap { $0.flatMap(\.apps) })
        let hidden = Set(layout.hidden)
        var seen = Set<LauncherAppKey>()
        let unplaced = apps.map(\.key).filter { !placed.contains($0) && !hidden.contains($0) && seen.insert($0).inserted }
        guard !unplaced.isEmpty else { return layout }
        var result = layout
        if result.pages.isEmpty { result.pages = [[]] }
        result.pages[result.pages.count - 1] += unplaced.map(LauncherItem.app)
        return result
    }

    /// Each page's items that show, with their places in it: an app that is
    /// listed, not hidden and not shown before; a folder with its apps that
    /// do (none: the folder does not show); every widget.
    static func shown(_ layout: LauncherLayout, apps: [LauncherApp]) -> [[(index: Int, item: LauncherShownItem)]] {
        var byKey: [LauncherAppKey: LauncherApp] = [:]
        for app in apps where byKey[app.key] == nil { byKey[app.key] = app }
        var seen = Set(layout.hidden)
        func show(_ key: LauncherAppKey) -> LauncherApp? {
            guard let app = byKey[key], seen.insert(key).inserted else { return nil }
            return app
        }
        return layout.pages.map { page in
            page.enumerated().compactMap { index, item in
                switch item {
                case let .app(key):
                    return show(key).map { (index, .app($0)) }
                case let .folder(folder):
                    let shown = folder.apps.compactMap(show)
                    return shown.isEmpty ? nil : (index, .folder(folder, apps: shown))
                case let .widget(widget):
                    return (index, .widget(widget))
                }
            }
        }
    }

    /// Home's screens on `grid`, at least one. Each page's items take their
    /// cells in order, row by row, each in the first place at or after the
    /// one before it where it fits; what a screen cannot hold goes on the
    /// next.
    public static func screens(_ layout: LauncherLayout, apps: [LauncherApp], grid: LauncherGrid) -> [LauncherScreen] {
        var screens: [LauncherScreen] = []
        for (page, items) in shown(layout, apps: apps).enumerated() {
            screens += pack(items, page: page, grid: grid)
        }
        return screens.isEmpty ? [LauncherScreen(page: 0, cells: [])] : screens
    }

    static func pack(_ items: [(index: Int, item: LauncherShownItem)], page: Int, grid: LauncherGrid) -> [LauncherScreen] {
        var screens: [LauncherScreen] = []
        var cells: [LauncherCell] = []
        var taken = Array(repeating: false, count: grid.columns * grid.rows)
        var cursor = 0
        func fits(_ position: Int, _ span: LauncherSpan) -> Bool {
            let column = position % grid.columns, row = position / grid.columns
            guard column + span.columns <= grid.columns, row + span.rows <= grid.rows else { return false }
            for y in row..<(row + span.rows) {
                for x in column..<(column + span.columns) where taken[y * grid.columns + x] { return false }
            }
            return true
        }
        for (index, item) in items {
            let span = grid.clamp(item.span)
            var found = (cursor..<taken.count).first { fits($0, span) }
            if found == nil {
                screens.append(LauncherScreen(page: page, cells: cells))
                cells = []
                taken = Array(repeating: false, count: taken.count)
                found = 0
            }
            let position = found ?? 0
            let column = position % grid.columns, row = position / grid.columns
            for y in row..<(row + span.rows) {
                for x in column..<(column + span.columns) { taken[y * grid.columns + x] = true }
            }
            cells.append(LauncherCell(item: item, index: index, column: column, row: row, span: span))
            cursor = position
        }
        if !cells.isEmpty { screens.append(LauncherScreen(page: page, cells: cells)) }
        return screens
    }

    /// Whether a page's items fit on one screen of `grid`.
    static func fits(_ page: [LauncherItem], layout: LauncherLayout, apps: [LauncherApp], grid: LauncherGrid) -> Bool {
        let alone = LauncherLayout(pages: [page], hidden: layout.hidden)
        return pack(shown(alone, apps: apps)[0], page: 0, grid: grid).count <= 1
    }

    // MARK: Drops

    /// Where `dragged` lands at a point of `screen`, given in cells from its
    /// top left (column 1.5 is the middle of the second): over the middle of
    /// another app's or a folder's icon, an app combines with it; elsewhere
    /// over an item, the dragged one takes its place; over an empty cell, it
    /// goes after what comes before the cell. Nil over itself.
    public static func drop(
        _ dragged: LauncherItemID, column: Double, row: Double, on screen: LauncherScreen, grid: LauncherGrid,
        layout: LauncherLayout
    ) -> LauncherDrop? {
        let x = min(max(Int(column.rounded(.down)), 0), grid.columns - 1)
        let y = min(max(Int(row.rounded(.down)), 0), grid.rows - 1)
        if let cell = screen.cells.first(where: { $0.covers(column: x, row: y) }) {
            guard cell.id != dragged else { return nil }
            let across = column - Double(cell.column), down = row - Double(cell.row)
            let combines: Bool = switch (dragged, cell.item) {
            case (.app, .app), (.app, .folder): true
            default: false
            }
            // The icon is the cell's upper middle; its name is below it.
            if combines, (0.2...0.8).contains(across), (0.05...0.7).contains(down) { return .combine(cell.id) }
            return .onto(cell.id)
        }
        let position = y * grid.columns + x
        if let last = screen.cells.filter({ $0.row * grid.columns + $0.column < position }).max(by: { $0.index < $1.index }) {
            return .place(page: screen.page, index: last.index + 1)
        }
        if let first = screen.cells.min(by: { $0.index < $1.index }) {
            return .place(page: screen.page, index: first.index)
        }
        let count = layout.pages.indices.contains(screen.page) ? layout.pages[screen.page].count : 0
        return .place(page: screen.page, index: count)
    }

    /// The layout with `dragged` dropped there; a new folder takes `newID`.
    public static func dropping(
        _ dragged: LauncherItemID, _ drop: LauncherDrop, in layout: LauncherLayout, newID: String
    ) -> LauncherLayout {
        switch drop {
        case let .combine(target):
            guard case let .app(key) = dragged else { return layout }
            return combining(key, onto: target, in: layout, newID: newID)
        case let .onto(target):
            guard let (page, index) = top(target, in: layout) else { return layout }
            // Forward along its page, the item takes the target's place and the target moves back.
            if let (from, at) = top(dragged, in: layout), from == page, at < index {
                return moving(dragged, page: page, index: index + 1, in: layout)
            }
            return moving(dragged, page: page, index: index, in: layout)
        case let .place(page, index):
            return moving(dragged, page: page, index: index, in: layout)
        case .cell, .dock, .today:
            return layout
        }
    }

    // MARK: Edits

    /// The layout with an item (on Home, in a folder, or an app from the
    /// drawer) at `index` of page `page`, counted before it leaves its place.
    public static func moving(_ id: LauncherItemID, page: Int, index: Int, in layout: LauncherLayout) -> LauncherLayout {
        var result = layout
        var target = index
        if let (from, at) = top(id, in: layout), from == page, at < index { target -= 1 }
        guard let item = take(id, from: &result) else { return layout }
        insert(item, page: page, index: target, in: &result)
        return normalized(result)
    }

    /// The layout with app `key` in a new folder with app `target`, in the
    /// target's place, or at the end of folder `target`.
    public static func combining(
        _ key: LauncherAppKey, onto target: LauncherItemID, in layout: LauncherLayout, newID: String
    ) -> LauncherLayout {
        if case let .folder(id) = target, folder(id, in: layout)?.apps.contains(key) == true { return layout }
        guard .app(key) != target else { return layout }
        var result = layout
        guard take(.app(key), from: &result) != nil, let (page, index) = top(target, in: result) else { return layout }
        switch result.pages[page][index] {
        case let .app(other):
            result.pages[page][index] = .folder(LauncherFolder(id: newID, name: "", apps: [other, key]))
        case var .folder(folder):
            folder.apps.append(key)
            result.pages[page][index] = .folder(folder)
        case .widget:
            return layout
        }
        return normalized(result)
    }

    /// The layout with app `key` at `index` of folder `id`, counted before
    /// it leaves its place.
    public static func inserting(_ key: LauncherAppKey, intoFolder id: String, at index: Int,
                                 in layout: LauncherLayout) -> LauncherLayout {
        var target = index
        if let at = folder(id, in: layout)?.apps.firstIndex(of: key), at < index { target -= 1 }
        var result = layout
        guard take(.app(key), from: &result) != nil, let (page, place) = top(.folder(id), in: result),
              case var .folder(folder) = result.pages[page][place]
        else { return layout }
        folder.apps.insert(key, at: min(max(target, 0), folder.apps.count))
        result.pages[page][place] = .folder(folder)
        return normalized(result)
    }

    /// The layout with app `key` out of its folder, right after the folder.
    public static func takingOut(_ key: LauncherAppKey, of id: String, in layout: LauncherLayout) -> LauncherLayout {
        guard folder(id, in: layout)?.apps.contains(key) == true, let (page, index) = top(.folder(id), in: layout) else {
            return layout
        }
        return moving(.app(key), page: page, index: index + 1, in: layout)
    }

    /// The layout with an item off Home: an app or a folder's apps go to
    /// the drawer alone; a widget is gone.
    public static func removing(_ id: LauncherItemID, in layout: LauncherLayout) -> LauncherLayout {
        var result = layout
        guard let item = take(id, from: &result) else { return layout }
        for key in item.apps where !result.hidden.contains(key) { result.hidden.append(key) }
        return normalized(result)
    }

    /// The layout with folder `id` named `name`, on one line and within the
    /// longest name.
    public static func renaming(_ id: String, to name: String, in layout: LauncherLayout) -> LauncherLayout {
        guard let (page, index) = top(.folder(id), in: layout), case var .folder(folder) = layout.pages[page][index] else {
            return layout
        }
        folder.name = clip(LauncherJSON.line(name), utf16: LauncherLayout.longestName)
        var result = layout
        result.pages[page][index] = .folder(folder)
        return result
    }

    /// The layout with app `key` from the drawer on Home: at the end of the
    /// first page with room for it on `grid`, or on a new page. An app on
    /// Home stays where it is.
    public static func adding(_ key: LauncherAppKey, in layout: LauncherLayout, apps: [LauncherApp],
                              grid: LauncherGrid) -> LauncherLayout {
        var result = layout
        result.hidden.removeAll { $0 == key }
        guard top(.app(key), in: result) == nil, !result.pages.contains(where: { $0.contains { $0.apps.contains(key) } })
        else { return normalized(result) }
        let page = result.pages.indices.first {
            fits(result.pages[$0] + [.app(key)], layout: result, apps: apps, grid: grid)
        }
        insert(.app(key), page: page ?? result.pages.count, index: .max, in: &result)
        return normalized(result)
    }

    /// The layout with a new widget on page `page`: first on it if the page
    /// still fits a screen of `grid`, else alone on a new page after it.
    public static func adding(_ widget: LauncherWidget, page: Int, in layout: LauncherLayout, apps: [LauncherApp],
                              grid: LauncherGrid) -> LauncherLayout {
        var result = layout
        if result.pages.indices.contains(page),
           fits([.widget(widget)] + result.pages[page], layout: result, apps: apps, grid: grid) {
            result.pages[page].insert(.widget(widget), at: 0)
        } else {
            result.pages.insert([.widget(widget)], at: min(max(page + 1, 0), result.pages.count))
        }
        return normalized(result)
    }

    /// The layout as edits leave it: an app placed once at most and never
    /// while hidden, an id used once, a folder of one app dissolved into
    /// it, no empty folder and no empty page.
    public static func normalized(_ layout: LauncherLayout) -> LauncherLayout {
        var hidden: [LauncherAppKey] = []
        var placed = Set<LauncherAppKey>()
        for key in layout.hidden where placed.insert(key).inserted { hidden.append(key) }
        var ids = Set<String>()
        let pages = layout.pages.map { page in
            page.compactMap { item -> LauncherItem? in
                switch item {
                case let .app(key):
                    return placed.insert(key).inserted ? item : nil
                case var .folder(folder):
                    guard ids.insert(folder.id).inserted else { return nil }
                    folder.apps = folder.apps.filter { placed.insert($0).inserted }
                    switch folder.apps.count {
                    case 0: return nil
                    case 1: return .app(folder.apps[0])
                    default: return .folder(folder)
                    }
                case let .widget(widget):
                    return ids.insert(widget.id).inserted ? item : nil
                }
            }
        }.filter { !$0.isEmpty }
        var result = layout
        result.pages = pages
        result.hidden = hidden
        return result
    }

    /// The folder with id `id`.
    public static func folder(_ id: String, in layout: LauncherLayout) -> LauncherFolder? {
        guard let (page, index) = top(.folder(id), in: layout), case let .folder(folder) = layout.pages[page][index] else {
            return nil
        }
        return folder
    }

    /// Where an item is on a page (not in a folder).
    static func top(_ id: LauncherItemID, in layout: LauncherLayout) -> (page: Int, index: Int)? {
        for (page, items) in layout.pages.enumerated() {
            if let index = items.firstIndex(where: { $0.id == id }) { return (page, index) }
        }
        return nil
    }

    /// Takes an item from where it is: on a page, in a folder (an app), or
    /// hidden (an app from the drawer).
    private static func take(_ id: LauncherItemID, from layout: inout LauncherLayout) -> LauncherItem? {
        if let (page, index) = top(id, in: layout) {
            return layout.pages[page].remove(at: index)
        }
        guard case let .app(key) = id else { return nil }
        for page in layout.pages.indices {
            for index in layout.pages[page].indices {
                guard case var .folder(folder) = layout.pages[page][index], let at = folder.apps.firstIndex(of: key)
                else { continue }
                folder.apps.remove(at: at)
                layout.pages[page][index] = .folder(folder)
                return .app(key)
            }
        }
        guard let at = layout.hidden.firstIndex(of: key) else { return nil }
        layout.hidden.remove(at: at)
        return .app(key)
    }

    private static func insert(_ item: LauncherItem, page: Int, index: Int, in layout: inout LauncherLayout) {
        guard layout.pages.indices.contains(page) else {
            layout.pages.append([item])
            return
        }
        layout.pages[page].insert(item, at: min(max(index, 0), layout.pages[page].count))
    }

    /// The text cut to at most `limit` UTF-16 code units, between characters.
    public static func clip(_ text: String, utf16 limit: Int) -> String {
        var units = 0
        var result = ""
        for character in text {
            units += character.utf16.count
            guard units <= limit else { break }
            result.append(character)
        }
        return result
    }
}

/// The app drawer's list: every app, by label in the language's order, and
/// the ones whose label holds what the person typed, ignoring case,
/// diacritics and width.
public enum LauncherDrawer {
    public static func apps(_ apps: [LauncherApp], matching query: String = "", locale: Locale = .current) -> [LauncherApp] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        var seen = Set<LauncherAppKey>()
        let matching = apps.filter {
            seen.insert($0.key).inserted && (text.isEmpty || $0.label.range(of: text, options: options, locale: locale) != nil)
        }
        return matching.sorted { a, b in
            let order = a.label.compare(b.label, options: options.union(.numeric), locale: locale)
            if order != .orderedSame { return order == .orderedAscending }
            if a.component.identifier != b.component.identifier { return a.component.identifier < b.component.identifier }
            return a.key.user < b.key.user
        }
    }
}

/// What a drag of an item of Home carries: which item it is.
public enum LauncherDragToken {
    private static let prefix = "idroid-home:"

    public static func token(_ id: LauncherItemID) -> String {
        switch id {
        case let .app(key): "\(prefix)app:\(key.user):\(key.component.identifier)"
        case let .folder(id): "\(prefix)folder:\(id)"
        case let .widget(id): "\(prefix)widget:\(id)"
        }
    }

    public static func id(_ token: String) -> LauncherItemID? {
        guard token.hasPrefix(prefix) else { return nil }
        let parts = token.dropFirst(prefix.count).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        switch (parts.first, parts.count) {
        case ("app", 3):
            guard let user = Int(parts[1]), user >= 0, let component = AndroidComponent(identifier: String(parts[2]))
            else { return nil }
            return .app(LauncherAppKey(component: component, user: user))
        case ("folder", 2) where LauncherLayout.validID(String(parts[1])):
            return .folder(String(parts[1]))
        case ("widget", 2) where LauncherLayout.validID(String(parts[1])):
            return .widget(String(parts[1]))
        default:
            return nil
        }
    }
}

/// What the guest's launcher takes beyond version 1 of the protocol, from
/// the capabilities its `hello` names.
public struct LauncherHomeOffers: Equatable, Sendable {
    /// Layouts of version 2: pages, folders and widgets.
    public static let layoutCapability = "launcher.layout2"
    /// Layouts of version 3: items at cells of a grid, the dock and the
    /// Today page (`LauncherPlacement`).
    public static let layout3Capability = "launcher.layout3"
    /// The apps of `apps.json` carry their details (`LauncherAppDetails`).
    public static let libraryCapability = "launcher.library"
    /// `launcher.search`, a web search Android performs.
    public static let searchCapability = "launcher.search"
    /// `launcher.cards` while a panel is open over Home: a Home in front
    /// stays where it is, and Android's Back and Home come to the host.
    public static let panelsCapability = "launcher.panels"

    public var layout2: Bool
    public var layout3: Bool
    public var library: Bool
    public var search: Bool
    public var panels: Bool

    public init(capabilities: Set<String> = []) {
        layout2 = capabilities.contains(Self.layoutCapability)
        layout3 = layout2 && capabilities.contains(Self.layout3Capability)
        library = capabilities.contains(Self.libraryCapability)
        search = capabilities.contains(Self.searchCapability)
        panels = capabilities.contains(Self.panelsCapability)
    }

    /// The newest layout version the launcher takes.
    public var layoutVersion: Int {
        layout3 ? 3 : layout2 ? 2 : 1
    }
}

/// The light or dark status bar icons over the native Home: dark where the
/// background is light enough that black contrasts with it more than white
/// does (WCAG's relative luminance, whose crossing point is about 0.179).
public enum LauncherAppearance {
    /// The relative luminance of an sRGB colour, each channel 0...1.
    public static func luminance(red: Double, green: Double, blue: Double) -> Double {
        func linear(_ channel: Double) -> Double {
            let value = min(max(channel, 0), 1)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// Whether the icons over colours of these luminances, averaged, are dark.
    public static func darkIcons(luminances: [Double]) -> Bool {
        guard !luminances.isEmpty else { return false }
        let average = luminances.reduce(0, +) / Double(luminances.count)
        // Black's contrast (L + 0.05) / 0.05 against white's 1.05 / (L + 0.05).
        return (average + 0.05) * (average + 0.05) > 0.05 * 1.05
    }
}
