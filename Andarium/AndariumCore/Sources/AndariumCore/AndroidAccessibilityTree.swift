// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Android's accessibility tree as the guest last described it: its windows
/// and their nodes, from a full tree and the changes after it.
public struct AndroidAccessibilityTree: Equatable, Sendable {
    public private(set) var windows: [AndroidAccessibilityWindow] = []
    public private(set) var nodes: [Int: AndroidAccessibilityNode] = [:]
    /// The sequence number of the last update taken; nil before a full tree.
    public private(set) var sequence: Int?

    public init() {}

    public enum Outcome: Equatable, Sendable {
        case applied
        /// The update does not follow the tree held (none yet, or one was
        /// missed): the guest is to send a full one (`a11y.refresh`).
        case needsFullTree
    }

    /// Takes an update: a full tree replaces everything; changes apply only
    /// to the tree they follow.
    public mutating func apply(_ update: AndroidAccessibilityUpdate) -> Outcome {
        if update.full {
            nodes = Dictionary(update.nodes.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
            windows = update.windows
            sequence = update.sequence
            return .applied
        }
        guard let sequence, update.sequence == sequence + 1 else { return .needsFullTree }
        for id in update.removed { nodes[id] = nil }
        for node in update.nodes { nodes[node.id] = node }
        windows = update.windows
        self.sequence = update.sequence
        return .applied
    }

    /// Forgets everything, as when the guest goes away.
    public mutating func reset() {
        self = AndroidAccessibilityTree()
    }

    public subscript(id: Int) -> AndroidAccessibilityNode? { nodes[id] }

    /// The node's ancestors, nearest first, as far as the tree holds them.
    public func ancestors(of id: Int) -> [AndroidAccessibilityNode] {
        var result: [AndroidAccessibilityNode] = []
        var seen: Set<Int> = [id]
        var current = nodes[id]?.parent
        while let parent = current, seen.insert(parent).inserted, let node = nodes[parent] {
            result.append(node)
            current = node.parent
        }
        return result
    }

    /// The window whose tree holds the node.
    public func window(of id: Int) -> AndroidAccessibilityWindow? {
        let root = ancestors(of: id).last?.id ?? id
        return windows.first { $0.root == root }
    }

    /// The node's children the tree holds, in order.
    public func children(of node: AndroidAccessibilityNode) -> [AndroidAccessibilityNode] {
        node.children.compactMap { nodes[$0] }
    }
}
