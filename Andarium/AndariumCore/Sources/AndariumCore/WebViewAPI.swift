// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The newer messages of the `webview` host service, for a guest and a host
/// that both name `webview.api` (`WebViewMessage.apiCapability`). The guest's
/// relay passes them on as they are: it sets the `id` of a message about a
/// view to a view of the application that sent it, and the `uid` of a message
/// about the application as a whole, so an answer is taken only from the view
/// that was asked. The device asks the application first where Android's
/// WebView asks its clients (a page's dialogs, a file input, the camera, the
/// position), and answers as it did before where the application leaves the
/// question.
public enum WebViewAPIMessage: Equatable, Sendable {
    // The guest's messages.
    /// What the view takes beyond `webview.settings` (`WebViewOptions`).
    case options(id: Int, options: WebViewOptions)
    /// The WebView paused (`onPause`) or resumed: its media is suspended.
    case pause(id: Int, paused: Bool)
    /// The application paused the timers of all its WebViews (`pauseTimers`) or resumed them.
    case timers(id: Int, paused: Bool)
    /// The page's zoom times `by`, or from now on the zoom each page starts at (`initial`, 0 for its own).
    case zoom(id: Int, by: Double?, initial: Double?)
    /// The page scrolls on with this velocity, in points a second (`flingScroll`).
    case fling(id: Int, vx: Double, vy: Double)
    /// A touch a program of the guest made on the view (`WebViewTouch`): where, as parts of its width and
    /// height, and when, in milliseconds.
    case touch(id: Int, action: WebViewTouch.Action, x: Double, y: Double, time: Double)
    /// The HTTP cache of the application's pages goes, from memory and, with `disk`, from disk too.
    case clearCache(id: Int, disk: Bool)
    /// The back list starts at the current page from now on (`clearHistory`).
    case clearHistory(id: Int)
    /// Goes `steps` through the back-forward list (`goBackOrForward`).
    case go(id: Int, steps: Int)
    case dialogAnswer(id: Int, request: Int, answer: WebViewDialogAnswer)
    /// The application's answer to `files`: `count` files followed (`file`); not `handled`, none.
    case filesAnswer(id: Int, request: Int, handled: Bool, count: Int)
    /// The next part of chosen file `index` of `files`' request; `last` ends it.
    case file(id: Int, request: Int, index: Int, name: String, mime: String, last: Bool, bytes: Data)
    case permissionAnswer(id: Int, request: Int, decision: WebViewDecision)
    case geolocationAnswer(id: Int, request: Int, decision: WebViewDecision)
    /// The application ended the page's fullscreen (its `CustomViewCallback`).
    case exitFullscreen(id: Int)
    /// Whether the device loads the page again after `gone`.
    case goneAnswer(id: Int, request: Int, reload: Bool)
    /// A question about the storage of the application's pages (`WebStorage`), answered with `storageReply`;
    /// `internet` as on `WebViewMessage.create`.
    case storage(uid: Int, request: Int, operation: WebViewStorageOperation, origin: String?, internet: Bool = true)

    // The device's messages.
    /// The origins of the sites the application's pages store data for.
    case storageReply(request: Int, origins: [String])
    /// The main frame's URL changed, by a load or within its document (`doUpdateVisitedHistory`).
    case visited(id: Int, url: String, reload: Bool)
    /// The new page shows (`onPageCommitVisible`).
    case visible(id: Int, url: String)
    /// The page's icon, as a PNG (`onReceivedIcon`, `getFavicon`).
    case icon(id: Int, url: String, png: Data)
    /// The page names a touch icon (`onReceivedTouchIconUrl`).
    case touchIcon(id: Int, url: String, precomposed: Bool)
    /// The page's zoom (points per CSS pixel) and its limits, when they changed (`onScaleChanged`).
    case zoomed(id: Int, zoom: Double, minimum: Double, maximum: Double)
    /// A page's alert, confirm or prompt, which the page waits on; answered with `dialogAnswer`.
    case dialog(id: Int, request: Int, kind: WebViewDialogKind, url: String, message: String, defaultText: String)
    /// A file input asks for files (`onShowFileChooser`); answered with `file` and `filesAnswer`.
    case files(id: Int, request: Int, multiple: Bool, directory: Bool, accept: [String], capture: Bool)
    /// A page asks for the camera (`video`) or the microphone (`audio`); answered with `permissionAnswer`.
    case permission(id: Int, request: Int, origin: String, resources: [String])
    /// A page asks for the position; answered with `geolocationAnswer`.
    case geolocation(id: Int, request: Int, origin: String)
    /// An element of the page entered fullscreen, or the page left it.
    case fullscreen(id: Int, shown: Bool)
    /// The page's process ended; answered with `goneAnswer`.
    case gone(id: Int, request: Int)

