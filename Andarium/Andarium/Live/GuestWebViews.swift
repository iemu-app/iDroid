// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CryptoKit
import UIKit
import WebKit

/// Android's WebViews, each shown with a `WKWebView` of the device in the
/// display-layer region its Android view leaves (`webview` host service).
/// The guest's WebView provider names a view by the id of its region; the
/// web view lives here from `create` to `destroy`, and the region shows it
/// whenever the Android view is on screen. Each Android application's pages
/// keep their cookies and storage in a data store of their own. What the
/// application gives its pages (`addJavascriptInterface`'s objects, AndroidX
/// WebKit's message listeners and document start scripts) goes into each
/// document as user scripts, in that order (`WebViewInjection`). A web view
/// keeps every touch it takes, and the guest's touchscreen gets a copy of it
/// where the guest's WebViews take copies (`takesTouchCopies`): the Android
/// WebView drops it, and the rest of Android sees its screen touched
/// (SystemUI's back gesture, a popup that closes at a touch beside it). With a guest that names
/// `webview.api` (`WebViewAPIMessage`), the application answers a page's
/// dialogs, file inputs and requests for the camera, the microphone and the
/// position first, as Android's WebView asks its clients; the device's own
/// questions show only where the application leaves them, and the person's
/// choice to keep a device from Android refuses a page at once.
@MainActor
final class GuestWebViews: NSObject {
    static let shared = GuestWebViews()

    /// Sends a report to the guest; nil while no guest takes them.
    var send: ((WebViewMessage) -> Void)?
    /// Whether the guest's WebViews take the touches copied to them
    /// (`WebViewMessage.edgesCapability`).
    var takesTouchCopies = false
    /// Whether the guest takes the newer messages (`webview.api`).
    var apiOffered = false
    /// The person's choice for a device of the guest; nil without one.
    var deviceChoice: (GuestDevice) -> PermissionChoice? = { _ in nil }

    private final class Entry {
        let id: Int
        let app: WebViewApplication
        var uid: Int { app.uid }
        /// What the region shows: the web view, which a window the page opened can replace.
        let container = UIView()
        var view: WKWebView
        var observations: [NSKeyValueObservation] = []
        /// Settings the page's windows and console follow.
        var windows = false
        var console = false
        var consoleListening = false
        var consoleSent = 0
        var consoleSecond: Int64 = 0
        var scrollQueued = false
        var sentScroll: [Double] = []
        /// The main frame's certificate as last sent.
        var sentCertificate: Data?
        /// A load the application asked for, which it is not asked about.
        var requested = false
        var stateQueued = false
        var sentState: WebViewState?
        var interfaces: [String: [String]] = [:]
        var listeners: [WebViewInjection.Listener] = []
        var scripts: [(number: Int, source: String, rules: WebViewOriginRules)] = []
        /// Whether the view has the listeners' message handler.
        var listening = false
        /// The objects that posted lately, by the number the application replies to them with.
        var replies: [Int: Reply] = [:]
        var replyNumbers: [String: Int] = [:]
        var replyOrder: [Int] = []
        /// What `webview.settings` and `webview.options` set, for a view made again.
        var settings: (javaScript: Bool, userAgent: String?, popups: Bool)?
        var options = WebViewOptions()
        /// The application paused the view (`onPause`).
        var paused = false
        /// The device muted the page's capture for a pause.
        var mutedCapture = false
        /// A main-frame navigation began and has not committed.
        var provisional = false
        /// The server (host:port) whose certificate the application refused last.
        var refusedServer: String?
        /// That navigation, whose server redirects the application hears as redirects.
        var provisionalNavigation: WKNavigation?
        var committedURL: String?
        /// The type of the main frame's last navigation, for the report of a reload.
        var navigationType: WKNavigationType?
        /// The first page of the back list since `clearHistory`.
        var historyFloor: WKBackForwardListItem?
        /// The zoom each page starts at (`setInitialScale`); 0 for its own.
        var initialZoom = 0.0
        var zoomQueued = false
        var sentZoom: [Double] = []
        /// The page's icon as last sent.
        var icon: (url: URL, png: Data)?
        /// The files the application chose for the page's inputs, by request, until the view goes.
        var uploads: [Int: WebViewUploads] = [:]
        var fullscreen = false
        /// Whether the client answers the pages' requests and follows their
        /// loads, through the proxy (`intercept`).
        var requests = false
        var resources = false
        /// The main frame's navigation under way, and when the view last navigated.
        var pending: String?
        var used = 0

        init(id: Int, app: WebViewApplication, view: WKWebView) {
            self.id = id
            self.app = app
            self.view = view
            container.backgroundColor = .clear
        }
    }

    /// An object of a message listener that posted, in the frame it is in.
    private struct Reply {
        let frame: WKFrameInfo
        let post: WebViewInjection.Post

        var key: String { Self.key(post) }

        static func key(_ post: WebViewInjection.Post) -> String { "\(post.token)\u{0}\(post.name)\u{0}\(post.serial)" }
    }

    /// How many posting objects a view keeps the numbers of.
    private static let replyLimit = 256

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
    /// The folder of the guest that runs, whose applications' data stores are its own (`WebViewStores`).
    var guestFolder: URL?
    /// Each Android application's data store.
    private var stores: [WebViewApplication: WKWebsiteDataStore] = [:]
    /// Questions to the application: credentials, an untrusted certificate, a long press.
    private var credentialAnswers: [Int: CheckedContinuation<(String, String)?, Never>] = [:]
    private var certificateAnswers: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var pressAnswers: [Int: CheckedContinuation<Bool, Never>] = [:]
    /// How long the device waits for the application's credentials or its word on a certificate.
    private static let questionTimeout: Duration = .seconds(60)
    /// How long a long press waits for the application to take it.
    private static let pressTimeout: Duration = .seconds(1)
    /// The untrusted certificates each application let through, by Linux user, until it clears them.
    private var allowedCertificates: [Int: Set<String>] = [:]
    /// Windows pages opened, until the application shows them or not.
    private var windows: [Int: (view: WKWebView, opener: Int)] = [:]
    /// How long a window waits for the application to show it.
    private static let windowTimeout: Duration = .seconds(10)
    /// The console messages a page may send each second.
    private static let consoleLimit = 200
    /// The applications that follow their cookies.
    private var cookieWatchers: [WebViewApplication: CookieWatcher] = [:]
    /// The application's answers to the pages' questions (`webview.api`).
    private let dialogAnswers = WebViewQuestions<WebViewDialogAnswer>()
    private let chosenFiles = WebViewQuestions<[URL]>()
    private let mediaAnswers = WebViewQuestions<WebViewDecision>()
    private let positionAnswers = WebViewQuestions<WebViewDecision>()
    private let goneAnswers = WebViewQuestions<Bool>()
    /// How long a page's request for a device waits for the application, which then refuses it.
    private static let deviceTimeout: Duration = .seconds(60)
    /// How long the device waits to hear whether a page whose process ended loads again.
    private static let goneTimeout: Duration = .seconds(5)
    /// The applications whose WebViews' timers are paused (`pauseTimers`), by Linux user.
    private var timersPaused: Set<Int> = []
    /// The page requests of windows the application has not shown yet, by window.
    private var windowTasks: [Int: [any WKURLSchemeTask]] = [:]
    /// The UI delegate of a view whose application chooses files itself.
    private lazy var filePanels = FilePanelDelegate(owner: self)

    /// A page's request for a URL the guest serves, by the number the guest
    /// answers it with.
    private final class Load {
        let id: Int
        let task: any WKURLSchemeTask
        /// The main frame's document: WebKit hands its navigation delegate no status of the guest's schemes.
        let mainFrame: Bool
        var responded = false

        init(id: Int, task: any WKURLSchemeTask, mainFrame: Bool) {
            self.id = id
            self.task = task
            self.mainFrame = mainFrame
        }
    }

    private var loads: [Int: Load] = [:]

    /// Whether the guest's WebViews say which clients answer requests
    /// (`webview.proxy`): their pages then load through the proxy.
    var proxyOffered = false
    private lazy var proxy = GuestWebProxy(views: self)
    /// The guest's network mode for the run, which decides how each
    /// application's pages reach the network (`WebProxyNetworkPolicy`).
    var networkMode: GuestNetworkMode {
        get { proxy.mode }
        set { proxy.mode = newValue }
    }
    /// The guest's name servers (`net.dns`), for the proxy's lookups.
    var dns: GuestDNS {
        get { proxy.dns }
        set { proxy.dns = newValue }
    }
    /// The Linux users whose WebViews' clients answer requests, this run.
    private var intercepting: Set<Int> = []
    /// Whether each application holds INTERNET, as its WebViews said.
    private var internet: [Int: Bool] = [:]
    /// The guest's messages while a data store's route changes, in order.
    private var held: [WebViewMessage]?
    private var navigations = 0

    /// A request through the proxy that the application is asked about, by
    /// the number the guest answers it with.
    private final class ProxyLoad {
        let id: Int
        var head: CheckedContinuation<WebProxyAnswer?, Never>?
        let body: AsyncThrowingStream<Data, any Error>
        let sink: AsyncThrowingStream<Data, any Error>.Continuation

        init(id: Int, head: CheckedContinuation<WebProxyAnswer?, Never>,
             body: (AsyncThrowingStream<Data, any Error>, AsyncThrowingStream<Data, any Error>.Continuation)) {
            self.id = id
            self.head = head
            self.body = body.0
            sink = body.1
        }

        /// No answer, or no more of it.
        func end(failed: Bool) {
            if let head {
                self.head = nil
                head.resume(returning: nil)
            } else if failed {
                sink.finish(throwing: URLError(.networkConnectionLost))
            } else {
                sink.finish()
            }
        }
    }

    private var proxyLoads: [Int: ProxyLoad] = [:]
    /// How long a request through the proxy waits for the application
    /// before the network answers it.
    private static let proxyTimeout: Duration = .seconds(30)
    /// The application's word on an untrusted server certificate, by view, server and certificate: under way, or a
    /// refusal that holds until the load has ended (`trusts`).
    private var trustQuestions: [String: Task<Bool, Never>] = [:]

    /// The view of region `id`, if the guest made one.
    func view(for id: Int) -> UIView? {
        entries[id]?.container
    }

    /// Whether a finger that begins on the view of region `id` goes to the
    /// guest's touchscreen as well; nil for a region that is no web view's.
    func copiesTouch(region id: Int) -> Bool? {
        entries[id] != nil ? takesTouchCopies : nil
    }

