// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit
import WebKit

/// Android's WebViews, each shown with a `WKWebView` of the device in the
/// display-layer region its Android view leaves (`webview` host service).
/// The guest's WebView provider names a view by the id of its region; the
/// web view lives here from `create` to `destroy`, and the region shows it
/// whenever the Android view is on screen. Each Android application's pages
/// keep their cookies and storage in a data store of their own.
@MainActor
final class GuestWebViews: NSObject {
    static let shared = GuestWebViews()

    /// Sends a report to the guest; nil while no guest takes them.
    var send: ((WebViewMessage) -> Void)?

    private final class Entry {
        let id: Int
        let view: WKWebView
        var observations: [NSKeyValueObservation] = []
        /// A load the application asked for, which it is not asked about.
        var requested = false
        var stateQueued = false
        var sentState: WebViewState?

        init(id: Int, view: WKWebView) {
            self.id = id
            self.view = view
        }
    }

    private var entries: [Int: Entry] = [:]
    /// Navigations waiting on the application's `shouldOverrideUrlLoading`.
    private var decisions: [Int: CheckedContinuation<WKNavigationActionPolicy, Never>] = [:]
    private var nextDecision = 1
    /// How long a navigation waits on the application before it goes ahead.
    private static let decisionTimeout: Duration = .seconds(5)

    /// The web view of region `id`, if the guest made one.
    func view(for id: Int) -> UIView? {
        entries[id]?.view
    }

    func handle(_ message: WebViewMessage) {
        switch message {
        case let .create(id, uid):
            create(id: id, uid: uid)
        case let .destroy(id):
            destroy(id)
        case let .load(id, url, headers):
            guard let entry = entries[id] else { return }
            guard let target = URL(string: url) else {
                send?(.error(id: id, url: url, code: Self.errorBadURL, description: "Bad URL"))
                return
            }
            var request = URLRequest(url: target)
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            entry.requested = true
            entry.view.load(request)
        case let .loadHTML(id, html, baseURL):
            guard let entry = entries[id] else { return }
            entry.requested = true
            entry.view.loadHTMLString(html, baseURL: baseURL.flatMap { URL(string: $0) })
        case let .navigate(id, action):
            guard let view = entries[id]?.view else { return }
            switch action {
            case .back: view.goBack()
            case .forward: view.goForward()
            case .reload: view.reload()
            case .stop: view.stopLoading()
            }
        case let .evaluate(id, request, script):
            guard let view = entries[id]?.view else {
                send?(.result(request: request, value: nil))
                return
            }
            view.evaluateJavaScript(script) { [weak self] result, error in
                // Android's WebView answers "null" for a script that throws or
                // returns what JSON cannot hold.
                self?.send?(.result(request: request, value: error == nil ? Self.json(result) : "null"))
            }
        case let .settings(id, javaScript, userAgent):
            guard let view = entries[id]?.view else { return }
            view.configuration.defaultWebpagePreferences.allowsContentJavaScript = javaScript
            view.customUserAgent = userAgent
        case let .decided(request, override):
            decisions.removeValue(forKey: request)?.resume(returning: override ? .cancel : .allow)
        case .state, .page, .result, .error, .decide:
            break
        }
    }

    /// The guest went away: so do its web views.
    func removeAll() {
        for id in Array(entries.keys) { destroy(id) }
        for (_, waiting) in decisions { waiting.resume(returning: .cancel) }
        decisions.removeAll()
    }

