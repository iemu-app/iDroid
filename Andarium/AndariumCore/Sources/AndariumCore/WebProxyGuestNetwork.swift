// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation
import Network

/// The guest's name servers (`net.dns`, host services capability
/// `net.dns`): those of Android's default network, and each VPN's with the
/// ranges of Linux users it carries. The guest sends them when it connects
/// and whenever they change; the web proxy looks a user's names up where
/// that user's own lookups would go.
public struct GuestDNS: Equatable, Sendable {
    public struct VPN: Equatable, Sendable {
        public var dns: [String]
        public var uids: [ClosedRange<Int>]

        public init(dns: [String], uids: [ClosedRange<Int>]) {
            self.dns = dns
            self.uids = uids
        }
    }

    /// What a host that takes `net.dns` names in its hello.
    public static let capability = "net.dns"
    /// The servers until the guest names any: the name server that host and
    /// tproxy modes give the guest.
    public static let standard = GuestDNS(default: ["10.255.255.254"], vpns: [])

    public var `default`: [String]
    public var vpns: [VPN]

    public init(default servers: [String], vpns: [VPN]) {
        self.default = servers
        self.vpns = vpns
    }

    /// The servers of Linux user `uid`: those of the first VPN whose ranges
    /// hold it (the default network's when that VPN names none), else the
    /// default network's.
    public func servers(uid: Int) -> [String] {
        guard let vpn = vpns.first(where: { $0.uids.contains { $0.contains(uid) } }), !vpn.dns.isEmpty else {
            return `default`
        }
        return vpn.dns
    }

    /// From a `net.dns` header: a server that is not an IP address, and a
    /// range whose ends are out of order, are left out.
    init(fields: [String: Any]) throws {
        func addresses(_ value: Any?) throws -> [String] {
            guard let value else { return [] }
            guard let list = value as? [String] else { throw HostServicesMessage.Failure.malformed }
            return list.filter(Self.isAddress)
        }
        `default` = try addresses(fields["default"])
        guard let vpns = fields["vpns"] as? [[String: Any]] ?? (fields["vpns"] == nil ? [] : nil) else {
            throw HostServicesMessage.Failure.malformed
        }
        self.vpns = try vpns.map { vpn in
            guard let ranges = vpn["uids"] as? [[Int]] ?? (vpn["uids"] == nil ? [] : nil) else {
                throw HostServicesMessage.Failure.malformed
            }
            return VPN(dns: try addresses(vpn["dns"]), uids: ranges.compactMap { range in
                guard range.count == 2, range[0] <= range[1] else { return nil }
                return range[0]...range[1]
            })
        }
    }

    var fields: [String: Any] {
        ["default": `default`, "vpns": vpns.map { ["dns": $0.dns, "uids": $0.uids.map { [$0.lowerBound, $0.upperBound] }] }]
    }

    static func isAddress(_ text: String) -> Bool {
        IPv4Address(text) != nil || IPv6Address(text) != nil
    }
}

/// How the pages of an Android application's WebViews reach the network,
/// by the guest's network mode (`GuestNetworkMode`), whether the
/// application answers its pages' requests itself (`intercepts`, through
/// the proxy) and whether it holds Android's INTERNET permission.
public enum WebProxyNetworkPolicy {
    /// Where an application's data store sends its loads.
    public enum Store: Equatable, Sendable {
        /// Straight to the network, as the device's own.
        case direct
        /// Through the proxy (`WebProxyServer`).
        case proxy
        /// To a proxy no connection reaches, so every load fails at once.
        case unreachable
    }

    /// Where the proxy sends what the application does not answer.
    public enum Upstream: Equatable, Sendable {
        /// Nowhere: the load fails as without a network.
        case refused
        /// The device's own connections.
        case device
        /// Connections of the guest's network stack as the application's
        /// Linux user (guest sockets), so the guest's routing, VPNs and
        /// firewall apply.
        case guest
    }

    /// In null mode no load reaches the network, though an application
    /// still answers its own; in host mode the stores of applications that
    /// do not answer load directly, as the device's, unless the application
    /// lacks INTERNET; in tproxy mode every store goes through the proxy,
    /// which reaches the network through the guest.
    public static func store(mode: GuestNetworkMode, intercepts: Bool, internet: Bool) -> Store {
        switch mode {
        case .none: intercepts ? .proxy : .unreachable
        case .host: intercepts ? .proxy : internet ? .direct : .unreachable
        case .transparentProxy: .proxy
        }
    }

