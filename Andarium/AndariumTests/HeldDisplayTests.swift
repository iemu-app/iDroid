// SPDX-License-Identifier: GPL-2.0-or-later

import AVFoundation
import AndariumCore
import CoreVideo
import Foundation
import Testing
import UIKit
@testable import Andarium

/// Opt-in real-guest tests of the held display (picture in picture, phase 4)
/// that the Mac can run, where iOS never revokes the GPU: with
/// `ANDARIUM_HELD_DISPLAY_TESTS=1`, `ANDARIUM_START=normal` and a release
/// whose composer takes a held display. The runtime's stream to the composer
/// holds the display and its end releases it, which the composer's log says
/// (its property is the decoders' alone); with the GPU left free the video
/// reaches the device's video view through that stream; and while
/// DeviceChecker plays its sample, the application's own background edge for
/// picture in picture (`PauseController`), display first and GPU after, and
/// then its foreground edge keep the video playing and reaching the view, the
/// guest's applications not drawing meanwhile.
@Suite(.serialized)
struct HeldDisplayTests {
    private static var enabled: Bool { ProcessInfo.processInfo.environment["ANDARIUM_HELD_DISPLAY_TESTS"] == "1" }

    private func readyOperations() async throws -> AdbGuestOperations {
        let store = AppEntry.fromArguments().adbKeyStore
        let deadline = ContinuousClock.now + .seconds(15 * 60)
        while ContinuousClock.now < deadline {
            if let identity = try? store.existingIdentity() {
                let operations = AdbGuestOperations(identity: identity, clock: GuestRunClock(), device: "device", run: GuestRunMark.random())
                if let booted = try? await operations.shell("getprop sys.boot_completed"), booted.text.hasPrefix("1") {
                    return operations
                }
            }
            try await Task.sleep(for: .seconds(5))
        }
        Issue.record("Android did not finish booting in 15 minutes")
        throw CancellationError()
    }