    func handle(_ message: WebViewMessage) {
        if held != nil {
            held?.append(message)
            return
        }
        if proxyAnswered(message) { return }
        // Every message that names an application says whether it holds
        // INTERNET, which can change (an update); its data store follows
        // the latest once the message is handled.
        let application = message.application
        if let application { internet[application.app.uid] = application.internet }
        defer { if let application { route(application.app.uid) } }
        switch message {
        case let .create(id, app, _):
            create(id: id, app: app)
        case let .destroy(id):
            destroy(id)
        case let .load(id, url, headers, cache):
            guard let entry = entries[id] else { return }
            guard let target = URL(string: url) else {
                fail(entry, url: url, code: Self.errorBadURL, description: "Bad URL", started: false)
                return
            }
            var request = URLRequest(url: target)
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.cachePolicy = Self.cachePolicy(cache)
            // WebKit connects ahead of the navigation, whose policy decision notes where it goes.
            entry.pending = url
            entry.requested = true
            forgetRefusals(entry)
            entry.view.load(request)
        case let .post(id, url, body):
            guard let entry = entries[id] else { return }
            guard let target = URL(string: url) else {
                fail(entry, url: url, code: Self.errorBadURL, description: "Bad URL", started: false)
                return
            }
            var request = URLRequest(url: target)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            entry.requested = true
            forgetRefusals(entry)
            entry.view.load(request)
        case let .loadHTML(id, html, baseURL):
            guard let entry = entries[id] else { return }
            entry.requested = true
            forgetRefusals(entry)
            // As the response to a request for its base URL, the page joins the
            // history, as Android's loadDataWithBaseURL does; WebKit leaves a
            // loadHTMLString page out of it.
            let base = baseURL.flatMap { URL(string: $0) } ?? URL(string: "about:blank")!
            entry.view.loadSimulatedRequest(URLRequest(url: base), responseHTML: html)
        case let .navigate(id, action):
            guard let entry = entries[id] else { return }
            let view = entry.view
            if action != .stop { forgetRefusals(entry) }
            switch action {
            case .back: if backAllowed(entry) { view.goBack() }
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
        case let .settings(id, javaScript, userAgent, windows, popups, console):
            guard let entry = entries[id] else { return }
            entry.settings = (javaScript, userAgent, popups)
            applySettings(entry)
            entry.windows = windows
            if entry.console != console {
                entry.console = console
                installScripts(entry)
            }
        case let .decided(request, override):
            decisions.removeValue(forKey: request)?.resume(returning: override ? .cancel : .allow)
        case let .interfaces(id, interfaces):
            guard let entry = entries[id] else { return }
            entry.interfaces = interfaces
            installScripts(entry)
            // The page already shown gets them too.
            if !interfaces.isEmpty { entry.view.evaluateJavaScript(WebViewBridge.script(interfaces: interfaces)) }
        case let .addScript(id, script, rules, source):
            guard let entry = entries[id] else { return }
            entry.scripts.removeAll { $0.number == script }
            entry.scripts.append((number: script, source: source, rules: WebViewOriginRules(rules)))
            installScripts(entry)
        case let .removeScript(id, script):
            guard let entry = entries[id] else { return }
            entry.scripts.removeAll { $0.number == script }
            installScripts(entry)
        case let .addListener(id, name, rules):
            guard let entry = entries[id] else { return }
            entry.listeners.removeAll { $0.name == name }
            entry.listeners.append(.init(name: name, rules: WebViewOriginRules(rules), serial: nextRequest))
            nextRequest += 1
            installScripts(entry)
        case let .removeListener(id, name):
            guard let entry = entries[id] else { return }
            entry.listeners.removeAll { $0.name == name }
            installScripts(entry)
        case let .reply(id, reply, message):
            // Only to an object of a listener the application still has, in
            // its frame; a document that has gone since ignores it.
            guard let entry = entries[id], let target = entry.replies[reply],
                  entry.listeners.contains(where: { $0.name == target.post.name && $0.serial == target.post.serial })
            else { return }
            entry.view.evaluateJavaScript(WebViewInjection.reply(to: target.post, message: message), in: target.frame,
                                          in: .page) { _ in }
        case let .invoked(request, result):
            invocations.removeValue(forKey: request)?.resume(returning: result)
        case let .watchCookies(app, _):
            guard cookieWatchers[app] == nil else { return sendCookies(app) }
            let watcher = CookieWatcher(app, owner: self)
            cookieWatchers[app] = watcher
            store(app).httpCookieStore.add(watcher)
            sendCookies(app)
        case let .setCookie(app, url, value, number, _):
            let cookies = URL(string: url).map {
                HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: $0)
            } ?? []
            changeCookies(app, number: number) { store, done in
                for cookie in cookies {
                    done.enter()
                    store.setCookie(cookie) { done.leave() }
                }
            }
        case let .removeCookies(app, sessionOnly, number, _):
            changeCookies(app, number: number) { store, done in
                done.enter()
                store.getAllCookies { cookies in
                    for cookie in cookies where !sessionOnly || cookie.isSessionOnly {
                        done.enter()
                        store.delete(cookie) { done.leave() }
                    }
                    done.leave()
                }
            }
        case let .acceptCookies(app, accept, _):
            store(app).httpCookieStore.setCookiePolicy(accept ? .allow : .disallow) {}
        case let .response(request, status, mime, encoding, headers):
            guard let load = loads[request], !load.responded, let url = load.task.request.url else { return }
            var fields = headers.filter { $0.key.caseInsensitiveCompare("Content-Type") != .orderedSame }
            if !mime.isEmpty { fields["Content-Type"] = encoding.map { "\(mime); charset=\($0)" } ?? mime }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                 headerFields: fields) else { return }
            load.responded = true
            load.task.didReceive(response)
            // A document of the guest's schemes reaches the navigation delegate without its status.
            if status >= 400, load.mainFrame {
                send?(.httpError(id: load.id, url: url.absoluteString, mainFrame: true, status: status,
                                 reason: WebViewPage.reasonPhrase(status), mime: mime, headers: fields))
            }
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
        case let .postFrame(id, origin, ports, message):
            guard let view = entries[id]?.view else { return }
            view.callAsyncJavaScript(WebViewPage.postToFrame, arguments: ["message": message, "origin": origin,
                                                                          "ports": ports],
                                     in: nil, in: .defaultClient) { _ in }
        case let .postPort(id, port, ports, message):
            guard let view = entries[id]?.view else { return }
            view.callAsyncJavaScript(WebViewPage.postToPort, arguments: ["port": port, "message": message,
                                                                         "ports": ports],
                                     in: nil, in: .defaultClient) { _ in }
        case let .closePort(id, port):
            guard let view = entries[id]?.view else { return }
            view.callAsyncJavaScript(WebViewPage.closePort, arguments: ["port": port], in: nil,
                                     in: .defaultClient) { _ in }
        case let .scrollTo(id, x, y):
            guard let scrollView = entries[id]?.view.scrollView else { return }
            let size = scrollView.contentSize
            let bounds = scrollView.bounds.size
            let target = CGPoint(x: min(max(0, x), max(0, size.width - bounds.width)),
                                 y: min(max(0, y), max(0, size.height - bounds.height)))
            scrollView.setContentOffset(target, animated: false)
        case let .authAnswer(request, user, password):
            credentialAnswers.removeValue(forKey: request)?.resume(returning: user.map { ($0, password ?? "") })
        case let .sslAnswer(request, proceed):
            certificateAnswers.removeValue(forKey: request)?.resume(returning: proceed)
        case let .clearSSL(id):
            guard let uid = entries[id]?.uid else { return }
            allowedCertificates[uid] = nil
        case let .find(id, text):
            find(id, ["op": "find", "text": text, "forward": true])
        case let .findNext(id, forward):
            find(id, ["op": "next", "text": "", "forward": forward])
        case let .clearFind(id):
            find(id, ["op": "clear", "text": "", "forward": true])
        case let .print(id, request, width, height):
            let pdf = entries[id].flatMap { Self.pdf(of: $0.view, width: width, height: height) }
            send?(.printed(request: request, pdf: pdf))
        case let .adoptWindow(id, window):
            guard let entry = entries[id], let opened = windows.removeValue(forKey: window) else { return }
            adopt(entry, opened.view)
            // What the window asked for before it was shown goes to its WebView now.
            for task in windowTasks.removeValue(forKey: window) ?? [] { startLoad(entry, task) }
        case let .declineWindow(window):
            guard let opened = windows.removeValue(forKey: window) else { return }
            failWindowTasks(window)
            Self.discard(opened.view)
        case let .longPressAnswer(request, handled):
            pressAnswers.removeValue(forKey: request)?.resume(returning: handled)
        case .edges:
            // Every touch is copied; where the back gesture starts no longer matters.
            break
        case let .api(message):
            handleAPI(message)
        case let .intercept(id, requests, resources):
            guard let entry = entries[id] else { return }
            entry.requests = requests && proxyOffered
            entry.resources = resources && proxyOffered
            guard entry.requests else { return }
            intercepting.insert(entry.uid)
            route(entry.uid)
        case .state, .page, .result, .error, .decide, .invoke, .download, .cookies, .request, .cancel, .message,
             .portMessage, .console, .httpError, .scroll, .auth, .ssl, .certificate, .found, .printed, .window, .close,
             .longPress, .resource:
            break
        }
    }

    /// Runs the find script in the main frame and reports what it found;
    /// clearing reports nothing, as Android's WebView does.
    private func find(_ id: Int, _ arguments: [String: Any]) {
        guard let view = entries[id]?.view else { return }
        let reports = arguments["op"] as? String != "clear"
        view.callAsyncJavaScript(WebViewPage.find, arguments: arguments, in: nil, in: .defaultClient) { [weak self] result in
            guard reports else { return }
            let found = (try? result.get()) as? [Any]
            let active = (found?.first as? NSNumber)?.intValue ?? -1
            let count = (found?.last as? NSNumber)?.intValue ?? 0
            self?.send?(.found(id: id, active: max(0, active), count: count))
        }
    }

    /// The page as a PDF of pages `width` by `height` points, with half-inch
    /// margins, as the device prints it; nil for none.
    private static func pdf(of view: WKWebView, width: Double, height: Double) -> Data? {
        guard width > 72, height > 72 else { return nil }
        let paper = CGRect(x: 0, y: 0, width: width, height: height)
        let renderer = PageRenderer(paper: paper, margin: 36)
        renderer.addPrintFormatter(view.viewPrintFormatter(), startingAtPageAt: 0)
        let pages = renderer.numberOfPages
        guard pages > 0 else { return nil }
        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, paper, nil)
        renderer.prepare(forDrawingPages: NSRange(location: 0, length: pages))
        let bounds = UIGraphicsGetPDFContextBounds()
        for page in 0..<pages {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: page, in: bounds)
        }
        UIGraphicsEndPDFContext()
        return data as Data
    }

    /// Each document of the view gets the application's objects, its
    /// listeners' objects and its document start scripts, in that order. A
    /// user content controller removes only all of its scripts at once.
    private func installScripts(_ entry: Entry) {
        let controller = entry.view.configuration.userContentController
        controller.removeAllUserScripts()
        func add(_ source: String) {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false, in: .page))
        }
        // The device's own: what a touch began on, out of the page's sight.
        controller.addUserScript(WKUserScript(source: WebViewPage.touchScript, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .defaultClient))
        add(WebViewPage.fileScript(requests: entry.options.fileRequests ?? true))
        // The console first: the listeners' script may take window.webkit away.
        if entry.console != entry.consoleListening {
            if entry.console {
                controller.add(self, contentWorld: .page, name: WebViewPage.consoleHandler)
            } else {
                controller.removeScriptMessageHandler(forName: WebViewPage.consoleHandler, contentWorld: .page)
            }
            entry.consoleListening = entry.console
        }
        if entry.console { add(WebViewPage.consoleScript) }
        if !entry.interfaces.isEmpty { add(WebViewBridge.script(interfaces: entry.interfaces)) }
        let listening = !entry.listeners.isEmpty
        if listening != entry.listening {
            if listening {
                controller.add(self, contentWorld: .page, name: WebViewInjection.handler)
            } else {
                controller.removeScriptMessageHandler(forName: WebViewInjection.handler, contentWorld: .page)
            }
            entry.listening = listening
        }
        if listening { add(WebViewInjection.listenerScript(entry.listeners)) }
        for script in entry.scripts { add(WebViewInjection.documentStartScript(script.source, rules: script.rules)) }
        if let size = entry.options.fontSize, size != WebViewPage.defaultFontSize {
            controller.addUserScript(WKUserScript(source: WebViewPage.fontSizeScript(size), injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false, in: .defaultClient))
        }
        if entry.options.muted == true {
            controller.addUserScript(WKUserScript(source: "(async function (muted) {\n\(WebViewPageAPI.mute)\n})(true);",
                                                  injectionTime: .atDocumentEnd, forMainFrameOnly: false,
                                                  in: .defaultClient))
        }
    }

    /// The number the application replies to the object that posted `post` with: one per object.
    private func replyNumber(_ entry: Entry, _ post: WebViewInjection.Post, frame: WKFrameInfo) -> Int {
        let key = Reply.key(post)
        if let number = entry.replyNumbers[key] {
            entry.replyOrder.removeAll { $0 == number }
            entry.replyOrder.append(number)
            return number
        }
        let number = nextRequest
        nextRequest += 1
        var named = post
        named.message = ""
        entry.replies[number] = Reply(frame: frame, post: named)
        entry.replyNumbers[key] = number
        entry.replyOrder.append(number)
        if entry.replyOrder.count > Self.replyLimit, let oldest = entry.replyOrder.first,
           let gone = entry.replies.removeValue(forKey: oldest) {
            entry.replyOrder.removeFirst()
            entry.replyNumbers.removeValue(forKey: gone.key)
        }
        return number
    }

    /// Routes the data stores of `uid` anew when what decides their route
    /// changed; the guest's next messages wait until their loads follow it.
    private func route(_ uid: Int) {
        let intercepts = intercepting.contains(uid)
        let internet = internet[uid] ?? true
        let changed = stores.filter {
            $0.key.uid == uid && proxy.changes($0.key, intercepts: intercepts, internet: internet)
        }
        guard !changed.isEmpty else { return }
        held = held ?? []
        Task {
            for (app, store) in changed {
                await proxy.route(store, app: app, intercepts: intercepts, internet: internet)
            }
            let waiting = held ?? []
            held = nil
            for message in waiting { handle(message) }
        }
    }

    /// The data store of an application: the same for every one of its
    /// WebViews and every run, for as long as it keeps its data.
    private func store(_ app: WebViewApplication) -> WKWebsiteDataStore {
        if let store = stores[app] { return store }
        let made: WKWebsiteDataStore
        if let name = app.store, let guestFolder {
            made = WKWebsiteDataStore(forIdentifier: WebViewStores.identifier(name: name, guest: guestFolder))
        } else {
            made = .nonPersistent()
        }
        // The first of the run, or an application that began anew: what it left behind goes.
        let begins = stores.isEmpty || stores.keys.contains { $0.uid == app.uid }
        stores[app] = made
        if begins { removeUnusedStores() }
        return made
    }

    private var removing: Task<Void, Never>?

    /// Deletes the data stores that no guest's data names any more: those of applications that were removed
    /// or whose data was cleared, and of guests that were erased or deleted. A store a view shows stays.
    func removeUnusedStores() {
        let before = removing
        removing = Task {
            await before?.value
            // Asked for its stores before anything of WebKit was made, as after an erase without a page
            // open, WebKit crashes: its main run loop is not there yet.
            _ = WKWebsiteDataStore.nonPersistent()
            // The stores first: one made after this is not among them, and what names one of them was there.
            let kept = await WKWebsiteDataStore.allDataStoreIdentifiers
            let named = await Task.detached(priority: .utility) { () -> Set<UUID>? in
                guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
                else { return nil }
                return try? WebViewStores.identifiers(guests: WebViewStores.guests(library: library))
            }.value
            guard let named else { return }
            for identifier in kept where !named.contains(identifier) {
                if let app = stores.first(where: { $0.value.identifier == identifier })?.key {
                    guard !entries.values.contains(where: { $0.app == app }) else { continue }
                    forget(app)
                }
                try? await WKWebsiteDataStore.remove(forIdentifier: identifier)
            }
        }
    }

    /// Lets go of an application's data store.
    private func forget(_ app: WebViewApplication) {
        guard let store = stores.removeValue(forKey: app) else { return }
        if let watcher = cookieWatchers.removeValue(forKey: app) { store.httpCookieStore.remove(watcher) }
        cookieChanges[app] = nil
        cookiesApplied[app] = nil
        thirdPartyCookies.remove(app)
        proxy.forget(app)
    }

    /// The applications whose pages take the cookies of other sites within them.
    private var thirdPartyCookies: Set<WebViewApplication> = []

    /// WebKit blocks third-party cookies in every data store, and lets the person allow them only for all of
    /// iDroid, in Settings, which ends it. An application of Android allows them for a view of its own, so its
    /// store does while a view asks for them. That takes a method WebKit does not publish: a build for a
    /// marketplace leaves it to the switch in Settings, and a WebKit without the method keeps blocking them.
    private func applyThirdPartyCookies(_ app: WebViewApplication) {
        #if !ALTSTORE
        let asked = entries.values.contains { $0.app == app && $0.options.thirdPartyCookies == true }
        guard asked != thirdPartyCookies.contains(app) else { return }
        let store = store(app)
        let selector = NSSelectorFromString("_setResourceLoadStatisticsEnabled:")
        guard store.responds(to: selector), let method = store.method(for: selector) else { return }
        typealias Setter = @convention(c) (NSObject, Selector, Bool) -> Void
        unsafeBitCast(method, to: Setter.self)(store, selector, !asked)
        if asked { thirdPartyCookies.insert(app) } else { thirdPartyCookies.remove(app) }
        #endif
    }

    private var cookiesQueued: Set<WebViewApplication> = []
    /// The last change of each application's own under way, and the number of the last one its cookies hold.
    private var cookieChanges: [WebViewApplication: Task<Void, Never>] = [:]
    private var cookiesApplied: [WebViewApplication: Int] = [:]

    /// Sends the guest an application's cookies as they are, with the changes they hold by the time they
    /// are asked for.
    private func readCookies(_ app: WebViewApplication, then: @escaping () -> Void = {}) {
        let applied = cookiesApplied[app] ?? 0
        store(app).httpCookieStore.getAllCookies { [weak self] cookies in
            self?.send?(.cookies(app: app, cookies: cookies.map(Self.cookie), applied: applied))
            then()
        }
    }

    /// An application's cookies go to the guest once per turn of the main loop.
    fileprivate func sendCookies(_ app: WebViewApplication) {
        guard cookiesQueued.insert(app).inserted else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cookiesQueued.remove(app)
            self.readCookies(app)
        }
    }

    /// The application's own changes of its cookies happen in their order, and the copy the guest gets
    /// after each says that it holds it.
    private func changeCookies(_ app: WebViewApplication, number: Int,
                               _ change: @escaping (WKHTTPCookieStore, DispatchGroup) -> Void) {
        let before = cookieChanges[app]
        let store = store(app).httpCookieStore
        cookieChanges[app] = Task { @MainActor [weak self] in
            await before?.value
            let done = DispatchGroup()
            change(store, done)
            await withCheckedContinuation { continuation in done.notify(queue: .main) { continuation.resume() } }
            self?.cookiesApplied[app] = max(number, self?.cookiesApplied[app] ?? 0)
            let cookies = await store.allCookies()
            guard let self else { return }
            self.send?(.cookies(app: app, cookies: cookies.map(Self.cookie), applied: self.cookiesApplied[app] ?? 0))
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
        for (_, waiting) in credentialAnswers { waiting.resume(returning: nil) }
        credentialAnswers.removeAll()
        for (_, waiting) in certificateAnswers { waiting.resume(returning: false) }
        certificateAnswers.removeAll()
        trustQuestions.removeAll()
        for (_, waiting) in pressAnswers { waiting.resume(returning: false) }
        pressAnswers.removeAll()
        for (_, opened) in windows { Self.discard(opened.view) }
        windows.removeAll()
        for (app, watcher) in cookieWatchers { stores[app]?.httpCookieStore.remove(watcher) }
        cookieWatchers.removeAll()
        cookieChanges.removeAll()
        cookiesApplied.removeAll()
        thirdPartyCookies.removeAll()
        abandonQuestions(owner: nil)
        timersPaused.removeAll()
        for window in Array(windowTasks.keys) { failWindowTasks(window) }
        held = nil
        intercepting.removeAll()
        internet.removeAll()
        for (_, load) in proxyLoads { load.end(failed: true) }
        proxyLoads.removeAll()
        proxy.stop()
    }

    private func create(id: Int, app: WebViewApplication) {
        destroy(id)
        let entry = Entry(id: id, app: app, view: makeView(configuration(app, autoplay: false)))
        entries[id] = entry
        attach(entry)
    }

    /// The configuration of an application's view: its data store, the
    /// guest's schemes, inline media, element fullscreen, and playback
    /// without a gesture where the application allows it.
    private func configuration(_ app: WebViewApplication, autoplay: Bool) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store(app)
        configuration.allowsInlineMediaPlayback = true
        configuration.preferences.isElementFullscreenEnabled = true
        if autoplay { configuration.mediaTypesRequiringUserActionForPlayback = [] }
        for scheme in WebViewMessage.guestSchemes { configuration.setURLSchemeHandler(self, forURLScheme: scheme) }
        return configuration
    }

    /// A web view as the device shows a page of the guest's.
    private func makeView(_ configuration: WKWebViewConfiguration) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: configuration)
        // The region is a part of the guest's screen, not the device's: the
        // page takes no insets from the device's safe area.
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.navigationDelegate = self
        view.uiDelegate = self
        // The channels' ends post from the isolated world.
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: WebViewPage.portHandler)
        return view
    }

    /// Puts the entry's web view in its region and follows what the page does.
    private func attach(_ entry: Entry) {
        let id = entry.id
        let view = entry.view
        view.frame = entry.container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        entry.container.addSubview(view)
        // WebKit changes these on the main thread.
        let changed: () -> Void = { [weak self] in MainActor.assumeIsolated { self?.queueState(id) } }
        let scrolled: () -> Void = { [weak self] in MainActor.assumeIsolated { self?.queueScroll(id) } }
        let moved: () -> Void = { [weak self] in MainActor.assumeIsolated { self?.urlChanged(id) } }
        let zoomed: () -> Void = { [weak self] in MainActor.assumeIsolated { self?.queueZoom(id) } }
        let fullscreen: () -> Void = { [weak self] in MainActor.assumeIsolated { self?.fullscreenChanged(id) } }
        entry.observations = [
            view.observe(\.url) { _, _ in moved() },
            view.scrollView.observe(\.zoomScale) { _, _ in zoomed() },
            view.scrollView.observe(\.contentSize) { _, _ in zoomed() },
            view.observe(\.fullscreenState) { _, _ in fullscreen() },
            view.observe(\.url) { _, _ in changed() },
            view.observe(\.title) { _, _ in changed() },
            view.observe(\.estimatedProgress) { _, _ in changed() },
            view.observe(\.canGoBack) { _, _ in changed() },
            view.observe(\.canGoForward) { _, _ in changed() },
            view.observe(\.isLoading) { _, _ in changed() },
            view.observe(\.isLoading) { _, _ in moved() },
            view.scrollView.observe(\.contentOffset) { _, _ in scrolled() },
            view.scrollView.observe(\.contentSize) { _, _ in scrolled() },
            view.scrollView.observe(\.bounds) { _, _ in scrolled() },
        ]
        installScripts(entry)
        applyOptions(entry)
        if entry.paused || timersPaused.contains(entry.uid) { suspend(entry) }
    }

    /// Takes the entry's web view out of its region.
    private func detach(_ entry: Entry) {
        // WebKit stops the view's loads; none is answered after.
        loads = loads.filter { $0.value.id != entry.id }
        // WebKit wants every question of the view answered before it goes.
        abandonQuestions(owner: entry.id)
        entry.observations.forEach { $0.invalidate() }
        entry.observations = []
        Self.discard(entry.view)
        entry.listening = false
        entry.consoleListening = false
        entry.sentScroll = []
        entry.sentCertificate = nil
        entry.sentZoom = []
        entry.fullscreen = false
        entry.provisional = false
        entry.historyFloor = nil
    }

    private static func discard(_ view: WKWebView) {
        view.configuration.userContentController.removeAllScriptMessageHandlers()
        view.stopLoading()
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
    }

    private func destroy(_ id: Int) {
        for (number, load) in proxyLoads where load.id == id {
            proxyLoads[number] = nil
            load.end(failed: true)
        }
        guard let entry = entries.removeValue(forKey: id) else { return }
        forgetRefusals(entry)
        detach(entry)
        entry.container.removeFromSuperview()
        for (_, uploads) in entry.uploads { uploads.remove() }
        applyThirdPartyCookies(entry.app)
    }

    /// A window the page opened takes the place of the entry's web view.
    private func adopt(_ entry: Entry, _ view: WKWebView) {
        detach(entry)
        entry.view = view
        attach(entry)
        sendState(entry)
        let url = view.url?.absoluteString ?? ""
        guard !url.isEmpty else { return }
        send?(.page(id: entry.id, finished: false, url: url))
        if !view.isLoading { send?(.page(id: entry.id, finished: true, url: url)) }
    }

    /// Where the page is scrolled goes to the guest at most every frame of 30 a second, when it changed.
    private func queueScroll(_ id: Int) {
        guard let entry = entries[id], !entry.scrollQueued else { return }
        entry.scrollQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(33)) { [weak self] in
            guard let self, let entry = self.entries[id] else { return }
            entry.scrollQueued = false
            let scrollView = entry.view.scrollView
            let report = [scrollView.contentOffset.x, scrollView.contentOffset.y, scrollView.contentSize.width,
                          scrollView.contentSize.height, scrollView.bounds.width, scrollView.bounds.height,
                          scrollView.zoomScale].map(Double.init)
            guard report != entry.sentScroll, report[4] > 0, report[5] > 0 else { return }
            entry.sentScroll = report
            self.send?(.scroll(id: id, x: report[0], y: report[1], contentWidth: report[2], contentHeight: report[3],
                               width: report[4], height: report[5], zoom: report[6]))
        }
    }

    /// The main frame's certificate, when it changed.
    private func sendCertificate(_ entry: Entry) {
        var certificate = Data()
        if let trust = entry.view.serverTrust, proxy.carries(trust) {
            // The proxy's own leaf: the server's certificate as the proxy met it.
            certificate = proxy.certificate(for: entry.view.url?.absoluteString ?? "") ?? Data()
        } else if let trust = entry.view.serverTrust,
           let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
            certificate = SecCertificateCopyData(leaf) as Data
        }
        guard certificate != entry.sentCertificate else { return }
        entry.sentCertificate = certificate
        send?(.certificate(id: entry.id, certificate: certificate))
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
        let pages = view.backForwardList
        let item: (WKBackForwardListItem) -> WebHistoryEntry = {
            WebHistoryEntry(url: $0.url.absoluteString, title: $0.title ?? "")
        }
        let floor = Self.floorIndex(entry, pages)
        let history = WebHistoryEntry.list(back: pages.backList.map(item), current: pages.currentItem.map(item),
                                           forward: pages.forwardList.map(item), floor: floor)
        let state = WebViewState(
            id: entry.id, url: view.url?.absoluteString ?? "", title: shown.isEmpty ? title ?? "" : shown,
            progress: Int((view.estimatedProgress * 100).rounded()),
            canGoBack: view.canGoBack && (floor ?? 0) < pages.backList.count,
            canGoForward: view.canGoForward, loading: view.isLoading, history: history.entries,
            index: history.index)
        guard state != entry.sentState else { return }
        entry.sentState = state
        send?(.state(state))
    }

    private func entry(of view: WKWebView) -> Entry? {
        entries.values.first { $0.view === view }
    }

    private func request() -> Int {
        defer { nextRequest += 1 }
        return nextRequest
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

    /// Android's cache mode (`WebSettings.LOAD_*`): an application reads offline with the ones that take a
    /// page from the cache however old it is.
    static func cachePolicy(_ mode: Int) -> URLRequest.CachePolicy {
        switch mode {
        case 1: .returnCacheDataElseLoad
        case 2: .reloadIgnoringLocalCacheData
        case 3: .returnCacheDataDontLoad
        default: .useProtocolCachePolicy
        }
    }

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

    /// Reports a failed load as Chromium's WebView does, where the error is a page of its own: the page
    /// starts, onReceivedError says why, and the page finishes. Applications take their progress away in
    /// onPageFinished, of a load that failed too.
    private func failed(_ view: WKWebView, _ error: Error, started: Bool) {
        let error = error as NSError
        // A load another one replaced, or one the application took over, did not fail.
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled {
            // One of a server whose certificate it refused ends as Chromium's does: the page finishes.
            guard let entry = entry(of: view), let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
                  let host = url.host(), entry.refusedServer == "\(host.lowercased()):\(url.port ?? 443)" else { return }
            entry.refusedServer = nil
            forgetRefusals(entry)
            return sendFinished(entry, url: url.absoluteString)
        }
        if error.domain == "WebKitErrorDomain", error.code == 102 { return }
        guard let entry = entry(of: view) else { return }
        let url = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? view.url?.absoluteString ?? ""
        // Through the proxy, a server the network could not reach is a closed connection; the proxy knows why.
        if error.domain == NSURLErrorDomain, proxy.serves(entry.app), let code = proxy.failure(for: url) {
            let upstream = URLError(code) as NSError
            fail(entry, url: url, code: Self.androidError(upstream), description: upstream.localizedDescription,
                 started: started)
            return
        }
        fail(entry, url: url, code: Self.androidError(error), description: error.localizedDescription, started: started)
    }

    private func fail(_ entry: Entry, url: String, code: Int, description: String, started: Bool) {
        if !started { send?(.page(id: entry.id, finished: false, url: url)) }
        send?(.error(id: entry.id, url: url, code: code, description: description))
        forgetRefusals(entry)
        sendFinished(entry, url: url)
    }
}

