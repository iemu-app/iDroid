// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Screen edges, with UIKit's `UIRectEdge` raw values so the application
/// converts one into the other with `init(rawValue:)`.
public struct ScreenEdges: OptionSet, Hashable, Sendable {
    public let rawValue: UInt

    public init(rawValue: UInt) { self.rawValue = rawValue }

    public static let top = ScreenEdges(rawValue: 1 << 0)
    public static let left = ScreenEdges(rawValue: 1 << 1)
    public static let bottom = ScreenEdges(rawValue: 1 << 2)
    public static let right = ScreenEdges(rawValue: 1 << 3)
    public static let all: ScreenEdges = [.top, .left, .bottom, .right]
}

/// The screen edges whose system gestures a running guest defers.
///
/// On a deferred edge the system gives the first swipe to the application and
/// shows its indicator; a second swipe while the indicator shows reaches the
/// system. A normal run in a scene that fills the screen defers all four
/// edges, on an iPhone and an iPad alike, so a stray swipe from an edge
/// reaches Android (its notification shade, its navigation gestures) or shows
/// the system's indicator instead of leaving Andarium or opening Control
/// Center. The guest's display covers the screen in such a run, and Android
/// keeps its content clear of the home indicator (`GuestDisplayCutout`). The
/// bottom edge holds only while the home indicator is visible, which the
/// session's view leaves so. An edge `released` is not deferred, so a swipe
/// from it reaches the system: for a moment after a swipe from it
/// (`EdgeSwipeTracker`), and the bottom edge while the launcher's cards show,
/// as a swipe up in iOS's app switcher leaves it. Outside a
/// normal run, and in a window that does not fill the screen, the session
/// takes no part and the screen keeps its own preference.
public struct SessionGestureDeferral: Equatable, Sendable {
    /// The edges to defer, or nil where the session does not decide.
    public let deferredEdges: ScreenEdges?

    public init(phase: Phase, sceneSize: CGSize, screenSize: CGSize, released: ScreenEdges = []) {
        let fullScreen = abs(sceneSize.width - screenSize.width) < 0.5
            && abs(sceneSize.height - screenSize.height) < 0.5
        guard case .running(.normal) = phase, fullScreen else {
            deferredEdges = nil
            return
        }
        deferredEdges = ScreenEdges.all.subtracting(released)
    }
}

/// The swipes from the bottom edge, which give that edge to the system for a
/// moment once they end: the first swipe is Android's and the next one the
/// system's, whatever the first one did. The system arms its second swipe
/// only after a first one it saw through, not after one the person took back
/// or one Android's navigation turned into its recents.
///
/// A swipe begins within `band` of the bottom of the window and moves at
/// least `travel` up from where it began; a touch that does neither (a tap on
/// Android's navigation bar or on the dock) releases nothing.
public struct EdgeSwipeTracker: Sendable {
    /// How far from the bottom of the window, in points, a swipe begins.
    public static let band: Double = 24
    /// How far up, in points, it moves to be a swipe.
    public static let travel: Double = 12
    /// How long the system keeps the edge after a swipe ends.
    public static let release: Duration = .seconds(2)

    private struct Swipe {
        let startY: Double
        var swiped = false
    }

    private var swipes: [Int: Swipe] = [:]

    public init() {}

    /// A touch `id` began at `y` in a window `height` tall, y downwards.
    public mutating func began(_ id: Int, y: Double, height: Double) {
        guard y >= height - Self.band else { return }
        swipes[id] = Swipe(startY: y)
    }

    /// The touch moved to `y`.
    public mutating func moved(_ id: Int, y: Double) {
        guard var swipe = swipes[id], swipe.startY - y >= Self.travel else { return }
        swipe.swiped = true
        swipes[id] = swipe
    }

    /// The touch ended or was cancelled: the edges its swipe releases.
    public mutating func ended(_ id: Int) -> ScreenEdges {
        guard let swipe = swipes.removeValue(forKey: id) else { return [] }
        return swipe.swiped ? .bottom : []
    }
}
