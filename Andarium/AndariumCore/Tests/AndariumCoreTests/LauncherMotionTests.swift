// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The native launcher's motion: what a swipe up from the gesture bar shows
// as the finger goes (the dock, then the app shrinking into its card), how
// its release is read, the springs, and where an app opens from and closes to.
struct LauncherMotionTests {
    /// A tablet's screen in gesture navigation with Home's dock.
    private static let tablet = LauncherGestureTrack(dockStage: true, size: CGSize(width: 820, height: 1180))

    /// Plays a path of (x, y, time) points through a gesture on `track`,
    /// with time passing still at `ticks`.
    static func play(
        _ path: [(Double, Double, Double)], ticks: [Double] = [], track: LauncherGestureTrack,
        caught: CGPoint? = nil
    ) -> LauncherGesture.Outcome {
        var gesture = LauncherGesture(track: track)
        let first = path[0]
        gesture.begin(at: CGPoint(x: first.0, y: first.1), time: first.2, caught: caught)
        var pending = ticks
        for point in path.dropFirst().dropLast() {
            while let tick = pending.first, tick < point.2 {
                gesture.tick(at: tick)
                pending.removeFirst()
            }
            gesture.move(to: CGPoint(x: point.0, y: point.1), time: point.2)
        }
        let last = path[path.count - 1]
        for tick in pending where tick < last.2 { gesture.tick(at: tick) }
        return gesture.end(at: CGPoint(x: last.0, y: last.1), time: last.2)
    }

    /// A straight swipe up from y 1150 at `speed` points a second for
    /// `seconds`, sampled every 50 ms; and then `still` seconds still.
    private static func up(speed: Double, for seconds: Double, still: Double = 0) -> [(Double, Double, Double)] {
        var path: [(Double, Double, Double)] = []
        var time = 0.0
        while time < seconds - 1e-9 {
            path.append((400, 1150 - speed * time, time))
            time += 0.05
        }
        path.append((400, 1150 - speed * seconds, seconds))
        if still > 0 { path.append((400, 1150 - speed * seconds, seconds + still)) }
        return path
    }

    /// Ticks every 16 ms from `start` to `end`.
    private static func ticks(from start: Double, to end: Double) -> [Double] {
        stride(from: start, to: end, by: 0.016).map { $0 }
    }

    // MARK: The track

