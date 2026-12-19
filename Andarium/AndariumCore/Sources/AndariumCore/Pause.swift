// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// A file that outlives the process and says Andarium was out of the
/// foreground, with a guest paused, when it ended.
///
/// iOS can end a suspended application without running any of its code, and
/// the guest it hosted is then gone: the next launch boots it again. The
/// application cannot observe that ending, so it records the edge it can
/// observe: written as the guest pauses, removed once the application is back
/// in the foreground and the guest runs again, or when it will terminate on
/// its own account. A marker found at launch therefore means the previous
/// process ended while paused.
public struct PauseMarker: Sendable {
    struct Record: Codable, Equatable {
        var pausedAt: Date
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Records that the guest paused at `date`. Returns whether the marker
    /// reached storage.
    @discardableResult
    public func arm(at date: Date = Date()) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(Record(pausedAt: date)).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public func disarm() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Whether a previous process left the marker, removed so that it is
    /// reported once. A file that cannot be read still counts.
    public func consume() -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        disarm()
        return true
    }
}

/// What pausing the guest does to the runtime, behind one seam so the policy
/// is tested without it. The runtime calls run on a serial queue the
/// application owns, in the order asked.
@MainActor
public protocol PauseEffects: SpacePauseEffects {
    /// Holds every guest GPU request: iOS revokes the host GPU a few seconds
    /// after the application leaves the foreground, and a request that
    /// reaches it then makes the guest's Vulkan device lost for good. A camera
    /// video the guest runs ends first, and the call waits (bounded) until the
    /// guest has stopped it, so what it takes counts against the edge's
    /// budget.
    func holdGuestGPU()
    func releaseGuestGPU()
    /// Writes the guest's storage back and leaves it running. Waits for the
    /// write-back until `deadline`, or not at all when it is nil.
    func flushGuest(until deadline: DispatchTime?)
    /// Writes the guest's storage back and suspends it.
    func quiesceGuest(reason: String, until deadline: DispatchTime?)
    /// Has the guest compose every layer of its display itself, the
    /// hardware-decoded video the device otherwise shows on its own included,
    /// so that the runtime's copy of the display, which the window shows, has
    /// all of it; false gives the video back to the device. Returns whether the
    /// guest was told: one that cannot be leaves its video to the device.
    @discardableResult
    func composeWholeDisplay(_ on: Bool) -> Bool
    /// Turns the guest's page-cache trimming on or off.
    func setPageCacheTrimming(_ on: Bool)
    /// Moves the guest's vCPUs to the system's background priority, or back.
    func setBackgroundThrottle(_ on: Bool)
    /// Keeps the process scheduled while the policy waits for iOS to show the
    /// window, or lets it go.
    func keepScheduled(_ on: Bool)
}

/// What the Picture in Picture window says of itself as the application
/// leaves: iOS will not show it, will as the application leaves, or shows it.
public enum BackgroundWindowState: Equatable, Sendable {
    case none, possible, active
}

/// The window that keeps the guest running behind the edge, as the policy
/// sees it.
@MainActor
public protocol BackgroundWindow: AnyObject {
    var state: BackgroundWindowState { get }
    func close()
}

/// Decides what happens to the guest at each lifecycle edge. A guest runs in
/// the foreground, and behind it only for the Picture in Picture window of its
/// whole display, which the application offers while Android plays media or
/// shows video (`PictureInPictureOffer`): a guest whose window can show is kept
/// running at the edge, with its GPU held until iOS shows the window and its
/// page cache trimmed and its vCPUs at background priority while the window
/// shows and no sound plays. Every other edge pauses the guest, and so do the
/// window's close, a window that does not show within `windowStartBudget`, an
/// audio interruption (a call) and the loss of the audio route. The edge holds
/// the GPU first and releases it only once the guest is running again (for the
/// window, once iOS shows it: iOS keeps the GPU and the process for a shown
/// window), which keeps the GPU safe. The edge's budget starts with the edge:
/// the hold is part of it, and the write-back gets what the hold leaves.
///
/// A guest can also be paused in the foreground, for want of space on the
/// device (`RunSpace`). It stays paused until the person resumes it: a
/// lifecycle edge never wakes it, and none writes its storage again, because
/// writing it back would end the suspension.
///
/// The policy also says when the process's audio session is held active while
/// no guest sound needs it (`audioSessionHold`), since an inactive session
/// takes Andarium out of the device's Now Playing.
@MainActor
public final class PauseController {
    public enum Phase: Equatable, Sendable {
        case foreground
        /// Out of the foreground with the guest paused.
        case paused
        /// Out of the foreground with the guest running for the window, which
        /// iOS has yet to show: its GPU is held.
        case awaitingWindow
        /// Out of the foreground with the guest running behind the window iOS
        /// shows: its GPU is released, its page cache trimmed, and its vCPUs at
        /// background priority while no sound plays.
        case window
    }

