// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// What a swipe up from the gesture bar shows, as one function of how far
/// the finger has gone up from where it went down (points, the view's): on
/// a large screen with Home's dock (`dockStage`) the dock comes out over the
/// app first, over `dockTravel`, and then the app shrinks toward its
/// multitasking card over `cardTravel`; on a phone the app shrinks from the
/// first point. The views only draw what it says.
public struct LauncherGestureTrack: Equatable, Sendable {
    /// The finger's travel that brings the dock all the way out.
    public static let dockTravel = 96.0
    /// The travel from the full app to its card, as a share of the screen's
    /// height, and the least it is.
    public static let cardTravelShare = 0.3
    public static let leastCardTravel = 160.0
    /// The app's scale at its card (card progress 1), and the least it
    /// shrinks to, rubber-banded, beyond.
    public static let cardScale = 0.56
    public static let leastScale = 0.3
    /// How much of the finger's sideways travel the shrinking app follows.
    public static let sidewaysFollow = 0.6

    /// Whether the dock comes out before the app shrinks.
    public var dockStage: Bool
    /// The screen's size in points.
    public var size: CGSize

    public init(dockStage: Bool = false, size: CGSize = CGSize(width: 393, height: 852)) {
        self.dockStage = dockStage
        self.size = size
    }

    /// Where the app begins to shrink: once the dock is all the way out.
    public var cardStart: Double { dockStage ? Self.dockTravel : 0 }
    public var cardTravel: Double { max(Self.leastCardTravel, Double(size.height) * Self.cardTravelShare) }

    /// How far the dock is out at `distance`, 0 to 1.
    public func dock(at distance: Double) -> Double {
        dockStage ? min(max(distance / Self.dockTravel, 0), 1) : 0
    }

    /// How far the app has gone toward its card at `distance`: 0 the full
    /// app, 1 the card, more beyond.
    public func card(at distance: Double) -> Double {
        max(0, distance - cardStart) / cardTravel
    }

    /// The distance at which the card has `progress`.
    public func distance(atCard progress: Double) -> Double {
        cardStart + max(0, progress) * cardTravel
    }

    /// The app's scale at card progress `progress`: from 1 down to
    /// `cardScale` at 1 in proportion, then toward `leastScale` ever more
    /// slowly, with no kink at 1.
    public func scale(atCard progress: Double) -> Double {
        let progress = max(0, progress)
        guard progress > 1 else { return 1 - (1 - Self.cardScale) * progress }
        let room = Self.cardScale - Self.leastScale
        let rate = (1 - Self.cardScale) / room
        return Self.cardScale - room * (1 - 1 / (1 + rate * (progress - 1)))
    }

    /// The card progress at which the app has scale `scale`, for a drag
    /// that catches a card on its way.
    public func card(atScale scale: Double) -> Double {
        if scale >= 1 { return 0 }
        if scale >= Self.cardScale { return (1 - scale) / (1 - Self.cardScale) }
        let room = Self.cardScale - Self.leastScale
        let rate = (1 - Self.cardScale) / room
        let left = 1 - (Self.cardScale - max(scale, Self.leastScale + room * 1e-3)) / room
        return 1 + (1 / left - 1) / rate
    }

    /// The app's frame in `bounds` with the finger `distance` up and
    /// `sideways` across: scaled by its card progress, its foot following
    /// the finger up once it shrinks, its middle a share of the finger's
    /// way across.
    public func frame(distance: Double, sideways: Double, in bounds: CGRect) -> CGRect {
        let scale = scale(atCard: card(at: distance))
        let width = Double(bounds.width) * scale
        let height = Double(bounds.height) * scale
        let foot = Double(bounds.maxY) - max(0, distance - cardStart)
        let middle = Double(bounds.midX) + sideways * Self.sidewaysFollow
        return CGRect(x: middle - width / 2, y: foot - height, width: width, height: height)
    }

    /// The distance and the sideways travel at which the app has `frame`
    /// (one `frame(distance:sideways:in:)` made, say, caught on its way
    /// back), for a drag that takes it from there. The dock is out
    /// (`dockShown`) or not where the app is full size.
    public func caught(_ frame: CGRect, in bounds: CGRect, dockShown: Bool) -> CGPoint {
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        let progress = card(atScale: Double(frame.height / bounds.height))
        let distance = progress > 0 ? distance(atCard: progress) : (dockShown ? cardStart : 0)
        let sideways = Double(frame.midX - bounds.midX) / Self.sidewaysFollow
        return CGPoint(x: sideways, y: distance)
    }
}

/// How a release is read: where the finger's throw would carry it,
/// decelerating as a scroll view's content does (`UIScrollView`'s normal
/// deceleration), which is how iOS decides where a fluid gesture ends.
public enum LauncherProjection {
    /// `UIScrollView.DecelerationRate.normal`.
    public static let decelerationRate = 0.998

    /// How far a throw at `velocity` (points a second) travels before it
    /// stops.
    public static func distance(of velocity: Double, rate: Double = decelerationRate) -> Double {
        velocity / 1000 * rate / (1 - rate)
    }
}

