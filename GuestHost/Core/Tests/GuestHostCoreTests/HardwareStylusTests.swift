// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import GuestHostCore

struct GuestStylusTrackerTests {
    private func at(_ x: UInt32, _ y: UInt32, inside: Bool = true, amount: Double = 0.5,
                    altitude: Double = 1, azimuth: Double = 0.25) -> StylusSample {
        StylusSample(
            position: .init(x: x, y: y, inside: inside), amount: amount, altitude: altitude, azimuth: azimuth)
    }

    private func touching(_ x: UInt32, _ y: UInt32, pressure: Double = 0.5, buttons: UInt32 = 0) -> StylusReport {
        StylusReport(state: .touching, x: x, y: y, pressure: pressure, altitude: 1, azimuth: 0.25, buttons: buttons)
    }

    private func hovering(_ x: UInt32, _ y: UInt32, distance: Double = 0.5, buttons: UInt32 = 0) -> StylusReport {
        StylusReport(state: .hovering, x: x, y: y, distance: distance, altitude: 1, azimuth: 0.25, buttons: buttons)
    }

    private func out(_ x: UInt32, _ y: UInt32) -> StylusReport {
        StylusReport(state: .outOfRange, x: x, y: y, altitude: 1, azimuth: 0.25)
    }

    @Test func aStrokeTouchesMovesAndLeaves() {
        var pen = GuestStylusTracker()
        #expect(!pen.inRange)
        #expect(pen.touch(.began, samples: [at(10, 20)]) == [touching(10, 20)])
        #expect(pen.inRange)
        // Every coalesced sample is a report, and one that changes nothing is
        // none.
        #expect(pen.touch(.moved, samples: [at(11, 20, amount: 0.6), at(11, 20, amount: 0.6), at(12, 21)]) ==
            [touching(11, 20, pressure: 0.6), touching(12, 21)])
        // The end touches where it ends, then the pen is out of range.
        #expect(pen.touch(.ended, samples: [at(13, 21)]) == [touching(13, 21), out(13, 21)])
        #expect(!pen.inRange)
        // A move after the end is not the pen's.
        #expect(pen.touch(.moved, samples: [at(14, 21)]).isEmpty)
    }

    @Test func theAmountsAreFractionsAndTheAnglesNumbers() {
        var pen = GuestStylusTracker()
        let reports = pen.touch(.began, samples: [at(1, 1, amount: 4.2, altitude: .nan, azimuth: .infinity)])
        #expect(reports == [StylusReport(state: .touching, x: 1, y: 1, pressure: 1, altitude: .pi / 2, azimuth: 0)])
        #expect(pen.touch(.moved, samples: [at(1, 1, amount: -1, altitude: 3, azimuth: 0)]) ==
            [StylusReport(state: .touching, x: 1, y: 1, pressure: 0, altitude: .pi / 2, azimuth: 0)])
    }

    @Test func aCancelLiftsThePen() {
        var pen = GuestStylusTracker()
        _ = pen.touch(.began, samples: [at(10, 20)])
        #expect(pen.touch(.cancelled, samples: []) == [out(10, 20)])
        #expect(pen.touch(.cancelled, samples: []).isEmpty)
    }

    @Test func offTheDisplayThePenIsOutOfRangeUntilItComesBack() {
        var pen = GuestStylusTracker()
        // A touch that begins beside the display is nothing there.
        #expect(pen.touch(.began, samples: [at(0, 5, inside: false)]).isEmpty)
        // It touches as it comes onto the display, and leaves as it goes off.
        #expect(pen.touch(.moved, samples: [at(1, 5)]) == [touching(1, 5)])
        #expect(pen.touch(.moved, samples: [at(0, 6, inside: false), at(0, 7, inside: false)]) == [out(1, 5)])
        #expect(pen.touch(.moved, samples: [at(2, 7)]) == [touching(2, 7)])
        // An end beside the display has nothing more to say.
        _ = pen.touch(.moved, samples: [at(0, 7, inside: false)])
        #expect(pen.touch(.ended, samples: [at(0, 8, inside: false)]).isEmpty)
        // And the touch is over.
        #expect(pen.touch(.moved, samples: [at(3, 7)]).isEmpty)
    }

    @Test func thePenHoversBeforeAndAfterATouch() {
        var pen = GuestStylusTracker()
        #expect(pen.hover(at(5, 5, amount: 0.8)) == [hovering(5, 5, distance: 0.8)])
        #expect(pen.hover(at(6, 5, amount: 0.2)) == [hovering(6, 5, distance: 0.2)])
        // The touch takes over from the hover, which it hears nothing of.
        #expect(pen.touch(.began, samples: [at(6, 5)]) == [touching(6, 5)])
        #expect(pen.hover(at(7, 5)).isEmpty)
        #expect(pen.hover(nil).isEmpty)
        #expect(pen.touch(.ended, samples: [at(6, 5)]) == [out(6, 5)])
        // A hover after the touch brings the pen back.
        #expect(pen.hover(at(6, 6, amount: 0.1)) == [hovering(6, 6, distance: 0.1)])
        // Hovering beside the display, or no longer seen, is out of range.
        #expect(pen.hover(at(0, 6, inside: false)) == [out(6, 6)])
        #expect(pen.hover(nil).isEmpty)
        _ = pen.hover(at(6, 6))
        #expect(pen.hover(nil) == [out(6, 6)])
    }

    @Test func theButtonsAreReportedWithThePenInRange() {
        var pen = GuestStylusTracker()
        // A squeeze out of range is kept for the pen's return.
        #expect(pen.setButtons(StylusButtons.primary).isEmpty)
        #expect(pen.hover(at(5, 5)) == [hovering(5, 5, buttons: StylusButtons.primary)])
        #expect(pen.setButtons(0) == [hovering(5, 5)])
        #expect(pen.setButtons(0b111) == [hovering(5, 5, buttons: StylusButtons.all)])
        _ = pen.setButtons(StylusButtons.primary)
        // A squeeze while touching is held through the stroke.
        #expect(pen.touch(.began, samples: [at(5, 5)]) == [touching(5, 5, buttons: StylusButtons.primary)])
        #expect(pen.setButtons(0) == [touching(5, 5)])
        // A double tap clicks the secondary button.
        #expect(pen.click(StylusButtons.secondary) ==
            [touching(5, 5, buttons: StylusButtons.secondary), touching(5, 5)])
        _ = pen.touch(.ended, samples: [at(5, 5)])
        // And is nothing out of range.
        #expect(pen.click(StylusButtons.secondary).isEmpty)
        #expect(pen.click(0).isEmpty)
    }

    @Test func leavingAndResettingForgetThePen() {
        var pen = GuestStylusTracker()
        _ = pen.touch(.began, samples: [at(5, 5)])
        #expect(pen.leave() == [out(5, 5)])
        #expect(pen.leave().isEmpty)
        // The touch ended with it.
        #expect(pen.touch(.moved, samples: [at(6, 5)]).isEmpty)
        _ = pen.setButtons(StylusButtons.primary)
        _ = pen.hover(at(5, 5))
        pen.reset()
        #expect(!pen.inRange)
        // Nothing of the old pen is held: the same report is news again, with
        // no buttons.
        #expect(pen.hover(at(5, 5)) == [hovering(5, 5)])
    }
}
