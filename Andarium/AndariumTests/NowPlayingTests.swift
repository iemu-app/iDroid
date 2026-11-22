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
/// `ANDARIUM_NOW_PLAYING_TESTS=1`, `ANDARIUM_START=normal` and a guest that
/// runs the test player (`org.idroid.nowtest`, which logs every control it
/// takes), the test opens its own host services connection, which replaces
/// the application's until it ends, and drives the session through it.
@Suite(.serialized)
struct NowPlayingGuestTests {
    private static var enabled: Bool { ProcessInfo.processInfo.environment["ANDARIUM_NOW_PLAYING_TESTS"] == "1" }
    private static let player = "org.idroid.nowtest"

    private nonisolated struct Connector: GuestStreamOpener {
        func openStream() throws -> Int32 {
            let descriptor = kernarium_runtime_loader_connect_vsock(HostServicesStream.port, 250)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: -descriptor) ?? .EIO) }
            return descriptor
        }
    }

    private nonisolated final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [HostServicesMessage.NowPlaying?] = []
        private var connected = false

        func take(_ event: HostServicesStream.Event) {
            lock.withLock {
                switch event {
                case .connected: connected = true
                case let .message(.nowPlaying(playing)): messages.append(playing)
                default: break
                }
            }
        }

        var isConnected: Bool { lock.withLock { connected } }
        var last: HostServicesMessage.NowPlaying?? { lock.withLock { messages.last } }
    }

    /// Waits up to `seconds` for the last report to satisfy `condition`.
    private func wait(_ received: Received, seconds: Int, _ what: String,
                      _ condition: (HostServicesMessage.NowPlaying?) -> Bool) async throws -> HostServicesMessage.NowPlaying? {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if let last = received.last, condition(last) { return last }
            try await Task.sleep(for: .milliseconds(200))
        }
        Issue.record("no Now Playing report \(what) in \(seconds) s; last: \(String(describing: received.last))")
        throw CancellationError()
    }

    @Test(.timeLimit(.minutes(20))) func theTestPlayerFollowsTheDevicesControls() async throws {
        guard Self.enabled else { return }
        let received = Received()
        let stream = HostServicesStream(opener: Connector(), initialRetryMilliseconds: 2000) { received.take($0) }
        stream.start()
        defer { stream.stop() }
        let playing = try await wait(received, seconds: 900, "of the playing test player") {
            $0?.package == Self.player && $0?.state == .playing
        }
        #expect(playing?.title == "iDroid test tone")
        #expect(playing?.artist == "DeviceChecker")
        #expect(playing?.duration == 60_000)
        #expect(playing?.actions.isSuperset(of: [.play, .pause, .seek, .next]) == true)
        #expect(playing?.art != 0 && playing?.artwork != nil)

        stream.send(.nowPlayingCommand(.pause))
        _ = try await wait(received, seconds: 30, "of the paused player") { $0?.state == .paused }
        stream.send(.nowPlayingCommand(.seek(milliseconds: 42_000)))
        let sought = try await wait(received, seconds: 30, "at the sought position") {
            ($0?.position ?? 0) >= 42_000 && ($0?.position ?? 0) < 43_000
        }
        #expect(sought?.state == .paused)
        stream.send(.nowPlayingCommand(.play))
        _ = try await wait(received, seconds: 30, "of the player playing again") { $0?.state == .playing }
        stream.send(.nowPlayingCommand(.next))
        let next = try await wait(received, seconds: 30, "of the next item") { $0?.title == "iDroid test tone 2" }
        // The same artwork is not sent again.
        #expect(next?.art == playing?.art && next?.artwork == nil)
        stream.send(.nowPlayingCommand(.stop))
        _ = try await wait(received, seconds: 30, "of the stopped player") { $0 == nil || $0?.state == .stopped }
    }
}