    public static func upstream(mode: GuestNetworkMode, internet: Bool) -> Upstream {
        guard internet else { return .refused }
        switch mode {
        case .none: return .refused
        case .host: return .device
        case .transparentProxy: return .guest
        }
    }
}

/// The guest's network stack as the web proxy uses it: TCP connections and
/// name lookups of a Linux user of the guest, through guest sockets
/// (`connect_guest_socket` of the Kernarium runtime). `open` opens one:
/// (uid, UDP rather than TCP, address, port, timeout in milliseconds) gives
/// a connected descriptor the caller then owns, or a negated errno; it
/// blocks.
public final class WebProxyGuestNetwork: @unchecked Sendable {
    public typealias Open = @Sendable (_ uid: Int, _ udp: Bool, _ address: String, _ port: UInt16,
                                       _ timeoutMilliseconds: Int) -> Int32

    private let open: Open
    private let lock = NSLock()
    private var _dns = GuestDNS.standard
    private var cache: [String: (addresses: [String], expires: Date)] = [:]
    /// How long a connect may take, and a name server's answer.
    public var connectTimeout: Duration = .seconds(15)
    public var lookupTimeout: Duration = .seconds(2)

    public init(open: @escaping Open) {
        self.open = open
    }

    /// The guest's name servers; a change forgets the names looked up.
    public var dns: GuestDNS {
        get { lock.withLock { _dns } }
        set {
            lock.withLock {
                if _dns != newValue { cache.removeAll() }
                _dns = newValue
            }
        }
    }

    /// A TCP connection of Linux user `uid` to `authority`, through the
    /// addresses its name has in turn.
    func connect(_ authority: WebProxyAuthority, uid: Int) async throws -> WebProxyStream {
        let addresses = try await resolve(authority.host, uid: uid)
        var failure: URLError = URLError(.cannotConnectToHost)
        let milliseconds = Int(connectTimeout.components.seconds * 1000)
        for address in addresses.prefix(4) {
            let descriptor = await blocking { [open] in
                open(uid, false, address, UInt16(authority.port), milliseconds)
            }
            if descriptor >= 0 { return WebProxyStream(descriptor: WebProxyDescriptor(descriptor)) }
            failure = Self.failure(errno: -descriptor)
        }
        throw failure
    }

    /// The addresses of `host` for Linux user `uid` (an address is its own),
    /// IPv4 first.
    public func resolve(_ host: String, uid: Int) async throws -> [String] {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if GuestDNS.isAddress(bare) { return [bare] }
        let servers = Array(dns.servers(uid: uid).prefix(3))
        let key = servers.joined(separator: ",") + "|" + uid.description + "|" + bare.lowercased()
        if let cached = lock.withLock({ cache[key] }), cached.expires > Date() { return cached.addresses }
        guard !servers.isEmpty else { throw URLError(.cannotFindHost) }
        async let four = lookup(bare, type: WebProxyDNS.a, uid: uid, servers: servers)
        async let six = lookup(bare, type: WebProxyDNS.aaaa, uid: uid, servers: servers)
        let answers = [await four, await six]
        let addresses = answers.flatMap { (try? $0.get().addresses) ?? [] }
        guard !addresses.isEmpty else {
            for answer in answers { if case let .failure(error) = answer { throw error } }
            throw URLError(.cannotFindHost)
        }
        let ttl = answers.compactMap { try? $0.get().ttl }.min() ?? 60
        lock.withLock {
            cache[key] = (addresses, Date().addingTimeInterval(Double(min(max(ttl, 5), 300))))
            if cache.count > 512 { cache.removeAll() }
        }
        return addresses
    }

    private func lookup(_ name: String, type: UInt16, uid: Int, servers: [String]) async
        -> Result<WebProxyDNS.Answer, URLError> {
        guard let query = WebProxyDNS.query(id: 0, name: name, type: type) else {
            return .failure(URLError(.cannotFindHost))
        }
        var failure = URLError(.cannotFindHost)
        let milliseconds = Int(lookupTimeout.components.seconds * 1000)
        for _ in 0..<2 {
            for server in servers {
                let id = UInt16.random(in: 0...UInt16.max)
                var message = query
                message[0] = UInt8(id >> 8)
                message[1] = UInt8(id & 0xff)
                let sent = message
                let outcome = await blocking { [open] () -> Result<WebProxyDNS.Answer, URLError> in
                    let descriptor = open(uid, true, server, 53, milliseconds)
                    guard descriptor >= 0 else { return .failure(Self.failure(errno: -descriptor)) }
                    defer { Darwin.close(descriptor) }
                    return Self.exchange(descriptor, sent, id: id, type: type, milliseconds: milliseconds)
                }
                switch outcome {
                case .success: return outcome
                case let .failure(error):
                    // A name that does not exist does not exist on the next server either.
                    if error.code == .cannotFindHost, error.errorUserInfo["nxdomain"] != nil { return outcome }
                    failure = error
                }
            }
        }
        return .failure(failure)
    }

