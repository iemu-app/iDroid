// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import MediaPlayer
import Testing
@testable import Andarium

/// The guest's media session on the device's Now Playing: what an update
/// puts in `MPNowPlayingInfoCenter`, which remote commands its actions turn
/// on, and that a control reaches the guest only while a session is there.
@Suite(.serialized)
@MainActor
struct NowPlayingTests {
    typealias Playing = HostServicesMessage.NowPlaying

    @Test func anUpdateIsWhatNowPlayingShowsAndEnables() {
        let nowPlaying = GuestNowPlaying()
        var sent: [HostServicesMessage] = []
        nowPlaying.connect { sent.append($0) }
        defer { nowPlaying.disconnect() }
        nowPlaying.update(Playing(
            state: .playing, package: "com.example.player", app: "Player", title: "Song", artist: "Artist",
            album: "Album", duration: 200_000, position: 30_000, speed: 1.25, actions: [.play, .pause, .seek, .next],
            art: 5, artwork: Self.png))
        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        #expect(info[MPMediaItemPropertyTitle] as? String == "Song")
        #expect(info[MPMediaItemPropertyArtist] as? String == "Artist")
        #expect(info[MPMediaItemPropertyAlbumTitle] as? String == "Album")
        #expect(info[MPMediaItemPropertyPlaybackDuration] as? Double == 200)
        #expect(info[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 30)
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1.25)
        #expect(info[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        let commands = MPRemoteCommandCenter.shared()
        #expect(commands.playCommand.isEnabled && commands.pauseCommand.isEnabled)
        #expect(commands.togglePlayPauseCommand.isEnabled)
        #expect(commands.nextTrackCommand.isEnabled && !commands.previousTrackCommand.isEnabled)
        #expect(commands.changePlaybackPositionCommand.isEnabled && !commands.stopCommand.isEnabled)
        #expect(nowPlaying.position >= 30)

        // Paused, the artwork kept by its id, and the title falls back to the application.
        nowPlaying.update(Playing(state: .paused, package: "com.example.player", app: "Player", title: "",
                                  position: 31_000, actions: [.play], art: 5))
        let paused = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        #expect(paused[MPMediaItemPropertyTitle] as? String == "Player")
        #expect(paused[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
        #expect(paused[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        #expect(paused[MPMediaItemPropertyPlaybackDuration] == nil)
        #expect(commands.playCommand.isEnabled && !commands.pauseCommand.isEnabled)
        #expect(nowPlaying.position == 31)

        #expect(nowPlaying.perform(.seek(milliseconds: 5000)))
        #expect(sent == [.nowPlayingCommand(.seek(milliseconds: 5000))])

        // No session: nothing shows, nothing is enabled, and a control goes nowhere.
        nowPlaying.update(nil)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
        #expect(!commands.playCommand.isEnabled && !commands.changePlaybackPositionCommand.isEnabled)
        #expect(!nowPlaying.perform(.play))
        #expect(sent.count == 1)
    }

    @Test func aGuestThatGoesAwayTakesItsSessionWithIt() {
        let nowPlaying = GuestNowPlaying()
        nowPlaying.connect { _ in }
        nowPlaying.update(Playing(state: .playing, package: "p", app: "a", title: "t", actions: [.pause]))
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo != nil)
        nowPlaying.disconnect()
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo == nil)
        #expect(nowPlaying.current == nil)
        #expect(!nowPlaying.perform(.pause))
    }

    /// A 1x1 PNG.
    static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==")!
}

/// Opt-in real-guest test of the guest's Now Playing bridge: with
/// `ANDARIUM_NOW_PLAYING_TESTS=1` and `ANDARIUM_START=normal`, the test starts
/// DeviceChecker's `now_playing_timeline` player, which activates its media
/// session with no playback state, waits 2 s, buffers 1 s and then plays,
/// as Media3 does, and logs every control it takes. The application's own
/// session follows the player from the buffering on, and the controls it
/// sends reach the player and come back as its new state.
@Suite(.serialized)
struct NowPlayingGuestTests {
    private static var enabled: Bool { ProcessInfo.processInfo.environment["ANDARIUM_NOW_PLAYING_TESTS"] == "1" }
    private static let player = "app.iemu.idroid.devicechecker"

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

    /// Waits up to `seconds` for the application's session to satisfy `condition`.
    @MainActor
    private func wait(_ nowPlaying: GuestNowPlaying, seconds: Int, _ what: String,
                      _ condition: (HostServicesMessage.NowPlaying?) -> Bool) async throws -> HostServicesMessage.NowPlaying? {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition(nowPlaying.current) { return nowPlaying.current }
            try await Task.sleep(for: .milliseconds(200))
        }
        Issue.record("no Now Playing report \(what) in \(seconds) s; last: \(String(describing: nowPlaying.current))")
        throw CancellationError()
    }

    @MainActor
    @Test(.timeLimit(.minutes(20))) func theTestPlayerFollowsTheDevicesControls() async throws {
        guard Self.enabled else { return }
        let runtime = try #require(AndariumProcess.shared.model.driver as? LiveRuntime)
        let nowPlaying = runtime.hostServices.nowPlaying
        let operations = try await readyOperations()
        _ = try await operations.shell("logcat -c")
        _ = try await operations.shell(
            "am start -S -n app.iemu.idroid.devicechecker/.MainActivity --es run now_playing_timeline --ez clear true")
        // The session is active without a state for 2 s first: the bridge must still find it.
        let playing = try await wait(nowPlaying, seconds: 90, "of the playing test player") {
            $0?.package == Self.player && $0?.state == .playing
        }
        #expect(playing?.title == "iDroid test tone")
        #expect(playing?.artist == "DeviceChecker")
        #expect(playing?.duration == 60_000)
        #expect(playing?.actions.isSuperset(of: [.play, .pause, .seek, .next]) == true)
        // The artwork came with the first report and stays by its id.
        #expect(playing?.art != 0)
        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] is MPMediaItemArtwork)
        print("NOWPLAY: \(String(describing: playing))")

        #expect(nowPlaying.perform(.pause))
        _ = try await wait(nowPlaying, seconds: 30, "of the paused player") { $0?.state == .paused }
        #expect(nowPlaying.perform(.seek(milliseconds: 42_000)))
        let sought = try await wait(nowPlaying, seconds: 30, "at the sought position") {
            ($0?.position ?? 0) >= 42_000 && ($0?.position ?? 0) < 43_000
        }
        #expect(sought?.state == .paused)
        #expect(nowPlaying.perform(.play))
        _ = try await wait(nowPlaying, seconds: 30, "of the player playing again") { $0?.state == .playing }
        #expect(nowPlaying.perform(.next))
        let next = try await wait(nowPlaying, seconds: 30, "of the next item") { $0?.title == "iDroid test tone 2" }
        // The same artwork is not sent again.
        #expect(next?.art == playing?.art && next?.artwork == nil)
        #expect(nowPlaying.perform(.stop))
        _ = try await wait(nowPlaying, seconds: 30, "of the stopped player") { $0 == nil || $0?.state == .stopped }
    }
}
