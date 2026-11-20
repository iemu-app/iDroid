// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing

struct ShareInboxTests {
    @Test func aShareURLNamesOnlyAFolderOfTheInbox() {
        let id = UUID().uuidString
        #expect(ShareInbox.folder(of: URL(string: "andarium-share://share/\(id)")!) == id)
        #expect(ShareInbox.folder(of: URL(string: "andarium-share://share/..")!) == nil)
        #expect(ShareInbox.folder(of: URL(string: "andarium-share://share/Targets")!) == nil)
        #expect(ShareInbox.folder(of: URL(string: "andarium-share://other/\(id)")!) == nil)
        #expect(ShareInbox.folder(of: URL(string: "https://share/\(id)")!) == nil)
    }

    @Test func aSharedFileKeepsItsNameSafelyAndOnce() {
        #expect(ShareInbox.fileName("photo.jpg", taken: []) == "photo.jpg")
        #expect(ShareInbox.fileName("photo.jpg", taken: ["photo.jpg"]) == "photo 2.jpg")
        #expect(ShareInbox.fileName("photo.jpg", taken: ["photo.jpg", "photo 2.jpg"]) == "photo 3.jpg")
        #expect(ShareInbox.fileName("../../etc/passwd", taken: []) == "_.._etc_passwd")
        #expect(ShareInbox.fileName(".hidden", taken: []) == "hidden")
        #expect(ShareInbox.fileName("", taken: []) == "file")
        #expect(ShareInbox.fileName("manifest.json", taken: []) == "file")
    }

    @Test func theManifestSurvivesJSON() throws {
        let manifest = ShareInbox.Manifest(target: "com.example/.Share", text: "hi", subject: nil,
                                           files: [.init(name: "a.pdf", mime: "application/pdf")])
        let data = try JSONEncoder().encode(manifest)
        #expect(try JSONDecoder().decode(ShareInbox.Manifest.self, from: data) == manifest)
    }
}
