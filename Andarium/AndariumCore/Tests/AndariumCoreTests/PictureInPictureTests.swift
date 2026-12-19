// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

/// The runtime as the window's policy uses it, by the calls made in order.
@MainActor
private final class WindowEffects: PauseEffects {
    var calls: [String] = []
    /// Whether the guest can be told to compose its whole display.
    var composes = true

    func holdGuestGPU() { calls.append("hold") }
    func releaseGuestGPU() { calls.append("release") }
    func flushGuest(until deadline: DispatchTime?) { calls.append(deadline == nil ? "flush" : "flush-wait") }
    func quiesceGuest(reason: String, until deadline: DispatchTime?) {
        calls.append("quiesce(\(reason))")
    }
    func composeWholeDisplay(_ on: Bool) -> Bool {
        calls.append("compose(\(on))")
        return composes
    }
    func setPageCacheTrimming(_ on: Bool) { calls.append("trim(\(on))") }
    func setBackgroundThrottle(_ on: Bool) { calls.append("throttle(\(on))") }
    func keepScheduled(_ on: Bool) { calls.append("keep(\(on))") }
    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        calls.append("resume")
        finished()
    }
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) { finished() }
    func guestProcessorTime() async -> UInt64? { nil }

    /// The calls since the last look.
    func take() -> [String] {
        defer { calls.removeAll() }
        return calls
    }
}

@MainActor
private final class FakeWindow: BackgroundWindow {
    var state = BackgroundWindowState.possible
    var closes = 0
    func close() {
        closes += 1
        state = .none
    }
}

/// The policy's waits, which run out only when the test says so.
@MainActor
private final class Waits {
    private var waiting: [(duration: Duration, resume: CheckedContinuation<Void, Never>)] = []

    func wait(_ duration: Duration) async {
        await withCheckedContinuation { waiting.append((duration, $0)) }
    }

    /// Ends every wait of `duration` and lets what followed it run.
    func pass(_ duration: Duration) async {
        // What was started has reached its wait first.
        await Self.settle()
        let due = waiting.filter { $0.duration == duration }
        waiting.removeAll { $0.duration == duration }
        for wait in due { wait.resume.resume() }
        await Self.settle()
    }

    static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
private struct Rig {
    let controller: PauseController
    let effects: WindowEffects
    let window: FakeWindow
    let waits: Waits

    init(state: BackgroundWindowState = .possible) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-window-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let waits = Waits()
        effects = WindowEffects()
        controller = PauseController(
            effects: effects, marker: PauseMarker(url: directory.appendingPathComponent("pause.json")),
            spaceWait: { _ in }, holdWait: { await waits.wait($0) })
        window = FakeWindow()
        window.state = state
        controller.window = window
        self.waits = waits
        controller.guestDidStart()
    }

    /// Leaves with the window possible and lets iOS show it.
    func intoTheWindow() async {
        controller.didEnterBackground()
        await Waits.settle()
        window.state = .active
        #expect(controller.windowDidStart())
        _ = effects.take()
    }
}

