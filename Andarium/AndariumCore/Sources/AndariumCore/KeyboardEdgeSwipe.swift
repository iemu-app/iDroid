// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Tells a swipe from the bottom edge from typing, where the device's
/// keyboard lies over the edge and has every touch: a touch that begins in
/// the keyboard's foot, which has no keys, and soon moves is a swipe. One
/// that rests first is the keyboard's (its globe key's menu, its space bar's
/// trackpad), and so is one beside another finger.
///
/// Points are the window's, y downwards; times are seconds.
public struct KeyboardEdgeSwipe: Sendable {
    /// How far a touch moves to be a swipe, in points: as far as
    /// `LauncherGesture` moves before it takes a direction.
    public static let travel = 10.0
    /// How soon it does, in seconds.
    public static let soon = 0.35
    /// The foot of a screen with no home indicator, whose keyboard has keys
    /// down to the edge: where a finger that comes from outside lands.
    public static let leastFoot = 8.0

    /// Where and when a touch began.
    public struct Start: Equatable, Sendable {
        public let point: CGPoint
        public let time: Double
    }

    private var touch: (id: Int, start: Start)?

    public init() {}

    /// Whether a touch at `y` in a window `height` tall, whose safe area ends
    /// `inset` above its bottom, is in the keyboard's foot.
    public static func inFoot(y: Double, height: Double, inset: Double) -> Bool {
        y >= height - max(leastFoot, inset)
    }

    /// The touch `id` began in the foot; `alone` where no other finger is down.
    public mutating func began(_ id: Int, at point: CGPoint, time: Double, alone: Bool) {
        touch = alone ? (id, Start(point: point, time: time)) : nil
    }

    /// The touch `id` moved: where it began, once, as it becomes a swipe.
    public mutating func moved(_ id: Int, to point: CGPoint, time: Double) -> Start? {
        guard let touch, touch.id == id else { return nil }
        guard time - touch.start.time <= Self.soon else {
            self.touch = nil
            return nil
        }
        let start = touch.start.point
        guard max(abs(point.x - start.x), abs(point.y - start.y)) >= Self.travel else { return nil }
        self.touch = nil
        return touch.start
    }

    /// The touch `id` ended, or was taken away.
    public mutating func ended(_ id: Int) {
        if touch?.id == id { touch = nil }
    }
}
