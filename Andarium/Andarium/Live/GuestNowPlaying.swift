// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import MediaPlayer
import UIKit

/// The guest's playing media session as the device's Now Playing (Control
/// Center, the lock screen and accessories), whose controls go to the
/// session's transport controls (`nowPlaying`, `nowPlayingCommand`). The
/// device shows it while Andarium's audio plays, which is what the guest's
/// media sounds through. The session's state is also what picture in picture
/// shows and controls. The remote commands are installed once the guest has
/// reported a session, so the device shows no bare, disabled entry before.
@MainActor
final class GuestNowPlaying {
    typealias Playing = HostServicesMessage.NowPlaying

    private var send: ((HostServicesMessage) -> Void)?
    /// The session last reported, its position as of `reported`.
    private(set) var current: Playing?
    private var reported = Date()
    private var artwork: (id: Int, artwork: MPMediaItemArtwork)?
    private var commandsInstalled = false
    /// Told after each update, for picture in picture's controls.
    var didChange: (() -> Void)?

    func connect(_ send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
    }

    /// The guest went away, and its session with it.
    func disconnect() {
        send = nil
        update(nil)
    }

    /// Where the item is now: the reported position moved on at the
    /// session's speed while it plays.
    var position: TimeInterval {
        guard let current else { return 0 }
        var seconds = Double(current.position) / 1000
        if current.state == .playing { seconds += Date().timeIntervalSince(reported) * current.speed }
        if current.duration > 0 { seconds = min(seconds, Double(current.duration) / 1000) }
        return max(0, seconds)
    }

    func update(_ playing: Playing?) {
        let previous = current
        current = playing
        reported = Date()
        let center = MPNowPlayingInfoCenter.default()
        guard let playing else {
            artwork = nil
            center.nowPlayingInfo = nil
            enable([])
            if previous != nil { log("none") }
            didChange?()
            return
        }
        installCommands()
        if playing.art == 0 {
            artwork = nil
        } else if let data = playing.artwork, let image = UIImage(data: data) {
            artwork = (playing.art, MPMediaItemArtwork(boundsSize: image.size) { _ in image })
        } else if artwork?.id != playing.art {
            artwork = nil
        }
        let rate: Double = playing.state == .playing ? playing.speed : 0
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: playing.title.isEmpty ? playing.app : playing.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(playing.position) / 1000,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if !playing.artist.isEmpty { info[MPMediaItemPropertyArtist] = playing.artist }
        if !playing.album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = playing.album }
        if playing.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = Double(playing.duration) / 1000 }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork.artwork }
        center.nowPlayingInfo = info
        enable(playing.actions)
        if previous?.state != playing.state || previous?.title != playing.title || previous?.package != playing.package {
            log("\(playing.state.rawValue) \(playing.package) title=\(playing.title.count) actions=\(playing.actions.count)")
        }
        didChange?()
    }

    /// What a control the person used does; false when no session takes it.
    @discardableResult
    func perform(_ command: HostServicesMessage.NowPlayingCommand) -> Bool {
        guard let send, current != nil else { return false }
        send(.nowPlayingCommand(command))
        return true
    }

    private func installCommands() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let commands = MPRemoteCommandCenter.shared()
        let simple: [(MPRemoteCommand, HostServicesMessage.NowPlayingCommand)] = [
            (commands.playCommand, .play), (commands.pauseCommand, .pause),
            (commands.togglePlayPauseCommand, .toggle), (commands.nextTrackCommand, .next),
            (commands.previousTrackCommand, .previous), (commands.stopCommand, .stop),
        ]
        for (command, message) in simple {
            command.addTarget { [weak self] _ in
                self?.perform(message) == true ? .success : .noActionableNowPlayingItem
            }
        }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let milliseconds = Int((event.positionTime * 1000).rounded())
            return self?.perform(.seek(milliseconds: milliseconds)) == true ? .success : .noActionableNowPlayingItem
        }
        enable([])
    }

    private func enable(_ actions: Set<Playing.Action>) {
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = actions.contains(.play) || actions.contains(.toggle)
        commands.pauseCommand.isEnabled = actions.contains(.pause) || actions.contains(.toggle)
        commands.togglePlayPauseCommand.isEnabled = actions.contains(.toggle)
            || (actions.contains(.play) && actions.contains(.pause))
        commands.nextTrackCommand.isEnabled = actions.contains(.next)
        commands.previousTrackCommand.isEnabled = actions.contains(.previous)
        commands.stopCommand.isEnabled = actions.contains(.stop)
        commands.changePlaybackPositionCommand.isEnabled = actions.contains(.seek)
    }

    private func log(_ what: String) {
        #if !APP_STORE
        print("Andarium: now playing \(what)")
        #endif
    }
}
