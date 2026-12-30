// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// An Android WebView that the device shows with one of its own web views
/// (host services capability `webview`): the guest's WebView provider names
/// each view by an id, which is also the id of the display-layer region the
/// view fills, and the device reports what the page does.
public enum WebViewMessage: Equatable, Sendable {
    // The guest's requests.
    /// A WebView of the application `app` exists; its pages keep that
    /// application's cookies and storage, apart from the others'.
    /// `internet`, on every message that names an application:
    /// whether the application holds Android's INTERNET permission as the
    /// guest sends it (a guest that does not say holds it); the latest holds
    /// (`application`).
    case create(id: Int, app: WebViewApplication, internet: Bool = true)
    case destroy(id: Int)
    /// `cache` is Android's cache mode (`WebSettings.LOAD_*`), -1 for its default.
    case load(id: Int, url: String, headers: [String: String], cache: Int = -1)
    /// A form the application posts (`postUrl`): the body is
    /// application/x-www-form-urlencoded.
    case post(id: Int, url: String, body: Data)
    /// A page given as text, with the URL it is taken to come from.
    case loadHTML(id: Int, html: String, baseURL: String?)
    case navigate(id: Int, action: Navigation)
    /// JavaScript to run in the page; answered with `result`.
    case evaluate(id: Int, request: Int, script: String)
    /// The settings the device's view takes: whether pages may open windows
    /// that the application then shows (`windows`, `popups`: Android's
    /// `supportMultipleWindows` and `javaScriptCanOpenWindowsAutomatically`),
    /// and whether the application reads the pages' console (`console`).
    case settings(id: Int, javaScript: Bool, userAgent: String?, windows: Bool, popups: Bool, console: Bool)
    /// The application's answer to `decide`: whether it takes the navigation
    /// itself, which the view then does not make.
    case decided(request: Int, override: Bool)
    /// The objects the application gives the page's scripts
    /// (`addJavascriptInterface`): each one's name and its methods.
    case interfaces(id: Int, interfaces: [String: [String]])
    /// What a method the page called returned, as JSON; nil for nothing (`undefined`).
    case invoked(request: Int, result: String?)
    /// The application follows its cookies: the device
    /// sends them now and whenever they change (`cookies`).
    case watchCookies(app: WebViewApplication, internet: Bool = true)
    /// A cookie the application sets for `url`, as a Set-Cookie header's value.
    /// `number` counts the application's changes, and the `cookies` that hold
    /// this one say so: a CookieManager reads what it has just set.
    case setCookie(app: WebViewApplication, url: String, value: String, number: Int = 0, internet: Bool = true)
    /// The application removes its cookies, or only those without an expiry.
    case removeCookies(app: WebViewApplication, sessionOnly: Bool, number: Int = 0, internet: Bool = true)
    /// Whether pages of the application get and send cookies (`setAcceptCookie`).
    case acceptCookies(app: WebViewApplication, accept: Bool, internet: Bool = true)
    /// The answer to `request`: its status, type and header fields. The body
    /// follows in `data`, and `end` closes it.
    case response(request: Int, status: Int, mime: String, encoding: String?, headers: [String: String])
    /// The next part of the body of `request`'s answer.
    case data(request: Int, bytes: Data)
    /// The answer to `request` is complete, or there is none: the page sees a
    /// failed load.
    case end(request: Int, failed: Bool)
    /// A script the application has run at the start of each document whose
    /// frame's origin one of `rules` allows (AndroidX
    /// `addDocumentStartJavaScript`), numbered for `removeScript`.
    case addScript(id: Int, script: Int, rules: [String], source: String)
    /// Later documents do without the script.
    case removeScript(id: Int, script: Int)
    /// An object named `name` in each document whose frame's origin one of
    /// `rules` allows (AndroidX `addWebMessageListener`): what the page posts
    /// on it reaches the application as `message`.
    case addListener(id: Int, name: String, rules: [String])
    /// Later documents do without the object, and what earlier ones post on
    /// theirs reaches nobody.
    case removeListener(id: Int, name: String)
    /// The application's answer to the object that posted with `reply` (its
    /// `JavaScriptReplyProxy`).
    case reply(id: Int, reply: Int, message: String)
    /// A message to the main frame's window (`postWebMessage`) for a page of
    /// `origin` (`*` for any). Each of `ports` names the application's end
    /// of a channel whose other end goes with the message.
    case postFrame(id: Int, origin: String, ports: [String], message: String)
    /// A message on the application's end `port` of a channel to the page.
    case postPort(id: Int, port: String, ports: [String], message: String)
    case closePort(id: Int, port: String)
    /// The application scrolls the page to `x`, `y`, in the view's points.
    case scrollTo(id: Int, x: Double, y: Double)
    /// The application's answer to `auth`: nil credentials go on without them.
    case authAnswer(request: Int, user: String?, password: String?)
    /// The application's answer to `ssl`.
    case sslAnswer(request: Int, proceed: Bool)
    /// The application forgets the certificates it let through (`clearSslPreferences`).
    case clearSSL(id: Int)
    /// Finds `text` in the main frame (`findAllAsync`); answered with `found`.
    case find(id: Int, text: String)
    case findNext(id: Int, forward: Bool)
    case clearFind(id: Int)
    /// The page as a PDF of pages `width` by `height` points; answered with `printed`.
    case print(id: Int, request: Int, width: Double, height: Double)
    /// The application's WebView `id` shows the window the page opened (`window`).
    case adoptWindow(id: Int, window: Int)
    /// The application shows no view for the window the page opened.
    case declineWindow(window: Int)
    /// Whether the application took the long press of `longPress` itself.
    case longPressAnswer(request: Int, handled: Bool)
    /// Where Android's back gesture starts, as the WebView's window sees it
    /// (a guest that names `webview.edges`). The host copies every touch on
    /// a web view to the guest and reads nothing of it.
    case edges(id: Int, bands: WebViewBackBands)
    /// Whether the WebView's client answers its pages' requests itself
    /// (`shouldInterceptRequest`) and follows their loads (`onLoadResource`),
    /// for a guest that names `webview.proxy`: the application's pages then
    /// load through the device's proxy, which asks it about each request
    /// (`request` for an http: or https: URL).
    case intercept(id: Int, requests: Bool, resources: Bool)

