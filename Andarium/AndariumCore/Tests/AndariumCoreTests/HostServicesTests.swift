// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation
import Testing
@testable import AndariumCore

// The host services frames (byte layout, every message both ways, limits and
// reassembly), the font scale, and the stream against a socket pair: hello,
// both directions, a guest that ends the connection, and stop.
struct HostServicesTests {
    private func roundTrip(_ message: HostServicesMessage) throws -> HostServicesMessage {
        var decoder = HostServicesDecoder()
        let messages = try decoder.feed(try message.frame())
        #expect(messages.count == 1)
        return try #require(messages.first)
    }

    @Test func theClockFormatFollowsTheHourPattern() {
        #expect(HostServicesConfig.hour24(hourFormat: "HH") == true)
        #expect(HostServicesConfig.hour24(hourFormat: "H時") == true)
        #expect(HostServicesConfig.hour24(hourFormat: "h a") == false)
        #expect(HostServicesConfig.hour24(hourFormat: "Bh時") == false)
        #expect(HostServicesConfig.hour24(hourFormat: "a K") == false)
        #expect(HostServicesConfig.hour24(hourFormat: "'h'HH") == true)
        #expect(HostServicesConfig.hour24(hourFormat: "") == nil)
        #expect(HostServicesConfig.hour24(hourFormat: nil) == nil)
        let british = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: Locale(identifier: "en_GB"))
        let american = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: Locale(identifier: "en_US"))
        #expect(HostServicesConfig.hour24(hourFormat: british) == true)
        #expect(HostServicesConfig.hour24(hourFormat: american) == false)
    }

    @Test func aFrameIsTwoLittleEndianLengthsTheHeaderAndTheBody() throws {
        let frame = try HostServicesMessage.clipboard(text: "é", sensitive: false).frame()
        let header = #"{"mime":"text\/plain","sensitive":false,"t":"clipboard"}"#
        var expected = Data([UInt8(header.utf8.count), 0, 0, 0, 2, 0, 0, 0])
        expected.append(Data(header.utf8))
        expected.append(contentsOf: [0xc3, 0xa9])
        #expect(frame == expected)
    }

    @Test func everyMessageSurvivesItsFrame() throws {
        let messages: [HostServicesMessage] = [
            .hello(version: 1, capabilities: ["clipboard", "share"]),
            .clipboard(text: "注音 ㄅㄆㄇ\n", sensitive: true),
            .clipboardOffer(id: 42),
            .clipboardRead(request: 3, id: 42),
            .clipboardReply(request: 3, text: "copied on iOS"),
            .clipboardReply(request: 3, text: ""),
            .clipboardReply(request: 4, text: nil),
            .preview(request: 5, .init(name: "a.pdf", mime: "application/pdf", path: "Download/a.pdf")),
            .preview(request: 6, .init(name: "b.jpg", mime: "image/jpeg", id: 2, size: 3)),
            .previewData(id: 2, offset: 0, data: Data([1, 2, 3])),
            .previewReply(request: 5, error: nil),
            .previewReply(request: 6, error: "unsupported"),
            .previewDismiss(request: 5),
            .locationRequest(gps: 1000, network: 0),
            .locationFix(.init(latitude: 25.0339808, longitude: 121.5645394, accuracy: 4.5, time: 1_795_161_953_000,
                               altitude: 12.5, verticalAccuracy: 3, speed: 1.25, speedAccuracy: 0.5,
                               course: 90.5, courseAccuracy: 10)),
            .locationFix(.init(latitude: -33.8688, longitude: 151.2093, accuracy: 65, time: 1)),
            .photos(request: 11, .pick(maximum: 0, filter: .any)),
            .photos(request: 12, .pick(maximum: 1, filter: .images)),
            .photos(request: 13, .pick(maximum: 5, filter: .videos)),
            .photosReply(request: 11, .picked([.init(handle: 1 << 40, size: 2_345_678, mime: "image/jpeg",
                                                      name: "IMG_0001.jpg"),
                                                .init(handle: (1 << 40) + 1, size: 9, mime: "video/mp4",
                                                      name: "影片.mp4")])),
            .photosReply(request: 12, .picked([])),
            .geocode(request: 8, .init(query: .reverse(latitude: 25.0339808, longitude: 121.5645394), maximum: 5,
                                       locale: "zh-Hant-TW")),
            .geocode(request: 9, .init(query: .forward(name: "台北 101", bounds: [25, 121.5, 25.1, 121.6]),
                                       maximum: 1, locale: "en-US")),
            .geocode(request: 10, .init(query: .forward(name: "Taipei", bounds: nil), maximum: 3, locale: "")),
            .geocodeReply(request: 8, .addresses([
                .init(latitude: 25.0339808, longitude: 121.5645394, name: "台北101", locality: "台北市",
                      countryCode: "TW", countryName: "台灣", lines: ["110台灣台北市信義區信義路五段7號"]),
                .init(name: "Somewhere"),
            ])),
            .geocodeReply(request: 9, .addresses([])),
            .geocodeReply(request: 10, .failed("The network is offline")),
            .networkState(metered: true),
            .networkDNS(GuestDNS(default: ["10.255.255.254", "2001:db8::53"],
                                 vpns: [.init(dns: ["192.0.2.1"], uids: [10000...19999, 0...0])])),
            .networkDNS(GuestDNS(default: [], vpns: [])),
            .notificationPost(.init(key: "0|com.example|1|null|10123", package: "com.example", app: "Example",
                                    title: "新訊息", text: "你好", when: 1_795_161_953_000, icon: Data([0x89, 0x50]))),
            .notificationPost(.init(key: "k", package: "p", app: "a", title: "", text: "t", when: 0)),
            .notificationRemove(key: "k"),
            .notificationOpen(key: "k"),
            .notificationDismiss(key: "k"),
            .nowPlaying(.init(state: .playing, package: "com.example.player", app: "播放器", title: "第一首",
                              artist: "Artist", album: "Album", duration: 215_000, position: 12_345, speed: 1.5,
                              actions: [.play, .pause, .seek, .next], art: 77, artwork: Data([0x89, 0x50]))),
            .nowPlaying(.init(state: .paused, package: "p", app: "a", title: "", art: 77)),
            .nowPlaying(.init(state: .buffering, package: "p", app: "a", title: "t", speed: 0)),
            .nowPlaying(nil),
            .nowPlayingCommand(.play),
            .nowPlayingCommand(.pause),
            .nowPlayingCommand(.toggle),
            .nowPlayingCommand(.next),
            .nowPlayingCommand(.previous),
            .nowPlayingCommand(.stop),
            .nowPlayingCommand(.seek(milliseconds: 90_000)),
            .displayMirror(on: true),
            .displayMirror(on: false),
            .sound(playing: true),
            .sound(playing: false),
            .background,
            .shareTargets([.init(component: "com.example/.Share", label: "Example", icon: Data([1, 2])),
                           .init(component: "org.other/.Send", label: "其他", icon: Data())]),
            .shareTargets([.init(component: "com.android.bips/.ImagePrintActivity", label: "Print",
                                 icon: Data([3]), types: ["image/*"], multipleTypes: []),
                           .init(component: "org.other/.Send", label: "Send", icon: Data(),
                                 types: ["*/*", "text/plain"], multipleTypes: ["*/*"])]),
            .shareTargets([]),
            .shareData(id: 3, offset: 1 << 20, data: Data([9, 8, 7])),
            .webView(.create(id: 7, app: .init(uid: 10123), internet: true)),
            .webView(.create(id: 8, app: .init(uid: 10124), internet: false)),
            .webView(.destroy(id: 7)),
            .webView(.load(id: 7, url: "https://example.org/", headers: ["X-Requested-With": "com.example"])),
            .webView(.load(id: 7, url: "https://example.org/", headers: [:], cache: 1)),
            .webView(.loadHTML(id: 7, html: "<p>你好</p>", baseURL: "https://example.org/")),
            .webView(.loadHTML(id: 7, html: "", baseURL: nil)),
            .webView(.post(id: 7, url: "https://example.org/form", body: Data("a=1&b=%E4%BD%A0".utf8))),
            .webView(.navigate(id: 7, action: .back)),
            .webView(.navigate(id: 7, action: .stop)),
            .webView(.evaluate(id: 7, request: 3, script: "document.title")),
            .webView(.settings(id: 7, javaScript: false, userAgent: "Agent/1", windows: true, popups: false,
                               console: true)),
            .webView(.settings(id: 7, javaScript: true, userAgent: nil, windows: false, popups: true, console: false)),
            .webView(.decided(request: 4, override: true)),
            .webView(.state(.init(id: 7, url: "https://example.org/", title: "Example", progress: 60,
                                  canGoBack: true, canGoForward: false, loading: true))),
            .webView(.page(id: 7, finished: true, url: "https://example.org/")),
            .webView(.result(request: 3, value: "\"Example\"")),
            .webView(.result(request: 3, value: "")),
            .webView(.result(request: 3, value: nil)),
            .webView(.error(id: 7, url: "https://nowhere.invalid/", code: -2, description: "not found")),
            .webView(.decide(id: 7, request: 4, url: "https://example.org/next", gesture: true, redirect: false)),
            .webView(.interfaces(id: 7, interfaces: ["Android": ["showToast", "getName"], "Empty": []])),
            .webView(.interfaces(id: 7, interfaces: [:])),
            .webView(.invoke(id: 7, request: 5, object: "Android", method: "showToast", arguments: "[\"hi\",1]")),
            .webView(.invoked(request: 5, result: "\"ok\"")),
            .webView(.invoked(request: 5, result: nil)),
            .webView(.download(id: 7, url: "https://example.org/a.zip", mime: "application/zip", length: 1024,
                               disposition: "attachment; filename=a.zip")),
            .webView(.download(id: 7, url: "https://example.org/b", mime: "", length: -1, disposition: nil)),
            .webView(.watchCookies(app: .init(uid: 10123, store: "0f1c6f0e-5a0b-4a53-9f0e-1d2c3b4a5f60"))),
            .webView(.setCookie(app: .init(uid: 10123), url: "https://example.org/", value: "a=1; Path=/", number: 3)),
            .webView(.removeCookies(app: .init(uid: 10123), sessionOnly: true, number: 4)),
            .webView(.acceptCookies(app: .init(uid: 10123), accept: false)),
            .webView(.cookies(app: .init(uid: 10123), cookies: [
                .init(name: "a", value: "1", domain: ".example.org", path: "/", secure: true, httpOnly: false,
                      expires: 1_795_161_953_000),
                .init(name: "s", value: "", domain: "example.org", path: "/x", secure: false, httpOnly: true,
                      expires: 0),
            ])),
            .webView(.cookies(app: .init(uid: 10123, store: "0f1c6f0e-5a0b-4a53-9f0e-1d2c3b4a5f60"), cookies: [], applied: 4)),
            .webView(.request(id: 7, request: 8, url: "guest-file://localhost/android_asset/index.html",
                              method: "GET", headers: ["Accept": "text/html"], mainFrame: true)),
            .webView(.request(id: 7, request: 9, url: "guest-https://appassets.androidplatform.net/a.js",
                              method: "HEAD", headers: [:], mainFrame: false)),
            .webView(.cancel(request: 9)),
            .webView(.response(request: 8, status: 200, mime: "text/html", encoding: "utf-8",
                               headers: ["Cache-Control": "no-cache"])),
            .webView(.response(request: 9, status: 404, mime: "", encoding: nil, headers: [:])),
            .webView(.data(request: 8, bytes: Data("<p>資產</p>".utf8))),
            .webView(.data(request: 8, bytes: Data())),
            .webView(.end(request: 8, failed: false)),
            .webView(.end(request: 9, failed: true)),
            .webView(.addScript(id: 7, script: 1, rules: ["*"], source: "window.__dss = location.origin;")),
            .webView(.addScript(id: 7, script: 2, rules: ["https://*.example.org:443", "my-app://"], source: "")),
            .webView(.addScript(id: 7, script: 3, rules: [], source: "// 你好")),
            .webView(.removeScript(id: 7, script: 2)),
            .webView(.addListener(id: 7, name: "Bridge2", rules: ["https://example.org:443", "*"])),
            .webView(.addListener(id: 7, name: "empty", rules: [])),
            .webView(.removeListener(id: 7, name: "Bridge2")),
            .webView(.message(id: 7, name: "Bridge2", origin: "https://example.org", mainFrame: true, reply: 12,
                              message: "ping 你好")),
            .webView(.message(id: 7, name: "Bridge2", origin: "null", mainFrame: false, reply: 13, message: "")),
            .webView(.reply(id: 7, reply: 12, message: "pong:ping")),
            .webView(.reply(id: 7, reply: 13, message: "")),
            .webView(.postFrame(id: 7, origin: "*", ports: ["a1", "b2"], message: "你好")),
            .webView(.postFrame(id: 7, origin: "https://example.org", ports: [], message: "")),
            .webView(.postPort(id: 7, port: "a1", ports: ["c3"], message: "ping")),
            .webView(.closePort(id: 7, port: "a1")),
            .webView(.portMessage(id: 7, port: "a1", message: "pong 你好")),
            .webView(.scrollTo(id: 7, x: 0, y: 1234.5)),
            .webView(.scroll(id: 7, x: 0, y: 12.5, contentWidth: 390, contentHeight: 4000.25, width: 390,
                             height: 600, zoom: 1)),
            .webView(.console(id: 7, level: "warn", source: "https://example.org/a.js", line: 12, message: "注意")),
            .webView(.httpError(id: 7, url: "https://example.org/missing", mainFrame: true, status: 404,
                                reason: "Not Found", mime: "text/html", headers: ["Server": "x"])),
            .webView(.auth(id: 7, request: 20, host: "example.org", realm: "Private")),
            .webView(.auth(id: 7, request: 21, host: "example.org", realm: "Private", first: false)),
            .webView(.authAnswer(request: 20, user: "me", password: "密碼")),
            .webView(.authAnswer(request: 20, user: nil, password: nil)),
            .webView(.ssl(id: 7, request: 21, url: "https://example.org:8443/", error: 3, certificate: Data([0x30, 1]))),
            .webView(.sslAnswer(request: 21, proceed: true)),
            .webView(.clearSSL(id: 7)),
            .webView(.certificate(id: 7, certificate: Data([0x30, 2]))),
            .webView(.certificate(id: 7, certificate: Data())),
            .webView(.find(id: 7, text: "尋找")),
            .webView(.findNext(id: 7, forward: false)),
            .webView(.clearFind(id: 7)),
            .webView(.found(id: 7, active: 2, count: 5)),
            .webView(.print(id: 7, request: 22, width: 612, height: 792)),
            .webView(.printed(request: 22, pdf: Data("%PDF-1.7".utf8))),
            .webView(.printed(request: 22, pdf: nil)),
            .webView(.window(id: 7, window: 23, url: "https://example.org/popup", gesture: true, dialog: false)),
            .webView(.adoptWindow(id: 8, window: 23)),
            .webView(.declineWindow(window: 23)),
            .webView(.close(id: 8)),
            .webView(.longPress(id: 7, request: 24, type: 8, extra: "https://example.org/a.png",
                                href: "https://example.org/", src: "https://example.org/a.png", title: "例")),
            .webView(.longPressAnswer(request: 24, handled: true)),
            .webView(.edges(id: 7, bands: .init(left: 63, right: 1107))),
            .webView(.edges(id: 7, bands: .init(left: 0, right: 0))),
            .shareReceive(.init(id: 3, target: "com.example/.Share", text: "https://example.org", subject: "Look",
                                files: [.init(name: "a.jpg", mime: "image/jpeg", size: 3)])),
            .shareReceive(.init(id: 4)),
            .config(HostServicesConfig(night: true, locales: ["zh-Hant-TW", "en-US"], fontScale: 1.12)),
            .config(HostServicesConfig(night: false, locales: ["ja-JP"], fontScale: 1, hour24: true)),
            .config(HostServicesConfig(hour24: false)),
            .config(HostServicesConfig()),
            .share(text: "https://example.org", subject: "Look", files: [
                .init(name: "a.txt", mime: "text/plain", data: Data("one".utf8)),
                .init(name: "b.bin", mime: "application/octet-stream", data: Data()),
                .init(name: "c.png", mime: "image/png", data: Data([0, 1, 2, 3])),
            ]),
            .share(text: nil, subject: nil, files: []),
            .open(url: "https://example.org/a?b=c", callbackScheme: nil),
            .open(url: "https://accounts.example.com/auth?redirect_uri=com.example:/cb", callbackScheme: "com.example"),
            .openResult(url: "com.example:/cb?code=1"),
            .mediaScan(paths: ["DCIM/Camera/a.jpg", "Download"]),
            .shareSheet(.init(session: 7, title: "Share", text: "hi", subject: nil,
                              files: [.init(name: "a.jpg", mime: "image/jpeg", data: Data([1, 2, 3]))],
                              targets: [.init(id: 0, label: "Messages", icon: Data([9, 9])),
                                        .init(id: 1, label: "Keep", icon: Data())])),
            .shareSheet(.init(session: 8)),
            .sharePick(session: 7, target: 1),
            .shareCancel(session: 7),
            .shareDismiss(session: 7),
        ]
        for message in messages { #expect(try roundTrip(message) == message) }
    }

    /// As the guest's JSONObject writes it: whole numbers for the speed, and
    /// an action or a state this side does not know.
    @Test func theGuestsNowPlayingIsReadAsItWritesIt() throws {
        func decoded(_ json: String, body: Data = Data()) throws -> [HostServicesMessage] {
            var frame = Data()
            let header = Data(json.utf8)
            withUnsafeBytes(of: UInt32(header.count).littleEndian) { frame.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(body.count).littleEndian) { frame.append(contentsOf: $0) }
            frame.append(header)
            frame.append(body)
            var decoder = HostServicesDecoder()
            return try decoder.feed(frame)
        }
        let playing = try decoded(
            #"{"t":"nowplaying","state":"playing","package":"p","app":"a","title":"t","duration":1000,"#
                + #""position":-5,"speed":1,"actions":["play","rewind","pause"],"art":3}"#, body: Data([1]))
        #expect(playing == [.nowPlaying(.init(state: .playing, package: "p", app: "a", title: "t", duration: 1000,
                                              actions: [.play, .pause], art: 3, artwork: Data([1])))])
        #expect(try decoded(#"{"t":"nowplaying","state":"error"}"#) == [.nowPlaying(nil)])
        #expect(try decoded(#"{"t":"screen.keep_on","on":true}"#) == [.screenKeepOn(true)])
        #expect(try decoded(#"{"t":"screen.keep_on","on":false}"#) == [.screenKeepOn(false)])
        #expect(throws: HostServicesMessage.Failure.malformed) { try decoded(#"{"t":"screen.keep_on"}"#) }
        #expect(try decoded(#"{"t":"sound","playing":true}"#) == [.sound(playing: true)])
        #expect(throws: HostServicesMessage.Failure.malformed) { try decoded(#"{"t":"sound"}"#) }
        #expect(throws: HostServicesMessage.Failure.malformed) { try decoded(#"{"t":"display.mirror","on":"yes"}"#) }
        #expect(try decoded(#"{"t":"nowplaying.command","action":"rewind"}"#)
            == [.unknown(type: "nowplaying.command")])
    }

    /// As the guest's geocoder writes a request: a reverse one and a forward
    /// one with bounds; bounds that are not four numbers are refused.
    @Test func theGuestsGeocodeRequestsAreReadAsItWritesThem() throws {
        func decoded(_ json: String) throws -> [HostServicesMessage] {
            var frame = Data()
            let header = Data(json.utf8)
            withUnsafeBytes(of: UInt32(header.count).littleEndian) { frame.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(0).littleEndian) { frame.append(contentsOf: $0) }
            frame.append(header)
            var decoder = HostServicesDecoder()
            return try decoder.feed(frame)
        }
        #expect(try decoded(#"{"t":"geocode","lat":25.03,"lon":121,"max":5,"locale":"zh-TW","req":3}"#)
            == [.geocode(request: 3, .init(query: .reverse(latitude: 25.03, longitude: 121), maximum: 5,
                                           locale: "zh-TW"))])
        #expect(try decoded(#"{"t":"geocode","name":"Taipei","bounds":[25,121.5,25.1,121.6],"max":1,"#
                                + #""locale":"en-US","req":4}"#)
            == [.geocode(request: 4, .init(query: .forward(name: "Taipei", bounds: [25, 121.5, 25.1, 121.6]),
                                           maximum: 1, locale: "en-US"))])
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decoded(#"{"t":"geocode","name":"Taipei","bounds":[25,121.5],"max":1,"req":5}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) { try decoded(#"{"t":"geocode","max":1,"req":6}"#) }
    }

    @Test func theHostSaysItLeavesTheForegroundToAGuestThatTakesIt() throws {
        #expect(HostServicesStream.capabilities.contains(HostServicesMessage.backgroundCapability))
        #expect(try roundTrip(.background) == .background)
    }

    @Test func aMessageOfAnotherKindIsKeptAsUnknown() throws {
        #expect(try roundTrip(.unknown(type: "notification")) == .unknown(type: "notification"))
    }

    @Test func framesArriveWhateverTheChunks() throws {
        var stream = Data()
        let messages: [HostServicesMessage] = [
            .clipboard(text: "first", sensitive: false),
            .share(text: "x", subject: nil, files: [.init(name: "f", mime: "m", data: Data(repeating: 7, count: 5000))]),
            .hello(version: 1, capabilities: []),
        ]
        for message in messages { stream.append(try message.frame()) }
        for chunk in [1, 3, 7, 64, 4096] {
            var decoder = HostServicesDecoder()
            var received: [HostServicesMessage] = []
            var offset = 0
            while offset < stream.count {
                let end = min(offset + chunk, stream.count)
                received += try decoder.feed(stream.subdata(in: offset..<end))
                offset = end
            }
            #expect(received == messages)
        }
    }

    @Test func aFrameOutOfRangeOrBrokenIsRefused() {
        let malformed: [Data] = [
            Data([0, 0, 0, 0, 0, 0, 0, 0]),
            Data([1, 0, 1, 0, 0, 0, 0, 0]),
            Data([2, 0, 0, 0, 0, 0, 0, 0x10]),
            Data([2, 0, 0, 0, 0, 0, 0, 0]) + Data("[]".utf8),
            Data([7, 0, 0, 0, 0, 0, 0, 0]) + Data(#"{"a":1}"#.utf8),
        ]
        for frame in malformed {
            var decoder = HostServicesDecoder()
            #expect(throws: HostServicesMessage.Failure.malformed) { try decoder.feed(frame) }
        }
        // The files a share lists must fill its body exactly.
        let header = Data(#"{"files":[{"name":"a","mime":"m","size":4}],"t":"share"}"#.utf8)
        var short = Data([UInt8(header.count), 0, 0, 0, 3, 0, 0, 0])
        short.append(header)
        short.append(contentsOf: [1, 2, 3])
        var decoder = HostServicesDecoder()
        #expect(throws: HostServicesMessage.Failure.malformed) { try decoder.feed(short) }
        #expect(throws: HostServicesMessage.Failure.tooLarge) {
            try HostServicesMessage.clipboard(
                text: String(repeating: "x", count: HostServicesMessage.maximumClipboard + 1), sensitive: false
            ).frame()
        }
    }

    @Test func aPreviewPathStaysInSharedStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("preview-\(UUID().uuidString)")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Download"), withIntermediateDirectories: true)
        try Data("pdf".utf8).write(to: root.appendingPathComponent("Download/a.pdf"))
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Download/link"), withDestinationURL: outside)

        #expect(SharedStoragePath.file("Download/a.pdf", in: root)?.lastPathComponent == "a.pdf")
        #expect(SharedStoragePath.file("/etc/hosts", in: root) == nil)
        #expect(SharedStoragePath.file("Download/../../etc/hosts", in: root) == nil)
        #expect(SharedStoragePath.file("Download/link", in: root) == nil)
        #expect(SharedStoragePath.file("Download", in: root) == nil)
        #expect(SharedStoragePath.file("Download/missing.pdf", in: root) == nil)
        #expect(SharedStoragePath.file("", in: root) == nil)
    }

    @Test func aChangedFileIsNamedRelativeToSharedStorage() {
        let root = URL(fileURLWithPath: "/tmp/andarium-shared")
        #expect(SharedStoragePath.relative(root.appending(path: "DCIM/a b.jpg"), to: root) == "DCIM/a b.jpg")
        #expect(SharedStoragePath.relative(root, to: root) == nil)
        #expect(SharedStoragePath.relative(URL(fileURLWithPath: "/tmp/other/x"), to: root) == nil)
    }

    @Test func theFontScaleIsTheBodyTextsRatioToSeventeenPoints() {
        #expect(HostServicesConfig.fontScale(bodyPointSize: 17) == 1)
        #expect(HostServicesConfig.fontScale(bodyPointSize: 19) == 1.12)
        #expect(HostServicesConfig.fontScale(bodyPointSize: 53) == 3.12)
        #expect(HostServicesConfig.fontScale(bodyPointSize: 0) == nil)
        #expect(HostServicesConfig.fontScale(bodyPointSize: .nan) == nil)
    }

    // MARK: Stream

    private final class Opener: GuestStreamOpener, @unchecked Sendable {
        let lock = NSLock()
        var descriptors: [Int32]
        /// How many attempts are refused before the first descriptor is given.
        var refusals: Int
        let entered = DispatchSemaphore(value: 0)
        init(_ descriptors: [Int32], refusals: Int = 0) {
            self.descriptors = descriptors
            self.refusals = refusals
        }
        func openStream() throws -> Int32 {
            defer { entered.signal() }
            return try lock.withLock {
                guard refusals == 0, !descriptors.isEmpty else {
                    refusals -= min(refusals, 1)
                    throw POSIXError(.ECONNREFUSED)
                }
                return descriptors.removeFirst()
            }
        }
    }

    private final class Events: @unchecked Sendable {
        let lock = NSLock()
        var events: [HostServicesStream.Event] = []
        let arrived = DispatchSemaphore(value: 0)
        func record(_ event: HostServicesStream.Event) {
            lock.withLock { events.append(event) }
            arrived.signal()
        }
        func next() -> HostServicesStream.Event? {
            guard arrived.wait(timeout: .now() + 3) == .success else { return nil }
            return lock.withLock { events.removeFirst() }
        }
    }

    private func pair() throws -> [Int32] {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EIO) }
        return sockets
    }

    /// The guest's end of the pair: the messages it reads within the timeout.
    private func receive(_ fd: Int32, _ decoder: inout HostServicesDecoder, count: Int) throws -> [HostServicesMessage] {
        var received: [HostServicesMessage] = []
        let deadline = ContinuousClock.now + .seconds(3)
        while received.count < count, ContinuousClock.now < deadline {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 20) > 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: 65536)
            let size = recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
            guard size > 0 else { break }
            received += try decoder.feed(Data(bytes.prefix(size)))
        }
        return received
    }

    private func write(_ fd: Int32, _ message: HostServicesMessage) throws {
        let frame = try message.frame()
        let sent = frame.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        #expect(sent == frame.count)
    }

    @Test func theStreamSaysHelloAndCarriesBothDirections() throws {
        let sockets = try pair()
        defer { close(sockets[1]) }
        let events = Events()
        let stream = HostServicesStream(opener: Opener([sockets[0]])) { events.record($0) }
        stream.start()
        defer { stream.stop() }
        var guest = HostServicesDecoder()
        let hello = try receive(sockets[1], &guest, count: 1)
        #expect(hello == [.hello(version: 1, capabilities: HostServicesStream.capabilities)])
        try write(sockets[1], .hello(version: 1, capabilities: ["clipboard"]))
        guard case let .connected(capabilities)? = events.next() else { Issue.record("no hello"); return }
        #expect(capabilities == ["clipboard"])
        try write(sockets[1], .clipboard(text: "from Android", sensitive: false))
        guard case let .message(message)? = events.next() else { Issue.record("no message"); return }
        #expect(message == .clipboard(text: "from Android", sensitive: false))
        let large = HostServicesMessage.share(
            text: nil, subject: nil, files: [.init(name: "x", mime: "m", data: Data(repeating: 1, count: 3 << 20))])
        stream.send(.config(HostServicesConfig(night: false)))
        stream.send(large)
        #expect(try receive(sockets[1], &guest, count: 2) == [.config(HostServicesConfig(night: false)), large])
    }

    @Test func piecesSentWhenThereIsRoomAllArrive() async throws {
        let sockets = try pair()
        defer { close(sockets[1]) }
        let events = Events()
        let stream = HostServicesStream(opener: Opener([sockets[0]])) { events.record($0) }
        stream.start()
        defer { stream.stop() }
        var guest = HostServicesDecoder()
        _ = try receive(sockets[1], &guest, count: 1)
        try write(sockets[1], .hello(version: 1, capabilities: ["share.receive"]))
        guard case .connected? = events.next() else { Issue.record("no hello"); return }
        // More than the stream holds at once: the sender waits for the guest to read.
        let piece = Data(repeating: 7, count: 8 << 20)
        let reader = Task.detached { () -> Int in
            var decoder = HostServicesDecoder()
            return (try? receive(sockets[1], &decoder, count: 12).count) ?? 0
        }
        for index in 0..<12 {
            #expect(await stream.sendWhenRoom(.shareData(id: 1, offset: index * piece.count, data: piece)))
        }
        #expect(await reader.value == 12)
    }

    @Test func aGuestThatEndsTheConnectionIsReportedAndOpenedAgain() throws {
        let first = try pair()
        let second = try pair()
        defer { close(second[1]) }
        let events = Events()
        let opener = Opener([first[0], second[0]])
        let stream = HostServicesStream(opener: opener, initialRetryMilliseconds: 10) { events.record($0) }
        stream.start()
        defer { stream.stop() }
        var guest = HostServicesDecoder()
        #expect(try receive(first[1], &guest, count: 1).count == 1)
        try write(first[1], .hello(version: 1, capabilities: []))
        guard case .connected? = events.next() else { Issue.record("no hello"); return }
        close(first[1])
        guard case .disconnected? = events.next() else { Issue.record("no end"); return }
        var again = HostServicesDecoder()
        #expect(try receive(second[1], &again, count: 1).count == 1)
    }

    /// A guest that has just booted may refuse the first attempts; Home waits for the one it takes.
    @Test func aGuestThatIsNotReadyIsAskedAgainSoon() throws {
        let sockets = try pair()
        defer { close(sockets[1]) }
        let events = Events()
        let stream = HostServicesStream(opener: Opener([sockets[0]], refusals: 2)) { events.record($0) }
        let began = ContinuousClock.now
        stream.start()
        defer { stream.stop() }
        var guest = HostServicesDecoder()
        #expect(try receive(sockets[1], &guest, count: 1).count == 1)
        // Two refusals cost the first two delays, 100 and 200 ms.
        #expect(began.duration(to: .now) < .milliseconds(900))
    }

    @Test func aStopClosesTheConnection() throws {
        let sockets = try pair()
        defer { close(sockets[1]) }
        let stream = HostServicesStream(opener: Opener([sockets[0]])) { _ in }
        stream.start()
        var guest = HostServicesDecoder()
        #expect(try receive(sockets[1], &guest, count: 1).count == 1)
        stream.stop()
        var descriptor = pollfd(fd: sockets[1], events: Int16(POLLIN), revents: 0)
        #expect(poll(&descriptor, 1, 2000) > 0)
        var byte: UInt8 = 0
        #expect(recv(sockets[1], &byte, 1, MSG_DONTWAIT) == 0)
    }
}