    /// Sends a query on a connected datagram descriptor and waits for its answer.
    private static func exchange(_ descriptor: Int32, _ query: Data, id: UInt16, type: UInt16,
                                 milliseconds: Int) -> Result<WebProxyDNS.Answer, URLError> {
        let sent = query.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        guard sent == query.count else { return .failure(URLError(.cannotFindHost)) }
        let deadline = Date().addingTimeInterval(Double(milliseconds) / 1000)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let left = Int(deadline.timeIntervalSinceNow * 1000)
            guard left > 0 else { return .failure(URLError(.timedOut)) }
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&ready, 1, Int32(left)) == 1 else { continue }
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            guard count > 0 else { return .failure(URLError(.cannotFindHost)) }
            do {
                return .success(try WebProxyDNS.answer(Data(buffer[0..<count]), id: id, type: type))
            } catch WebProxyDNS.Failure.otherQuery {
                continue
            } catch WebProxyDNS.Failure.noSuchName {
                return .failure(URLError(.cannotFindHost, userInfo: ["nxdomain": true]))
            } catch {
                return .failure(URLError(.cannotFindHost))
            }
        }
    }

    /// The URL error for a guest socket's failed connect.
    static func failure(errno: Int32) -> URLError {
        switch errno {
        case ETIMEDOUT: URLError(.timedOut)
        case EPERM, EACCES, ENODEV, ENETDOWN: URLError(.notConnectedToInternet)
        case ENETUNREACH, EHOSTUNREACH: URLError(.cannotConnectToHost)
        default: URLError(.cannotConnectToHost)
        }
    }

    private func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
        }
    }
}

/// DNS messages, as far as a stub resolver asks for addresses (RFC 1035,
/// RFC 3596).
enum WebProxyDNS {
    static let a: UInt16 = 1
    static let aaaa: UInt16 = 28

    struct Answer: Equatable, Sendable {
        var addresses: [String]
        /// Seconds, the least of the answer's records'.
        var ttl: Int
    }

    enum Failure: Error, Equatable {
        case malformed
        /// The answer of another query.
        case otherQuery
        case noSuchName
        case failed(rcode: Int)
    }

    /// A recursive query for `name`'s records of `type`; nil for a name DNS cannot carry.
    static func query(id: UInt16, name: String, type: UInt16) -> Data? {
        var message = Data([UInt8(id >> 8), UInt8(id & 0xff), 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0])
        let labels = name.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        let trimmed = labels.last?.isEmpty == true ? labels.dropLast() : labels[...]
        guard !trimmed.isEmpty, name.utf8.count <= 253 else { return nil }
        for label in trimmed {
            let bytes = Array(label.utf8)
            guard (1...63).contains(bytes.count) else { return nil }
            message.append(UInt8(bytes.count))
            message.append(contentsOf: bytes)
        }
        message.append(contentsOf: [0, UInt8(type >> 8), UInt8(type & 0xff), 0, 1])
        return message
    }

