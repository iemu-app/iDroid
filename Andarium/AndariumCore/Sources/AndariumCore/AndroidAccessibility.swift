// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A rectangle of the guest's screen in its pixels, as Android gives one:
/// left, top, right, bottom.
public struct AndroidRect: Equatable, Hashable, Sendable {
    public var left: Int
    public var top: Int
    public var right: Int
    public var bottom: Int

    public init(left: Int, top: Int, right: Int, bottom: Int) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    public static let zero = AndroidRect(left: 0, top: 0, right: 0, bottom: 0)

    public var width: Int { max(0, right - left) }
    public var height: Int { max(0, bottom - top) }
    public var isEmpty: Bool { right <= left || bottom <= top }
    public var area: Int { width * height }

    /// The part both share; empty (`zero`) when they share none.
    public func intersection(_ other: AndroidRect) -> AndroidRect {
        let shared = AndroidRect(
            left: max(left, other.left), top: max(top, other.top),
            right: min(right, other.right), bottom: min(bottom, other.bottom))
        return shared.isEmpty ? .zero : shared
    }

    /// How much two rectangles are one: the area they share over the area
    /// either covers, from 0 to 1.
    public func overlap(_ other: AndroidRect) -> Double {
        let shared = intersection(other).area
        let union = area + other.area - shared
        return union > 0 ? Double(shared) / Double(union) : 0
    }

    public var cgRect: CGRect {
        CGRect(x: left, y: top, width: width, height: height)
    }

    init?(json: Any?) {
        guard let values = json as? [Any], values.count == 4 else { return nil }
        let numbers = values.compactMap { ($0 as? NSNumber)?.intValue }
        guard numbers.count == 4 else { return nil }
        self.init(left: numbers[0], top: numbers[1], right: numbers[2], bottom: numbers[3])
    }

    var json: [Int] { [left, top, right, bottom] }
}

