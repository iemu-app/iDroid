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
    /// Calls of the application's objects waiting on their results.
    private var invocations: [Int: CheckedContinuation<String?, Never>] = [:]
    private var nextRequest = 1
    /// How long a navigation waits on the application before it goes ahead.
    private static let decisionTimeout: Duration = .seconds(5)
    /// How long a page's call of the application's object waits for its result.
    private static let invocationTimeout: Duration = .seconds(30)
    /// Each Android application's data store, by Linux user.
    private var stores: [Int: WKWebsiteDataStore] = [:]
    /// The applications that follow their cookies, by Linux user.
    private var cookieWatchers: [Int: CookieWatcher] = [:]

    /// A page's request for a URL the guest serves, by the number the guest
    /// answers it with.
    private final class Load {
        let id: Int
        let task: any WKURLSchemeTask
        var responded = false

        init(id: Int, task: any WKURLSchemeTask) {
            self.id = id
            self.task = task
        }
    }

    private var loads: [Int: Load] = [:]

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
        case let .post(id, url, body):
            guard let entry = entries[id] else { return }
            guard let target = URL(string: url) else {
                send?(.error(id: id, url: url, code: Self.errorBadURL, description: "Bad URL"))
                return
            }
            var request = URLRequest(url: target)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            entry.requested = true
            entry.view.load(request)
        case let .loadHTML(id, html, baseURL):
            guard let entry = entries[id] else { return }
            entry.requested = true
            // As the response to a request for its base URL, the page joins the
            // history, as Android's loadDataWithBaseURL does; WebKit leaves a
            // loadHTMLString page out of it.
            let base = baseURL.flatMap { URL(string: $0) } ?? URL(string: "about:blank")!
            entry.view.loadSimulatedRequest(URLRequest(url: base), responseHTML: html)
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
        case let .interfaces(id, interfaces):
            guard let view = entries[id]?.view else { return }
            let controller = view.configuration.userContentController
            controller.removeAllUserScripts()
            guard !interfaces.isEmpty else { return }
            let source = WebViewBridge.script(interfaces: interfaces)
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false))
            // The page already shown gets them too.
            view.evaluateJavaScript(source)
        case let .invoked(request, result):
            invocations.removeValue(forKey: request)?.resume(returning: result)
        case let .watchCookies(uid):
            guard cookieWatchers[uid] == nil else { return sendCookies(uid) }
            let watcher = CookieWatcher(uid: uid, owner: self)
            cookieWatchers[uid] = watcher
            store(uid).httpCookieStore.add(watcher)
            sendCookies(uid)
        case let .setCookie(uid, url, value):
            guard let target = URL(string: url) else { return }
            let cookieStore = store(uid).httpCookieStore
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: target) {
                cookieStore.setCookie(cookie)
            }
        case let .removeCookies(uid, sessionOnly):
            let cookieStore = store(uid).httpCookieStore
            cookieStore.getAllCookies { cookies in
                for cookie in cookies where !sessionOnly || cookie.isSessionOnly { cookieStore.delete(cookie) }
            }
        case let .response(request, status, mime, encoding, headers):
            guard let load = loads[request], !load.responded, let url = load.task.request.url else { return }
            var fields = headers.filter { $0.key.caseInsensitiveCompare("Content-Type") != .orderedSame }
            if !mime.isEmpty { fields["Content-Type"] = encoding.map { "\(mime); charset=\($0)" } ?? mime }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: fields) else { return }
            load.responded = true
            load.task.didReceive(response)
        case let .data(request, bytes):
            guard let load = loads[request], load.responded else { return }
            load.task.didReceive(bytes)
        case let .end(request, failed):
            guard let load = loads.removeValue(forKey: request) else { return }
            if failed || !load.responded {
                load.task.didFailWithError(URLError(.resourceUnavailable))
            } else {
                load.task.didFinish()
            }
        case .state, .page, .result, .error, .decide, .invoke, .download, .cookies, .request, .cancel:
            break
        }
    }

    private func store(_ uid: Int) -> WKWebsiteDataStore {
        if let store = stores[uid] { return store }
        let made = WKWebsiteDataStore(forIdentifier: Self.storeIdentifier(uid: uid))
        stores[uid] = made
        return made
    }

    private var cookiesQueued: Set<Int> = []

    /// An application's cookies go to the guest once per turn of the main loop.
    fileprivate func sendCookies(_ uid: Int) {
        guard cookiesQueued.insert(uid).inserted else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cookiesQueued.remove(uid)
            self.store(uid).httpCookieStore.getAllCookies { [weak self] cookies in
                self?.send?(.cookies(uid: uid, cookies: cookies.map(Self.cookie)))
            }
        }
    }

    static func cookie(_ cookie: HTTPCookie) -> WebCookie {
        WebCookie(name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
                  secure: cookie.isSecure, httpOnly: cookie.isHTTPOnly,
                  expires: cookie.expiresDate.map { Int($0.timeIntervalSince1970 * 1000) } ?? 0)
    }

    /// The guest went away: so do its web views.
    func removeAll() {
        for id in Array(entries.keys) { destroy(id) }
        for (_, waiting) in decisions { waiting.resume(returning: .cancel) }
        decisions.removeAll()
        for (_, waiting) in invocations { waiting.resume(returning: nil) }
        invocations.removeAll()
        for (uid, watcher) in cookieWatchers { store(uid).httpCookieStore.remove(watcher) }
        cookieWatchers.removeAll()
    }

    private func create(id: Int, uid: Int) {
        destroy(id)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store(uid)
        configuration.allowsInlineMediaPlayback = true
        for scheme in WebViewMessage.guestSchemes { configuration.setURLSchemeHandler(self, forURLScheme: scheme) }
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
        // WebKit stops the view's loads; none is answered after.
        loads = loads.filter { $0.value.id != id }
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
            self.sendState(entry)
        }
    }

    /// The page's state now, if it changed: before a page event, so that the
    /// application's onPageFinished reads the page's title and history.
    private func sendState(_ entry: Entry, title: String? = nil) {
        let view = entry.view
        let shown = view.title ?? ""
        let state = WebViewState(
            id: entry.id, url: view.url?.absoluteString ?? "", title: shown.isEmpty ? title ?? "" : shown,
            progress: Int((view.estimatedProgress * 100).rounded()), canGoBack: view.canGoBack,
            canGoForward: view.canGoForward, loading: view.isLoading)
        guard state != entry.sentState else { return }
        entry.sentState = state
        send?(.state(state))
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
        let request = nextRequest
        nextRequest += 1
        send(.decide(id: entry.id, request: request, url: url,
                     gesture: navigationAction.navigationType == .linkActivated,
                     redirect: false))
        Task { [weak self] in
            try? await Task.sleep(for: Self.decisionTimeout)
            self?.decisions.removeValue(forKey: request)?.resume(returning: .allow)
        }
        return await withCheckedContinuation { decisions[request] = $0 }
    }

    /// What the view cannot show, or a file served as an attachment, goes to
    /// the application's DownloadListener instead.
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async
        -> WKNavigationResponsePolicy {
        guard navigationResponse.isForMainFrame, let entry = entry(of: webView), let send else { return .allow }
        let response = navigationResponse.response
        let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let attachment = disposition?.lowercased().hasPrefix("attachment") ?? false
        guard attachment || !navigationResponse.canShowMIMEType else { return .allow }
        send(.download(id: entry.id, url: response.url?.absoluteString ?? "", mime: response.mimeType ?? "",
                       length: Int(response.expectedContentLength), disposition: disposition))
        return .cancel
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let entry = entry(of: webView) else { return }
        sendState(entry)
        send?(.page(id: entry.id, finished: false, url: webView.url?.absoluteString ?? ""))
    }

    /// WebKit sets the view's title a moment after a load finishes, and
    /// Android's onPageFinished comes after the page's title: the document's
    /// title goes first.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard entry(of: webView) != nil else { return }
        let url = webView.url?.absoluteString ?? ""
        webView.evaluateJavaScript("document.title") { [weak self] result, _ in
            guard let self, let entry = self.entry(of: webView) else { return }
            self.sendState(entry, title: result as? String)
            self.send?(.page(id: entry.id, finished: true, url: url))
        }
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
        if prompt == WebViewBridge.prompt { return await invoke(webView, defaultText ?? "") }
        return await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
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

    /// A page's call of one of the application's objects: its result, as the
    /// prompt answers it.
    private func invoke(_ webView: WKWebView, _ text: String) async -> String? {
        guard let entry = entry(of: webView), let send, let call = WebViewBridge.call(text) else { return nil }
        let request = nextRequest
        nextRequest += 1
        send(.invoke(id: entry.id, request: request, object: call.object, method: call.method,
                     arguments: call.arguments))
        Task { [weak self] in
            try? await Task.sleep(for: Self.invocationTimeout)
            self?.invocations.removeValue(forKey: request)?.resume(returning: nil)
        }
        let result = await withCheckedContinuation { invocations[request] = $0 }
        return WebViewBridge.answer(result)
    }

    /// Shows a page's dialog from the screen the web view is on.
    private func present(_ alert: UIAlertController, over view: WKWebView) -> Bool {
        guard var top = view.window?.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        top.present(alert, animated: true)
        return true
    }
}

