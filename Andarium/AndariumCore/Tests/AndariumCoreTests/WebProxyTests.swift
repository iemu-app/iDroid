// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import Network
import Security
import Testing

@testable import AndariumCore

/// The run's key signs one leaf per host, which a client accepts only as
/// this key's; the proxy's HTTP parts read and write HTTP/1.1.
struct WebProxyTests {
    /// Evaluates `certificate` for an SSL server `host` with the certificate itself as the only anchor.
    private func trusted(_ certificate: SecCertificate, host: String) -> Bool {
        var trust: SecTrust?
        SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, host as CFString), &trust)
        guard let trust else { return false }
        SecTrustSetAnchorCertificates(trust, [certificate] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil)
    }

    private func certificate(_ identity: SecIdentity?) -> SecCertificate? {
        guard let identity else { return nil }
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        return certificate
    }

    @Test func aLeafIsAValidServerCertificateForItsHostOnly() throws {
        let key = try WebProxyKey()
        let leaf = try #require(certificate(key.identity(host: "Example.COM")))
        #expect(SecCertificateCopySubjectSummary(leaf) as String? == "example.com")
        #expect(trusted(leaf, host: "example.com"))
        #expect(!trusted(leaf, host: "other.example"))
        let address = try #require(certificate(key.identity(host: "192.0.2.7")))
        #expect(trusted(address, host: "192.0.2.7"))
        let v6 = try #require(certificate(key.identity(host: "[2001:db8::1]")))
        #expect(SecCertificateCopyKey(v6) != nil)
        // One leaf per host.
        _ = key.identity(host: "example.com")
        #expect(key.leafCount == 3)
    }

    @Test func onlyThisRunsKeyIsCarried() throws {
        let key = try WebProxyKey()
        let other = try WebProxyKey()
        let mine = try #require(certificate(key.identity(host: "a.test")))
        let theirs = try #require(certificate(other.identity(host: "a.test")))
        #expect(key.carries(mine))
        #expect(!key.carries(theirs))
        #expect(key.publicKey.count == 65 && key.publicKey.first == 0x04)
    }

    @Test func derEncodesLengthsAndTimes() {
        #expect(DER.length(0x7f) == [0x7f])
        #expect(DER.length(0x80) == [0x81, 0x80])
        #expect(DER.length(0x1234) == [0x82, 0x12, 0x34])
        #expect(DER.integer([0x00, 0x80]) == [0x02, 0x02, 0x00, 0x80])
        #expect(DER.oid("1.2.840.10045.2.1") == [0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01])
        #expect(DER.time(Date(timeIntervalSince1970: 0)) == [0x17, 0x0d] + Array("700101000000Z".utf8))
        #expect(DER.time(Date(timeIntervalSince1970: 2_556_144_000)) == [0x18, 0x0f] + Array("20510101000000Z".utf8))
    }

    @Test func headsParseAndSerialize() throws {
        let request = try #require(WebProxyHead(Data(
            "GET /a?b HTTP/1.1\r\nHost: x.test\r\nConnection: keep-alive, Upgrade\r\nUpgrade: WebSocket\r\n\r\n".utf8)))
        #expect(request.method == "GET" && request.target == "/a?b")
        #expect(request.field("host") == "x.test")
        #expect(request.lists("Connection", "upgrade"))
        #expect(request.isWebSocket && !request.closes)
        let response = try #require(WebProxyHead(Data("HTTP/1.0 404 Not Found\r\nA: b\r\n\r\n".utf8)))
        #expect(response.status == 404 && response.closes)
        #expect(WebProxyHead(Data("GARBAGE\r\n\r\n".utf8)) == nil)
        #expect(WebProxyHead(Data("GET / HTTP/1.1\r\nno colon\r\n\r\n".utf8)) == nil)
        let written = WebProxyHead.response(status: 307, fields: [.init("Location", "https://x/")]).serialized
        #expect(String(decoding: written, as: UTF8.self) == "HTTP/1.1 307 Temporary Redirect\r\nLocation: https://x/\r\n\r\n")
        #expect(WebProxyHead.end(in: Data("a\r\n\r\nrest".utf8)) == 5)
    }

    @Test func bodiesAreTakenApartAsTheyArrive() throws {
        var decoder = WebProxyBodyDecoder(.chunked)
        var buffer = Data("4;ext=1\r\nWiki\r".utf8)
        var body = try decoder.feed(&buffer)
        buffer.append(Data("\n5\r\npedia\r\n0\r\nTrailer: x\r\n\r\nNEXT".utf8))
        body.append(try decoder.feed(&buffer))
        #expect(String(decoding: body, as: UTF8.self) == "Wikipedia")
        #expect(decoder.finished && buffer == Data("NEXT".utf8))
        var length = WebProxyBodyDecoder(.length(3))
        var more = Data("abcdef".utf8)
        #expect(try length.feed(&more) == Data("abc".utf8) && length.finished && more == Data("def".utf8))
        var bad = WebProxyBodyDecoder(.chunked)
        var garbage = Data("zz\r\n".utf8)
        #expect(throws: WebProxyBodyDecoder.Failure.self) { try bad.feed(&garbage) }
        let head = try #require(WebProxyHead(Data("HTTP/1.1 200 OK\r\n\r\n".utf8)))
        #expect(WebProxyBody.of(response: head, method: "GET") == .close)
        #expect(WebProxyBody.of(response: head, method: "HEAD") == .none)
        #expect(WebProxyChunk.encode(Data("hey".utf8)) == Data("3\r\nhey\r\n".utf8))
    }

    @Test func fieldsForTheServerAndTheApplication() {
        let fields: [WebProxyHead.Field] = [.init("Host", "x"), .init("Cookie", "a=1"), .init("Connection", "keep-alive"),
                                            .init("Accept", "*/*"), .init("Proxy-Authorization", "Basic x")]
        #expect(WebProxyFields.upstream(fields).map(\.name) == ["Host", "Cookie", "Accept"])
        #expect(WebProxyFields.application(fields) == ["Accept": "*/*"])
        #expect(WebProxyFields.writable(.init("X-Ok", "a b; c")))
        #expect(!WebProxyFields.writable(.init("X-Bad", "a\r\nSet-Cookie: x=1")))
        #expect(!WebProxyFields.writable(.init("Bad Name", "a")))
        #expect(!WebProxyFields.writable(.init("", "a")))
        #expect(WebProxyFields.cookies("a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/, b=2; Secure,c=3")
                    == ["a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/", "b=2; Secure", "c=3"])
    }

    @Test func authoritiesAndCredentials() {
        #expect(WebProxyAuthority("Example.com:8443", defaultPort: 443) == .init(host: "example.com", port: 8443))
        #expect(WebProxyAuthority("[::1]:80", defaultPort: 443) == .init(host: "::1", port: 80))
        #expect(WebProxyAuthority("[::1]", defaultPort: 443)?.origin(secure: true) == "https://[::1]")
        #expect(WebProxyAuthority("a.test", defaultPort: 443)?.origin(secure: true) == "https://a.test")
        #expect(WebProxyAuthority("a.test:0", defaultPort: 443) == nil)
        #expect(WebProxyAuthority("a b:1", defaultPort: 443) == nil)
        let credential = WebProxyCredential(secret: "s3cret")
        let header = { (user: String, password: String) in
            "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
        }
        #expect(credential.uid(authorization: header("uid-10123", "s3cret")) == 10123)
        #expect(credential.uid(authorization: header("uid-10123", "s3cre")) == nil)
        #expect(credential.uid(authorization: header("root", "s3cret")) == nil)
        #expect(credential.uid(authorization: nil) == nil)
        #expect(WebProxyCredential().secret != WebProxyCredential().secret)
    }

    @Test func strictTransportSecurityIsKept() {
        var hsts = WebProxyHSTS()
        let now = Date()
        hsts.note(host: "A.test", value: "max-age=600; includeSubDomains", now: now)
        hsts.note(host: "b.test", value: "max-age=\"60\"", now: now)
        hsts.note(host: "192.0.2.1", value: "max-age=600", now: now)
        #expect(hsts.upgrades(host: "a.test", now: now) && hsts.upgrades(host: "x.y.a.test", now: now))
        #expect(hsts.upgrades(host: "b.test", now: now) && !hsts.upgrades(host: "c.b.test", now: now))
        #expect(!hsts.upgrades(host: "b.test", now: now.addingTimeInterval(61)))
        #expect(!hsts.upgrades(host: "192.0.2.1", now: now))
        hsts.note(host: "a.test", value: "max-age=0", now: now)
        #expect(!hsts.upgrades(host: "a.test", now: now))
    }

    @Test func theProxysMessagesRoundTrip() throws {
        for message in [WebViewMessage.intercept(id: 0x10001, requests: true, resources: false),
                        .resource(id: 0x10001, url: "https://a.test/s.js")] {
            let (header, body) = message.encoded()
            #expect(try WebViewMessage.decode(try #require(header["t"] as? String), header, body) == message)
        }
        #expect(HostServicesStream.capabilities.contains(WebViewMessage.proxyCapability))
    }

    @Test func requestsGoToTheViewTheyBelongTo() {
        let views: [WebProxyRoute.View] = [
            .init(id: 1, page: "https://a.test/", pending: nil, used: 1),
            .init(id: 2, page: "https://b.test/x", pending: "https://c.test/", used: 2),
        ]
        #expect(WebProxyRoute.view(url: "https://c.test/", document: true, referrer: nil, among: views) == 2)
        #expect(WebProxyRoute.view(url: "https://a.test/", document: true, referrer: nil, among: views) == 1)
        #expect(WebProxyRoute.view(url: "https://cdn.test/s.js", document: false, referrer: "https://a.test/page",
                                   among: views) == 1)
        #expect(WebProxyRoute.view(url: "https://cdn.test/s.js", document: false, referrer: nil, among: views) == 2)
        #expect(WebProxyRoute.view(url: "https://x/", document: false, referrer: nil, among: []) == nil)
    }
}