    /// Why the process's audio session is held active while no guest sound
    /// needs it: Andarium is still the device's Now Playing application for a
    /// guest that runs, and an inactive session would take it out, with the
    /// remote Play that would resume the guest's media.
    public enum AudioSessionHold: String, Equatable, Sendable {
        case off
        /// The guest runs behind the edge for the window, armed or shown.
        case window = "picture in picture"
        /// The guest's media session, as Now Playing shows it, is paused.
        case pausedMedia = "media paused"
    }

    /// What an edge's own work may take: the watchdog answers to the edge
    /// handler as a whole.
    public nonisolated static let edgeBudget = DispatchTimeInterval.seconds(4)
    /// How long iOS gets to show the window before the guest is paused: it
    /// starts it about a second and a half after the application leaves.
    public nonisolated static let windowStartBudget = Duration.seconds(3)
    /// How long the GPU hold of a kept guest follows the edge when the guest was
    /// told to compose its whole display: its compositor's frames that bring
    /// the video into the display need the GPU. iOS first denies it 2.7 s
    /// after the edge at the earliest.
    public nonisolated static let compositionLead = Duration.milliseconds(300)
    /// How often a guest that runs behind the window writes its storage back,
    /// in case iOS ends the process.
    public nonisolated static let keptWriteBack = Duration.seconds(60)

    public private(set) var phase = Phase.foreground
    /// The guest runs behind the edge for the window.
    public var keepsGuestRunning: Bool { phase == .awaitingWindow || phase == .window }
    public var isPausedForSpace: Bool { space.isPaused }
    /// Whether the guest's vCPUs run at the system's background priority.
    public private(set) var isThrottled = false
    /// Whether the guest's page cache is trimmed.
    public private(set) var isTrimmed = false
    /// The guest can be asked something: the application is in the
    /// foreground and no resume is still under way. Opening a connection to a
    /// guest that is being resumed races a frozen kernel.
    public var guestIsAwake: Bool { phase == .foreground && resumesInFlight == 0 && !guestPaused }
    /// Runs when a resume has finished and the guest can be asked something
    /// again: whoever put work off for want of an awake guest does it now.
    public var onGuestAwake: (@MainActor () -> Void)?
    /// Runs when the phase changed: the window is armed for as long as the
    /// guest is kept for it.
    public var onPhaseChange: (@MainActor () -> Void)?
    /// Held while a guest runs, not paused, and either is kept for the window
    /// or has its media session paused; `off` otherwise.
    public private(set) var audioSessionHold = AudioSessionHold.off
    /// Runs when `audioSessionHold` changed.
    public var onAudioSessionHoldChange: (@MainActor (AudioSessionHold) -> Void)?
    /// The window the guest is kept running for; none keeps no guest.
    public weak var window: (any BackgroundWindow)?
    /// Whether the system says a call is connected now, asked at the edge; nil
    /// where it cannot say.
    public var callConnected: @MainActor () -> Bool? = { nil }
    private let effects: any PauseEffects
    private let marker: PauseMarker
    /// Stops while the guest is paused, so timers on the guest's running time
    /// (the adb operations') do not run out meanwhile.
    private let runClock: GuestRunClock?
    private var guestRunning = false
    private var gpuHeld = false
    private var guestPaused = false
    /// The guest was told to compose its whole display, and not yet told to
    /// stop.
    private var composing = false
    /// Sound reaches the output, or Android's media plays.
    private var soundPlays = false
    /// The guest's media session, as Now Playing shows it, is paused.
    private var mediaPaused = false
    /// An audio interruption began and has not ended: no guest is kept for the
    /// window while it stands.
    private var interrupted = false
    /// Counts the stays behind the edge: what a stay waits for belongs to it.
    private var stay = 0
    private let holdWait: (Duration) async -> Void
    /// The guest paused for want of space, which only the person ends.
    private let space: SpacePauser
    private var inForeground = true
    /// Resumes that have started and not returned.
    private var resumesInFlight = 0

