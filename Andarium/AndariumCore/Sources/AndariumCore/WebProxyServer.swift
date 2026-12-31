// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Network
import Security

/// A request of a page through the proxy.
public struct WebProxyRequest: Sendable {
    /// The Linux user of the application whose data store sent it.
    public var uid: Int
    public var url: String
    public var method: String
    public var fields: [WebProxyHead.Field]

    public init(uid: Int, url: String, method: String, fields: [WebProxyHead.Field]) {
        self.uid = uid
        self.url = url
        self.method = method
        self.fields = fields
    }

    func field(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// A main frame's document (WebKit's `Sec-Fetch-Dest`).
    public var document: Bool { field("Sec-Fetch-Dest")?.lowercased() == "document" }
    public var referrer: String? { field("Referer") }
}

/// An application's own response to a request: the proxy writes it as it comes.
public struct WebProxyAnswer: Sendable {
    public var status: Int
    public var fields: [WebProxyHead.Field]
    /// The body; an error ends the response short, which the page sees as a failed load.
    public var body: AsyncThrowingStream<Data, any Error>

    public init(status: Int, fields: [WebProxyHead.Field], body: AsyncThrowingStream<Data, any Error>) {
        self.status = status
        self.fields = fields
        self.body = body
    }
}

/// What the proxy asks the device's side about the requests it carries.
public protocol WebProxyHandler: AnyObject, Sendable {
    /// The application's response to `request`, or nil when the network answers it.
    func answer(_ request: WebProxyRequest) async -> WebProxyAnswer?
    /// Whether to go on with a server certificate (DER) the device does not
    /// trust; `error` is the trust evaluation's error code.
    func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool
}

/// The proxy that lets an Android application answer its web views' requests
/// (`WebViewClient.shouldInterceptRequest`). An application's data store
/// connects through it with HTTP CONNECT on loopback, authenticated by the
/// run's credential; the proxy ends TLS with a leaf of the run's key for the
/// host (`WebProxyKey`), which only the device's web views accept, and asks
/// the handler about each HTTP/1.1 request. A request the application does
/// not answer goes to its server: over HTTPS through an ephemeral URL
/// session (no cookies, which WebKit keeps, no redirects, no cache), and
/// over a connection of the proxy's own for plain HTTP, for a certificate
/// the application lets through, and for what App Transport Security keeps
/// from the session. A WebSocket becomes a tunnel to its server.
public final class WebProxyServer: NSObject, @unchecked Sendable {
    public let key: WebProxyKey
    public let credential: WebProxyCredential
    /// Hosts the proxy reaches at another address (tests).
    public var addresses: [String: String] = [:]
    /// The guest's network, which a user whose upstream is `.guest` reaches
    /// the network through; without it such a user reaches nothing.
    public var guestNetwork: WebProxyGuestNetwork?

    /// What the proxy does for an application's data store: whether it asks
    /// the application about each request (else it only carries the
    /// store's tunnels), and where what the application does not answer goes.
    public struct Policy: Equatable, Sendable {
        public var intercepts: Bool
        public var upstream: WebProxyNetworkPolicy.Upstream

        public init(intercepts: Bool, upstream: WebProxyNetworkPolicy.Upstream) {
            self.intercepts = intercepts
            self.upstream = upstream
        }

        /// A user the proxy has no policy for: the application answers, and
        /// the device's connections carry the rest.
        public static let standard = Policy(intercepts: true, upstream: .device)
    }

    private weak var handler: (any WebProxyHandler)?
    /// Called once, on the proxy's queue, when a listener fails, as iOS's
    /// reclaiming of a suspended application's sockets makes it do; the
    /// proxy has stopped by then.
    public var failed: (@Sendable () -> Void)?
    private let queue = DispatchQueue(label: "andarium.web-proxy")
    // The rest is touched on `queue` only.
    private var listener: NWListener?
    private var secureListener: NWListener?
    private var securePort: UInt16 = 0
    private var _port: UInt16 = 0
    /// Connections to the TLS listener, by their loopback port, until it takes them.
    private var relayed: [UInt16: (authority: WebProxyAuthority, uid: Int)] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var hsts = WebProxyHSTS()
    private var certificates: [WebProxyAuthority: Data] = [:]
    private var served: [String] = []
    /// Why the network failed the last load of a document, by its URL (at most 64).
    private var failures: [(url: String, code: URLError.Code)] = []
    private var session: URLSession?
    private var forwardings: [Int: Forwarding] = [:]
    private var policies: [Int: Policy] = [:]
    /// URL sessions whose connections go through the guest, by Linux user.
    private var guestSessions: [Int: URLSession] = [:]
    private var stopped = false

