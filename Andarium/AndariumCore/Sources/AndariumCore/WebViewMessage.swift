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
    /// A page given as text, with the URL it is taken to come from.
    case loadHTML(id: Int, html: String, baseURL: String?)
    case navigate(id: Int, action: Navigation)
    /// JavaScript to run in the page; answered with `result`.
    case evaluate(id: Int, request: Int, script: String)
    case settings(id: Int, javaScript: Bool, userAgent: String?)
    /// The application's answer to `decide`: whether it takes the navigation
    /// itself, which the view then does not make.
    case decided(request: Int, override: Bool)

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