/// Tells the guest when an application's cookies change.
@MainActor
/// A page's request for a URL of a scheme the guest serves goes to the
/// application, which answers it as its own WebView would: from its assets,
/// its files, or its `shouldInterceptRequest`.
extension GuestWebViews: WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard let entry = entry(of: webView), let send, let url = request.url else {
            urlSchemeTask.didFailWithError(URLError(.cannotConnectToHost))
            return
        }
        let number = nextRequest
        nextRequest += 1
        loads[number] = Load(id: entry.id, task: urlSchemeTask)
        send(.request(id: entry.id, request: number, url: url.absoluteString, method: request.httpMethod ?? "GET",
                      headers: request.allHTTPHeaderFields ?? [:], mainFrame: request.mainDocumentURL == url))
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        guard let number = loads.first(where: { $0.value.task === urlSchemeTask })?.key else { return }
        loads.removeValue(forKey: number)
        send?(.cancel(request: number))
    }
}

private final class CookieWatcher: NSObject, WKHTTPCookieStoreObserver {
    let uid: Int
    weak var owner: GuestWebViews?

    init(uid: Int, owner: GuestWebViews) {
        self.uid = uid
        self.owner = owner
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        MainActor.assumeIsolated { owner?.sendCookies(uid) }
    }
}
