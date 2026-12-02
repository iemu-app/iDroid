// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// The barrel buttons of the guest's stylus as the runtime takes them: one bit
/// each, Android's primary and secondary stylus buttons.
public enum StylusButtons {
    public static let primary: UInt32 = 1 << 0
    public static let secondary: UInt32 = 1 << 1
    public static let all: UInt32 = 0x3
}

/// What the stylus reports to the guest: whether the pen is in range and
/// touches, where it is on the touchscreen's range, and how it is held.
public struct StylusReport: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// The guest no longer sees the pen.
        case outOfRange
        /// Over the display, not touching it.
        case hovering
        case touching
    }

    public let state: State
    public let x: UInt32
    public let y: UInt32
    /// A fraction of the most the pen reports, 0 through 1; 0 unless touching.
    public let pressure: Double
    /// The height of a hovering pen, as a fraction of the most at which the
    /// system still sees it; 0 unless hovering.
    public let distance: Double
    /// The angle between the pen and the display, in radians: pi/2 upright.
    public let altitude: Double
    /// The direction the pen's far end leans toward, in radians from the
    /// display's x axis toward its y axis, which points down.
    public let azimuth: Double
    /// The `StylusButtons` held; none out of range.
    public let buttons: UInt32

    public init(
        state: State, x: UInt32, y: UInt32, pressure: Double = 0, distance: Double = 0,
        altitude: Double = .pi / 2, azimuth: Double = 0, buttons: UInt32 = 0
    ) {
        self.state = state
        self.x = x
        self.y = y
        self.pressure = pressure
        self.distance = distance
        self.altitude = altitude
        self.azimuth = azimuth
        self.buttons = buttons
    }
}

/// One sample of the pen as the system reports it: where it is over the
/// display, and its pressure (touching) or height (hovering) and angles.
public struct StylusSample: Equatable, Sendable {
    public let position: GuestPointerMapping.Position
    /// The force of a touch over the most the pen can report, or the height of
    /// a hover over the most at which it is seen; clamped to 0 through 1.
    public let amount: Double
    public let altitude: Double
    public let azimuth: Double

    public init(position: GuestPointerMapping.Position, amount: Double, altitude: Double, azimuth: Double) {
        self.position = position
        self.amount = amount
        self.altitude = altitude
        self.azimuth = azimuth
    }
}

/// The guest's stylus from what UIKit says of an Apple Pencil: the touches of
/// its tip, its hover over the view, and its squeeze and double tap.
///
/// The pen is in range while it hovers or touches over the display, edges
/// included. Off the display it is out of range, also in the middle of a touch,
/// which touches again when it comes back; the guest sees the strokes on the
/// display, as it does a finger's. A touch's end, and a touch the system takes
/// away, take the pen out of range: a hover that follows brings it back. While
/// a touch goes on, the hover is not the pen's. The buttons go to the guest
/// with the pen in range: a squeeze holds the primary one, and a double tap
/// clicks the secondary one, which is nothing out of range.
public struct GuestStylusTracker: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case began, moved, ended, cancelled
    }

    private var touching = false
    private var buttons: UInt32 = 0
    private var last: StylusReport?

    public init() {}

    /// Whether the guest has the pen in range.
    public var inRange: Bool { (last?.state ?? .outOfRange) != .outOfRange }

    /// A touch of the pen's tip, with its samples since the last report (the
    /// system's coalesced ones, in order): one for a beginning and an end,
    /// none for a cancel.
    public mutating func touch(_ phase: Phase, samples: [StylusSample]) -> [StylusReport] {
        switch phase {
        case .began:
            touching = true
            return samples.flatMap { report(touching: $0) }
        case .moved:
            guard touching else { return [] }
            return samples.flatMap { report(touching: $0) }
        case .ended:
            guard touching else { return [] }
            let reports = samples.flatMap { report(touching: $0) }
            touching = false
            return reports + leave()
        case .cancelled:
            guard touching else { return [] }
            touching = false
            return leave()
        }
    }

    /// The pen hovers over the view (nil: the system no longer sees it hover).
    public mutating func hover(_ sample: StylusSample?) -> [StylusReport] {
        guard !touching else { return [] }
        guard let sample, sample.position.inside else { return leave() }
        return emit(StylusReport(
            state: .hovering, x: sample.position.x, y: sample.position.y,
            distance: Self.fraction(sample.amount), altitude: Self.altitude(sample.altitude),
            azimuth: Self.azimuth(sample.azimuth), buttons: buttons))
    }

    /// The buttons held (a squeeze holds the primary one).
    public mutating func setButtons(_ held: UInt32) -> [StylusReport] {
        buttons = held & StylusButtons.all
        guard let last, last.state != .outOfRange else { return [] }
        return emit(last.with(buttons: buttons))
    }

    /// A click of `button`: down and up again, while the pen is in range.
    public mutating func click(_ button: UInt32) -> [StylusReport] {
        let bit = button & StylusButtons.all
        guard bit != 0, let last, last.state != .outOfRange, last.buttons & bit == 0 else { return [] }
        return emit(last.with(buttons: last.buttons | bit)) + emit(last.with(buttons: last.buttons))
    }

    /// The pen is gone from the guest: out of range, its touch over and its
    /// buttons up. The buttons held come back with it.
    public mutating func leave() -> [StylusReport] {
        touching = false
        guard let last, last.state != .outOfRange else { return [] }
        return emit(StylusReport(
            state: .outOfRange, x: last.x, y: last.y, altitude: last.altitude, azimuth: last.azimuth))
    }

    /// Forgets the pen and its buttons, as at the start of a run.
    public mutating func reset() {
        touching = false
        buttons = 0
        last = nil
    }

    private mutating func report(touching sample: StylusSample) -> [StylusReport] {
        guard sample.position.inside else { return leave(keepingTouch: true) }
        return emit(StylusReport(
            state: .touching, x: sample.position.x, y: sample.position.y,
            pressure: Self.fraction(sample.amount), altitude: Self.altitude(sample.altitude),
            azimuth: Self.azimuth(sample.azimuth), buttons: buttons))
    }

    private mutating func leave(keepingTouch: Bool) -> [StylusReport] {
        let touch = touching
        let reports = leave()
        touching = touch && keepingTouch
        return reports
    }

    private mutating func emit(_ report: StylusReport) -> [StylusReport] {
        guard report != last else { return [] }
        last = report
        return [report]
    }

    private static func fraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    /// An angle that is not a number is an upright pen.
    private static func altitude(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0), .pi / 2) : .pi / 2
    }

    private static func azimuth(_ value: Double) -> Double {
        value.isFinite ? value : 0
    }
}

private extension StylusReport {
    func with(buttons: UInt32) -> StylusReport {
        StylusReport(
            state: state, x: x, y: y, pressure: pressure, distance: distance, altitude: altitude,
            azimuth: azimuth, buttons: buttons)
    }
}
