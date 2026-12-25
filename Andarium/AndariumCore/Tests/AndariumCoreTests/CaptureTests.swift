// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Darwin
import Foundation
import Testing

@testable import AndariumCore

private func words(_ values: [UInt32]) -> [UInt8] {
    values.flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
}

private func requestBytes(id: UInt32, kind: UInt32, region: UInt32 = 0, width: UInt32 = 4, height: UInt32 = 2,
                          display: (UInt32, UInt32) = (1206, 2622)) -> [UInt8]
{
    words([CaptureProtocol.requestMagic, id, kind, region, width, height, display.0, display.1])
}

private func le(_ data: Data, _ word: Int) -> UInt32 {
    data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: word * 4, as: UInt32.self).littleEndian }
}

/// The capture stream's wire format: requests the host takes or refuses, and
/// the replies it writes.
struct CaptureProtocolTests {
    @Test func aGuestHelloGivesItsVersion() {
        #expect(CaptureProtocol.guestVersion(words([CaptureProtocol.guestHelloMagic, 1, 0])) == 1)
        #expect(CaptureProtocol.guestVersion(words([CaptureProtocol.guestHelloMagic, 0, 0])) == nil)
        #expect(CaptureProtocol.guestVersion(words([CaptureProtocol.hostHelloMagic, 1, 0])) == nil)
        #expect(CaptureProtocol.guestVersion([0x4b, 0x43]) == nil)
    }

    @Test func theHostHelloIsItsMagicAndVersion() {
        let hello = CaptureProtocol.hostHello()
        #expect(hello.count == CaptureProtocol.helloSize)
        #expect(le(hello, 0) == CaptureProtocol.hostHelloMagic)
        #expect(le(hello, 1) == CaptureProtocol.version)
    }

    @Test func requestsOfBothKindsParse() {
        let region = CaptureProtocol.request(requestBytes(id: 7, kind: 1, region: 42, width: 600, height: 400))
        #expect(region == CaptureProtocol.Request(id: 7, kind: .region(42), width: 600, height: 400,
                                                  displayWidth: 1206, displayHeight: 2622))
        let top = CaptureProtocol.request(requestBytes(id: 8, kind: 2))
        #expect(top?.kind == .top)
    }

    @Test func requestsTheHostCannotTakeAreRefused() {
        #expect(CaptureProtocol.request(requestBytes(id: 1, kind: 3)) == nil, "an unknown kind")
        #expect(CaptureProtocol.request(requestBytes(id: 1, kind: 1, width: 0)) == nil, "no width")
        #expect(CaptureProtocol.request(requestBytes(id: 1, kind: 1, height: 8193)) == nil, "too tall")
        var wrong = requestBytes(id: 1, kind: 1)
        wrong[0] ^= 1
        #expect(CaptureProtocol.request(wrong) == nil, "a wrong magic")
        #expect(CaptureProtocol.request(Array(requestBytes(id: 1, kind: 1).prefix(31))) == nil)
    }

    @Test func aPictureReplyCarriesItsTiles() throws {
        let request = try #require(CaptureProtocol.request(requestBytes(id: 9, kind: 2, width: 4, height: 2)))
        let tile = CaptureProtocol.Tile(x: 1, y: 0, width: 2, height: 2, pixels: Data(repeating: 0xAB, count: 16))
        let reply = CaptureProtocol.reply(to: request, .picture([tile]))
        #expect(reply.count == 16 + 16 + 16)
        #expect((0..<4).map { le(reply, $0) } == [CaptureProtocol.replyMagic, 9, 0, 1])
        #expect((4..<8).map { le(reply, $0) } == [1, 0, 2, 2])
        #expect(reply.suffix(16) == Data(repeating: 0xAB, count: 16))
    }

    @Test func noneAndUnavailableCarryNoTiles() throws {
        let request = try #require(CaptureProtocol.request(requestBytes(id: 3, kind: 1, region: 5)))
        #expect((0..<4).map { le(CaptureProtocol.reply(to: request, .none), $0) } ==
                [CaptureProtocol.replyMagic, 3, 1, 0])
        #expect((0..<4).map { le(CaptureProtocol.reply(to: request, .unavailable), $0) } ==
                [CaptureProtocol.replyMagic, 3, 2, 0])
    }

    @Test func tilesThatDoNotFitMakeAReplyOfNothing() throws {
        let request = try #require(CaptureProtocol.request(requestBytes(id: 4, kind: 2, width: 4, height: 2)))
        let outside = CaptureProtocol.Tile(x: 3, y: 0, width: 2, height: 2, pixels: Data(count: 16))
        let short = CaptureProtocol.Tile(x: 0, y: 0, width: 2, height: 2, pixels: Data(count: 15))
        for answer in [CaptureProtocol.Answer.picture([outside]), .picture([short]), .picture([])] {
            let reply = CaptureProtocol.reply(to: request, answer)
            #expect(reply.count == 16)
            #expect(le(reply, 2) == 1)
        }
    }
}

