// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// The host's end of the capture stream (`CaptureProtocol`): it connects to
/// the guest's SurfaceFlinger, answers its hello, and hands each request to
/// the handler, one at a time, writing the answers back. A request that a
/// newer one of the same kind follows before the handler took it is
/// answered `unavailable` instead, so a host that fell behind draws only the
/// newest. Nothing is drawn unless the guest asks.
///
/// The opener must bound its connect wait (the app uses 250 ms). A guest
/// without the listener refuses; the stream tries again after 1 s, doubling
/// to `retryDelay`, and at once after a connection it had ends. A stop closes
/// the connection, and an answer to a stopped or replaced connection is
/// dropped.
public final class CaptureStream: @unchecked Sendable {
    public enum Event: Sendable, Equatable {
        /// The guest said hello at this version, and requests may follow.
        case connected(version: UInt32)
        /// A connection attempt failed: the guest has no capture stream yet,
        /// or at all.
        case attemptFailed
        /// The connection ended without a stop.
        case lost
    }

    /// Draws the answer to a request and calls the completion once, on any
    /// thread.
    public typealias Handler = @Sendable (
        CaptureProtocol.Request, @escaping @Sendable (CaptureProtocol.Answer) -> Void
    ) -> Void

    private let opener: any GuestStreamOpener
    private let retryDelay: DispatchTimeInterval
    private let writeTimeout: TimeInterval
    private let events: @Sendable (Event) -> Void
    private let handler: Handler
    private let queue = DispatchQueue(label: "andarium-capture-stream")
    private let writer = DispatchQueue(label: "andarium-capture-stream-writer")
    // Everything below is the queue's.
    private var running = false
    private var generation: UInt64 = 0
    private var descriptor: Int32 = -1
    private var reader: DispatchSourceRead?
    private var inbox: [UInt8] = []
    private var greeted = false
    private var waiting: [CaptureProtocol.Request] = []
    private var drawing = false
    private var failures = 0
    /// Tells the current connection from earlier ones of the same start.
    private var connection: UInt64 = 0

    /// `events` is called on the stream's own queue, in order.
    public init(
        opener: any GuestStreamOpener, retryDelay: DispatchTimeInterval = .seconds(30),
        writeTimeout: TimeInterval = 5,
        events: @escaping @Sendable (Event) -> Void = { _ in },
        handler: @escaping Handler
    ) {
        self.opener = opener
        self.retryDelay = retryDelay
        self.writeTimeout = writeTimeout
        self.events = events
        self.handler = handler
    }

