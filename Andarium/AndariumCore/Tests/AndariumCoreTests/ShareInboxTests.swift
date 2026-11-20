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

    @Test func androidsMIMERulesMatchWildcardsOnEitherSide() {
        #expect(ShareInbox.matches("image/jpeg", "image/jpeg"))
        #expect(ShareInbox.matches("image/jpeg", "image/*"))
        #expect(ShareInbox.matches("image/jpeg", "*/*"))
        #expect(ShareInbox.matches("image/*", "image/png"))
        #expect(ShareInbox.matches("*/*", "application/pdf"))
        #expect(ShareInbox.matches("Image/JPEG", "image/jpeg"))
        #expect(!ShareInbox.matches("image/jpeg", "application/pdf"))
        #expect(!ShareInbox.matches("image/jpeg", "image/png"))
        #expect(!ShareInbox.matches("image/*", "video/*"))
        #expect(!ShareInbox.matches("imagex/png", "image/*"))
    }

    @Test func filesShareTheirCommonType() {
        #expect(ShareInbox.commonType(["image/jpeg"]) == "image/jpeg")
        #expect(ShareInbox.commonType(["image/jpeg", "image/jpeg"]) == "image/jpeg")
        #expect(ShareInbox.commonType(["image/jpeg", "image/png"]) == "image/*")
        #expect(ShareInbox.commonType(["image/jpeg", "video/mp4"]) == "*/*")
    }

    @Test func aTargetIsOfferedOnlyWhatItTakes() {
        let images = ShareInbox.Target(component: "a/.Image", label: "Print", icon: "0.png",
                                       types: ["image/*"], multipleTypes: [])
        let pdf = ShareInbox.Target(component: "a/.Pdf", label: "Print", icon: "1.png",
                                    types: ["application/pdf"], multipleTypes: [])
        let anything = ShareInbox.Target(component: "b/.Send", label: "Send", icon: "2.png",
                                         types: ["*/*"], multipleTypes: ["*/*"])
        let unknown = ShareInbox.Target(component: "c/.Old", label: "Old", icon: "3.png")
        #expect(images.takes(fileTypes: ["image/heic"]))
        #expect(!pdf.takes(fileTypes: ["image/heic"]))
        #expect(pdf.takes(fileTypes: ["application/pdf"]))
        #expect(!images.takes(fileTypes: []), "text alone goes to what takes text")
        #expect(anything.takes(fileTypes: []))
        #expect(!images.takes(fileTypes: ["image/jpeg", "image/png"]), "several need ACTION_SEND_MULTIPLE")
        #expect(anything.takes(fileTypes: ["image/jpeg", "video/mp4"]))
        #expect(unknown.takes(fileTypes: ["application/zip"]))
    }

    @Test func targetsFromAnOlderListingStillDecode() throws {
        let old = Data(#"[{"component":"a/.B","label":"B","icon":"0.png"}]"#.utf8)
        let decoded = try JSONDecoder().decode([ShareInbox.Target].self, from: old)
        #expect(decoded == [.init(component: "a/.B", label: "B", icon: "0.png")])
        let target = ShareInbox.Target(component: "a/.B", label: "B", icon: "0.png", types: ["text/plain"],
                                       multipleTypes: [])
        #expect(try JSONDecoder().decode(ShareInbox.Target.self, from: JSONEncoder().encode(target)) == target)
    }

    @Test func theManifestSurvivesJSON() throws {
        let manifest = ShareInbox.Manifest(target: "com.example/.Share", text: "hi", subject: nil,
                                           files: [.init(name: "a.pdf", mime: "application/pdf")])
        let data = try JSONEncoder().encode(manifest)
        #expect(try JSONDecoder().decode(ShareInbox.Manifest.self, from: data) == manifest)
    }
}
