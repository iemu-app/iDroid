// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// An Android WebView that the device shows with one of its own web views
/// (host services capability `webview`): the guest's WebView provider names
/// each view by an id, which is also the id of the display-layer region the
/// view fills, and the device reports what the page does.
public enum WebViewMessage: Equatable, Sendable {
    // The guest's requests.
    /// A WebView of the application with Linux user `uid` exists; its pages
    /// keep that application's cookies and storage, apart from the others'.
    case create(id: Int, uid: Int)
    case destroy(id: Int)
    case load(id: Int, url: String, headers: [String: String])
    /// A form the application posts (`postUrl`): the body is
    /// application/x-www-form-urlencoded.
    case post(id: Int, url: String, body: Data)
    /// A page given as text, with the URL it is taken to come from.
    case loadHTML(id: Int, html: String, baseURL: String?)
    case navigate(id: Int, action: Navigation)
    /// JavaScript to run in the page; answered with `result`.
    case evaluate(id: Int, request: Int, script: String)
    case settings(id: Int, javaScript: Bool, userAgent: String?)
    /// The application's answer to `decide`: whether it takes the navigation
    /// itself, which the view then does not make.
    case decided(request: Int, override: Bool)
    /// The objects the application gives the page's scripts
    /// (`addJavascriptInterface`): each one's name and its methods.
    case interfaces(id: Int, interfaces: [String: [String]])
    /// What a method the page called returned, as JSON; nil for nothing (`undefined`).
    case invoked(request: Int, result: String?)
    /// The application of Linux user `uid` follows its cookies: the device
    /// sends them now and whenever they change (`cookies`).
    case watchCookies(uid: Int)
    /// A cookie the application sets for `url`, as a Set-Cookie header's value.
    case setCookie(uid: Int, url: String, value: String)
    /// The application removes its cookies, or only those without an expiry.
    case removeCookies(uid: Int, sessionOnly: Bool)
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
    /// Every cookie of Linux user `uid`'s web views.
    case cookies(uid: Int, cookies: [WebCookie])
    /// The page asks for a URL of one of the schemes the guest serves
    /// (`guestSchemes`); the application answers it as its WebView would
    /// (`response`, `data`, `end`).
    case request(id: Int, request: Int, url: String, method: String, headers: [String: String], mainFrame: Bool)
    /// The page no longer wants the answer to `request`.
    case cancel(request: Int)
    /// A page posted `message` on the object of listener `name` in a frame of
    /// `origin` (Android's `sourceOrigin`); `reply` names that object.
    case message(id: Int, name: String, origin: String, mainFrame: Bool, reply: Int, message: String)

    /// The schemes whose URLs the guest serves. Each stands for the scheme
    /// after its prefix: the guest's WebView provider gives the device
    /// `guest-file://localhost/android_asset/index.html` for the application's
    /// `file:///android_asset/index.html`, and `guest-https:` for an origin
    /// the application serves itself (`WebViewClient.shouldInterceptRequest`).
    public static let guestSchemes = ["guest-file", "guest-content", "guest-http", "guest-https"]

    public enum Navigation: String, Sendable {
        case back, forward, reload, stop
    }

    /// The header fields and body of the message's frame.
    func encoded() -> ([String: Any], Data) {
        switch self {
        case let .create(id, uid):
            return (["t": "webview.create", "id": id, "uid": uid], Data())
        case let .destroy(id):
            return (["t": "webview.destroy", "id": id], Data())
        case let .load(id, url, headers):
            return (["t": "webview.load", "id": id, "url": url, "headers": headers], Data())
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
        case let .settings(id, javaScript, userAgent):
            var header: [String: Any] = ["t": "webview.settings", "id": id, "js": javaScript]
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
        case let .watchCookies(uid):
            return (["t": "webview.cookies.watch", "uid": uid], Data())
        case let .setCookie(uid, url, value):
            return (["t": "webview.cookie.set", "uid": uid, "url": url, "value": value], Data())
        case let .removeCookies(uid, sessionOnly):
            return (["t": "webview.cookies.remove", "uid": uid, "session": sessionOnly], Data())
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
        case let .cookies(uid, cookies):
            return (["t": "webview.cookies", "uid": uid, "cookies": cookies.map(\.fields)], Data())
        case let .state(state):
            return (["t": "webview.state", "id": state.id, "url": state.url, "title": state.title,
                     "progress": state.progress, "back": state.canGoBack, "forward": state.canGoForward,
                     "loading": state.loading], Data())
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
        func text() throws -> String {
            guard let text = String(data: body, encoding: .utf8) else { throw HostServicesMessage.Failure.malformed }
            return text
        }
        switch type {
        case "webview.create": return .create(id: try int("id"), uid: try int("uid"))
        case "webview.destroy": return .destroy(id: try int("id"))
        case "webview.load":
            return .load(id: try int("id"), url: try string("url"), headers: fields["headers"] as? [String: String] ?? [:])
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
                             userAgent: fields["ua"] as? String)
        case "webview.decided": return .decided(request: try int("req"), override: fields["override"] as? Bool ?? false)
        case "webview.interfaces":
            return .interfaces(id: try int("id"), interfaces: fields["interfaces"] as? [String: [String]] ?? [:])
        case "webview.invoked":
            return .invoked(request: try int("req"), result: fields["undefined"] as? Bool == true ? nil : try text())
        case "webview.cookies.watch": return .watchCookies(uid: try int("uid"))
        case "webview.cookie.set":
            return .setCookie(uid: try int("uid"), url: try string("url"), value: try string("value"))
        case "webview.cookies.remove":
            return .removeCookies(uid: try int("uid"), sessionOnly: fields["session"] as? Bool ?? false)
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
            return .cookies(uid: try int("uid"), cookies: cookies)
        case "webview.state":
            return .state(WebViewState(
                id: try int("id"), url: fields["url"] as? String ?? "", title: fields["title"] as? String ?? "",
                progress: fields["progress"] as? Int ?? 0, canGoBack: fields["back"] as? Bool ?? false,
                canGoForward: fields["forward"] as? Bool ?? false, loading: fields["loading"] as? Bool ?? false))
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
            return nil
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

    public init(id: Int, url: String, title: String, progress: Int, canGoBack: Bool, canGoForward: Bool,
                loading: Bool) {
        self.id = id
        self.url = url
        self.title = title
        self.progress = progress
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.loading = loading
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
