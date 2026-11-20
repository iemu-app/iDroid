// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation
import Testing

@testable import AndariumCore

/// The guest vibrator's commands: their frames, and a stream that reads them
/// in order, drops a connection that sends a bad frame and connects again.
struct VibrationStreamTests {
    private func frame(_ operation: UInt32, _ a: UInt32, _ b: UInt32, magic: String = "AVB1") -> Data {
        var data = Data(magic.utf8)
        for word in [operation, a, b] {
            var little = word.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        return data
    }

    @Test func framesDecodeToCommands() {
        #expect(VibrationCommand(frame: frame(1, 250, 0)) == .on(milliseconds: 250, amplitude: nil))
        #expect(VibrationCommand(frame: frame(1, 40, 128)) == .on(milliseconds: 40, amplitude: 128))
        #expect(VibrationCommand(frame: frame(2, 0, 0)) == .off)
        #expect(VibrationCommand(frame: frame(3, 5, 2)) == .effect(.heavyClick, .strong))
        #expect(VibrationCommand(frame: frame(4, 255, 0)) == .amplitude(255))
    }

    @Test func badFramesAreRefused() {
        #expect(VibrationCommand(frame: frame(1, 250, 0, magic: "AVB2")) == nil)
        #expect(VibrationCommand(frame: frame(1, 0, 0)) == nil)
        #expect(VibrationCommand(frame: frame(1, 10, 256)) == nil)
        #expect(VibrationCommand(frame: frame(3, 99, 0)) == nil)
        #expect(VibrationCommand(frame: frame(3, 0, 7)) == nil)
        #expect(VibrationCommand(frame: frame(4, 0, 0)) == nil)
        #expect(VibrationCommand(frame: frame(9, 0, 0)) == nil)
        #expect(VibrationCommand(frame: frame(2, 0, 0).prefix(15)) == nil)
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
        var commands: [VibrationCommand] = []
        func append(_ command: VibrationCommand) { lock.withLock { commands.append(command) } }
        func wait(for count: Int) -> [VibrationCommand] {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                let current = lock.withLock { commands }
                if current.count >= count { return current }
                usleep(5_000)
            }
            return lock.withLock { commands }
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

    @Test func commandsArriveInOrderAcrossPieces() throws {
        let sockets = try pair()
        defer { close(sockets[1]) }
        let received = Received()
        let stream = VibrationStream(opener: Opener([sockets[0]]), retryDelay: .milliseconds(10)) {
            received.append($0)
        }
        stream.start()
        let bytes = frame(1, 100, 0) + frame(3, 0, 1) + frame(2, 0, 0)
        // A frame split across writes still arrives whole.
        send(sockets[1], bytes.prefix(20))
        usleep(20_000)
        send(sockets[1], bytes.dropFirst(20))
        #expect(received.wait(for: 3) == [.on(milliseconds: 100, amplitude: nil), .effect(.click, .medium), .off])
        stream.stop()
    }

    @Test func aBadFrameEndsTheConnectionAndTheStreamConnectsAgain() throws {
        let first = try pair()
        let second = try pair()
        defer {
            close(first[1])
            close(second[1])
        }
        let received = Received()
        let stream = VibrationStream(opener: Opener([first[0], second[0]]), retryDelay: .milliseconds(10)) {
            received.append($0)
        }
        stream.start()
        send(first[1], frame(2, 0, 0) + frame(9, 0, 0) + frame(4, 10, 0))
        #expect(received.wait(for: 1) == [.off])
        // The first connection is gone; the second carries the next commands.
        usleep(100_000)
        send(second[1], frame(4, 10, 0))
        #expect(received.wait(for: 2) == [.off, .amplitude(10)])
        stream.stop()
    }
}
