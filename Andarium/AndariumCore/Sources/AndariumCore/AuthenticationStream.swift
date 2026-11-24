// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// What the guest's fingerprint sensor asks, from its private protocol on
/// vsock 5561 (`android/lineage-24/overlay/fingerprint`). Each frame is 48
/// bytes, little endian: "AAU1", the kind, a request number, a value and 32
/// bytes of data.
public enum AuthenticationRequest: Equatable, Sendable {
    /// Ask the device owner; the result names the same request.
    case authenticate(UInt32)
    /// The guest ended the request, and no longer reads its result.
    case cancel(UInt32)

    public static let frameSize = 48

    public init?(frame: Data) {
        guard let (kind, request, _, _) = AuthenticationFrame.decode(frame), request != 0 else { return nil }
        switch kind {
        case 2: self = .authenticate(request)
        case 3: self = .cancel(request)
        default: return nil
        }
    }
}

/// What the device owner did.
public enum AuthenticationOutcome: UInt32, Sendable {
    case accepted = 0
    /// Not recognized.
    case rejected = 1
    /// By the owner, or by the system.
    case canceled = 2
    /// Too many attempts: the owner must enter the device's passcode.
    case lockedOut = 3
    /// Not enrolled, not allowed, or not in the foreground.
    case unavailable = 4
}

/// Whether the host can authenticate the device owner. `digest` names the
/// enrolled set (32 bytes) and changes whenever the owner adds or removes a
/// biometric; a host that has no enrolled set has none.
public struct AuthenticationState: Equatable, Sendable {
    public let enrolled: Bool
    public let lockedOut: Bool
    public let digest: Data?

    public static let none = AuthenticationState(enrolled: false, lockedOut: false, digest: nil)

    /// An enrolled set that the host can use, or that waits for the
    /// passcode. A set needs its 32-byte digest.
    public init?(lockedOut: Bool, digest: Data) {
        guard digest.count == 32, digest.contains(where: { $0 != 0 }) else { return nil }
        self.init(enrolled: true, lockedOut: lockedOut, digest: digest)
    }

    private init(enrolled: Bool, lockedOut: Bool, digest: Data?) {
        self.enrolled = enrolled
        self.lockedOut = lockedOut
        self.digest = digest
    }

    public var frame: Data {
        let flags: UInt32 = !enrolled ? 0 : lockedOut ? 2 : 1
        return AuthenticationFrame.encode(kind: 1, request: 0, value: flags, data: digest ?? Data(count: 32))
    }
}

enum AuthenticationFrame {
    static func encode(kind: UInt32, request: UInt32, value: UInt32, data: Data = Data(count: 32)) -> Data {
        var frame = Data("AAU1".utf8)
        for word in [kind, request, value] {
            var little = word.littleEndian
            withUnsafeBytes(of: &little) { frame.append(contentsOf: $0) }
        }
        frame.append(data.prefix(32))
        frame.append(Data(count: 32 - min(data.count, 32)))
        return frame
    }

    static func decode(_ frame: Data) -> (UInt32, UInt32, UInt32, Data)? {
        guard frame.count == AuthenticationRequest.frameSize,
              frame.prefix(4).elementsEqual(Array("AAU1".utf8)) else { return nil }
        func word(_ offset: Int) -> UInt32 {
            frame.dropFirst(offset).prefix(4).reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        return (word(4), word(8), word(12), Data(frame.dropFirst(16)))
    }

    static func result(_ request: UInt32, _ outcome: AuthenticationOutcome) -> Data {
        encode(kind: 4, request: request, value: outcome.rawValue)
    }
}

/// The connection to the guest's fingerprint sensor on vsock 5561: the guest
/// listens, the host sends its state as each connection opens and whenever it
/// changes, and requests arrive in order on the stream's queue. A connection
/// that fails or ends is tried again after `retryDelay`; a stop closes it, and
/// one completing after a stop is closed at once. A malformed frame ends the
/// connection.
public final class AuthenticationStream: @unchecked Sendable {
    public static let port: UInt32 = 5561
    private let opener: any GuestStreamOpener
    private let retryDelay: DispatchTimeInterval
    private let received: @Sendable (AuthenticationRequest) -> Void
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "andarium-authentication-stream")
    private var running = false
    private var generation: UInt64 = 0
    private var descriptor: Int32 = -1
    private var reader: DispatchSourceRead?
    private var partial = Data()
    private var state = AuthenticationState.none

    public init(
        opener: any GuestStreamOpener,
        retryDelay: DispatchTimeInterval = .seconds(1),
        received: @escaping @Sendable (AuthenticationRequest) -> Void
    ) {
        self.opener = opener
        self.retryDelay = retryDelay
        self.received = received
    }
    deinit { stop() }

    /// Connects, and tells each connection `state` until `update` replaces it.
    public func start(state: AuthenticationState) {
        let epoch: UInt64? = lock.withLock {
            self.state = state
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

    /// The host's state changed: the guest hears it now if connected, and on
    /// every later connection.
    public func update(_ state: AuthenticationState) {
        lock.withLock {
            guard state != self.state else { return }
            self.state = state
            send(state.frame)
        }
    }

    public func answer(_ request: UInt32, _ outcome: AuthenticationOutcome) {
        lock.withLock { send(AuthenticationFrame.result(request, outcome)) }
    }

    // Called with the lock held. A frame that does not go out whole ends the
    // connection.
    private func write(_ frame: Data) -> Bool {
        guard descriptor >= 0 else { return false }
        let sent = frame.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        guard sent == frame.count else {
            closeStream()
            return false
        }
        return true
    }

    // Called with the lock held: a frame for the connection that runs, if
    // any, which is tried again when the frame ends it.
    private func send(_ frame: Data) {
        guard descriptor >= 0 else { return }
        if !write(frame), running {
            let epoch = generation
            queue.async { [self] in connect(epoch: epoch) }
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
            guard descriptor < 0 else {
                Darwin.close(opened)
                return nil
            }
            var on: Int32 = 1
            setsockopt(opened, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            descriptor = opened
            partial.removeAll()
            let source = DispatchSource.makeReadSource(fileDescriptor: opened, queue: queue)
            source.setEventHandler { [weak self] in self?.read(from: opened, epoch: epoch) }
            source.setCancelHandler { Darwin.close(opened) }
            reader = source
            source.resume()
            return write(state.frame)
        }
        if connected == false { retry(epoch: epoch) }
    }

    private func retry(epoch: UInt64) {
        queue.asyncAfter(deadline: .now() + retryDelay) { [self] in connect(epoch: epoch) }
    }

    private func read(from descriptor: Int32, epoch: UInt64) {
        var buffer = [UInt8](repeating: 0, count: 512)
        let count = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        var requests: [AuthenticationRequest] = []
        let ended = lock.withLock { () -> Bool in
            guard running, generation == epoch, self.descriptor == descriptor else { return false }
            guard count > 0 else {
                closeStream()
                return true
            }
            partial.append(contentsOf: buffer.prefix(count))
            while partial.count >= AuthenticationRequest.frameSize {
                let frame = Data(partial.prefix(AuthenticationRequest.frameSize))
                partial.removeFirst(AuthenticationRequest.frameSize)
                guard let request = AuthenticationRequest(frame: frame) else {
                    closeStream()
                    return true
                }
                requests.append(request)
            }
            return false
        }
        for request in requests { received(request) }
        if ended { retry(epoch: epoch) }
    }
}