    /// The picture the largest video view shows now.
    @MainActor
    private static func displayedPicture() -> ObjectIdentifier? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var views: [GuestVideoView] = []
        func collect(_ view: UIView) {
            if let video = view as? GuestVideoView { views.append(video) }
            view.subviews.forEach(collect)
        }
        windows.forEach(collect)
        guard let view = views.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }),
              let buffer = view.display.sampleBufferRenderer.displayedPixelBuffer()
        else { return nil }
        return ObjectIdentifier(buffer)
    }

    /// The composer's half alone: the runtime's stream to its port holds
    /// the display until the runtime closes it.
    /// The pictures the largest video view shows over three seconds from
    /// the first, which the guest's player may take a while to send.
    private static func sampledPictures() async throws -> Set<ObjectIdentifier> {
        let firstDeadline = ContinuousClock.now + .seconds(10)
        var pictures = Set<ObjectIdentifier>()
        while pictures.isEmpty, ContinuousClock.now < firstDeadline {
            if let picture = await MainActor.run(body: { displayedPicture() }) { pictures.insert(picture) }
            try await Task.sleep(for: .milliseconds(100))
        }
        let sampledAt = ContinuousClock.now
        while !pictures.isEmpty, ContinuousClock.now - sampledAt < .seconds(3) {
            if let picture = await MainActor.run(body: { displayedPicture() }) { pictures.insert(picture) }
            try await Task.sleep(for: .milliseconds(100))
        }
        return pictures
    }

    @Test(.timeLimit(.minutes(20))) func theRuntimesStreamHoldsTheDisplay() async throws {
        guard Self.enabled else { return }
        let operations = try await readyOperations()
        let composer = { try await operations.shell("logcat -d -s drmhwc").text }
        _ = try await operations.shell("logcat -c")
        #expect(await MainActor.run { kernarium_runtime_loader_set_held_video_layers(1) } == 0)
        try await Task.sleep(for: .seconds(2))
        let held = try await composer()
        _ = await MainActor.run { kernarium_runtime_loader_set_held_video_layers(0) }
        try await Task.sleep(for: .seconds(2))
        let released = try await composer()
        #expect(held.contains("The host holds the display"), "the runtime's stream did not hold the display")
        #expect(released.contains("The host released the display"), "the runtime did not release the display")
    }

    /// The held display with the GPU left free, as a diagnosis of the
    /// background edge: the video should reach the view either way.
    @Test(.timeLimit(.minutes(20))) func theVideoReachesTheViewWithTheGPUFree() async throws {
        guard Self.enabled else { return }
        let operations = try await readyOperations()
        let runtime = try #require(await MainActor.run { AndariumProcess.shared.model.driver as? LiveRuntime })
        _ = try await operations.shell("logcat -c")
        _ = try await operations.shell(
            "am start -S -n app.iemu.idroid.devicechecker/.MainActivity --es run video_playback --ez clear true")
        try await Task.sleep(for: .milliseconds(1500))
        await MainActor.run {
            _ = kernarium_runtime_loader_set_held_video_layers(1)
            runtime.hostServices.setPictureInPicture(true)
        }
        let pictures = try await Self.sampledPictures()
        let doneDeadline = ContinuousClock.now + .seconds(30)
        var report = ""
        while ContinuousClock.now < doneDeadline {
            report = try await operations.shell("logcat -d -s DeviceChecker").text
            if report.contains("DONE") { break }
            try await Task.sleep(for: .seconds(1))
        }
        let log = try await operations.shell(
            "logcat -d -v time | grep -v -E 'adbd|DeviceChecker: (CHECK|STEP)' | grep -E ' [EW]/|drmhwc|CCodec|v4l2|DeviceChecker' | tail -40").text
        await MainActor.run {
            runtime.hostServices.setPictureInPicture(false)
            _ = kernarium_runtime_loader_set_held_video_layers(0)
        }
        let result = report.split(separator: "\n").first { $0.contains("RESULT video_playback") } ?? ""
        print("GPUFREE: pictures=\(pictures.count) \(result)\n\(log)")
        #expect(pictures.count >= 10, "the video view did not follow the composer's stream")
    }

    @Test(.timeLimit(.minutes(20))) func theVideoKeepsPlayingWhileTheDisplayIsHeld() async throws {
        guard Self.enabled else { return }
        let operations = try await readyOperations()
        let runtime = try #require(await MainActor.run { AndariumProcess.shared.model.driver as? LiveRuntime })
        // The guest's host services take the drawing switch once they say
        // they do, a while after the boot completes.
        let servicesDeadline = ContinuousClock.now + .seconds(5 * 60)
        while await MainActor.run(body: { !runtime.hostServices.capabilities.contains("pip") }) {
            guard ContinuousClock.now < servicesDeadline else {
                Issue.record("the guest's host services never offered pip")
                throw CancellationError()
            }
            try await Task.sleep(for: .seconds(1))
        }

        _ = try await operations.shell("logcat -c")
        _ = try await operations.shell(
            "am start -S -n app.iemu.idroid.devicechecker/.MainActivity --es run video_playback --ez clear true")
        try await Task.sleep(for: .milliseconds(1500))

        // The background edge with picture in picture: the display first,
        // the GPU after the lead.
        await MainActor.run {
            runtime.pause.pictureInPictureStarted()
            runtime.pause.didEnterBackground()
        }
        #expect(await MainActor.run { runtime.pause.phase } == .pictureInPicture)
        // The composer takes the hold as the host connects; its property is
        // the decoders' alone, so its log says so.
        let composer = { try await operations.shell("logcat -d -s drmhwc").text }
        let holdAt = ContinuousClock.now
        var holdLatency: Duration?
        while ContinuousClock.now - holdAt < .seconds(5) {
            if try await composer().contains("The host holds the display") {
                holdLatency = ContinuousClock.now - holdAt
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await Task.sleep(for: PauseController.displayHoldLead + .milliseconds(500))
        let pictures = try await Self.sampledPictures()
        let drawingHeld = try await operations.shell("getprop sys.idroid.drawing").text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Let DeviceChecker's six seconds of playback pass under the hold.
        // Its decoder's stop then waits for the GPU (a stopped decoder frees
        // its buffers, which the held requests would), so its report comes
        // after the foreground edge.
        try await Task.sleep(for: .seconds(8))
        let stillHeld = try await !composer().contains("The host released the display")

        // The foreground edge: the GPU first, the display after.
        await MainActor.run { runtime.pause.willEnterForeground() }
        let releaseAt = ContinuousClock.now
        var releaseLatency: Duration?
        while ContinuousClock.now - releaseAt < .seconds(5) {
            if try await composer().contains("The host released the display") {
                releaseLatency = ContinuousClock.now - releaseAt
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let drawingReleased = try await operations.shell("getprop sys.idroid.drawing").text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let doneDeadline = ContinuousClock.now + .seconds(30)
        var report = ""
        while ContinuousClock.now < doneDeadline {
            report = try await operations.shell("logcat -d -s DeviceChecker").text
            if report.contains("DONE") { break }
            try await Task.sleep(for: .seconds(1))
        }

        let result = report.split(separator: "\n").first { $0.contains("RESULT video_playback") } ?? ""
        let log = try await operations.shell(
            "logcat -d -v time | grep -v -E 'adbd|DeviceChecker: (CHECK|STEP)' | grep -E ' [EW]/|drmhwc|CCodec|v4l2|DeviceChecker' | tail -40").text
        print("HELDLOG:\n\(log)")
        print("HELD: hold=\(String(describing: holdLatency)) release=\(String(describing: releaseLatency)) pictures=\(pictures.count) drawing=\(drawingHeld)/\(drawingReleased) \(result)")
        #expect(holdLatency != nil, "the composer did not take the hold in 5 s")
        #expect(stillHeld, "the composer let the hold go before the foreground")
        #expect(releaseLatency != nil, "the composer kept the hold 5 s into the foreground")
        #expect(drawingHeld == "0" && drawingReleased == "1", "the guest's applications kept drawing")
        // 3 s of a 30 fps sample, sampled every 100 ms.
        #expect(pictures.count >= 10, "the video view did not follow the composer's stream")
        // DeviceChecker's picture in picture check holds a held display to
        // 20 fps, every decoded frame shown; its playback check asks more of
        // a free GPU.
        let frames = result.firstMatch(of: /(\d+) of (\d+) decoded frames shown in \d+ s \(([\d.]+) fps/)
        #expect(frames.map { $0.1 == $0.2 && Double($0.3) ?? 0 >= 20 } == true,
                "the playback slowed or stopped under the hold: \(result)")
    }
}
