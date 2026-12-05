// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A region of the guest's screen that the device fills with a view of its
/// own (a WebView's web view, the native launcher's Home), as the display
/// shows it now.
public struct AndroidAccessibilityRegion: Equatable, Sendable {
    public var id: UInt32
    public var rect: AndroidRect

    public init(id: UInt32, rect: AndroidRect) {
        self.id = id
        self.rect = rect
    }

    /// The prefix of the unique id with which a node names the region the
    /// device fills in its place (`app.iemu.idroid.region:<id>`).
    public static let uniqueIdPrefix = "app.iemu.idroid.region:"
}

/// What the device's assistive technologies get for one focusable part of
/// Android's screen.
public struct AndroidAccessibilityElement: Equatable, Sendable {
    public enum Key: Hashable, Sendable {
        case node(Int)
        /// A window that gives no element of its own: an application drawn
        /// without accessibility information, such as a game.
        case window(Int)
    }

    public struct Traits: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let button = Traits(rawValue: 1)
        public static let toggle = Traits(rawValue: 1 << 1)
        public static let header = Traits(rawValue: 1 << 2)
        public static let adjustable = Traits(rawValue: 1 << 3)
        public static let image = Traits(rawValue: 1 << 4)
        public static let staticText = Traits(rawValue: 1 << 5)
        public static let selected = Traits(rawValue: 1 << 6)
        public static let notEnabled = Traits(rawValue: 1 << 7)
        public static let textEntry = Traits(rawValue: 1 << 8)
        public static let searchField = Traits(rawValue: 1 << 9)
    }

    public enum Value: Equatable, Sendable {
        case text(String)
        /// On or off: a switch, a check box.
        case toggle(Bool)
        /// Where a slider or a progress bar stands, from 0 to 1.
        case fraction(Double)
    }

    /// What the element offers besides activation, increment, decrement and
    /// scrolling.
    public enum Action: Hashable, Sendable {
        case longPress(label: String?)
        case custom(id: Int, label: String)
        case expand, collapse, dismiss
        /// Android's notification shade and quick settings, from the status bar.
        case notifications, quickSettings
        /// Touches straight to Android, for what gives no element.
        case directTouch
    }

    public var key: Key
    /// The node actions go to; nil for a window's placeholder.
    public var node: Int?
    public var window: Int
    /// Where it is on the guest's screen, in its pixels, within its window.
    public var frame: AndroidRect
    /// Android's own words: the node's, those of what it merges, its role.
    public var label: String
    public var value: Value?
    /// Android's hints: the click action's label, the tooltip.
    public var hints: [String]
    /// The error Android shows for the field.
    public var error: String?
    public var traits: Traits
    public var actions: [Action]

    public init(
        key: Key, node: Int?, window: Int, frame: AndroidRect, label: String, value: Value? = nil,
        hints: [String] = [], error: String? = nil, traits: Traits = [], actions: [Action] = []
    ) {
        self.key = key
        self.node = node
        self.window = window
        self.frame = frame
        self.label = label
        self.value = value
        self.hints = hints
        self.error = error
        self.traits = traits
        self.actions = actions
    }
}

/// One stop of the reading order: an element, or the device's own view over
/// a region.
public enum AndroidAccessibilityItem: Equatable, Sendable {
    case element(AndroidAccessibilityElement)
    case region(UInt32)
}

/// VoiceOver's scroll, by the way the fingers move: up shows what is below.
public enum AndroidScrollDirection: Sendable, CaseIterable {
    case up, down, left, right, next, previous
}

/// The elements of Android's screen in reading order, as TalkBack would focus
/// them: actionable nodes (clickable, long-clickable, focusable, or screen
/// reader focusable) that say something or hold nothing; the items of a list
/// that say something; and text no focusable ancestor speaks for. A focused
/// node speaks for its descendants that are not focused themselves: their
/// words join its label, and a switch among them makes it a toggle. Windows
/// read from the top of the screen down (the status bar, the application, the
/// navigation bar), the topmost first where they start level, and each
/// window's nodes in tree order. Where a node is a region the device fills,
/// the region's view takes its place and its subtree.
public struct AndroidAccessibilityPlan: Equatable, Sendable {
    public private(set) var items: [AndroidAccessibilityItem] = []
    private var index: [AndroidAccessibilityElement.Key: Int] = [:]
    /// The element VoiceOver goes to on a new screen.
    public private(set) var screenFocus: AndroidAccessibilityElement.Key?

    public init() {}