    private func create(id: Int, uid: Int) {
        destroy(id)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.storeIdentifier(uid: uid))
        configuration.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: configuration)
        // The region is a part of the guest's screen, not the device's: the
        // page takes no insets from the device's safe area.
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.navigationDelegate = self
        view.uiDelegate = self
        let entry = Entry(id: id, view: view)
        // WebKit changes these on the main thread.
        let changed: () -> Void = { [weak self] in MainActor.assumeIsolated { self?.queueState(id) } }
        entry.observations = [
            view.observe(\.url) { _, _ in changed() },
            view.observe(\.title) { _, _ in changed() },
            view.observe(\.estimatedProgress) { _, _ in changed() },
            view.observe(\.canGoBack) { _, _ in changed() },
            view.observe(\.canGoForward) { _, _ in changed() },
            view.observe(\.isLoading) { _, _ in changed() },
        ]
        entries[id] = entry
    }

    private func destroy(_ id: Int) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.observations.forEach { $0.invalidate() }
        entry.view.stopLoading()
        entry.view.navigationDelegate = nil
        entry.view.uiDelegate = nil
        entry.view.removeFromSuperview()
    }

    /// The page's state goes to the guest once per turn of the main loop, and
    /// only when it changed.
    private func queueState(_ id: Int) {
        guard let entry = entries[id], !entry.stateQueued else { return }
        entry.stateQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let entry = self.entries[id] else { return }
            entry.stateQueued = false
            let view = entry.view
            let state = WebViewState(
                id: id, url: view.url?.absoluteString ?? "", title: view.title ?? "",
                progress: Int((view.estimatedProgress * 100).rounded()), canGoBack: view.canGoBack,
                canGoForward: view.canGoForward, loading: view.isLoading)
            guard state != entry.sentState else { return }
            entry.sentState = state
            self.send?(.state(state))
        }
    }

    private func entry(of view: WKWebView) -> Entry? {
        entries.values.first { $0.view === view }
    }

    /// Each Android application's data store: the same for every one of its
    /// WebViews and every run.
    static func storeIdentifier(uid: Int) -> UUID {
        UUID(uuidString: String(format: "69647264-0000-4000-8000-%012llx", UInt64(max(0, uid))))!
    }

    /// The JSON Android's `evaluateJavascript` hands its callback.
    static func json(_ value: Any?) -> String {
        guard let value, !(value is NSNull),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8)
        else { return "null" }
        return text
    }

    // WebViewClient's error codes.
    static let errorUnknown = -1
    static let errorHostLookup = -2
    static let errorConnect = -6
    static let errorTimeout = -8
    static let errorUnsupportedScheme = -10
    static let errorFailedSSLHandshake = -11
    static let errorBadURL = -12

    static func androidError(_ error: NSError) -> Int {
        guard error.domain == NSURLErrorDomain else { return errorUnknown }
        switch error.code {
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return errorHostLookup
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet:
            return errorConnect
        case NSURLErrorTimedOut: return errorTimeout
        case NSURLErrorUnsupportedURL: return errorUnsupportedScheme
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateNotYetValid,
             NSURLErrorServerCertificateHasUnknownRoot: return errorFailedSSLHandshake
        case NSURLErrorBadURL: return errorBadURL
        default: return errorUnknown
        }
    }

    private func failed(_ view: WKWebView, _ error: Error) {
        let error = error as NSError
        // A load another one replaced, or one the application took over, did not fail.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        guard let entry = entry(of: view) else { return }
        let url = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? view.url?.absoluteString ?? ""
        send?(.error(id: entry.id, url: url, code: Self.androidError(error), description: error.localizedDescription))
    }
}

extension GuestWebViews: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async
        -> WKNavigationActionPolicy {
        guard let entry = entry(of: webView) else { return .cancel }
        if entry.requested {
            entry.requested = false
            return .allow
        }
        // Android asks the application about the main frame's navigations
        // that the page makes, not about going back, forward or reloading.
        guard navigationAction.targetFrame?.isMainFrame ?? true,
              navigationAction.navigationType != .backForward, navigationAction.navigationType != .reload,
              let url = navigationAction.request.url?.absoluteString, let send
        else { return .allow }
        let request = nextDecision
        nextDecision += 1
        send(.decide(id: entry.id, request: request, url: url,
                     gesture: navigationAction.navigationType == .linkActivated,
                     redirect: false))
        Task { [weak self] in
            try? await Task.sleep(for: Self.decisionTimeout)
            self?.decisions.removeValue(forKey: request)?.resume(returning: .allow)
        }
        return await withCheckedContinuation { decisions[request] = $0 }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let entry = entry(of: webView) else { return }
        send?(.page(id: entry.id, finished: false, url: webView.url?.absoluteString ?? ""))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let entry = entry(of: webView) else { return }
        send?(.page(id: entry.id, finished: true, url: webView.url?.absoluteString ?? ""))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(webView, error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(webView, error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }
}

extension GuestWebViews: WKUIDelegate {
    /// A link to a new window opens in the same view, as in an Android WebView
    /// that does not support several windows.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in done.resume() })
            guard present(alert, over: webView) else { return done.resume() }
        }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
                done.resume(returning: false)
            })
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in
                done.resume(returning: true)
            })
            guard present(alert, over: webView) else { return done.resume(returning: false) }
        }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
                done.resume(returning: nil)
            })
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { [weak alert] _ in
                done.resume(returning: alert?.textFields?.first?.text ?? "")
            })
            guard present(alert, over: webView) else { return done.resume(returning: nil) }
        }
    }

    /// Shows a page's dialog from the screen the web view is on.
    private func present(_ alert: UIAlertController, over view: WKWebView) -> Bool {
        guard var top = view.window?.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        top.present(alert, animated: true)
        return true
    }
}
