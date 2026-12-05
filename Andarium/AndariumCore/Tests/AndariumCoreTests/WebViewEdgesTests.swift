// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The back gesture's bands an Android WebView reports.
struct WebViewEdgesTests {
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
}