    // The device's reports.
    case state(WebViewState)
    /// A main-frame load began, or finished.
    case page(id: Int, finished: Bool, url: String)
    /// What the script of `evaluate` returned, as JSON; nil when it failed.
    case result(request: Int, value: String?)
    /// A main-frame load failed; `code` is one of `WebViewClient`'s ERROR_ values.
    case error(id: Int, url: String, code: Int, description: String)
    /// The page navigates to `url`; the application may take it instead
    /// (`WebViewClient.shouldOverrideUrlLoading`).
    case decide(id: Int, request: Int, url: String, gesture: Bool, redirect: Bool)
    /// The page called a method of one of the application's objects; the
    /// arguments are a JSON array. Answered with `invoked`.
    case invoke(id: Int, request: Int, object: String, method: String, arguments: String)
    /// The page opened what the view does not show, or a file it serves as an
    /// attachment: the application's `DownloadListener` takes it.
    case download(id: Int, url: String, mime: String, length: Int, disposition: String?)
    /// Every cookie of the application's web views, with the application's own
    /// changes up to `applied`.
    case cookies(app: WebViewApplication, cookies: [WebCookie], applied: Int = 0)
    /// The page asks for a URL of one of the schemes the guest serves
    /// (`guestSchemes`); the application answers it as its WebView would
    /// (`response`, `data`, `end`).
    case request(id: Int, request: Int, url: String, method: String, headers: [String: String], mainFrame: Bool)
    /// The page no longer wants the answer to `request`.
    case cancel(request: Int)
    /// A page posted `message` on the object of listener `name` in a frame of
    /// `origin` (Android's `sourceOrigin`); `reply` names that object.
    case message(id: Int, name: String, origin: String, mainFrame: Bool, reply: Int, message: String)
    /// The page posted `message` on its end of the channel whose application end is `port`.
    case portMessage(id: Int, port: String, message: String)
    /// A console message of the page (`level`: log, debug, warn or error), for
    /// an application that reads them.
    case console(id: Int, level: String, source: String, line: Int, message: String)
    /// A frame's document came with an HTTP error status (`onReceivedHttpError`).
    case httpError(id: Int, url: String, mainFrame: Bool, status: Int, reason: String, mime: String,
                   headers: [String: String])
    /// Where the page is scrolled to and how large it is, with the view's size, in points, and the
    /// page's zoom (points per CSS pixel).
    case scroll(id: Int, x: Double, y: Double, contentWidth: Double, contentHeight: Double, width: Double,
                height: Double, zoom: Double)
    /// A server asks for a user name and password (`onReceivedHttpAuthRequest`);
    /// answered with `authAnswer`.
    case auth(id: Int, request: Int, host: String, realm: String, first: Bool = true)
    /// The server's certificate (DER) is not trusted for `url`; `error` is
    /// one of `SslError`'s codes. Answered with `sslAnswer`.
    case ssl(id: Int, request: Int, url: String, error: Int, certificate: Data)
    /// The main frame's certificate (DER), empty for a page without one.
    case certificate(id: Int, certificate: Data)
    /// What `find` found: the active match (from 0) and how many there are.
    case found(id: Int, active: Int, count: Int)
    /// The PDF of `print`; nil when it could not be made.
    case printed(request: Int, pdf: Data?)
    /// The page opened a window; the device made a view for it, numbered
    /// `window`, which the application shows (`adoptWindow`) or not.
    case window(id: Int, window: Int, url: String, gesture: Bool, dialog: Bool)
    /// The page closed its window (`onCloseWindow`).
    case close(id: Int)
    /// The person long-pressed the page; `type` is one of
    /// `WebView.HitTestResult`'s types, `extra` its value. Answered with `longPressAnswer`.
    case longPress(id: Int, request: Int, type: Int, extra: String, href: String, src: String, title: String)
    /// The page loads `url` through the proxy (`WebViewClient.onLoadResource`).
    case resource(id: Int, url: String)

