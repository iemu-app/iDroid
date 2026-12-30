// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Network
import Security
import WebKit

/// The proxy through which the pages of an Android application load when
/// one of its WebViews' clients answers requests itself (`WebProxyServer`,
/// host service capability `webview.proxy`), and, by the guest's network
/// mode, when they must reach the network as the application would
/// (`WebProxyNetworkPolicy`): in tproxy mode every store loads through it,
/// and what the application does not answer goes out through guest sockets
/// of its Linux user; in null mode, and for an application without
/// INTERNET, no load reaches the network. It starts with the first store
/// that needs it and stops when the guest goes away; its key and credential
/// live in memory only, from start to stop. A proxy whose listener iOS took
/// away while Andarium was suspended starts again with them, and the data
/// stores move to its port.
@MainActor
final class GuestWebProxy {
    private var server: WebProxyServer?
    private var starting: Task<WebProxyServer?, Never>?
    private let handler: Handler
    private var key: WebProxyKey?
    private var credential: WebProxyCredential?
    /// The data stores that load through the proxy.
    private var attached: [WebViewApplication: WKWebsiteDataStore] = [:]
    /// Every store routed this run, with what it was routed by.
    private var routed: [WebViewApplication: (store: WKWebsiteDataStore, intercepts: Bool, internet: Bool)] = [:]
    /// The guest's network mode, for the run under way.
    var mode = GuestNetworkMode.standard
    /// The guest's network as the proxy reaches it in tproxy mode.
    private let guestNetwork = WebProxyGuestNetwork { uid, udp, address, port, milliseconds in
        kernarium_runtime_loader_connect_guest_socket(
            UInt32(clamping: uid),
            UInt32(udp ? KERNARIUM_RUNTIME_GUEST_SOCKET_UDP : KERNARIUM_RUNTIME_GUEST_SOCKET_TCP),
            address, UInt32(port), UInt32(clamping: milliseconds))
    }
    /// The guest's name servers (`net.dns`), through which the proxy looks
    /// up names in tproxy mode.
    var dns: GuestDNS {
        get { guestNetwork.dns }
        set { guestNetwork.dns = newValue }
    }

    init(views: GuestWebViews) {
        handler = Handler(views: views)
    }

    /// Whether the data store of `app` loads through the proxy.
    func serves(_ app: WebViewApplication) -> Bool {
        key != nil && attached[app] != nil
    }

    /// Whether a server certificate is the proxy's leaf for this run.
    func carries(_ trust: SecTrust) -> Bool {
        key?.carries(trust) ?? false
    }

    /// The certificate (DER) of the server of the document at `url`: empty
    /// when the application served it, nil when the proxy did not load it.
    func certificate(for url: String) -> Data? {
        server?.certificate(for: url)
    }

    /// Why the network failed the last load of the document at `url`
    /// through the proxy (WebKit sees a closed connection).
    func failure(for url: String) -> URLError.Code? {
        server?.failure(for: url)
    }

    /// Whether the application reaches the network as the device does, so
    /// that the device may fetch for it.
    func reachesDevice(_ app: WebViewApplication) -> Bool {
        WebProxyNetworkPolicy.upstream(mode: mode, internet: routed[app]?.internet ?? true) == .device
    }

    /// Whether `route` would change how the store of `app` loads.
    func changes(_ app: WebViewApplication, intercepts: Bool, internet: Bool) -> Bool {
        guard let routed = routed[app] else { return true }
        return routed.intercepts != intercepts || routed.internet != internet
    }

    /// Routes `store`, of the application `app`, by the network mode, whether
    /// it answers its pages' requests and whether it holds INTERNET. Its loads
    /// follow the route when this returns; a proxy that cannot start leaves
    /// the store unreachable, except where it would load directly without one.
    func route(_ store: WKWebsiteDataStore, app: WebViewApplication, intercepts: Bool, internet: Bool) async {
        routed[app] = (store, intercepts, internet)
        switch WebProxyNetworkPolicy.store(mode: mode, intercepts: intercepts, internet: internet) {
        case .direct:
            attached[app] = nil
            store.proxyConfigurations = []
        case .unreachable:
            attached[app] = nil
            store.proxyConfigurations = [WebProxyServer.unreachableConfiguration]
        case .proxy:
            let policy = WebProxyServer.Policy(
                intercepts: intercepts, upstream: WebProxyNetworkPolicy.upstream(mode: mode, internet: internet))
            guard let server = await running() else {
                attached[app] = nil
                let direct = WebProxyNetworkPolicy.store(mode: mode, intercepts: false, internet: internet) == .direct
                store.proxyConfigurations = direct ? [] : [WebProxyServer.unreachableConfiguration]
                return
            }
            server.setPolicy(policy, uid: app.uid)
            if attached[app] !== store {
                store.proxyConfigurations = [server.configuration(uid: app.uid)]
                attached[app] = store
            }
        }
    }

    /// The data store of `app` is gone.
    func forget(_ app: WebViewApplication) {
        routed[app] = nil
        attached[app] = nil
    }

    /// The guest went away: the stores load directly again, and the key and
    /// credential are gone.
    func stop() {
        for (store, _, _) in routed.values { store.proxyConfigurations = [] }
        routed.removeAll()
        attached.removeAll()
        starting = nil
        server?.stop()
        server = nil
        key = nil
        credential = nil
    }

    /// The proxy's listener failed: a new proxy with the run's key and
    /// credential takes the stores; until it does, their loads fail.
    private func restart(_ failed: WebProxyServer) async {
        guard server === failed else { return }
        server = nil
        guard let server = await running() else { return }
        for (app, store) in attached {
            if let routed = routed[app] {
                server.setPolicy(.init(intercepts: routed.intercepts,
                                       upstream: WebProxyNetworkPolicy.upstream(mode: mode, internet: routed.internet)),
                                 uid: app.uid)
            }
            store.proxyConfigurations = [server.configuration(uid: app.uid)]
        }
    }

    private func running() async -> WebProxyServer? {
        if let server { return server }
        if let starting { return await starting.value }
        if key == nil {
            key = try? WebProxyKey()
            credential = WebProxyCredential()
        }
        guard let key, let credential else { return nil }
        let made = WebProxyServer(key: key, credential: credential, handler: handler)
        made.guestNetwork = guestNetwork
        made.failed = { [weak self, weak made] in
            Task { @MainActor in
                guard let made else { return }
                await self?.restart(made)
            }
        }
        let task = Task<WebProxyServer?, Never> {
            do {
                try await made.start()
            } catch {
                return nil
            }
            return made
        }
        starting = task
        let started = await task.value
        // A stop while it started wins.
        guard starting == task else {
            started?.stop()
            return nil
        }
        starting = nil
        server = started
        return started
    }

    /// Takes the proxy's questions to the web views, on the main actor.
    private nonisolated final class Handler: WebProxyHandler, @unchecked Sendable {
        private weak var views: GuestWebViews?

        init(views: GuestWebViews) {
            self.views = views
        }

        func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? {
            await views?.proxied(request)
        }

        func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool {
            await views?.proceed(request, certificate: certificate, error: error) ?? false
        }
    }
}
