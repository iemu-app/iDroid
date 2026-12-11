// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// When the application offers iOS the Picture in Picture window of Android's
/// whole display, which iOS starts on its own as the application leaves
/// (where the person allows it to): while a guest that runs, and is not
/// paused for space, plays media (its media session plays or buffers, or its
/// sound reaches the output) or shows video (a video layer of its display).
/// Leaving at any other time pauses the guest.
public struct PictureInPictureOffer: Equatable, Sendable {
    public var guestRunning = false
    public var pausedForSpace = false
    /// The guest's media session, as Now Playing shows it, plays or buffers.
    public var sessionPlays = false
    /// The guest says its sound reaches the output (`sound`).
    public var soundPlays = false
    /// The device shows a hardware-decoded video layer of Android's display.
    public var videoShown = false

    public init() {}

    public var offers: Bool {
        guestRunning && !pausedForSpace && (sessionPlays || soundPlays || videoShown)
    }

    /// What the vCPUs of a guest behind the window run at full speed for: its
    /// sound, or media that is about to sound.
    public var soundOrMedia: Bool { sessionPlays || soundPlays }

    /// Whether a session in `state` plays media for the window and its sound.
    public static func plays(_ state: HostServicesMessage.NowPlaying.State?) -> Bool {
        state == .playing || state == .buffering
    }
}
