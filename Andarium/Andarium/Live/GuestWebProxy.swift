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
/// credential live in memory only, from start to stop. A proxy whose
/// listener iOS took away while Andarium was suspended starts again with
/// them, and the data stores move to its port.
@MainActor
final class GuestWebProxy {
    private var server: WebProxyServer?
    private var starting: Task<WebProxyServer?, Never>?
    private let handler: Handler
    private var key: WebProxyKey?
    private var credential: WebProxyCredential?
    /// The data stores that load through the proxy, by Linux user.
    private var attached: [Int: WKWebsiteDataStore] = [:]

    init(views: GuestWebViews) {
        handler = Handler(views: views)
    }

    /// Whether the data store of Linux user `uid` loads through the proxy.
    func serves(_ uid: Int) -> Bool {
        key != nil && attached[uid] != nil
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

    /// Has `store`, of Linux user `uid`, load through the proxy; false when it cannot start.
    func attach(_ store: WKWebsiteDataStore, uid: Int) async -> Bool {
        guard let server = await running() else { return false }
        store.proxyConfigurations = [server.configuration(uid: uid)]
        attached[uid] = store
        return true
    }

    /// The guest went away: the stores load directly again, and the key and
    /// credential are gone.
    func stop() {
        for store in attached.values { store.proxyConfigurations = [] }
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
        for (uid, store) in attached { store.proxyConfigurations = [server.configuration(uid: uid)] }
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