    public init(key: WebProxyKey, credential: WebProxyCredential, handler: any WebProxyHandler) {
        self.key = key
        self.credential = credential
        self.handler = handler
    }

    /// The loopback port the data stores connect to; 0 until started.
    public var port: UInt16 { queue.sync { _port } }

    /// Starts listening on loopback, on ports the system picks.
    public func start() async throws {
        let plain = NWParameters.tcp
        plain.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: plain)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }

        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        // The leaf for the host the client names.
        sec_protocol_options_set_challenge_block(options, { [key] metadata, complete in
            var host = "localhost"
            if let name = sec_protocol_metadata_copy_server_name(metadata) {
                host = String(cString: name)
                free(UnsafeMutableRawPointer(mutating: name))
            }
            complete(key.identity(host: host).flatMap { sec_identity_create($0) })
        }, queue)
        let secure = NWParameters(tls: tls, tcp: .init())
        secure.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let secureListener = try NWListener(using: secure)
        secureListener.newConnectionHandler = { [weak self] connection in self?.acceptSecure(connection) }

        let port = try await Self.ready(listener, queue)
        let securePort = try await Self.ready(secureListener, queue)
        for started in [listener, secureListener] {
            started.stateUpdateHandler = { [weak self] state in
                guard case .failed = state, let self, !self.stopped else { return }
                self.halt()
                self.failed?()
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 120
        let delegates = OperationQueue()
        delegates.underlyingQueue = queue
        delegates.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegates)
        queue.sync {
            self.listener = listener
            self.secureListener = secureListener
            self._port = port
            self.securePort = securePort
            self.session = session
        }
    }

    private static func ready(_ listener: NWListener, _ queue: DispatchQueue) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            let done = WebProxyWait(continuation)
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    done.end(.success(listener.port?.rawValue ?? 0))
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    done.end(.failure(error))
                case .cancelled:
                    listener.stateUpdateHandler = nil
                    done.end(.failure(CancellationError()))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Stops listening and ends every connection.
    public func stop() {
        queue.sync { halt() }
    }

    private func halt() {
        dispatchPrecondition(condition: .onQueue(queue))
        stopped = true
        listener?.cancel()
        secureListener?.cancel()
        listener = nil
        secureListener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        session?.invalidateAndCancel()
        session = nil
        for session in guestSessions.values { session.invalidateAndCancel() }
        guestSessions.removeAll()
    }

    /// Sets what the proxy does for the data store of Linux user `uid`.
    public func setPolicy(_ policy: Policy, uid: Int) {
        queue.sync {
            if policies[uid]?.upstream != policy.upstream, let session = guestSessions.removeValue(forKey: uid) {
                session.finishTasksAndInvalidate()
            }
            policies[uid] = policy
        }
    }

    public func policy(uid: Int) -> Policy {
        queue.sync { policies[uid] ?? .standard }
    }