extension GuestWebViews: WKNavigationDelegate {
    /// WebKit's allow that does not first offer the link to an app of the
    /// device's (`_WKNavigationActionPolicyAllowWithoutTryingAppLink`, the
    /// value after `.download`). With a plain allow, a tapped universal link
    /// opens the device's app for its site; as in an Android WebView, a link
    /// here opens in the page, or in an Android app where the Android
    /// application takes it.
    static let allowInPage = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async
        -> WKNavigationActionPolicy {
        // A link the page marks for download (the download attribute) goes
        // to the application's DownloadListener, as in Android's WebView.
        if navigationAction.shouldPerformDownload, let entry = entry(of: webView), let send,
           let url = navigationAction.request.url {
            send(.download(id: entry.id, url: url.absoluteString, mime: "", length: -1, disposition: "attachment"))
            return .cancel
        }
        if navigationAction.targetFrame?.isMainFrame ?? false, let entry = entry(of: webView) {
            entry.navigationType = navigationAction.navigationType
        }
        noteNavigation(webView, navigationAction)
        let decided = await policy(webView, navigationAction)
        return decided == .allow ? Self.allowInPage : decided
    }

    private func policy(_ webView: WKWebView, _ navigationAction: WKNavigationAction) async
        -> WKNavigationActionPolicy {
        guard let entry = entry(of: webView) else {
            // A window the page opened loads while the application decides whether to show it.
            return windows.values.contains { $0.view === webView } ? .allow : .cancel
        }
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
                     redirect: Self.redirect(navigationAction, of: entry)))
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
        guard let entry = entry(of: webView), let send else { return .allow }
        let response = navigationResponse.response
        // WebKit shows a frame's document whatever its status; Android reports an error status too.
        if let http = response as? HTTPURLResponse, http.statusCode >= 400, let url = http.url {
            var headers: [String: String] = [:]
            for (name, value) in http.allHeaderFields { headers["\(name)"] = "\(value)" }
            send(.httpError(id: entry.id, url: url.absoluteString, mainFrame: navigationResponse.isForMainFrame,
                            status: http.statusCode, reason: WebViewPage.reasonPhrase(http.statusCode),
                            mime: WebViewPage.mediaType(http), headers: headers))
        }
        let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let attachment = disposition?.lowercased().hasPrefix("attachment") ?? false
        guard attachment || !navigationResponse.canShowMIMEType else { return .allow }
        send(.download(id: entry.id, url: response.url?.absoluteString ?? "", mime: WebViewPage.mediaType(response),
                       length: Int(response.expectedContentLength), disposition: disposition))
        return .cancel
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let entry = entry(of: webView) else { return }
        entry.provisional = true
        entry.provisionalNavigation = navigation
        sendState(entry)
    }

    /// Whether the action is a server redirect of the navigation under way:
    /// WebKit names an action's navigation from iOS 27 on; before, none is.
    private static func redirect(_ action: WKNavigationAction, of entry: Entry) -> Bool {
        guard #available(iOS 27.0, *), let navigation = action.mainFrameNavigation,
              let provisional = entry.provisionalNavigation else { return false }
        return navigation === provisional
    }

    /// Android's onPageStarted comes when the new document commits, as in
    /// Chromium's WebView: applications inject scripts from it with
    /// evaluateJavascript, which must reach the new document, not the old.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let entry = entry(of: webView) else { return }
        let url = webView.url?.absoluteString ?? ""
        entry.provisional = false
        entry.provisionalNavigation = nil
        entry.committedURL = url
        entry.pending = nil
        sendState(entry)
        sendCertificate(entry)
        send?(.page(id: entry.id, finished: false, url: url))
        applyPinch(entry)
        guard apiOffered, let send else { return }
        send(.api(.visited(id: entry.id, url: url, reload: entry.navigationType == .reload)))
        entry.navigationType = nil
        reportShown(entry)
    }

    /// WebKit sets the view's title a moment after a load finishes, and
    /// Android's onPageFinished comes after the page's title: the document's
    /// title goes first.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let entry = entry(of: webView) else { return }
        forgetRefusals(entry)
        let url = webView.url?.absoluteString ?? ""
        webView.evaluateJavaScript("document.title") { [weak self] result, _ in
            guard let self, let entry = self.entry(of: webView) else { return }
            self.sendFinished(entry, title: result as? String, url: url) { [weak self] entry in
                guard let self else { return }
                self.applyPinch(entry)
                if entry.initialZoom > 0 { self.zoom(entry, to: entry.initialZoom) }
                guard self.apiOffered else { return }
                self.queueZoom(entry.id)
                self.reportIcons(entry)
            }
        }
    }

    /// The application's onPageFinished, after the page's state and the cookies it has by then: sign-in
    /// flows read their cookie in it, and CookieManager answers from the copy the guest has.
    private func sendFinished(_ entry: Entry, title: String? = nil, url: String,
                              then: @escaping (Entry) -> Void = { _ in }) {
        let id = entry.id
        let app = entry.app
        let tell: () -> Void = { [weak self] in
            guard let self, let entry = self.entries[id] else { return }
            self.sendState(entry, title: title)
            self.send?(.page(id: id, finished: true, url: url))
            then(entry)
        }
        guard cookieWatchers[app] != nil else { return tell() }
        readCookies(app, then: tell)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        entry(of: webView)?.provisional = false
        failed(webView, error, started: false)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(webView, error, started: true)
    }

    /// The page's process ended. An application of a guest that names
    /// `webview.api` hears it (`onRenderProcessGone`) and says whether the
    /// page loads again; otherwise, or without its word in time, it does.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard apiOffered, let entry = entry(of: webView), let send else {
            webView.reload()
            return
        }
        let id = entry.id
        let number = goneAnswers.ask(id) { [weak self, weak webView] reload in
            guard reload ?? true, let webView, self?.entry(of: webView) != nil else { return }
            webView.reload()
        }
        send(.api(.gone(id: id, request: number)))
        Task { [weak self] in
            try? await Task.sleep(for: Self.goneTimeout)
            self?.goneAnswers.abandon(number)
        }
    }

    /// Going back or forward, the page's own way too, stays within the list
    /// the application has since `clearHistory`.
    func webView(_ webView: WKWebView, shouldGoTo backForwardListItem: WKBackForwardListItem,
                 willUseInstantBack: Bool) async -> Bool {
        guard let entry = entry(of: webView) else { return true }
        return Self.allowed(entry, backForwardListItem)
    }

    /// A server's request for credentials goes to the application, as does a
    /// certificate the device does not trust (`onReceivedHttpAuthRequest`,
    /// `onReceivedSslError`); one it let through stays allowed until it clears them.
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        // The proxy's own credential is in the data store; the application never answers for it.
        if space.isProxy() { return (.cancelAuthenticationChallenge, nil) }
        // The proxy's leaf, of this run's key, for a view whose data store loads through it.
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
           let app = app(of: webView), proxy.serves(app), proxy.carries(trust) {
            return (.useCredential, URLCredential(trust: trust))
        }
        guard let entry = entry(of: webView), let send else { return (.performDefaultHandling, nil) }
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust else { return (.performDefaultHandling, nil) }
            var failure: CFError?
            if SecTrustEvaluateWithError(trust, &failure) { return (.performDefaultHandling, nil) }
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
                return (.cancelAuthenticationChallenge, nil)
            }
            let der = SecCertificateCopyData(leaf) as Data
            let digest = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
            let key = "\(space.host):\(space.port)|\(digest)"
            let port = space.port == 443 || space.port == 0 ? "" : ":\(space.port)"
            // A challenge names the server alone: where the main frame is going there, that is what the load is for.
            let going = entry.pending.flatMap { URL(string: $0) }
            let server = "https://\(space.host)\(port)/"
            let url = going?.host()?.lowercased() == space.host.lowercased() && going?.scheme == "https"
                && going?.port ?? 443 == (space.port == 0 ? 443 : space.port) ? entry.pending ?? server : server
            guard await trusts(entry, key: key, url: url,
                               error: failure.map { CFErrorGetCode($0) } ?? 0, certificate: der) else {
                entry.refusedServer = "\(space.host.lowercased()):\(space.port == 0 ? 443 : space.port)"
                return (.cancelAuthenticationChallenge, nil)
            }
            return (.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM,
             NSURLAuthenticationMethodNegotiate:
            let number = request()
            send(.auth(id: entry.id, request: number, host: space.host, realm: space.realm ?? "",
                       first: challenge.previousFailureCount == 0))
            Task { [weak self] in
                try? await Task.sleep(for: Self.questionTimeout)
                self?.credentialAnswers.removeValue(forKey: number)?.resume(returning: nil)
            }
            guard let (user, password) = await withCheckedContinuation({ credentialAnswers[number] = $0 }) else {
                // Without credentials the page shows what the server sent with its refusal. The default
                // handling would try the ones of before again, for as long as the server refuses them.
                return (.rejectProtectionSpace, nil)
            }
            return (.useCredential, URLCredential(user: user, password: password, persistence: .forSession))
        default:
            return (.performDefaultHandling, nil)
        }
    }
}

