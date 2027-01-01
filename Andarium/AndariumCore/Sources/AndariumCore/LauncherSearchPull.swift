// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A finger that pulls Home down for its search, as on iOS 27, where these
/// were measured: how far everything has come, and from where on the search
/// opens once the finger lifts. Lengths are in points.
public struct LauncherSearchPull: Equatable, Sendable {
    /// Far enough for the search to open: the button becomes its field.
    public static let travel = 135.0
    /// A finger on its way back takes that back a little higher up.
    public static let back = 105.0

    /// How far down the finger has pulled; 0 without one.
    public private(set) var distance = 0.0
    /// Whether the search opens if the finger lifts now.
    public private(set) var ready = false

    public init() {}

    /// The finger is this far below where it set out.
    public mutating func move(to distance: Double) {
        self.distance = max(distance, 0)
        ready = self.distance >= (ready ? Self.back : Self.travel)
    }

    /// Whether the search opens as the finger lifts, whose speed would take
    /// it to `projected`: a short flick does, too.
    public func opens(projected: Double) -> Bool {
        distance > 0 && (ready || projected >= Self.travel * 2)
    }

    /// How far on the way to the search the pull is, 0 to 1.
    public var progress: Double { min(1, distance / Self.travel) }

    /// How far out of focus Home is, 0 to 1: most of it early on.
    public var blur: Double { progress == 0 ? 0 : pow(progress, 0.7) }

    /// How far down Home and its search button come, ever less of the way,
    /// and the suggestions, which come along further.
    public var home: Double { 53 * (1 - 1 / (1 + distance * 0.0124)) }
    public var suggestions: Double { 110 * (1 - 1 / (1 + distance * 0.0045)) }
}

/// A dragged item held at a side of Home, as on iOS 27: within 30 points of
/// it for a second, it turns the page, and the page after takes a second more.
public enum LauncherPageTurn {
    public static let margin = 30.0
    public static let delay = 1.0
    /// How far the page beside looks in meanwhile.
    public static let peek = 40.0

    /// The side a finger at `x` holds at, -1 left and 1 right, or 0.
    public static func side(_ x: Double, from left: Double, to right: Double) -> Int {
        x < left + margin ? -1 : x > right - margin ? 1 : 0
    }
}