@MainActor
struct PictureInPicturePolicyTests {
    @Test func aGuestWhoseWindowCanShowRunsOnAndItsGPUIsHeldAfterTheLead() async throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        #expect(rig.effects.take() == ["compose(true)", "keep(true)", "flush"])
        #expect(rig.controller.phase == .awaitingWindow)
        #expect(rig.controller.keepsGuestRunning)
        await rig.waits.pass(PauseController.compositionLead)
        #expect(rig.effects.take() == ["hold"])
        // iOS shows the window: the GPU is iOS's to keep for it.
        #expect(rig.controller.windowDidStart())
        #expect(rig.effects.take() == ["keep(false)", "release", "trim(true)", "throttle(true)"])
        #expect(rig.controller.phase == .window)
        #expect(rig.controller.isThrottled && rig.controller.isTrimmed)
    }

    @Test func aGuestThatCannotComposeItsWholeDisplayHasItsGPUHeldAtTheEdge() async throws {
        let rig = try Rig()
        rig.effects.composes = false
        rig.controller.didEnterBackground()
        #expect(rig.effects.take() == ["compose(true)", "keep(true)", "flush", "hold"])
        await rig.waits.pass(PauseController.compositionLead)
        #expect(rig.effects.take().isEmpty)
        // Its return tells it nothing of a composition it never began.
        rig.controller.willEnterForeground()
        #expect(rig.effects.take() == ["keep(false)", "release"])
    }

    @Test func aWindowThatShowsBeforeTheLeadHoldsNothing() async throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        _ = rig.effects.take()
        rig.controller.windowDidStart()
        #expect(rig.effects.take() == ["keep(false)", "trim(true)", "throttle(true)"])
        await rig.waits.pass(PauseController.compositionLead)
        await rig.waits.pass(PauseController.windowStartBudget)
        #expect(rig.effects.take().isEmpty)
        #expect(rig.controller.phase == .window)
    }

    @Test func aWindowThatDoesNotShowInTimePausesTheGuestAndALateOneIsRefused() async throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        await rig.waits.pass(PauseController.compositionLead)
        _ = rig.effects.take()
        await rig.waits.pass(PauseController.windowStartBudget)
        #expect(rig.effects.take() == ["keep(false)", "quiesce(background)"])
        #expect(rig.controller.phase == .paused)
        #expect(!rig.controller.windowDidStart())
        // Back in front, the guest gets its GPU and its video again, then runs.
        rig.controller.willEnterForeground()
        #expect(rig.effects.take() == ["release", "compose(false)", "resume"])
        #expect(rig.controller.phase == .foreground)
    }

    @Test func aWindowIOSRefusesPausesTheGuestAtOnce() async throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        _ = rig.effects.take()
        rig.controller.windowDidFailToStart()
        // The hold that waited for its lead lands before the guest is paused.
        #expect(rig.effects.take() == ["keep(false)", "hold", "quiesce(background)"])
        await rig.waits.pass(PauseController.compositionLead)
        await rig.waits.pass(PauseController.windowStartBudget)
        #expect(rig.effects.take().isEmpty)
    }

    @Test func closingTheWindowPausesTheGuest() async throws {
        let rig = try Rig()
        await rig.intoTheWindow()
        rig.controller.windowDidStop()
        #expect(rig.effects.take() == ["throttle(false)", "trim(false)", "hold", "quiesce(background)"])
        #expect(rig.controller.phase == .paused)
        #expect(rig.window.closes == 0)
        rig.controller.willEnterForeground()
        #expect(rig.effects.take() == ["release", "compose(false)", "resume"])
    }

    @Test func aWindowStoppedInFrontChangesNothing() async throws {
        let rig = try Rig(state: .active)
        rig.controller.windowDidStop()
        #expect(rig.effects.take().isEmpty)
        // Back in front, a window that is still up has done its work.
        rig.controller.didBecomeActive()
        #expect(rig.window.closes == 1)
    }

    @Test func theVCPUsRunAtFullSpeedWhileSoundPlays() async throws {
        let rig = try Rig()
        rig.controller.soundChanged(playing: true)
        rig.controller.didEnterBackground()
        _ = rig.effects.take()
        rig.controller.windowDidStart()
        #expect(rig.effects.take() == ["keep(false)", "trim(true)"])
        #expect(!rig.controller.isThrottled)
        rig.controller.soundChanged(playing: false)
        #expect(rig.effects.take() == ["throttle(true)"])
        rig.controller.soundChanged(playing: true)
        #expect(rig.effects.take() == ["throttle(false)"])
        rig.controller.soundChanged(playing: true)
        #expect(rig.effects.take().isEmpty)
    }

    @Test func soundChangesNothingInFront() throws {
        let rig = try Rig()
        rig.controller.soundChanged(playing: false)
        rig.controller.soundChanged(playing: true)
        #expect(rig.effects.take().isEmpty)
    }

    @Test func aReturnEndsTheStayAndGivesTheVideoBack() async throws {
        let rig = try Rig()
        await rig.intoTheWindow()
        rig.controller.willEnterForeground()
        // The window released the GPU already, and the guest never paused.
        #expect(rig.effects.take() == ["throttle(false)", "trim(false)", "compose(false)"])
        #expect(rig.controller.phase == .foreground)
        #expect(rig.controller.guestIsAwake)
        await rig.waits.pass(PauseController.keptWriteBack)
        #expect(rig.effects.take().isEmpty)
    }

    @Test func aReturnBeforeTheWindowShowsReleasesWhatTheEdgeHeld() async throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        await rig.waits.pass(PauseController.compositionLead)
        _ = rig.effects.take()
        rig.controller.willEnterForeground()
        #expect(rig.effects.take() == ["keep(false)", "release", "compose(false)"])
        await rig.waits.pass(PauseController.windowStartBudget)
        #expect(rig.effects.take().isEmpty)
        #expect(rig.controller.phase == .foreground)
    }

    @Test func theStorageIsWrittenBackEveryMinuteWhileTheWindowShows() async throws {
        let rig = try Rig()
        await rig.intoTheWindow()
        await rig.waits.pass(PauseController.keptWriteBack)
        #expect(rig.effects.take() == ["flush"])
        await rig.waits.pass(PauseController.keptWriteBack)
        #expect(rig.effects.take() == ["flush"])
        rig.controller.windowDidStop()
        _ = rig.effects.take()
        await rig.waits.pass(PauseController.keptWriteBack)
        #expect(rig.effects.take().isEmpty)
    }

    @Test func anInterruptionPausesAKeptGuestAndClosesItsWindow() async throws {
        let rig = try Rig()
        await rig.intoTheWindow()
        rig.controller.audioInterruptionBegan()
        #expect(rig.effects.take() == ["throttle(false)", "trim(false)", "hold", "quiesce(background)"])
        #expect(rig.window.closes == 1)
        #expect(rig.controller.phase == .paused)
        // Its window's stop, which follows, changes nothing more.
        rig.controller.windowDidStop()
        #expect(rig.effects.take().isEmpty)
    }

    @Test func anInterruptionThatStandsAtTheEdgeKeepsNoGuest() throws {
        let rig = try Rig()
        rig.controller.audioInterruptionBegan()
        rig.controller.didEnterBackground()
        #expect(rig.effects.take() == ["hold", "quiesce(background)"])
        rig.controller.willEnterForeground()
        rig.controller.audioInterruptionEnded()
        _ = rig.effects.take()
        rig.controller.didEnterBackground()
        #expect(rig.controller.phase == .awaitingWindow)
    }

    @Test func aConnectedCallKeepsNoGuest() throws {
        let rig = try Rig()
        rig.controller.callConnected = { true }
        rig.controller.didEnterBackground()
        #expect(rig.effects.take() == ["hold", "quiesce(background)"])
    }

    @Test func aLostRouteWhileWaitingForTheWindowPausesTheGuest() async throws {
        let rig = try Rig()
        rig.controller.didEnterBackground()
        _ = rig.effects.take()
        rig.controller.audioRouteLost()
        #expect(rig.effects.take() == ["keep(false)", "hold", "quiesce(background)"])
        #expect(rig.window.closes == 1)
        // In front, a lost route keeps nothing that is not kept.
        rig.controller.willEnterForeground()
        _ = rig.effects.take()
        rig.controller.audioRouteLost()
        #expect(rig.effects.take().isEmpty)
    }

    @Test func aWindowThatCannotShowPausesTheGuestAsBefore() throws {
        let rig = try Rig(state: .none)
        rig.controller.didEnterBackground()
        #expect(rig.effects.take() == ["hold", "quiesce(background)"])
        #expect(rig.controller.phase == .paused)
    }

    @Test func aWindowThatIsUpAlreadyKeepsTheGuestWithoutAHold() async throws {
        let rig = try Rig(state: .active)
        rig.controller.didEnterBackground()
        #expect(rig.effects.take() == ["compose(true)", "flush", "trim(true)", "throttle(true)"])
        #expect(rig.controller.phase == .window)
    }

    @Test func aGuestPausedForSpaceIsNotKept() async throws {
        let rig = try Rig()
        #expect(rig.controller.beginSpacePause())
        rig.controller.didEnterBackground()
        #expect(rig.effects.take() == ["hold"])
        #expect(rig.controller.phase == .paused)
    }

    @Test func aGuestThatEndsBehindTheWindowEndsTheStay() async throws {
        let rig = try Rig()
        await rig.intoTheWindow()
        rig.controller.guestDidEnd()
        #expect(rig.controller.phase == .paused)
        #expect(!rig.controller.isThrottled && !rig.controller.isTrimmed)
        rig.controller.willEnterForeground()
        #expect(rig.effects.take().isEmpty)
    }

    @Test func thePhaseChangesAreTold() async throws {
        let rig = try Rig()
        var phases: [PauseController.Phase] = []
        rig.controller.onPhaseChange = { [controller = rig.controller] in phases.append(controller.phase) }
        await rig.intoTheWindow()
        rig.controller.willEnterForeground()
        #expect(phases == [.awaitingWindow, .window, .foreground])
    }
}

