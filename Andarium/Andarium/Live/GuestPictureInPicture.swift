// SPDX-License-Identifier: GPL-2.0-or-later

import AVFoundation
import AVKit
import AndariumCore
import CoreMedia
import Foundation

/// Picture in picture of the guest's video: the largest video layer the
/// device shows (`GuestVideoView`) goes into the system's floating window as
/// Andarium leaves the foreground while the guest's media session plays, and
/// its controls are the session's (`GuestNowPlaying`). While it shows, the
/// guest keeps running out of the foreground with its GPU held: its composer
/// sends the video layers on vsock instead of drawing (runtime API 47), and
/// the guest's applications stop drawing (`pip`).
@MainActor
final class GuestPictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
    AVPictureInPictureSampleBufferPlaybackDelegate
{
    private let nowPlaying: GuestNowPlaying
    private var controller: AVPictureInPictureController?
    private weak var source: AVSampleBufferDisplayLayer?
    private var possibleObservation: NSKeyValueObservation?

    /// Told when picture in picture becomes possible or stops being: the
    /// guest then keeps running, or no longer, as Andarium leaves.
    var possibleDidChange: ((Bool) -> Void)?
    /// Told as the window opens and as it closes.
    var didStart: (() -> Void)?
    var didStop: (() -> Void)?
    private(set) var isActive = false

    init(nowPlaying: GuestNowPlaying) {
        self.nowPlaying = nowPlaying
        super.init()
    }

    /// The video layer to show, nil when none is shown.
    func use(_ layer: AVSampleBufferDisplayLayer?) {
        guard layer !== source else { return }
        // A window that is open keeps its source until it closes.
        guard !isActive else { return }
        source = layer
        possibleObservation = nil
        controller = nil
        guard let layer, AVPictureInPictureController.isPictureInPictureSupported() else {
            possibleDidChange?(false)
            return
        }
        let controller = AVPictureInPictureController(
            contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) {
            [weak self] controller, _ in
            let possible = controller.isPictureInPicturePossible
            MainActor.assumeIsolated { self?.possibleChanged(possible) }
        }
        self.controller = controller
    }

    /// The session changed: the window's controls follow it.
    func playbackDidChange() {
        controller?.invalidatePlaybackState()
        possibleChanged(controller?.isPictureInPicturePossible ?? false)
    }

    private func possibleChanged(_ possible: Bool) {
        possibleDidChange?(possible && nowPlaying.current?.state == .playing)
    }

    // MARK: AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated {
            isActive = true
            didStart?()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ controller: AVPictureInPictureController
    ) {
        MainActor.assumeIsolated { stopped() }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error
    ) {
        MainActor.assumeIsolated {
            #if !APP_STORE
            print("Andarium: picture in picture did not start: \(error.localizedDescription)")
            #endif
            stopped()
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }

    private func stopped() {
        guard isActive else { return }
        isActive = false
        didStop?()
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool
    ) {
        MainActor.assumeIsolated { _ = nowPlaying.perform(playing ? .play : .pause) }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        MainActor.assumeIsolated {
            guard let current = nowPlaying.current, current.duration > 0 else {
                // Live, or a session that does not say how long it is.
                return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
            }
            // The range ends at the item's end, placed so the host's clock is
            // at the session's position now.
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            let start = CMTimeSubtract(now, CMTime(seconds: nowPlaying.position, preferredTimescale: 1000))
            return CMTimeRange(start: start, duration: CMTime(value: CMTimeValue(current.duration), timescale: 1000))
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        MainActor.assumeIsolated { nowPlaying.current?.state != .playing }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        MainActor.assumeIsolated {
            let target = max(0, nowPlaying.position + skipInterval.seconds)
            _ = nowPlaying.perform(.seek(milliseconds: Int((target * 1000).rounded())))
        }
        completionHandler()
    }
}
