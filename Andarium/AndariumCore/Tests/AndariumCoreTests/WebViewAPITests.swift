// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The newer messages of the webview service (webview.api) and the decisions behind them.
struct WebViewAPITests {
    private func roundTrip(_ message: WebViewAPIMessage) throws -> HostServicesMessage {
        let (header, body) = WebViewMessage.api(message).encoded()
        return try HostServicesMessage.decode(header: JSONSerialization.data(withJSONObject: header), body: body)
    }

    @Test func everyMessageReadsBackAsItWasWritten() throws {
        let messages: [WebViewAPIMessage] = [
            .options(id: 65536, options: WebViewOptions(zoom: false, textZoom: 130, background: -65536,
                                                        inspectable: true, muted: false, autoplay: true, files: true)),
            .options(id: 65536, options: WebViewOptions(textZoom: 100, dark: true, minimumFontSize: 12, fontSize: 18,
                                                            fileRequests: true, thirdPartyCookies: true)),
            .pause(id: 65536, paused: true), .timers(id: 65536, paused: false),
            .zoom(id: 65536, by: 1.25, initial: nil), .zoom(id: 65536, by: nil, initial: 0.5),
            .touch(id: 65536, action: .move, x: 0.5, y: 0.25, time: 1200), .fling(id: 65536, vx: 0, vy: -1200.5), .clearCache(id: 65536, disk: true), .clearHistory(id: 65536),
            .go(id: 65536, steps: -2),
            .dialogAnswer(id: 65536, request: 3, answer: WebViewDialogAnswer(handled: true, confirmed: true, text: "x")),
            .dialogAnswer(id: 65536, request: 4, answer: WebViewDialogAnswer(handled: false)),
            .filesAnswer(id: 65536, request: 5, handled: true, count: 2),
            .file(id: 65536, request: 5, index: 1, name: "a.txt", mime: "text/plain", last: true, bytes: Data([1, 2])),
            .permissionAnswer(id: 65536, request: 6, decision: .prompt),
            .geolocationAnswer(id: 65536, request: 7, decision: .grant), .exitFullscreen(id: 65536),
            .goneAnswer(id: 65536, request: 8, reload: true),
            .storage(app: .init(uid: 10123, store: "0f1c6f0e-5a0b-4a53-9f0e-1d2c3b4a5f60"), request: 9, operation: .delete, origin: "https://example.org"),
            .storage(app: .init(uid: 10123), request: 10, operation: .origins, origin: nil),
            .storageReply(request: 9, origins: ["https://example.org"]),
            .visited(id: 65536, url: "https://example.org/#a", reload: false),
            .visible(id: 65536, url: "https://example.org/"),
            .icon(id: 65536, url: "https://example.org/favicon.ico", png: Data([0x89, 0x50])),
            .touchIcon(id: 65536, url: "https://example.org/t.png", precomposed: true),
            .zoomed(id: 65536, zoom: 2, minimum: 1, maximum: 5),
            .dialog(id: 65536, request: 11, kind: .prompt, url: "https://example.org/", message: "m", defaultText: "d"),
            .files(id: 65536, request: 12, multiple: true, directory: false, accept: ["image/*"], capture: false),
            .permission(id: 65536, request: 13, origin: "https://example.org", resources: ["video", "audio"]),
            .geolocation(id: 65536, request: 14, origin: "https://example.org"),
            .fullscreen(id: 65536, shown: true), .gone(id: 65536, request: 15),
        ]
        for message in messages {
            #expect(try roundTrip(message) == .webView(.api(message)))
        }
    }

