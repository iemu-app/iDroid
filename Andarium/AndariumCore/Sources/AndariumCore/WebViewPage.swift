// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the device runs in a page for the Android WebView's APIs that WebKit
/// has no counterpart of: the console, message channels, finding text and
/// what a long press was on. All but the console run in an isolated world, so
/// the page sees neither their functions nor their handlers; the console has
/// to replace the page's own `console` methods.
public enum WebViewPage {
    /// The script message handler (page world) the console script posts through.
    public static let consoleHandler = "idroidConsole"
    /// The script message handler (isolated world) the channels' ends post through.
    public static let portHandler = "idroidPort"
    /// For the pages of the guest's files (`guest-file:`): a script names a
    /// file by the application's URL, `file:///…`, which WebKit does not load
    /// for them, and reads its URL back as that. What the page's own markup
    /// names the guest has already changed. `requests` is whether the page
    /// may request files itself (XMLHttpRequest, fetch).
    public static func fileScript(requests: Bool) -> String {
        """
        (function (requests) {
          if (location.protocol !== 'guest-file:') return;
          var device = 'guest-file://localhost/';
          var named = /^\\s*file:\\/\\/(?:localhost)?\\//i;
          var markup = /((?:\\b(?:src|href|poster|data)\\s*=|\\burl\\()\\s*(?:["']|&quot;)?\\s*)file:\\/\\/(?:localhost)?\\//gi;
          var names = {src: 1, href: 1, poster: 1, data: 1};
          function out(v) {
            if (v instanceof URL) v = v.href;
            return typeof v === 'string' ? v.replace(named, device) : v;
          }
          function back(v) {
            return typeof v === 'string' && v.lastIndexOf(device, 0) === 0 ? 'file:///' + v.slice(device.length) : v;
          }
          function text(v) { return typeof v === 'string' ? v.replace(markup, '$1' + device) : v; }
          function plain(v) { return typeof v === 'string' ? v.split(device).join('file:///') : v; }
          function property(type, name, set, get) {
            var proto = window[type] && window[type].prototype;
            var d = proto && Object.getOwnPropertyDescriptor(proto, name);
            if (!d || !d.configurable || !d.get) return;
            Object.defineProperty(proto, name, {
              configurable: true, enumerable: d.enumerable,
              get: function () { return get(d.get.call(this)); },
              set: d.set && function (v) { d.set.call(this, set(v)); }
            });
          }
          function method(target, name, wrap) {
            var original = target && target[name];
            if (typeof original !== 'function') return;
            var d = Object.getOwnPropertyDescriptor(target, name);
            if (d && !d.configurable) return;
            Object.defineProperty(target, name, {
              configurable: true, writable: true, enumerable: !d || d.enumerable, value: wrap(original)
            });
          }
          ['Image', 'Script', 'Media', 'Source', 'IFrame', 'Embed', 'Track', 'Input'].forEach(function (type) {
            property('HTML' + type + 'Element', 'src', out, back);
          });
          property('HTMLImageElement', 'currentSrc', out, back);
          property('HTMLMediaElement', 'currentSrc', out, back);
          property('HTMLVideoElement', 'poster', out, back);
          property('HTMLObjectElement', 'data', out, back);
          property('HTMLLinkElement', 'href', out, back);
          property('HTMLAnchorElement', 'href', out, back);
          property('XMLHttpRequest', 'responseURL', out, back);
          property('Document', 'URL', out, back);
          property('Document', 'documentURI', out, back);
          property('Element', 'innerHTML', text, plain);
          property('Element', 'outerHTML', text, plain);
          property('CSSStyleDeclaration', 'cssText', text, plain);
          property('CSSStyleDeclaration', 'background', text, plain);
          property('CSSStyleDeclaration', 'backgroundImage', text, plain);
          method(CSSStyleDeclaration.prototype, 'setProperty', function (original) {
            return function (name, value) {
              return original.apply(this, [name, text(value)].concat([].slice.call(arguments, 2)));
            };
          });
          method(Element.prototype, 'setAttribute', function (original) {
            return function (name, value) {
              var key = String(name).toLowerCase();
              return original.call(this, name, names[key] ? out(value) : key === 'style' ? text(value) : value);
            };
          });
          method(Element.prototype, 'getAttribute', function (original) {
            return function (name) {
              var value = original.call(this, name);
              return names[String(name).toLowerCase()] ? back(value) : value;
            };
          });
          method(Element.prototype, 'insertAdjacentHTML', function (original) {
            return function (where, html) { return original.call(this, where, text(html)); };
          });
          ['write', 'writeln'].forEach(function (name) {
            method(Document.prototype, name, function (original) {
              return function () { return original.apply(this, [].map.call(arguments, text)); };
            });
          });
          // A page that may request no files asks WebKit for the application's URL, which it refuses.
          function request(url) {
            var asked = out(url);
            if (requests) return asked;
            try {
              return new URL(asked, document.baseURI).protocol === 'guest-file:' ? 'file:///' : asked;
            } catch (e) {
              return asked;
            }
          }
          method(XMLHttpRequest.prototype, 'open', function (original) {
            return function (verb, url) {
              return original.apply(this, [verb, request(url)].concat([].slice.call(arguments, 2)));
            };
          });
          method(window, 'fetch', function (original) {
            return function (input, init) {
              return original.call(window, input instanceof Request ? input : request(input), init);
            };
          });
        })(\(requests));
        """
    }

