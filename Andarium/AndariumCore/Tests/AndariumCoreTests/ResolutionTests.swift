// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Testing

@testable import AndariumCore

struct DisplayScaleLaunchTests {
    private func launch(_ settings: [LaunchOverrides.Setting: String]) -> LaunchOverrides {
        LaunchOverrides(processorCount: 6) { settings[$0] }
    }

    @Test func theLaunchStatesNativeOrANumber() {
        #expect(launch([.displayScale: "native"]).displayScale == .native)
        #expect(launch([.displayScale: "Native"]).displayScale == .native)
        #expect(launch([.displayScale: "1"]).displayScale == .factor(1))
        #expect(launch([.displayScale: "1.5"]).displayScale == .factor(1.5))
        #expect(launch([.displayScale: "2.61"]).displayScale == .factor(2.61))
        #expect(launch([:]).displayScale == nil)
    }

    @Test func aValueThatIsNoScaleIsIgnored() {
        for bad in ["", "0", "-1", "sharpest", "1,5", "99", "nan"] {
            #expect(launch([.displayScale: bad]).displayScale == nil, "\(bad)")
            #expect(launch([.displayScale: bad]).isEmpty, "\(bad)")
        }
    }

    @Test func theEarlierRetinaNameIsReadWhereTheScaleIsNotStated() {
        #expect(launch([.retinaMode: "1"]).displayScale == .native)
        #expect(launch([.retinaMode: "0"]).displayScale == .points)
        #expect(launch([.retinaMode: "2"]).displayScale == nil)
        // The scale, where stated, is the one.
        #expect(launch([.displayScale: "2", .retinaMode: "1"]).displayScale == .factor(2))
        // A scale that is unreadable leaves the earlier name's value.
        #expect(launch([.displayScale: "x", .retinaMode: "0"]).displayScale == .points)
    }

    @Test func aLaunchThatStatesTheScaleIsAHarnessLaunch() {
        #expect(!launch([.displayScale: "native"]).isEmpty)
        #expect(!launch([.retinaMode: "1"]).isEmpty)
    }
}

struct SessionDisplayAreaTests {
    @Test func aSceneThatCoversItsScreenIsTheDisplay() {
        // iPhone 18 Pro: the guest covers the island and the home indicator.
        let phone = SessionDisplayArea.size(
            scene: CGSize(width: 402, height: 874), coversScreen: true, home: CGSize(width: 402, height: 778),
            topInset: 62, bottomInset: 34, isPhone: true)
        #expect(phone == CGSize(width: 402, height: 874))
        // iPad Pro 11-inch in portrait, full screen.
        let pad = SessionDisplayArea.size(
            scene: CGSize(width: 834, height: 1210), coversScreen: true, home: CGSize(width: 834, height: 1166),
            topInset: 24, bottomInset: 20, isPhone: false)
        #expect(pad == CGSize(width: 834, height: 1210))
    }

    @Test func aWindowKeepsItsSafeAreaAndGivesTheBarsRowToTheDisplay() {
        let window = SessionDisplayArea.size(
            scene: CGSize(width: 600, height: 800), coversScreen: false, home: CGSize(width: 600, height: 760),
            topInset: 0, bottomInset: 0, isPhone: false)
        #expect(window == CGSize(width: 600, height: 760))
        let barred = SessionDisplayArea.size(
            scene: CGSize(width: 600, height: 800), coversScreen: false, home: CGSize(width: 600, height: 736),
            topInset: 24, bottomInset: 20, isPhone: false)
        #expect(barred == CGSize(width: 600, height: 760))
    }
}

struct SessionFillTests {
    @Test func aNormalStartAndRunCoverAScreenTheSceneFills() {
        for phase: Phase in [.home, .failed, .booting(.normal), .booting(.firstStart), .booting(.upgrade),
                             .booting(.restart), .running(.normal)] {
            #expect(SessionFill.coversScene(phase: phase, coversScreen: true), "\(phase)")
            #expect(!SessionFill.coversScene(phase: phase, coversScreen: false), "\(phase)")
        }
    }
}