    func encoded() -> ([String: Any], Data) {
        switch self {
        case let .options(id, options):
            return (options.fields.merging(["t": "webview.options", "id": id]) { $1 }, Data())
        case let .pause(id, paused):
            return (["t": "webview.pause", "id": id, "paused": paused], Data())
        case let .timers(id, paused):
            return (["t": "webview.timers", "id": id, "paused": paused], Data())
        case let .zoom(id, by, initial):
            var header: [String: Any] = ["t": "webview.zoom", "id": id]
            if let by { header["by"] = by }
            if let initial { header["initial"] = initial }
            return (header, Data())
        case let .fling(id, vx, vy):
            return (["t": "webview.fling", "id": id, "vx": vx, "vy": vy], Data())
        case let .touch(id, action, x, y, time):
            return (["t": "webview.touch", "id": id, "action": action.rawValue, "x": x, "y": y, "time": time], Data())
        case let .clearCache(id, disk):
            return (["t": "webview.cache.clear", "id": id, "disk": disk], Data())
        case let .clearHistory(id):
            return (["t": "webview.history.clear", "id": id], Data())
        case let .go(id, steps):
            return (["t": "webview.go", "id": id, "steps": steps], Data())
        case let .dialogAnswer(id, request, answer):
            var header: [String: Any] = ["t": "webview.dialog.answer", "id": id, "req": request,
                                         "handled": answer.handled, "ok": answer.confirmed]
            if let text = answer.text { header["text"] = text }
            return (header, Data())
        case let .filesAnswer(id, request, handled, count):
            return (["t": "webview.files.answer", "id": id, "req": request, "handled": handled, "count": count],
                    Data())
        case let .file(id, request, index, name, mime, last, bytes):
            return (["t": "webview.file", "id": id, "req": request, "index": index, "name": name, "mime": mime,
                     "last": last], bytes)
        case let .permissionAnswer(id, request, decision):
            return (["t": "webview.permission.answer", "id": id, "req": request, "decision": decision.rawValue],
                    Data())
        case let .geolocationAnswer(id, request, decision):
            return (["t": "webview.geolocation.answer", "id": id, "req": request, "decision": decision.rawValue],
                    Data())
        case let .exitFullscreen(id):
            return (["t": "webview.fullscreen.exit", "id": id], Data())
        case let .goneAnswer(id, request, reload):
            return (["t": "webview.gone.answer", "id": id, "req": request, "reload": reload], Data())
        case let .storage(uid, request, operation, origin, internet):
            var header: [String: Any] = ["t": "webview.storage", "uid": uid, "req": request, "op": operation.rawValue,
                                         "internet": internet]
            if let origin { header["origin"] = origin }
            return (header, Data())
        case let .storageReply(request, origins):
            return (["t": "webview.storage.reply", "req": request, "origins": origins], Data())
        case let .visited(id, url, reload):
            return (["t": "webview.visited", "id": id, "url": url, "reload": reload], Data())
        case let .visible(id, url):
            return (["t": "webview.visible", "id": id, "url": url], Data())
        case let .icon(id, url, png):
            return (["t": "webview.icon", "id": id, "url": url], png)
        case let .touchIcon(id, url, precomposed):
            return (["t": "webview.touchicon", "id": id, "url": url, "precomposed": precomposed], Data())
        case let .zoomed(id, zoom, minimum, maximum):
            return (["t": "webview.zoomed", "id": id, "zoom": zoom, "min": minimum, "max": maximum], Data())
        case let .dialog(id, request, kind, url, message, defaultText):
            return (["t": "webview.dialog", "id": id, "req": request, "kind": kind.rawValue, "url": url,
                     "message": message, "default": defaultText], Data())
        case let .files(id, request, multiple, directory, accept, capture):
            return (["t": "webview.files", "id": id, "req": request, "multiple": multiple, "directory": directory,
                     "accept": accept, "capture": capture], Data())
        case let .permission(id, request, origin, resources):
            return (["t": "webview.permission", "id": id, "req": request, "origin": origin, "resources": resources],
                    Data())
        case let .geolocation(id, request, origin):
            return (["t": "webview.geolocation", "id": id, "req": request, "origin": origin], Data())
        case let .fullscreen(id, shown):
            return (["t": "webview.fullscreen", "id": id, "shown": shown], Data())
        case let .gone(id, request):
            return (["t": "webview.gone", "id": id, "req": request], Data())
        }
    }