    /// The proxy configuration of a data store that reaches no proxy, so
    /// that its loads fail at once: nothing listens on loopback port 1.
    public static let unreachableConfiguration: ProxyConfiguration = {
        var configuration = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 1))
        configuration.allowFailover = false
        return configuration
    }()

    /// The proxy configuration through which the proxy's own connections of
    /// Linux user `uid` reach the guest's network: a CONNECT there becomes
    /// a guest socket of the user.
    func tunnelConfiguration(uid: Int) -> ProxyConfiguration {
        tunnelConfiguration(uid: uid, port: port)
    }

    private func tunnelConfiguration(uid: Int, port: UInt16) -> ProxyConfiguration {
        var configuration = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any))
        configuration.applyCredential(username: credential.tunnelUser(uid: uid), password: credential.secret)
        configuration.allowFailover = false
        return configuration
    }

    /// The proxy configuration of the data store of Linux user `uid`: no
    /// direct connection when the proxy is gone.
    public func configuration(uid: Int) -> ProxyConfiguration {
        var configuration = ProxyConfiguration(
            httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any))
        configuration.applyCredential(username: credential.user(uid: uid), password: credential.secret)
        configuration.allowFailover = false
        return configuration
    }

    /// The certificate (DER) of the server that last answered a document
    /// at `url` over the network: empty when the application served it, nil
    /// when the proxy has not loaded it.
    public func certificate(for url: String) -> Data? {
        queue.sync {
            if served.contains(url) { return Data() }
            guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
                  let host = components.host?.lowercased() else { return nil }
            return certificates[WebProxyAuthority(host: host, port: components.port ?? 443)]
        }
    }

    /// Why the network failed the last load of the document at `url`,
    /// which WebKit sees only as a closed connection: nil when it answered,
    /// the application did, or the proxy has not loaded it.
    public func failure(for url: String) -> URLError.Code? {
        queue.sync { failures.last { $0.url == url }?.code }
    }

    /// The URL error code for a failure to reach a server.
    static func failure(of error: any Error) -> URLError.Code {
        if let error = error as? URLError { return error.code }
        guard let error = error as? NWError else { return .cannotConnectToHost }
        switch error {
        case .dns: return .cannotFindHost
        case let .posix(code) where code == .ETIMEDOUT: return .timedOut
        case .tls: return .secureConnectionFailed
        default: return .cannotConnectToHost
        }
    }

    /// On `queue`.
    private func note(failure code: URLError.Code?, for url: String) {
        failures.removeAll { $0.url == url }
        guard let code else { return }
        failures.append((url, code))
        if failures.count > 64 { failures.removeFirst() }
    }

    // MARK: Connections

    private func track(_ connection: NWConnection) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !stopped else {
            connection.cancel()
            return false
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                self?.connections[id] = nil
                connection?.stateUpdateHandler = nil
            default:
                break
            }
        }
        return true
    }

    private func accept(_ connection: NWConnection) {
        guard track(connection) else { return }
        let stream = WebProxyStream(connection)
        Task {
            do {
                try await stream.open(queue)
                try await self.greet(stream)
            } catch {
                stream.close()
            }
        }
    }

    /// Reads the client's CONNECT, with its credential, and carries on the tunnel.
    private func greet(_ stream: WebProxyStream) async throws {
        while true {
            guard let head = try await stream.head() else { return stream.close() }
            guard let user = credential.user(authorization: head.field("Proxy-Authorization")) else {
                // WebKit asks without the credential first, then on the same connection with it.
                stream.write(WebProxyHead.response(status: 407, fields: [
                    .init("Proxy-Authenticate", "Basic realm=\"\(Branding.brand)\""), .init("Content-Length", "0"),
                ]).serialized)
                continue
            }
            guard head.method == "CONNECT", let authority = WebProxyAuthority(head.target, defaultPort: 443) else {
                stream.write(WebProxyHead.response(status: 405, fields: [
                    .init("Content-Length", "0"), .init("Connection", "close"),
                ]).serialized)
                return stream.close()
            }
            let uid = user.uid
            let policy = self.policy(uid: uid)
            // The proxy's own connections through the guest, and the stores
            // whose applications answer nothing, get a tunnel to the server.
            if user.tunnel {
                return await tunnel(stream, to: authority, uid: uid,
                                    upstream: policy.upstream == .guest ? .guest : .refused)
            }
            if !policy.intercepts {
                return await tunnel(stream, to: authority, uid: uid, upstream: policy.upstream)
            }
            stream.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
            guard try await stream.fill() else { return stream.close() }
            if stream.buffer.first == 0x16 {
                try await relay(stream, authority: authority, uid: uid)
            } else {
                await carry(stream, secure: false, authority: authority, uid: uid)
            }
            return
        }
    }

    /// Answers a CONNECT with a tunnel to `authority` through `upstream`:
    /// 403 when the user reaches no network, 502 when the server cannot be
    /// reached. TLS inside is the client's and the server's.
    private func tunnel(_ client: WebProxyStream, to authority: WebProxyAuthority, uid: Int,
                        upstream: WebProxyNetworkPolicy.Upstream) async {
        let server: WebProxyStream
        do {
            switch upstream {
            case .refused:
                throw URLError(.notConnectedToInternet)
            case .guest:
                guard let guestNetwork else { throw URLError(.notConnectedToInternet) }
                server = try await guestNetwork.connect(authority, uid: uid)
            case .device:
                let connection = NWConnection(host: NWEndpoint.Host(address(of: authority.host)),
                                              port: NWEndpoint.Port(rawValue: UInt16(authority.port)) ?? .any,
                                              using: .tcp)
                guard tracked(connection) else { throw CancellationError() }
                server = WebProxyStream(connection)
                try await server.open(queue)
            }
        } catch {
            let status = upstream == .refused ? 403 : 502
            client.finish(WebProxyHead.response(status: status, fields: [
                .init("Content-Length", "0"), .init("Connection", "close"),
            ]).serialized)
            return
        }
        client.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8))
        if !client.buffer.isEmpty {
            server.write(client.buffer)
            client.buffer.removeAll()
        }
        WebProxyStream.pump(client, server)
        WebProxyStream.pump(server, client)
    }

    /// Hands a TLS tunnel to the TLS listener, which ends TLS with the host's leaf.
    private func relay(_ outer: WebProxyStream, authority: WebProxyAuthority, uid: Int) async throws {
        let port = queue.sync { securePort }
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
        let tracked = queue.sync { track(connection) }
        guard tracked else { return outer.close() }
        let inner = WebProxyStream(connection)
        try await inner.open(queue)
        guard case let .hostPort(_, local)? = connection.currentPath?.localEndpoint else { return outer.close() }
        queue.sync { relayed[local.rawValue] = (authority, uid) }
        WebProxyStream.pump(outer, inner)
        WebProxyStream.pump(inner, outer)
    }

    private func acceptSecure(_ connection: NWConnection) {
        guard track(connection) else { return }
        let stream = WebProxyStream(connection)
        Task {
            do {
                try await stream.open(self.queue)
                guard case let .hostPort(_, remote) = connection.endpoint,
                      let target = self.queue.sync(execute: { self.relayed.removeValue(forKey: remote.rawValue) })
                else { return stream.close() }
                await self.carry(stream, secure: true, authority: target.authority, uid: target.uid)
            } catch {
                stream.close()
            }
        }
    }

    // MARK: Requests

    /// Answers the requests on one connection to `authority`, one after another.
    private func carry(_ stream: WebProxyStream, secure: Bool, authority: WebProxyAuthority, uid: Int) async {
        var upstream: WebProxyUpstream?
        // A WebSocket's tunnel keeps the connection.
        var tunnelled = false
        defer {
            upstream?.close()
            if !tunnelled { stream.close() }
        }
        do {
            while true {
                guard let head = try await stream.head() else { return }
                if head.field("Expect")?.lowercased() == "100-continue" {
                    stream.write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
                var decoder = WebProxyBodyDecoder(.of(request: head))
                var body = Data()
                while !decoder.finished {
                    if stream.buffer.isEmpty { guard try await stream.fill() else { return } }
                    body.append(try decoder.feed(&stream.buffer))
                }
                let url = head.target.hasPrefix("/") ? authority.origin(secure: secure) + head.target : head.target
                let fields = head.fields.filter { $0.name.caseInsensitiveCompare("Expect") != .orderedSame }
                let request = WebProxyRequest(uid: uid, url: url, method: head.method, fields: fields)
                if request.document { queue.sync { note(failure: nil, for: url) } }
                if !secure, queue.sync(execute: { hsts.upgrades(host: authority.host) }) {
                    let secureURL = WebProxyAuthority(host: authority.host, port: authority.port == 80 ? 443 : authority.port)
                        .origin(secure: true) + head.target
                    stream.write(WebProxyHead.response(status: 307, fields: [
                        .init("Location", secureURL), .init("Non-Authoritative-Reason", "HSTS"),
                        .init("Content-Length", "0"),
                    ]).serialized)
                    if head.closes { return }
                    continue
                }
                if head.isWebSocket {
                    try await tunnel(stream, head: head, request: request, secure: secure, authority: authority)
                    tunnelled = true
                    return
                }
                let keep: Bool
                if let answer = await handler?.answer(request) {
                    if request.document { queue.sync { remember(served: url) } }
                    keep = try await write(answer, to: stream, method: head.method)
                } else {
                    if request.document { queue.sync { served.removeAll { $0 == url } } }
                    if policy(uid: uid).upstream == .refused {
                        // The user reaches no network: the load fails as without one.
                        if request.document { queue.sync { note(failure: .notConnectedToInternet, for: url) } }
                        return
                    }
                    // A host at an address of the proxy's own takes its own connection.
                    let session = secure && address(of: authority.host) == authority.host
                    var outcome = session ? await forward(request, body: body, to: stream) : .refused
                    // A kept connection the server closed meanwhile gets one more try on a new one.
                    var tries = 0
                    while case .refused = outcome, tries < 2 {
                        tries += 1
                        if upstream == nil || upstream?.closed == true || tries > 1 {
                            upstream?.close()
                            do {
                                upstream = try await WebProxyUpstream.open(authority, secure: secure, server: self,
                                                                           request: request)
                            } catch {
                                if request.document {
                                    queue.sync { note(failure: Self.failure(of: error), for: url) }
                                }
                                throw error
                            }
                            tries = max(tries, 2)
                        }
                        outcome = try await upstream!.exchange(head, body: body, request: request, to: stream,
                                                                server: self)
                        if case .finished(false) = outcome {
                            upstream?.close()
                            upstream = nil
                        }
                    }
                    switch outcome {
                    case .finished: keep = true
                    case .broken, .refused: return
                    }
                }
                if !keep || head.closes { return }
            }
        } catch {
            return
        }
    }

    private func remember(served url: String) {
        served.removeAll { $0 == url }
        served.append(url)
        if served.count > 64 { served.removeFirst() }
    }

    /// Writes the application's response; false when the connection cannot go on.
    private func write(_ answer: WebProxyAnswer, to stream: WebProxyStream, method: String) async throws -> Bool {
        var fields = answer.fields.filter {
            WebProxyFields.writable($0)
                && !["content-length", "transfer-encoding", "connection", "keep-alive"].contains($0.name.lowercased())
        }
        let status = (200...599).contains(answer.status) ? answer.status : 200
        let bodiless = method.caseInsensitiveCompare("HEAD") == .orderedSame || status == 204 || status == 304
        fields.append(bodiless ? .init("Content-Length", "0") : .init("Transfer-Encoding", "chunked"))
        stream.write(WebProxyHead.response(status: status, fields: fields).serialized)
        do {
            for try await bytes in answer.body where !bodiless {
                stream.write(WebProxyChunk.encode(bytes))
            }
        } catch {
            return false
        }
        if !bodiless { stream.write(WebProxyChunk.last) }
        return true
    }

    /// A WebSocket's handshake goes to its server, and the connection becomes a tunnel to it.
    private func tunnel(_ stream: WebProxyStream, head: WebProxyHead, request: WebProxyRequest, secure: Bool,
                        authority: WebProxyAuthority) async throws {
        let upstream = try await WebProxyUpstream.open(authority, secure: secure, server: self, request: request)
        var handshake = head
        handshake.fields = head.fields.filter {
            !["proxy-authorization", "proxy-connection"].contains($0.name.lowercased())
        }
        upstream.stream.write(handshake.serialized)
        if !stream.buffer.isEmpty {
            upstream.stream.write(stream.buffer)
            stream.buffer.removeAll()
        }
        WebProxyStream.pump(stream, upstream.stream)
        WebProxyStream.pump(upstream.stream, stream)
    }

    // MARK: Through the URL session

    enum Outcome {
        /// The response went to the client; the upstream connection stays when true.
        case finished(Bool)
        /// The response broke off after it began.
        case broken
        /// No response began: the request may go another way.
        case refused
    }

    final class Forwarding: @unchecked Sendable {
        let stream: WebProxyStream
        let request: WebProxyRequest
        let authority: WebProxyAuthority?
        var began = false
        /// How the response's body goes to the client, and how much of it went.
        var framing = WebProxyBody.none
        var sent = 0
        var done: CheckedContinuation<Outcome, Never>?

        init(stream: WebProxyStream, request: WebProxyRequest) {
            self.stream = stream
            self.request = request
            let components = URLComponents(string: request.url)
            authority = components?.host.map { WebProxyAuthority(host: $0.lowercased(), port: components?.port ?? 443) }
        }

        func finish(_ outcome: Outcome) {
            done?.resume(returning: outcome)
            done = nil
        }
    }

    private func forward(_ request: WebProxyRequest, body: Data, to stream: WebProxyStream) async -> Outcome {
        guard let target = URL(string: request.url) else { return .refused }
        var urlRequest = URLRequest(url: target)
        urlRequest.httpMethod = request.method
        // The session asks for compression itself, and undoes it.
        for field in WebProxyFields.upstream(request.fields, dropping: ["host", "content-length", "accept-encoding"]) {
            urlRequest.addValue(field.value, forHTTPHeaderField: field.name)
        }
        if !body.isEmpty { urlRequest.httpBody = body }
        let forwarding = Forwarding(stream: stream, request: request)
        let sent = urlRequest
        return await withCheckedContinuation { (done: CheckedContinuation<Outcome, Never>) in
            queue.async {
                guard let session = self.session(uid: request.uid) else { return done.resume(returning: .broken) }
                let task = session.dataTask(with: sent)
                forwarding.done = done
                self.forwardings[task.taskIdentifier] = forwarding
                task.resume()
            }
        }
    }

    /// The URL session for Linux user `uid`'s requests: the device's, or one
    /// through the guest. On `queue`.
    private func session(uid: Int) -> URLSession? {
        guard let session else { return nil }
        guard policies[uid]?.upstream == .guest else { return session }
        if let guest = guestSessions[uid] { return guest }
        let configuration = session.configuration
        configuration.proxyConfigurations = [tunnelConfiguration(uid: uid, port: _port)]
        let guest = URLSession(configuration: configuration, delegate: self, delegateQueue: session.delegateQueue)
        guestSessions[uid] = guest
        return guest
    }

    // MARK: Shared with the proxy's own connections (on `queue`)

    func noteCertificate(_ certificate: Data, for authority: WebProxyAuthority) {
        queue.async { self.certificates[authority] = certificate }
    }

    func noteSecurity(_ head: WebProxyHead, from authority: WebProxyAuthority) {
        guard let value = head.field("Strict-Transport-Security") else { return }
        queue.async { self.hsts.note(host: authority.host, value: value) }
    }

    func address(of host: String) -> String {
        queue.sync { addresses[host] ?? host }
    }

    var handlerQueue: DispatchQueue { queue }

    func trust(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool {
        await handler?.proceed(request, certificate: certificate, error: error) ?? false
    }

    func tracked(_ connection: NWConnection) -> Bool {
        queue.sync { track(connection) }
    }
}

extension WebProxyServer: URLSessionDataDelegate {
    /// Failures before the request reached the server, after which the
    /// proxy's own connection tries: TLS the session refused, App Transport
    /// Security, and a certificate left to the application.
    static let retried: Set<URLError.Code> = [
        .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
        .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
        .appTransportSecurityRequiresSecureConnection, .cancelled,
    ]

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // WebKit follows redirects itself.
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust else {
            // A server's request for credentials goes back to WebKit, which asks the application.
            return completionHandler(.rejectProtectionSpace, nil)
        }
        if let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first {
            certificates[WebProxyAuthority(host: space.host.lowercased(), port: space.port)] =
                SecCertificateCopyData(leaf) as Data
        }
        // A certificate the device does not trust fails the task before the
        // request goes out, and the proxy's own connection asks the application.
        completionHandler(.performDefaultHandling, nil)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let forwarding = forwardings[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        var fields: [WebProxyHead.Field] = []
        for (name, value) in http.allHeaderFields {
            let name = "\(name)"
            let value = "\(value)"
            switch name.lowercased() {
            case "content-encoding", "content-length", "transfer-encoding", "connection", "keep-alive":
                continue
            case "set-cookie":
                fields += WebProxyFields.cookies(value).map { .init("Set-Cookie", $0) }
            case "strict-transport-security":
                if let authority = forwarding.authority { hsts.note(host: authority.host, value: value) }
                fields.append(.init(name, value))
            default:
                fields.append(.init(name, value))
            }
        }
        // The session has undone an encoding, so the server's length is the body's only without one.
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        let length = encoding == "identity"
            ? http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil } : nil
        let head = WebProxyHead.response(status: http.statusCode, fields: length.map {
            [.init("Content-Length", String($0))]
        } ?? [])
        forwarding.framing = .of(response: head, method: forwarding.request.method)
        // A response of unknown length ends with its last chunk, not with the connection.
        if forwarding.framing == .close { forwarding.framing = .chunked }
        fields.append(contentsOf: forwarding.framing.fields(length: length, method: forwarding.request.method))
        forwarding.began = true
        forwarding.stream.write(WebProxyHead.response(status: http.statusCode, fields: fields).serialized)
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let forwarding = forwardings[dataTask.taskIdentifier], forwarding.framing != .none else { return }
        forwarding.sent += data.count
        forwarding.stream.write(forwarding.framing == .chunked ? WebProxyChunk.encode(data) : data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let forwarding = forwardings.removeValue(forKey: task.taskIdentifier) else { return }
        if let error = error as? URLError {
            let refused = !forwarding.began && Self.retried.contains(error.code)
            if !forwarding.began, !refused, forwarding.request.document {
                note(failure: error.code, for: forwarding.request.url)
            }
            forwarding.finish(refused ? .refused : .broken)
            return
        }
        if error != nil {
            forwarding.finish(.broken)
            return
        }
        switch forwarding.framing {
        case .chunked: forwarding.stream.write(WebProxyChunk.last)
        // Another length than the one promised: the connection's end tells the client.
        case let .length(length) where length != forwarding.sent: return forwarding.finish(.broken)
        default: break
        }
        forwarding.finish(.finished(true))
    }
}

/// A connection of the proxy's own to a server, for HTTP/1.1 requests one
/// after another or a WebSocket's tunnel. TLS is the device's, with the
/// application's word on a certificate the device does not trust.
final class WebProxyUpstream: @unchecked Sendable {
    let stream: WebProxyStream
    let authority: WebProxyAuthority
    let secure: Bool
    var closed: Bool { stream.ended }

    private init(_ stream: WebProxyStream, authority: WebProxyAuthority, secure: Bool) {
        self.stream = stream
        self.authority = authority
        self.secure = secure
    }

    static func open(_ authority: WebProxyAuthority, secure: Bool, server: WebProxyServer,
                     request: WebProxyRequest) async throws -> WebProxyUpstream {
        let upstream = server.policy(uid: request.uid).upstream
        // A user without the network opens nothing, a WebSocket included.
        guard upstream != .refused else { throw URLError(.notConnectedToInternet) }
        let parameters: NWParameters
        if secure {
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            sec_protocol_options_set_tls_server_name(options, authority.host)
            sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
            sec_protocol_options_set_verify_block(options, { [weak server] _, secTrust, complete in
                guard let server else { return complete(false) }
                let answer = Completion(complete)
                let trust = Trust(sec_trust_copy_ref(secTrust).takeRetainedValue())
                // Evaluation may wait on the network (revocation): off the proxy's queue.
                Trust.queue.async {
                    SecTrustEvaluateAsyncWithError(trust.trust, Trust.queue) { trust, trusted, failure in
                        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
                            return answer.call(trusted)
                        }
                        let der = SecCertificateCopyData(leaf) as Data
                        server.noteCertificate(der, for: authority)
                        if trusted { return answer.call(true) }
                        let code = failure.map { Int(CFErrorGetCode($0)) } ?? 0
                        Task { answer.call(await server.trust(request, certificate: der, error: code)) }
                    }
                }
            }, server.handlerQueue)
            parameters = NWParameters(tls: tls, tcp: .init())
        } else {
            parameters = .tcp
        }
        if upstream == .guest {
            // Through the proxy's tunnel to a guest socket of the user.
            let context = NWParameters.PrivacyContext(description: "andarium.web-proxy.guest")
            context.proxyConfigurations = [server.tunnelConfiguration(uid: request.uid)]
            parameters.setPrivacyContext(context)
        }
        let connection = NWConnection(host: NWEndpoint.Host(server.address(of: authority.host)),
                                      port: NWEndpoint.Port(rawValue: UInt16(authority.port)) ?? .any,
                                      using: parameters)
        guard server.tracked(connection) else { throw CancellationError() }
        let stream = WebProxyStream(connection)
        try await stream.open(server.handlerQueue)
        return WebProxyUpstream(stream, authority: authority, secure: secure)
    }

    func close() { stream.close() }

    /// Sends one request and writes its response to `client`, framed anew.
    func exchange(_ head: WebProxyHead, body: Data, request: WebProxyRequest, to client: WebProxyStream,
                  server: WebProxyServer) async throws -> WebProxyServer.Outcome {
        var fields = WebProxyFields.upstream(head.fields, dropping: ["content-length", "expect"])
        if !body.isEmpty || ["POST", "PUT", "PATCH"].contains(head.method.uppercased()) {
            fields.append(.init("Content-Length", String(body.count)))
        }
        var out = WebProxyHead.request(method: head.method, target: head.target, fields: fields).serialized
        out.append(body)
        stream.write(out)
        var began = false
        do {
            var response: WebProxyHead
            repeat {
                guard let next = try await stream.head() else { return .refused }
                response = next
            } while response.status >= 100 && response.status < 200
            if secure { server.noteSecurity(response, from: authority) }
            let framing = WebProxyBody.of(response: response, method: head.method)
            var fields = response.fields.filter {
                !["content-length", "transfer-encoding", "connection", "keep-alive"].contains($0.name.lowercased())
            }
            let length = response.field("Content-Length").flatMap(Int.init)
            fields.append(contentsOf: framing.fields(length: length, method: head.method))
            client.write(WebProxyHead.response(status: response.status, fields: fields).serialized)
            began = true
            var decoder = WebProxyBodyDecoder(framing)
            while !decoder.finished {
                if stream.buffer.isEmpty {
                    guard try await stream.fill() else {
                        if framing == .close { break }
                        return .broken
                    }
                }
                let bytes = try decoder.feed(&stream.buffer)
                if case .length = framing { client.write(bytes) } else { client.write(WebProxyChunk.encode(bytes)) }
            }
            switch framing {
            case .none, .length: break
            case .chunked, .close: client.write(WebProxyChunk.last)
            }
            return .finished(framing != .close && !response.closes)
        } catch {
            return began ? .broken : .refused
        }
    }
}

