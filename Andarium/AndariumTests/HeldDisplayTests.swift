// SPDX-License-Identifier: GPL-2.0-or-later

import AVFoundation
import AndariumCore
import CoreVideo
import Foundation
import Testing
import UIKit
@testable import Andarium

/// Opt-in real-guest test of the held display (picture in picture, phase 4)
/// that the Mac can run, where iOS never revokes the GPU: with
/// `ANDARIUM_HELD_DISPLAY_TESTS=1`, `ANDARIUM_START=normal` and a release
/// whose composer takes a held display, DeviceChecker plays its sample while
/// the test runs the application's own background edge for picture in
/// picture (`PauseController`), display first and GPU after, and then its
/// foreground edge. The video must keep reaching the device's video view
/// from the composer's stream and the guest's display while nothing reaches
/// the held GPU.
@Suite(.serialized)
struct HeldDisplayTests {
    private static var enabled: Bool { ProcessInfo.processInfo.environment["ANDARIUM_HELD_DISPLAY_TESTS"] == "1" }

    private func readyOperations() async throws -> AdbGuestOperations {
        let store = AppEntry.fromArguments().adbKeyStore
        let deadline = ContinuousClock.now + .seconds(15 * 60)
        while ContinuousClock.now < deadline {
            if let identity = try? store.existingIdentity() {
                let operations = AdbGuestOperations(identity: identity, clock: GuestRunClock(), device: "device")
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

    @Test(.timeLimit(.minutes(20))) func theVideoKeepsPlayingWhileTheDisplayIsHeld() async throws {
        guard Self.enabled else { return }
        let operations = try await readyOperations()
        let runtime = try #require(await MainActor.run { AndariumProcess.shared.model.driver as? LiveRuntime })
        // Host services answer once the guest's boot completes.
        try await Task.sleep(for: .seconds(10))

        _ = try await operations.shell("logcat -c")
        _ = try await operations.shell(
            "am start -S -n org.idroid.devicechecker/.MainActivity --es run video_playback --ez clear true")
        try await Task.sleep(for: .milliseconds(1500))

        // The background edge with picture in picture: the display first,
        // the GPU after the lead.
        await MainActor.run {
            runtime.pause.pictureInPictureStarted()
            runtime.pause.didEnterBackground()
        }
        #expect(await MainActor.run { runtime.pause.phase } == .pictureInPicture)
        try await Task.sleep(for: PauseController.displayHoldLead + .milliseconds(500))
        let heldAt = ContinuousClock.now
        var pictures = Set<ObjectIdentifier>()
        while ContinuousClock.now - heldAt < .seconds(3) {
            if let picture = await MainActor.run(body: { Self.displayedPicture() }) { pictures.insert(picture) }
            try await Task.sleep(for: .milliseconds(100))
        }
        let held = try await operations.shell("getprop vendor.idroid.display_held; getprop sys.idroid.drawing")
        // Let DeviceChecker's playback end under the hold.
        let doneDeadline = ContinuousClock.now + .seconds(30)
        var report = ""
        while ContinuousClock.now < doneDeadline {
            report = try await operations.shell("logcat -d -s DeviceChecker").text
            if report.contains("DONE") { break }
            try await Task.sleep(for: .seconds(1))
        }

        // The foreground edge: the GPU first, the display after.
        await MainActor.run { runtime.pause.willEnterForeground() }
        try await Task.sleep(for: .seconds(2))
        let released = try await operations.shell("getprop vendor.idroid.display_held; getprop sys.idroid.drawing")

        let result = report.split(separator: "\n").first { $0.contains("RESULT video_playback") } ?? ""
        print("HELD: pictures=\(pictures.count) held=\(held.text.split(separator: "\n")) released=\(released.text.split(separator: "\n")) \(result)")
        #expect(held.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } == ["1", "false"])
        #expect(released.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) } == ["0", "true"])
        // 3 s of a 30 fps sample, sampled every 100 ms.
        #expect(pictures.count >= 10, "the video view did not follow the composer's stream")
        #expect(result.contains("video_playback PASS"), "the playback slowed or stopped under the hold")
    }
}
