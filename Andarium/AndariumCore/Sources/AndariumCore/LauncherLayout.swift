// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// How many cells of Home's grid a widget takes, across and down.
public struct LauncherSpan: Hashable, Sendable {
    /// The most cells either way.
    public static let largest = 12

    public var columns: Int
    public var rows: Int

    public init(columns: Int, rows: Int) {
        self.columns = columns
        self.rows = rows
    }

    public static let one = LauncherSpan(columns: 1, rows: 1)
}

/// What a widget is. The built-in kinds are drawn by the host; `android`
/// stands for an Android AppWidget, which nothing hosts, so the host shows a
/// placeholder; a kind this side does not know is kept and shows as an empty
/// slot.
public struct LauncherWidgetKind: RawRepresentable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let clock = LauncherWidgetKind(rawValue: "clock")
    public static let search = LauncherWidgetKind(rawValue: "search")
    public static let weather = LauncherWidgetKind(rawValue: "weather")
    public static let android = LauncherWidgetKind(rawValue: "android")

    /// A kind's name: 1 to 64 of lowercase ASCII letters, digits, dots,
    /// dashes and underscores.
    static func valid(_ name: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789._-".utf8)
        return (1...64).contains(name.utf8.count) && name.utf8.allSatisfy(allowed.contains)
    }
}

/// A widget on Home: a slot of its kind and span.
public struct LauncherWidget: Equatable, Sendable {
    public var id: String
    public var kind: LauncherWidgetKind
    public var span: LauncherSpan
    /// An Android widget's AppWidget provider and the user whose it is.
    public var provider: LauncherAppKey?

    public init(id: String, kind: LauncherWidgetKind, span: LauncherSpan, provider: LauncherAppKey? = nil) {
        self.id = id
        self.kind = kind
        self.span = span
        self.provider = provider
    }
}

/// A folder on Home: its name ("" for none) and its apps in order.
public struct LauncherFolder: Equatable, Sendable {
    public var id: String
    public var name: String
    public var apps: [LauncherAppKey]

    public init(id: String, name: String, apps: [LauncherAppKey]) {
        self.id = id
        self.name = name
        self.apps = apps
    }
}

/// Which item of Home: an app by its key, a folder or a widget by its id.
public enum LauncherItemID: Hashable, Sendable {
    case app(LauncherAppKey)
    case folder(String)
    case widget(String)
}

/// One place on a page of Home.
public enum LauncherItem: Equatable, Sendable {
    case app(LauncherAppKey)
    case folder(LauncherFolder)
    case widget(LauncherWidget)

    public var id: LauncherItemID {
        switch self {
        case let .app(key): .app(key)
        case let .folder(folder): .folder(folder.id)
        case let .widget(widget): .widget(widget.id)
        }
    }

    /// The cells it takes: a widget's span, one for an app or a folder.
    public var span: LauncherSpan {
        if case let .widget(widget) = self { return widget.span }
        return .one
    }

    /// The apps the item places on Home.
    public var apps: [LauncherAppKey] {
        switch self {
        case let .app(key): [key]
        case let .folder(folder): folder.apps
        case .widget: []
        }
    }
}

/// A cell of a page of Home's grid, from its top left.
public struct LauncherSlot: Hashable, Sendable {
    public var column: Int
    public var row: Int

    public init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }

    /// The cell at `index`, counted row by row from the top left of `grid`.
    public init(index: Int, on grid: LauncherGrid) {
        self.init(column: index % grid.columns, row: index / grid.columns)
    }

    /// Its place counted row by row from the top left of `grid`.
    public func index(on grid: LauncherGrid) -> Int {
        row * grid.columns + column
    }
}