    /// The message of a `webview.` frame of this API; nil for a type it does not have.
    static func decode(_ type: String, _ fields: [String: Any], _ body: Data) throws -> WebViewAPIMessage? {
        func int(_ key: String) throws -> Int {
            guard let value = fields[key] as? Int else { throw HostServicesMessage.Failure.malformed }
            return value
        }
        func string(_ key: String) -> String { fields[key] as? String ?? "" }
        func bool(_ key: String) -> Bool { fields[key] as? Bool ?? false }
        func double(_ key: String) -> Double? { (fields[key] as? NSNumber)?.doubleValue }
        func decision() throws -> WebViewDecision {
            guard let decision = WebViewDecision(rawValue: string("decision")) else {
                throw HostServicesMessage.Failure.malformed
            }
            return decision
        }
        switch type {
        case "webview.options": return .options(id: try int("id"), options: WebViewOptions(fields: fields))
        case "webview.pause": return .pause(id: try int("id"), paused: bool("paused"))
        case "webview.timers": return .timers(id: try int("id"), paused: bool("paused"))
        case "webview.zoom": return .zoom(id: try int("id"), by: double("by"), initial: double("initial"))
        case "webview.fling":
            return .fling(id: try int("id"), vx: double("vx") ?? 0, vy: double("vy") ?? 0)
        case "webview.touch":
            guard let action = WebViewTouch.Action(rawValue: string("action")) else {
                throw HostServicesMessage.Failure.malformed
            }
            return .touch(id: try int("id"), action: action, x: double("x") ?? 0, y: double("y") ?? 0,
                          time: double("time") ?? 0)
        case "webview.cache.clear": return .clearCache(id: try int("id"), disk: bool("disk"))
        case "webview.history.clear": return .clearHistory(id: try int("id"))
        case "webview.go": return .go(id: try int("id"), steps: try int("steps"))
        case "webview.dialog.answer":
            return .dialogAnswer(id: try int("id"), request: try int("req"), answer: WebViewDialogAnswer(
                handled: bool("handled"), confirmed: bool("ok"), text: fields["text"] as? String))
        case "webview.files.answer":
            return .filesAnswer(id: try int("id"), request: try int("req"), handled: bool("handled"),
                                count: fields["count"] as? Int ?? 0)
        case "webview.file":
            return .file(id: try int("id"), request: try int("req"), index: try int("index"), name: string("name"),
                         mime: string("mime"), last: bool("last"), bytes: body)
        case "webview.permission.answer":
            return .permissionAnswer(id: try int("id"), request: try int("req"), decision: try decision())
        case "webview.geolocation.answer":
            return .geolocationAnswer(id: try int("id"), request: try int("req"), decision: try decision())
        case "webview.fullscreen.exit": return .exitFullscreen(id: try int("id"))
        case "webview.gone.answer": return .goneAnswer(id: try int("id"), request: try int("req"), reload: bool("reload"))
        case "webview.storage":
            guard let operation = WebViewStorageOperation(rawValue: string("op")) else {
                throw HostServicesMessage.Failure.malformed
            }
            return .storage(uid: try int("uid"), request: try int("req"), operation: operation,
                            origin: fields["origin"] as? String, internet: fields["internet"] as? Bool ?? true)
        case "webview.storage.reply":
            return .storageReply(request: try int("req"), origins: fields["origins"] as? [String] ?? [])
        case "webview.visited": return .visited(id: try int("id"), url: string("url"), reload: bool("reload"))
        case "webview.visible": return .visible(id: try int("id"), url: string("url"))
        case "webview.icon": return .icon(id: try int("id"), url: string("url"), png: body)
        case "webview.touchicon":
            return .touchIcon(id: try int("id"), url: string("url"), precomposed: bool("precomposed"))
        case "webview.zoomed":
            return .zoomed(id: try int("id"), zoom: double("zoom") ?? 1, minimum: double("min") ?? 1,
                           maximum: double("max") ?? 1)
        case "webview.dialog":
            guard let kind = WebViewDialogKind(rawValue: string("kind")) else {
                throw HostServicesMessage.Failure.malformed
            }
            return .dialog(id: try int("id"), request: try int("req"), kind: kind, url: string("url"),
                           message: string("message"), defaultText: string("default"))
        case "webview.files":
            return .files(id: try int("id"), request: try int("req"), multiple: bool("multiple"),
                          directory: bool("directory"), accept: fields["accept"] as? [String] ?? [],
                          capture: bool("capture"))
        case "webview.permission":
            return .permission(id: try int("id"), request: try int("req"), origin: string("origin"),
                               resources: fields["resources"] as? [String] ?? [])
        case "webview.geolocation":
            return .geolocation(id: try int("id"), request: try int("req"), origin: string("origin"))
        case "webview.fullscreen": return .fullscreen(id: try int("id"), shown: bool("shown"))
        case "webview.gone": return .gone(id: try int("id"), request: try int("req"))
        default: return nil
        }
    }
}

