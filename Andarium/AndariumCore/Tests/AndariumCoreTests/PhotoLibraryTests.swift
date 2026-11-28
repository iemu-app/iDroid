// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The photo provider's requests and replies on the wire, and the sync log
// that lets the guest catch up from a generation or start over.
struct PhotoLibraryTests {
    private func roundTrip(_ message: HostServicesMessage) throws -> HostServicesMessage {
        var decoder = HostServicesDecoder()
        let messages = try decoder.feed(try message.frame())
        return try #require(messages.first)
    }

    @Test func everyPhotoMessageSurvivesItsFrame() throws {
        let item = PhotoItem(id: "ABC/L0/001", takenMilliseconds: 1_763_600_000_000, generation: 3,
                             mime: "image/heic", width: 4032, height: 3024, durationMilliseconds: 0, favorite: true,
                             bytes: 2_345_678)
        let messages: [HostServicesMessage] = [
            .photos(request: 1, .info),
            .photos(request: 2, .media(since: 0, page: nil, size: 500)),
            .photos(request: 3, .media(since: 4, page: "500", size: 100)),
            .photos(request: 4, .deleted(since: 4)),
            .photos(request: 5, .preview(id: "x", width: 256, height: 128, thumbnail: true)),
            .photos(request: 6, .open(id: "x")),
            .photos(request: 7, .read(handle: 6, offset: 1 << 20, length: 1 << 20)),
            .photos(request: 8, .close(handle: 6)),
            .photosReply(request: 1, .info(collection: "c", generation: 9)),
            .photosReply(request: 2, .media(collection: "c", generation: 9, next: "500", items: [item])),
            .photosReply(request: 3, .media(collection: "c", generation: 9, next: nil, items: [])),
            .photosReply(request: 4, .deleted(collection: "c", ids: ["a", "b"])),
            .photosReply(request: 5, .preview(jpeg: Data([0xff, 0xd8]))),
            .photosReply(request: 5, .previewIsVideo),
            .photosReply(request: 6, .opened(handle: 6, size: 1234, mime: "video/quicktime")),
            .photosReply(request: 7, .data(Data(repeating: 1, count: 300))),
            .photosReply(request: 9, .error("denied")),
            .photosChanged,
            .cameraCapture(request: 10, video: true, seconds: 30),
            .cameraCapture(request: 11, video: false, seconds: 0),
            .cameraDismiss(request: 11),
            .photosDismiss(request: 12),
        ]
        for message in messages { #expect(try roundTrip(message) == message) }
    }

    @Test func theLogCatchesUpFromARecentGeneration() {
        var log = PhotoSyncLog(collection: "c", generation: 1)
        log.record(changed: ["a", "b"], deleted: [], token: Data([1]))
        log.record(changed: [], deleted: ["a"], token: Data([2]))
        log.record(changed: [], deleted: [], token: Data([3]))
        #expect(log.generation == 3 && log.token == Data([3]))
        let fromStart = log.changes(since: 1)
        #expect(fromStart?.changed == ["b": 2] && fromStart?.deleted == ["a": 3])
        let fromTwo = log.changes(since: 2)
        #expect(fromTwo?.changed == [:] && fromTwo?.deleted == ["a": 3])
        let current = log.changes(since: 3)
        #expect(current?.changed == [:] && current?.deleted == [:])
        #expect(log.changes(since: 0) == nil)
    }

    @Test func aGenerationOlderThanTheLogNeedsAFullSync() {
        var log = PhotoSyncLog(collection: "c", generation: 1)
        for index in 0..<(PhotoSyncLog.maximumEntries + 5) {
            log.record(changed: ["p\(index)"], deleted: [], token: nil)
        }
        #expect(log.entries.count == PhotoSyncLog.maximumEntries)
        #expect(log.changes(since: 2) == nil)
        #expect(log.changes(since: log.generation - 1)?.changed.count == 1)
        let before = log.collection
        log.restart(token: Data([9]))
        #expect(log.collection != before && log.entries.isEmpty && log.token == Data([9]))
    }
}