    public init(tree: AndroidAccessibilityTree, regions: [AndroidAccessibilityRegion]) {
        var planner = Planner(tree: tree, regions: regions)
        items = planner.items()
        for (position, item) in items.enumerated() {
            if case let .element(element) = item { index[element.key] = position }
        }
        screenFocus = planner.screenFocus(items)
    }

    public var elements: [AndroidAccessibilityElement] {
        items.compactMap {
            if case let .element(element) = $0 { return element }
            return nil
        }
    }

    public func element(_ key: AndroidAccessibilityElement.Key) -> AndroidAccessibilityElement? {
        guard let position = index[key], case let .element(element) = items[position] else { return nil }
        return element
    }

    /// The scroll that brings more of a list in, as TalkBack's does at its
    /// edge: VoiceOver moved on to `key` from the element just before it (or
    /// back from the one just after it), and `key` is the last (first)
    /// element inside the nearest node around it that scrolls forward
    /// (backward). Nil otherwise: a move by touch, or one inside the list.
    public func edgeScroll(
        from previous: AndroidAccessibilityElement.Key?, to key: AndroidAccessibilityElement.Key,
        in tree: AndroidAccessibilityTree
    ) -> (node: Int, action: AndroidAccessibilityNode.Action)? {
        guard let previous, let from = index[previous], let to = index[key],
              case let .element(element) = items[to], let node = element.node else { return nil }
        let forward: Bool
        if from + 1 == to {
            forward = true
        } else if to + 1 == from {
            forward = false
        } else {
            return nil
        }
        let action: AndroidAccessibilityNode.Action = forward ? .scrollForward : .scrollBackward
        guard let scroller = tree.ancestors(of: node).first(where: { $0.actions.contains(action) }) else { return nil }
        // Nothing of the list lies further that way.
        let further = forward ? items[(to + 1)...] : items[..<to]
        for item in further {
            guard case let .element(other) = item, let otherNode = other.node else { continue }
            if tree.ancestors(of: otherNode).contains(where: { $0.id == scroller.id }) { return nil }
        }
        return (scroller.id, action)
    }

    /// The element that stands for a node: the node's own, or that of the
    /// nearest ancestor that speaks for it.
    public func element(standingFor node: Int, in tree: AndroidAccessibilityTree) -> AndroidAccessibilityElement? {
        if let own = element(.node(node)) { return own }
        for ancestor in tree.ancestors(of: node) {
            if let element = element(.node(ancestor.id)) { return element }
        }
        return nil
    }
}

extension AndroidAccessibilityTree {
    /// The node that scrolls for VoiceOver's scroll from an element's node,
    /// and how: the node or its nearest ancestor that scrolls that way, an
    /// ancestor that scrolls in that very direction before one that only
    /// scrolls forward or backward.
    public func scroll(
        from id: Int, _ direction: AndroidScrollDirection
    ) -> (node: Int, action: AndroidAccessibilityNode.Action)? {
        let directional: [AndroidAccessibilityNode.Action]
        let general: [AndroidAccessibilityNode.Action]
        switch direction {
        case .up: (directional, general) = ([.scrollDown, .pageDown], [.scrollForward])
        case .down: (directional, general) = ([.scrollUp, .pageUp], [.scrollBackward])
        case .left: (directional, general) = ([.scrollRight, .pageRight], [.scrollForward])
        case .right: (directional, general) = ([.scrollLeft, .pageLeft], [.scrollBackward])
        case .next: (directional, general) = ([], [.scrollForward])
        case .previous: (directional, general) = ([], [.scrollBackward])
        }
        let chain = (self[id].map { [$0] } ?? []) + ancestors(of: id)
        for candidates in [directional, general] {
            for node in chain {
                if let action = candidates.first(where: node.actions.contains) { return (node.id, action) }
            }
        }
        return nil
    }

    /// Which rows of a list show, for what VoiceOver says after a scroll:
    /// the first and last row of the node's visible items, as their
    /// collection item info numbers them from 0, and the rows the list holds;
    /// nil where the node or its items say none.
    public func shownRows(of id: Int) -> (first: Int, last: Int, count: Int)? {
        guard let node = self[id], let collection = node.collection, collection.rows > 0 else { return nil }
        var rows: [Int] = []
        var pending = children(of: node)
        var seen: Set<Int> = [id]
        while let child = pending.popLast() {
            guard seen.insert(child.id).inserted, child.isVisible else { continue }
            if let item = child.item {
                rows.append(item.row)
                rows.append(item.row + max(1, item.rowSpan) - 1)
            } else {
                pending.append(contentsOf: children(of: child))
            }
        }
        guard let first = rows.min(), let last = rows.max() else { return nil }
        return (first, last, collection.rows)
    }

