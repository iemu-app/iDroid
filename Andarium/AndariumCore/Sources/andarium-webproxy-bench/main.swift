// SPDX-License-Identifier: GPL-2.0-or-later

// A measurement-only tool: macOS WebKit loads a page directly and through
// AndariumCore's web proxy (`WebProxyServer`, which leaves every request to
// the network), in ABBA rounds, each load with a new data store, and prints
// each load's time to `didFinish`, the medians and the host's load average.
// `--cold` starts a new proxy, with a new URL session, for every proxied
// load; without it one proxy serves the run, as in the application. It needs
// network access and is never linked into the application.
//
// usage: andarium-webproxy-bench [--url URL] [--rounds N] [--cold]

#if os(macOS)
import AndariumCore
import AppKit
import Foundation
import Network
import WebKit

private final class Pass: WebProxyHandler, @unchecked Sendable {
    func answer(_ request: WebProxyRequest) async -> WebProxyAnswer? { nil }
    func proceed(_ request: WebProxyRequest, certificate: Data, error: Int) async -> Bool { false }
}

@MainActor
private final class Load: NSObject, WKNavigationDelegate {
    let key: WebProxyKey?
    var done: CheckedContinuation<Bool, Never>?

    init(key: WebProxyKey?) {
        self.key = key
    }

    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if let key, let trust = challenge.protectionSpace.serverTrust, key.carries(trust) {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: any Error) { finish(false) }

    func finish(_ loaded: Bool) {
        done?.resume(returning: loaded)
        done = nil
    }
}

@MainActor
private func load(_ url: URL, proxy: WebProxyServer?, window: NSWindow) async -> Double? {
    let store = WKWebsiteDataStore.nonPersistent()
    if let proxy { store.proxyConfigurations = [proxy.configuration(uid: 0)] }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = store
    let view = WKWebView(frame: window.contentLayoutRect, configuration: configuration)
    let delegate = Load(key: proxy?.key)
    view.navigationDelegate = delegate
    window.contentView = view
    let start = ContinuousClock.now
    let loaded = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
        delegate.done = done
        view.load(URLRequest(url: url))
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            delegate.finish(false)
        }
    }
    let elapsed = ContinuousClock.now - start
    window.contentView = nil
    guard loaded else { return nil }
    return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
}

@MainActor
private func run() async -> Int32 {
    var url = URL(string: "https://en.wikipedia.org/wiki/Taiwan")!
    var rounds = 6
    var cold = false
    var arguments = CommandLine.arguments.dropFirst().makeIterator()
    while let argument = arguments.next() {
        switch argument {
        case "--url": guard let value = arguments.next().flatMap(URL.init(string:)) else { return 2 }; url = value
        case "--rounds": guard let value = arguments.next().flatMap(Int.init) else { return 2 }; rounds = value
        case "--cold": cold = true
        default: print("usage: andarium-webproxy-bench [--url URL] [--rounds N] [--cold]"); return 2
        }
    }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 844), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.orderFront(nil)
    let handler = Pass()
    func started() async -> WebProxyServer? {
        guard let key = try? WebProxyKey() else { return nil }
        let server = WebProxyServer(key: key, credential: WebProxyCredential(), handler: handler)
        return (try? await server.start()) != nil ? server : nil
    }
    var shared = cold ? nil : await started()
    var times: [Bool: [Double]] = [false: [], true: []]
    for round in 0..<rounds {
        for proxied in [false, true, true, false] {
            var proxy: WebProxyServer?
            if proxied {
                if cold { shared?.stop(); shared = await started() }
                proxy = shared
                guard proxy != nil else { return 1 }
            }
            let time = await load(url, proxy: proxy, window: window)
            print("round \(round) \(proxied ? "proxy " : "direct") \(time.map { String(format: "%.3f s", $0) } ?? "failed")")
            if let time { times[proxied]?.append(time) }
        }
    }
    shared?.stop()
    for proxied in [false, true] {
        let sorted = (times[proxied] ?? []).sorted()
        let median = sorted.isEmpty ? 0 : sorted.count % 2 == 1 ? sorted[sorted.count / 2]
            : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        print("\(proxied ? "proxy " : "direct") n=\(sorted.count) median=\(String(format: "%.3f", median)) s")
    }
    var load = [Double](repeating: 0, count: 3)
    getloadavg(&load, 3)
    print(String(format: "load average %.2f %.2f %.2f", load[0], load[1], load[2]))
    return 0
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
Task { @MainActor in exit(await run()) }
application.run()
#else
print("andarium-webproxy-bench runs on macOS")
#endif