/// What a WebView asks of the device's view beyond `webview.settings`; a
/// field the guest leaves out keeps its value.
public struct WebViewOptions: Equatable, Sendable {
    /// Whether the person may pinch the page (Android's `supportZoom` and `builtInZoomControls`).
    public var zoom: Bool?
    /// The text zoom in percent, which the device applies as the page's zoom.
    public var textZoom: Int?
    /// The colour under the page, as Android's ARGB.
    public var background: Int?
    /// Whether Safari's Web Inspector may inspect the page.
    public var inspectable: Bool?
    public var muted: Bool?
    /// Whether media plays without a gesture (`setMediaPlaybackRequiresUserGesture(false)`).
    public var autoplay: Bool?
    /// Whether the application chooses files for the page's file inputs (`onShowFileChooser`).
    public var files: Bool?
    /// Whether pages see a dark colour scheme (`prefers-color-scheme`): the
    /// application's theme says, not the device's own appearance.
    public var dark: Bool?
    /// The smallest text in CSS pixels (`setMinimumFontSize`), and the size
    /// of text a page gives none (`setDefaultFontSize`).
    public var minimumFontSize: Int?
    public var fontSize: Int?
    /// Whether a page of a file may request other files (`setAllowFileAccessFromFileURLs`).
    public var fileRequests: Bool?
    /// Whether the view's pages accept the cookies of other sites within them
    /// (`setAcceptThirdPartyCookies`).
    public var thirdPartyCookies: Bool?

    public init(zoom: Bool? = nil, textZoom: Int? = nil, background: Int? = nil, inspectable: Bool? = nil,
                muted: Bool? = nil, autoplay: Bool? = nil, files: Bool? = nil, dark: Bool? = nil,
                minimumFontSize: Int? = nil, fontSize: Int? = nil, fileRequests: Bool? = nil,
                thirdPartyCookies: Bool? = nil) {
        self.zoom = zoom
        self.textZoom = textZoom
        self.background = background
        self.inspectable = inspectable
        self.muted = muted
        self.autoplay = autoplay
        self.files = files
        self.dark = dark
        self.minimumFontSize = minimumFontSize
        self.fontSize = fontSize
        self.fileRequests = fileRequests
        self.thirdPartyCookies = thirdPartyCookies
    }

    init(fields: [String: Any]) {
        self.init(zoom: fields["zoom"] as? Bool, textZoom: fields["textZoom"] as? Int,
                  background: fields["background"] as? Int, inspectable: fields["inspectable"] as? Bool,
                  muted: fields["muted"] as? Bool, autoplay: fields["autoplay"] as? Bool,
                  files: fields["files"] as? Bool, dark: fields["dark"] as? Bool,
                  minimumFontSize: fields["minFont"] as? Int, fontSize: fields["font"] as? Int,
                  fileRequests: fields["fileRequests"] as? Bool,
                  thirdPartyCookies: fields["thirdParty"] as? Bool)
    }