    /// What raises (or lowers) a slider's value: its scroll forward (back),
    /// as Android's seek bars take it, or else a twentieth of its range set.
    public func adjustment(of id: Int, increment: Bool) -> AndroidAccessibilityRequest? {
        guard let node = self[id], let range = node.range else { return nil }
        let scroll: AndroidAccessibilityNode.Action = increment ? .scrollForward : .scrollBackward
        if node.actions.contains(scroll) { return .standard(scroll) }
        guard node.actions.contains(.setProgress) else { return nil }
        let span = range.maximum - range.minimum
        guard span > 0 else { return nil }
        var step = span / 20
        if range.kind == .integer { step = max(1, step.rounded()) }
        let target = min(range.maximum, max(range.minimum, range.current + (increment ? step : -step)))
        guard target != range.current else { return nil }
        return .setProgress(target)
    }
}

private struct Planner {
    let tree: AndroidAccessibilityTree
    let regions: [UInt32: AndroidAccessibilityRegion]
    /// Regions some node names by its unique id: only that node takes them.
    let named: Set<UInt32>
    var placed: Set<UInt32> = []
    var speaking: [Int: Bool] = [:]
    var focused: [Int: Bool] = [:]
    let screenBottom: Int
    /// How many words a label merges at most.
    static let maximumParts = 64