    @Test func theDockComesOutBeforeTheAppShrinks() {
        let track = Self.tablet
        #expect(track.cardStart == LauncherGestureTrack.dockTravel)
        #expect(track.dock(at: 0) == 0)
        #expect(track.dock(at: LauncherGestureTrack.dockTravel / 2) == 0.5)
        #expect(track.dock(at: 400) == 1)
        #expect(track.card(at: LauncherGestureTrack.dockTravel) == 0)
        #expect(abs(track.card(at: track.cardStart + track.cardTravel) - 1) < 1e-9)
        #expect(track.cardTravel == 1180 * LauncherGestureTrack.cardTravelShare)
        // While the dock comes out, the app does not move.
        let bounds = CGRect(x: 0, y: 0, width: 820, height: 1180)
        #expect(track.frame(distance: 60, sideways: 0, in: bounds) == bounds)
        // A phone's app shrinks from the first point, and has no dock.
        let phone = LauncherGestureTrack(size: CGSize(width: 393, height: 852))
        #expect(phone.cardStart == 0)
        #expect(phone.dock(at: 100) == 0)
        #expect(phone.card(at: 100) > 0)
        // A short screen still takes the least travel.
        #expect(LauncherGestureTrack(size: CGSize(width: 300, height: 400)).cardTravel
            == LauncherGestureTrack.leastCardTravel)
    }

    @Test func theAppShrinksIntoItsCardAndThenEverMoreSlowly() {
        let track = Self.tablet
        #expect(track.scale(atCard: 0) == 1)
        #expect(track.scale(atCard: -1) == 1)
        #expect(abs(track.scale(atCard: 1) - LauncherGestureTrack.cardScale) < 1e-12)
        // No kink at the card: the slope goes on, then flattens.
        let slope = 1 - LauncherGestureTrack.cardScale
        #expect(abs((track.scale(atCard: 1) - track.scale(atCard: 1 + 1e-6)) / 1e-6 - slope) < 1e-4)
        var last = track.scale(atCard: 1)
        for progress in stride(from: 1.5, through: 20, by: 0.5) {
            let scale = track.scale(atCard: progress)
            #expect(scale < last)
            #expect(scale > LauncherGestureTrack.leastScale)
            last = scale
        }
        // The scale tells the progress back, for a caught card.
        for progress in [0, 0.25, 0.5, 1, 1.7, 3, 6] {
            #expect(abs(track.card(atScale: track.scale(atCard: progress)) - progress) < 1e-6)
        }
        #expect(track.card(atScale: 1.2) == 0)
        #expect(track.card(atScale: 0).isFinite)
    }

    @Test func theAppsFootFollowsTheFingerOnceItShrinks() {
        let track = Self.tablet
        let bounds = CGRect(x: 0, y: 0, width: 820, height: 1180)
        let frame = track.frame(distance: track.cardStart + 100, sideways: 50, in: bounds)
        #expect(abs(frame.maxY - (bounds.maxY - 100)) < 1e-9)
        #expect(abs(frame.midX - (bounds.midX + 50 * LauncherGestureTrack.sidewaysFollow)) < 1e-9)
        #expect(abs(frame.height / bounds.height - track.scale(atCard: 100 / track.cardTravel)) < 1e-9)
        #expect(abs(frame.width / frame.height - bounds.width / bounds.height) < 1e-9)
        let phone = LauncherGestureTrack(size: bounds.size)
        #expect(abs(phone.frame(distance: 100, sideways: 0, in: bounds).maxY - (bounds.maxY - 100)) < 1e-9)
    }

    @Test func aCaughtAppGoesOnFromWhereItWas() {
        let track = Self.tablet
        let bounds = CGRect(x: 0, y: 0, width: 820, height: 1180)
        let frame = track.frame(distance: 300, sideways: -40, in: bounds)
        let caught = track.caught(frame, in: bounds, dockShown: true)
        #expect(abs(caught.y - 300) < 1e-6)
        #expect(abs(caught.x - -40) < 1e-6)
        // Full size: where the dock is.
        #expect(track.caught(bounds, in: bounds, dockShown: true) == CGPoint(x: 0, y: track.cardStart))
        #expect(track.caught(bounds, in: bounds, dockShown: false) == .zero)
        // A gesture that catches it is going up at once, from there.
        var gesture = LauncherGesture(track: track)
        gesture.begin(at: CGPoint(x: 400, y: 1150), time: 0, caught: caught)
        #expect(gesture.phase == .vertical)
        gesture.move(to: CGPoint(x: 400, y: 1140), time: 0.02)
        #expect(abs(gesture.distance - 310) < 1e-6)
        #expect(abs(gesture.sideways - -40) < 1e-6)
        // Caught on its way back and pulled down: the app comes back.
        let down = [(400.0, 1150.0, 0.0), (400, 1180, 0.05), (400, 1250, 0.1)]
        #expect(Self.play(down, track: track, caught: caught) == .cancel)
        // Caught and held up there: the cards.
        let held = [(400.0, 1150.0, 0.0), (400, 1150, 0.6)]
        #expect(Self.play(held, ticks: Self.ticks(from: 0.016, to: 0.6), track: track, caught: caught) == .overview)
    }

    // MARK: The release

    @Test func aThrowIsProjectedAsAScrollDecelerates() {
        #expect(abs(LauncherProjection.distance(of: 1000) - 499) < 1e-9)
        #expect(LauncherProjection.distance(of: 0) == 0)
        #expect(LauncherProjection.distance(of: -600) == -LauncherProjection.distance(of: 600))
        #expect(LauncherProjection.distance(of: 1000, rate: 0.99) < LauncherProjection.distance(of: 1000))
    }

    @Test func aShortSwipeOnATabletLeavesTheDockOut() {
        // Slow and short, still moving or stopped: the dock comes out and stays.
        #expect(Self.play(Self.up(speed: 120, for: 0.55), track: Self.tablet) == .dock)
        #expect(Self.play(Self.up(speed: 120, for: 0.55, still: 0.2), track: Self.tablet) == .dock)
        // Shorter, and stopped: nothing.
        #expect(Self.play(Self.up(speed: 120, for: 0.25, still: 0.2), track: Self.tablet) == .cancel)
        // A pause with the dock out opens no cards: the app has not begun to shrink.
        let paused = Self.up(speed: 200, for: 0.5, still: 0.6)
        #expect(Self.play(paused, ticks: Self.ticks(from: 0.5, to: 1.1), track: Self.tablet) == .dock)
        // The same on a phone, which has no dock: nothing.
        #expect(Self.play(Self.up(speed: 120, for: 0.55, still: 0.2), track: LauncherGestureTrack()) == .cancel)
    }

    @Test func theCardsOpenOnceTheAppHasShrunk() {
        // Up into the app's shrinking and let go, still going slowly up.
        #expect(Self.play(Self.up(speed: 250, for: 1.2), track: Self.tablet) == .overview)
        // Up and a pause.
        let paused = Self.up(speed: 400, for: 0.75, still: 0.5)
        #expect(Self.play(paused, ticks: Self.ticks(from: 0.75, to: 1.25), track: Self.tablet) == .overview)
    }

    @Test func cardsThatBarelyBeganAreCalledOffAndTheDockStays() {
        // The dock is out and the app has just begun to shrink.
        #expect(Self.play(Self.up(speed: 250, for: 0.56), track: Self.tablet) == .dock)
        // Even thrown up a little.
        #expect(Self.play(Self.up(speed: 600, for: 0.24), track: Self.tablet) == .dock)
    }

    @Test func aFlickOrAFarSwipeUpGoesHome() {
        let flick: [(Double, Double, Double)] = [(400, 1150, 0), (400, 1120, 0.02), (400, 1060, 0.05), (400, 1000, 0.08)]
        #expect(Self.play(flick, track: Self.tablet) == .home)
        // Far up without a pause.
        #expect(Self.play(Self.up(speed: 250, for: 2.8), track: Self.tablet) == .home)
        // Paused far up, and then flicked: Home.
        var paused = Self.up(speed: 400, for: 0.75, still: 0.4)
        paused += [(400, 820, 1.18), (400, 760, 1.21), (400, 680, 1.24)]
        #expect(Self.play(paused, ticks: Self.ticks(from: 0.75, to: 1.15), track: Self.tablet) == .home)
    }

    @Test func pulledBackDownTheAppReturns() {
        // From the card, pulled down hard: all back.
        var hard = Self.up(speed: 400, for: 0.75)
        hard += [(400, 875, 0.8), (400, 900, 0.85)]
        #expect(Self.play(hard, track: Self.tablet) == .cancel)
        // Pulled down gently: the app returns and the dock stays out.
        var gentle = Self.up(speed: 400, for: 0.75)
        gentle += [(400, 867.5, 0.8), (400, 885, 0.85)]
        #expect(Self.play(gentle, track: Self.tablet) == .dock)
    }

    @Test func aReleaseIsReadTheSameFromItsParts() {
        let track = Self.tablet
        let thresholds = LauncherGesture.Thresholds()
        func outcome(_ distance: Double, _ velocityUp: Double, holding: Bool = false) -> LauncherGesture.Outcome {
            LauncherGesture.outcome(
                phase: .vertical,
                release: .init(distance: distance, sideways: 0, velocity: CGPoint(x: 0, y: -velocityUp)),
                holding: holding, track: track, thresholds: thresholds)
        }
        #expect(outcome(20, 0) == .cancel)
        #expect(outcome(60, 0) == .dock)
        #expect(outcome(track.distance(atCard: 0.1), 0) == .dock)
        #expect(outcome(track.distance(atCard: 0.1), 0, holding: true) == .dock)
        #expect(outcome(track.distance(atCard: 0.5), 0) == .overview)
        #expect(outcome(track.distance(atCard: 0.5), 0, holding: true) == .overview)
        #expect(outcome(track.distance(atCard: 2), 0) == .home)
        #expect(outcome(track.distance(atCard: 2), 0, holding: true) == .overview)
        #expect(outcome(30, 1500) == .home)
        #expect(outcome(track.distance(atCard: 0.5), -900) == .cancel)
        #expect(LauncherGesture.outcome(
            phase: .pending, release: .init(distance: 0, sideways: 0, velocity: .zero), holding: false,
            track: track, thresholds: thresholds) == .cancel)
    }

    // MARK: Springs and zooms

    @Test func aSpringIsItsResponseAndDamping() {
        let spring = LauncherSpring(response: 0.5, dampingRatio: 1)
        #expect(abs(spring.stiffness - pow(4 * .pi, 2)) < 1e-9)
        #expect(abs(spring.damping - 8 * .pi) < 1e-9)
        // Critically damped: damping² = 4 · stiffness (mass 1).
        #expect(abs(spring.damping * spring.damping - 4 * spring.stiffness) < 1e-6)
        for named in [LauncherSpring.settle, .cards, .home, .open, .switchTask] {
            #expect(named.dampingRatio > 0.8 && named.dampingRatio <= 1)
            #expect(named.response > 0.2 && named.response < 0.7)
            #expect(named.settlingTime > named.response && named.settlingTime < 1)
        }
        // A softer spring takes longer.
        #expect(LauncherSpring(response: 0.5, dampingRatio: 0.5).settlingTime > spring.settlingTime)
        // The finger's velocity, as a share of the way left each second.
        #expect(LauncherSpring.relativeVelocity(-800, from: 400, to: 0) == 2)
        #expect(LauncherSpring.relativeVelocity(800, from: 400, to: 0) == -2)
        #expect(LauncherSpring.relativeVelocity(5000, from: 0, to: 10) == LauncherSpring.largestRelativeVelocity)
        #expect(LauncherSpring.relativeVelocity(800, from: 10, to: 10) == 0)
    }

    @Test func anAppZoomsToItsIconOrTheMiddle() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
        let icon = CGRect(x: 30, y: 600, width: 60, height: 60)
        #expect(LauncherZoom.anchor(icon: icon, in: bounds) == icon)
        let middle = LauncherZoom.anchor(icon: nil, in: bounds)
        #expect(middle.midX == bounds.midX && middle.midY == bounds.midY)
        #expect(middle.width == 80 && middle.height == 160)
        #expect(LauncherZoom.anchor(icon: .zero, in: bounds) == middle)
        // The app's frame fills a square card from its top, its bottom cut off.
        let fill = LauncherZoom.fill(CGSize(width: 60, height: 60), shape: bounds.size)
        #expect(fill.width == 60 && fill.height == 120)
        #expect(fill.minY == 0 && fill.minX == 0)
        // A card wider than the screen's shape is filled across, centred.
        let wide = LauncherZoom.fill(CGSize(width: 60, height: 240), shape: bounds.size)
        #expect(wide.height == 240 && wide.midX == 30 && wide.minY == 0)
        #expect(LauncherZoom.fill(CGSize(width: 60, height: 60), shape: .zero) == CGRect(x: 0, y: 0, width: 60, height: 60))
    }

    @Test func anAppBecomesItsIconOnTheWay() {
        #expect(LauncherZoom.distance(width: 60, icon: 60, screen: 400) == 0)
        #expect(LauncherZoom.distance(width: 400, icon: 60, screen: 400) == 1)
        #expect(LauncherZoom.distance(width: 230, icon: 60, screen: 400) == 0.5)
        // A spring's overshoot stays at the ends.
        #expect(LauncherZoom.distance(width: 50, icon: 60, screen: 400) == 0)
        #expect(LauncherZoom.distance(width: 420, icon: 60, screen: 400) == 1)
        #expect(LauncherZoom.distance(width: 80, icon: 400, screen: 400) == 0)
        // The app at full size and well on the way; its icon alone before it lands, with nothing of the app round it.
        for distance in [1, 0.5] {
            #expect(LauncherZoom.iconShown(at: distance) == 0 && LauncherZoom.appShown(at: distance) == 1)
        }
        #expect(LauncherZoom.iconShown(at: LauncherZoom.iconFull) == 1)
        #expect(LauncherZoom.iconShown(at: 0) == 1 && LauncherZoom.appShown(at: 0) == 0)
        #expect(LauncherZoom.appShown(at: LauncherZoom.iconFull) == 0)
        #expect(LauncherZoom.appShown(at: 0.38) == 1)
        // The icon comes in before the app goes, so the card never shows what is behind it.
        var last = (icon: 1.0, app: 0.0)
        for step in 0...100 {
            let distance = Double(step) / 100
            let icon = LauncherZoom.iconShown(at: distance)
            let app = LauncherZoom.appShown(at: distance)
            #expect(icon <= last.icon && app >= last.app)
            #expect(icon + app >= 1 - 1e-12)
            last = (icon, app)
        }
        // Opening, the app shows under its icon at once, and the icon is gone sooner than it comes closing.
        #expect(LauncherZoom.iconShown(at: 0, opening: true) == 1 && LauncherZoom.appShown(at: 0, opening: true) == 0)
        #expect(LauncherZoom.iconShown(at: LauncherZoom.openingIconFull, opening: true) == 1)
        #expect(LauncherZoom.appShown(at: 0.15, opening: true) == 1)
        #expect(LauncherZoom.iconShown(at: 0.5, opening: true) == 0)
        last = (icon: 1.0, app: 0.0)
        for step in 0...100 {
            let distance = Double(step) / 100
            let icon = LauncherZoom.iconShown(at: distance, opening: true)
            let app = LauncherZoom.appShown(at: distance, opening: true)
            #expect(icon <= last.icon && app >= last.app)
            #expect(icon + app >= 1 - 1e-12)
            #expect(icon <= LauncherZoom.iconShown(at: distance) && app >= LauncherZoom.appShown(at: distance))
            last = (icon, app)
        }
        // About a quarter of the way out, the icon is a ghost over the app (iOS's).
        #expect(LauncherZoom.iconShown(at: 0.25, opening: true) < 0.4)
    }

    @Test func aCardBecomesSquareAsItShrinksOntoItsIcon() {
        let screen = CGRect(x: 0, y: 0, width: 400, height: 868)
        let icon = CGRect(x: 250, y: 500, width: 60, height: 60)
        #expect(LauncherZoom.morph(from: screen, to: icon, way: 0) == screen)
        let landed = LauncherZoom.morph(from: screen, to: icon, way: 1)
        #expect(abs(landed.minX - icon.minX) < 1e-9 && abs(landed.minY - icon.minY) < 1e-9)
        #expect(abs(landed.width - 60) < 1e-9 && abs(landed.height - 60) < 1e-9)
        // It becomes squarer all the way, never wider than tall.
        var last = screen.height / screen.width
        for step in 1...99 {
            let frame = LauncherZoom.morph(from: screen, to: icon, way: Double(step) / 100)
            let shape = frame.height / frame.width
            #expect(shape < last && shape > 1 - 1e-9)
            #expect(abs(frame.midX - (screen.midX + (icon.midX - screen.midX) * Double(step) / 100)) < 1e-9)
            last = shape
        }
        // About four fifths of the way, where the app has become its icon, the card is about a third taller than wide (iOS's).
        let there = LauncherZoom.morph(from: screen, to: icon, way: 0.8)
        #expect(there.height / there.width > 1.15 && there.height / there.width < 1.4)
        // An overshoot goes past the icon, keeping its shape.
        let past = LauncherZoom.morph(from: screen, to: icon, way: 1.02)
        #expect(past.width < 60 && abs(past.height - past.width) < 1e-9)
        #expect(LauncherZoom.shapeShare(-0.01) == 0 && LauncherZoom.shapeShare(1.01) == 1)
        // Growing out of its icon, a card takes the screen's shape a little sooner than it leaves it shrinking:
        // about three fifths of the way from the screen to the icon, it is about 1.65 times as tall as wide (iOS's).
        for step in 1...99 {
            let way = Double(step) / 100
            let shrinking = LauncherZoom.morph(from: screen, to: icon, way: way)
            let growing = LauncherZoom.morph(from: screen, to: icon, way: way, opening: true)
            #expect(growing.height / growing.width > shrinking.height / shrinking.width)
            #expect(abs(growing.width - shrinking.width) < 1e-9 && abs(growing.midY - shrinking.midY) < 1e-9)
        }
        let growing = LauncherZoom.morph(from: screen, to: icon, way: 0.57, opening: true)
        #expect(growing.height / growing.width > 1.5 && growing.height / growing.width < 1.8)
        #expect(LauncherZoom.shapeShare(-0.01, opening: true) == 0 && LauncherZoom.shapeShare(1.01, opening: true) == 1)
    }

    @Test func anOpeningCardKeepsItsCornersRound() {
        // The icon's at the start, a card's on the way, square once it fills the screen.
        #expect(abs(LauncherZoom.openingCorner(width: 60, distance: 0, largest: 28) - 60 * LauncherZoom.iconCornerShare) < 1e-9)
        #expect(LauncherZoom.openingCorner(width: 200, distance: 0.5, largest: 28) == 28)
        #expect(LauncherZoom.openingCorner(width: 400, distance: 1, largest: 28) == 0)
        var last = 28.0
        for step in 85...100 {
            let corner = LauncherZoom.openingCorner(width: 400, distance: Double(step) / 100, largest: 28)
            #expect(corner <= last)
            last = corner
        }
    }

    @Test func anAppOpensAsFastAsIOSs() {
        // Nine tenths of the way out of its icon in about 0.15 s, and settled by about 0.35 s.
        let spring = LauncherSpring.open
        #expect(spring.progress(at: 0.15, velocity: 0) > 0.85 && spring.progress(at: 0.15, velocity: 0) < 0.95)
        #expect(spring.duration(velocity: 0) < 0.4)
        // The app may take over once the card looks arrived, well before the spring's tail ends.
        let arrival = spring.time(reaching: LauncherMotionTiming.arrival)
        #expect(arrival > 0.15 && arrival < 0.25)
        #expect(spring.progress(at: arrival, velocity: 0) >= LauncherMotionTiming.arrival)
        #expect(spring.time(reaching: 2, longest: 1) >= 1)
    }

    @Test func theSpringIsUIKits() {
        let spring = LauncherSpring.home
        #expect(spring.progress(at: 0, velocity: 3) == 0)
        // It starts at the velocity it is given.
        let early = 1e-5
        #expect(abs(spring.progress(at: early, velocity: 3) / early - 3) < 0.01)
        #expect(abs(spring.progress(at: early, velocity: 0) / early) < 0.01)
        // It ends within a thousandth of its end by its duration, not before.
        for velocity in [0.0, 4, 10] {
            let duration = spring.duration(velocity: velocity)
            #expect(duration > 0.2 && duration < 1.5)
            for step in 0...20 {
                #expect(abs(1 - spring.progress(at: duration + Double(step) * 0.05, velocity: velocity)) <= 0.001)
            }
            #expect(abs(1 - spring.progress(at: duration - 0.01, velocity: velocity)) > 0.0009)
        }
        // Each kind of damping solves the same spring: their ends meet.
        for ratio in [0.6, 0.999, 1, 1.001, 1.5] {
            let made = LauncherSpring(response: 0.4, dampingRatio: ratio)
            #expect(abs(1 - made.progress(at: 3, velocity: 2)) < 1e-6)
        }
        let below = LauncherSpring(response: 0.4, dampingRatio: 0.9999).progress(at: 0.1, velocity: 2)
        let critical = LauncherSpring(response: 0.4, dampingRatio: 1).progress(at: 0.1, velocity: 2)
        let above = LauncherSpring(response: 0.4, dampingRatio: 1.0001).progress(at: 0.1, velocity: 2)
        #expect(abs(below - critical) < 1e-3 && abs(above - critical) < 1e-3)
        // A bouncy spring goes past its end and comes back.
        let bouncy = LauncherSpring(response: 0.4, dampingRatio: 0.5)
        #expect((0...100).map { bouncy.progress(at: Double($0) / 100, velocity: 0) }.max()! > 1.05)
    }

    @Test func onlyOneAppsSceneClosesOntoItsIcon() {
        let mail = AndroidComponent(identifier: "com.example.mail/com.example.mail.Main")
        #expect(LauncherZoom.closesOntoIcon(LauncherTask(id: 1, component: mail, label: "Mail", user: 0)))
        #expect(!LauncherZoom.closesOntoIcon(nil))
        #expect(!LauncherZoom.closesOntoIcon(LauncherTask(id: 1, component: nil, label: "", user: 0)))
        #expect(!LauncherZoom.closesOntoIcon(LauncherTask(id: 1, component: mail, label: "Mail", user: 0, split: 2)))
        let window = LauncherTask.Window(running: true, visible: true, freeform: true)
        #expect(!LauncherZoom.closesOntoIcon(LauncherTask(id: 1, component: mail, label: "Mail", user: 0,
                                                          window: window)))
        let full = LauncherTask.Window(running: true, visible: true, freeform: false)
        #expect(LauncherZoom.closesOntoIcon(LauncherTask(id: 1, component: mail, label: "Mail", user: 0,
                                                         window: full)))
    }
}