/// When the policy holds the process's audio session active, so that Andarium
/// stays the device's Now Playing application with no guest sound playing.
@MainActor
struct AudioSessionHoldTests {
    /// The hold changes the policy told, from the guest's start on.
    @MainActor
    private final class Holds {
        var told: [PauseController.AudioSessionHold] = []

        /// The changes since the last look.
        func callAsFunction() -> [PauseController.AudioSessionHold] {
            defer { told.removeAll() }
            return told
        }
    }

    private static func rig(state: BackgroundWindowState = .possible) throws -> (Rig, Holds) {
        let rig = try Rig(state: state)
        let holds = Holds()
        rig.controller.onAudioSessionHoldChange = { holds.told.append($0) }
        return (rig, holds)
    }

    @Test func aGuestKeptForTheWindowHoldsTheSessionUntilItIsPaused() async throws {
        let (rig, holds) = try Self.rig()
        #expect(rig.controller.audioSessionHold == .off)
        // Armed: iOS has yet to show the window.
        rig.controller.didEnterBackground()
        #expect(holds() == [.window])
        rig.controller.windowDidStart()
        #expect(holds().isEmpty)
        #expect(rig.controller.audioSessionHold == .window)
        // The window's close pauses the guest, which holds nothing.
        rig.controller.windowDidStop()
        #expect(holds() == [.off])
        rig.controller.willEnterForeground()
        #expect(holds().isEmpty)
    }