    /// The addresses of `type` an answer to query `id` holds.
    static func answer(_ message: Data, id: UInt16, type: UInt16) throws -> Answer {
        let bytes = [UInt8](message)
        guard bytes.count >= 12 else { throw Failure.malformed }
        func u16(_ at: Int) throws -> Int {
            guard at + 2 <= bytes.count else { throw Failure.malformed }
            return Int(bytes[at]) << 8 | Int(bytes[at + 1])
        }
        guard try u16(0) == Int(id), bytes[2] & 0x80 != 0 else { throw Failure.otherQuery }
        let rcode = Int(bytes[3] & 0x0f)
        if rcode == 3 { throw Failure.noSuchName }
        guard rcode == 0 else { throw Failure.failed(rcode: rcode) }
        let questions = try u16(4)
        let answers = try u16(6)
        func skipName(_ at: Int) throws -> Int {
            var at = at
            while true {
                guard at < bytes.count else { throw Failure.malformed }
                let length = Int(bytes[at])
                if length == 0 { return at + 1 }
                if length & 0xc0 == 0xc0 { return at + 2 }
                guard length & 0xc0 == 0 else { throw Failure.malformed }
                at += 1 + length
            }
        }
        var at = 12
        for _ in 0..<questions { at = try skipName(at) + 4 }
        var addresses: [String] = []
        var ttl = Int.max
        for _ in 0..<answers {
            at = try skipName(at)
            let recordType = try u16(at)
            let recordClass = try u16(at + 2)
            guard at + 10 <= bytes.count else { throw Failure.malformed }
            let seconds = Int(bytes[at + 4]) << 24 | Int(bytes[at + 5]) << 16 | Int(bytes[at + 6]) << 8 | Int(bytes[at + 7])
            let length = try u16(at + 8)
            at += 10
            guard at + length <= bytes.count else { throw Failure.malformed }
            if recordClass == 1, recordType == Int(type), length == (type == a ? 4 : 16) {
                var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                let family = type == a ? AF_INET : AF_INET6
                _ = Array(bytes[at..<at + length]).withUnsafeBytes { inet_ntop(family, $0.baseAddress, &text, socklen_t(text.count)) }
                addresses.append(String(cString: text))
                ttl = min(ttl, seconds)
            }
            at += length
        }
        return Answer(addresses: addresses, ttl: ttl == .max ? 60 : ttl)
    }
}

/// A connected stream descriptor (a guest socket's host end) read and
/// written without blocking: a read waits for readability, and writes
/// queue in order.
final class WebProxyDescriptor: @unchecked Sendable {
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "andarium.web-proxy.descriptor")
    // On `queue`.
    private let readable: DispatchSourceRead
    private let writable: DispatchSourceWrite
    private var reading = false
    private var writing = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var pending = Data()
    private var closing = false
    private var closed = false

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        var on: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        readable = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        writable = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        readable.setEventHandler { [unowned self] in
            readable.suspend()
            reading = false
            waiter?.resume()
            waiter = nil
        }
        writable.setEventHandler { [unowned self] in
            writable.suspend()
            writing = false
            flush()
        }
        // The descriptor closes once neither source watches it.
        let watching = DispatchGroup()
        for source in [readable as DispatchSourceProtocol, writable] {
            watching.enter()
            source.setCancelHandler { watching.leave() }
        }
        watching.notify(queue: queue) { Darwin.close(descriptor) }
    }

    deinit {
        // A source must be resumed to be cancelled; closing cancels both.
        if !closed {
            if !reading { readable.resume() }
            if !writing { writable.resume() }
            readable.cancel()
            writable.cancel()
        }
    }

    /// Up to `maximum` bytes; nil at the end of the stream, or once closed.
    func read(maximum: Int) async throws -> Data? {
        while true {
            let attempt: Result<Data?, any Error>? = queue.sync {
                if closed { return .success(nil) }
                var buffer = [UInt8](repeating: 0, count: maximum)
                let count = Darwin.read(descriptor, &buffer, maximum)
                if count > 0 { return .success(Data(buffer[0..<count])) }
                if count == 0 { return .success(nil) }
                if errno == EAGAIN || errno == EINTR { return nil }
                return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
            if let attempt { return try attempt.get() }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                queue.async { [self] in
                    guard !closed else { return done.resume() }
                    waiter = done
                    if !reading {
                        reading = true
                        readable.resume()
                    }
                }
            }
        }
    }

    func write(_ data: Data) {
        queue.async { [self] in
            guard !closed, !closing else { return }
            pending.append(data)
            flush()
        }
    }

    /// Closes the descriptor once what was written has gone.
    func closeAfterWriting() {
        queue.async { [self] in
            closing = true
            flush()
        }
    }

    func close() {
        queue.async { [self] in finish() }
    }

    /// On `queue`.
    private func flush() {
        while !pending.isEmpty, !closed {
            let count = pending.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                pending.removeFirst(count)
                continue
            }
            if count < 0, errno == EAGAIN || errno == EINTR {
                if !writing {
                    writing = true
                    writable.resume()
                }
                return
            }
            pending.removeAll()
        }
        if closing { finish() }
    }

    /// On `queue`.
    private func finish() {
        guard !closed else { return }
        closed = true
        pending.removeAll()
        waiter?.resume()
        waiter = nil
        if !reading { readable.resume() }
        if !writing { writable.resume() }
        readable.cancel()
        writable.cancel()
    }
}
