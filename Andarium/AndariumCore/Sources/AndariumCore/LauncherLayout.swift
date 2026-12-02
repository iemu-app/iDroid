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

    /// The apps the item places on Home.
    public var apps: [LauncherAppKey] {
        switch self {
        case let .app(key): [key]
        case let .folder(folder): folder.apps
        case .widget: []
        }
    }
}

/// The launcher's `layout.json`: Home as the person arranged it. The host
/// never writes it; an edit goes to the guest as `launcher.layout` with the
/// whole new file, which the launcher validates and writes.
///
/// Version 2 has pages of apps, folders and widgets; version 1, which a
/// launcher without `launcher.layout2` takes alone, is one list of apps.
public struct LauncherLayout: Equatable, Sendable {
    public static let version = 2
    public static let maximumBytes = 256 << 10
    /// The most apps, folders and widgets on Home (a folder's apps
    /// counted), and the most apps hidden.
    public static let maximumEntries = 4000
    /// The longest folder name, in UTF-16 code units.
    public static let longestName = 256
    /// The longest folder or widget id, in ASCII characters.
    public static let longestID = 64

    /// The version the file is written in.
    public var version: Int
    /// Home's pages, each in order, row by row from the top left.
    public var pages: [[LauncherItem]]
    /// Apps not on Home, which the drawer still lists.
    public var hidden: [LauncherAppKey]

    public init(version: Int = Self.version, pages: [[LauncherItem]] = [], hidden: [LauncherAppKey] = []) {
        self.version = version
        self.pages = pages
        self.hidden = hidden
    }

    /// A version 1 layout: one page of apps.
    public init(items: [LauncherAppKey], hidden: [LauncherAppKey] = []) {
        self.init(version: 1, pages: items.isEmpty ? [] : [items.map(LauncherItem.app)], hidden: hidden)
    }

    /// Whether the two hold the same Home, whatever their versions.
    public func arranges(like other: LauncherLayout) -> Bool {
        pages == other.pages && hidden == other.hidden
    }

    /// The layout as version 1 holds it: one page of apps, a folder's apps in
    /// its place, no widget.
    public func flattened() -> LauncherLayout {
        LauncherLayout(items: pages.flatMap { $0.flatMap(\.apps) }, hidden: hidden)
    }

    /// An id for a new folder or widget: a short random one no item has.
    public func newID() -> String {
        let used = Set(pages.flatMap { $0 }.compactMap { item -> String? in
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
        func keys(_ value: Any?) throws -> [LauncherAppKey] {
            guard let value else { return [] }
            guard let entries = value as? [Any], entries.count <= maximumEntries else {
                throw LauncherFileError.malformed
            }
            return try entries.map {
                guard let entry = $0 as? [String: Any], let key = LauncherJSON.key(entry) else {
                    throw LauncherFileError.malformed
                }
                return key
            }
        }
        switch version {
        case 1:
            return LauncherLayout(items: try keys(fields["items"]), hidden: try keys(fields["hidden"]))
        case 2:
            return LauncherLayout(pages: try pages(fields["pages"], keys: keys), hidden: try keys(fields["hidden"]))
        default:
            throw LauncherFileError.unsupportedVersion
        }
    }

    private static func pages(_ value: Any?, keys: (Any?) throws -> [LauncherAppKey]) throws -> [[LauncherItem]] {
        guard let value else { return [] }
        guard let pages = value as? [Any], pages.count <= maximumEntries else { throw LauncherFileError.malformed }
        var ids = Set<String>()
        var entries = 0
        func id(_ entry: [String: Any]) throws -> String {
            guard let id = entry["id"] as? String, validID(id), ids.insert(id).inserted else {
                throw LauncherFileError.malformed
            }
            return id
        }
        return try pages.map { page in
            guard let items = page as? [Any] else { throw LauncherFileError.malformed }
            return try items.map { value in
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
    }

    /// A folder or widget id: 1 to 64 of ASCII letters, digits, dashes and underscores.
    static func validID(_ id: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-".utf8)
        return (1...longestID).contains(id.utf8.count) && id.utf8.allSatisfy(allowed.contains)
    }

    /// The file's bytes in its version, keys sorted.
    public func encoded() -> Data {
        func entry(_ key: LauncherAppKey) -> [String: Any] {
            ["component": key.component.identifier, "user": key.user]
        }
        var fields: [String: Any] = ["version": version, "hidden": hidden.map(entry)]
        if version == 1 {
            fields["items"] = flattened().pages.flatMap { $0.flatMap(\.apps) }.map(entry)
        } else {
            fields["pages"] = pages.map { page in
                page.map { item -> [String: Any] in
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
            }
        }
        return (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
    }
}
