// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import Andarium

/// The pictures the host gives Android's captures (`GuestCapture`), drawn on a
/// real guest's screen. Runs only when the launch asks:
///
///     TEST_RUNNER_ANDARIUM_CAPTURE_TESTS=1 TEST_RUNNER_ANDARIUM_START=normal \
///         xcodebuild test -scheme Andarium -destination 'platform=iOS Simulator,id=DEVICE' \
///         -only-testing:AndariumTests/CaptureGuestTests
///
/// It waits for the native Home's region to show, then draws Home's picture at
/// the panel's size and at half of it, and the picture over the display with a
/// keyboard and with the card for a screen of the device's own, and prints how
/// long each took. Nothing here goes through the guest: the guest's end of the
/// stream is SurfaceFlinger's, which `run_android_capture.py` checks.
/// `aWebViewsWebGLCanvasIsInItsPicture` needs no guest: a web view of its own
/// draws a WebGL canvas, and its picture must hold the canvas.
@MainActor
@Suite(.serialized)
struct CaptureGuestTests {
    nonisolated private static var enabled: Bool { ProcessInfo.processInfo.environment["ANDARIUM_CAPTURE_TESTS"] == "1" }

    private func findScreen(in view: UIView) -> GuestMetalView? {
        if let screen = view as? GuestMetalView { return screen }
        for child in view.subviews {
            if let found = findScreen(in: child) { return found }
        }
        return nil
    }

    /// The guest's screen and Home's region once Home shows (up to 15 minutes).
    private func homeShown() async throws -> (GuestMetalView, UInt32, CGSize) {
        let deadline = ContinuousClock.now + .seconds(15 * 60)
        while ContinuousClock.now < deadline {
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            if let screen = windows.lazy.compactMap({ self.findScreen(in: $0) }).first,
               let launcher = NativeLauncher.current, case let region = launcher.home.region,
               let layer = screen.displayLayers.first(where: { Int($0.id) == region }),
               screen.shownView(forRegion: layer.id) != nil, let display = screen.guestScreenRect {
                // The panel in guest pixels: the region's frame is in them, and the screen's rectangle is the panel.
                let scale = layer.rect.width / max(screen.viewRect(forGuestPixels: layer.rect)?.width ?? 1, 1)
                return (screen, layer.id, CGSize(width: (display.width * scale).rounded(),
                                                 height: (display.height * scale).rounded()))
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw CancellationError()
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private func lit(_ tile: CaptureProtocol.Tile) -> Double {
        tile.pixels.withUnsafeBytes { bytes in
            var count = 0
            var index = 3
            while index < bytes.count {
                if bytes[index] > 0 { count += 1 }
                index += 4 * 17
            }
            return Double(count) / Double(max(bytes.count / (4 * 17), 1))
        }
    }

    private func draw(_ capture: GuestCapture, _ request: CaptureProtocol.Request, _ name: String)
        -> CaptureProtocol.Answer
    {
        let start = ContinuousClock.now
        let answer = capture.draw(request)
        print("capture \(name) \(request.width)x\(request.height): \(String(format: "%.1f", milliseconds(ContinuousClock.now - start))) ms")
        return answer
    }

    @Test(.enabled(if: enabled)) func aWebViewsWebGLCanvasIsInItsPicture() async throws {
        let window = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow })
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        window.addSubview(web)
        defer { web.removeFromSuperview() }
        let page = "<meta name=viewport content='width=device-width'><style>body{margin:0}</style>"
            + "<canvas id=c width=200 height=200 style='width:200px;height:200px'></canvas><script>"
            + "var g=document.getElementById('c').getContext('webgl');"
            + "if(g){g.clearColor(0,1,0,1);g.clear(g.COLOR_BUFFER_BIT)}document.title=g?'drawn':'no webgl'</script>"
        web.loadHTMLString(page, baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(30)
        while web.title != "drawn" && web.title != "no webgl" && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        try #require(web.title == "drawn", "the page drew its canvas: \(web.title ?? "nothing")")
        try await Task.sleep(for: .seconds(1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: format).image { _ in
            _ = web.drawHierarchy(in: CGRect(x: 0, y: 0, width: 200, height: 200), afterScreenUpdates: false)
        }
        let cg = try #require(image.cgImage)
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try #require(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: -100, y: -100, width: 200, height: 200))
        print("webgl canvas centre in the picture: \(pixel)")
        #expect(pixel[1] > 200 && pixel[0] < 60 && pixel[2] < 60, "the WebGL canvas is in the picture: \(pixel)")
    }

    @Test(.enabled(if: enabled)) func homesPictureIsDrawnAtTheSizeAsked() async throws {
        let (screen, region, panel) = try await homeShown()
        let capture = GuestCapture(screen: { screen }, keyboard: { nil })
        capture.update(running: false, active: true)
        let layer = try #require(screen.displayLayers.first { $0.id == region })
        for (factor, name) in [(1.0, "home full"), (0.5, "home half"), (1.0, "home full again")] {
            let width = Int((layer.rect.width * factor).rounded()), height = Int((layer.rect.height * factor).rounded())
            let request = CaptureProtocol.Request(id: 1, kind: .region(region), width: width, height: height,
                                                  displayWidth: Int(panel.width), displayHeight: Int(panel.height))
            guard case let .picture(tiles) = draw(capture, request, name), let tile = tiles.first else {
                Issue.record("\(name): no picture")
                continue
            }
            #expect(tiles.count == 1 && tile.x == 0 && tile.y == 0 && tile.width == width && tile.height == height)
            #expect(lit(tile) > 0.9, "Home's picture covers its region: \(lit(tile))")
        }
        let none = capture.draw(CaptureProtocol.Request(id: 2, kind: .region(region &+ 1000), width: 10, height: 10,
                                                        displayWidth: Int(panel.width), displayHeight: Int(panel.height)))
        #expect(none == .none, "a region with no view has no picture")
        capture.update(running: false, active: false)
        #expect(capture.draw(CaptureProtocol.Request(id: 3, kind: .region(region), width: 10, height: 10,
                                                     displayWidth: 10, displayHeight: 10)) == .unavailable,
                "an inactive host does not draw")
    }