    /// The size in CSS pixels of text a page gives none, where the application sets no other.
    public static let defaultFontSize = 16

    /// Text of `size` CSS pixels where a page gives none (`setDefaultFontSize`): a rule that any of the
    /// page's own wins over, ahead of its first element.
    public static func fontSizeScript(_ size: Int) -> String {
        """
        (function () {
          var root = document.documentElement;
          if (!root) return;
          var style = document.createElement('style');
          style.textContent = ':where(html) { font-size: \(size)px; }';
          root.insertBefore(style, root.firstChild);
        })();
        """
    }

    /// Reports `console` messages and uncaught errors, with the source and line
    /// of the call. It must run before the listeners' script, which may remove
    /// `window.webkit`; it keeps the handler.
    public static let consoleScript = """
    (function () {
      var handlers = window.webkit && window.webkit.messageHandlers;
      var post = handlers && handlers.\(consoleHandler);
      if (!post) return;
      function source() {
        var lines = String((new Error()).stack || '').split('\\n');
        var match = /@(.*):(\\d+):\\d+$/.exec(lines[2] || '');
        return match ? [match[1], Number(match[2])] : [location.href, 0];
      }
      function text(values) {
        return Array.prototype.map.call(values, function (value) {
          try { return String(value); } catch (e) { return ''; }
        }).join(' ');
      }
      var levels = {log: 'log', info: 'log', debug: 'debug', warn: 'warn', error: 'error'};
      Object.keys(levels).forEach(function (name) {
        var original = console[name];
        if (typeof original !== 'function') return;
        console[name] = function () {
          try {
            var where = source();
            post.postMessage({level: levels[name], message: text(arguments), source: where[0], line: where[1]});
          } catch (e) {}
          return original.apply(this, arguments);
        };
      });
      window.addEventListener('error', function (event) {
        try {
          post.postMessage({level: 'error', message: 'Uncaught ' + (event.message || String(event.error)),
                            source: event.filename || location.href, line: event.lineno || 0});
        } catch (e) {}
      });
    })();
    """

    /// Whether two URLs of one document differ in nothing but the fragment.
    /// Chromium's WebView ends such a navigation with onPageFinished, without
    /// an onPageStarted; a `pushState` to another URL has neither.
    public static func onlyFragmentDiffers(_ old: String, _ new: String) -> Bool {
        func document(_ url: String) -> Substring { url.prefix { $0 != "#" } }
        return old != new && document(old) == document(new)
    }

    /// A console message the console script posted: level, text, source, line.
    public static func consoleMessage(_ body: Any) -> (level: String, message: String, source: String, line: Int)? {
        guard let fields = body as? [String: Any], let level = fields["level"] as? String,
              ["log", "debug", "warn", "error"].contains(level) else { return nil }
        return (level, fields["message"] as? String ?? "", fields["source"] as? String ?? "",
                (fields["line"] as? NSNumber)?.intValue ?? 0)
    }

    /// The function body (`callAsyncJavaScript`, isolated world) that makes a
    /// channel for each of `ports`, the application's ends, keeps its end in
    /// the isolated world and hands the other to the page. Shared by a
    /// message to the window and one on a channel.
    private static let channels = """
    var ends = window.__idroidPorts || (window.__idroidPorts = {});
    function channel(name) {
      var made = new MessageChannel();
      ends[name] = made.port1;
      made.port1.onmessage = function (event) {
        window.webkit.messageHandlers.\(portHandler).postMessage({port: name, message: String(event.data)});
      };
      return made.port2;
    }
    """