extension GuestWebViews: WKUIDelegate {
    /// A window the page opens: as in an Android WebView, it opens in the
    /// same view unless the application supports several windows; then the
    /// device makes a view for it at once, as WebKit wants, and the
    /// application shows it in a WebView of its own (`onCreateWindow`), or not.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let entry = entry(of: webView), entry.windows, let send else {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }
        // The window's own scripts, which its WebView gives it.
        configuration.userContentController = WKUserContentController()
        let view = makeView(configuration)
        let number = request()
        windows[number] = (view, entry.id)
        // WebKit lets a script open a window without a gesture only when the application allows it.
        let gesture = navigationAction.navigationType == .linkActivated
            || !webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically
        send(.window(id: entry.id, window: number, url: navigationAction.request.url?.absoluteString ?? "",
                     gesture: gesture, dialog: false))
        Task { [weak self] in
            try? await Task.sleep(for: Self.windowTimeout)
            guard let self, let opened = self.windows.removeValue(forKey: number) else { return }
            self.failWindowTasks(number)
            Self.discard(opened.view)
        }
        return view
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let entry = entry(of: webView) else { return }
        send?(.close(id: entry.id))
    }

    /// A long press on a link or an image goes to the application first, as
    /// a long click with its hit test; the device's own menu shows only when
    /// the application did not take it.
    func webView(
        _ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
        completionHandler: @escaping (UIContextMenuConfiguration?) -> Void
    ) {
        guard let entry = entry(of: webView), let send else { return completionHandler(nil) }
        webView.callAsyncJavaScript(WebViewPage.touched, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self else { return completionHandler(nil) }
            let hit = WebViewPage.hitTest(try? result.get(), link: elementInfo.linkURL)
            let number = self.request()
            send(.longPress(id: entry.id, request: number, type: hit.type, extra: hit.extra, href: hit.href,
                            src: hit.src, title: hit.title))
            Task { [weak self] in
                try? await Task.sleep(for: Self.pressTimeout)
                self?.pressAnswers.removeValue(forKey: number)?.resume(returning: false)
            }
            Task { @MainActor [weak self] in
                guard let self else { return completionHandler(nil) }
                let handled = await withCheckedContinuation { self.pressAnswers[number] = $0 }
                completionHandler(handled ? Self.noMenu : nil)
            }
        }
    }

    /// A menu with nothing in it, which shows nothing.
    private static var noMenu: UIContextMenuConfiguration {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in UIMenu(children: []) }
    }

    func webView(
        _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        if let answer = await askApplication(webView, .alert, message, "", frame), answer.handled { return }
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
        if let answer = await askApplication(webView, .confirm, message, "", frame), answer.handled {
            return answer.confirmed
        }
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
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
        if let answer = await askApplication(webView, .prompt, prompt, defaultText ?? "", frame), answer.handled {
            return answer.confirmed ? answer.text ?? "" : nil
        }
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

    /// A page's request for the camera or the microphone: refused at once
    /// where the person keeps that device from Android, else the
    /// application's decision, else the device's own question.
    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        let devices: [GuestDevice] = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        default: [.camera, .microphone]
        }
        if devices.contains(where: { deviceChoice($0) == .off }) { return .deny }
        let resources = devices.map { $0 == .camera ? "video" : "audio" }
        let serialized = Self.serialized(origin)
        return Self.permission(await askDevice(webView, media: true) { id, number in
            .permission(id: id, request: number, origin: serialized, resources: resources)
        })
    }

    /// A page's request for the position, as for the camera.
    @available(iOS 27.0, *)
    func webView(
        _ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo
    ) async -> WKPermissionDecision {
        if deviceChoice(.location) == .off { return .deny }
        let serialized = Self.serialized(origin)
        return Self.permission(await askDevice(webView, media: false) { id, number in
            .geolocation(id: id, request: number, origin: serialized)
        })
    }

    /// Shows a page's dialog from the screen the web view is on.
    private func present(_ alert: UIAlertController, over view: WKWebView) -> Bool {
        guard var top = view.window?.rootViewController else { return false }
        while let next = top.presentedViewController { top = next }
        top.present(alert, animated: true)
        return true
    }
}

