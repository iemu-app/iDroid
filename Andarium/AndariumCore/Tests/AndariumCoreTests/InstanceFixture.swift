// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
@testable import AndariumCore

/// The guest's data as the tests write it: one file in the data folder, which
/// the runtime would make at a start, so a test can tell which data is in
/// place.
extension InstanceFiles {
    var payload: URL { dataFolder.appendingPathComponent("payload") }

    /// Writes `text` as the guest's data, making the data folder.
    func writeData(_ text: String) throws {
        try FileManager.default.createDirectory(at: dataFolder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: payload)
    }

    /// The guest's data as `writeData` wrote it; nil when there is none.
    func readData() -> String? {
        (try? Data(contentsOf: payload)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Writes `text` as the guest's /metadata, making the metadata folder.
    func writeMetadata(_ text: String) throws {
        try FileManager.default.createDirectory(at: metadataFolder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: metadataFolder.appendingPathComponent("misc"))
    }

    /// The guest's /metadata as `writeMetadata` wrote it; nil when there is none.
    func readMetadata() -> String? {
        (try? Data(contentsOf: metadataFolder.appendingPathComponent("misc"))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The data in an update's snapshot of the data folder, as `writeData`
    /// wrote it; nil when there is none.
    func snapshotData(for releaseID: String) -> String? {
        (try? Data(contentsOf: dataSnapshot(for: releaseID).appendingPathComponent("payload")))
            .map { String(decoding: $0, as: UTF8.self) }
    }
}
