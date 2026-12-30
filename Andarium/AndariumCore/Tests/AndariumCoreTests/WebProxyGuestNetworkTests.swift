// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation
import Network
import Testing
@testable import AndariumCore

// How WebView loads follow the guest's network mode: the guest's name
// servers (`net.dns`) and whether an application holds INTERNET
// (`webview.create`), the routing table of data stores and the proxy's
// upstream, DNS messages, and the proxy's tunnels and own connections
// through a stand-in for guest sockets.
struct GuestDNSTests {
    private func decode(_ header: [String: Any]) throws -> HostServicesMessage {
        try HostServicesMessage.decode(header: try JSONSerialization.data(withJSONObject: header), body: Data())
    }

    @Test func aGuestThatDoesNotSayHoldsInternet() throws {
        #expect(try decode(["t": "webview.create", "id": 3, "uid": 10061])
                    == .webView(.create(id: 3, app: .init(uid: 10061), internet: true)))
        #expect(try decode(["t": "webview.create", "id": 3, "uid": 10061, "internet": false])
                    == .webView(.create(id: 3, app: .init(uid: 10061), internet: false)))
        // Every message that names an application carries it; the latest holds.
        let named: [([String: Any], WebViewMessage)] = [
            (["t": "webview.cookies.watch", "uid": 10061, "internet": false], .watchCookies(app: .init(uid: 10061), internet: false)),
            (["t": "webview.cookie.set", "uid": 10061, "url": "https://a.test/", "value": "a=1", "internet": false],
             .setCookie(app: .init(uid: 10061), url: "https://a.test/", value: "a=1", internet: false)),
            (["t": "webview.cookies.remove", "uid": 10061, "session": true, "internet": false],
             .removeCookies(app: .init(uid: 10061), sessionOnly: true, internet: false)),
            (["t": "webview.storage", "uid": 10061, "req": 4, "op": "origins", "internet": false],
             .api(.storage(app: .init(uid: 10061), request: 4, operation: .origins, origin: nil, internet: false))),
        ]
        for (header, message) in named {
            #expect(try decode(header) == .webView(message))
            #expect(message.application?.app.uid == 10061 && message.application?.internet == false)
            var without = header
            without["internet"] = nil
            guard case let .webView(decoded) = try decode(without) else { Issue.record("not webview"); continue }
            #expect(decoded.application?.internet == true)
        }
        #expect(WebViewMessage.create(id: 3, app: .init(uid: 10061), internet: false).application?.internet == false)
        #expect(WebViewMessage.destroy(id: 3).application == nil)
    }

    @Test func usersReachTheServersOfTheirNetwork() throws {
        let message = try decode([
            "t": "net.dns", "default": ["10.255.255.254", "not-an-address"],
            "vpns": [["dns": ["192.0.2.1", "2001:db8::53"], "uids": [[10000, 19999], [5, 1]]],
                     ["dns": [], "uids": [[20000, 20000]]]],
        ])
        guard case let .networkDNS(dns) = message else { Issue.record("not net.dns: \(message)"); return }
        #expect(dns.default == ["10.255.255.254"])
        #expect(dns.vpns.first?.uids == [10000...19999])
        #expect(dns.servers(uid: 10061) == ["192.0.2.1", "2001:db8::53"])
        #expect(dns.servers(uid: 1000) == ["10.255.255.254"])
        // A VPN that names no server leaves its users the default network's.
        #expect(dns.servers(uid: 20000) == ["10.255.255.254"])
        #expect(try decode(["t": "net.dns"]) == .networkDNS(GuestDNS(default: [], vpns: [])))
        #expect(throws: HostServicesMessage.Failure.self) { try decode(["t": "net.dns", "default": "198.51.100.1"]) }
        #expect(throws: HostServicesMessage.Failure.self) { try decode(["t": "net.dns", "vpns": [["uids": 5]]]) }
        #expect(GuestDNS.standard.servers(uid: 10061) == ["10.255.255.254"])
    }

    @Test func theHostOffersTheGuestsNameServers() {
        #expect(HostServicesStream.capabilities.contains("net.dns"))
    }
}

struct WebProxyNetworkPolicyTests {
    @Test func storesFollowTheGuestsNetworkMode() {
        typealias P = WebProxyNetworkPolicy
        for internet in [true, false] {
            #expect(P.store(mode: .none, intercepts: false, internet: internet) == .unreachable)
            #expect(P.store(mode: .none, intercepts: true, internet: internet) == .proxy)
            #expect(P.store(mode: .host, intercepts: true, internet: internet) == .proxy)
            #expect(P.store(mode: .transparentProxy, intercepts: false, internet: internet) == .proxy)
            #expect(P.store(mode: .transparentProxy, intercepts: true, internet: internet) == .proxy)
        }
        #expect(P.store(mode: .host, intercepts: false, internet: true) == .direct)
        #expect(P.store(mode: .host, intercepts: false, internet: false) == .unreachable)
    }