/// A server's trust on its way to evaluation, which runs on `queue`.
private struct Trust: @unchecked Sendable {
    static let queue = DispatchQueue(label: "andarium.web-proxy.trust", attributes: .concurrent)
    let trust: SecTrust

    init(_ trust: SecTrust) {
        self.trust = trust
    }
}

/// A TLS verify block's completion, called once from a task.
private final class Completion: @unchecked Sendable {
    private let complete: sec_protocol_verify_complete_t

    init(_ complete: @escaping sec_protocol_verify_complete_t) {
        self.complete = complete
    }

    func call(_ trusted: Bool) { complete(trusted) }
}

/// A wait for Network that ends once. A connection's next state can be on its
/// way to the handler while the handler for the last one runs: a server that
/// closes as its connection becomes ready reports both. Resuming a
/// continuation twice stops the process, so only the first one counts.
final class WebProxyWait<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?

    init(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation = continuation
    }

    func end(_ result: Result<Value, any Error>) {
        lock.withLock { () -> CheckedContinuation<Value, any Error>? in
            defer { continuation = nil }
            return continuation
        }?.resume(with: result)
    }
}

/// An NWConnection, or a guest socket's descriptor, read as a byte stream
/// with a buffer. One task reads it at a time; writes queue in order.
final class WebProxyStream: @unchecked Sendable {
    let connection: NWConnection?
    let descriptor: WebProxyDescriptor?
    var buffer = Data()
    private(set) var ended = false