    /// A message of the newer API, for a guest and a host that both name `apiCapability`.
    case api(WebViewAPIMessage)

    /// The schemes whose URLs the guest serves. Each stands for the scheme
    /// after its prefix: the guest's WebView provider gives the device
    /// `guest-file://localhost/android_asset/index.html` for the application's
    /// `file:///android_asset/index.html`, and `guest-https:` for an origin
    /// the application serves itself (`WebViewClient.shouldInterceptRequest`).
    public static let guestSchemes = ["guest-file", "guest-content", "guest-http", "guest-https"]

    /// The capability of a guest whose WebViews take the touches copied to
    /// them (and report the back gesture's bands, `edges`).
    public static let edgesCapability = "webview.edges"

    /// The capability of a guest and a host that take the newer messages
    /// (`WebViewAPIMessage`): the guest's relay passes them on as they are.
    public static let apiCapability = "webview.api"
    /// The capability of a guest whose WebViews say whether their clients
    /// answer requests (`intercept`) and answer a request for an http: or
    /// https: URL that the proxy asks about; `end` without `response` leaves
    /// it to the network.
    public static let proxyCapability = "webview.proxy"

    public enum Navigation: String, Sendable {
        case back, forward, reload, stop
    }

    /// The application a guest's message names, and whether it holds
    /// INTERNET; nil for a message about a view or from the device.
    public var application: (app: WebViewApplication, internet: Bool)? {
        switch self {
        case let .create(_, app, internet), let .watchCookies(app, internet), let .setCookie(app, _, _, _, internet),
             let .removeCookies(app, _, _, internet), let .acceptCookies(app, _, internet), let .api(.storage(app, _, _, _, internet)):
            return (app, internet)
        default:
            return nil
        }
    }

    /// The header of a message that names an application.
    static func header(
        _ type: String, _ app: WebViewApplication, _ internet: Bool, _ more: [String: Any] = [:]
    ) -> [String: Any] {
        app.fields.merging(more) { $1 }.merging(["t": type, "internet": internet]) { $1 }
    }

