// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import JavaScriptCore
import Testing

@testable import AndariumCore

/// AndroidX WebKit's document start scripts and message listeners in the
/// device's web view: the origin rules as Chromium's WebView reads them, a
/// frame's origin as Android names it, and the scripts in a page of a given
/// origin, which make the objects, post, take replies and guard the
/// application's scripts.
struct WebViewInjectionTests {
    /// A frame whose `self.origin` is `origin`, with the device's message handler.
    private final class Frame {
        let context = JSContext()!
        var posts: [WebViewInjection.Post] = []
        var errors: [String] = []

        init(origin: String, handler: Bool = true) {
            context.exceptionHandler = { [unowned self] _, error in self.errors.append(error?.toString() ?? "") }
            context.evaluateScript("""
            var window = this, self = this;
            self.origin = \(WebViewInjection.json(origin));
            var location = {origin: self.origin};
            var timeouts = [];
            var setTimeout = function (run) { timeouts.push(run); };
            """)
            guard handler else { return }
            context.evaluateScript("window.webkit = {messageHandlers: {\(WebViewInjection.handler): {}}};")
            let post: @convention(block) (JSValue) -> Void = { [unowned self] value in
                if let post = WebViewInjection.post(value.toObject() as Any) { self.posts.append(post) }
            }
            context.objectForKeyedSubscript("webkit").objectForKeyedSubscript("messageHandlers")
                .objectForKeyedSubscript(WebViewInjection.handler).setObject(post, forKeyedSubscript: "postMessage" as NSString)
        }

        @discardableResult
        func run(_ script: String) -> JSValue {
            context.evaluateScript(script)
        }

        func string(_ script: String) -> String {
            run(script).toString()
        }
    }

    private func listeners(_ rules: [String: [String]]) -> [WebViewInjection.Listener] {
        rules.keys.sorted().enumerated().map { index, name in
            WebViewInjection.Listener(name: name, rules: WebViewOriginRules(rules[name]!), serial: index + 1)
        }
    }

    // MARK: Origin rules

    @Test func rulesReadAsChromiumsWebViewReadsThem() {
        typealias Rule = WebViewOriginRules.Rule
        let rule = WebViewOriginRules.rule
        #expect(rule("*") == .any)
        #expect(rule("https://www.example.com") == Rule.host(scheme: "https", host: "www.example.com", subdomains: false, port: 443))
        #expect(rule("HTTP://Example.ORG") == Rule.host(scheme: "http", host: "example.org", subdomains: false, port: 80))
        #expect(rule("https://foobar.com:8080") == Rule.host(scheme: "https", host: "foobar.com", subdomains: false, port: 8080))
        #expect(rule("https://*.example.com") == Rule.host(scheme: "https", host: "example.com", subdomains: true, port: 443))
        #expect(rule("https://*.example.com:8080") == Rule.host(scheme: "https", host: "example.com", subdomains: true, port: 8080))
        #expect(rule("https://127.0.0.1") == Rule.host(scheme: "https", host: "127.0.0.1", subdomains: false, port: 443))
        #expect(rule("https://[::1]") == Rule.host(scheme: "https", host: "[::1]", subdomains: false, port: 443))
        #expect(rule("https://[0:0::1]") == Rule.host(scheme: "https", host: "[::1]", subdomains: false, port: 443))
        #expect(rule("https://[::1]:99") == Rule.host(scheme: "https", host: "[::1]", subdomains: false, port: 99))
        #expect(rule("my-app-scheme://") == .scheme("my-app-scheme"))
        #expect(rule(" https://example.org ") == Rule.host(scheme: "https", host: "example.org", subdomains: false, port: 443))
        for invalid in ["", "example.org", "https://", "https://example.org/", "https://ex*ample.org", "https://*.",
                        "https://*.127.0.0.1", "https://*.[::1]", "https://[::1", "https://[::g]", "my-app://host",
                        "https://example.org:", "https://example.org:65536", "https://example.org:80:80",
                        "https://user@example.org", "1http://example.org", "://example.org", "**"] {
            #expect(rule(invalid) == nil, "\(invalid)")
        }
    }

