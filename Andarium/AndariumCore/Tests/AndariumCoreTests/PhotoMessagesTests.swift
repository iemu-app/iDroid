// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// Lent files' and the camera's requests and replies on the wire (the
// picker's are in HostServicesTests).
struct PhotoMessagesTests {
    private func roundTrip(_ message: HostServicesMessage) throws -> HostServicesMessage {
        var decoder = HostServicesDecoder()
        let messages = try decoder.feed(try message.frame())
        return try #require(messages.first)
    }

    @Test func everyPhotoMessageSurvivesItsFrame() throws {
        let messages: [HostServicesMessage] = [
            .photos(request: 7, .read(handle: 6, offset: 1 << 20, length: 1 << 20)),
            .photos(request: 8, .close(handle: 6)),
            .photosReply(request: 5, .photo(jpeg: Data([0xff, 0xd8]))),
            .photosReply(request: 6, .video(handle: 6, size: 1234, mime: "video/quicktime")),
            .photosReply(request: 7, .data(Data(repeating: 1, count: 300))),
            .photosReply(request: 9, .error("denied")),
            .cameraCapture(request: 10, video: true, seconds: 30),
            .cameraCapture(request: 11, video: false, seconds: 0),
            .cameraDismiss(request: 11),
            .photosDismiss(request: 12),
        ]
        for message in messages { #expect(try roundTrip(message) == message) }
    }

    @Test func theLibrarySyncIsNotUnderstood() throws {
        for type in ["photos.info", "photos.media", "photos.deleted", "photos.preview", "photos.open", "photos.changed"] {
            #expect(try roundTrip(.unknown(type: type)) == .unknown(type: type))
        }
    }
}