    init(tree: AndroidAccessibilityTree, regions: [AndroidAccessibilityRegion]) {
        self.tree = tree
        self.regions = Dictionary(regions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var named: Set<UInt32> = []
        for node in tree.nodes.values {
            if let id = Self.regionId(node) { named.insert(id) }
        }
        self.named = named
        screenBottom = tree.windows.map(\.bounds.bottom).max() ?? 0
    }

    static func regionId(_ node: AndroidAccessibilityNode) -> UInt32? {
        guard let unique = node.uniqueId, unique.hasPrefix(AndroidAccessibilityRegion.uniqueIdPrefix) else { return nil }
        return UInt32(unique.dropFirst(AndroidAccessibilityRegion.uniqueIdPrefix.count))
    }

    static func words(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    // MARK: Order

    /// The windows from the top of the screen down, the topmost first where
    /// two start level; windows with no area are left out.
    func orderedWindows() -> [AndroidAccessibilityWindow] {
        tree.windows.enumerated()
            .filter { !$0.element.bounds.isEmpty }
            .sorted { first, second in
                let (a, b) = (first.element, second.element)
                if a.bounds.top != b.bounds.top { return a.bounds.top < b.bounds.top }
                if a.bounds.left != b.bounds.left { return a.bounds.left < b.bounds.left }
                if a.layer != b.layer { return a.layer > b.layer }
                return first.offset < second.offset
            }
            .map(\.element)
    }

    mutating func items() -> [AndroidAccessibilityItem] {
        var items: [AndroidAccessibilityItem] = []
        for window in orderedWindows() {
            guard let root = window.root.flatMap({ tree[$0] }) else { continue }
            let before = items.count
            var visited: Set<Int> = []
            walk(root, in: window, into: &items, visited: &visited)
            if items.count == before, window.kind == .application {
                items.append(.element(AndroidAccessibilityElement(
                    key: .window(window.id), node: nil, window: window.id, frame: window.bounds,
                    label: Self.words(window.title) ?? "", actions: [.directTouch])))
            }
        }
        return items
    }

    mutating func walk(
        _ node: AndroidAccessibilityNode, in window: AndroidAccessibilityWindow,
        into items: inout [AndroidAccessibilityItem], visited: inout Set<Int>
    ) {
        guard visited.insert(node.id).inserted, node.isVisible else { return }
        if let region = region(for: node) {
            placed.insert(region)
            items.append(.region(region))
            return
        }
        if shouldFocus(node, in: window), let element = describe(node, in: window) {
            items.append(.element(element))
        }
        for child in tree.children(of: node) {
            walk(child, in: window, into: &items, visited: &visited)
        }
    }

    /// The region the device fills in this node's place: the one the node
    /// names, or else one that covers the same rectangle.
    func region(for node: AndroidAccessibilityNode) -> UInt32? {
        if let id = Self.regionId(node) {
            return regions[id] != nil && !placed.contains(id) ? id : nil
        }
        return regions.values
            .filter { !named.contains($0.id) && !placed.contains($0.id) && $0.rect.overlap(node.bounds) >= 0.9 }
            .min { $0.id < $1.id }?.id
    }

    /// The element VoiceOver goes to on a new screen: the first one of the
    /// active window, or else of the topmost application window, or else
    /// the first one.
    func screenFocus(_ items: [AndroidAccessibilityItem]) -> AndroidAccessibilityElement.Key? {
        let elements = items.compactMap { item -> AndroidAccessibilityElement? in
            if case let .element(element) = item { return element }
            return nil
        }
        if let active = tree.windows.first(where: \.active),
           let first = elements.first(where: { $0.window == active.id }) {
            return first.key
        }
        let applications = tree.windows.filter { $0.kind == .application }.sorted { $0.layer > $1.layer }
        for window in applications {
            if let first = elements.first(where: { $0.window == window.id }) { return first.key }
        }
        return elements.first?.key
    }

    // MARK: Which nodes are focused

    func isActionable(_ node: AndroidAccessibilityNode) -> Bool {
        node.flags.contains(.screenReaderFocusable)
            || !node.flags.isDisjoint(with: [.clickable, .longClickable, .focusable])
            || !node.actions.isDisjoint(with: [.click, .longClick, .focus])
    }

    func hasText(_ node: AndroidAccessibilityNode) -> Bool {
        Self.words(node.contentDescription) != nil || Self.words(node.text) != nil
    }

    /// The node says something: its text, a checked state, or the words of
    /// descendants that are not focusable themselves.
    mutating func isSpeaking(_ node: AndroidAccessibilityNode) -> Bool {
        if let known = speaking[node.id] { return known }
        speaking[node.id] = false
        var result = hasText(node) || node.isCheckable
        if !result {
            for child in tree.children(of: node) where child.isVisible && !isFocusable(child) {
                if isSpeaking(child) {
                    result = true
                    break
                }
            }
        }
        speaking[node.id] = result
        return result
    }

    func isListItem(_ node: AndroidAccessibilityNode) -> Bool {
        guard let parent = node.parent.flatMap({ tree[$0] }) else { return false }
        return parent.isScrollable || parent.collection != nil
    }

    /// A container as large as its window says nothing by itself unless it
    /// takes a click.
    func isWindowContainer(_ node: AndroidAccessibilityNode, in window: AndroidAccessibilityWindow) -> Bool {
        !node.children.isEmpty && !node.flags.contains(.clickable) && window.bounds.overlap(node.bounds) >= 0.98
    }

    mutating func isFocusable(_ node: AndroidAccessibilityNode) -> Bool {
        node.isVisible && (isActionable(node) || (isListItem(node) && isSpeaking(node)))
    }

    mutating func shouldFocus(_ node: AndroidAccessibilityNode, in window: AndroidAccessibilityWindow) -> Bool {
        if let known = focused[node.id] { return known }
        let result = computeShouldFocus(node, in: window)
        focused[node.id] = result
        return result
    }

    private mutating func computeShouldFocus(
        _ node: AndroidAccessibilityNode, in window: AndroidAccessibilityWindow
    ) -> Bool {
        guard node.isVisible, !isWindowContainer(node, in: window) else { return false }
        if isFocusable(node) {
            return tree.children(of: node).contains(where: \.isVisible) ? isSpeaking(node) : true
        }
        guard hasText(node) else { return false }
        for ancestor in tree.ancestors(of: node.id)
        where ancestor.isVisible && !isWindowContainer(ancestor, in: window) && isFocusable(ancestor) {
            return false
        }
        return true
    }

    // MARK: What an element says

    /// The words of a focused node and of its descendants it speaks for.
    mutating func merged(
        _ node: AndroidAccessibilityNode, in window: AndroidAccessibilityWindow, root: Bool, into parts: inout [String]
    ) {
        guard parts.count < Self.maximumParts else { return }
        if let description = Self.words(node.contentDescription) {
            parts.append(description)
            if !root, !node.isCheckable, let state = Self.words(node.stateDescription) { parts.append(state) }
            return
        }
        if !node.isEditable, let text = Self.words(node.text) { parts.append(text) }
        if !root, !node.isCheckable, let state = Self.words(node.stateDescription) { parts.append(state) }
        for child in tree.children(of: node) where child.isVisible && !shouldFocus(child, in: window) {
            merged(child, in: window, root: false, into: &parts)
        }
    }

    /// The one switch or check box among the descendants a node speaks for.
    mutating func mergedCheckable(
        _ node: AndroidAccessibilityNode, in window: AndroidAccessibilityWindow
    ) -> AndroidAccessibilityNode? {
        var found: [AndroidAccessibilityNode] = []
        var pending = tree.children(of: node)
        var seen: Set<Int> = [node.id]
        while let child = pending.popLast(), found.count < 2 {
            guard seen.insert(child.id).inserted, child.isVisible, !shouldFocus(child, in: window) else { continue }
            if child.isCheckable { found.append(child) }
            pending.append(contentsOf: tree.children(of: child))
        }
        return found.count == 1 ? found[0] : nil
    }

    static func isSearch(_ node: AndroidAccessibilityNode) -> Bool {
        let names = [node.className, node.viewId].compactMap { $0?.lowercased() }
        return names.contains { $0.contains("search") }
    }

    /// The status bar: a system window along the top of the screen, low.
    func isStatusBar(_ window: AndroidAccessibilityWindow) -> Bool {
        window.kind == .system && window.bounds.top <= 0 && screenBottom > 0
            && window.bounds.height * 6 <= screenBottom
    }

    mutating func describe(
        _ node: AndroidAccessibilityNode, in window: AndroidAccessibilityWindow
    ) -> AndroidAccessibilityElement? {
        let frame = window.bounds.isEmpty ? node.bounds : node.bounds.intersection(window.bounds)
        guard !frame.isEmpty else { return nil }
        var parts: [String] = []
        if let label = node.labeledBy.flatMap({ tree[$0] }), label.id != node.id {
            merged(label, in: window, root: false, into: &parts)
        }
        var traits: AndroidAccessibilityElement.Traits = []
        var value: AndroidAccessibilityElement.Value?
        if node.isEditable {
            parts.append(contentsOf: [node.contentDescription, node.hint].compactMap(Self.words))
            if !node.flags.contains(.showingHint), let text = Self.words(node.text) { value = .text(text) }
            traits.insert(.textEntry)
            if Self.isSearch(node) { traits.insert(.searchField) }
        } else {
            merged(node, in: window, root: true, into: &parts)
        }

        let checkable = node.isCheckable ? node : mergedCheckable(node, in: window)
        if let checkable {
            traits.formUnion([.button, .toggle])
            if checkable.flags.contains(.partiallyChecked) {
                value = Self.words(checkable.stateDescription).map { .text($0) } ?? .toggle(false)
            } else {
                value = .toggle(checkable.flags.contains(.checked))
            }
        } else if let range = node.range {
            value = Self.words(node.stateDescription).map { .text($0) } ?? .fraction(range.fraction)
            if tree.adjustment(of: node.id, increment: true) != nil
                || tree.adjustment(of: node.id, increment: false) != nil {
                traits.insert(.adjustable)
            }
        } else if !node.isEditable, let state = Self.words(node.stateDescription) {
            value = .text(state)
        }
        let clicks = node.flags.contains(.clickable) || node.actions.contains(.click)
        if clicks, !node.isEditable, checkable == nil { traits.insert(.button) }
        if node.flags.contains(.heading) { traits.insert(.header) }
        if !node.isEnabled { traits.insert(.notEnabled) }
        if checkable == nil, node.flags.contains(.selected) { traits.insert(.selected) }
        if node.className?.hasSuffix("ImageView") == true, !traits.contains(.button) { traits.insert(.image) }
        if !isActionable(node), !node.isEditable, traits.isDisjoint(with: [.header, .image, .adjustable, .toggle]) {
            traits.insert(.staticText)
        }
        // Android's role, where no trait says one.
        let roles: AndroidAccessibilityElement.Traits = [.button, .toggle, .adjustable, .textEntry, .header, .image]
        if traits.isDisjoint(with: roles), let role = Self.words(node.roleDescription) { parts.append(role) }

        var actions: [AndroidAccessibilityElement.Action] = node.customActions.map { .custom(id: $0.id, label: $0.label) }
        if node.actions.contains(.longClick) { actions.append(.longPress(label: Self.words(node.longClickLabel))) }
        if node.actions.contains(.expand) { actions.append(.expand) }
        if node.actions.contains(.collapse) { actions.append(.collapse) }
        if node.actions.contains(.dismiss) { actions.append(.dismiss) }
        if isStatusBar(window) { actions.append(contentsOf: [.notifications, .quickSettings]) }

        var label: [String] = []
        for part in parts where label.last != part { label.append(part) }
        return AndroidAccessibilityElement(
            key: .node(node.id), node: node.id, window: window.id, frame: frame,
            label: label.joined(separator: ", "), value: value,
            hints: [node.clickLabel, node.tooltip].compactMap(Self.words),
            error: node.flags.contains(.invalid) || node.error != nil ? Self.words(node.error) : nil,
            traits: traits, actions: actions)
    }
}