    @Test func theProxyReachesTheNetworkTheGuestWould() {
        typealias P = WebProxyNetworkPolicy
        #expect(P.upstream(mode: .none, internet: true) == .refused)
        #expect(P.upstream(mode: .host, internet: true) == .device)
        #expect(P.upstream(mode: .transparentProxy, internet: true) == .guest)
        for mode in GuestNetworkMode.allCases { #expect(P.upstream(mode: mode, internet: false) == .refused) }
    }
}

struct WebProxyDNSTests {
    /// An answer to `query`: `records` of (type, data), the first a CNAME
    /// whose owner points at the question, the rest owned by a compression
    /// pointer to it.
    static func answer(to query: [UInt8], rcode: UInt8 = 0, records: [(UInt16, [UInt8])]) -> [UInt8] {
        var message = Array(query)
        message[2] = 0x81
        message[3] = 0x80 | rcode
        message[7] = UInt8(records.count)
        for (type, data) in records {
            message += [0xc0, 12, UInt8(type >> 8), UInt8(type & 0xff), 0, 1, 0, 0, 0x01, 0x2c,
                        0, UInt8(data.count)] + data
        }
        return message
    }

    @Test func queriesAskForOneNamesRecords() throws {
        let query = try #require(WebProxyDNS.query(id: 0x1234, name: "WWW.Example.org.", type: WebProxyDNS.aaaa))
        #expect([UInt8](query) == [0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                                   3, 0x77, 0x77, 0x77, 7, 0x65, 0x78, 0x61, 0x6d, 0x70, 0x6c, 0x65,
                                   3, 0x6f, 0x72, 0x67, 0, 0, 28, 0, 1])
        #expect(WebProxyDNS.query(id: 1, name: "a..b", type: 1) == nil)
        #expect(WebProxyDNS.query(id: 1, name: String(repeating: "x", count: 64) + ".org", type: 1) == nil)
    }

    @Test func answersGiveTheirAddresses() throws {
        let query = [UInt8](try #require(WebProxyDNS.query(id: 7, name: "example.org", type: WebProxyDNS.a)))
        let reply = Self.answer(to: query, records: [
            (5, [3, 0x77, 0x77, 0x77, 0xc0, 12]), (1, [93, 184, 215, 14]), (1, [198, 51, 100, 1]), (28, Array(repeating: 0, count: 16)),
        ])
        let answer = try WebProxyDNS.answer(Data(reply), id: 7, type: WebProxyDNS.a)
        #expect(answer.addresses == ["93.184.215.14", "198.51.100.1"])
        #expect(answer.ttl == 300)
        let six = try WebProxyDNS.answer(Data(Self.answer(to: query, records: [(28, [0x20, 0x01, 0x0d, 0xb8] + Array(repeating: 0, count: 11) + [1])])),
                                         id: 7, type: WebProxyDNS.aaaa)
        #expect(six.addresses == ["2001:db8::1"])
        #expect(throws: WebProxyDNS.Failure.noSuchName) {
            try WebProxyDNS.answer(Data(Self.answer(to: query, rcode: 3, records: [])), id: 7, type: 1)
        }
        #expect(throws: WebProxyDNS.Failure.otherQuery) { try WebProxyDNS.answer(Data(reply), id: 8, type: 1) }
        #expect(throws: WebProxyDNS.Failure.malformed) {
            try WebProxyDNS.answer(Data(reply.prefix(reply.count - 3)), id: 7, type: 1)
        }
    }
}

/// Guest sockets as a stand-in: a UDP socket reaches a name server that
/// knows `names`, and a TCP socket a loopback connection to its address.
final class FakeGuestSockets: @unchecked Sendable {
    struct Call: Equatable {
        var uid: Int
        var udp: Bool
        var address: String
        var port: UInt16
    }

    let lock = NSLock()
    var calls: [Call] = []
    var names: [String: String]
    /// Users whose TCP connections the guest's firewall refuses.
    var refused: Set<Int> = []

    init(names: [String: String]) { self.names = names }

    var tcp: [Call] { lock.withLock { calls.filter { !$0.udp } } }
    var udp: [Call] { lock.withLock { calls.filter(\.udp) } }

