// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing

struct SharedMediaTests {
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ path: String, in root: URL, modified: Date, bytes: Int = 4) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    @Test func photosAndVideosThatRestedInTheMediaFoldersMove() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let old = now.addingTimeInterval(-60)
        try write("DCIM/Camera/IMG_1.jpg", in: root, modified: old)
        try write("Pictures/Screenshots/Screenshot_1.png", in: root, modified: old)
        try write("Movies/screen-recording.mp4", in: root, modified: old)
        try write("Pictures/Screenshots/fresh.png", in: root, modified: now)
        try write("Download/kept.jpg", in: root, modified: old)
        try write("Pictures/notes.txt", in: root, modified: old)
        try write("Pictures/empty.jpg", in: root, modified: old, bytes: 0)

        let files = SharedMedia.resting(in: root, now: now)
        #expect(files.map(\.path) == [
            "DCIM/Camera/IMG_1.jpg", "Movies/screen-recording.mp4", "Pictures/Screenshots/Screenshot_1.png",
        ])
        #expect(files.map(\.video) == [false, true, false])
    }

    @Test func pendingTrashedHiddenAndNomediaFilesStay() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let old = now.addingTimeInterval(-60)
        try write("DCIM/.pending-1700000000-IMG_2.jpg", in: root, modified: old)
        try write("DCIM/.trashed-1700000000-IMG_3.jpg", in: root, modified: old)
        try write("DCIM/.thumbnails/1.jpg", in: root, modified: old)
        try write("Pictures/App/.nomedia", in: root, modified: old, bytes: 0)
        try write("Pictures/App/sticker.png", in: root, modified: old)
        try write("Pictures/App/inner/sticker.png", in: root, modified: old)

        #expect(SharedMedia.resting(in: root, now: now).isEmpty)
    }

    @Test func noMediaFoldersIsNothingToMove() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(SharedMedia.resting(in: root, now: Date()).isEmpty)
    }
}
