// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The gesture bar of Android's gesture navigation, recognised by the host
/// for a touch that starts in the bottom gesture inset: up goes Home, up and
/// a pause opens the cards, sideways switches to the previous or next task.
/// Points are the view's, y growing down; times are seconds.
public struct LauncherGesture: Sendable {
    public struct Thresholds: Sendable {
        /// How far the finger moves before the gesture takes a direction.
        public var slop = 10.0
        /// How far up, or how fast (points a second), a release goes Home.
        public var homeDistance = 120.0
        public var homeVelocity = 700.0
        /// How far up the finger must be for a pause to open the cards, how
        /// slowly it moves to pause, and for how long.
        public var holdDistance = 80.0
        public var holdSpeed = 150.0
        public var holdTime = 0.12
        /// A pause ends when the finger moves on faster than this.
        public var resumeSpeed = 450.0
        /// How far, or how fast, a sideways release switches tasks.
        public var switchDistance = 72.0
        public var switchVelocity = 600.0

        public init() {}
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Down, not yet past the slop.
        case pending
        case vertical
        case horizontal
    }

    public enum Outcome: Equatable, Sendable {
        case home
        case overview
        case switchTask(LauncherSwitch)
        /// Back to what was shown.
        case cancel
    }

    public let thresholds: Thresholds
    public private(set) var phase = Phase.idle
    /// Whether the finger has paused far enough up to open the cards.
    public private(set) var holding = false
    private var start = CGPoint.zero
    private var samples: [(point: CGPoint, time: Double)] = []
    private static let velocityWindow = 0.1

    public init(thresholds: Thresholds = Thresholds()) {
        self.thresholds = thresholds
    }

    /// How far the finger has moved since it went down.
    public var translation: CGPoint {
        guard let last = samples.last else { return .zero }
        return CGPoint(x: last.point.x - start.x, y: last.point.y - start.y)
    }

    /// How far up the frame has been taken, 0 at the start to 1 at the
    /// distance that goes Home, for drawing the frame shrinking.
    public var progress: Double {
        guard phase == .vertical else { return 0 }
        return min(max(-translation.y / thresholds.homeDistance, 0), 1.5)
    }

    public mutating func begin(at point: CGPoint, time: Double) {
        phase = .pending
        holding = false
        start = point
        samples = [(point, time)]
    }

    public mutating func move(to point: CGPoint, time: Double) {
        guard phase != .idle else { return }
        samples.append((point, time))
        samples.removeAll { time - $0.time > max(Self.velocityWindow, thresholds.holdTime) * 2 }
        let moved = translation
        if phase == .pending, max(abs(moved.x), abs(moved.y)) >= thresholds.slop {
            phase = abs(moved.x) > abs(moved.y) ? .horizontal : .vertical
        }
        guard phase == .vertical else { return }
        let recent = speed(over: thresholds.holdTime, at: time)
        if holding {
            if (recent ?? 0) > thresholds.resumeSpeed || -moved.y < thresholds.holdDistance { holding = false }
        } else if -moved.y >= thresholds.holdDistance, let recent, recent < thresholds.holdSpeed {
            holding = true
        }
    }

    /// Time passing with the finger still, which UIKit reports no move for:
    /// a pause is seen without one.
    public mutating func tick(at time: Double) {
        guard phase != .idle, let last = samples.last, time > last.time else { return }
        move(to: last.point, time: time)
    }

    /// The gesture's result; the recogniser is idle again.
    public mutating func end(at point: CGPoint, time: Double) -> Outcome {
        guard phase != .idle else { return .cancel }
        move(to: point, time: time)
        defer {
            phase = .idle
            holding = false
            samples = []
        }
        let moved = translation
        let velocity = self.velocity(at: time)
        switch phase {
        case .idle, .pending:
            return .cancel
        case .horizontal:
            let fast = abs(velocity.x) >= thresholds.switchVelocity && velocity.x * moved.x > 0
            guard abs(moved.x) >= thresholds.switchDistance || fast else { return .cancel }
            return .switchTask(moved.x > 0 ? .previous : .next)
        case .vertical:
            // A flick up goes Home even from a pause, a flick down goes back
            // to the frame, and a pause that held opens the cards.
            if -velocity.y >= thresholds.homeVelocity { return .home }
            if velocity.y >= thresholds.homeVelocity / 2 { return .cancel }
            if holding { return .overview }
            return -moved.y >= thresholds.homeDistance ? .home : .cancel
        }
    }

    public mutating func cancel() {
        phase = .idle
        holding = false
        samples = []
    }

    /// The finger's speed over the last `window` seconds; nil until the
    /// samples cover that long.
    private func speed(over window: Double, at time: Double) -> Double? {
        guard let last = samples.last, let first = samples.last(where: { time - $0.time >= window }) else {
            return nil
        }
        let span = last.time - first.time
        guard span > 0 else { return nil }
        return hypot(last.point.x - first.point.x, last.point.y - first.point.y) / span
    }

    /// The finger's velocity over the last tenth of a second, points a second.
    private func velocity(at time: Double) -> CGPoint {
        guard let last = samples.last,
              let first = samples.first(where: { time - $0.time <= Self.velocityWindow }),
              last.time > first.time
        else { return .zero }
        let span = last.time - first.time
        return CGPoint(x: (last.point.x - first.point.x) / span, y: (last.point.y - first.point.y) / span)
    }
}
