// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing
@testable import Andarium

/// What arms Andarium's window of Android's whole display: Android's media or
/// video while the guest runs, and a stay behind the edge whatever the media
/// does meanwhile. The window is given a runtime and a system of its own.
@MainActor
struct LivePictureInPictureTests {
    private final class Sinks {
        var rates: [UInt32?] = []
        var rate: UInt32? { rates.last ?? nil }
    }

    private final class Effects: PauseEffects {
        func holdGuestGPU() {}
        func releaseGuestGPU() {}
        func flushGuest(until deadline: DispatchTime?) {}
        func quiesceGuest(reason: String, until deadline: DispatchTime?) {}
        func composeWholeDisplay(_ on: Bool) -> Bool { true }
        func setPageCacheTrimming(_ on: Bool) {}
        var throttles: [Bool] = []
        func setBackgroundThrottle(_ on: Bool) { throttles.append(on) }
        func keepScheduled(_ on: Bool) {}
        func resumeGuest(finished: @escaping @MainActor () -> Void) { finished() }
        func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) { finished() }
        func guestProcessorTime() async -> UInt64? { nil }
    }

    private struct Rig {
        let keeper: LivePictureInPicture
        let sinks: Sinks
        let pause: PauseController
        let effects: Effects
    }

    private func rig() throws -> Rig {
        let sinks = Sinks()
        let window = GuestPictureInPicture(
            configuration: GuestPictureInPicture.Configuration(logPrefix: "Test: ", mixesWithOthers: false),
            supported: { true },
            register: { sink, _, _, framesPerSecond in
                sinks.rates.append(sink == nil ? nil : framesPerSecond)
                return 0
            },
            closeWindow: { _ in })
        let keeper = LivePictureInPicture(window: window)
        let effects = Effects()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-keeper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pause = PauseController(
            effects: effects, marker: PauseMarker(url: directory.appendingPathComponent("pause.json")),
            holdWait: { _ in try? await Task.sleep(for: .seconds(3600)) })
        keeper.attach(pause)
        pause.guestDidStart()
        keeper.guestStarted()
        return Rig(keeper: keeper, sinks: sinks, pause: pause, effects: effects)
    }

    @Test func theWindowIsArmedWhileAndroidPlaysMediaOrShowsVideo() throws {
        let rig = try rig()
        #expect(rig.keeper.window.currentController == nil)
        rig.keeper.update { $0.sessionPlays = true }
        #expect(rig.keeper.window.currentController != nil)
        #expect(rig.sinks.rate == 2)
        rig.keeper.update { $0.sessionPlays = false }
        #expect(rig.keeper.window.currentController == nil)
        #expect(rig.sinks.rate == nil)
        rig.keeper.update { $0.videoShown = true }
        #expect(rig.keeper.window.currentController != nil)
        rig.keeper.update { $0.pausedForSpace = true }
        #expect(rig.keeper.window.currentController == nil)
        rig.keeper.update { $0.pausedForSpace = false }
        rig.keeper.guestEnded()
        #expect(rig.keeper.window.currentController == nil)
        #expect(rig.sinks.rate == nil)
    }

    /// What iOS would say of the window at the edge: a test has no scene that
    /// shows it.
    private final class Possible: BackgroundWindow {
        var state = BackgroundWindowState.possible
        func close() {}
    }

    @Test func aGuestKeptForTheWindowKeepsItArmedWhateverTheMediaDoes() throws {
        let rig = try rig()
        rig.keeper.update { $0.soundPlays = true }
        let possible = Possible()
        rig.pause.window = possible
        rig.pause.didEnterBackground()
        #expect(rig.pause.phase == .awaitingWindow)
        rig.keeper.update { $0.soundPlays = false }
        #expect(rig.keeper.window.currentController != nil)
        // The return ends the stay, and with no media the window goes.
        rig.pause.willEnterForeground()
        #expect(rig.keeper.window.currentController == nil)
    }

    @Test func soundOrPlayingMediaIsWhatTheThrottleFollows() throws {
        let rig = try rig()
        rig.keeper.update { $0.videoShown = true }
        rig.keeper.update { $0.sessionPlays = true }
        rig.keeper.update { $0.soundPlays = true }
        rig.keeper.update { $0.sessionPlays = false }
        // In front the throttle is never touched.
        #expect(rig.effects.throttles.isEmpty)
        #expect(rig.keeper.offer.soundOrMedia)
    }
}