/// The launcher's `layout.json`: Home as the person arranged it. The host
/// never writes it; an edit goes to the guest as `launcher.layout` with the
/// whole new file, which the launcher validates and writes.
///
/// Version 3 places each item of a page at a cell of its grid and adds the
/// dock and the Today page's widgets; version 2, for a launcher without
/// `launcher.layout3`, has pages of apps, folders and widgets in order;
/// version 1, which a launcher without `launcher.layout2` takes alone, is one
/// list of apps.
public struct LauncherLayout: Equatable, Sendable {
    public static let version = 3
    public static let maximumBytes = 256 << 10
    /// The most apps, folders and widgets on Home (a folder's apps
    /// counted), and the most apps hidden.
    public static let maximumEntries = 4000
    /// The longest folder name, in UTF-16 code units.
    public static let longestName = 256
    /// The longest folder or widget id, in ASCII characters.
    public static let longestID = 64
    /// The most apps and folders a version 3 dock holds.
    public static let largestDock = 12

    /// The version the file is written in.
    public var version: Int
    /// Home's pages, each in order, row by row from the top left (in version
    /// 3, by the cell each item's top left is at).
    public var pages: [[LauncherItem]]
    /// Apps not on Home, which the drawer still lists.
    public var hidden: [LauncherAppKey]
    /// Version 3: the grid of a page that `places` are on.
    public var grid: LauncherGrid?
    /// Version 3: the cell each item of a page has its top left at.
    public var places: [LauncherItemID: LauncherSlot]
    /// Version 3: the dock's apps and folders, in order.
    public var dock: [LauncherItem]
    /// Version 3: the Today page's widgets, from the top.
    public var today: [LauncherWidget]
    /// Version 3: the pages (by their place in `pages`) the person left out of
    /// Home. They keep their items, and their place among the others.
    public var hiddenPages: Set<Int>

    public init(version: Int = Self.version, pages: [[LauncherItem]] = [], hidden: [LauncherAppKey] = [],
                grid: LauncherGrid? = nil, places: [LauncherItemID: LauncherSlot] = [:], dock: [LauncherItem] = [],
                today: [LauncherWidget] = [], hiddenPages: Set<Int> = []) {
        self.version = version
        self.pages = pages
        self.hidden = hidden
        self.grid = grid
        self.places = places
        self.dock = dock
        self.today = today
        self.hiddenPages = hiddenPages
    }

    /// A version 1 layout: one page of apps.
    public init(items: [LauncherAppKey], hidden: [LauncherAppKey] = []) {
        self.init(version: 1, pages: items.isEmpty ? [] : [items.map(LauncherItem.app)], hidden: hidden)
    }

    /// Whether the two hold the same Home, whatever their versions.
    public func arranges(like other: LauncherLayout) -> Bool {
        pages == other.pages && hidden == other.hidden && grid == other.grid && places == other.places
            && dock == other.dock && today == other.today && hiddenPages == other.hiddenPages
    }

    /// Every item: the pages', the dock's and the Today page's.
    public var allItems: [LauncherItem] {
        pages.flatMap { $0 } + dock + today.map(LauncherItem.widget)
    }

    /// The layout as version 1 holds it: one page of apps, a folder's apps in
    /// its place, no widget.
    public func flattened() -> LauncherLayout {
        LauncherLayout(items: pages.flatMap { $0.flatMap(\.apps) }, hidden: hidden)
    }

    /// An id for a new folder or widget: a short random one no item has.
    public func newID() -> String {
        let used = Set(allItems.compactMap { item -> String? in
            switch item.id {
            case .app: nil
            case let .folder(id), let .widget(id): id
            }
        })
        while true {
            let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
            if !used.contains(id) { return id }
        }
    }

