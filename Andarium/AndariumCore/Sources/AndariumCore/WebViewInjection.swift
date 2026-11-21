// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What an Android application has its WebView put into its pages through
/// AndroidX WebKit: scripts that run at the start of each document
/// (`addDocumentStartJavaScript`) and objects on which a page posts messages
/// to the application (`addWebMessageListener`). Each goes into the frames
/// whose origin one of its rules allows (`WebViewOriginRules`), the objects
/// before the scripts, as in Chromium's WebView.
///
/// An object posts through the script message handler `handler`, which the
/// device checks again against the frame's own origin; the application's
/// replies come back to the object that posted through `reply`.
public enum WebViewInjection {
    /// The script message handler the objects post through. Their script
    /// keeps it and removes `window.webkit` from the page where WebKit lets it.
    public static let handler = "idroidWebMessage"
    /// The page's function that hands an object a reply.
    static let dispatch = "__idroidWebMessage"

    /// An application's message listener: its object's name and the origins that get it. `serial`
    /// tells a listener from an earlier one of the same name, whose objects reach nobody.
    public struct Listener: Equatable, Sendable {
        public var name: String
        public var rules: WebViewOriginRules
        public var serial: Int

        public init(name: String, rules: WebViewOriginRules, serial: Int) {
            self.name = name
            self.rules = rules
            self.serial = serial
        }
    }

    /// What an object posted: its listener, the document it is in, and the message.
    public struct Post: Equatable, Sendable {
        public var name: String
        public var serial: Int
        /// The posting document's own number, which a reply names.
        public var token: String
        public var message: String
    }

    /// The post in a script message's body; nil for anything else.
    public static func post(_ body: Any) -> Post? {
        guard let fields = body as? [String: Any], let name = fields["n"] as? String,
              let serial = fields["g"] as? Int, let token = fields["t"] as? String,
              let message = fields["d"] as? String
        else { return nil }
        return Post(name: name, serial: serial, token: token, message: message)
    }

    /// An application's document start script: as it is for a rule that allows every origin, so
    /// that its declarations are the page's; otherwise in a block that only an allowed frame runs.
    public static func documentStartScript(_ source: String, rules: WebViewOriginRules) -> String {
        if rules.allowsAll { return source }
        return "if ((\(matcher))(\(rules.json))) {\n\(source)\n}\n"
    }

    /// The script that makes the listeners' objects in each allowed frame.
    public static func listenerScript(_ listeners: [Listener]) -> String {
        let definitions: [[String: Any]] = listeners.map { ["n": $0.name, "g": $0.serial, "r": $0.rules.fields] }
        return """
        (function () {
          var listeners = \(json(definitions));
          var match = \(matcher);
          var bind = Function.prototype.bind;
          var handlers = window.webkit && window.webkit.messageHandlers;
          var handler = handlers && handlers[\(json(handler))];
          try { delete window.webkit; } catch (e) {}
          if (!handler) return;
          var send = bind.call(handler.postMessage, handler);
          var later = bind.call(setTimeout, window);
          var token = String(Math.random()).slice(2) + "." + String(Date.now());
          var objects = {};
          var made = 0;
          function make(name, serial) {
            var onmessage = null, added = [];
            var object = {
              postMessage: function (message) {
                if (typeof message !== "string") throw new TypeError("postMessage takes a string");
                try { send({n: name, g: serial, t: token, d: message}); } catch (e) {}
              },
              addEventListener: function (type, listener) {
                if (type !== "message" || typeof listener !== "function") return;
                for (var i = 0; i < added.length; i++) if (added[i] === listener) return;
                added[added.length] = listener;
              },
              removeEventListener: function (type, listener) {
                if (type !== "message") return;
                for (var i = 0; i < added.length; i++) {
                  if (added[i] === listener) { added.splice(i, 1); return; }
                }
              }
            };
            Object.defineProperty(object, "onmessage", {
              get: function () { return onmessage; },
              set: function (value) { onmessage = typeof value === "function" ? value : null; },
              enumerable: true
            });
            window[name] = object;
            return {
              serial: serial,
              deliver: function (data) {
                var event = {data: data, ports: []};
                var targets = onmessage ? [onmessage] : [];
                for (var i = 0; i < added.length; i++) targets[targets.length] = added[i];
                for (var j = 0; j < targets.length; j++) {
                  try { targets[j].call(object, event); } catch (e) { later(function () { throw e; }); }
                }
              }
            };
          }
          for (var i = 0; i < listeners.length; i++) {
            if (!match(listeners[i].r)) continue;
            objects[listeners[i].n] = make(listeners[i].n, listeners[i].g);
            made++;
          }
          if (!made) return;
          var own = Object.prototype.hasOwnProperty;
          Object.defineProperty(window, \(json(dispatch)), {
            value: function (t, name, serial, data) {
              var object = t === token && own.call(objects, name) ? objects[name] : null;
              if (object && object.serial === serial) object.deliver(data);
            }
          });
        })();
        """
    }

