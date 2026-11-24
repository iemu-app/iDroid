// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation
import Testing

@testable import AndariumCore

/// The guest fingerprint sensor's protocol: the HAL's requests, the host's
/// state and results as frames, and a stream that tells each connection the
/// state, answers on it and connects again after a bad frame.
struct AuthenticationStreamTests {
    private func frame(_ kind: UInt32, _ request: UInt32, _ value: UInt32 = 0,
                       data: Data = Data(count: 32), magic: String = "AAU1") -> Data {
        var bytes = Data(magic.utf8)
        for word in [kind, request, value] {
            var little = word.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        return bytes + data
    }

    private let digest = Data((0..<32).map { UInt8(0xa0 + $0) })

    @Test func framesDecodeToRequests() {
        #expect(AuthenticationRequest(frame: frame(2, 7)) == .authenticate(7))
        #expect(AuthenticationRequest(frame: frame(3, 0x0102_0304)) == .cancel(0x0102_0304))
    }

    @Test func badFramesAreRefused() {
        #expect(AuthenticationRequest(frame: frame(2, 7, magic: "AAU2")) == nil)
        #expect(AuthenticationRequest(frame: frame(2, 0)) == nil)
        // The host's own kinds are not requests.
        #expect(AuthenticationRequest(frame: frame(1, 7)) == nil)
        #expect(AuthenticationRequest(frame: frame(4, 7)) == nil)
        #expect(AuthenticationRequest(frame: frame(9, 7)) == nil)
        #expect(AuthenticationRequest(frame: frame(2, 7).prefix(47)) == nil)
    }

    @Test func statesAndResultsEncode() throws {
        #expect(AuthenticationState.none.frame == frame(1, 0, 0))
        let enrolled = try #require(AuthenticationState(lockedOut: false, digest: digest))
        #expect(enrolled.frame == frame(1, 0, 1, data: digest))
        let locked = try #require(AuthenticationState(lockedOut: true, digest: digest))
        #expect(locked.frame == frame(1, 0, 2, data: digest))
        // An enrolled set has a whole digest.
        #expect(AuthenticationState(lockedOut: false, digest: Data(count: 32)) == nil)
        #expect(AuthenticationState(lockedOut: false, digest: digest.prefix(31)) == nil)
        #expect(AuthenticationFrame.result(9, .canceled) == frame(4, 9, 2))
        #expect(AuthenticationFrame.result(9, .accepted) == frame(4, 9, 0))
    }

    private final class Opener: GuestStreamOpener, @unchecked Sendable {
        let lock = NSLock()
        var descriptors: [Int32]
        init(_ descriptors: [Int32]) { self.descriptors = descriptors }
        func openStream() throws -> Int32 {
            try lock.withLock {
                guard !descriptors.isEmpty else { throw POSIXError(.ECONNREFUSED) }
                return descriptors.removeFirst()
            }
        }
    }

    private final class Received: @unchecked Sendable {
        let lock = NSLock()
        var requests: [AuthenticationRequest] = []
        func append(_ request: AuthenticationRequest) { lock.withLock { requests.append(request) } }
        func wait(for count: Int) -> [AuthenticationRequest] {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                let current = lock.withLock { requests }
                if current.count >= count { return current }
                usleep(5_000)
            }
            return lock.withLock { requests }
        }
    }

    private func pair() throws -> [Int32] {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.EIO) }
        return sockets
    }

    private func send(_ fd: Int32, _ data: Data) {
        _ = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    /// The frames that reach the guest's end, waiting at most 3 seconds.
    private func read(_ fd: Int32, frames: Int) -> Data {
        var bytes = Data()
        let deadline = ContinuousClock.now + .seconds(3)
        var buffer = [UInt8](repeating: 0, count: 512)
        while bytes.count < frames * 48, ContinuousClock.now < deadline {
            let count = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            if count > 0 { bytes.append(contentsOf: buffer.prefix(count)) } else { usleep(5_000) }
        }
        return bytes
    }

    @Test func eachConnectionHearsTheStateAndItsAnswers() throws {
        let sockets = try pair()
        defer { close(sockets[1]) }
        let received = Received()
        let stream = AuthenticationStream(opener: Opener([sockets[0]]), retryDelay: .milliseconds(10)) {
            received.append($0)
        }
        let enrolled = try #require(AuthenticationState(lockedOut: false, digest: digest))
        stream.start(state: enrolled)
        #expect(read(sockets[1], frames: 1) == frame(1, 0, 1, data: digest))
        // A request split across writes still arrives whole.
        let requests = frame(2, 5) + frame(3, 5)
        send(sockets[1], requests.prefix(20))
        usleep(20_000)
        send(sockets[1], requests.dropFirst(20))
        #expect(received.wait(for: 2) == [.authenticate(5), .cancel(5)])
        stream.answer(5, .rejected)
        // The same state again says nothing; a new one is sent.
        stream.update(enrolled)
        stream.update(.none)
        #expect(read(sockets[1], frames: 2) == frame(4, 5, 1) + frame(1, 0, 0))
        stream.stop()
    }

    @Test func aBadFrameEndsTheConnectionAndTheNextHearsTheLatestState() throws {
        let first = try pair()
        let second = try pair()
        defer {
            close(first[1])
            close(second[1])
        }
        let received = Received()
        let stream = AuthenticationStream(opener: Opener([first[0], second[0]]), retryDelay: .milliseconds(10)) {
            received.append($0)
        }
        stream.start(state: .none)
        #expect(read(first[1], frames: 1) == frame(1, 0, 0))
        send(first[1], frame(2, 1) + frame(4, 1) + frame(2, 2))
        #expect(received.wait(for: 1) == [.authenticate(1)])
        let locked = try #require(AuthenticationState(lockedOut: true, digest: digest))
        stream.update(locked)
        // The second connection opens with the state that holds now.
        #expect(read(second[1], frames: 1) == frame(1, 0, 2, data: digest))
        send(second[1], frame(2, 3))
        #expect(received.wait(for: 2) == [.authenticate(1), .authenticate(3)])
        stream.stop()
    }
}