    public static func decode(_ data: Data) throws -> LauncherLayout {
        guard data.count <= maximumBytes else { throw LauncherFileError.tooLarge }
        let fields = try LauncherJSON.object(data)
        guard let version = LauncherJSON.int(fields["version"]) else { throw LauncherFileError.malformed }
        var reader = Reader()
        switch version {
        case 1:
            return LauncherLayout(items: try reader.keys(fields["items"]), hidden: try reader.keys(fields["hidden"]))
        case 2:
            let pages = try reader.list(fields["pages"]).map { try reader.list($0, required: true).map { try reader.item($0) } }
            return LauncherLayout(version: 2, pages: pages, hidden: try reader.keys(fields["hidden"]))
        case 3:
            guard let size = fields["grid"] as? [Any], size.count == 2,
                  let columns = LauncherJSON.int(size[0]), let rows = LauncherJSON.int(size[1]),
                  (1...LauncherSpan.largest).contains(columns), (1...LauncherSpan.largest).contains(rows)
            else { throw LauncherFileError.malformed }
            let grid = LauncherGrid(columns: columns, rows: rows)
            var places: [LauncherItemID: LauncherSlot] = [:]
            let pages = try reader.list(fields["pages"]).map { page in
                // Each item's cells, which no other item of its page covers.
                var taken = Set<Int>()
                return try reader.list(page, required: true).map { value -> LauncherItem in
                    let item = try reader.item(value)
                    guard let entry = value as? [String: Any], let at = entry["at"] as? [Any], at.count == 2,
                          let column = LauncherJSON.int(at[0]), let row = LauncherJSON.int(at[1]),
                          column >= 0, row >= 0
                    else { throw LauncherFileError.malformed }
                    let span = item.span
                    guard column + span.columns <= columns, row + span.rows <= rows else {
                        throw LauncherFileError.malformed
                    }
                    for y in row..<(row + span.rows) {
                        for x in column..<(column + span.columns) {
                            guard taken.insert(y * columns + x).inserted else { throw LauncherFileError.malformed }
                        }
                    }
                    places[item.id] = LauncherSlot(column: column, row: row)
                    return item
                }
            }
            let dock = try reader.list(fields["dock"]).map { value -> LauncherItem in
                let item = try reader.item(value)
                if case .widget = item { throw LauncherFileError.malformed }
                return item
            }
            guard dock.count <= largestDock else { throw LauncherFileError.malformed }
            let today = try reader.list(fields["today"]).map { value -> LauncherWidget in
                guard case let .widget(widget) = try reader.item(value) else { throw LauncherFileError.malformed }
                return widget
            }
            let hiddenPages = try reader.list(fields["hiddenPages"]).map { value -> Int in
                guard let page = LauncherJSON.int(value), pages.indices.contains(page) else {
                    throw LauncherFileError.malformed
                }
                return page
            }
            return LauncherLayout(version: 3, pages: pages, hidden: try reader.keys(fields["hidden"]), grid: grid,
                                  places: places, dock: dock, today: today, hiddenPages: Set(hiddenPages))
        default:
            throw LauncherFileError.unsupportedVersion
        }
    }

    /// The strict reading of a layout's lists and items: an id used once,
    /// and at most `maximumEntries` items on Home, a folder's apps counted.
    private struct Reader {
        var ids = Set<String>()
        var entries = 0

        /// A list; nil (absent) is an empty one unless it is required.
        func list(_ value: Any?, required: Bool = false) throws -> [Any] {
            guard let value else {
                if required { throw LauncherFileError.malformed }
                return []
            }
            guard let list = value as? [Any], list.count <= maximumEntries else { throw LauncherFileError.malformed }
            return list
        }

        func keys(_ value: Any?) throws -> [LauncherAppKey] {
            try list(value).map {
                guard let entry = $0 as? [String: Any], let key = LauncherJSON.key(entry) else {
                    throw LauncherFileError.malformed
                }
                return key
            }
        }

        mutating func id(_ entry: [String: Any]) throws -> String {
            guard let id = entry["id"] as? String, validID(id), ids.insert(id).inserted else {
                throw LauncherFileError.malformed
            }
            return id
        }