/// A spring of the launcher's motion, as iOS describes one: `response` is
/// the period of the undamped spring in seconds, `dampingRatio` 1 for no
/// bounce. The views drive UIKit's springs from it (mass 1).
public struct LauncherSpring: Equatable, Sendable {
    public var response: Double
    public var dampingRatio: Double

    public init(response: Double, dampingRatio: Double) {
        self.response = response
        self.dampingRatio = dampingRatio
    }

    public var stiffness: Double { pow(2 * .pi / response, 2) }
    public var damping: Double { 4 * .pi * dampingRatio / response }
    /// About how long it takes to come within a thousandth of its end.
    public var settlingTime: Double { log(1000) / (max(dampingRatio, 0.1) * 2 * .pi / response) }

    /// The app back to full size, and the dock out or away.
    public static let settle = LauncherSpring(response: 0.4, dampingRatio: 0.86)
    /// The app into its card as the cards open.
    public static let cards = LauncherSpring(response: 0.38, dampingRatio: 0.9)
    /// The app onto its icon, or away to the screen's middle, going Home.
    public static let home = LauncherSpring(response: 0.46, dampingRatio: 0.92)
    /// An app opening out of its icon, or out of the screen's middle, as
    /// iOS's does.
    public static let open = LauncherSpring(response: 0.3, dampingRatio: 0.9)
    /// The previous or next app taking the screen.
    public static let switchTask = LauncherSpring(response: 0.34, dampingRatio: 0.96)

    /// How far along its way the spring is `time` seconds after it starts,
    /// 0 at its start and 1 at its end, from `velocity` (UIKit's relative
    /// one): where UIKit's spring of the same parameters (mass 1) is then.
    public func progress(at time: Double, velocity: Double) -> Double {
        guard time > 0 else { return 0 }
        let natural = 2 * .pi / response
        let ratio = max(dampingRatio, 0.01)
        let away: Double
        if ratio < 1 {
            let damped = natural * (1 - ratio * ratio).squareRoot()
            let sine = (velocity - ratio * natural) / damped
            away = exp(-ratio * natural * time) * (sine * sin(damped * time) - cos(damped * time))
        } else if ratio == 1 {
            away = exp(-natural * time) * ((velocity - natural) * time - 1)
        } else {
            let root = (ratio * ratio - 1).squareRoot()
            let slow = -natural * (ratio - root)
            let fast = -natural * (ratio + root)
            let share = (velocity + fast) / (slow - fast)
            away = share * exp(slow * time) - (1 + share) * exp(fast * time)
        }
        return 1 + away
    }

    /// How long the spring takes from `velocity` to come within a thousandth
    /// of its end and stay there, at most `longest` seconds.
    public func duration(velocity: Double, longest: Double = 3) -> Double {
        let step = 1.0 / 480
        var last = 0.0
        var time = step
        while time <= longest {
            if abs(1 - progress(at: time, velocity: velocity)) > 0.001 { last = time }
            time += step
        }
        return min(longest, last + step)
    }

    /// How long the spring takes from rest to come `share` of its way for the
    /// first time, at most `longest` seconds.
    public func time(reaching share: Double, longest: Double = 3) -> Double {
        let step = 1.0 / 480
        var time = step
        while time < longest, progress(at: time, velocity: 0) < share { time += step }
        return time
    }

    /// The most a release's velocity gives a spring, in UIKit's terms.
    public static let largestRelativeVelocity = 12.0

    /// A spring's initial velocity as UIKit takes it: the finger's velocity
    /// as a share of the way from `from` to `to` each second, bounded; 0 for
    /// no way to go.
    public static func relativeVelocity(_ velocity: Double, from: Double, to: Double) -> Double {
        let span = to - from
        guard abs(span) > 0.5 else { return 0 }
        return min(max(velocity / span, -largestRelativeVelocity), largestRelativeVelocity)
    }
}

/// Where an app opens from and closes to: the frame of its icon on Home's
/// page or dock in front, or a small frame in the middle of the screen
/// where it has none there or the scene is not one app's.
public enum LauncherZoom {
    /// The middle frame's share of the screen's size.
    public static let middleShare = 0.2
    /// An icon's corner radius as a share of its width (iOS's).
    public static let iconCornerShare = 0.225