    @Test func aFramesOriginIsTheOneTheApplicationGaveIt() {
        let page = WebViewOrigin(protocol: "https", host: "Example.org", port: 0)
        #expect(page == WebViewOrigin(protocol: "https", host: "example.org", port: 443))
        #expect(page?.serialized == "https://example.org")
        #expect(WebViewOrigin(protocol: "http", host: "127.0.0.1", port: 8765)?.serialized == "http://127.0.0.1:8765")
        let served = WebViewOrigin(protocol: "guest-https", host: "appassets.androidplatform.net", port: 0)
        #expect(served?.scheme == "https")
        #expect(served?.port == 443)
        #expect(served?.serialized == "https://appassets.androidplatform.net")
        let asset = WebViewOrigin(protocol: "guest-file", host: "localhost", port: 0)
        #expect(asset?.scheme == "file")
        #expect(asset?.host == "")
        #expect(asset?.serialized == "null")
        #expect(WebViewOrigin(protocol: "guest-content", host: "org.example.files", port: 0)?.serialized == "null")
        #expect(WebViewOrigin(protocol: "https", host: "::1", port: 0)?.host == "[::1]")
        #expect(WebViewOrigin(protocol: "https", host: "[2001:db8:0:0:1:0:0:1]", port: 0)?.host == "[2001:db8::1:0:0:1]")
        #expect(WebViewOrigin(protocol: "", host: "", port: 0) == nil)
        #expect(WebViewOrigin(protocol: "about", host: "", port: 0) == nil)
        #expect(WebViewOrigin(protocol: "data", host: "", port: 0) == nil)
    }

    @Test func rulesAllowTheirOriginsOnly() {
        func allows(_ rules: [String], _ scheme: String, _ host: String, _ port: Int = 0) -> Bool {
            WebViewOriginRules(rules).allows(WebViewOrigin(protocol: scheme, host: host, port: port))
        }
        #expect(allows(["*"], "https", "example.org"))
        #expect(WebViewOriginRules(["*"]).allows(nil))
        #expect(!WebViewOriginRules(["https://example.org"]).allows(nil))
        #expect(allows(["https://example.org"], "https", "example.org"))
        #expect(allows(["https://example.org:443"], "https", "example.org", 443))
        #expect(!allows(["https://example.org"], "http", "example.org"))
        #expect(!allows(["https://example.org"], "https", "example.org", 8443))
        #expect(!allows(["https://example.org"], "https", "www.example.org"))
        #expect(allows(["https://*.example.org"], "https", "a.b.example.org"))
        #expect(!allows(["https://*.example.org"], "https", "example.org"))
        #expect(!allows(["https://*.example.org"], "https", "badexample.org"))
        #expect(allows(["https://[::1]"], "https", "[0:0::1]"))
        #expect(allows(["https://appassets.androidplatform.net"], "guest-https", "appassets.androidplatform.net"))
        #expect(allows(["file://"], "guest-file", "localhost"))
        #expect(allows(["my-app://"], "my-app", "anything"))
        #expect(!allows([], "https", "example.org"))
        #expect(!allows(["https://example.org/"], "https", "example.org"))
        #expect(allows(["https://example.org/", "https://example.org"], "https", "example.org"))
    }

    /// The page's check decides as the device's does, for each origin and rule.
    @Test func thePageChecksOriginsAsTheDeviceDoes() {
        let origins: [(String, String, String, Int)] = [
            ("https://example.org", "https", "example.org", 0),
            ("https://example.org:8443", "https", "example.org", 8443),
            ("http://example.org", "http", "example.org", 0),
            ("https://a.example.org", "https", "a.example.org", 0),
            ("https://example.org.evil.test", "https", "example.org.evil.test", 0),
            ("https://[::1]", "https", "[::1]", 0),
            ("guest-https://appassets.androidplatform.net", "guest-https", "appassets.androidplatform.net", 0),
            ("guest-file://localhost", "guest-file", "localhost", 0),
            ("my-app://host", "my-app", "host", 0),
            ("null", "", "", 0),
        ]
        let rules = ["*", "https://example.org", "https://*.example.org", "https://example.org:8443",
                     "http://example.org", "https://[::1]", "https://appassets.androidplatform.net", "file://",
                     "my-app://", "https://other.test"]
        for (text, scheme, host, port) in origins {
            let frame = Frame(origin: text)
            for rule in rules {
                let parsed = WebViewOriginRules([rule])
                let device = parsed.allows(WebViewOrigin(protocol: scheme, host: host, port: port))
                let page = frame.run("(\(WebViewInjection.matcher))(\(parsed.json))").toBool()
                #expect(page == device, "\(text) under \(rule)")
            }
        }
    }

