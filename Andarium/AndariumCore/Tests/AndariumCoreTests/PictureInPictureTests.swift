// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The whole display a guest kept for the Picture in Picture window composes
// itself, and the GPU hold that follows the edge by the composition's lead.
// The rest of the window's edges are `PauseKeptTests`'.

@MainActor
private final class ComposeLog {
    var calls: [String] = []
}

/// The runtime as the window's policy uses it, by the calls made in order.
@MainActor
private final class ComposePauseFake: PauseEffects {
    let log: ComposeLog
    /// Whether the guest takes the word to compose its whole display.
    var composes = true

    init(_ log: ComposeLog) { self.log = log }

    func holdGuestGPU() { log.calls.append("hold") }
    func releaseGuestGPU() { log.calls.append("release") }
    func composeWholeDisplay(_ on: Bool) -> Bool {
        log.calls.append("compose(\(on))")
        return composes
    }
    func flushGuest(until deadline: DispatchTime?) { log.calls.append(deadline == nil ? "flush" : "flush-wait") }
    func quiesceGuest(reason: String, until deadline: DispatchTime?) { log.calls.append("quiesce(\(reason))") }
    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        log.calls.append("resume")
        finished()
    }
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) { finished() }
    func guestProcessorTime() async -> UInt64? { 5 }
}

@MainActor
private final class ComposeMediaFake: MediaBackgroundEffects {
    let log: ComposeLog

    init(_ log: ComposeLog) { self.log = log }

    func armGuestGPUHold(after seconds: TimeInterval) {}
    func holdGuestGPUWhenIdle(quiet: TimeInterval) { log.calls.append("hold-when-idle") }
    var guestDisplayActive: Bool? { true }
    func pressPowerKey() {}
    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool { false }
    func setPageCacheTrimming(_ enabled: Bool) {}
    func setBackgroundThrottle(_ enabled: Bool) {}
    func setBackgroundBoost(_ raised: Bool) {}
    func setMicrophoneClosed(_ closed: Bool) {}
    func setAudioBackground(_ mode: AudioBackground) {}
    func setMediaSessionPaused(_ paused: Bool) {}
    func stopPictureInPicture() { log.calls.append("stop-window") }
    func dispatchMedia(_ op: AndroidMediaOp, package: String) {}
}

@MainActor
private final class ComposeHandle: PauseTimerHandle {
    var cancelled = false
    func cancel() { cancelled = true }
}

/// Timers on a clock the test moves by hand.
@MainActor
private final class ComposeTimers: PauseTimers {
    private struct Entry {
        var due: Double
        var action: @MainActor () -> Void
        var handle: ComposeHandle
    }
    var now = 1_000.0
    private var entries: [Entry] = []

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle {
        let handle = ComposeHandle()
        entries.append(Entry(due: now + seconds, action: action, handle: handle))
        return handle
    }

    func keepScheduled(named name: String) -> any PauseTimerHandle { ComposeHandle() }

    func advance(by seconds: Double) {
        let target = now + seconds
        while let next = entries.filter({ !$0.handle.cancelled && $0.due <= target }).min(by: { $0.due < $1.due }) {
            now = max(now, next.due)
            entries.removeAll { $0.handle === next.handle }
            next.action()
        }
        now = target
    }
}

@MainActor
private final class ComposeSettings {
    var mode = BackgroundMode.pictureInPicture
    var window = BackgroundWindowState.possible
}

@MainActor
private struct Rig {
    let controller: PauseController
    let effects: ComposePauseFake
    let timers: ComposeTimers
    let settings: ComposeSettings
    let log: ComposeLog
    private let scratch: ScratchDirectory

    init(composes: Bool = true) throws {
        log = ComposeLog()
        effects = ComposePauseFake(log)
        effects.composes = composes
        timers = ComposeTimers()
        settings = ComposeSettings()
        scratch = try ScratchDirectory("andarium-pip-compose-")
        let settings = settings
        let timers = timers
        controller = PauseController(
            effects: effects, marker: PauseMarker(url: scratch.url.appendingPathComponent("pause.json")),
            spaceWait: { _ in },
            media: MediaBackground(
                effects: ComposeMediaFake(log), timers: timers, mode: { settings.mode },
                run: { MediaRunConditions() }, window: { settings.window }, callActive: { false },
                now: { timers.now }))
        controller.guestDidStart()
    }

    var calls: [String] { log.calls }
    func clearCalls() { log.calls.removeAll() }

    /// Past the composition's lead, and short of the window's own budget.
    func passTheLead() { timers.advance(by: PauseController.compositionLead + 0.1) }
}