    /// Delivers `message` to the main frame's window as Android's
    /// `postWebMessage` does: a MessageEvent with an empty origin, for a page
    /// of `origin` only unless it is `*` or empty. Arguments: `message`,
    /// `origin`, `ports`. Answers whether the page took it.
    public static let postToFrame = channels + """
    if (origin !== '*' && origin !== '' && origin.replace(/\\/$/, '') !== location.origin) return false;
    window.dispatchEvent(new MessageEvent('message', {data: message, origin: '', ports: ports.map(channel)}));
    return true;
    """

    /// Posts `message` on the application's end `port`, with new channels for
    /// `ports`. Answers whether the end is still there.
    public static let postToPort = channels + """
    var end = ends[port];
    if (!end) return false;
    end.postMessage(message, ports.map(channel));
    return true;
    """

    /// Closes the application's end `port`.
    public static let closePort = """
    var ends = window.__idroidPorts || {};
    if (ends[port]) { ends[port].close(); delete ends[port]; }
    return true;
    """

    /// A message the page posted on its end of a channel: the application's end and the text.
    public static func portMessage(_ body: Any) -> (port: String, message: String)? {
        guard let fields = body as? [String: Any], let port = fields["port"] as? String else { return nil }
        return (port, fields["message"] as? String ?? "")
    }

    /// Finds text in the page (isolated world): `op` is `find` (with `text`),
    /// `next` (with `forward`) or `clear`. The matches are highlighted with the
    /// CSS Custom Highlight API, which leaves the document's nodes alone, and
    /// the active one is scrolled into view. Answers `[active, count]`.
    public static let find = """
    var state = window.__idroidFind || (window.__idroidFind = {ranges: [], active: -1});
    var registry = window.CSS && CSS.highlights;
    if (!state.sheet && document.adoptedStyleSheets) {
      state.sheet = new CSSStyleSheet();
      state.sheet.replaceSync('::highlight(idroid-find){background-color:#ffff00;color:#000}' +
                              '::highlight(idroid-find-active){background-color:#ff9632;color:#000}');
      document.adoptedStyleSheets = document.adoptedStyleSheets.concat([state.sheet]);
    }
    if (op === 'find') {
      state.ranges = [];
      state.active = -1;
      var needle = String(text || '').toLowerCase();
      if (needle) {
        var walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_TEXT, {
          acceptNode: function (node) {
            var parent = node.parentElement;
            if (!parent || /^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE)$/.test(parent.tagName)) return NodeFilter.FILTER_REJECT;
            return NodeFilter.FILTER_ACCEPT;
          }
        });
        var node;
        while ((node = walker.nextNode()) && state.ranges.length < 1000) {
          var haystack = node.nodeValue.toLowerCase();
          for (var at = haystack.indexOf(needle); at >= 0 && state.ranges.length < 1000;
               at = haystack.indexOf(needle, at + needle.length)) {
            var range = document.createRange();
            range.setStart(node, at);
            range.setEnd(node, at + needle.length);
            if (range.getClientRects().length) state.ranges.push(range);
          }
        }
        if (state.ranges.length) state.active = 0;
      }
    } else if (op === 'next' && state.ranges.length) {
      state.active = (state.active + (forward ? 1 : -1) + state.ranges.length) % state.ranges.length;
    } else if (op === 'clear') {
      state.ranges = [];
      state.active = -1;
    }
    if (registry && window.Highlight) {
      if (state.ranges.length) registry.set('idroid-find', new Highlight(...state.ranges));
      else registry.delete('idroid-find');
      if (state.active >= 0) registry.set('idroid-find-active', new Highlight(state.ranges[state.active]));
      else registry.delete('idroid-find-active');
    }
    var shown = state.ranges[state.active];
    if (shown && shown.startContainer.parentElement) {
      shown.startContainer.parentElement.scrollIntoView({block: 'center', inline: 'nearest'});
    }
    return [state.active, state.ranges.length];
    """