    @Test func aMessageThatNamesNoViewOrNoKnownValueIsMalformed() throws {
        func decode(_ header: [String: Any]) throws -> HostServicesMessage {
            try HostServicesMessage.decode(header: JSONSerialization.data(withJSONObject: header), body: Data())
        }
        #expect(throws: HostServicesMessage.Failure.self) { try decode(["t": "webview.pause", "paused": true]) }
        #expect(throws: HostServicesMessage.Failure.self) {
            try decode(["t": "webview.permission.answer", "id": 1, "req": 2, "decision": "maybe"])
        }
        #expect(throws: HostServicesMessage.Failure.self) {
            try decode(["t": "webview.storage", "uid": 1, "req": 2, "op": "everything"])
        }
        // A type neither side knows stays unknown, as before.
        #expect(try decode(["t": "webview.later", "id": 1]) == .unknown(type: "webview.later"))
    }

    @Test func theHostOffersTheNewerMessages() {
        #expect(HostServicesStream.capabilities.contains(WebViewMessage.apiCapability))
    }

    @Test func optionsKeepWhatANewerMessageLeavesOut() {
        let first = WebViewOptions(zoom: true, textZoom: 120, muted: false)
        let merged = first.updated(with: WebViewOptions(muted: true, files: true))
        #expect(merged == WebViewOptions(zoom: true, textZoom: 120, muted: true, files: true))
    }

    @Test func aTranslucentBackgroundIsLaidOverWhite() {
        let red = WebViewOptions.opaque(Int(Int32(bitPattern: 0xFFFF_0000)))
        #expect(red.red == 1 && red.green == 0 && red.blue == 0)
        let clear = WebViewOptions.opaque(0)
        #expect(clear.red == 1 && clear.green == 1 && clear.blue == 1)
        let half = WebViewOptions.opaque(Int(Int32(bitPattern: 0x8000_0000)))
        #expect(abs(half.red - (1 - 128.0 / 255)) < 1e-9)
    }

    @Test func aQuestionTakesItsAnswerOnlyFromTheViewAskedOnce() {
        let questions = WebViewQuestions<Bool>()
        var answers: [Bool?] = []
        let first = questions.ask(1) { answers.append($0) }
        let second = questions.ask(2) { answers.append($0) }
        #expect(first != second)
        #expect(!questions.answer(first, from: 2, true))
        #expect(questions.answer(first, from: 1, true))
        #expect(!questions.answer(first, from: 1, false))
        #expect(answers == [true])
        // A view that goes takes its questions with it.
        let third = questions.ask(2) { answers.append($0) }
        questions.abandon(owner: 2)
        #expect(answers == [true, nil, nil])
        #expect(!questions.isWaiting(second) && !questions.isWaiting(third))
        let fourth = questions.ask(3) { answers.append($0) }
        questions.abandon(fourth)
        #expect(answers == [true, nil, nil, nil])
    }

    @Test func theBackListStartsAtTheFloor() {
        func page(_ number: Int) -> WebHistoryEntry { WebHistoryEntry(url: "https://example.org/\(number)", title: "") }
        let back = [page(0), page(1), page(2)]
        let floored = WebHistoryEntry.list(back: back, current: page(3), forward: [page(4)], floor: 2)
        #expect(floored.entries == [page(2), page(3), page(4)])
        #expect(floored.index == 1)
        // The floor at the current page: nothing to go back to.
        let atCurrent = WebHistoryEntry.list(back: back, current: page(3), forward: [], floor: 3)
        #expect(atCurrent.entries == [page(3)] && atCurrent.index == 0)
        #expect(WebHistoryEntry.list(back: back, current: page(3), forward: [], floor: nil).entries.count == 4)
    }

    @Test func aFlingStopsWithinTheContent() {
        #expect(WebViewFling.target(offset: 0, velocity: 1000, content: 10000, visible: 800) > 400)
        #expect(WebViewFling.target(offset: 0, velocity: 100_000, content: 10000, visible: 800) == 9200)
        #expect(WebViewFling.target(offset: 100, velocity: -100_000, content: 10000, visible: 800) == 0)
        #expect(WebViewFling.target(offset: 0, velocity: 5000, content: 500, visible: 800) == 0)
    }

    @Test func zoomStaysWithinThePagesLimits() {
        #expect(WebViewZoom.scale(current: 1, by: 2, minimum: 1, maximum: 5) == 2)
        #expect(WebViewZoom.scale(current: 4, by: 2, minimum: 1, maximum: 5) == 5)
        #expect(WebViewZoom.scale(current: 1, by: 0.5, minimum: 1, maximum: 5) == 1)
        #expect(WebViewZoom.scale(current: 1, by: 2, minimum: 1, maximum: 1) == 1)
    }

    @Test func anOriginBelongsToItsSite() {
        #expect(WebViewStorageSites.matches(origin: "https://www.example.org", site: "example.org"))
        #expect(WebViewStorageSites.matches(origin: "https://example.org:8443", site: "EXAMPLE.org"))
        #expect(!WebViewStorageSites.matches(origin: "https://notexample.org", site: "example.org"))
        #expect(!WebViewStorageSites.matches(origin: "not an origin", site: "example.org"))
        #expect(WebViewStorageSites.origin(site: "Example.org") == "https://example.org")
    }

    @Test func offRefusesWithoutAskingAndOtherwiseTheApplicationDecides() {
        #expect(WebViewDecision.device(choice: .off, application: .grant) == .deny)
        #expect(WebViewDecision.device(choice: .ask, application: .grant) == .grant)
        #expect(WebViewDecision.device(choice: .on, application: .deny) == .deny)
        #expect(WebViewDecision.device(choice: .on, application: nil) == .prompt)
        #expect(WebViewDecision.device(choice: nil, application: .prompt) == .prompt)
    }

    @Test func chosenFilesArriveWholeUnderTheirOwnNames() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("webview-uploads-\(UUID())")
        let uploads = WebViewUploads(folder: folder)
        try uploads.append(index: 0, name: "notes.txt", bytes: Data("one ".utf8), last: false)
        try uploads.append(index: 1, name: "../../escape", bytes: Data("two".utf8), last: true)
        try uploads.append(index: 0, name: "notes.txt", bytes: Data("part".utf8), last: true)
        try uploads.append(index: 2, name: "half", bytes: Data("x".utf8), last: false)
        let files = uploads.finish()
        #expect(files.map(\.lastPathComponent) == ["notes.txt", "escape"])
        #expect(try String(contentsOf: files[0], encoding: .utf8) == "one part")
        #expect(files.allSatisfy { $0.path.hasPrefix(folder.path) })
        #expect(WebViewUploads.safeName("..", index: 3) == "file-3")
        #expect(WebViewUploads.safeName("", index: 4) == "file-4")
        uploads.remove()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func thePagesIconsAreReadFromTheScriptsResult() {
        let declared = WebViewPageAPI.declared(["icon": "https://example.org/i.png", "touch": "https://example.org/t.png",
                                                "precomposed": true])
        #expect(declared.icon?.absoluteString == "https://example.org/i.png")
        #expect(declared.touch?.absoluteString == "https://example.org/t.png")
        #expect(declared.precomposed)
        let none = WebViewPageAPI.declared(nil)
        #expect(none.icon == nil && none.touch == nil && !none.precomposed)
    }
}