    /// `spaceWait` is how the confirmation of a pause for space waits between
    /// its readings (`SpacePauser`), and `holdWait` how the policy waits for
    /// the window and the GPU hold: real time unless a test says otherwise.
    public init(
        effects: any PauseEffects, marker: PauseMarker, runClock: GuestRunClock? = nil,
        spaceWait: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        holdWait: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.effects = effects
        self.marker = marker
        self.runClock = runClock
        self.holdWait = holdWait
        space = SpacePauser(effects: effects, wait: spaceWait)
    }

    /// The runtime is running a guest. A guest not yet running when the
    /// application leaves the foreground is not paused, because nothing of it
    /// exists to pause; the runtime itself is only started in the foreground.
    public func guestDidStart() {
        guestRunning = true
        syncAudioSessionHold()
    }

    public func guestDidEnd() {
        guestRunning = false
        // A stay ends with its guest: nothing runs behind the window, and the
        // trim and the throttle went with the guest.
        if keepsGuestRunning {
            stay += 1
            if phase == .awaitingWindow { effects.keepScheduled(false) }
            isTrimmed = false
            isThrottled = false
            setPhase(.paused)
        }
        composing = false
        // The pause went with the guest: nothing is left to resume.
        if space.isPaused {
            space.end()
            guestPaused = false
            if resumesInFlight == 0 { runClock?.resume() }
        }
        // So did its media session.
        mediaPaused = false
        syncAudioSessionHold()
    }

    /// Focus is lost but the process runs on: storage is written back and
    /// the guest keeps running, because stalling a user about to come straight
    /// back helps nothing.
    public func willResignActive() {
        guard guestRunning, phase == .foreground, !guestPaused else { return }
        effects.flushGuest(until: nil)
    }

    public func didEnterBackground() {
        inForeground = false
        guard guestRunning, phase == .foreground else { return }
        marker.arm()
        if let window, !guestPaused, !space.isPaused, !interrupted, callConnected() != true {
            switch window.state {
            case .active:
                // iOS shows the window already, and keeps the GPU for it.
                composing = effects.composeWholeDisplay(true)
                effects.flushGuest(until: nil)
                stay += 1
                enterWindow()
                return
            case .possible:
                keepForWindow()
                return
            case .none:
                break
            }
        }
        let deadline = DispatchTime.now() + Self.edgeBudget
        effects.holdGuestGPU()
        gpuHeld = true
        // A guest already paused for space has written everything back and
        // is suspended, and stays resident, because the image a hibernation
        // would write is what the device is short of: only the application's
        // own state needs saying.
        if !space.isPaused { suspendForBackground(until: deadline) }
        setPhase(.paused)
    }