    @Test(.enabled(if: enabled)) func overTheDisplayGoTheKeyboardAndTheCard() async throws {
        let (screen, _, panel) = try await homeShown()
        let request = CaptureProtocol.Request(id: 4, kind: .top, width: Int(panel.width), height: Int(panel.height),
                                              displayWidth: Int(panel.width), displayHeight: Int(panel.height))
        let plain = GuestCapture(screen: { screen }, keyboard: { nil })
        plain.update(running: false, active: true)
        switch draw(plain, request, "top plain") {
        case let .picture(tiles): print("top plain: \(tiles.map { "\($0.x),\($0.y) \($0.width)x\($0.height)" })")
        case let other: print("top plain: \(other)")
        }

        let bounds = screen.bounds
        let keys = CGRect(x: bounds.minX, y: bounds.maxY - bounds.height * 0.35, width: bounds.width,
                          height: bounds.height * 0.35)
        let typing = GuestCapture(screen: { screen }, keyboard: { keys })
        typing.update(running: false, active: true)
        guard case let .picture(tiles) = draw(typing, request, "top keyboard"), let tile = tiles.last else {
            Issue.record("no keyboard in the picture over the display")
            return
        }
        #expect(tile.y + tile.height == request.height, "the keyboard reaches the bottom")
        #expect(Double(tile.height) >= Double(request.height) * 0.34, "the keyboard is as tall as the device's")

        let cover = UIViewController()
        cover.view.backgroundColor = .clear
        cover.modalPresentationStyle = .overFullScreen
        let top = try #require(BugReportSharing.topViewController())
        top.present(cover, animated: false)
        defer { cover.dismiss(animated: false) }
        HostScreens.opened(cover, as: .camera)
        #expect(HostScreens.current == .camera)
        guard case let .picture(cardTiles) = draw(plain, request, "top card"), let card = cardTiles.first else {
            Issue.record("no card in the picture over the display")
            return
        }
        let middle = (x: request.width / 2, y: request.height / 2)
        #expect(card.x < middle.x && card.x + card.width > middle.x && card.y < middle.y
                    && card.y + card.height > middle.y, "the card lies over the display's middle")
        cover.dismiss(animated: false)
        try await Task.sleep(for: .milliseconds(500))
        #expect(HostScreens.current == nil, "a dismissed screen has no card")
    }
}
