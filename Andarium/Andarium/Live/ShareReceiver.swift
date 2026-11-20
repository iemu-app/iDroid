// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// The App Group side of sharing into Android: the Android activities the
/// guest lists (`shareTargets`) go to the share extension's `Targets`, and each
/// share the extension leaves under `Incoming` goes to the guest in pieces
/// (`shareData`, then `shareReceive`), after which its folder is removed.
@MainActor
final class ShareReceiver {
    private static let piece = 1 << 20
    private let container: URL?
    private var nextID = 1

    init() {
        let group = Bundle.main.object(forInfoDictionaryKey: "AndariumAppGroup") as? String
        container = group.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    }

    func keep(_ targets: [HostServicesMessage.ReceiveTarget]) {
        guard let container else { return }
        let manager = FileManager.default
        let staging = container.appending(path: "\(ShareInbox.targets).new", directoryHint: .isDirectory)
        let final = container.appending(path: ShareInbox.targets, directoryHint: .isDirectory)
        do {
            try? manager.removeItem(at: staging)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            var listed: [ShareInbox.Target] = []
            for (index, target) in targets.enumerated() {
                let icon = "\(index).png"
                try target.icon.write(to: staging.appending(path: icon, directoryHint: .notDirectory))
                listed.append(.init(component: target.component, label: target.label, icon: icon,
                                    types: target.types, multipleTypes: target.multipleTypes))
            }
            try JSONEncoder().encode(listed).write(
                to: staging.appending(path: ShareInbox.targetsName, directoryHint: .notDirectory))
            try? manager.removeItem(at: final)
            try manager.moveItem(at: staging, to: final)
        } catch {
            print("Andarium: the share targets could not be kept: \(error.localizedDescription)")
        }
    }

    /// Sends the waiting shares to the guest; a share it could not send stays
    /// for the next connection.
    func deliver(_ folders: [String], over stream: HostServicesStream) async -> [String] {
        guard let container else { return [] }
        var left: [String] = []
        for folder in folders {
            let directory = container.appending(path: ShareInbox.incoming, directoryHint: .isDirectory)
                .appending(path: folder, directoryHint: .isDirectory)
            let id = nextID
            nextID += 1
            switch await Self.send(directory, id: id, over: stream) {
            case true?:
                try? FileManager.default.removeItem(at: directory)
            case false?:
                left.append(folder)
            case nil:
                try? FileManager.default.removeItem(at: directory)
            }
        }
        return left
    }

    /// True when sent, false when the guest went away, nil when the share is unreadable.
    private nonisolated static func send(_ directory: URL, id: Int, over stream: HostServicesStream) async -> Bool? {
        guard let data = try? Data(contentsOf: directory.appending(path: ShareInbox.manifestName)),
              let manifest = try? JSONDecoder().decode(ShareInbox.Manifest.self, from: data)
        else { return nil }
        var files: [HostServicesMessage.ShareReceive.File] = []
        var offset = 0
        for file in manifest.files {
            guard ShareInbox.fileName(file.name, taken: []) == file.name,
                  let handle = try? FileHandle(forReadingFrom: directory.appending(path: file.name))
            else { continue }
            defer { try? handle.close() }
            var size = 0
            while let chunk = try? handle.read(upToCount: piece), !chunk.isEmpty {
                guard await stream.sendWhenRoom(.shareData(id: id, offset: offset, data: chunk)) else { return false }
                offset += chunk.count
                size += chunk.count
            }
            files.append(.init(name: file.name, mime: file.mime, size: size))
        }
        let share = HostServicesMessage.ShareReceive(
            id: id, target: manifest.target, text: manifest.text, subject: manifest.subject, files: files)
        return await stream.sendWhenRoom(.shareReceive(share))
    }
}