/// What a page posts on an object of one of the application's message
/// listeners goes to the application, from a frame whose own origin the
/// listener's rules allow, with the number that names the object.
@MainActor
extension GuestWebViews: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView = message.webView, let entry = entry(of: webView), let send else { return }
        switch message.name {
        case WebViewPage.consoleHandler:
            guard entry.console, let console = WebViewPage.consoleMessage(message.body) else { return }
            // A page that floods its console is cut off for the rest of the second.
            let second = Int64(Date().timeIntervalSince1970)
            if second != entry.consoleSecond {
                entry.consoleSecond = second
                entry.consoleSent = 0
            }
            entry.consoleSent += 1
            guard entry.consoleSent <= Self.consoleLimit else { return }
            send(.console(id: entry.id, level: console.level, source: console.source, line: console.line,
                          message: console.message))
            return
        case WebViewPage.portHandler:
            guard message.frameInfo.isMainFrame, let port = WebViewPage.portMessage(message.body) else { return }
            send(.portMessage(id: entry.id, port: port.port, message: port.message))
            return
        default:
            break
        }
        guard let post = WebViewInjection.post(message.body),
              let listener = entry.listeners.first(where: { $0.name == post.name }), listener.serial == post.serial
        else { return }
        let frame = message.frameInfo
        let security = frame.securityOrigin
        let origin = WebViewOrigin(protocol: security.protocol, host: security.host, port: security.port)
        guard listener.rules.allows(origin) else { return }
        send(.message(id: entry.id, name: post.name, origin: origin?.serialized ?? "null", mainFrame: frame.isMainFrame,
                      reply: replyNumber(entry, post, frame: frame), message: post.message))
    }
}

