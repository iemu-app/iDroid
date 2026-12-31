// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The gesture bar of Android's gesture navigation, recognised by the host
/// for a touch that starts in the bottom gesture inset, as iOS's home
/// indicator: up goes Home, up and a pause opens the cards, sideways
/// switches to the previous or next task; on a large screen with Home's dock
/// (`LauncherGestureTrack.dockStage`) a short swipe up brings the dock out
/// over the app first. While the finger moves, what shows is one function of
/// its position (`track`); the release is read from where the finger's throw
/// would end (`LauncherProjection`), a pause, and a quick flick up.
/// Points are the view's, y growing down; times are seconds.
public struct LauncherGesture: Sendable {
    public struct Thresholds: Sendable {
        /// How far the finger moves before the gesture takes a direction.
        public var slop = 10.0
        /// A throw up at least this fast (points a second) whose projection
        /// takes the app at least `homeCard` toward its card goes Home.
        public var homeVelocity = 700.0
        public var homeCard = 0.5
        /// A release on a large screen whose projection takes the app this
        /// far past its card goes Home without a throw.
        public var homeLine = 1.6
        /// On a phone, a release whose projection ends this far up goes Home.
        public var homeDistance = 120.0
        /// Below this card progress the cards have barely begun: a release
        /// there does not open them (on a large screen the dock stays out).
        public var cardsBegun = 0.2
        /// A release moving down at least this fast puts the app back.
        public var returnVelocity = 300.0
        /// How far into the app's shrinking the finger must be for a pause
        /// to open the cards, how slowly it moves to pause, and for how long.
        public var holdDistance = 80.0
        public var holdSpeed = 150.0
        public var holdTime = 0.12
        /// A pause ends when the finger moves on faster than this.
        public var resumeSpeed = 450.0
        /// A sideways release whose projection ends at least this share of
        /// the screen's width away, and at least `switchDistance`, switches
        /// tasks.
        public var switchShare = 0.3
        public var switchDistance = 72.0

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
        /// The app stays, and Home's dock stays out over it.
        case dock
        case switchTask(LauncherSwitch)
        /// Back to what was shown.
        case cancel
    }

    /// The finger as it went up: how far up, how far across (both counting
    /// where a caught animation had taken the app) and its velocity.
    public struct Release: Equatable, Sendable {
        public var distance: Double
        public var sideways: Double
        public var velocity: CGPoint
    }

    public let thresholds: Thresholds
    /// What the swipe shows; set it before a gesture begins.
    public var track: LauncherGestureTrack
    public private(set) var phase = Phase.idle
    /// Whether the finger has paused far enough up to open the cards.
    public private(set) var holding = false
    /// The last gesture's release, kept after it ends; nil for one cancelled.
    public private(set) var release: Release?
    private var start = CGPoint.zero
    /// Where a caught animation had taken the app: sideways, and up.
    private var caught = CGPoint.zero
    private var samples: [(point: CGPoint, time: Double)] = []
    private static let velocityWindow = 0.1

    public init(thresholds: Thresholds = Thresholds(), track: LauncherGestureTrack = LauncherGestureTrack()) {
        self.thresholds = thresholds
        self.track = track
    }

    /// Whether the touch is Android's still: it has moved too little to be a
    /// swipe. Android's own gesture navigation leaves a touch to the
    /// application under it as long, and then takes it away.
    public var leavesTouchToAndroid: Bool { phase == .pending }

    /// How far the finger has moved since it went down.
    public var translation: CGPoint {
        guard let last = samples.last else { return .zero }
        return CGPoint(x: last.point.x - start.x, y: last.point.y - start.y)
    }

    /// How far up the app has been taken, in points, counting where a
    /// caught animation had taken it; 0 until the gesture goes up.
    public var distance: Double {
        phase == .vertical ? Double(caught.y) - Double(translation.y) : 0
    }

    /// How far across the app has been taken, likewise.
    public var sideways: Double {
        phase == .idle || phase == .pending ? 0 : Double(caught.x) + Double(translation.x)
    }

    /// How far out the dock is now, 0 to 1.
    public var dock: Double { track.dock(at: distance) }

    /// How far the app has gone toward its card now (`LauncherGestureTrack`).
    public var card: Double { track.card(at: distance) }

    /// A finger down in the bar. `caught` is where an animation it stopped
    /// had taken the app (`LauncherGestureTrack.caught`): the swipe goes on
    /// from there, up at once.
    public mutating func begin(at point: CGPoint, time: Double, caught: CGPoint? = nil) {
        phase = caught == nil ? .pending : .vertical
        holding = false
        release = nil
        start = point
        self.caught = caught ?? .zero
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
        let shrunk = distance - track.cardStart
        if holding {
            if (recent ?? 0) > thresholds.resumeSpeed || shrunk < thresholds.holdDistance { holding = false }
        } else if shrunk >= thresholds.holdDistance, let recent, recent < thresholds.holdSpeed {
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
        let velocity = self.velocity(at: time)
        let released = Release(distance: distance, sideways: sideways, velocity: velocity)
        release = released
        let outcome = Self.outcome(phase: phase, release: released, holding: holding, track: track,
                                   thresholds: thresholds)
        phase = .idle
        holding = false
        samples = []
        return outcome
    }

    /// The gesture ends with no release: the touch was taken away.
    public mutating func cancel() {
        phase = .idle
        holding = false
        release = nil
        samples = []
    }

    /// What a release does. Sideways: the previous or next task where the
    /// throw ends far enough across. Up: pulled back down, the app returns
    /// (the dock staying out where the throw leaves it out); a quick flick
    /// up goes Home; a pause once the app has shrunk enough opens the
    /// cards; otherwise where the throw ends decides, on a large screen
    /// Home far up, the cards once they had begun, the dock where it would
    /// be at least half out, and on a phone Home far enough up.
    public static func outcome(
        phase: Phase, release: Release, holding: Bool, track: LauncherGestureTrack, thresholds: Thresholds
    ) -> Outcome {
        switch phase {
        case .idle, .pending:
            return .cancel
        case .horizontal:
            let across = release.sideways + LauncherProjection.distance(of: Double(release.velocity.x))
            let needed = max(thresholds.switchDistance, Double(track.size.width) * thresholds.switchShare)
            guard abs(across) >= needed, across * release.sideways > 0 else { return .cancel }
            return .switchTask(across > 0 ? .previous : .next)
        case .vertical:
            let up = -Double(release.velocity.y)
            let projected = release.distance + LauncherProjection.distance(of: up)
            let card = track.card(at: release.distance)
            if up <= -thresholds.returnVelocity { return track.dock(at: projected) >= 0.5 ? .dock : .cancel }
            if up >= thresholds.homeVelocity, track.card(at: projected) >= thresholds.homeCard { return .home }
            if holding, card >= thresholds.cardsBegun { return .overview }
            guard track.dockStage else { return projected >= thresholds.homeDistance ? .home : .cancel }
            if track.card(at: projected) >= thresholds.homeLine { return .home }
            if card >= thresholds.cardsBegun, track.card(at: projected) >= thresholds.cardsBegun { return .overview }
            return track.dock(at: projected) >= 0.5 ? .dock : .cancel
        }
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
    public func velocity(at time: Double) -> CGPoint {
        guard let last = samples.last,
              let first = samples.first(where: { time - $0.time <= Self.velocityWindow }),
              last.time > first.time
        else { return .zero }
        let span = last.time - first.time
        return CGPoint(x: (last.point.x - first.point.x) / span, y: (last.point.y - first.point.y) / span)
    }
}