/// A fake SurfaceFlinger on the other end of a socket pair: its hello, the
/// requests it writes and the replies it reads.
private final class FakeCaptureGuest: GuestStreamOpener, @unchecked Sendable {
    private let lock = NSLock()
    private var peers: [Int32] = []
    private var refusing = false
    var attempts = 0

    var refuses: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }

    deinit { for peer in peers where peer >= 0 { close(peer) } }

    func openStream() throws -> Int32 {
        try lock.withLock {
            attempts += 1
            guard !refusing else { throw POSIXError(.ECONNREFUSED) }
            var sockets: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EIO) }
            peers.append(sockets[1])
            return sockets[0]
        }
    }

    var peer: Int32? { lock.withLock { peers.last } }

    func write(_ bytes: [UInt8]) {
        guard let peer else { return }
        _ = bytes.withUnsafeBytes { send(peer, $0.baseAddress, $0.count, 0) }
    }

    func read(count: Int, timeout: TimeInterval = 3) -> [UInt8] {
        let deadline = Date().addingTimeInterval(timeout)
        while peer == nil, Date() < deadline { usleep(2000) }
        guard let peer else { return [] }
        var result: [UInt8] = []
        while result.count < count, Date() < deadline {
            var descriptor = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 10) > 0 else { continue }
            var bytes = [UInt8](repeating: 0, count: count - result.count)
            let size = recv(peer, &bytes, bytes.count, MSG_DONTWAIT)
            guard size > 0 else { break }
            result.append(contentsOf: bytes.prefix(size))
        }
        return result
    }

    func hello() { write(words([CaptureProtocol.guestHelloMagic, 1, 0])) }

    func closeLatest() {
        lock.withLock {
            guard let last = peers.last, last >= 0 else { return }
            close(last)
            peers[peers.count - 1] = -1
        }
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [CaptureProtocol.Request] = []
    private var completions: [@Sendable (CaptureProtocol.Answer) -> Void] = []
    private var events: [CaptureStream.Event] = []
    func add(_ request: CaptureProtocol.Request, _ done: @escaping @Sendable (CaptureProtocol.Answer) -> Void) {
        lock.withLock {
            requests.append(request)
            completions.append(done)
        }
    }
    func add(_ event: CaptureStream.Event) { lock.withLock { events.append(event) } }
    var drawn: [CaptureProtocol.Request] { lock.withLock { requests } }
    var happened: [CaptureStream.Event] { lock.withLock { events } }
    func answer(_ index: Int, _ answer: CaptureProtocol.Answer) {
        let done = lock.withLock { completions[index] }
        done(answer)
    }
}

private func captureEventually(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(2000)
    }
    return condition()
}

/// The capture stream against a fake SurfaceFlinger: the hello, one request
/// drawn at a time, the newest of a kind drawn when the host fell behind, a
/// guest without the stream, and what a stop leaves.
struct CaptureStreamTests {
    private func stream(_ guest: FakeCaptureGuest, _ seen: Seen) -> CaptureStream {
        CaptureStream(opener: guest, retryDelay: .seconds(1), events: { seen.add($0) }) { request, done in
            seen.add(request, done)
        }
    }

