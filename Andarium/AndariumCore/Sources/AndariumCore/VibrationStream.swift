// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One command of the guest's vibrator, from its private protocol on vsock
/// 5559 (`android/lineage-24/overlay/vibrator`). Each frame is 16 bytes,
/// little endian: "AVB1", the operation, and two arguments.
public enum VibrationCommand: Equatable, Sendable {
    /// Vibrate for the duration; the amplitude is 1...255, or nil for the
    /// vibrator's default.
    case on(milliseconds: UInt32, amplitude: UInt8?)
    case off
    /// One of Android's predefined effects (`android.hardware.vibrator.Effect`)
    /// at a strength (`EffectStrength`).
    case effect(VibrationEffect, VibrationStrength)
    /// The amplitude, 1...255, of the vibration that runs.
    case amplitude(UInt8)

    public static let frameSize = 16

    public init?(frame: Data) {
        guard frame.count == Self.frameSize,
              frame.prefix(4).elementsEqual(Array("AVB1".utf8)) else { return nil }
        func word(_ offset: Int) -> UInt32 {
            frame.dropFirst(offset).prefix(4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        let a = word(8)
        let b = word(12)
        switch word(4) {
        case 1:
            guard a > 0, b <= 255 else { return nil }
            self = .on(milliseconds: a, amplitude: b == 0 ? nil : UInt8(b))
        case 2:
            self = .off
        case 3:
            guard let effect = VibrationEffect(rawValue: a),
                  let strength = VibrationStrength(rawValue: b) else { return nil }
            self = .effect(effect, strength)
        case 4:
            guard (1...255).contains(a) else { return nil }
            self = .amplitude(UInt8(a))
        default:
            return nil
        }
    }
}

/// The predefined effects the guest's vibrator offers, by their Android values.
public enum VibrationEffect: UInt32, Sendable {
    case click = 0
    case doubleClick = 1
    case tick = 2
    case thud = 3
    case pop = 4
    case heavyClick = 5
}

public enum VibrationStrength: UInt32, Sendable {
    case light = 0
    case medium = 1
    case strong = 2
}

/// The connection to the guest's vibrator on vsock 5559: the guest listens and
/// sends commands, which arrive in order on the stream's queue. A connection
/// that fails or ends is tried again after `retryDelay`; a stop closes it, and
/// one completing after a stop is closed at once. A malformed frame ends the
/// connection.
public final class VibrationStream: @unchecked Sendable {
    public static let port: UInt32 = 5559
    private let opener: any GuestStreamOpener
    private let retryDelay: DispatchTimeInterval
    private let received: @Sendable (VibrationCommand) -> Void
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "andarium-vibration-stream")
    private var running = false
    private var generation: UInt64 = 0
    private var descriptor: Int32 = -1
    private var reader: DispatchSourceRead?
    private var partial = Data()

    public init(
        opener: any GuestStreamOpener,
        retryDelay: DispatchTimeInterval = .seconds(1),
        received: @escaping @Sendable (VibrationCommand) -> Void
    ) {
        self.opener = opener
        self.retryDelay = retryDelay
        self.received = received
    }
    deinit { stop() }

    public func start() {
        let epoch: UInt64? = lock.withLock {
            guard !running else { return nil }
            running = true
            generation &+= 1
            return generation
        }
        guard let epoch else { return }
        queue.async { [self] in connect(epoch: epoch) }
    }

    public func stop() {
        lock.withLock {
            running = false
            generation &+= 1
            partial.removeAll()
            closeStream()
        }
    }

    // Called with the lock held. The reader's cancel handler closes the
    // descriptor, after it can no longer be read.
    private func closeStream() {
        guard descriptor >= 0 else { return }
        let closing = descriptor
        descriptor = -1
        if let reader {
            self.reader = nil
            reader.cancel()
        } else {
            Darwin.close(closing)
        }
    }

    private func connect(epoch: UInt64) {
        guard lock.withLock({ running && generation == epoch && descriptor < 0 }) else { return }
        let opened = try? opener.openStream()
        let connected = lock.withLock { () -> Bool? in
            guard running, generation == epoch else {
                if let opened { Darwin.close(opened) }
                return nil
            }
            guard let opened else { return false }
            descriptor = opened
            partial.removeAll()
            let source = DispatchSource.makeReadSource(fileDescriptor: opened, queue: queue)
            source.setEventHandler { [weak self] in self?.read(from: opened, epoch: epoch) }
            source.setCancelHandler { Darwin.close(opened) }
            reader = source
            source.resume()
            return true
        }
        if connected == false { retry(epoch: epoch) }
    }

    private func retry(epoch: UInt64) {
        queue.asyncAfter(deadline: .now() + retryDelay) { [self] in connect(epoch: epoch) }
    }

    private func read(from descriptor: Int32, epoch: UInt64) {
        var buffer = [UInt8](repeating: 0, count: 256)
        let count = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        var commands: [VibrationCommand] = []
        let ended = lock.withLock { () -> Bool in
            guard running, generation == epoch, self.descriptor == descriptor else { return false }
            guard count > 0 else {
                closeStream()
                return true
            }
            partial.append(contentsOf: buffer.prefix(count))
            while partial.count >= VibrationCommand.frameSize {
                let frame = Data(partial.prefix(VibrationCommand.frameSize))
                partial.removeFirst(VibrationCommand.frameSize)
                guard let command = VibrationCommand(frame: frame) else {
                    closeStream()
                    return true
                }
                commands.append(command)
            }
            return false
        }
        for command in commands { received(command) }
        if ended { retry(epoch: epoch) }
    }
}