    /// The header fields and body of the message's frame.
    func encoded() -> ([String: Any], Data) {
        switch self {
        case let .create(id, app, internet):
            return (Self.header("webview.create", app, internet, ["id": id]), Data())
        case let .destroy(id):
            return (["t": "webview.destroy", "id": id], Data())
        case let .load(id, url, headers, cache):
            return (["t": "webview.load", "id": id, "url": url, "headers": headers, "cache": cache], Data())
        case let .post(id, url, body):
            return (["t": "webview.post", "id": id, "url": url], body)
        case let .loadHTML(id, html, baseURL):
            var header: [String: Any] = ["t": "webview.html", "id": id]
            if let baseURL { header["base"] = baseURL }
            return (header, Data(html.utf8))
        case let .navigate(id, action):
            return (["t": "webview.navigate", "id": id, "action": action.rawValue], Data())
        case let .evaluate(id, request, script):
            return (["t": "webview.eval", "id": id, "req": request], Data(script.utf8))
        case let .settings(id, javaScript, userAgent, windows, popups, console):
            var header: [String: Any] = ["t": "webview.settings", "id": id, "js": javaScript, "windows": windows,
                                         "popups": popups, "console": console]
            if let userAgent { header["ua"] = userAgent }
            return (header, Data())
        case let .decided(request, override):
            return (["t": "webview.decided", "req": request, "override": override], Data())
        case let .interfaces(id, interfaces):
            return (["t": "webview.interfaces", "id": id, "interfaces": interfaces], Data())
        case let .invoked(request, result):
            var header: [String: Any] = ["t": "webview.invoked", "req": request]
            if result == nil { header["undefined"] = true }
            return (header, Data((result ?? "").utf8))
        case let .watchCookies(app, internet):
            return (Self.header("webview.cookies.watch", app, internet), Data())
        case let .setCookie(app, url, value, number, internet):
            return (Self.header("webview.cookie.set", app, internet, ["url": url, "value": value, "n": number]), Data())
        case let .removeCookies(app, sessionOnly, number, internet):
            return (Self.header("webview.cookies.remove", app, internet, ["session": sessionOnly, "n": number]), Data())
        case let .acceptCookies(app, accept, internet):
            return (Self.header("webview.cookies.accept", app, internet, ["accept": accept]), Data())
        case let .response(request, status, mime, encoding, headers):
            var header: [String: Any] = ["t": "webview.response", "req": request, "status": status, "mime": mime,
                                         "headers": headers]
            if let encoding { header["encoding"] = encoding }
            return (header, Data())
        case let .data(request, bytes):
            return (["t": "webview.data", "req": request], bytes)
        case let .end(request, failed):
            return (["t": "webview.end", "req": request, "failed": failed], Data())
        case let .addScript(id, script, rules, source):
            return (["t": "webview.script.add", "id": id, "script": script, "rules": rules], Data(source.utf8))
        case let .removeScript(id, script):
            return (["t": "webview.script.remove", "id": id, "script": script], Data())
        case let .addListener(id, name, rules):
            return (["t": "webview.listener.add", "id": id, "name": name, "rules": rules], Data())
        case let .removeListener(id, name):
            return (["t": "webview.listener.remove", "id": id, "name": name], Data())
        case let .reply(id, reply, message):
            return (["t": "webview.reply", "id": id, "reply": reply], Data(message.utf8))
        case let .postFrame(id, origin, ports, message):
            return (["t": "webview.frame.post", "id": id, "origin": origin, "ports": ports], Data(message.utf8))
        case let .postPort(id, port, ports, message):
            return (["t": "webview.port.post", "id": id, "port": port, "ports": ports], Data(message.utf8))
        case let .closePort(id, port):
            return (["t": "webview.port.close", "id": id, "port": port], Data())
        case let .scrollTo(id, x, y):
            return (["t": "webview.scrollto", "id": id, "x": x, "y": y], Data())
        case let .authAnswer(request, user, password):
            var header: [String: Any] = ["t": "webview.auth.answer", "req": request]
            if let user { header["user"] = user }
            if let password { header["password"] = password }
            return (header, Data())
        case let .sslAnswer(request, proceed):
            return (["t": "webview.ssl.answer", "req": request, "proceed": proceed], Data())
        case let .clearSSL(id):
            return (["t": "webview.ssl.clear", "id": id], Data())
        case let .find(id, text):
            return (["t": "webview.find", "id": id], Data(text.utf8))
        case let .findNext(id, forward):
            return (["t": "webview.find.next", "id": id, "forward": forward], Data())
        case let .clearFind(id):
            return (["t": "webview.find.clear", "id": id], Data())
        case let .print(id, request, width, height):
            return (["t": "webview.print", "id": id, "req": request, "width": width, "height": height], Data())
        case let .adoptWindow(id, window):
            return (["t": "webview.window.adopt", "id": id, "window": window], Data())
        case let .declineWindow(window):
            return (["t": "webview.window.decline", "window": window], Data())
        case let .longPressAnswer(request, handled):
            return (["t": "webview.longpress.answer", "req": request, "handled": handled], Data())
        case let .edges(id, bands):
            return (["t": "webview.edges", "id": id, "left": bands.left, "right": bands.right], Data())
        case let .intercept(id, requests, resources):
            return (["t": "webview.intercept", "id": id, "requests": requests, "resources": resources], Data())
        case let .portMessage(id, port, message):
            return (["t": "webview.port.message", "id": id, "port": port], Data(message.utf8))
        case let .console(id, level, source, line, message):
            return (["t": "webview.console", "id": id, "level": level, "source": source, "line": line],
                    Data(message.utf8))
        case let .httpError(id, url, mainFrame, status, reason, mime, headers):
            return (["t": "webview.httperror", "id": id, "url": url, "main": mainFrame, "status": status,
                     "reason": reason, "mime": mime, "headers": headers], Data())
        case let .scroll(id, x, y, contentWidth, contentHeight, width, height, zoom):
            return (["t": "webview.scroll", "id": id, "x": x, "y": y, "cw": contentWidth, "ch": contentHeight,
                     "w": width, "h": height, "zoom": zoom], Data())
        case let .auth(id, request, host, realm, first):
            return (["t": "webview.auth", "id": id, "req": request, "host": host, "realm": realm,
                     "first": first], Data())
        case let .ssl(id, request, url, error, certificate):
            return (["t": "webview.ssl", "id": id, "req": request, "url": url, "error": error], certificate)
        case let .certificate(id, certificate):
            return (["t": "webview.certificate", "id": id], certificate)
        case let .found(id, active, count):
            return (["t": "webview.found", "id": id, "active": active, "count": count], Data())
        case let .printed(request, pdf):
            var header: [String: Any] = ["t": "webview.printed", "req": request]
            if pdf == nil { header["failed"] = true }
            return (header, pdf ?? Data())
        case let .window(id, window, url, gesture, dialog):
            return (["t": "webview.window", "id": id, "window": window, "url": url, "gesture": gesture,
                     "dialog": dialog], Data())
        case let .close(id):
            return (["t": "webview.close", "id": id], Data())
        case let .longPress(id, request, type, extra, href, src, title):
            return (["t": "webview.longpress", "id": id, "req": request, "type": type, "extra": extra, "href": href,
                     "src": src, "title": title], Data())
        case let .resource(id, url):
            return (["t": "webview.resource", "id": id, "url": url], Data())
        case let .message(id, name, origin, mainFrame, reply, message):
            return (["t": "webview.message", "id": id, "name": name, "origin": origin, "main": mainFrame,
                     "reply": reply], Data(message.utf8))
        case let .request(id, request, url, method, headers, mainFrame):
            return (["t": "webview.request", "id": id, "req": request, "url": url, "method": method,
                     "headers": headers, "main": mainFrame], Data())
        case let .cancel(request):
            return (["t": "webview.cancel", "req": request], Data())
        case let .invoke(id, request, object, method, arguments):
            return (["t": "webview.invoke", "id": id, "req": request, "object": object, "method": method],
                    Data(arguments.utf8))
        case let .download(id, url, mime, length, disposition):
            var header: [String: Any] = ["t": "webview.download", "id": id, "url": url, "mime": mime,
                                         "length": length]
            if let disposition { header["disposition"] = disposition }
            return (header, Data())
        case let .cookies(app, cookies, applied):
            let fields: [String: Any] = ["t": "webview.cookies", "cookies": cookies.map(\.fields), "n": applied]
            return (fields.merging(app.fields) { $1 }, Data())
        case let .state(state):
            return (["t": "webview.state", "id": state.id, "url": state.url, "title": state.title,
                     "progress": state.progress, "back": state.canGoBack, "forward": state.canGoForward,
                     "loading": state.loading, "history": state.history.map(\.fields), "index": state.index],
                    Data())
        case let .page(id, finished, url):
            return (["t": "webview.page", "id": id, "finished": finished, "url": url], Data())
        case let .result(request, value):
            var header: [String: Any] = ["t": "webview.result", "req": request]
            if value == nil { header["failed"] = true }
            return (header, Data((value ?? "").utf8))
        case let .error(id, url, code, description):
            return (["t": "webview.error", "id": id, "url": url, "code": code, "description": description], Data())
        case let .decide(id, request, url, gesture, redirect):
            return (["t": "webview.decide", "id": id, "req": request, "url": url, "gesture": gesture,
                     "redirect": redirect], Data())
        case let .api(message):
            return message.encoded()
        }
    }