    var fields: [String: Any] {
        var fields: [String: Any] = [:]
        if let zoom { fields["zoom"] = zoom }
        if let textZoom { fields["textZoom"] = textZoom }
        if let background { fields["background"] = background }
        if let inspectable { fields["inspectable"] = inspectable }
        if let muted { fields["muted"] = muted }
        if let autoplay { fields["autoplay"] = autoplay }
        if let files { fields["files"] = files }
        if let dark { fields["dark"] = dark }
        if let minimumFontSize { fields["minFont"] = minimumFontSize }
        if let fontSize { fields["font"] = fontSize }
        if let fileRequests { fields["fileRequests"] = fileRequests }
        if let thirdPartyCookies { fields["thirdParty"] = thirdPartyCookies }
        return fields
    }

    /// These options with `newer`'s fields over them.
    public func updated(with newer: WebViewOptions) -> WebViewOptions {
        WebViewOptions(zoom: newer.zoom ?? zoom, textZoom: newer.textZoom ?? textZoom,
                       background: newer.background ?? background, inspectable: newer.inspectable ?? inspectable,
                       muted: newer.muted ?? muted, autoplay: newer.autoplay ?? autoplay, files: newer.files ?? files,
                       dark: newer.dark ?? dark, minimumFontSize: newer.minimumFontSize ?? minimumFontSize,
                       fontSize: newer.fontSize ?? fontSize, fileRequests: newer.fileRequests ?? fileRequests,
                       thirdPartyCookies: newer.thirdPartyCookies ?? thirdPartyCookies)
    }

    /// The opaque colour the device shows under the page for Android's ARGB
    /// `color`, red, green and blue from 0 to 1: a translucent colour is laid
    /// over white, since the device's view cannot show Android's content
    /// under it.
    public static func opaque(_ color: Int) -> (red: Double, green: Double, blue: Double) {
        let value = UInt32(truncatingIfNeeded: color)
        let alpha = Double(value >> 24) / 255
        func channel(_ shift: UInt32) -> Double { Double((value >> shift) & 0xFF) / 255 * alpha + (1 - alpha) }
        return (channel(16), channel(8), channel(0))
    }
}

public enum WebViewDialogKind: String, Sendable {
    case alert, confirm, prompt
}

/// The application's answer to a page's dialog: not `handled` leaves it to the device's own dialog.
public struct WebViewDialogAnswer: Equatable, Sendable {
    public var handled: Bool
    public var confirmed: Bool
    /// A confirmed prompt's text.
    public var text: String?

    public init(handled: Bool, confirmed: Bool = false, text: String? = nil) {
        self.handled = handled
        self.confirmed = confirmed
        self.text = text
    }
}

/// The application's answer to a page's request for a device: `prompt` leaves it to the device's own question.
public enum WebViewDecision: String, Sendable {
    case grant, deny, prompt

    /// What the device does about a page's request for a device that the
    /// person's choice for Android (`choice`, nil without one) governs: off
    /// refuses without asking anyone; otherwise the application's decision,
    /// nil for a guest that answers no such question, which leaves it to the
    /// device as before.
    public static func device(choice: PermissionChoice?, application: WebViewDecision?) -> WebViewDecision {
        if choice == .off { return .deny }
        return application ?? .prompt
    }
}

public enum WebViewStorageOperation: String, Sendable {
    /// The origins of the sites with stored data.
    case origins
    /// The data of an origin's site.
    case delete
    case deleteAll
}

/// The questions the device asks a WebView's application, each waiting on
/// its answer by number. An answer counts only from the view that was
/// asked, once; a view that goes takes its questions with it, each answered
/// with nil.
public final class WebViewQuestions<Answer> {
    private var next = 1
    private var waiting: [Int: (owner: Int, resume: (Answer?) -> Void)] = [:]

    public init() {}

    /// Asks view `owner`; `resume` takes its answer. The question's number.
    public func ask(_ owner: Int, resume: @escaping (Answer?) -> Void) -> Int {
        let number = next
        next += 1
        waiting[number] = (owner, resume)
        return number
    }

    /// The answer of view `owner` to question `number`; false when that view was not asked it, or it was answered.
    @discardableResult
    public func answer(_ number: Int, from owner: Int, _ answer: Answer?) -> Bool {
        guard let question = waiting[number], question.owner == owner else { return false }
        waiting[number] = nil
        question.resume(answer)
        return true
    }