    deinit {
        if let reader { reader.cancel() } else if descriptor >= 0 { Darwin.close(descriptor) }
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            generation &+= 1
            failures = 0
            connect(epoch: generation)
        }
    }

    public func stop() {
        queue.sync {
            running = false
            generation &+= 1
            closeConnection()
        }
    }

    // MARK: Connection

    private func connect(epoch: UInt64) {
        guard running, generation == epoch, descriptor < 0 else { return }
        guard let opened = try? opener.openStream() else {
            events(.attemptFailed)
            failures += 1
            let delay = min(1 << min(failures - 1, 5), retryDelaySeconds)
            queue.asyncAfter(deadline: .now() + .seconds(delay)) { [self] in connect(epoch: epoch) }
            return
        }
        var one: Int32 = 1
        guard setsockopt(opened, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
            fcntl(opened, F_SETFL, fcntl(opened, F_GETFL) | O_NONBLOCK) == 0
        else {
            Darwin.close(opened)
            events(.attemptFailed)
            queue.asyncAfter(deadline: .now() + retryDelay) { [self] in connect(epoch: epoch) }
            return
        }
        failures = 0
        connection &+= 1
        descriptor = opened
        inbox = []
        greeted = false
        waiting = []
        drawing = false
        let source = DispatchSource.makeReadSource(fileDescriptor: opened, queue: queue)
        source.setEventHandler { [weak self] in self?.read(from: opened, epoch: epoch) }
        source.setCancelHandler { Darwin.close(opened) }
        reader = source
        source.resume()
    }

    private var retryDelaySeconds: Int {
        if case let .seconds(seconds) = retryDelay { return max(seconds, 1) }
        return 1
    }

    private func closeConnection() {
        guard descriptor >= 0 else { return }
        descriptor = -1
        if let reader {
            self.reader = nil
            reader.cancel()
        }
        inbox = []
        waiting = []
        greeted = false
        drawing = false
    }

    /// The connection ended or broke the protocol: report it and connect again.
    private func drop(epoch: UInt64) {
        guard running, generation == epoch, descriptor >= 0 else { return }
        closeConnection()
        events(.lost)
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [self] in connect(epoch: epoch) }
    }

    // MARK: Requests

    private func read(from descriptor: Int32, epoch: UInt64) {
        guard generation == epoch, self.descriptor == descriptor else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
        if count < 0, errno == EAGAIN || errno == EINTR { return }
        guard count > 0 else { return drop(epoch: epoch) }
        inbox.append(contentsOf: buffer[..<count])
        if !greeted {
            guard inbox.count >= CaptureProtocol.helloSize else { return }
            guard let version = CaptureProtocol.guestVersion(Array(inbox[..<CaptureProtocol.helloSize])) else {
                return drop(epoch: epoch)
            }
            inbox.removeFirst(CaptureProtocol.helloSize)
            greeted = true
            write(CaptureProtocol.hostHello(), epoch: epoch)
            events(.connected(version: version))
        }
        while inbox.count >= CaptureProtocol.requestSize {
            guard let request = CaptureProtocol.request(Array(inbox[..<CaptureProtocol.requestSize])) else {
                return drop(epoch: epoch)
            }
            inbox.removeFirst(CaptureProtocol.requestSize)
            waiting.append(request)
        }
        next(epoch: epoch)
    }

    /// Hands the oldest waiting request to the handler, unless one is being
    /// drawn; one that a newer request of its kind follows is answered
    /// unavailable instead.
    private func next(epoch: UInt64) {
        while !drawing, generation == epoch, descriptor >= 0, !waiting.isEmpty {
            let request = waiting.removeFirst()
            if waiting.contains(where: { $0.kind == request.kind }) {
                write(CaptureProtocol.reply(to: request, .unavailable), epoch: epoch)
                continue
            }
            drawing = true
            let current = connection
            handler(request) { [weak self] answer in
                guard let self else { return }
                self.queue.async {
                    guard self.generation == epoch, self.connection == current, self.descriptor >= 0 else { return }
                    self.drawing = false
                    self.write(CaptureProtocol.reply(to: request, answer), epoch: epoch)
                    self.next(epoch: epoch)
                }
            }
        }
    }

    /// Writes `data` whole, in order with the other writes, waiting for the
    /// guest to take it for at most `writeTimeout`; a guest that takes
    /// nothing for that long loses the connection.
    private func write(_ data: Data, epoch: UInt64) {
        let descriptor = self.descriptor
        guard descriptor >= 0 else { return }
        writer.async { [self] in
            let deadline = Date().addingTimeInterval(writeTimeout)
            var offset = 0
            var failed = false
            data.withUnsafeBytes { bytes in
                while offset < bytes.count {
                    guard queue.sync(execute: { generation == epoch && self.descriptor == descriptor }) else {
                        failed = true
                        return
                    }
                    let sent = Darwin.send(descriptor, bytes.baseAddress! + offset, bytes.count - offset, MSG_DONTWAIT)
                    if sent > 0 {
                        offset += sent
                        continue
                    }
                    if sent < 0, errno == EINTR { continue }
                    guard sent < 0, errno == EAGAIN || errno == ENOBUFS, Date() < deadline else {
                        failed = true
                        return
                    }
                    var ready = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&ready, 1, 50)
                }
            }
            if failed { queue.async { [self] in drop(epoch: epoch) } }
        }
    }
}