/// The proxy itself, between a URL session that uses it as a data store
/// would and servers of the test's own.
@Suite(.serialized)
struct WebProxyServerTests {
    final class Handler: WebProxyHandler, @unchecked Sendable {
        let lock = NSLock()
        var asked: [WebProxyRequest] = []
        var proceeds: Bool
        var trustAsked = 0

        init(proceeds: Bool = false) { self.proceeds = proceeds }

        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
            lock.withLock { asked.append(request) }
            guard request.url.contains("app.test") else { return nil }
            let (body, sink) = AsyncThrowingStream<Data, any Error>.makeStream()
            Task {
                sink.yield(Data("served ".utf8))
                try? await Task.sleep(for: .milliseconds(20))
                sink.yield(Data(request.url.utf8))
                sink.finish()
            }
            return WebProxyAnswer(status: 200, fields: [.init("Content-Type", "text/plain")], body: body)
        }

        func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool {
            lock.withLock {
                trustAsked += 1
                return proceeds
            }
        }
    }

    /// Accepts the proxy's leaves, as the device's web views do.
    final class Client: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let key: WebProxyKey

        init(key: WebProxyKey) { self.key = key }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
            async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard let trust = challenge.protectionSpace.serverTrust, key.carries(trust) else {
                return (.performDefaultHandling, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        }
    }

    /// A one-request-per-connection HTTP server on loopback; TLS with `identity`.
    final class Origin: @unchecked Sendable {
        let listener: NWListener
        let queue = DispatchQueue(label: "test.origin")
        var port: UInt16 = 0

        init(identity: SecIdentity? = nil, respond: @escaping @Sendable (WebProxyHead) -> String) async throws {
            let parameters: NWParameters
            if let identity {
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity)!)
                parameters = NWParameters(tls: tls, tcp: .init())
            } else {
                parameters = .tcp
            }
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let queue = self.queue
            listener.newConnectionHandler = { connection in
                let stream = WebProxyStream(connection)
                _ = Task {
                    try await stream.open(queue)
                    guard let head = try await stream.head() else { return stream.close() }
                    stream.write(Data(respond(head).utf8))
                    try? await Task.sleep(for: .milliseconds(50))
                    stream.close()
                }
            }
            listener.start(queue: queue)
            for _ in 0..<100 where listener.port == nil || listener.port?.rawValue == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            port = listener.port?.rawValue ?? 0
        }

        deinit { listener.cancel() }
    }

    /// A WebSocket server on loopback that answers each text message with "echo:" and the message.
    final class Echo: @unchecked Sendable {
        let listener: NWListener
        var port: UInt16 = 0

        init() async throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let queue = DispatchQueue(label: "test.echo")
            listener.newConnectionHandler = { connection in
                let stream = WebProxyStream(connection)
                _ = Task {
                    try await stream.open(queue)
                    guard let head = try await stream.head(), let key = head.field("Sec-WebSocket-Key") else {
                        return stream.close()
                    }
                    let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
                    stream.write(WebProxyHead.response(status: 101, fields: [
                        .init("Upgrade", "websocket"), .init("Connection", "Upgrade"),
                        .init("Sec-WebSocket-Accept", accept.base64EncodedString()),
                    ]).serialized)
                    // One masked text frame shorter than 126 bytes.
                    while stream.buffer.count < 2 { guard try await stream.fill() else { return } }
                    let length = Int(stream.buffer[stream.buffer.startIndex + 1] & 0x7f)
                    while stream.buffer.count < 6 + length { guard try await stream.fill() else { return } }
                    let bytes = Array(stream.buffer)
                    let text = (0..<length).map { bytes[6 + $0] ^ bytes[2 + $0 % 4] }
                    let reply = Array("echo:".utf8) + text
                    stream.write(Data([0x81, UInt8(reply.count)] + reply))
                }
            }
            listener.start(queue: queue)
            for _ in 0..<100 where listener.port == nil || listener.port?.rawValue == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            port = listener.port?.rawValue ?? 0
        }

        deinit { listener.cancel() }
    }

    /// A server can end a connection as it becomes ready: the wait takes what came first and drops the rest.
    @Test func aWaitForAConnectionEndsOnce() async throws {
        let value = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Int, any Error>) in
            let wait = WebProxyWait(done)
            wait.end(.success(1))
            wait.end(.failure(CancellationError()))
            wait.end(.success(2))
        }
        #expect(value == 1)
        await #expect(throws: CancellationError.self) {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Int, any Error>) in
                let wait = WebProxyWait(done)
                wait.end(.failure(CancellationError()))
                wait.end(.success(1))
            }
        }
    }

    @Test func aWebSocketBecomesATunnelToItsServer() async throws {
        let echo = try await Echo()
        let handler = Handler()
        let server = try await started(handler, addresses: ["socket.test": "127.0.0.1"])
        defer { server.stop() }
        let task = session(server).webSocketTask(with: URL(string: "ws://socket.test:\(echo.port)/")!)
        task.resume()
        try await task.send(.string("hi"))
        let message = try await task.receive()
        guard case let .string(text) = message else { Issue.record("not text: \(message)"); return }
        #expect(text == "echo:hi")
        // Android's WebView does not ask about a WebSocket.
        #expect(handler.lock.withLock { handler.asked.isEmpty })
        task.cancel(with: .goingAway, reason: nil)
    }

    private func session(_ server: WebProxyServer, uid: Int = 7, secret: String? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        let proxy = server.configuration(uid: uid)
        if let secret { proxy.applyCredential(username: "uid-\(uid)", password: secret) }
        configuration.proxyConfigurations = [proxy]
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration, delegate: Client(key: server.key), delegateQueue: nil)
    }

    private func started(_ handler: Handler, addresses: [String: String] = [:]) async throws -> WebProxyServer {
        let server = WebProxyServer(key: try WebProxyKey(), credential: WebProxyCredential(), handler: handler)
        server.addresses = addresses
        try await server.start()
        return server
    }

    @Test func theApplicationAnswersOverTLSWithTheRunsLeaf() async throws {
        let handler = Handler()
        let server = try await started(handler)
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "https://app.test/page?q=1")!)
        request.setValue("a=1", forHTTPHeaderField: "Cookie")
        let (data, response) = try await session(server).data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: data, as: UTF8.self) == "served https://app.test/page?q=1")
        let asked = try #require(handler.lock.withLock { handler.asked.first })
        #expect(asked.uid == 7 && asked.method == "GET")
        #expect(WebProxyFields.application(asked.fields)["Cookie"] == nil)
        #expect(server.key.leafCount == 1)
    }

    @Test func plainHTTPTheApplicationLeavesGoesToTheServer() async throws {
        let origin = try await Origin { head in
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nSet-Cookie: s=1\r\nX-Path: \(head.target)\r\n"
                + "X-Cookie: \(head.field("Cookie") ?? "")\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        }
        let server = try await started(Handler(), addresses: ["plain.test": "127.0.0.1"])
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "http://plain.test:\(origin.port)/x")!)
        request.setValue("c=2", forHTTPHeaderField: "Cookie")
        let (data, response) = try await session(server).data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(String(decoding: data, as: UTF8.self) == "hello")
        #expect(http.value(forHTTPHeaderField: "X-Path") == "/x")
        #expect(http.value(forHTTPHeaderField: "X-Cookie") == "c=2")
        #expect(http.value(forHTTPHeaderField: "Set-Cookie") == "s=1")
    }

    /// The length a server gives goes on to the page and to the application's download, and HEAD's answer has it too.
    @Test func aResponseKeepsItsLength() async throws {
        let origin = try await Origin { head in
            "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\n" + (head.method == "HEAD" ? "" : "hello")
        }
        let server = try await started(Handler(), addresses: ["plain.test": "127.0.0.1"])
        defer { server.stop() }
        var request = URLRequest(url: URL(string: "http://plain.test:\(origin.port)/file")!)
        let (data, response) = try await session(server).data(for: request)
        #expect(String(decoding: data, as: UTF8.self) == "hello")
        #expect(response.expectedContentLength == 5)
        request.httpMethod = "HEAD"
        let (_, head) = try await session(server).data(for: request)
        #expect((head as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Length") == "5")
    }

    /// A body shorter than its length is a failed load, not a short file.
    @Test func aBodyCutShortFails() async throws {
        let origin = try await Origin { _ in "HTTP/1.1 200 OK\r\nContent-Length: 50\r\nConnection: close\r\n\r\nhello" }
        let server = try await started(Handler(), addresses: ["plain.test": "127.0.0.1"])
        defer { server.stop() }
        #expect((try? await session(server).data(from: URL(string: "http://plain.test:\(origin.port)/file")!)) == nil)
    }

    @Test func framingKeepsALengthOnlyWhereThereIsOne() {
        let length = WebProxyHead.Field("Content-Length", "7")
        #expect(WebProxyBody.length(7).fields(length: 7, method: "GET") == [length])
        #expect(WebProxyBody.none.fields(length: 7, method: "HEAD") == [length])
        #expect(WebProxyBody.none.fields(length: nil, method: "HEAD") == [])
        #expect(WebProxyBody.none.fields(length: nil, method: "GET") == [.init("Content-Length", "0")])
        #expect(WebProxyBody.close.fields(length: nil, method: "GET") == [.init("Transfer-Encoding", "chunked")])
    }

    @Test func anUntrustedServerNeedsTheApplicationsWord() async throws {
        let stranger = try WebProxyKey()
        let identity = try #require(stranger.identity(host: "secure.test"))
        let origin = try await Origin(identity: identity) { _ in
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nStrict-Transport-Security: max-age=60\r\n\r\nok"
        }
        for proceeds in [false, true] {
            let handler = Handler(proceeds: proceeds)
            let server = try await started(handler, addresses: ["secure.test": "127.0.0.1"])
            defer { server.stop() }
            let url = URL(string: "https://secure.test:\(origin.port)/")!
            let result = try? await session(server).data(from: url)
            #expect(handler.lock.withLock { handler.trustAsked } >= 1)
            #expect((result.map { String(decoding: $0.0, as: UTF8.self) }) == (proceeds ? "ok" : nil))
            #expect(server.certificate(for: url.absoluteString)?.isEmpty == false)
            if proceeds {
                // The server's Strict-Transport-Security sends plain HTTP to HTTPS.
                let plain = URL(string: "http://secure.test:\(origin.port)/again")!
                var request = URLRequest(url: plain)
                request.httpMethod = "HEAD"
                let delegate = NoRedirect()
                let (_, response) = try await session(server).data(for: request, delegate: delegate)
                #expect((response as? HTTPURLResponse)?.statusCode == 307)
                #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")
                            == "https://secure.test:\(origin.port)/again")
            }
        }
    }

    final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    @Test func aClientWithoutTheSecretGetsNothing() async throws {
        let handler = Handler()
        let server = try await started(handler)
        defer { server.stop() }
        let result = try? await session(server, secret: "guess").data(from: URL(string: "https://app.test/")!)
        #expect(result == nil)
        #expect(handler.lock.withLock { handler.asked.isEmpty })
    }

    @Test func theProxyKnowsWhyADocumentsServerFailed() async throws {
        let server = try await started(Handler(), addresses: ["refused.test": "127.0.0.1"])
        defer { server.stop() }
        // Nothing listens on the discard port.
        let document = "http://refused.test:9/page"
        var request = URLRequest(url: URL(string: document)!)
        request.setValue("document", forHTTPHeaderField: "Sec-Fetch-Dest")
        #expect((try? await session(server).data(for: request)) == nil)
        #expect(server.failure(for: document) == .cannotConnectToHost)
        let image = "http://refused.test:9/image.png"
        #expect((try? await session(server).data(from: URL(string: image)!)) == nil)
        #expect(server.failure(for: image) == nil)
        #expect(WebProxyServer.failure(of: NWError.dns(-65554)) == .cannotFindHost)
        #expect(WebProxyServer.failure(of: NWError.posix(.ETIMEDOUT)) == .timedOut)
        #expect(WebProxyServer.failure(of: URLError(.cannotFindHost)) == .cannotFindHost)
    }

    @Test func aStoppedProxyCarriesNothing() async throws {
        let server = try await started(Handler())
        let client = session(server)
        server.stop()
        let result = try? await client.data(from: URL(string: "https://app.test/")!)
        #expect(result == nil)
    }
}