    /// The message of a `webview.` frame; nil for one this side does not know.
    static func decode(_ type: String, _ fields: [String: Any], _ body: Data) throws -> WebViewMessage? {
        func int(_ key: String) throws -> Int {
            guard let value = fields[key] as? Int else { throw HostServicesMessage.Failure.malformed }
            return value
        }
        func string(_ key: String) throws -> String {
            guard let value = fields[key] as? String else { throw HostServicesMessage.Failure.malformed }
            return value
        }
        func double(_ key: String) throws -> Double {
            guard let value = (fields[key] as? NSNumber)?.doubleValue else { throw HostServicesMessage.Failure.malformed }
            return value
        }
        func strings(_ key: String) -> [String] { fields[key] as? [String] ?? [] }
        let internet = fields["internet"] as? Bool ?? true
        func text() throws -> String {
            guard let text = String(data: body, encoding: .utf8) else { throw HostServicesMessage.Failure.malformed }
            return text
        }
        switch type {
        case "webview.create":
            return .create(id: try int("id"), app: try WebViewApplication(fields: fields), internet: internet)
        case "webview.destroy": return .destroy(id: try int("id"))
        case "webview.load":
            return .load(id: try int("id"), url: try string("url"), headers: fields["headers"] as? [String: String] ?? [:],
                         cache: fields["cache"] as? Int ?? -1)
        case "webview.post": return .post(id: try int("id"), url: try string("url"), body: body)
        case "webview.html": return .loadHTML(id: try int("id"), html: try text(), baseURL: fields["base"] as? String)
        case "webview.navigate":
            guard let action = Navigation(rawValue: try string("action")) else {
                throw HostServicesMessage.Failure.malformed
            }
            return .navigate(id: try int("id"), action: action)
        case "webview.eval": return .evaluate(id: try int("id"), request: try int("req"), script: try text())
        case "webview.settings":
            return .settings(id: try int("id"), javaScript: fields["js"] as? Bool ?? true,
                             userAgent: fields["ua"] as? String, windows: fields["windows"] as? Bool ?? false,
                             popups: fields["popups"] as? Bool ?? false, console: fields["console"] as? Bool ?? false)
        case "webview.decided": return .decided(request: try int("req"), override: fields["override"] as? Bool ?? false)
        case "webview.interfaces":
            return .interfaces(id: try int("id"), interfaces: fields["interfaces"] as? [String: [String]] ?? [:])
        case "webview.invoked":
            return .invoked(request: try int("req"), result: fields["undefined"] as? Bool == true ? nil : try text())
        case "webview.cookies.watch": return .watchCookies(app: try WebViewApplication(fields: fields), internet: internet)
        case "webview.cookie.set":
            return .setCookie(app: try WebViewApplication(fields: fields), url: try string("url"), value: try string("value"),
                              number: fields["n"] as? Int ?? 0, internet: internet)
        case "webview.cookies.remove":
            return .removeCookies(app: try WebViewApplication(fields: fields), sessionOnly: fields["session"] as? Bool ?? false,
                                  number: fields["n"] as? Int ?? 0, internet: internet)
        case "webview.cookies.accept":
            return .acceptCookies(app: try WebViewApplication(fields: fields), accept: fields["accept"] as? Bool ?? true, internet: internet)
        case "webview.response":
            return .response(request: try int("req"), status: fields["status"] as? Int ?? 200,
                             mime: fields["mime"] as? String ?? "", encoding: fields["encoding"] as? String,
                             headers: fields["headers"] as? [String: String] ?? [:])
        case "webview.data": return .data(request: try int("req"), bytes: body)
        case "webview.end": return .end(request: try int("req"), failed: fields["failed"] as? Bool ?? false)
        case "webview.script.add":
            return .addScript(id: try int("id"), script: try int("script"), rules: fields["rules"] as? [String] ?? [],
                              source: try text())
        case "webview.script.remove": return .removeScript(id: try int("id"), script: try int("script"))
        case "webview.listener.add":
            return .addListener(id: try int("id"), name: try string("name"), rules: fields["rules"] as? [String] ?? [])
        case "webview.listener.remove": return .removeListener(id: try int("id"), name: try string("name"))
        case "webview.reply": return .reply(id: try int("id"), reply: try int("reply"), message: try text())
        case "webview.frame.post":
            return .postFrame(id: try int("id"), origin: fields["origin"] as? String ?? "*", ports: strings("ports"),
                              message: try text())
        case "webview.port.post":
            return .postPort(id: try int("id"), port: try string("port"), ports: strings("ports"), message: try text())
        case "webview.port.close": return .closePort(id: try int("id"), port: try string("port"))
        case "webview.scrollto": return .scrollTo(id: try int("id"), x: try double("x"), y: try double("y"))
        case "webview.auth.answer":
            return .authAnswer(request: try int("req"), user: fields["user"] as? String,
                               password: fields["password"] as? String)
        case "webview.ssl.answer":
            return .sslAnswer(request: try int("req"), proceed: fields["proceed"] as? Bool ?? false)
        case "webview.ssl.clear": return .clearSSL(id: try int("id"))
        case "webview.find": return .find(id: try int("id"), text: try text())
        case "webview.find.next": return .findNext(id: try int("id"), forward: fields["forward"] as? Bool ?? true)
        case "webview.find.clear": return .clearFind(id: try int("id"))
        case "webview.print":
            return .print(id: try int("id"), request: try int("req"), width: try double("width"),
                          height: try double("height"))
        case "webview.window.adopt": return .adoptWindow(id: try int("id"), window: try int("window"))
        case "webview.window.decline": return .declineWindow(window: try int("window"))
        case "webview.longpress.answer":
            return .longPressAnswer(request: try int("req"), handled: fields["handled"] as? Bool ?? false)
        case "webview.edges":
            return .edges(id: try int("id"), bands: WebViewBackBands(left: fields["left"] as? Int ?? 0,
                                                                     right: fields["right"] as? Int ?? 0))
        case "webview.intercept":
            return .intercept(id: try int("id"), requests: fields["requests"] as? Bool ?? false,
                              resources: fields["resources"] as? Bool ?? false)
        case "webview.resource": return .resource(id: try int("id"), url: try string("url"))
        case "webview.port.message":
            return .portMessage(id: try int("id"), port: try string("port"), message: try text())
        case "webview.console":
            return .console(id: try int("id"), level: fields["level"] as? String ?? "log",
                            source: fields["source"] as? String ?? "", line: fields["line"] as? Int ?? 0,
                            message: try text())
        case "webview.httperror":
            return .httpError(id: try int("id"), url: try string("url"), mainFrame: fields["main"] as? Bool ?? false,
                              status: try int("status"), reason: fields["reason"] as? String ?? "",
                              mime: fields["mime"] as? String ?? "", headers: fields["headers"] as? [String: String] ?? [:])
        case "webview.scroll":
            return .scroll(id: try int("id"), x: try double("x"), y: try double("y"), contentWidth: try double("cw"),
                           contentHeight: try double("ch"), width: try double("w"), height: try double("h"),
                           zoom: (fields["zoom"] as? NSNumber)?.doubleValue ?? 1)
        case "webview.auth":
            return .auth(id: try int("id"), request: try int("req"), host: try string("host"),
                         realm: fields["realm"] as? String ?? "", first: fields["first"] as? Bool ?? true)
        case "webview.ssl":
            return .ssl(id: try int("id"), request: try int("req"), url: try string("url"),
                        error: fields["error"] as? Int ?? 3, certificate: body)
        case "webview.certificate": return .certificate(id: try int("id"), certificate: body)
        case "webview.found":
            return .found(id: try int("id"), active: fields["active"] as? Int ?? 0, count: fields["count"] as? Int ?? 0)
        case "webview.printed":
            return .printed(request: try int("req"), pdf: fields["failed"] as? Bool == true ? nil : body)
        case "webview.window":
            return .window(id: try int("id"), window: try int("window"), url: fields["url"] as? String ?? "",
                           gesture: fields["gesture"] as? Bool ?? false, dialog: fields["dialog"] as? Bool ?? false)
        case "webview.close": return .close(id: try int("id"))
        case "webview.longpress":
            return .longPress(id: try int("id"), request: try int("req"), type: fields["type"] as? Int ?? 0,
                              extra: fields["extra"] as? String ?? "", href: fields["href"] as? String ?? "",
                              src: fields["src"] as? String ?? "", title: fields["title"] as? String ?? "")
        case "webview.message":
            return .message(id: try int("id"), name: try string("name"), origin: fields["origin"] as? String ?? "null",
                            mainFrame: fields["main"] as? Bool ?? false, reply: try int("reply"), message: try text())
        case "webview.request":
            return .request(id: try int("id"), request: try int("req"), url: try string("url"),
                            method: fields["method"] as? String ?? "GET",
                            headers: fields["headers"] as? [String: String] ?? [:],
                            mainFrame: fields["main"] as? Bool ?? false)
        case "webview.cancel": return .cancel(request: try int("req"))
        case "webview.invoke":
            return .invoke(id: try int("id"), request: try int("req"), object: try string("object"),
                           method: try string("method"), arguments: try text())
        case "webview.download":
            return .download(id: try int("id"), url: try string("url"), mime: fields["mime"] as? String ?? "",
                             length: fields["length"] as? Int ?? -1, disposition: fields["disposition"] as? String)
        case "webview.cookies":
            let cookies = (fields["cookies"] as? [[String: Any]] ?? []).compactMap(WebCookie.init(fields:))
            return .cookies(app: try WebViewApplication(fields: fields), cookies: cookies, applied: fields["n"] as? Int ?? 0)
        case "webview.state":
            let history = (fields["history"] as? [[String: Any]] ?? []).compactMap(WebHistoryEntry.init(fields:))
            let index = fields["index"] as? Int ?? -1
            return .state(WebViewState(
                id: try int("id"), url: fields["url"] as? String ?? "", title: fields["title"] as? String ?? "",
                progress: fields["progress"] as? Int ?? 0, canGoBack: fields["back"] as? Bool ?? false,
                canGoForward: fields["forward"] as? Bool ?? false, loading: fields["loading"] as? Bool ?? false,
                history: history, index: history.indices.contains(index) ? index : -1))
        case "webview.page":
            return .page(id: try int("id"), finished: fields["finished"] as? Bool ?? false, url: try string("url"))
        case "webview.result":
            return .result(request: try int("req"), value: fields["failed"] as? Bool == true ? nil : try text())
        case "webview.error":
            return .error(id: try int("id"), url: fields["url"] as? String ?? "", code: fields["code"] as? Int ?? -1,
                          description: fields["description"] as? String ?? "")
        case "webview.decide":
            return .decide(id: try int("id"), request: try int("req"), url: try string("url"),
                           gesture: fields["gesture"] as? Bool ?? false, redirect: fields["redirect"] as? Bool ?? false)
        default:
            return try WebViewAPIMessage.decode(type, fields, body).map(WebViewMessage.api)
        }
    }
}