    /// The frame the app opens from or closes to in `bounds`.
    public static func anchor(icon: CGRect?, in bounds: CGRect) -> CGRect {
        if let icon, icon.width > 0, icon.height > 0 { return icon }
        let width = bounds.width * middleShare
        let height = bounds.height * middleShare
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    /// The frame of what fills a card of `size` with the screen's `shape`:
    /// scaled to cover it, centred across and from its top, the rest cut off,
    /// as iOS cuts an app's bottom away as its card becomes square.
    public static func fill(_ size: CGSize, shape: CGSize) -> CGRect {
        guard shape.width > 0, shape.height > 0 else { return CGRect(origin: .zero, size: size) }
        let scale = max(size.width / shape.width, size.height / shape.height)
        let width = shape.width * scale
        let height = shape.height * scale
        return CGRect(x: (size.width - width) / 2, y: 0, width: width, height: height)
    }

    /// The card `way` along from `large` to `small` (0 to 1, past them while
    /// a spring overshoots): its middle and width move with the way, and its
    /// shape (height to width) from the large one's to the small one's by
    /// `shapeShare`, so that a card shrinking onto an app's icon becomes
    /// squarer as it goes, as iOS's do; one growing out of it (`opening`)
    /// takes the screen's shape a little sooner.
    public static func morph(from large: CGRect, to small: CGRect, way: Double, opening: Bool = false) -> CGRect {
        guard large.width > 0, small.width > 0 else { return way < 0.5 ? large : small }
        let width = Double(large.width) + Double(small.width - large.width) * way
        let from = Double(large.height / large.width)
        let to = Double(small.height / small.width)
        let height = width * (from + (to - from) * shapeShare(way, opening: opening))
        let midX = Double(large.midX) + Double(small.midX - large.midX) * way
        let midY = Double(large.midY) + Double(small.midY - large.midY) * way
        return CGRect(x: midX - width / 2, y: midY - height / 2, width: width, height: height)
    }

    /// How much of its change of shape a card has made `way` along:
    /// 1 - (1 - way)^0.85 closing and ^0.7 opening, as measured of iOS's,
    /// which makes most of it near the icon, where a card's frame alone
    /// would keep the screen's.
    public static func shapeShare(_ way: Double, opening: Bool = false) -> Double {
        way <= 0 ? 0 : way >= 1 ? 1 : 1 - pow(1 - way, opening ? 0.7 : 0.85)
    }

    /// How far a card is from its icon, 0 at the icon's width to 1 at the
    /// screen's, by its width.
    public static func distance(width: Double, icon: Double, screen: Double) -> Double {
        guard screen - icon > 0.5 else { return width > icon ? 1 : 0 }
        return min(1, max(0, (width - icon) / (screen - icon)))
    }

    /// How much an app's icon covers its card `distance` from the icon, and
    /// how much of the app shows under it: the two cross-fade on the way, as
    /// iOS's do. An app closing has become its icon at about twice the
    /// icon's size, with nothing of the app left round an icon that does not
    /// fill its square (a round one); one opening (`opening`) shows under
    /// its icon at once, which is gone sooner.
    public static func iconShown(at distance: Double, opening: Bool = false) -> Double {
        guard opening else { return 1 - smoothStep(distance, from: iconFull, to: 0.5) }
        let share = min(1, max(0, (distance - openingIconFull) / (0.5 - openingIconFull)))
        return (1 - share) * (1 - share)
    }

    public static func appShown(at distance: Double, opening: Bool = false) -> Double {
        opening ? smoothStep(distance, from: 0.02, to: 0.15) : smoothStep(distance, from: iconFull, to: 0.38)
    }

    /// The corner of a card growing out of its icon, `width` wide and
    /// `distance` from it: the icon's share of its width until that reaches
    /// `largest` (a card's), as iOS keeps an opening card's corners round,
    /// going square only as the card fills the screen.
    public static func openingCorner(width: Double, distance: Double, largest: Double) -> Double {
        min(width * iconCornerShare, largest) * (1 - smoothStep(distance, from: 0.85, to: 1))
    }

    /// The distance within which the icon alone covers a closing card.
    public static let iconFull = 0.2
    /// The distance within which the icon alone covers an opening card.
    public static let openingIconFull = 0.05

    private static func smoothStep(_ value: Double, from start: Double, to end: Double) -> Double {
        let share = min(1, max(0, (value - start) / (end - start)))
        return share * share * (3 - 2 * share)
    }

    /// Whether an app closing goes onto its icon: one app's scene, which
    /// neither Android's split screen nor a desktop window is.
    public static func closesOntoIcon(_ task: LauncherTask?) -> Bool {
        guard let task, task.component != nil else { return false }
        return task.split == nil && task.window?.freeform != true
    }
}

/// How the host's motion waits on the guest, which shows what was asked
/// (an app, Home, another task) a moment after the host asks: the motion's
/// last frame covers the guest's until then.
public enum LauncherMotionTiming {
    /// The longest the motion covers the guest.
    public static let longestWait = 2.0
    /// For a guest that plays its own window animation (no
    /// `launcher.motion`), how long after it begins to show what was asked
    /// the motion still covers it.
    public static let guestAnimation = 0.4
    /// For a guest that plays none, how long its frame takes to show what
    /// it says is in front.
    public static let frameLag = 0.1
    /// The fade from the motion's last frame to the guest's.
    public static let fade = 0.18
    /// How far an opening app has come when it looks arrived: from then on
    /// the guest may take over. What is left of the spring is its tail, which
    /// takes as long again and shows nothing.
    public static let arrival = 0.985
    /// An opening is over once a frame without Home is drawn, which the
    /// screen shows a frame later.
    public static let openingLag = 0.02
    /// The fade from an opening app's card to the app.
    public static let openingFade = 0.12
    /// The longest an app opened before the guest is connected is covered: it
    /// opens once the guest is.
    public static let longestStart = 8.0
}
