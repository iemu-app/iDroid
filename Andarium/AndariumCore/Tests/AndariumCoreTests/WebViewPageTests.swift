// SPDX-License-Identifier: GPL-2.0-or-later

@testable import AndariumCore
import XCTest

final class WebViewPageTests: XCTestCase {
    func testHitTestPrefersAnImageInALink() {
        let touched: [String: Any] = ["href": "https://example.org/", "src": "https://example.org/a.png",
                                      "title": "Example", "edit": false]
        let hit = WebViewPage.hitTest(touched, link: nil)
        XCTAssertEqual(hit.type, WebViewPage.hitImageAnchor)
        XCTAssertEqual(hit.extra, "https://example.org/a.png")
        XCTAssertEqual(hit.href, "https://example.org/")
        XCTAssertEqual(hit.title, "Example")
    }

    func testHitTestTakesWebKitsLinkWhenTheTouchMissedIt() {
        let hit = WebViewPage.hitTest(nil, link: URL(string: "https://example.org/next"))
        XCTAssertEqual(hit.type, WebViewPage.hitAnchor)
        XCTAssertEqual(hit.extra, "https://example.org/next")
    }

    func testHitTestOfAnImageAndOfAField() {
        XCTAssertEqual(WebViewPage.hitTest(["src": "data:image/png;base64,AA"], link: nil).type, WebViewPage.hitImage)
        XCTAssertEqual(WebViewPage.hitTest(["edit": true], link: nil).type, WebViewPage.hitEditText)
        XCTAssertEqual(WebViewPage.hitTest([:], link: nil).type, WebViewPage.hitUnknown)
    }

    func testSslErrorsFollowTheTrustEvaluation() {
        XCTAssertEqual(WebViewPage.sslError(-67818), WebViewPage.sslExpired)
        XCTAssertEqual(WebViewPage.sslError(-67819), WebViewPage.sslNotYetValid)
        XCTAssertEqual(WebViewPage.sslError(-67602), WebViewPage.sslHostMismatch)
        XCTAssertEqual(WebViewPage.sslError(-67843), WebViewPage.sslUntrusted)
    }

    func testDefaultFontSizeGivesWayToThePage() {
        // Of no specificity, and ahead of the page's own style.
        let script = WebViewPage.fontSizeScript(20)
        XCTAssertTrue(script.contains(":where(html) { font-size: 20px; }"))
        XCTAssertTrue(script.contains("insertBefore(style, root.firstChild)"))
    }

    func testReasonPhrasesAreNeverEmpty() {
        XCTAssertEqual(WebViewPage.reasonPhrase(404), "Not Found")
        XCTAssertEqual(WebViewPage.reasonPhrase(499), "Client Error")
        XCTAssertEqual(WebViewPage.reasonPhrase(599), "Server Error")
    }

    func testTheMediaTypeIsTheOneTheServerSent() {
        XCTAssertEqual(WebViewPage.mediaType(contentType: "Application/Octet-Stream; charset=binary",
                                             guessed: "application/macbinary"), "application/octet-stream")
        XCTAssertEqual(WebViewPage.mediaType(contentType: nil, guessed: "image/png"), "image/png")
        XCTAssertEqual(WebViewPage.mediaType(contentType: " ; x=1", guessed: nil), "")
        let response = HTTPURLResponse(url: URL(string: "https://a.test/f.bin")!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/octet-stream"])!
        XCTAssertEqual(WebViewPage.mediaType(response), "application/octet-stream")
    }

    func testConsoleMessagesNeedAKnownLevel() {
        let message = WebViewPage.consoleMessage(["level": "warn", "message": "注意", "source": "a.js",
                                                  "line": NSNumber(value: 3)])
        XCTAssertEqual(message?.level, "warn")
        XCTAssertEqual(message?.message, "注意")
        XCTAssertEqual(message?.line, 3)
        XCTAssertNil(WebViewPage.consoleMessage(["level": "trace", "message": "x"]))
        XCTAssertNil(WebViewPage.consoleMessage("text"))
    }

    func testAFragmentAloneIsToldFromAnotherURL() {
        let page = "https://a.test/consent?x=1"
        XCTAssertTrue(WebViewPage.onlyFragmentDiffers(page, page + "#close"))
        XCTAssertTrue(WebViewPage.onlyFragmentDiffers(page + "#a", page + "#b#c"))
        XCTAssertTrue(WebViewPage.onlyFragmentDiffers(page + "#a", page))
        XCTAssertFalse(WebViewPage.onlyFragmentDiffers(page, page))
        XCTAssertFalse(WebViewPage.onlyFragmentDiffers(page, "https://a.test/consent?x=2#close"))
        XCTAssertFalse(WebViewPage.onlyFragmentDiffers(page, "https://a.test/pushed"))
    }

    func testPortMessagesNameTheirEnd() {
        XCTAssertEqual(WebViewPage.portMessage(["port": "a1", "message": "hi"])?.port, "a1")
        XCTAssertNil(WebViewPage.portMessage(["message": "hi"]))
    }
}
