// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation

/// What the host and the guest's host services application
/// (`org.idroid.host`) say on vsock 5557. Each frame is a little-endian
/// header length (1 through 64 KiB) and body length (at most 64 MiB), a UTF-8
/// JSON header whose `t` names the message, and the body. A side ignores a
/// message or a field it does not know.
public enum HostServicesMessage: Equatable, Sendable {
    /// The host says it first on each connection, and the guest answers.
    case hello(version: Int, capabilities: [String])
    /// Text on one side's clipboard, for the other's. `sensitive` is Android's
    /// `ClipDescription.EXTRA_IS_SENSITIVE`.
    case clipboard(text: String, sensitive: Bool)
    /// The host's appearance and languages, which the guest applies.
    case config(HostServicesConfig)
    /// What a person shared with "Share via iOS" in Android's share sheet.
    case share(text: String?, subject: String?, files: [SharedFile])
    /// A message of a kind this side does not know.
    case unknown(type: String)

    public static let version = 1
    public static let maximumHeader = 64 * 1024
    public static let maximumBody = 64 * 1024 * 1024
    public static let maximumClipboard = 1024 * 1024

    public struct SharedFile: Equatable, Sendable {
        public var name: String
        public var mime: String
        public var data: Data

        public init(name: String, mime: String, data: Data) {
            self.name = name
            self.mime = mime
            self.data = data
        }
    }

    public enum Failure: Error, Equatable {
        case tooLarge
        case malformed
    }

    /// The message's frame.
    public func frame() throws -> Data {
        var header: [String: Any]
        var body = Data()
        switch self {
        case let .hello(version, capabilities):
            header = ["t": "hello", "v": version, "caps": capabilities]
        case let .clipboard(text, sensitive):
            header = ["t": "clipboard", "mime": "text/plain", "sensitive": sensitive]
            body = Data(text.utf8)
            guard body.count <= Self.maximumClipboard else { throw Failure.tooLarge }
        case let .config(config):
            header = ["t": "config"]
            if let night = config.night { header["night"] = night }
            if let locales = config.locales { header["locales"] = locales.joined(separator: ",") }
            if let fontScale = config.fontScale { header["fontScale"] = fontScale }
        case let .share(text, subject, files):
            header = ["t": "share"]
            if let text { header["text"] = text }
            if let subject { header["subject"] = subject }
            if !files.isEmpty {
                header["files"] = files.map { ["name": $0.name, "mime": $0.mime, "size": $0.data.count] }
            }
            for file in files { body.append(file.data) }
        case let .unknown(type):
            header = ["t": type]
        }
        let encoded = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        guard encoded.count <= Self.maximumHeader, body.count <= Self.maximumBody else { throw Failure.tooLarge }
        var frame = Data(capacity: 8 + encoded.count + body.count)
        for length in [UInt32(encoded.count), UInt32(body.count)] {
            withUnsafeBytes(of: length.littleEndian) { frame.append(contentsOf: $0) }
        }
        frame.append(encoded)
        frame.append(body)
        return frame
    }

    /// The message a frame's header and body hold.
    static func decode(header: Data, body: Data) throws -> HostServicesMessage {
        guard let fields = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any],
              let type = fields["t"] as? String
        else { throw Failure.malformed }
        switch type {
        case "hello":
            return .hello(version: fields["v"] as? Int ?? 0, capabilities: fields["caps"] as? [String] ?? [])
        case "clipboard":
            guard body.count <= maximumClipboard, let text = String(data: body, encoding: .utf8) else {
                throw Failure.malformed
            }
            return .clipboard(text: text, sensitive: fields["sensitive"] as? Bool ?? false)
        case "config":
            let locales = (fields["locales"] as? String).map {
                $0.split(separator: ",").map { String($0) }.filter { !$0.isEmpty }
            }
            return .config(HostServicesConfig(
                night: fields["night"] as? Bool, locales: locales,
                fontScale: (fields["fontScale"] as? NSNumber)?.doubleValue))
        case "share":
            var files: [SharedFile] = []
            var offset = body.startIndex
            for entry in fields["files"] as? [[String: Any]] ?? [] {
                guard let size = entry["size"] as? Int, size >= 0, body.endIndex - offset >= size else {
                    throw Failure.malformed
                }
                files.append(SharedFile(
                    name: entry["name"] as? String ?? "", mime: entry["mime"] as? String ?? "",
                    data: body.subdata(in: offset..<(offset + size))))
                offset += size
            }
            guard offset == body.endIndex else { throw Failure.malformed }
            return .share(text: fields["text"] as? String, subject: fields["subject"] as? String, files: files)
        default:
            return .unknown(type: type)
        }
    }
}