/// What a page shows now, for the Android WebView's getters and its
/// `WebChromeClient`'s title and progress.
public struct WebViewState: Equatable, Sendable {
    public var id: Int
    public var url: String
    public var title: String
    /// 0 through 100.
    public var progress: Int
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var loading: Bool
    /// The view's back-forward list, oldest first, as `copyBackForwardList`
    /// gives it: at most `WebHistoryEntry.limit` entries each side of the
    /// current one, which `index` names (-1 with no page).
    public var history: [WebHistoryEntry]
    public var index: Int

    public init(id: Int, url: String, title: String, progress: Int, canGoBack: Bool, canGoForward: Bool,
                loading: Bool, history: [WebHistoryEntry] = [], index: Int = -1) {
        self.id = id
        self.url = url
        self.title = title
        self.progress = progress
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.loading = loading
        self.history = history
        self.index = index
    }
}

/// A page of a web view's back-forward list.
public struct WebHistoryEntry: Equatable, Sendable {
    /// The entries kept on each side of the current one.
    public static let limit = 50

    public var url: String
    public var title: String

    public init(url: String, title: String) {
        self.url = url
        self.title = title
    }

    /// The list WebKit has, its back and forward parts trimmed to `limit`
    /// nearest the current entry; with no current entry, none.
    public static func list(back: [WebHistoryEntry], current: WebHistoryEntry?, forward: [WebHistoryEntry])
        -> (entries: [WebHistoryEntry], index: Int) {
        guard let current else { return ([], -1) }
        let back = back.suffix(limit)
        return (Array(back) + [current] + forward.prefix(limit), back.count)
    }