/// Tells the guest when an application's cookies change.
@MainActor
/// A page's request for a URL of a scheme the guest serves goes to the
/// application, which answers it as its own WebView would: from its assets,
/// its files, or its `shouldInterceptRequest`.
extension GuestWebViews: WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let entry = entry(of: webView) else {
            // A window the page opened asks before the application shows it.
            if let window = windows.first(where: { $0.value.view === webView })?.key {
                windowTasks[window, default: []].append(urlSchemeTask)
            } else {
                urlSchemeTask.didFailWithError(URLError(.cannotConnectToHost))
            }
            return
        }
        startLoad(entry, urlSchemeTask)
    }

    /// Asks the entry's application for what the page requested.
    private func startLoad(_ entry: Entry, _ urlSchemeTask: any WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard let send, let url = request.url else {
            urlSchemeTask.didFailWithError(URLError(.cannotConnectToHost))
            return
        }
        let number = nextRequest
        nextRequest += 1
        let mainFrame = request.mainDocumentURL == url
        loads[number] = Load(id: entry.id, task: urlSchemeTask, mainFrame: mainFrame)
        send(.request(id: entry.id, request: number, url: url.absoluteString, method: request.httpMethod ?? "GET",
                      headers: request.allHTTPHeaderFields ?? [:], mainFrame: mainFrame))
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        for (window, tasks) in windowTasks { windowTasks[window] = tasks.filter { $0 !== urlSchemeTask } }
        guard let number = loads.first(where: { $0.value.task === urlSchemeTask })?.key else { return }
        loads.removeValue(forKey: number)
        send?(.cancel(request: number))
    }
}

/// The newer API (`webview.api`): what the application says of its views,
/// its answers to the pages' questions, and what the device reports.
extension GuestWebViews {
    private func handleAPI(_ message: WebViewAPIMessage) {
        switch message {
        case let .options(id, options):
            guard let entry = entries[id] else { return }
            let before = entry.options
            entry.options = before.updated(with: options)
            applyThirdPartyCookies(entry.app)
            // Playback without a gesture is the configuration's: a view with no page yet is made again.
            if entry.options.autoplay ?? false != before.autoplay ?? false, entry.view.url == nil,
               !entry.view.isLoading {
                remake(entry)
            } else {
                if entry.options.muted ?? false != before.muted ?? false
                    || entry.options.fontSize != before.fontSize
                    || entry.options.fileRequests != before.fileRequests { installScripts(entry) }
                applyOptions(entry)
            }
        case let .pause(id, paused):
            guard let entry = entries[id] else { return }
            entry.paused = paused
            suspend(entry)
        case let .timers(id, paused):
            guard let uid = entries[id]?.uid else { return }
            if paused { timersPaused.insert(uid) } else { timersPaused.remove(uid) }
            for entry in entries.values where entry.uid == uid { suspend(entry) }
        case let .zoom(id, by, initial):
            guard let entry = entries[id] else { return }
            if let initial { entry.initialZoom = max(0, initial) }
            if let by { zoom(entry, to: Double(entry.view.scrollView.zoomScale) * by) }
        case let .fling(id, vx, vy):
            guard let scrollView = entries[id]?.view.scrollView else { return }
            let offset = scrollView.contentOffset
            let target = CGPoint(
                x: WebViewFling.target(offset: offset.x, velocity: vx, content: scrollView.contentSize.width,
                                       visible: scrollView.bounds.width),
                y: WebViewFling.target(offset: offset.y, velocity: vy, content: scrollView.contentSize.height,
                                       visible: scrollView.bounds.height))
            scrollView.setContentOffset(target, animated: true)
        case let .touch(id, action, x, y, time):
            guard let entry = entries[id] else { return }
            touch(entry, action, x: x, y: y, time: time)
        case let .clearCache(id, disk):
            guard let app = entries[id]?.app else { return }
            var types: Set<String> = [WKWebsiteDataTypeMemoryCache]
            if disk { types.insert(WKWebsiteDataTypeDiskCache) }
            store(app).removeData(ofTypes: types, modifiedSince: .distantPast) {}
        case let .clearHistory(id):
            guard let entry = entries[id] else { return }
            entry.historyFloor = entry.view.backForwardList.currentItem
            sendState(entry)
        case let .go(id, steps):
            guard let entry = entries[id], let item = entry.view.backForwardList.item(at: steps),
                  Self.allowed(entry, item) else { return }
            entry.view.go(to: item)
        case let .dialogAnswer(id, request, answer):
            dialogAnswers.answer(request, from: id, answer)
        case let .file(id, request, index, name, _, last, bytes):
            guard chosenFiles.owner(request) == id, let uploads = entries[id]?.uploads[request] else { return }
            do {
                try uploads.append(index: index, name: name, bytes: bytes, last: last)
            } catch {
                print("Andarium: a chosen file could not be kept: \(error.localizedDescription)")
            }
        case let .filesAnswer(id, request, handled, _):
            guard chosenFiles.owner(request) == id else { return }
            let files = entries[id]?.uploads[request]?.finish() ?? []
            chosenFiles.answer(request, from: id, handled && !files.isEmpty ? files : nil)
        case let .permissionAnswer(id, request, decision):
            mediaAnswers.answer(request, from: id, decision)
        case let .geolocationAnswer(id, request, decision):
            positionAnswers.answer(request, from: id, decision)
        case let .exitFullscreen(id):
            guard let view = entries[id]?.view, view.fullscreenState != .notInFullscreen else { return }
            view.closeAllMediaPresentations {}
        case let .goneAnswer(id, request, reload):
            goneAnswers.answer(request, from: id, reload)
        case let .storage(app, request, operation, origin, _):
            storage(app, request: request, operation: operation, origin: origin)
        case .storageReply, .visited, .visible, .icon, .touchIcon, .zoomed, .dialog, .files, .permission,
             .geolocation, .fullscreen, .gone:
            break
        }
    }

    /// JavaScript, the user agent and windows opened without a gesture, as the application set them.
    private func applySettings(_ entry: Entry) {
        guard let settings = entry.settings else { return }
        let view = entry.view
        view.configuration.defaultWebpagePreferences.allowsContentJavaScript = settings.javaScript
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = settings.popups
        view.customUserAgent = settings.userAgent
    }