    /// Question `number` goes unanswered (a deadline): nil.
    public func abandon(_ number: Int) {
        guard let question = waiting.removeValue(forKey: number) else { return }
        question.resume(nil)
    }

    /// View `owner` went, or every view (`owner` nil): its questions get nil.
    public func abandon(owner: Int?) {
        let gone = waiting.filter { owner == nil || $0.value.owner == owner }
        for number in gone.keys.sorted() { abandon(number) }
    }

    public func isWaiting(_ number: Int) -> Bool {
        waiting[number] != nil
    }

    /// The view question `number` waits on; nil when it waits on none.
    public func owner(_ number: Int) -> Int? {
        waiting[number]?.owner
    }
}

extension WebHistoryEntry {
    /// The list as `list(back:current:forward:)` gives it, from the floor on:
    /// `floor` is the index in `back` of the first page kept after
    /// `clearHistory` (`back.count` when it is the current page; nil for no
    /// floor). The pages before it are not the WebView's.
    public static func list(back: [WebHistoryEntry], current: WebHistoryEntry?, forward: [WebHistoryEntry],
                            floor: Int?) -> (entries: [WebHistoryEntry], index: Int) {
        let kept = floor.map { Array(back.suffix(from: min(max(0, $0), back.count))) } ?? back
        return list(back: kept, current: current, forward: forward)
    }
}

/// How a WebView's page moves for the application's `flingScroll`: as far as
/// a UIScrollView's normal deceleration takes it, within the content.
public enum WebViewFling {
    /// UIScrollView's normal deceleration, the share of the speed kept each millisecond.
    static let rate = 0.998

    /// The offset the page comes to rest at, in points.
    public static func target(offset: Double, velocity: Double, content: Double, visible: Double) -> Double {
        let distance = velocity / 1000 * rate / (1 - rate)
        return min(max(0, offset + distance), max(0, content - visible))
    }
}

/// The page's zoom by a factor, within its limits.
public enum WebViewZoom {
    public static func scale(current: Double, by factor: Double, minimum: Double, maximum: Double) -> Double {
        min(max(current * factor, minimum), max(minimum, maximum))
    }
}

/// The site WebKit records an origin's data under: the host of `origin`
/// matches a data record's display name when it is that name or a subdomain
/// of it.
public enum WebViewStorageSites {
    public static func host(of origin: String) -> String? {
        URLComponents(string: origin)?.host?.lowercased()
    }

    public static func matches(origin: String, site: String) -> Bool {
        guard let host = host(of: origin) else { return false }
        let site = site.lowercased()
        return host == site || host.hasSuffix("." + site)
    }

    /// The origin the guest lists for a site with stored data.
    public static func origin(site: String) -> String {
        "https://\(site.lowercased())"
    }
}

/// The files a page's input gets from the application, as they arrive in
/// parts (`file`) into a folder of the request's own; `filesAnswer` closes
/// it. Names are the last part of the application's, never a path.
public final class WebViewUploads {
    private let folder: URL
    private var open: [Int: (handle: FileHandle, url: URL)] = [:]
    private var done: [Int: URL] = [:]

    public init(folder: URL) {
        self.folder = folder
    }

    /// A file name that stays in the folder.
    public static func safeName(_ name: String, index: Int) -> String {
        let last = name.split(separator: "/").last.map(String.init) ?? ""
        let cleaned = last.filter { $0 != "\0" && $0 != ":" }
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "file-\(index)" : cleaned
    }

    /// Takes the next part of file `index`.
    public func append(index: Int, name: String, bytes: Data, last: Bool) throws {
        if open[index] == nil, done[index] == nil {
            let place = folder.appendingPathComponent(String(index), isDirectory: true)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            let url = place.appendingPathComponent(Self.safeName(name, index: index))
            FileManager.default.createFile(atPath: url.path, contents: nil)
            open[index] = (try FileHandle(forWritingTo: url), url)
        }
        guard let file = open[index] else { return }
        try file.handle.write(contentsOf: bytes)
        if last {
            try file.handle.close()
            open[index] = nil
            done[index] = file.url
        }
    }

