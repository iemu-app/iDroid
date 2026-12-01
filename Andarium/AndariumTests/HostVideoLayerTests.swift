// SPDX-License-Identifier: GPL-2.0-or-later

import AVFoundation
import AndariumCore
import CoreVideo
import Foundation
import Testing
import UIKit
@testable import Andarium

/// Opt-in real-guest test of the video the device shows itself (picture in
/// picture, phase 2): with `ANDARIUM_HOST_VIDEO_TESTS=1`,
/// `ANDARIUM_START=normal` and a release whose composer leaves decoded video
/// to the host, DeviceChecker plays its H.264 sample to a SurfaceView, and
/// the picture the device's video layer shows is the sample's: a flat blue
/// whose center is Y=92 in video range. The view sits where the guest's
/// SurfaceView does, in the sample's proportions.
@Suite(.serialized)
struct HostVideoLayerTests {
    private static var enabled: Bool { ProcessInfo.processInfo.environment["ANDARIUM_HOST_VIDEO_TESTS"] == "1" }

    private func readyOperations() async throws -> AdbGuestOperations {
        let store = AppEntry.fromArguments().adbKeyStore
        let deadline = ContinuousClock.now + .seconds(15 * 60)
        while ContinuousClock.now < deadline {
            if let identity = try? store.existingIdentity() {
                let operations = AdbGuestOperations(identity: identity, clock: GuestRunClock(), device: "device", run: GuestRunMark.random())
                if let booted = try? await operations.shell("getprop sys.boot_completed"),
                   booted.text.hasPrefix("1") {
                    return operations
                }
            }
            try await Task.sleep(for: .seconds(5))
        }
        Issue.record("Android did not finish booting in 15 minutes")
        throw CancellationError()
    }

    /// What the largest video view shows now: its frame in its window, and
    /// the luma at the center of the picture it displays.
    @MainActor
    private static func shownPicture() -> (frame: CGRect, luma: Int, size: CGSize)? {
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
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
        else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let luma = Int(base.load(fromByteOffset: (height / 2) * row + width / 2, as: UInt8.self))
        return (view.convert(view.bounds, to: nil), luma, CGSize(width: width, height: height))
    }

    @Test(.timeLimit(.minutes(20))) func theDeviceShowsTheDecodedVideo() async throws {
        guard Self.enabled else { return }
        let operations = try await readyOperations()
        // The automatic playback runs 6 s; it is started again while the
        // picture is looked for.
        var shown: (frame: CGRect, luma: Int, size: CGSize)?
        let deadline = ContinuousClock.now + .seconds(60)
        var started = ContinuousClock.now - .seconds(10)
        while shown == nil, ContinuousClock.now < deadline {
            if ContinuousClock.now - started > .seconds(8) {
                _ = try await operations.shell(
                    "am start -S -n app.iemu.idroid.devicechecker/.MainActivity --es run video_playback --ez clear true")
                started = ContinuousClock.now
            }
            try await Task.sleep(for: .milliseconds(250))
            shown = await MainActor.run { Self.shownPicture() }
        }
        let picture = try #require(shown, "no video view showed a picture while the sample played")
        print("HOSTVIDEO: frame=\(picture.frame) luma=\(picture.luma) picture=\(picture.size)")
        #expect(abs(picture.luma - 92) <= 12, "the picture shown is not the sample's blue")
        #expect(picture.frame.width > 0 && picture.frame.height > 0)
        // The SurfaceView is as wide as the screen in the sample's 16:9.
        #expect(abs(picture.frame.width / picture.frame.height - 16.0 / 9.0) < 0.1)
    }
}