    /// The script that hands an application's reply to the object that posted `post`, in its frame;
    /// it does nothing in a document that has gone since.
    public static func reply(to post: Post, message: String) -> String {
        "typeof window.\(dispatch) === \"function\" && window.\(dispatch)(\(json(post.token)), "
            + "\(json(post.name)), \(post.serial), \(json(message))); void 0;"
    }

    /// The page's check of its frame's origin against rules (`WebViewOriginRules.fields`), as
    /// `WebViewOrigin` and `WebViewOriginRules.allows` decide it.
    static let matcher = """
    function (rules) {
      var text = typeof self.origin === "string" ? self.origin : location.origin;
      var parts = /^([a-z][a-z0-9+.-]*):\\/\\/(\\[[^\\]]*\\]|[^\\/:]*)(?::([0-9]+))?$/i.exec(text);
      var scheme = parts ? parts[1].toLowerCase() : "";
      var host = parts ? parts[2].toLowerCase() : "";
      var port = parts && parts[3] ? parseInt(parts[3], 10) : -1;
      if (scheme.lastIndexOf("guest-", 0) === 0) {
        scheme = scheme.slice(6);
        if (scheme === "file") host = "";
      }
      if (port < 0) port = scheme === "https" ? 443 : scheme === "http" ? 80 : -1;
      for (var i = 0; i < rules.length; i++) {
        var rule = rules[i];
        if (rule.a) return true;
        if (!parts || rule.s !== scheme) continue;
        if (rule.h === undefined) return true;
        if (rule.p !== port) continue;
        if (rule.d ? host.length > rule.h.length && host.slice(host.length - rule.h.length - 1) === "." + rule.h
                   : host === rule.h) return true;
      }
      return false;
    }
    """

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return "null" }
        return text
    }
}

/// A frame's origin as an Android WebView names it, with the schemes the
/// guest serves (`WebViewMessage.guestSchemes`) taken back to the
/// application's own: `guest-https://a.example` is `https://a.example`, and
/// `guest-file://localhost` is `file://`.
public struct WebViewOrigin: Equatable, Sendable {
    public var scheme: String
    /// In lower case, an IPv6 literal in brackets and compressed; empty for file:.
    public var host: String
    /// The scheme's default for http and https; nil for another scheme without one.
    public var port: Int?

    /// The origin of a frame's security origin (`WKSecurityOrigin`); nil for an opaque one.
    public init?(protocol given: String, host: String, port: Int) {
        var scheme = given.lowercased()
        guard !scheme.isEmpty, scheme != "about", scheme != "data" else { return nil }
        var host = host.lowercased()
        if let literal = Self.ipv6(host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host) {
            host = literal
        }
        if scheme.hasPrefix("guest-") {
            scheme.removeFirst("guest-".count)
            if scheme == "file" { host = "" }
        }
        self.scheme = scheme
        self.host = host
        self.port = port > 0 ? port : Self.defaultPort(scheme)
    }

    /// The `sourceOrigin` of a message: "null" for file: and content: frames, as Android's.
    public var serialized: String {
        if scheme == "file" || scheme == "content" { return "null" }
        var text = "\(scheme)://\(host)"
        if let port, port != Self.defaultPort(scheme) { text += ":\(port)" }
        return text
    }

    static func defaultPort(_ scheme: String) -> Int? {
        switch scheme {
        case "https": 443
        case "http": 80
        default: nil
        }
    }