    /// A touch a program of the guest made. Its long press goes to the application as the person's does
    /// (`longPress`); without the application, there is no menu to show it.
    private func touch(_ entry: Entry, _ action: WebViewTouch.Action, x: Double, y: Double, time: Double) {
        let view = entry.view
        if action == .down { view.evaluateJavaScript(WebViewTouch.captureScript) }
        let script = WebViewTouch.call(action, x: x * view.bounds.width / view.pageZoom,
                                       y: y * view.bounds.height / view.pageZoom, time: time)
        view.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            guard action == .press, let self, case let .success(touched) = result else { return }
            let hit = WebViewPage.hitTest(touched, link: nil)
            self.send?(.longPress(id: entry.id, request: self.request(), type: hit.type, extra: hit.extra,
                                  href: hit.href, src: hit.src, title: hit.title))
        }
    }

    /// Applies the entry's options to its view; each the application left unset keeps WebKit's own.
    private func applyOptions(_ entry: Entry) {
        let view = entry.view
        let options = entry.options
        applyPinch(entry)
        if let textZoom = options.textZoom { view.pageZoom = CGFloat(min(max(textZoom, 10), 500)) / 100 }
        if let background = options.background {
            let rgb = WebViewOptions.opaque(background)
            let color = UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
            view.isOpaque = true
            view.backgroundColor = color
            view.scrollView.backgroundColor = color
            view.underPageBackgroundColor = color
        }
        if let dark = options.dark { view.overrideUserInterfaceStyle = dark ? .dark : .light }
        if let size = options.minimumFontSize { view.configuration.preferences.minimumFontSize = CGFloat(size) }
        if let inspectable = options.inspectable { view.isInspectable = inspectable }
        if let muted = options.muted {
            // The documents already open; later ones take the user script (installScripts).
            view.callAsyncJavaScript(WebViewPageAPI.mute, arguments: ["muted": muted], in: nil, in: .defaultClient) { _ in }
        }
        // WebKit shows its own panel only to a UI delegate without the open panel method.
        let delegate: any WKUIDelegate = options.files == true ? filePanels : self
        if view.uiDelegate !== delegate { view.uiDelegate = delegate }
    }

    /// The person pinches the page only where the application allows zooming (both of Android's settings).
    private func applyPinch(_ entry: Entry) {
        guard let zoom = entry.options.zoom else { return }
        entry.view.scrollView.pinchGestureRecognizer?.isEnabled = zoom
    }

    /// A view made again with the configuration its options need, with all the application gave it.
    private func remake(_ entry: Entry) {
        detach(entry)
        entry.view = makeView(configuration(entry.app, autoplay: entry.options.autoplay == true))
        attach(entry)
        applySettings(entry)
    }

    /// Media plays only while the application neither paused the view nor its timers; capture mutes with it.
    private func suspend(_ entry: Entry) {
        let view = entry.view
        let suspended = entry.paused || timersPaused.contains(entry.uid)
        view.setAllMediaPlaybackSuspended(suspended) {}
        if suspended {
            let camera = view.cameraCaptureState == .active
            let microphone = view.microphoneCaptureState == .active
            guard camera || microphone else { return }
            entry.mutedCapture = true
            if camera { view.setCameraCaptureState(.muted) {} }
            if microphone { view.setMicrophoneCaptureState(.muted) {} }
        } else if entry.mutedCapture {
            entry.mutedCapture = false
            if view.cameraCaptureState == .muted { view.setCameraCaptureState(.active) {} }
            if view.microphoneCaptureState == .muted { view.setMicrophoneCaptureState(.active) {} }
        }
    }

    private func zoom(_ entry: Entry, to scale: Double) {
        let scrollView = entry.view.scrollView
        let target = WebViewZoom.scale(current: 1, by: scale, minimum: Double(scrollView.minimumZoomScale),
                                       maximum: Double(scrollView.maximumZoomScale))
        scrollView.setZoomScale(target, animated: false)
        queueZoom(entry.id)
    }

    /// The page's zoom and its limits go to the guest once per turn of the main loop, when they changed.
    private func queueZoom(_ id: Int) {
        guard apiOffered, let entry = entries[id], !entry.zoomQueued else { return }
        entry.zoomQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let entry = self.entries[id] else { return }
            entry.zoomQueued = false
            let scrollView = entry.view.scrollView
            let report = [scrollView.zoomScale, scrollView.minimumZoomScale, scrollView.maximumZoomScale].map(Double.init)
            guard report != entry.sentZoom, report[0] > 0 else { return }
            entry.sentZoom = report
            self.send?(.api(.zoomed(id: id, zoom: report[0], minimum: report[1], maximum: report[2])))
        }
    }

    /// The main frame's URL changed within its document (pushState, a fragment): as for a load, the
    /// application hears it, and for a fragment alone Android's onPageFinished too, as in Chromium's
    /// WebView: sign-in pages say with one that they are done (Google's with `#close`). A load's own
    /// change waits for its commit, and one the page makes while it loads for the end of the load.
    private func urlChanged(_ id: Int) {
        // A new navigation begins in the same turn of the main loop; the change is then its own.
        DispatchQueue.main.async { [weak self] in
            guard let self, let entry = self.entries[id], !entry.provisional, !entry.view.isLoading,
                  let old = entry.committedURL, let url = entry.view.url?.absoluteString, url != old
            else { return }
            entry.committedURL = url
            if self.apiOffered { self.send?(.api(.visited(id: id, url: url, reload: false))) }
            guard WebViewPage.onlyFragmentDiffers(old, url) else { return }
            self.sendFinished(entry, url: url)
        }
    }

    /// An element of the page entered fullscreen, which WebKit shows over everything, or the page left it.
    private func fullscreenChanged(_ id: Int) {
        guard apiOffered, let entry = entries[id], let send else { return }
        let shown: Bool
        switch entry.view.fullscreenState {
        case .enteringFullscreen, .inFullscreen: shown = true
        case .exitingFullscreen, .notInFullscreen: shown = false
        @unknown default: return
        }
        guard shown != entry.fullscreen else { return }
        entry.fullscreen = shown
        send(.api(.fullscreen(id: id, shown: shown)))
    }

    /// The new page shows: the application hears it once a frame drew (`onPageCommitVisible`).
    private func reportShown(_ entry: Entry) {
        let id = entry.id
        let view = entry.view
        view.callAsyncJavaScript(WebViewPageAPI.shown, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.entries[id]?.view === view, (try? result.get()) != nil else { return }
            self.send?(.api(.visible(id: id, url: view.url?.absoluteString ?? "")))
        }
    }

    /// The page's touch icon and its icon, which the device reads as the page does (the guest's schemes, and
    /// every icon of a page that loads through the proxy, which the application may serve) or from the web, as
    /// a PNG of at most 192 points a side.
    private func reportIcons(_ entry: Entry) {
        let id = entry.id
        let view = entry.view
        let proxied = proxy.serves(entry.app)
        let device = proxy.reachesDevice(entry.app)
        view.callAsyncJavaScript(WebViewPageAPI.icons, arguments: [:], in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.entries[id]?.view === view, let send = self.send else { return }
            let declared = WebViewPageAPI.declared(try? result.get())
            if let touch = declared.touch {
                send(.api(.touchIcon(id: id, url: touch.absoluteString, precomposed: declared.precomposed)))
            }
            guard let icon = declared.icon else { return }
            if let kept = self.entries[id]?.icon, kept.url == icon {
                send(.api(.icon(id: id, url: icon.absoluteString, png: kept.png)))
                return
            }
            Task { @MainActor [weak self] in
                guard let data = await Self.iconData(icon, in: view, proxied: proxied, device: device),
                      let png = Self.png(data),
                      let self, let entry = self.entries[id], entry.view === view else { return }
                entry.icon = (icon, png)
                self.send?(.api(.icon(id: id, url: icon.absoluteString, png: png)))
            }
        }
    }

    /// An icon's bytes: read by the page when its scheme is the guest's or the page loads through the proxy
    /// (an icon of another origin that the page may not read then comes from the web).
    private static func iconData(_ url: URL, in view: WKWebView, proxied: Bool, device: Bool) async -> Data? {
        let web = url.scheme == "http" || url.scheme == "https"
        if !web || proxied || !device {
            let fetched = try? await view.callAsyncJavaScript(WebViewPageAPI.fetchBase64,
                                                              arguments: ["url": url.absoluteString],
                                                              in: nil, contentWorld: .defaultClient)
            if let data = (fetched as? String).flatMap({ Data(base64Encoded: $0) }) { return data }
            // The device fetches only for an application that reaches the network as the device.
            guard web, device else { return nil }
        }
        let request = URLRequest(url: url, timeoutInterval: 10)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode ?? 200 < 400, data.count <= 1 << 20 else { return nil }
        return data
    }

    private static func png(_ data: Data) -> Data? {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { return nil }
        let side = max(image.size.width, image.size.height)
        let scale = side > 192 ? 192 / side : 1
        let size = CGSize(width: max(1, (image.size.width * scale).rounded()),
                          height: max(1, (image.size.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// The index in the back list of the floor `clearHistory` set: the back list's length when it is the
    /// current page; nil without one, or once it left the list.
    private static func floorIndex(_ entry: Entry, _ pages: WKBackForwardList) -> Int? {
        guard let floor = entry.historyFloor else { return nil }
        if floor === pages.currentItem { return pages.backList.count }
        return pages.backList.firstIndex { $0 === floor }
    }

    /// Whether the view may go to `item`: not to a page before the floor.
    private static func allowed(_ entry: Entry, _ item: WKBackForwardListItem) -> Bool {
        let pages = entry.view.backForwardList
        guard let floor = floorIndex(entry, pages), let index = pages.backList.firstIndex(where: { $0 === item })
        else { return true }
        return index >= floor
    }

    private func backAllowed(_ entry: Entry) -> Bool {
        guard let item = entry.view.backForwardList.backItem else { return false }
        return Self.allowed(entry, item)
    }

    /// The application's answer to a page's dialog; nil where it cannot answer (no `webview.api`, or the
    /// view went), which leaves the dialog to the device.
    private func askApplication(_ webView: WKWebView, _ kind: WebViewDialogKind, _ message: String,
                                    _ defaultText: String, _ frame: WKFrameInfo) async -> WebViewDialogAnswer? {
        guard apiOffered, let entry = entry(of: webView), let send else { return nil }
        let id = entry.id
        let url = frame.request.url?.absoluteString ?? webView.url?.absoluteString ?? ""
        return await withCheckedContinuation { (done: CheckedContinuation<WebViewDialogAnswer?, Never>) in
            let number = dialogAnswers.ask(id) { done.resume(returning: $0) }
            send(.api(.dialog(id: id, request: number, kind: kind, url: url, message: message,
                              defaultText: defaultText)))
        }
    }

    /// The application's decision on a page's request for a device (`media`: the camera or the
    /// microphone, else the position): prompt without `webview.api`; deny without an answer in time.
    private func askDevice(_ webView: WKWebView, media: Bool,
                               _ message: (Int, Int) -> WebViewAPIMessage) async -> WebViewDecision {
        guard apiOffered, let entry = entry(of: webView), let send else { return .prompt }
        let id = entry.id
        let questions = media ? mediaAnswers : positionAnswers
        return await withCheckedContinuation { (done: CheckedContinuation<WebViewDecision, Never>) in
            let number = questions.ask(id) { done.resume(returning: $0 ?? .deny) }
            send(.api(message(id, number)))
            Task { [weak self] in
                try? await Task.sleep(for: Self.deviceTimeout)
                guard let self else { return }
                (media ? self.mediaAnswers : self.positionAnswers).abandon(number)
            }
        }
    }

    private static func permission(_ decision: WebViewDecision) -> WKPermissionDecision {
        switch decision {
        case .grant: .grant
        case .deny: .deny
        case .prompt: .prompt
        }
    }

    /// An origin as the guest names it: scheme, host and a port other than the scheme's own.
    private static func serialized(_ origin: WKSecurityOrigin) -> String {
        let port = origin.port == 0 ? "" : ":\(origin.port)"
        return "\(origin.protocol)://\(origin.host)\(port)"
    }

    /// The files the application chooses for a page's file input (`onShowFileChooser`); nil for none.
    fileprivate func openPanel(_ webView: WKWebView, _ parameters: WKOpenPanelParameters,
                               _ frame: WKFrameInfo) async -> [URL]? {
        guard apiOffered, let entry = entry(of: webView), let send else { return nil }
        let id = entry.id
        let input = WebViewPageAPI.fileInput(try? await webView.callAsyncJavaScript(
            WebViewPageAPI.fileInput, arguments: [:], in: frame, contentWorld: .defaultClient))
        guard entries[id] === entry else { return nil }
        return await withCheckedContinuation { (done: CheckedContinuation<[URL]?, Never>) in
            let number = chosenFiles.ask(id) { done.resume(returning: $0) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("webview-files", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            entry.uploads[number] = WebViewUploads(folder: folder)
            send(.api(.files(id: id, request: number, multiple: parameters.allowsMultipleSelection,
                             directory: parameters.allowsDirectories, accept: input.accept, capture: input.capture)))
        }
    }

    /// The application's questions about view `owner` (nil: every view) go unanswered: WebKit's
    /// handlers each get their answer for a view that went.
    private func abandonQuestions(owner: Int?) {
        dialogAnswers.abandon(owner: owner)
        chosenFiles.abandon(owner: owner)
        mediaAnswers.abandon(owner: owner)
        positionAnswers.abandon(owner: owner)
        goneAnswers.abandon(owner: owner)
    }

    /// The requests of a window the application did not show fail.
    private func failWindowTasks(_ window: Int) {
        for task in windowTasks.removeValue(forKey: window) ?? [] { task.didFailWithError(URLError(.cancelled)) }
    }

    /// The data of the application's pages by site (`WebStorage`): WebKit keeps and removes it per site.
    private func storage(
        _ app: WebViewApplication, request: Int, operation: WebViewStorageOperation, origin: String?
    ) {
        let store = store(app)
        let types = Self.storageTypes
        let reply: ([String]) -> Void = { [weak self] origins in
            self?.send?(.api(.storageReply(request: request, origins: origins)))
        }
        store.fetchDataRecords(ofTypes: types) { records in
            switch operation {
            case .origins:
                reply(Set(records.map { WebViewStorageSites.origin(site: $0.displayName) }).sorted())
            case .delete:
                let matching = records.filter { record in
                    origin.map { WebViewStorageSites.matches(origin: $0, site: record.displayName) } ?? false
                }
                store.removeData(ofTypes: types, for: matching) { reply([]) }
            case .deleteAll:
                store.removeData(ofTypes: types, modifiedSince: .distantPast) { reply([]) }
            }
        }
    }

    /// What Android's WebStorage covers: the pages' storage, not their cookies or the HTTP cache.
    private static let storageTypes: Set<String> = [
        WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases,
        WKWebsiteDataTypeWebSQLDatabases, WKWebsiteDataTypeServiceWorkerRegistrations, WKWebsiteDataTypeFetchCache,
        WKWebsiteDataTypeFileSystem,
    ]
}

/// The UI delegate of a view whose application chooses the files of the
/// page's file inputs: GuestWebViews with the open panel. WebKit shows its
/// own panel only to a delegate without that method, so a view whose
/// application does not choose files keeps GuestWebViews itself.
private final class FilePanelDelegate: NSObject, WKUIDelegate {
    nonisolated(unsafe) weak var owner: GuestWebViews?

    init(owner: GuestWebViews) {
        self.owner = owner
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || owner?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        owner
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        await owner?.openPanel(webView, parameters, frame)
    }
}

/// The requests of pages that load through the proxy (`GuestWebProxy`):
/// the application whose client answers requests is asked about each, as
/// Android's WebView asks it (`shouldInterceptRequest`), and what it leaves
/// goes to the network.
extension GuestWebViews {
    /// The Linux user of a web view: an application's, or of the page that opened a window.
    private func app(of webView: WKWebView) -> WebViewApplication? {
        if let entry = entry(of: webView) { return entry.app }
        guard let opener = windows.values.first(where: { $0.view === webView })?.opener else { return nil }
        return entries[opener]?.app
    }

    /// Where a view's main frame is going, for the requests the proxy carries.
    private func noteNavigation(_ webView: WKWebView, _ action: WKNavigationAction) {
        guard action.targetFrame?.isMainFrame ?? true, let entry = entry(of: webView) else { return }
        navigations += 1
        entry.pending = action.request.url?.absoluteString
        entry.used = navigations
    }

    /// The view of Linux user `uid` that a request belongs to.
    private func route(_ request: WebProxyRequest) -> Entry? {
        let views = entries.values.filter { $0.uid == request.uid }.map {
            WebProxyRoute.View(id: $0.id, page: $0.view.url?.absoluteString, pending: $0.pending, used: $0.used)
        }
        return WebProxyRoute.view(url: request.url, document: request.document, referrer: request.referrer,
                                  among: views).flatMap { entries[$0] }
    }

    /// The application's answer to a request through the proxy; nil leaves it to the network.
    func proxied(_ request: WebProxyRequest) async -> WebProxyAnswer? {
        guard let entry = route(request), let send else { return nil }
        if entry.resources { send(.resource(id: entry.id, url: request.url)) }
        guard entry.requests else { return nil }
        let number = self.request()
        let body = AsyncThrowingStream<Data, any Error>.makeStream()
        body.continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            Task { @MainActor [weak self] in
                guard let self, self.proxyLoads.removeValue(forKey: number) != nil else { return }
                self.send?(.cancel(request: number))
            }
        }
        send(.request(id: entry.id, request: number, url: request.url, method: request.method,
                      headers: WebProxyFields.application(request.fields),
                      mainFrame: request.document || entry.pending == request.url))
        Task { [weak self] in
            try? await Task.sleep(for: Self.proxyTimeout)
            guard let self, let load = self.proxyLoads[number], load.head != nil else { return }
            self.proxyLoads[number] = nil
            load.end(failed: false)
            self.send?(.cancel(request: number))
        }
        return await withCheckedContinuation { proxyLoads[number] = ProxyLoad(id: entry.id, head: $0, body: body) }
    }

    /// The guest's answer to a request through the proxy; false for a message of anything else.
    private func proxyAnswered(_ message: WebViewMessage) -> Bool {
        switch message {
        case let .response(request, status, mime, encoding, headers):
            guard let load = proxyLoads[request] else { return false }
            guard let head = load.head else { return true }
            load.head = nil
            var fields = headers.filter { $0.key.caseInsensitiveCompare("Content-Type") != .orderedSame }
                .map { WebProxyHead.Field($0.key, $0.value) }
            if !mime.isEmpty { fields.append(.init("Content-Type", encoding.map { "\(mime); charset=\($0)" } ?? mime)) }
            head.resume(returning: WebProxyAnswer(status: status, fields: fields, body: load.body))
            return true
        case let .data(request, bytes):
            guard let load = proxyLoads[request] else { return false }
            if load.head == nil { load.sink.yield(bytes) }
            return true
        case let .end(request, failed):
            guard let load = proxyLoads.removeValue(forKey: request) else { return false }
            // Without a response, the network answers.
            load.end(failed: failed)
            return true
        default:
            return false
        }
    }

    /// Whether the proxy goes on with a server certificate the device does
    /// not trust: the application says (`onReceivedSslError`), once for each
    /// certificate of a host and port, until it clears its answers.
    func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool {
        guard let components = URLComponents(string: request.url), let host = components.host else { return false }
        let digest = SHA256.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
        let key = "\(host):\(components.port ?? 443)|\(digest)"
        if allowedCertificates[request.uid]?.contains(key) == true { return true }
        guard let entry = route(request) else { return false }
        return await trusts(entry, key: key, url: request.url, error: error, certificate: certificate)
    }

    /// The application's word on a certificate the device does not trust (`onReceivedSslError`), `key` for its
    /// server and itself. A load opens several connections to a server, one ahead of the request and more after
    /// a refusal, and Android asks once: they share the question, and its refusal until the load has ended.
    private func trusts(_ entry: Entry, key: String, url: String, error: Int, certificate: Data) async -> Bool {
        let uid = entry.uid
        if allowedCertificates[uid]?.contains(key) == true { return true }
        let question = "\(entry.id)|\(key)"
        if let asked = trustQuestions[question] { return await asked.value }
        guard let send else { return false }
        let id = entry.id
        let number = request()
        let asking = Task { @MainActor [weak self] () -> Bool in
            send(.ssl(id: id, request: number, url: url, error: WebViewPage.sslError(error), certificate: certificate))
            Task { [weak self] in
                try? await Task.sleep(for: Self.questionTimeout)
                self?.certificateAnswers.removeValue(forKey: number)?.resume(returning: false)
            }
            guard let self else { return false }
            return await withCheckedContinuation { self.certificateAnswers[number] = $0 }
        }
        trustQuestions[question] = asking
        let proceed = await asking.value
        if proceed {
            allowedCertificates[uid, default: []].insert(key)
            trustQuestions[question] = nil
        }
        return proceed
    }

    /// The view's next load asks again about the certificates it refused.
    private func forgetRefusals(_ entry: Entry) {
        let prefix = "\(entry.id)|"
        trustQuestions = trustQuestions.filter { !$0.key.hasPrefix(prefix) }
    }
}

/// Lays the page out on pages of the size the guest asks for.
private final class PageRenderer: UIPrintPageRenderer {
    private let paper: CGRect
    private let margin: CGFloat

    init(paper: CGRect, margin: CGFloat) {
        self.paper = paper
        self.margin = margin
        super.init()
    }

    override var paperRect: CGRect { paper }
    override var printableRect: CGRect { paper.insetBy(dx: margin, dy: margin) }
}

private final class CookieWatcher: NSObject, WKHTTPCookieStoreObserver {
    let app: WebViewApplication
    weak var owner: GuestWebViews?

    init(_ app: WebViewApplication, owner: GuestWebViews) {
        self.app = app
        self.owner = owner
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        MainActor.assumeIsolated { owner?.sendCookies(app) }
    }
}