    @Test func aPausedMediaSessionHoldsTheSessionInFront() throws {
        let (rig, holds) = try Self.rig()
        rig.controller.mediaSessionChanged(.playing)
        #expect(holds().isEmpty)
        rig.controller.mediaSessionChanged(.paused)
        #expect(holds() == [.pausedMedia])
        rig.controller.mediaSessionChanged(.paused)
        #expect(holds().isEmpty)
        rig.controller.mediaSessionChanged(.playing)
        #expect(holds() == [.off])
        rig.controller.mediaSessionChanged(.paused)
        rig.controller.mediaSessionChanged(.stopped)
        #expect(holds() == [.pausedMedia, .off])
        // The session ends.
        rig.controller.mediaSessionChanged(.paused)
        rig.controller.mediaSessionChanged(nil)
        #expect(holds() == [.pausedMedia, .off])
    }

    @Test func aGuestPausedAtTheEdgeLetsTheSessionGo() throws {
        let (rig, holds) = try Self.rig(state: .none)
        rig.controller.mediaSessionChanged(.paused)
        rig.controller.didEnterBackground()
        #expect(holds() == [.pausedMedia, .off])
        // Back in front, the guest runs and its media is still paused.
        rig.controller.willEnterForeground()
        #expect(holds() == [.pausedMedia])
    }

    @Test func mediaPausedBehindTheWindowKeepsTheHoldAndTheReturnFollowsTheMedia() async throws {
        let (rig, holds) = try Self.rig()
        rig.controller.mediaSessionChanged(.playing)
        await rig.intoTheWindow()
        #expect(holds() == [.window])
        // Paused from Control Center: the window still holds it.
        rig.controller.mediaSessionChanged(.paused)
        #expect(holds().isEmpty)
        rig.controller.willEnterForeground()
        #expect(holds() == [.pausedMedia])
        rig.controller.mediaSessionChanged(.playing)
        #expect(holds() == [.off])
    }

    @Test func aWindowThatDoesNotShowInTimeLetsTheSessionGo() async throws {
        let (rig, holds) = try Self.rig()
        rig.controller.didEnterBackground()
        await rig.waits.pass(PauseController.compositionLead)
        await rig.waits.pass(PauseController.windowStartBudget)
        #expect(holds() == [.window, .off])
        #expect(rig.controller.phase == .paused)
    }

    @Test func anInterruptionBehindTheWindowLetsTheSessionGo() async throws {
        let (rig, holds) = try Self.rig()
        await rig.intoTheWindow()
        rig.controller.audioInterruptionBegan()
        #expect(holds() == [.window, .off])
    }

    @Test func theHoldEndsWithTheGuestAndItsMediaSession() async throws {
        let (rig, holds) = try Self.rig()
        rig.controller.mediaSessionChanged(.paused)
        await rig.intoTheWindow()
        #expect(holds() == [.pausedMedia, .window])
        rig.controller.guestDidEnd()
        #expect(holds() == [.off])
        rig.controller.willEnterForeground()
        // The next run starts with no media session.
        rig.controller.guestDidStart()
        #expect(holds().isEmpty)
        #expect(rig.controller.audioSessionHold == .off)
    }

    @Test func aGuestPausedForSpaceLetsTheSessionGo() throws {
        let (rig, holds) = try Self.rig()
        rig.controller.mediaSessionChanged(.paused)
        #expect(rig.controller.beginSpacePause())
        #expect(holds() == [.pausedMedia, .off])
        #expect(rig.controller.resumeFromSpacePause {})
        #expect(holds() == [.pausedMedia])
    }

    @Test func aGuestThatCouldNotBePausedForSpaceHoldsItAgain() async throws {
        let (rig, holds) = try Self.rig()
        rig.controller.mediaSessionChanged(.paused)
        #expect(rig.controller.beginSpacePause())
        // The rig's guest has no processor time to read: it never holds still.
        #expect(await rig.controller.settleSpacePause() == .running)
        #expect(holds() == [.pausedMedia, .off, .pausedMedia])
    }

    @Test func aTerminatingGuestLetsTheSessionGo() throws {
        let (rig, holds) = try Self.rig()
        rig.controller.mediaSessionChanged(.paused)
        rig.controller.willTerminate()
        #expect(holds() == [.pausedMedia, .off])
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