    /// The edge of a guest kept for a window iOS is about to show. The guest
    /// is told to compose its whole display, its storage is written back off
    /// the main actor, and its GPU is held: after `compositionLead` when the
    /// guest was told, so that the frames that bring its video into the
    /// display are drawn, and at once otherwise. The window has
    /// `windowStartBudget` from the edge to show.
    private func keepForWindow() {
        stay += 1
        let current = stay
        composing = effects.composeWholeDisplay(true)
        effects.keepScheduled(true)
        effects.flushGuest(until: nil)
        setPhase(.awaitingWindow)
        if composing {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.holdWait(Self.compositionLead)
                guard self.stay == current, self.phase == .awaitingWindow else { return }
                self.holdGPUOutOfTheForeground()
            }
        } else {
            holdGPUOutOfTheForeground()
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.holdWait(Self.windowStartBudget)
            guard self.stay == current, self.phase == .awaitingWindow else { return }
            self.endStay(reason: "picture in picture did not start")
        }
    }

    /// The window is up: iOS keeps the GPU and the process for it, so the GPU
    /// is released, and the guest runs with its page cache trimmed, at
    /// background priority while no sound plays. Its storage is written back
    /// every `keptWriteBack`.
    private func enterWindow() {
        if gpuHeld {
            effects.releaseGuestGPU()
            gpuHeld = false
        }
        effects.setPageCacheTrimming(true)
        isTrimmed = true
        setPhase(.window)
        syncThrottle()
        let current = stay
        Task { @MainActor [weak self] in
            while true {
                guard let self else { return }
                await self.holdWait(Self.keptWriteBack)
                guard self.stay == current, self.phase == .window else { return }
                self.effects.flushGuest(until: nil)
            }
        }
    }

    // MARK: The window

    /// The window is on screen. Returns whether the policy takes it: false once
    /// the stay it was for has ended (the guest is paused behind the edge), and
    /// the window is then closed.
    @discardableResult
    public func windowDidStart() -> Bool {
        switch phase {
        case .awaitingWindow:
            effects.keepScheduled(false)
            enterWindow()
            return true
        case .paused:
            return false
        case .foreground, .window:
            return true
        }
    }

    /// iOS would not show the window.
    public func windowDidFailToStart() {
        guard phase == .awaitingWindow else { return }
        endStay(reason: "picture in picture did not start")
    }

    /// The person closed the window. In the foreground that changes nothing;
    /// behind the edge nothing keeps the process running any more.
    public func windowDidStop() {
        switch phase {
        case .awaitingWindow:
            endStay(reason: "picture in picture did not start")
        case .window:
            endStay(reason: "picture in picture closed")
        case .foreground, .paused:
            break
        }
    }

    /// The application is active again: a window that is still up has done
    /// its work.
    public func didBecomeActive() {
        guard phase == .foreground, window?.state == .active else { return }
        window?.close()
    }

    // MARK: Sound and the audio session

    /// Whether sound reaches the output, or Android's media plays: the vCPUs of
    /// a guest behind the window run at full speed while it does.
    public func soundChanged(playing: Bool) {
        soundPlays = playing
        syncThrottle()
    }

    /// The guest's media session as Now Playing shows it, nil for none: a
    /// paused one holds the audio session, so that its Play reaches Andarium.
    public func mediaSessionChanged(_ state: HostServicesMessage.NowPlaying.State?) {
        mediaPaused = state == .paused
        syncAudioSessionHold()
    }

    /// An audio interruption began (a call): a kept guest is paused, and none
    /// is kept until it ends.
    public func audioInterruptionBegan() {
        interrupted = true
        if keepsGuestRunning { endStay(reason: "audio interrupted", closesWindow: true) }
    }

    public func audioInterruptionEnded() {
        interrupted = false
    }

    /// The audio route's device went away (headphones out): a kept guest is
    /// paused, so that its sound does not move to the speaker.
    public func audioRouteLost() {
        if keepsGuestRunning { endStay(reason: "audio route lost", closesWindow: true) }
    }

    /// A kept guest stops being kept: what it ran under goes, its GPU is held
    /// again, and it is suspended as the edge would have.
    private func endStay(reason: String, closesWindow: Bool = false) {
        guard keepsGuestRunning else { return }
        stay += 1
        if phase == .awaitingWindow { effects.keepScheduled(false) }
        removeMeasures()
        holdGPUOutOfTheForeground()
        if closesWindow { window?.close() }
        if guestRunning, !guestPaused { suspendForBackground(until: DispatchTime.now() + Self.edgeBudget) }
        setPhase(.paused)
    }

    private func syncAudioSessionHold() {
        let hold: AudioSessionHold
        if !guestRunning || guestPaused {
            hold = .off
        } else if keepsGuestRunning {
            hold = .window
        } else {
            hold = mediaPaused ? .pausedMedia : .off
        }
        guard hold != audioSessionHold else { return }
        audioSessionHold = hold
        onAudioSessionHoldChange?(hold)
    }

    private func syncThrottle() {
        let throttled = phase == .window && !soundPlays
        guard throttled != isThrottled else { return }
        isThrottled = throttled
        effects.setBackgroundThrottle(throttled)
    }

    private func removeMeasures() {
        if isThrottled {
            isThrottled = false
            effects.setBackgroundThrottle(false)
        }
        if isTrimmed {
            isTrimmed = false
            effects.setPageCacheTrimming(false)
        }
    }

    private func holdGPUOutOfTheForeground() {
        guard !inForeground, !gpuHeld else { return }
        effects.holdGuestGPU()
        gpuHeld = true
    }

    private func suspendForBackground(until deadline: DispatchTime?) {
        effects.quiesceGuest(reason: "background", until: deadline)
        guestPaused = true
        runClock?.pause()
        syncAudioSessionHold()
    }

    private func setPhase(_ next: Phase) {
        guard phase != next else { return }
        phase = next
        syncAudioSessionHold()
        onPhaseChange?()
    }

    /// Returns to the foreground. The marker stays while the resume is under
    /// way: a guest whose hibernated RAM cannot be restored ends the process
    /// inside it, and the next launch should still say the guest restarted.
    public func willEnterForeground() {
        inForeground = true
        if keepsGuestRunning {
            stay += 1
            if phase == .awaitingWindow { effects.keepScheduled(false) }
            removeMeasures()
        }
        if gpuHeld {
            effects.releaseGuestGPU()
            gpuHeld = false
        }
        if composing {
            composing = false
            effects.composeWholeDisplay(false)
        }
        if guestPaused, !space.isPaused {
            guestPaused = false
            resumesInFlight += 1
            effects.resumeGuest { [weak self] in self?.resumeFinished() }
        }
        setPhase(.foreground)
        syncAudioSessionHold()
        disarmWhenSettled()
    }

    /// The device is nearly out of space: the guest counts as paused for
    /// space from now, so no lifecycle edge touches it, and
    /// `settleSpacePause` suspends it. Returns whether it began: not for a
    /// guest that is not running, is already paused, or whose application is
    /// out of the foreground.
    @discardableResult
    public func beginSpacePause() -> Bool {
        guard guestRunning, phase == .foreground, !guestPaused else { return false }
        space.begin()
        guestPaused = true
        runClock?.pause()
        syncAudioSessionHold()
        return true
    }

    /// Suspends the guest of a begun pause and confirms it (`SpacePauser`),
    /// without holding the GPU, because a suspended guest makes no request and
    /// the foreground's GPU is valid.
    ///
    /// Returns `.held` once the guest holds still. A guest that still runs
    /// after the last attempt is left running and no longer counts as paused,
    /// so that the next edge treats it as any running guest, and this returns
    /// `.running`. Returns nil when the pause was ended meanwhile: the guest's
    /// run ended, or the person resumed it.
    public func settleSpacePause() async -> SpaceSuspension? {
        guard let outcome = await space.settle() else { return nil }
        if outcome == .running {
            guestPaused = false
            if resumesInFlight == 0 { runClock?.resume() }
            // The application left meanwhile, with the guest running: the edge
            // that would have suspended it did not, for a guest paused for
            // space.
            if !inForeground { suspendForBackground(until: nil) }
            syncAudioSessionHold()
        }
        return outcome
    }

    /// The person resumes a guest paused for space. `finished` runs on the
    /// main actor once the guest is back. Returns whether a resume began: not
    /// when no pause is held or the application is out of the foreground,
    /// and `finished` does not run then. The marker needs no change, because
    /// only a background edge arms it and a foreground resume follows none.
    @discardableResult
    public func resumeFromSpacePause(finished: @escaping @MainActor () -> Void) -> Bool {
        guard space.isPaused, inForeground else { return false }
        guestPaused = false
        resumesInFlight += 1
        syncAudioSessionHold()
        return space.resume { [weak self] in
            self?.resumeFinished()
            finished()
        }
    }

    /// The application will exit: the marker goes, since the next launch is
    /// the user's own, and the guest's storage is written back with the
    /// whole of the edge budget.
    public func willTerminate() {
        marker.disarm()
        guard guestRunning, !guestPaused else { return }
        effects.quiesceGuest(reason: "terminating", until: DispatchTime.now() + Self.edgeBudget)
        guestPaused = true
        runClock?.pause()
        syncAudioSessionHold()
    }

    private func resumeFinished() {
        resumesInFlight = max(resumesInFlight - 1, 0)
        if !guestPaused, resumesInFlight == 0 { runClock?.resume() }
        disarmWhenSettled()
        if guestIsAwake { onGuestAwake?() }
    }

    private func disarmWhenSettled() {
        if inForeground, resumesInFlight == 0 { marker.disarm() }
    }
}