        mutating func item(_ value: Any) throws -> LauncherItem {
            guard let entry = value as? [String: Any], let type = entry["type"] as? String else {
                throw LauncherFileError.malformed
            }
            let item: LauncherItem
            switch type {
            case "app":
                guard let key = LauncherJSON.key(entry) else { throw LauncherFileError.malformed }
                item = .app(key)
            case "folder":
                let id = try id(entry)
                var name = ""
                if let value = entry["name"] {
                    guard let text = value as? String, text.utf16.count <= longestName else {
                        throw LauncherFileError.malformed
                    }
                    name = text
                }
                guard entry["apps"] is [Any] else { throw LauncherFileError.malformed }
                item = .folder(LauncherFolder(id: id, name: name, apps: try keys(entry["apps"])))
            case "widget":
                let id = try id(entry)
                guard let kind = entry["kind"] as? String, LauncherWidgetKind.valid(kind),
                      let span = entry["span"] as? [Any], span.count == 2,
                      let columns = LauncherJSON.int(span[0]), let rows = LauncherJSON.int(span[1]),
                      (1...LauncherSpan.largest).contains(columns), (1...LauncherSpan.largest).contains(rows)
                else { throw LauncherFileError.malformed }
                var provider: LauncherAppKey?
                if let component = entry["provider"] {
                    guard let user = entry["user"],
                          let key = LauncherJSON.key(["component": component, "user": user])
                    else { throw LauncherFileError.malformed }
                    provider = key
                }
                item = .widget(LauncherWidget(id: id, kind: LauncherWidgetKind(rawValue: kind),
                                              span: LauncherSpan(columns: columns, rows: rows), provider: provider))
            default:
                throw LauncherFileError.malformed
            }
            // A folder counts with its apps.
            entries += 1
            if case let .folder(folder) = item { entries += folder.apps.count }
            guard entries <= maximumEntries else { throw LauncherFileError.malformed }
            return item
        }
    }

    /// A folder or widget id: 1 to 64 of ASCII letters, digits, dashes and underscores.
    static func validID(_ id: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-".utf8)
        return (1...longestID).contains(id.utf8.count) && id.utf8.allSatisfy(allowed.contains)
    }

    /// The file's bytes in its version, keys sorted. Version 2 holds the
    /// pages alone; version 1, their apps.
    public func encoded() -> Data {
        func entry(_ key: LauncherAppKey) -> [String: Any] {
            ["component": key.component.identifier, "user": key.user]
        }
        func item(_ item: LauncherItem) -> [String: Any] {
            switch item {
            case let .app(key):
                return entry(key).merging(["type": "app"]) { $1 }
            case let .folder(folder):
                return ["type": "folder", "id": folder.id, "name": folder.name, "apps": folder.apps.map(entry)]
            case let .widget(widget):
                var fields: [String: Any] = ["type": "widget", "id": widget.id, "kind": widget.kind.rawValue,
                                             "span": [widget.span.columns, widget.span.rows]]
                if let provider = widget.provider {
                    fields["provider"] = provider.component.identifier
                    fields["user"] = provider.user
                }
                return fields
            }
        }
        var fields: [String: Any] = ["version": version, "hidden": hidden.map(entry)]
        switch version {
        case 1:
            fields["items"] = flattened().pages.flatMap { $0.flatMap(\.apps) }.map(entry)
        case 2:
            fields["pages"] = pages.map { $0.map(item) }
        default:
            let grid = grid ?? LauncherGrid(columns: 4, rows: 6)
            fields["grid"] = [grid.columns, grid.rows]
            fields["pages"] = pages.map { page in
                page.map { value -> [String: Any] in
                    var fields = item(value)
                    if let place = places[value.id] { fields["at"] = [place.column, place.row] }
                    return fields
                }
            }
            fields["dock"] = dock.map(item)
            fields["today"] = today.map { item(.widget($0)) }
            // One that does not know the field shows every page.
            if !hiddenPages.isEmpty { fields["hiddenPages"] = hiddenPages.sorted() }
        }
        return (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
    }
}
