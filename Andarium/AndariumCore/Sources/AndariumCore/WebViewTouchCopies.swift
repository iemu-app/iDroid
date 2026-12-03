// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Where Android's back gesture starts across the guest's display, as an
/// Android WebView's window sees it (`webview.edges`): a touch whose x, in
/// the display's pixels, is below `left` or at least `right` starts in one
/// of SystemUI's back gesture bands. A side without a band is 0: three-button
/// navigation, a window away from that edge.
public struct WebViewBackBands: Equatable, Sendable {
    /// The largest edge a band may have, past any display's width.
    public static let largestEdge = 1 << 16

    public var left: Int
    public var right: Int

    public init(left: Int, right: Int) {
        self.left = min(max(left, 0), Self.largestEdge)
        self.right = min(max(right, 0), Self.largestEdge)
    }

    public static let none = WebViewBackBands(left: 0, right: 0)

    public var isEmpty: Bool { left == 0 && right == 0 }

    /// Whether a touch that starts at `x` starts in a band.
    public func contains(x: Double) -> Bool {
        guard x.isFinite, x >= 0 else { return false }
        return x < Double(left) || (right > 0 && x >= Double(right))
    }
}

/// Which touches over the device's web views reach the guest's touchscreen
/// as well. A web view keeps every touch it takes; one that starts in the
/// back gesture bands its Android WebView last reported goes to the guest
/// too, from its start to its end, so that SystemUI's back gesture sees it.
/// Android's WebView takes that copy and drops it. Only a guest that names
/// `webview.edges` gets copies.
public struct WebViewTouchCopies: Equatable, Sendable {
    /// Whether the guest takes copies (`webview.edges` in its `hello`).
    public var offered = false
    private var bands: [Int: WebViewBackBands] = [:]

    public init(offered: Bool = false) {
        self.offered = offered
    }

    /// The bands web view `id`'s Android WebView reported last.
    public func bands(of id: Int) -> WebViewBackBands? {
        bands[id]
    }

    public mutating func update(_ id: Int, _ reported: WebViewBackBands) {
        bands[id] = reported.isEmpty ? nil : reported
    }

    /// Web view `id` went.
    public mutating func remove(_ id: Int) {
        bands[id] = nil
    }

    /// Whether a touch that begins at `x`, in the display's pixels, on web
    /// view `id` goes to the guest's touchscreen too.
    public func copies(_ id: Int, x: Double) -> Bool {
        offered && (bands[id]?.contains(x: x) ?? false)
    }
}