/// One node of Android's accessibility tree, as the guest's accessibility
/// service exports it (`a11y.tree`, lineage `protocol/host-services.md`).
public struct AndroidAccessibilityNode: Equatable, Sendable {
    public struct Flags: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let clickable = Flags(rawValue: 1)
        public static let longClickable = Flags(rawValue: 1 << 1)
        public static let focusable = Flags(rawValue: 1 << 2)
        /// The input focus.
        public static let focused = Flags(rawValue: 1 << 3)
        public static let checkable = Flags(rawValue: 1 << 4)
        public static let checked = Flags(rawValue: 1 << 5)
        public static let partiallyChecked = Flags(rawValue: 1 << 6)
        public static let selected = Flags(rawValue: 1 << 7)
        public static let enabled = Flags(rawValue: 1 << 8)
        public static let editable = Flags(rawValue: 1 << 9)
        public static let scrollable = Flags(rawValue: 1 << 10)
        public static let password = Flags(rawValue: 1 << 11)
        public static let heading = Flags(rawValue: 1 << 12)
        public static let visible = Flags(rawValue: 1 << 13)
        public static let accessibilityFocused = Flags(rawValue: 1 << 14)
        public static let screenReaderFocusable = Flags(rawValue: 1 << 15)
        public static let multiLine = Flags(rawValue: 1 << 16)
        public static let invalid = Flags(rawValue: 1 << 17)
        public static let showingHint = Flags(rawValue: 1 << 18)
        public static let important = Flags(rawValue: 1 << 19)
        public static let textEntryKey = Flags(rawValue: 1 << 20)
        public static let dismissable = Flags(rawValue: 1 << 21)
        public static let contextClickable = Flags(rawValue: 1 << 22)
    }

    /// The standard actions the protocol names.
    public enum Action: String, CaseIterable, Hashable, Sendable {
        case click, longClick, focus
        case scrollForward, scrollBackward, scrollUp, scrollDown, scrollLeft, scrollRight
        case pageUp, pageDown, pageLeft, pageRight
        case setProgress, setText, setSelection
        case expand, collapse, dismiss, imeEnter, showOnScreen, contextClick
    }

    /// An action of the application's own, with the words it gives it.
    public struct CustomAction: Equatable, Hashable, Sendable {
        public var id: Int
        public var label: String
        public init(id: Int, label: String) {
            self.id = id
            self.label = label
        }
    }

    public struct Collection: Equatable, Sendable {
        public var rows: Int
        public var columns: Int
        public var hierarchical: Bool
        public init(rows: Int, columns: Int, hierarchical: Bool = false) {
            self.rows = rows
            self.columns = columns
            self.hierarchical = hierarchical
        }
    }

    public struct CollectionItem: Equatable, Sendable {
        public var row: Int
        public var column: Int
        public var rowSpan: Int
        public var columnSpan: Int
        public init(row: Int, column: Int, rowSpan: Int = 1, columnSpan: Int = 1) {
            self.row = row
            self.column = column
            self.rowSpan = rowSpan
            self.columnSpan = columnSpan
        }
    }

    /// A value between a minimum and a maximum: a slider, a progress bar.
    public struct Range: Equatable, Sendable {
        public enum Kind: Int, Sendable {
            case integer = 0, float = 1, percent = 2
        }
        public var kind: Kind
        public var minimum: Double
        public var maximum: Double
        public var current: Double
        public init(kind: Kind, minimum: Double, maximum: Double, current: Double) {
            self.kind = kind
            self.minimum = minimum
            self.maximum = maximum
            self.current = current
        }

        /// Where the value lies between the ends, from 0 to 1.
        public var fraction: Double {
            guard maximum > minimum else { return 0 }
            return min(1, max(0, (current - minimum) / (maximum - minimum)))
        }
    }

    public enum LiveRegion: Int, Sendable {
        case none = 0, polite = 1, assertive = 2
    }

    public var id: Int
    public var parent: Int?
    public var children: [Int]
    public var bounds: AndroidRect
    public var className: String?
    public var text: String?
    public var contentDescription: String?
    public var hint: String?
    public var stateDescription: String?
    public var roleDescription: String?
    public var paneTitle: String?
    public var tooltip: String?
    public var error: String?
    public var uniqueId: String?
    public var viewId: String?
    public var flags: Flags
    public var actions: Set<Action>
    public var clickLabel: String?
    public var longClickLabel: String?
    public var customActions: [CustomAction]
    public var collection: Collection?
    public var item: CollectionItem?
    public var range: Range?
    public var liveRegion: LiveRegion
    public var labeledBy: Int?
    public var selection: [Int]?
    public var inputType: Int?
    public var maxLength: Int?

    public init(
        id: Int, parent: Int? = nil, children: [Int] = [], bounds: AndroidRect,
        className: String? = nil, text: String? = nil, contentDescription: String? = nil, hint: String? = nil,
        stateDescription: String? = nil, roleDescription: String? = nil, paneTitle: String? = nil,
        tooltip: String? = nil, error: String? = nil, uniqueId: String? = nil, viewId: String? = nil,
        flags: Flags = [.visible, .enabled, .important], actions: Set<Action> = [],
        clickLabel: String? = nil, longClickLabel: String? = nil, customActions: [CustomAction] = [],
        collection: Collection? = nil, item: CollectionItem? = nil, range: Range? = nil,
        liveRegion: LiveRegion = .none, labeledBy: Int? = nil, selection: [Int]? = nil,
        inputType: Int? = nil, maxLength: Int? = nil
    ) {
        self.id = id
        self.parent = parent
        self.children = children
        self.bounds = bounds
        self.className = className
        self.text = text
        self.contentDescription = contentDescription
        self.hint = hint
        self.stateDescription = stateDescription
        self.roleDescription = roleDescription
        self.paneTitle = paneTitle
        self.tooltip = tooltip
        self.error = error
        self.uniqueId = uniqueId
        self.viewId = viewId
        self.flags = flags
        self.actions = actions
        self.clickLabel = clickLabel
        self.longClickLabel = longClickLabel
        self.customActions = customActions
        self.collection = collection
        self.item = item
        self.range = range
        self.liveRegion = liveRegion
        self.labeledBy = labeledBy
        self.selection = selection
        self.inputType = inputType
        self.maxLength = maxLength
    }

    /// A node as the guest writes it; nil when its id or bounds are missing.
    /// Unknown fields and action names are ignored.
    init?(json fields: [String: Any]) {
        guard let id = (fields["id"] as? NSNumber)?.intValue,
              let bounds = AndroidRect(json: fields["bounds"]) else { return nil }
        func text(_ key: String) -> String? {
            guard let value = fields[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        func int(_ key: String) -> Int? { (fields[key] as? NSNumber)?.intValue }
        func double(_ key: String, in object: [String: Any]) -> Double? { (object[key] as? NSNumber)?.doubleValue }
        self.init(
            id: id, parent: int("parent"),
            children: (fields["children"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue },
            bounds: bounds, className: text("class"), text: text("text"), contentDescription: text("desc"),
            hint: text("hint"), stateDescription: text("state"), roleDescription: text("role"),
            paneTitle: text("pane"), tooltip: text("tooltip"), error: text("error"), uniqueId: text("uid"),
            viewId: text("viewId"), flags: Flags(rawValue: int("flags") ?? 0),
            actions: Set((fields["actions"] as? [Any] ?? []).compactMap { ($0 as? String).flatMap(Action.init) }),
            clickLabel: text("clickLabel"), longClickLabel: text("longClickLabel"),
            customActions: (fields["custom"] as? [[String: Any]] ?? []).compactMap { entry in
                guard let id = (entry["id"] as? NSNumber)?.intValue, let label = entry["label"] as? String,
                      !label.isEmpty else { return nil }
                return CustomAction(id: id, label: label)
            },
            liveRegion: LiveRegion(rawValue: int("live") ?? 0) ?? .none,
            labeledBy: int("labeledBy"),
            selection: (fields["selection"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue },
            inputType: int("inputType"), maxLength: int("maxLength"))
        if let collection = fields["collection"] as? [String: Any] {
            self.collection = Collection(
                rows: (collection["rows"] as? NSNumber)?.intValue ?? 0,
                columns: (collection["cols"] as? NSNumber)?.intValue ?? 0,
                hierarchical: collection["hierarchical"] as? Bool ?? false)
        }
        if let item = fields["item"] as? [String: Any] {
            self.item = CollectionItem(
                row: (item["row"] as? NSNumber)?.intValue ?? 0, column: (item["col"] as? NSNumber)?.intValue ?? 0,
                rowSpan: (item["rowSpan"] as? NSNumber)?.intValue ?? 1,
                columnSpan: (item["colSpan"] as? NSNumber)?.intValue ?? 1)
        }
        if let range = fields["range"] as? [String: Any],
           let minimum = double("min", in: range), let maximum = double("max", in: range),
           let current = double("current", in: range), minimum.isFinite, maximum.isFinite, current.isFinite {
            self.range = Range(
                kind: Range.Kind(rawValue: (range["type"] as? NSNumber)?.intValue ?? 0) ?? .integer,
                minimum: minimum, maximum: maximum, current: current)
        }
    }

    /// The node as the guest writes it.
    public var json: [String: Any] {
        var fields: [String: Any] = ["id": id, "bounds": bounds.json, "flags": flags.rawValue]
        if let parent { fields["parent"] = parent }
        if !children.isEmpty { fields["children"] = children }
        let texts: [(String, String?)] = [
            ("class", className), ("text", text), ("desc", contentDescription), ("hint", hint),
            ("state", stateDescription), ("role", roleDescription), ("pane", paneTitle), ("tooltip", tooltip),
            ("error", error), ("uid", uniqueId), ("viewId", viewId), ("clickLabel", clickLabel),
            ("longClickLabel", longClickLabel),
        ]
        for case let (key, value?) in texts { fields[key] = value }
        if !actions.isEmpty { fields["actions"] = actions.map(\.rawValue).sorted() }
        if !customActions.isEmpty { fields["custom"] = customActions.map { ["id": $0.id, "label": $0.label] } }
        if let collection {
            fields["collection"] = ["rows": collection.rows, "cols": collection.columns,
                                    "hierarchical": collection.hierarchical]
        }
        if let item {
            fields["item"] = ["row": item.row, "col": item.column, "rowSpan": item.rowSpan, "colSpan": item.columnSpan]
        }
        if let range {
            fields["range"] = ["type": range.kind.rawValue, "min": range.minimum, "max": range.maximum,
                               "current": range.current]
        }
        if liveRegion != .none { fields["live"] = liveRegion.rawValue }
        if let labeledBy { fields["labeledBy"] = labeledBy }
        if let selection { fields["selection"] = selection }
        if let inputType { fields["inputType"] = inputType }
        if let maxLength { fields["maxLength"] = maxLength }
        return fields
    }

    public var isVisible: Bool { flags.contains(.visible) && !bounds.isEmpty }
    public var isEnabled: Bool { flags.contains(.enabled) }
    public var isEditable: Bool { flags.contains(.editable) }
    public var isCheckable: Bool { flags.contains(.checkable) }
    public var isScrollable: Bool { flags.contains(.scrollable) }
}

/// One of Android's windows, in the order Android lists them.
public struct AndroidAccessibilityWindow: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case application, input, system, overlay, divider, magnification, other
    }

    public var id: Int
    public var kind: Kind
    public var layer: Int
    public var bounds: AndroidRect
    public var root: Int?
    public var title: String?
    public var active: Bool
    public var focused: Bool
    public var pictureInPicture: Bool

    public init(
        id: Int, kind: Kind, layer: Int = 0, bounds: AndroidRect, root: Int?, title: String? = nil,
        active: Bool = false, focused: Bool = false, pictureInPicture: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.layer = layer
        self.bounds = bounds
        self.root = root
        self.title = title
        self.active = active
        self.focused = focused
        self.pictureInPicture = pictureInPicture
    }

    init?(json fields: [String: Any]) {
        guard let id = (fields["id"] as? NSNumber)?.intValue,
              let bounds = AndroidRect(json: fields["bounds"]) else { return nil }
        self.init(
            id: id, kind: (fields["type"] as? String).flatMap(Kind.init) ?? .other,
            layer: (fields["layer"] as? NSNumber)?.intValue ?? 0, bounds: bounds,
            root: (fields["root"] as? NSNumber)?.intValue,
            title: (fields["title"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            active: fields["active"] as? Bool ?? false, focused: fields["focused"] as? Bool ?? false,
            pictureInPicture: fields["pip"] as? Bool ?? false)
    }

    var json: [String: Any] {
        var fields: [String: Any] = ["id": id, "type": kind.rawValue, "layer": layer, "bounds": bounds.json]
        if let root { fields["root"] = root }
        if let title { fields["title"] = title }
        if active { fields["active"] = true }
        if focused { fields["focused"] = true }
        if pictureInPicture { fields["pip"] = true }
        return fields
    }
}

/// A tree, or what changed in it since the last (`a11y.tree`).
public struct AndroidAccessibilityUpdate: Equatable, Sendable {
    public var sequence: Int
    /// The whole tree, in place of the one before.
    public var full: Bool
    public var windows: [AndroidAccessibilityWindow]
    /// The nodes that are new or changed; every node of a full tree.
    public var nodes: [AndroidAccessibilityNode]
    public var removed: [Int]
    /// Android shows another screen: an activity, a dialog.
    public var screenChanged: Bool
    /// The node an application moved the accessibility focus to, or an
    /// editor that took the input focus.
    public var focus: Int?

    public init(
        sequence: Int, full: Bool, windows: [AndroidAccessibilityWindow], nodes: [AndroidAccessibilityNode],
        removed: [Int] = [], screenChanged: Bool = false, focus: Int? = nil
    ) {
        self.sequence = sequence
        self.full = full
        self.windows = windows
        self.nodes = nodes
        self.removed = removed
        self.screenChanged = screenChanged
        self.focus = focus
    }
}

/// What the host asks of a node (`a11y.action`).
public enum AndroidAccessibilityRequest: Equatable, Sendable {
    /// A standard action without arguments: click, long click, a scroll…
    case standard(AndroidAccessibilityNode.Action)
    case accessibilityFocus
    case clearAccessibilityFocus
    case setProgress(Double)
    case setText(String)
    case setSelection(start: Int, end: Int)
    case custom(id: Int)
}

/// Android's global actions (`a11y.global`).
public enum AndroidGlobalAction: String, Sendable, CaseIterable {
    case back, home, notifications, quickSettings, recents
}

/// The host services' accessibility messages (`a11y`).
public enum AndroidAccessibilityMessage: Equatable, Sendable {
    public static let capability = "a11y"

    /// Host → guest: the service on or off, and whether Android explores by
    /// touch (the host then sends no touches).
    case state(on: Bool, explore: Bool)
    /// Host → guest: a full tree again.
    case refresh
    case action(request: Int?, node: Int, AndroidAccessibilityRequest)
    case global(request: Int?, AndroidGlobalAction)
    /// Guest → host.
    case tree(AndroidAccessibilityUpdate)
    case announce(text: String, assertive: Bool)
    case reply(request: Int, ok: Bool)

    func encoded() -> (header: [String: Any], body: Data) {
        switch self {
        case let .state(on, explore):
            return (["t": "a11y.state", "on": on, "explore": explore], Data())
        case .refresh:
            return (["t": "a11y.refresh"], Data())
        case let .action(request, node, action):
            var header: [String: Any] = ["t": "a11y.action", "node": node]
            if let request { header["req"] = request }
            switch action {
            case let .standard(standard): header["action"] = standard.rawValue
            case .accessibilityFocus: header["action"] = "accessibilityFocus"
            case .clearAccessibilityFocus: header["action"] = "clearAccessibilityFocus"
            case let .setProgress(value):
                header["action"] = "setProgress"
                header["value"] = value
            case let .setText(text):
                header["action"] = "setText"
                header["text"] = text
            case let .setSelection(start, end):
                header["action"] = "setSelection"
                header["start"] = start
                header["end"] = end
            case let .custom(id):
                header["action"] = "custom"
                header["id"] = id
            }
            return (header, Data())
        case let .global(request, action):
            var header: [String: Any] = ["t": "a11y.global", "action": action.rawValue]
            if let request { header["req"] = request }
            return (header, Data())
        case let .tree(update):
            var header: [String: Any] = ["t": "a11y.tree", "seq": update.sequence, "windows": update.windows.map(\.json)]
            if update.full { header["full"] = true }
            if !update.removed.isEmpty { header["removed"] = update.removed }
            if update.screenChanged { header["screen"] = true }
            if let focus = update.focus { header["focus"] = focus }
            let body = (try? JSONSerialization.data(withJSONObject: update.nodes.map(\.json))) ?? Data("[]".utf8)
            return (header, body)
        case let .announce(text, assertive):
            return (["t": "a11y.announce", "assertive": assertive], Data(text.utf8))
        case let .reply(request, ok):
            return (["t": "a11y.reply", "req": request, "ok": ok], Data())
        }
    }

    /// The message of an `a11y.` frame; nil for a type it does not know or a
    /// malformed one, which the connection then ignores (a tree whose
    /// changes are missed asks for a full one, `AndroidAccessibilityTree`).
    static func decode(_ type: String, _ fields: [String: Any], _ body: Data) -> AndroidAccessibilityMessage? {
        switch type {
        case "a11y.tree":
            guard let sequence = (fields["seq"] as? NSNumber)?.intValue,
                  let windowList = fields["windows"] as? [[String: Any]],
                  let nodeList = (try? JSONSerialization.jsonObject(with: body.isEmpty ? Data("[]".utf8) : body))
                    as? [[String: Any]]
            else { return nil }
            return .tree(AndroidAccessibilityUpdate(
                sequence: sequence, full: fields["full"] as? Bool ?? false,
                windows: windowList.compactMap(AndroidAccessibilityWindow.init(json:)),
                nodes: nodeList.compactMap(AndroidAccessibilityNode.init(json:)),
                removed: (fields["removed"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue },
                screenChanged: fields["screen"] as? Bool ?? false,
                focus: (fields["focus"] as? NSNumber)?.intValue))
        case "a11y.announce":
            guard let text = String(data: body, encoding: .utf8), !text.isEmpty else { return nil }
            return .announce(text: text, assertive: fields["assertive"] as? Bool ?? false)
        case "a11y.reply":
            guard let request = (fields["req"] as? NSNumber)?.intValue else { return nil }
            return .reply(request: request, ok: fields["ok"] as? Bool ?? false)
        case "a11y.state":
            return .state(on: fields["on"] as? Bool ?? false, explore: fields["explore"] as? Bool ?? false)
        case "a11y.refresh":
            return .refresh
        case "a11y.action":
            guard let node = (fields["node"] as? NSNumber)?.intValue, let name = fields["action"] as? String
            else { return nil }
            let request = (fields["req"] as? NSNumber)?.intValue
            let action: AndroidAccessibilityRequest
            switch name {
            case "accessibilityFocus": action = .accessibilityFocus
            case "clearAccessibilityFocus": action = .clearAccessibilityFocus
            case "setProgress": action = .setProgress((fields["value"] as? NSNumber)?.doubleValue ?? 0)
            case "setText": action = .setText(fields["text"] as? String ?? "")
            case "setSelection":
                action = .setSelection(
                    start: (fields["start"] as? NSNumber)?.intValue ?? 0, end: (fields["end"] as? NSNumber)?.intValue ?? 0)
            case "custom":
                guard let id = (fields["id"] as? NSNumber)?.intValue else { return nil }
                action = .custom(id: id)
            default:
                guard let standard = AndroidAccessibilityNode.Action(rawValue: name) else { return nil }
                action = .standard(standard)
            }
            return .action(request: request, node: node, action)
        case "a11y.global":
            guard let action = (fields["action"] as? String).flatMap(AndroidGlobalAction.init) else { return nil }
            return .global(request: (fields["req"] as? NSNumber)?.intValue, action)
        default:
            return nil
        }
    }
}