/// The host's appearance and languages. A nil field leaves the guest's own.
public struct HostServicesConfig: Equatable, Sendable {
    public var night: Bool?
    /// BCP 47 tags, most preferred first.
    public var locales: [String]?
    public var fontScale: Double?

    public init(night: Bool? = nil, locales: [String]? = nil, fontScale: Double? = nil) {
        self.night = night
        self.locales = locales
        self.fontScale = fontScale
    }

    /// Android's font scale for the host's body text size: the ratio to the
    /// 17-point body text of the default size, to two decimals. The guest
    /// keeps it within its own range.
    public static func fontScale(bodyPointSize: Double) -> Double? {
        guard bodyPointSize.isFinite, bodyPointSize > 0 else { return nil }
        return (bodyPointSize / 17 * 100).rounded() / 100
    }
}

/// Reassembles the frames of a byte stream.
public struct HostServicesDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    /// The messages `data` completes. A frame out of range or one that does
    /// not decode throws, and the connection is then of no further use.
    public mutating func feed(_ data: Data) throws -> [HostServicesMessage] {
        buffer.append(data)
        var messages: [HostServicesMessage] = []
        while buffer.count >= 8 {
            let (headerLength, bodyLength) = buffer.withUnsafeBytes {
                (Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))),
                 Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))))
            }
            guard (1...HostServicesMessage.maximumHeader).contains(headerLength),
                  bodyLength <= HostServicesMessage.maximumBody
            else { throw HostServicesMessage.Failure.malformed }
            guard buffer.count >= 8 + headerLength + bodyLength else { break }
            let start = buffer.startIndex + 8
            let header = buffer.subdata(in: start..<(start + headerLength))
            let body = buffer.subdata(in: (start + headerLength)..<(start + headerLength + bodyLength))
            buffer.removeFirst(8 + headerLength + bodyLength)
            messages.append(try HostServicesMessage.decode(header: header, body: body))
        }
        return messages
    }
}

/// The connection to the guest's host services. It opens the stream with
/// `opener`, says hello, and reports the guest's answer as `connected`; every
/// other message arrives as `message`. Writes never block: what the socket
/// does not take waits, up to `maximumPending` bytes, beyond which a message
/// is dropped. A connection that fails or ends is opened again after a delay
/// that doubles up to `maximumRetryMilliseconds` and starts over once the
/// guest has answered. Events arrive on the stream's own queue, and a stop discards a
/// connection still being opened.
public final class HostServicesStream: @unchecked Sendable {
    public static let port: UInt32 = 5557
    public static let capabilities = ["clipboard", "config", "share"]
    public static let maximumPending = 80 * 1024 * 1024

    public enum Event: Sendable {
        case connected(capabilities: [String])
        case disconnected
        case message(HostServicesMessage)
    }

    private let opener: any GuestStreamOpener
    private let events: @Sendable (Event) -> Void
    private let initialRetryMilliseconds: Int
    private let maximumRetryMilliseconds: Int
    private let queue = DispatchQueue(label: "andarium-host-services")

    // Every field below is used on `queue` alone.
    private var running = false
    private var generation: UInt64 = 0
    private var descriptor: Int32 = -1
    private var closer: Closer?
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var pending = Data()
    private var decoder = HostServicesDecoder()
    private var greeted = false
    private var retryMilliseconds: Int

    public init(
        opener: any GuestStreamOpener,
        initialRetryMilliseconds: Int = 1000,
        maximumRetryMilliseconds: Int = 30000,
        events: @escaping @Sendable (Event) -> Void
    ) {
        self.opener = opener
        self.events = events
        self.initialRetryMilliseconds = initialRetryMilliseconds
        self.maximumRetryMilliseconds = maximumRetryMilliseconds
        retryMilliseconds = initialRetryMilliseconds
    }