    // MARK: Message listeners

    @Test func theObjectsAreInAllowedFramesOnly() {
        let script = WebViewInjection.listenerScript(listeners(["Mine": ["https://example.org"], "Any": ["*"]]))
        let allowed = Frame(origin: "https://example.org")
        allowed.run(script)
        #expect(allowed.string("typeof Mine + ' ' + typeof Any") == "object object")
        let other = Frame(origin: "https://other.test")
        other.run(script)
        #expect(other.string("typeof Mine + ' ' + typeof Any") == "undefined object")
        let opaque = Frame(origin: "null")
        opaque.run(script)
        #expect(opaque.string("typeof Mine + ' ' + typeof Any") == "undefined object")
        let served = Frame(origin: "guest-https://example.org")
        served.run(script)
        #expect(served.string("typeof Mine") == "object")
        #expect(allowed.errors.isEmpty && other.errors.isEmpty && opaque.errors.isEmpty && served.errors.isEmpty)
    }

    @Test func aPostReachesTheDeviceAndThePageSeesNoWebKit() {
        let frame = Frame(origin: "https://example.org")
        frame.run(WebViewInjection.listenerScript(listeners(["Bridge2": ["*"]])))
        #expect(frame.string("typeof window.webkit") == "undefined")
        frame.run("Bridge2.postMessage('ping 你好'); Bridge2.postMessage('')")
        #expect(frame.posts.map(\.name) == ["Bridge2", "Bridge2"])
        #expect(frame.posts.map(\.message) == ["ping 你好", ""])
        #expect(frame.posts.map(\.serial) == [1, 1])
        #expect(frame.posts[0].token == frame.posts[1].token)
        #expect(frame.string("(function () { try { Bridge2.postMessage(1); return 'posted'; } catch (e) { return e.name; } })()")
            == "TypeError")
        #expect(frame.posts.count == 2)
    }

    @Test func eachDocumentHasItsOwnToken() {
        let script = WebViewInjection.listenerScript(listeners(["B": ["*"]]))
        let first = Frame(origin: "https://example.org"), second = Frame(origin: "https://example.org")
        first.run(script)
        second.run(script)
        first.run("B.postMessage('a')")
        second.run("B.postMessage('b')")
        #expect(first.posts.first?.token != second.posts.first?.token)
        // A reply for another document does nothing here.
        second.run("var got = []; B.onmessage = function (event) { got.push(event.data); };")
        second.run(WebViewInjection.reply(to: first.posts[0], message: "elsewhere"))
        #expect(second.string("got.length") == "0")
    }

    @Test func aReplyReachesOnmessageAndTheListeners() throws {
        let frame = Frame(origin: "https://example.org")
        frame.run(WebViewInjection.listenerScript(listeners(["Bridge2": ["*"]])))
        frame.run("""
        var got = [];
        Bridge2.onmessage = function (event) { got.push('on:' + event.data + ':' + event.ports.length + ':' + (this === Bridge2)); };
        var listener = function (event) { got.push('listener:' + event.data); };
        Bridge2.addEventListener('message', listener);
        Bridge2.addEventListener('message', listener);
        Bridge2.addEventListener('other', function () { got.push('other'); });
        Bridge2.postMessage('ping');
        """)
        let post = try #require(frame.posts.first)
        frame.run(WebViewInjection.reply(to: post, message: "pong:ping"))
        #expect(frame.string("got.join('|')") == "on:pong:ping:0:true|listener:pong:ping")
        frame.run("got = []; Bridge2.removeEventListener('message', listener); Bridge2.onmessage = 'not a function';")
        #expect(frame.string("String(Bridge2.onmessage)") == "null")
        frame.run(WebViewInjection.reply(to: post, message: "again"))
        #expect(frame.string("got.length") == "0")
        // A reply for an earlier listener of the same name does nothing.
        frame.run("Bridge2.onmessage = function (event) { got.push(event.data); };")
        var stale = post
        stale.serial = 99
        frame.run(WebViewInjection.reply(to: stale, message: "stale"))
        #expect(frame.string("got.length") == "0")
        frame.run(WebViewInjection.reply(to: post, message: "\"quoted\"\n\u{2028}"))
        #expect(frame.string("got[0]") == "\"quoted\"\n\u{2028}")
    }

    @Test func aListenerThatThrowsLeavesTheOthersAndReportsLater() throws {
        let frame = Frame(origin: "https://example.org")
        frame.run(WebViewInjection.listenerScript(listeners(["B": ["*"]])))
        frame.run("""
        var got = [];
        B.onmessage = function () { throw new Error('boom'); };
        B.addEventListener('message', function (event) { got.push(event.data); });
        B.postMessage('x');
        """)
        frame.run(WebViewInjection.reply(to: try #require(frame.posts.first), message: "y"))
        #expect(frame.string("got.join()") == "y")
        #expect(frame.errors.isEmpty)
        frame.run("timeouts.forEach(function (run) { run(); })")
        #expect(frame.errors.count == 1)
    }

    @Test func withoutTheDevicesHandlerThereAreNoObjects() {
        let frame = Frame(origin: "https://example.org", handler: false)
        frame.run(WebViewInjection.listenerScript(listeners(["B": ["*"]])))
        #expect(frame.string("typeof B") == "undefined")
        #expect(frame.errors.isEmpty)
    }

    @Test func aPostThatIsNotOneIsRefused() {
        #expect(WebViewInjection.post("text") == nil)
        #expect(WebViewInjection.post(["n": "B", "g": 1, "t": "t"]) == nil)
        #expect(WebViewInjection.post(["n": "B", "g": 1, "t": "t", "d": 2]) == nil)
        #expect(WebViewInjection.post(["n": "B", "g": 1, "t": "t", "d": "m"])
            == .init(name: "B", serial: 1, token: "t", message: "m"))
    }

    // MARK: Document start scripts

    @Test func aScriptForEveryOriginIsTheApplicationsOwn() {
        let source = "let started = location.origin;"
        #expect(WebViewInjection.documentStartScript(source, rules: WebViewOriginRules(["https://a.test", "*"])) == source)
        let frame = Frame(origin: "https://example.org")
        frame.run(WebViewInjection.documentStartScript(source, rules: WebViewOriginRules(["*"])))
        #expect(frame.string("started") == "https://example.org")
    }

    @Test func aScriptRunsInAllowedFramesOnlyAndDeclaresThePagesNames() {
        let source = "var started = location.origin; function declared() { return 'yes'; } // to the end of its line"
        let script = WebViewInjection.documentStartScript(source, rules: WebViewOriginRules(["https://*.example.org"]))
        let allowed = Frame(origin: "https://www.example.org")
        allowed.run(script)
        #expect(allowed.string("started + ' ' + declared()") == "https://www.example.org yes")
        let other = Frame(origin: "https://example.org")
        other.run(script)
        #expect(other.string("typeof started + ' ' + typeof declared") == "undefined undefined")
        #expect(allowed.errors.isEmpty && other.errors.isEmpty)
        let none = Frame(origin: "https://www.example.org")
        none.run(WebViewInjection.documentStartScript(source, rules: WebViewOriginRules([])))
        #expect(none.string("typeof started") == "undefined")
    }

    @Test func theObjectsComeBeforeTheScripts() throws {
        let frame = Frame(origin: "https://example.org")
        frame.run(WebViewInjection.listenerScript(listeners(["B": ["https://example.org"]])))
        frame.run(WebViewInjection.documentStartScript("B.postMessage('from the start');",
                                                       rules: WebViewOriginRules(["https://example.org"])))
        #expect(try #require(frame.posts.first).message == "from the start")
    }
}