    init(_ connection: NWConnection) {
        self.connection = connection
        descriptor = nil
    }

    init(descriptor: WebProxyDescriptor) {
        connection = nil
        self.descriptor = descriptor
    }

    /// Starts the connection and waits until it is ready; a descriptor is.
    func open(_ queue: DispatchQueue) async throws {
        guard let connection else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let done = WebProxyWait(continuation)
            let previous = connection.stateUpdateHandler
            connection.stateUpdateHandler = { [connection] state in
                previous?(state)
                switch state {
                case .ready:
                    connection.stateUpdateHandler = previous
                    done.end(.success(()))
                case let .failed(error), let .waiting(error):
                    connection.stateUpdateHandler = previous
                    connection.cancel()
                    done.end(.failure(error))
                case .cancelled:
                    connection.stateUpdateHandler = previous
                    done.end(.failure(CancellationError()))
                default:
                    break
                }
            }
            if connection.state == .setup { connection.start(queue: queue) }
        }
    }

    /// Reads what arrives next into the buffer; false at the end.
    func fill() async throws -> Bool {
        if ended { return false }
        if let descriptor {
            do {
                guard let data = try await descriptor.read(maximum: 256 * 1024) else {
                    ended = true
                    return false
                }
                buffer.append(data)
                return true
            } catch {
                ended = true
                throw error
            }
        }
        guard let connection else { return false }
        return try await withCheckedThrowingContinuation { (done: CheckedContinuation<Bool, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, complete, error in
                if let data, !data.isEmpty { self.buffer.append(data) }
                if let error {
                    self.ended = true
                    return done.resume(throwing: error)
                }
                if complete { self.ended = true }
                done.resume(returning: !(data?.isEmpty ?? true))
            }
        }
    }

    /// The next message head; nil when the connection ends first.
    func head() async throws -> WebProxyHead? {
        while true {
            if let end = WebProxyHead.end(in: buffer) {
                let data = buffer.prefix(end)
                buffer.removeFirst(end)
                guard let head = WebProxyHead(Data(data)) else { throw WebProxyBodyDecoder.Failure.malformed }
                return head
            }
            if buffer.count > WebProxyHead.limit { throw WebProxyBodyDecoder.Failure.malformed }
            guard try await fill() else { return nil }
        }
    }

    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        descriptor?.write(data)
        connection?.send(content: data, completion: .idempotent)
    }

    func close() {
        ended = true
        descriptor?.close()
        connection?.cancel()
    }

    /// Writes `data` and closes once it has gone.
    func finish(_ data: Data) {
        ended = true
        if let descriptor {
            descriptor.write(data)
            descriptor.closeAfterWriting()
        }
        guard let connection else { return }
        connection.send(content: data, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Copies what `from` reads to `to` until either ends.
    static func pump(_ from: WebProxyStream, _ to: WebProxyStream) {
        Task {
            do {
                while true {
                    if !from.buffer.isEmpty {
                        let bytes = from.buffer
                        from.buffer.removeAll()
                        to.write(bytes)
                    }
                    guard try await from.fill() else { break }
                }
            } catch {}
            from.close()
            to.close()
        }
    }
}