    deinit {
        // The queue's blocks hold the stream, so none is left to run.
        if let reader { reader.cancel() }
        if let writer { writer.cancel() }
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            generation &+= 1
            retryMilliseconds = initialRetryMilliseconds
            connect(epoch: generation)
        }
    }

    public func stop() {
        queue.async { [self] in
            running = false
            generation &+= 1
            if closeStream() { events(.disconnected) }
        }
    }

    /// Sends `message` on the connection there is now, if any.
    public func send(_ message: HostServicesMessage) {
        guard let frame = try? message.frame() else { return }
        queue.async { [self] in
            guard descriptor >= 0 else { return }
            guard pending.count + frame.count <= Self.maximumPending else {
                print("Andarium: a host services message was dropped: \(pending.count) bytes wait")
                return
            }
            pending.append(frame)
            flush()
        }
    }

    /// Closes the descriptor once the reader and the writer have both let it
    /// go, so a number another stream reuses is never closed.
    private final class Closer: @unchecked Sendable {
        let descriptor: Int32
        var holders = 1
        init(_ descriptor: Int32) { self.descriptor = descriptor }
        func release() {
            holders -= 1
            if holders == 0 { Darwin.close(descriptor) }
        }
    }

    private func connect(epoch: UInt64) {
        guard running, generation == epoch, descriptor < 0 else { return }
        guard let opened = try? opener.openStream() else { return retry(epoch: epoch) }
        guard running, generation == epoch else { Darwin.close(opened); return }
        var one: Int32 = 1
        guard setsockopt(opened, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              let hello = try? HostServicesMessage.hello(
                  version: HostServicesMessage.version, capabilities: Self.capabilities).frame()
        else {
            Darwin.close(opened)
            return retry(epoch: epoch)
        }
        descriptor = opened
        decoder = HostServicesDecoder()
        greeted = false
        let closer = Closer(opened)
        self.closer = closer
        let source = DispatchSource.makeReadSource(fileDescriptor: opened, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable(epoch: epoch) }
        source.setCancelHandler { closer.release() }
        reader = source
        source.resume()
        pending = hello
        flush()
    }

    private func retry(epoch: UInt64) {
        let delay = retryMilliseconds
        retryMilliseconds = min(retryMilliseconds * 2, maximumRetryMilliseconds)
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            self?.connect(epoch: epoch)
        }
    }

    /// Answers whether a connection was closed.
    private func closeStream() -> Bool {
        guard descriptor >= 0 else { return false }
        descriptor = -1
        pending.removeAll()
        let wasGreeted = greeted
        greeted = false
        if let writer {
            self.writer = nil
            writer.cancel()
        }
        if let reader {
            self.reader = nil
            reader.cancel()
        }
        closer = nil
        return wasGreeted
    }

    /// The connection ended without a stop.
    private func lost(epoch: UInt64) {
        guard generation == epoch else { return }
        if closeStream() { events(.disconnected) }
        retry(epoch: epoch)
    }

    private func flush() {
        while !pending.isEmpty, descriptor >= 0 {
            let sent = pending.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if sent > 0 {
                pending.removeFirst(sent)
            } else if sent < 0 && (errno == EAGAIN || errno == EINTR) {
                armWriter()
                return
            } else {
                return lost(epoch: generation)
            }
        }
        if let writer {
            self.writer = nil
            writer.cancel()
        }
    }

    private func armWriter() {
        guard writer == nil, let closer else { return }
        closer.holders += 1
        let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.flush() }
        source.setCancelHandler { closer.release() }
        writer = source
        source.resume()
    }

    private func readAvailable(epoch: UInt64) {
        guard generation == epoch, descriptor >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { return lost(epoch: epoch) }
        let messages: [HostServicesMessage]
        do {
            messages = try decoder.feed(Data(buffer.prefix(count)))
        } catch {
            return lost(epoch: epoch)
        }
        for message in messages {
            if case let .hello(_, capabilities) = message {
                guard !greeted else { continue }
                greeted = true
                retryMilliseconds = initialRetryMilliseconds
                events(.connected(capabilities: capabilities))
            } else {
                events(.message(message))
            }
        }
    }
}
