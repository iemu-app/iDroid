// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Network
import Security
import WebKit

/// The proxy through which the pages of an Android application load when
/// one of its WebViews' clients answers requests itself (`WebProxyServer`,
/// host service capability `webview.proxy`). It starts with the guest's
/// first such WebView and stops when the guest goes away; its key and
/// credential live in memory only, from start to stop.
@MainActor
final class GuestWebProxy {
    private var server: WebProxyServer?
    private var starting: Task<WebProxyServer?, Never>?
    private let handler: Handler
    /// The Linux users whose data stores load through the proxy.
    private var users: Set<Int> = []

    init(views: GuestWebViews) {
        handler = Handler(views: views)
    }

    /// Whether the data store of Linux user `uid` loads through the proxy.
    func serves(_ uid: Int) -> Bool {
        server != nil && users.contains(uid)
    }

    /// Whether a server certificate is the proxy's leaf for this run.
    func carries(_ trust: SecTrust) -> Bool {
        server?.key.carries(trust) ?? false
    }

    /// The certificate (DER) of the server of the document at `url`: empty
    /// when the application served it, nil when the proxy did not load it.
    func certificate(for url: String) -> Data? {
        server?.certificate(for: url)
    }

    /// Has `store`, of Linux user `uid`, load through the proxy; false when it cannot start.
    func attach(_ store: WKWebsiteDataStore, uid: Int) async -> Bool {
        guard let server = await running() else { return false }
        store.proxyConfigurations = [server.configuration(uid: uid)]
        users.insert(uid)
        return true
    }

    /// The guest went away: the stores load directly again, and the key and
    /// credential are gone.
    func stop(stores: [Int: WKWebsiteDataStore]) {
        for uid in users { stores[uid]?.proxyConfigurations = [] }
        users.removeAll()
        starting = nil
        server?.stop()
        server = nil
    }

    private func running() async -> WebProxyServer? {
        if let server { return server }
        if let starting { return await starting.value }
        let handler = self.handler
        let task = Task<WebProxyServer?, Never> { @MainActor in
            guard let key = try? WebProxyKey() else { return nil }
            let server = WebProxyServer(key: key, credential: WebProxyCredential(), handler: handler)
            do {
                try await server.start()
            } catch {
                return nil
            }
            return server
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