@MainActor
struct PictureInPictureCompositionTests {
    @Test func aGuestKeptForTheWindowComposesItsWholeDisplayAndItsGPUIsHeldAfterTheLead() throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        #expect(rig.controller.phase == .pictureInPicture)
        #expect(rig.calls == ["compose(true)", "flush-wait"])
        rig.clearCalls()
        rig.timers.advance(by: PauseController.compositionLead - 0.1)
        #expect(rig.calls.isEmpty)
        rig.timers.advance(by: 0.2)
        #expect(rig.calls == ["hold"])
    }

    @Test func aGuestThatCannotComposeItsWholeDisplayHasItsGPUHeldAtTheEdge() throws {
        let rig = try Rig(composes: false)
        rig.controller.didEnterBackground()
        #expect(rig.calls == ["compose(true)", "hold", "flush-wait"])
        rig.clearCalls()
        rig.passTheLead()
        #expect(rig.calls.isEmpty)
        // Nothing was composed, so the return gives nothing back.
        rig.controller.willEnterForeground()
        #expect(!rig.calls.contains("compose(false)"))
    }

    @Test func aWindowThatShowsBeforeTheLeadHoldsNothing() throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        rig.controller.windowDidStart()
        rig.passTheLead()
        #expect(!rig.calls.contains("hold"))
        #expect(!rig.calls.contains("release"))
        #expect(rig.controller.phase == .pictureInPicture)
    }

    @Test func aWindowThatIsUpAtTheEdgeHoldsNothing() throws {
        let rig = try Rig()
        rig.settings.window = .active
        rig.controller.didEnterBackground()
        rig.passTheLead()
        #expect(rig.calls.first == "compose(true)")
        #expect(!rig.calls.contains("hold"))
        #expect(!rig.calls.contains("release"))
    }

    @Test func aWindowThatFailsBeforeTheLeadHoldsTheGPUBeforeTheGuestIsPaused() throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        rig.clearCalls()
        rig.controller.windowDidFailToStart()
        let hold = try #require(rig.calls.firstIndex(of: "hold"))
        let quiesce = try #require(rig.calls.firstIndex { $0.hasPrefix("quiesce") })
        #expect(hold < quiesce)
        rig.passTheLead()
        #expect(rig.calls.filter { $0 == "hold" }.count == 1)
        #expect(rig.controller.phase == .paused)
    }

    @Test func theReturnReleasesTheHoldAndGivesTheVideoBack() throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        rig.passTheLead()
        rig.clearCalls()
        rig.controller.willEnterForeground()
        #expect(rig.calls.contains("release"))
        #expect(rig.calls.last == "compose(false)")
        #expect(rig.controller.phase == .foreground)
    }

    @Test func aReturnBeforeTheLeadWithdrawsTheHold() throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        rig.clearCalls()
        rig.controller.willEnterForeground()
        rig.passTheLead()
        #expect(!rig.calls.contains("hold"))
        #expect(!rig.calls.contains("release"))
        #expect(rig.calls.contains("compose(false)"))
    }

    @Test func aGuestThatIsPausedAtTheEdgeComposesNothing() throws {
        let rig = try Rig()
        rig.settings.mode = .pause
        rig.controller.didEnterBackground()
        rig.controller.willEnterForeground()
        #expect(!rig.calls.contains { $0.hasPrefix("compose") })
    }

    @Test func aGuestThatEndsBehindTheWindowIsHeldNoMoreAndToldNothing() throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        rig.controller.guestDidEnd()
        rig.clearCalls()
        rig.passTheLead()
        rig.controller.willEnterForeground()
        #expect(!rig.calls.contains("hold"))
        #expect(!rig.calls.contains("compose(false)"))
    }
}

struct PictureInPictureOfferTests {
    @Test func theWindowIsOfferedWhileMediaPlaysOrVideoShows() {
        var offer = PictureInPictureOffer()
        offer.sessionPlays = true
        #expect(!offer.offers)
        offer.guestRunning = true
        #expect(offer.offers)
        offer.sessionPlays = false
        #expect(!offer.offers)
        offer.soundPlays = true
        #expect(offer.offers && offer.soundOrMedia)
        offer.soundPlays = false
        offer.videoShown = true
        #expect(offer.offers && !offer.soundOrMedia)
        offer.pausedForSpace = true
        #expect(!offer.offers)
    }

    @Test func aSessionPlaysWhilePlayingOrBuffering() {
        #expect(PictureInPictureOffer.plays(.playing))
        #expect(PictureInPictureOffer.plays(.buffering))
        #expect(!PictureInPictureOffer.plays(.paused))
        #expect(!PictureInPictureOffer.plays(.stopped))
        #expect(!PictureInPictureOffer.plays(nil))
    }
}