    @Test func theHostAnswersTheGuestsHelloAndDrawsWhatItAsks() throws {
        let guest = FakeCaptureGuest()
        let seen = Seen()
        let capture = stream(guest, seen)
        capture.start()
        defer { capture.stop() }
        #expect(eventually { guest.peer != nil })
        guest.hello()
        #expect(guest.read(count: 12) == Array(CaptureProtocol.hostHello()))
        #expect(eventually { seen.happened == [.connected(version: 1)] })
        guest.write(requestBytes(id: 5, kind: 1, region: 42, width: 2, height: 1))
        #expect(eventually { seen.drawn.count == 1 })
        #expect(seen.drawn.first?.kind == .region(42))
        let tile = CaptureProtocol.Tile(x: 0, y: 0, width: 2, height: 1, pixels: Data(repeating: 7, count: 8))
        seen.answer(0, .picture([tile]))
        let reply = guest.read(count: 16 + 16 + 8)
        #expect(reply.count == 40)
        #expect(Array(reply.prefix(16)) == words([CaptureProtocol.replyMagic, 5, 0, 1]))
        #expect(Array(reply.suffix(8)) == [UInt8](repeating: 7, count: 8))
    }

    @Test func nothingIsDrawnBeforeTheHello() {
        let guest = FakeCaptureGuest()
        let seen = Seen()
        let capture = stream(guest, seen)
        capture.start()
        defer { capture.stop() }
        #expect(eventually { guest.peer != nil })
        guest.write(requestBytes(id: 1, kind: 2))
        #expect(!captureEventually(0.2) { !seen.drawn.isEmpty })
        #expect(seen.happened.contains(.lost), "a request in place of the hello ends the connection")
    }

    @Test func oneRequestIsDrawnAtATimeAndAnOlderOneOfTheSameKindIsSkipped() {
        let guest = FakeCaptureGuest()
        let seen = Seen()
        let capture = stream(guest, seen)
        capture.start()
        defer { capture.stop() }
        #expect(eventually { guest.peer != nil })
        guest.hello()
        _ = guest.read(count: 12)
        guest.write(requestBytes(id: 1, kind: 2))
        #expect(eventually { seen.drawn.count == 1 })
        // While the first is drawn, two top requests and a region arrive.
        guest.write(requestBytes(id: 2, kind: 2) + requestBytes(id: 3, kind: 1, region: 9) + requestBytes(id: 4, kind: 2))
        usleep(50_000)
        #expect(seen.drawn.count == 1, "nothing else is drawn meanwhile")
        seen.answer(0, .none)
        #expect(guest.read(count: 16) == words([CaptureProtocol.replyMagic, 1, 1, 0]))
        #expect(guest.read(count: 16) == words([CaptureProtocol.replyMagic, 2, 2, 0]), "the older top request is skipped")
        #expect(eventually { seen.drawn.count == 2 })
        #expect(seen.drawn[1].id == 3)
        seen.answer(1, .unavailable)
        #expect(guest.read(count: 16) == words([CaptureProtocol.replyMagic, 3, 2, 0]))
        #expect(eventually { seen.drawn.count == 3 })
        #expect(seen.drawn[2].id == 4)
    }

    @Test func aGuestWithoutTheStreamIsTriedAgainLater() {
        let guest = FakeCaptureGuest()
        guest.refuses = true
        let seen = Seen()
        let capture = stream(guest, seen)
        capture.start()
        defer { capture.stop() }
        #expect(eventually { seen.happened.contains(.attemptFailed) })
        guest.refuses = false
        #expect(captureEventually(4) { guest.peer != nil }, "the next attempt connects")
    }

    @Test func aLostConnectionIsMadeAgainAndAnAnswerToTheOldOneIsDropped() {
        let guest = FakeCaptureGuest()
        let seen = Seen()
        let capture = stream(guest, seen)
        capture.start()
        defer { capture.stop() }
        #expect(eventually { guest.peer != nil })
        guest.hello()
        _ = guest.read(count: 12)
        guest.write(requestBytes(id: 1, kind: 2))
        #expect(eventually { seen.drawn.count == 1 })
        let attempts = guest.attempts
        guest.closeLatest()
        #expect(eventually { seen.happened.contains(.lost) })
        // The new connection may have the old one's descriptor.
        #expect(captureEventually(4) { guest.attempts > attempts && guest.peer != nil && guest.peer != -1 })
        seen.answer(0, .none)
        guest.hello()
        #expect(guest.read(count: 12) == Array(CaptureProtocol.hostHello()))
        #expect(guest.read(count: 16, timeout: 0.2).isEmpty, "the old connection's answer goes nowhere")
    }