    /// The files that arrived whole, in order.
    public func finish() -> [URL] {
        for (_, file) in open { try? file.handle.close() }
        open.removeAll()
        return done.keys.sorted().compactMap { done[$0] }
    }

    /// Removes the folder and what is in it.
    public func remove() {
        _ = finish()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// What the device runs in a page for the newer API, in an isolated world.
public enum WebViewPageAPI {
    /// The page's declared icon and touch icon (`{icon, touch, precomposed}`),
    /// as absolute URLs: the last `icon` link, else /favicon.ico of a page of
    /// the web or the guest's; the last `apple-touch-icon` link.
    public static let icons = """
    var icon = null, touch = null, precomposed = false;
    var links = document.querySelectorAll('link[rel][href]');
    for (var i = 0; i < links.length; i++) {
      var rel = ' ' + links[i].rel.toLowerCase() + ' ';
      if (rel.indexOf(' apple-touch-icon-precomposed ') >= 0) { touch = links[i].href; precomposed = true; }
      else if (rel.indexOf(' apple-touch-icon ') >= 0) { touch = links[i].href; precomposed = false; }
      else if (rel.indexOf(' icon ') >= 0) { icon = links[i].href; }
    }
    if (!icon && /^(guest-)?https?:$/.test(location.protocol)) icon = location.origin + '/favicon.ico';
    return {icon: icon, touch: touch, precomposed: precomposed};
    """

    /// Reads `url` as the page does and returns its bytes in base64; null when it fails.
    public static let fetchBase64 = """
    try {
      var response = await fetch(url);
      if (!response.ok) return null;
      var bytes = new Uint8Array(await response.arrayBuffer());
      if (bytes.length > 1048576) return null;
      var text = '';
      for (var i = 0; i < bytes.length; i += 32768) text += String.fromCharCode.apply(null, bytes.subarray(i, i + 32768));
      return btoa(text);
    } catch (e) { return null; }
    """

    /// The page shows (a frame drew since it committed), within half a second.
    public static let shown = """
    await new Promise(function (done) {
      requestAnimationFrame(function () { done(); });
      setTimeout(done, 500);
    });
    return location.href;
    """

    /// Mutes every audio and video element of the document now and as they come, or no longer
    /// (`muted`), leaving those the page muted itself.
    public static let mute = """
    var state = window.__idroidMute || (window.__idroidMute = {muted: false, ours: new WeakSet(), observer: null});
    function apply(element) {
      if (state.muted) {
        if (!element.muted) { element.muted = true; state.ours.add(element); }
      } else if (state.ours.has(element)) {
        element.muted = false; state.ours.delete(element);
      }
    }
    state.muted = muted;
    document.querySelectorAll('audio, video').forEach(apply);
    if (muted && !state.observer) {
      state.observer = new MutationObserver(function () { document.querySelectorAll('audio, video').forEach(apply); });
      state.observer.observe(document, {childList: true, subtree: true});
      document.addEventListener('volumechange', function (event) {
        if (state.muted && event.target && !event.target.muted && state.ours.has(event.target)) event.target.muted = true;
      }, true);
    } else if (!muted && state.observer) {
      state.observer.disconnect(); state.observer = null;
    }
    return true;
    """

    /// What the file input that asks takes (`{accept, capture}`): the focused
    /// one, else the document's first.
    public static let fileInput = """
    var input = document.activeElement;
    if (!input || input.type !== 'file') input = document.querySelector('input[type=file]');
    if (!input) return null;
    return {accept: input.accept || '', capture: input.hasAttribute('capture')};
    """

    /// The accepted types of `fileInput`'s result, each a MIME type or an extension, and whether it captures.
    public static func fileInput(_ result: Any?) -> (accept: [String], capture: Bool) {
        let fields = result as? [String: Any] ?? [:]
        let accept = (fields["accept"] as? String ?? "").split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return (accept, fields["capture"] as? Bool ?? false)
    }

    /// The icons the page declared, from `icons`' result.
    public static func declared(_ result: Any?) -> (icon: URL?, touch: URL?, precomposed: Bool) {
        let fields = result as? [String: Any] ?? [:]
        return ((fields["icon"] as? String).flatMap(URL.init(string:)),
                (fields["touch"] as? String).flatMap(URL.init(string:)),
                fields["precomposed"] as? Bool ?? false)
    }
}
