// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The back gesture over the device's web views: the bands an Android
// WebView reports, and which touches go to the guest's touchscreen as well.
struct WebViewTouchCopiesTests {
    private func decode(_ header: String) throws -> HostServicesMessage {
        try HostServicesMessage.decode(header: Data(header.utf8), body: Data())
    }

    @Test func theGuestsBandsAreReadAsItWritesThem() throws {
        #expect(try decode(#"{"t":"webview.edges","id":65536,"left":63,"right":1107}"#)
            == .webView(.edges(id: 65536, bands: .init(left: 63, right: 1107))))
        // A side the guest leaves out, or one it cannot have, has no band.
        #expect(try decode(#"{"t":"webview.edges","id":65536,"left":63}"#)
            == .webView(.edges(id: 65536, bands: .init(left: 63, right: 0))))
        #expect(try decode(#"{"t":"webview.edges","id":65536,"left":-5,"right":12.5}"#)
            == .webView(.edges(id: 65536, bands: .init(left: 0, right: 0))))
        #expect(try decode(#"{"t":"webview.edges","id":65536,"left":-5,"right":99999999}"#)
            == .webView(.edges(id: 65536, bands: .init(left: 0, right: WebViewBackBands.largestEdge))))
        #expect(throws: HostServicesMessage.Failure.malformed) { try decode(#"{"t":"webview.edges","left":63}"#) }
    }

    @Test func aBandHoldsTheTouchesThatStartInIt() {
        let bands = WebViewBackBands(left: 63, right: 1107)
        #expect(bands.contains(x: 0))
        #expect(bands.contains(x: 62.9))
        #expect(!bands.contains(x: 63))
        #expect(!bands.contains(x: 585))
        #expect(!bands.contains(x: 1106.9))
        #expect(bands.contains(x: 1107))
        #expect(bands.contains(x: 1169))
        #expect(!bands.contains(x: .nan))
        #expect(!bands.contains(x: -1))
        // One side alone: a window along one edge of the display.
        #expect(WebViewBackBands(left: 0, right: 1107).contains(x: 1150))
        #expect(!WebViewBackBands(left: 0, right: 1107).contains(x: 0))
        #expect(!WebViewBackBands(left: 63, right: 0).contains(x: 1150))
        #expect(!WebViewBackBands.none.contains(x: 0))
        #expect(WebViewBackBands.none.isEmpty)
    }

    @Test func onlyAGuestThatTakesCopiesGetsThem() {
        var copies = WebViewTouchCopies()
        copies.update(0x10000, .init(left: 63, right: 1107))
        #expect(!copies.copies(0x10000, x: 10))
        copies.offered = true
        #expect(copies.copies(0x10000, x: 10))
        #expect(copies.copies(0x10000, x: 1160))
        #expect(!copies.copies(0x10000, x: 585))
    }

    @Test func eachWebViewHasTheBandsItReported() {
        var copies = WebViewTouchCopies(offered: true)
        // Nothing before a WebView reports, nor on a region that is no web view's.
        #expect(!copies.copies(0x10000, x: 10))
        #expect(!copies.copies(0xC000, x: 10))
        // Split screen: the left window's WebView has the left band, the right window's the right one.
        copies.update(0x10000, .init(left: 63, right: 0))
        copies.update(0x10001, .init(left: 0, right: 1107))
        #expect(copies.copies(0x10000, x: 10))
        #expect(!copies.copies(0x10001, x: 10))
        #expect(copies.copies(0x10001, x: 1160))
        // Three-button navigation, and a WebView that went.
        copies.update(0x10000, .none)
        #expect(copies.bands(of: 0x10000) == nil)
        #expect(!copies.copies(0x10000, x: 10))
        copies.remove(0x10001)
        #expect(!copies.copies(0x10001, x: 1160))
    }
}