    var open: WebProxyGuestNetwork.Open {
        { [self] uid, udp, address, port, _ in
            let refused = lock.withLock {
                calls.append(Call(uid: uid, udp: udp, address: address, port: port))
                return self.refused.contains(uid)
            }
            if refused, !udp { return -EPERM }
            return udp ? nameServer() : dial(address, port)
        }
    }

    private func nameServer() -> Int32 {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &ends) == 0 else { return -errno }
        let server = ends[1]
        let names = lock.withLock { self.names }
        Thread.detachNewThread {
            defer { Darwin.close(server) }
            var buffer = [UInt8](repeating: 0, count: 512)
            let count = recv(server, &buffer, buffer.count, 0)
            guard count > 12 else { return }
            let query = Array(buffer[0..<count])
            var labels: [String] = []
            var at = 12
            while at < query.count, query[at] != 0 {
                let length = Int(query[at])
                labels.append(String(decoding: query[(at + 1)..<(at + 1 + length)], as: UTF8.self))
                at += 1 + length
            }
            let type = UInt16(query[at + 1]) << 8 | UInt16(query[at + 2])
            let reply: [UInt8]
            if let address = names[labels.joined(separator: ".")] {
                let bytes = address.split(separator: ".").compactMap { UInt8($0) }
                reply = WebProxyDNSTests.answer(to: query, records: type == WebProxyDNS.a ? [(UInt16(1), bytes)] : [])
            } else {
                reply = WebProxyDNSTests.answer(to: query, rcode: 3, records: [])
            }
            _ = send(server, reply, reply.count, 0)
        }
        return ends[0]
    }

    private func dial(_ address: String, _ port: UInt16) -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &target.sin_addr)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            let error = errno
            Darwin.close(descriptor)
            return -error
        }
        return descriptor
    }
}

@Suite(.serialized)
struct WebProxyGuestTests {
    typealias Origin = WebProxyServerTests.Origin
    typealias Handler = WebProxyServerTests.Handler

    private func started(_ handler: Handler, guest: FakeGuestSockets) async throws -> WebProxyServer {
        let server = WebProxyServer(key: try WebProxyKey(), credential: WebProxyCredential(), handler: handler)
        let network = WebProxyGuestNetwork(open: guest.open)
        network.dns = GuestDNS(default: ["192.0.2.53"], vpns: [.init(dns: ["192.0.2.99"], uids: [7...7])])
        server.guestNetwork = network
        try await server.start()
        return server
    }