    @Test func aStopClosesTheConnection() {
        let guest = FakeCaptureGuest()
        let seen = Seen()
        let capture = stream(guest, seen)
        capture.start()
        #expect(eventually { guest.peer != nil })
        capture.stop()
        #expect(guest.read(count: 1, timeout: 0.5).isEmpty)
        let attempts = guest.attempts
        usleep(100_000)
        #expect(guest.attempts == attempts, "a stopped stream does not connect again")
        #expect(!seen.happened.contains(.lost))
    }
}

/// The pictures' geometry: the display's rectangle in pixels, the drawn part
/// of a picture, the keyboard drawing and the host screen's card.
struct CapturePictureTests {
    @Test func aCanvasMapsTheViewOntoThePicture() {
        let canvas = CaptureCanvas(display: CGRect(x: 10, y: 20, width: 100, height: 200), width: 300, height: 600)
        #expect(canvas.scale == CGSize(width: 3, height: 3))
        #expect(canvas.picture(CGRect(x: 10, y: 20, width: 100, height: 200)) == canvas.bounds)
        #expect(canvas.picture(CGRect(x: 60, y: 120, width: 10, height: 10)) == CGRect(x: 150, y: 300, width: 30, height: 30))
        #expect(CaptureCanvas(display: .zero, width: 1, height: 1).scale == .zero)
    }

    @Test func theDrawnBoundsHoldEveryPixelWithAlpha() {
        var pixels = [UInt8](repeating: 0, count: 5 * 4 * 4)
        func paint(_ x: Int, _ y: Int) { pixels[(y * 5 + x) * 4 + 3] = 255 }
        pixels.withUnsafeBytes { #expect(CapturePixels.drawnBounds($0, width: 5, height: 4) == nil) }
        paint(1, 1)
        paint(3, 2)
        pixels.withUnsafeBytes { bytes in
            let bounds = CapturePixels.drawnBounds(bytes, width: 5, height: 4)
            #expect(bounds?.x == 1 && bounds?.y == 1 && bounds?.width == 3 && bounds?.height == 2)
        }
    }

    @Test func aCropKeepsTheRowsOfItsRectangle() {
        let pixels = (0..<(3 * 2 * 4)).map { UInt8($0) }
        let data = pixels.withUnsafeBytes { CapturePixels.crop($0, width: 3, (x: 1, y: 0, width: 2, height: 2)) }
        #expect(Array(data) == Array(pixels[4..<12]) + Array(pixels[16..<24]))
    }

    @Test func theKeyboardsKeysLieInItsFourRowsWithoutOverlapping() {
        let size = CGSize(width: 393, height: 291)
        let keys = KeyboardSketch.keys(in: size)
        #expect(keys.filter { $0.key == .letter }.count == 26)
        #expect(keys.filter { $0.key == .space }.count == 1)
        #expect(keys.filter { $0.key == .function }.count == 4)
        let bounds = CGRect(origin: .zero, size: size)
        for (index, key) in keys.enumerated() {
            #expect(bounds.contains(key.frame), "\(key.frame) lies inside")
            for other in keys[(index + 1)...] {
                #expect(!key.frame.intersects(other.frame), "\(key.frame) and \(other.frame) do not overlap")
            }
        }
        #expect(Set(keys.map(\.frame.minY)).count == 4)
        #expect(KeyboardSketch.keys(in: .zero).isEmpty)
    }

    @Test func theCardIsCentredAndAtMost340PointsWide() {
        let wide = HostScreen.cardFrame(in: CGRect(x: 0, y: 0, width: 1000, height: 800))
        #expect(wide.width == 340 && wide.midX == 500 && wide.midY == 400)
        let narrow = HostScreen.cardFrame(in: CGRect(x: 0, y: 0, width: 300, height: 600))
        #expect(narrow.width == 240 && narrow.height == 80)
    }

    @Test func everyHostScreenSaysWhatItIs() {
        let texts = [HostScreen.quickLook, .camera, .photos].map(\.cardText)
        #expect(Set(texts).count == 3)
        #expect(texts.allSatisfy { !$0.isEmpty })
    }
}
