// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// A normal run in a scene that fills the screen defers the system's gestures
/// on every edge, on an iPhone and an iPad alike, so a stray swipe from an
/// edge reaches Android (its notification shade, its navigation gestures) or
/// shows the system's indicator instead of leaving the application or opening
/// Control Center. The guest's display covers the screen in such a run, and
/// Android keeps its content clear of the home indicator
/// (`GuestDisplayCutout`). An edge `released` is not deferred, so a swipe from
/// it reaches the system: for a moment after a swipe from it
/// (`EdgeSwipeTracker`), and the bottom edge while the launcher's cards show,
/// as a swipe up in iOS's app switcher leaves it. Outside a normal run, and in
/// a window that does not fill the screen, the session takes no part and the
/// screen keeps its own preference.
extension SessionGestureDeferral {
    public init(phase: Phase, sceneSize: CGSize, screenSize: CGSize, released: ScreenEdges = []) {
        self.init(
            isActive: phase == .running(.normal), sceneSize: sceneSize, screenSize: screenSize, released: released)
    }

    /// Whether a run that `phase` leads to defers the bottom edge's system
    /// gesture in a scene of `sceneSize` on a screen of `screenSize`. Home, the
    /// boot of a start and a failed run say it for the normal run; a run says
    /// it for itself. The same answer from Home to the run, so the guest's
    /// display is not resized when the run begins.
    public static func defersBottomEdge(phase: Phase, sceneSize: CGSize, screenSize: CGSize) -> Bool {
        let run = SessionGestureDeferral(phase: .running(.normal), sceneSize: sceneSize, screenSize: screenSize)
        return run.deferredEdges?.contains(.bottom) ?? false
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