    var fields: [String: Any] {
        ["url": url, "title": title]
    }

    init?(fields: [String: Any]) {
        guard let url = fields["url"] as? String else { return nil }
        self.init(url: url, title: fields["title"] as? String ?? "")
    }
}

/// A cookie of a web view's data store, as the guest's `CookieManager` keeps it.
public struct WebCookie: Equatable, Sendable {
    public var name: String
    public var value: String
    /// The host it is for; with a leading dot, its subdomains too.
    public var domain: String
    public var path: String
    public var secure: Bool
    public var httpOnly: Bool
    /// Milliseconds since 1970 when it expires; 0 for one that ends with the session.
    public var expires: Int

    public init(name: String, value: String, domain: String, path: String, secure: Bool, httpOnly: Bool,
                expires: Int) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.secure = secure
        self.httpOnly = httpOnly
        self.expires = expires
    }

    var fields: [String: Any] {
        ["name": name, "value": value, "domain": domain, "path": path, "secure": secure, "httpOnly": httpOnly,
         "expires": expires]
    }

    init?(fields: [String: Any]) {
        guard let name = fields["name"] as? String, let domain = fields["domain"] as? String else { return nil }
        self.init(name: name, value: fields["value"] as? String ?? "", domain: domain,
                  path: fields["path"] as? String ?? "/", secure: fields["secure"] as? Bool ?? false,
                  httpOnly: fields["httpOnly"] as? Bool ?? false, expires: fields["expires"] as? Int ?? 0)
    }
}

/// Where Android's back gesture starts across the guest's display, as an
/// Android WebView's window sees it (`webview.edges`), in the display's
/// pixels: below `left`, and from `right` on. A side without a band is 0.
public struct WebViewBackBands: Equatable, Sendable {
    /// The largest edge a band may have, past any display's width.
    public static let largestEdge = 1 << 16

    public var left: Int
    public var right: Int

    public init(left: Int, right: Int) {
        self.left = min(max(left, 0), Self.largestEdge)
        self.right = min(max(right, 0), Self.largestEdge)
    }
}