    /// Remembers what each touch began on (isolated world, at document start),
    /// for the Android WebView's hit test of a long press.
    public static let touchScript = """
    (function () {
      if (window.__idroidTouch !== undefined) return;
      window.__idroidTouch = null;
      document.addEventListener('touchstart', function (event) {
        var target = event.target && event.target.closest ? event.target : null;
        var link = target && target.closest('a[href]');
        var image = target && target.closest('img');
        var edit = target && target.closest('input, textarea, [contenteditable=""], [contenteditable="true"]');
        window.__idroidTouch = {
          href: link ? link.href : '',
          title: link ? (link.title || link.textContent || '').trim().slice(0, 256) : '',
          src: image ? (image.currentSrc || image.src || '') : '',
          edit: !!edit
        };
      }, {capture: true, passive: true});
    })();
    """

    /// What the last touch began on (`touchScript`), as the isolated world answers it.
    public static let touched = "return window.__idroidTouch || null;"

    // WebView.HitTestResult's types.
    public static let hitUnknown = 0
    public static let hitImage = 5
    public static let hitAnchor = 7
    public static let hitImageAnchor = 8
    public static let hitEditText = 9

    /// The hit test result of a long press on what `touched` answered, with
    /// the link WebKit reports for it: type and extra (Android's), href, src and title.
    public static func hitTest(_ touched: Any?, link: URL?) -> (type: Int, extra: String, href: String, src: String,
                                                               title: String) {
        let fields = touched as? [String: Any] ?? [:]
        var href = fields["href"] as? String ?? ""
        if href.isEmpty, let link { href = link.absoluteString }
        let src = fields["src"] as? String ?? ""
        let title = fields["title"] as? String ?? ""
        if !src.isEmpty, !href.isEmpty { return (hitImageAnchor, src, href, src, title) }
        if !src.isEmpty { return (hitImage, src, "", src, "") }
        if !href.isEmpty { return (hitAnchor, href, href, "", title) }
        if fields["edit"] as? Bool == true { return (hitEditText, "", "", "", "") }
        return (hitUnknown, "", "", "", "")
    }

    // SslError's codes.
    public static let sslNotYetValid = 0
    public static let sslExpired = 1
    public static let sslHostMismatch = 2
    public static let sslUntrusted = 3

    /// Android's SslError code for a trust evaluation's error (`SecTrustEvaluateWithError`).
    public static func sslError(_ status: Int) -> Int {
        switch status {
        case -67818: return sslExpired // errSecCertificateExpired
        case -67819: return sslNotYetValid // errSecCertificateNotValidYet
        case -67602: return sslHostMismatch // errSecHostNameMismatch
        default: return sslUntrusted
        }
    }

    /// The media type of a response as its server sent it, which Android
    /// reports: Foundation's `mimeType` may be one it guessed from the name
    /// instead (`application/macbinary` for a `.bin` sent as
    /// `application/octet-stream`).
    public static func mediaType(_ response: URLResponse) -> String {
        mediaType(contentType: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"),
                  guessed: response.mimeType)
    }

    public static func mediaType(contentType: String?, guessed: String?) -> String {
        let type = contentType?.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        return type.isEmpty ? guessed ?? "" : type
    }

    /// The reason phrase Android's WebResourceResponse needs (never empty) for an HTTP status.
    public static func reasonPhrase(_ status: Int) -> String {
        let phrases = [400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden",
                       404: "Not Found", 405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required",
                       408: "Request Timeout", 409: "Conflict", 410: "Gone", 411: "Length Required",
                       412: "Precondition Failed", 413: "Content Too Large", 414: "URI Too Long",
                       415: "Unsupported Media Type", 416: "Range Not Satisfiable", 417: "Expectation Failed",
                       418: "I'm a teapot", 421: "Misdirected Request", 422: "Unprocessable Content", 423: "Locked",
                       424: "Failed Dependency", 425: "Too Early", 426: "Upgrade Required", 428: "Precondition Required",
                       429: "Too Many Requests", 431: "Request Header Fields Too Large",
                       451: "Unavailable For Legal Reasons", 500: "Internal Server Error", 501: "Not Implemented",
                       502: "Bad Gateway", 503: "Service Unavailable", 504: "Gateway Timeout",
                       505: "HTTP Version Not Supported", 506: "Variant Also Negotiates", 507: "Insufficient Storage",
                       508: "Loop Detected", 510: "Not Extended", 511: "Network Authentication Required"]
        return phrases[status] ?? (status >= 500 ? "Server Error" : "Client Error")
    }
}