    private func session(_ server: WebProxyServer, uid: Int = 7, user: String? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        let proxy = server.configuration(uid: uid)
        if let user { proxy.applyCredential(username: user, password: server.credential.secret) }
        configuration.proxyConfigurations = [proxy]
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration, delegate: WebProxyServerTests.Client(key: server.key),
                          delegateQueue: nil)
    }

    private func plainOrigin() async throws -> Origin {
        try await Origin { head in
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Path: \(head.target)\r\nConnection: close\r\n\r\nhello"
        }
    }

    @Test func aStoreThatAnswersNothingTunnelsThroughTheGuest() async throws {
        let origin = try await plainOrigin()
        let guest = FakeGuestSockets(names: ["origin.test": "127.0.0.1"])
        let handler = Handler()
        let server = try await started(handler, guest: guest)
        defer { server.stop() }
        server.setPolicy(.init(intercepts: false, upstream: .guest), uid: 7)
        let (data, _) = try await session(server).data(from: URL(string: "http://origin.test:\(origin.port)/x")!)
        #expect(String(decoding: data, as: UTF8.self) == "hello")
        // The name went to the user's VPN's server, and the connection was the user's.
        #expect(guest.udp.allSatisfy { $0 == .init(uid: 7, udp: true, address: "192.0.2.99", port: 53) })
        #expect(!guest.udp.isEmpty)
        #expect(guest.tcp == [.init(uid: 7, udp: false, address: "127.0.0.1", port: origin.port)])
        // The application is not asked.
        #expect(handler.lock.withLock { handler.asked.isEmpty })

        // A name the guest's servers do not know, and a user its firewall refuses.
        #expect((try? await session(server).data(from: URL(string: "http://nowhere.test/")!)) == nil)
        server.setPolicy(.init(intercepts: false, upstream: .guest), uid: 9)
        guest.lock.withLock { guest.refused = [9] }
        #expect((try? await session(server, uid: 9).data(from: URL(string: "http://origin.test:\(origin.port)/")!)) == nil)
        #expect(guest.tcp.last == .init(uid: 9, udp: false, address: "127.0.0.1", port: origin.port))
    }

    @Test func theProxysOwnConnectionsGoThroughTheGuest() async throws {
        let origin = try await plainOrigin()
        let guest = FakeGuestSockets(names: ["origin.test": "127.0.0.1"])
        let handler = Handler()
        let server = try await started(handler, guest: guest)
        defer { server.stop() }
        server.setPolicy(.init(intercepts: true, upstream: .guest), uid: 7)
        // The application answers its own requests.
        let (served, _) = try await session(server).data(from: URL(string: "https://app.test/a")!)
        #expect(String(decoding: served, as: UTF8.self) == "served https://app.test/a")
        #expect(guest.tcp.isEmpty)
        // What it leaves goes to the server through a guest socket of the user.
        let (data, response) = try await session(server).data(from: URL(string: "http://origin.test:\(origin.port)/y")!)
        #expect(String(decoding: data, as: UTF8.self) == "hello")
        #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Path") == "/y")
        #expect(guest.tcp == [.init(uid: 7, udp: false, address: "127.0.0.1", port: origin.port)])
        #expect(handler.lock.withLock { handler.asked.count } == 2)
    }

    @Test func anUntrustedServerThroughTheGuestNeedsTheApplicationsWord() async throws {
        let stranger = try WebProxyKey()
        let identity = try #require(stranger.identity(host: "secure.test"))
        let origin = try await Origin(identity: identity) { _ in "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" }
        let guest = FakeGuestSockets(names: ["secure.test": "127.0.0.1"])
        let handler = Handler(proceeds: true)
        let server = try await started(handler, guest: guest)
        defer { server.stop() }
        server.setPolicy(.init(intercepts: true, upstream: .guest), uid: 7)
        let (data, _) = try await session(server).data(from: URL(string: "https://secure.test:\(origin.port)/")!)
        #expect(String(decoding: data, as: UTF8.self) == "ok")
        #expect(handler.lock.withLock { handler.trustAsked } >= 1)
        // The URL session's try and the proxy's own connection both went through the guest.
        #expect(!guest.tcp.isEmpty && guest.tcp.allSatisfy { $0.uid == 7 && $0.port == origin.port })
    }

    @Test func anApplicationWithoutTheNetworkGetsOnlyItsOwnAnswers() async throws {
        let origin = try await plainOrigin()
        let guest = FakeGuestSockets(names: ["origin.test": "127.0.0.1"])
        let handler = Handler()
        let server = try await started(handler, guest: guest)
        defer { server.stop() }
        server.setPolicy(.init(intercepts: true, upstream: .refused), uid: 7)
        let (served, _) = try await session(server).data(from: URL(string: "https://app.test/b")!)
        #expect(String(decoding: served, as: UTF8.self) == "served https://app.test/b")
        let document = "http://origin.test:\(origin.port)/page"
        var request = URLRequest(url: URL(string: document)!)
        request.setValue("document", forHTTPHeaderField: "Sec-Fetch-Dest")
        #expect((try? await session(server).data(for: request)) == nil)
        #expect(server.failure(for: document) == .notConnectedToInternet)
        // Nor does a WebSocket reach its server, which the device could.
        let echo = try await WebProxyServerTests.Echo()
        server.addresses = ["socket.test": "127.0.0.1"]
        let socket = session(server).webSocketTask(with: URL(string: "ws://socket.test:\(echo.port)/")!)
        socket.resume()
        try? await socket.send(.string("hi"))
        #expect((try? await socket.receive()) == nil)
        socket.cancel(with: .goingAway, reason: nil)
        // A store that answers nothing gets no tunnel.
        server.setPolicy(.init(intercepts: false, upstream: .refused), uid: 8)
        #expect((try? await session(server, uid: 8).data(from: URL(string: document)!)) == nil)
        #expect(guest.tcp.isEmpty && guest.udp.isEmpty)
    }

    @Test func onlyAUserThatReachesTheGuestGetsItsTunnel() async throws {
        let origin = try await plainOrigin()
        let guest = FakeGuestSockets(names: ["origin.test": "127.0.0.1"])
        let server = try await started(Handler(), guest: guest)
        defer { server.stop() }
        let url = URL(string: "http://origin.test:\(origin.port)/")!
        // The device's upstream: the proxy's tunnel name is refused.
        #expect((try? await session(server, user: "tunnel-7").data(from: url)) == nil)
        #expect(guest.tcp.isEmpty)
        server.setPolicy(.init(intercepts: true, upstream: .guest), uid: 7)
        let (data, _) = try await session(server, user: "tunnel-7").data(from: url)
        #expect(String(decoding: data, as: UTF8.self) == "hello")
        #expect(guest.tcp.count == 1)
        #expect(WebProxyCredential(secret: "s").uid(authorization: "Basic " + Data("tunnel-7:s".utf8).base64EncodedString()) == nil)
    }
}