    /// An IPv6 literal as a URL writes it: in brackets, the longest run of zero groups compressed.
    static func ipv6(_ literal: some StringProtocol) -> String? {
        guard literal.contains(":") else { return nil }
        var address = in6_addr()
        guard inet_pton(AF_INET6, String(literal), &address) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &address) { Array($0) }
        let groups = (0..<8).map { Int(bytes[2 * $0]) << 8 | Int(bytes[2 * $0 + 1]) }
        var best = -1, bestLength = 1, index = 0
        while index < 8 {
            guard groups[index] == 0 else { index += 1; continue }
            var end = index
            while end < 8, groups[end] == 0 { end += 1 }
            if end - index > bestLength { best = index; bestLength = end - index }
            index = end
        }
        var text = "["
        index = 0
        while index < 8 {
            if index == best {
                text += index == 0 ? "::" : ":"
                index += bestLength
                continue
            }
            text += String(groups[index], radix: 16)
            if index < 7 { text += ":" }
            index += 1
        }
        return text + "]"
    }
}

/// The origins AndroidX WebKit's origin rules allow (`addWebMessageListener`,
/// `addDocumentStartJavaScript`), as Chromium's WebView reads them: `*` for
/// every origin; `scheme://` for every URL of a custom scheme; for http and
/// https, `scheme://host[:port]`, or `scheme://*.host[:port]` for the host's
/// subdomains only, on the scheme's port unless one is given. The guest
/// refuses an invalid rule before it sends it; one that arrives allows nothing.
public struct WebViewOriginRules: Equatable, Sendable {
    enum Rule: Equatable, Sendable {
        case any
        case scheme(String)
        case host(scheme: String, host: String, subdomains: Bool, port: Int)
    }

    let rules: [Rule]

    public init(_ rules: [String]) {
        self.rules = rules.compactMap(Self.rule)
    }

    public var allowsAll: Bool { rules.contains(.any) }

    /// Whether a frame of `origin` (nil for an opaque one) gets what the rules guard.
    public func allows(_ origin: WebViewOrigin?) -> Bool {
        for rule in rules {
            switch rule {
            case .any:
                return true
            case let .scheme(scheme):
                if origin?.scheme == scheme { return true }
            case let .host(scheme, host, subdomains, port):
                guard let origin, origin.scheme == scheme, origin.port == port else { continue }
                if subdomains ? origin.host.hasSuffix("." + host) : origin.host == host { return true }
            }
        }
        return false
    }

    /// The rules as the page's check (`WebViewInjection.matcher`) reads them.
    var fields: [[String: Any]] {
        rules.map { rule -> [String: Any] in
            switch rule {
            case .any: ["a": true]
            case let .scheme(scheme): ["s": scheme]
            case let .host(scheme, host, subdomains, port): ["s": scheme, "h": host, "d": subdomains, "p": port]
            }
        }
    }

    var json: String { WebViewInjection.json(fields) }

    static func rule(_ given: String) -> Rule? {
        let text = given.trimmingCharacters(in: .whitespaces)
        if text == "*" { return .any }
        guard let separator = text.range(of: "://") else { return nil }
        let scheme = text[..<separator.lowerBound].lowercased()
        guard let first = scheme.first, first.isASCII, first.isLetter,
              scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) })
        else { return nil }
        var rest = text[separator.upperBound...]
        guard scheme == "http" || scheme == "https" else { return rest.isEmpty ? .scheme(scheme) : nil }
        let subdomains = rest.hasPrefix("*.")
        if subdomains { rest = rest.dropFirst(2) }
        let host: String
        var port: Substring?
        if rest.hasPrefix("[") {
            guard !subdomains, let close = rest.firstIndex(of: "]"),
                  let literal = WebViewOrigin.ipv6(rest[rest.index(after: rest.startIndex)..<close])
            else { return nil }
            host = literal
            let after = rest[rest.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { return nil }
                port = after.dropFirst()
            }
        } else {
            let colon = rest.firstIndex(of: ":")
            let name = colon.map { rest[..<$0] } ?? rest
            guard !name.isEmpty,
                  name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) })
            else { return nil }
            host = name.lowercased()
            if subdomains, host.allSatisfy({ $0.isNumber || $0 == "." }) { return nil }
            if let colon { port = rest[rest.index(after: colon)...] }
        }
        var number = scheme == "https" ? 443 : 80
        if let port {
            guard (1...5).contains(port.count), port.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(port), value <= 65535
            else { return nil }
            number = value
        }
        return .host(scheme: scheme, host: host, subdomains: subdomains, port: number)
    }
}
