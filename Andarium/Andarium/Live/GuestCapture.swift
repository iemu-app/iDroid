// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import UIKit
import os

private nonisolated struct CaptureConnector: GuestStreamOpener {
    func openStream() throws -> Int32 {
        let descriptor = kernarium_runtime_loader_connect_vsock(CaptureProtocol.port, 250)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: -descriptor) ?? .EIO) }
        return descriptor
    }
}

/// The pictures Android's captures take of what the device draws itself
/// (`CaptureStream`, vsock 5566): a screenshot, a screen recording or a
/// mirroring display asks, and only then, for the view under a display-layer
/// region (native Home, a web view), drawn from what is on screen, and for
/// what lies over the guest's display: the native launcher's views
/// (`LauncherOverlayView`, a tablet's dock out over an app) without an app's
/// opening or closing motion, a
/// drawing of a keyboard where the device's keyboard types into Android, and
/// a card where a screen of the device's own that Android opened covers it
/// (`HostScreens`). Andarium's own controls and the system's are never in a
/// picture.
///
/// A guest without the stream refuses the connection, and nothing is asked
/// of a host that does not connect. While Andarium is not active it answers
/// that it cannot draw.
@MainActor
final class GuestCapture {
    private static let log = Logger(subsystem: "app.iemu.idroid", category: "capture")
    private let screen: () -> GuestMetalView?
    private let keyboard: () -> CGRect?
    private var stream: CaptureStream?
    private var active = false

    /// `keyboard` is the device keyboard's frame in the screen view's points
    /// while it types into Android.
    init(screen: @escaping () -> GuestMetalView?, keyboard: @escaping () -> CGRect?) {
        self.screen = screen
        self.keyboard = keyboard
    }

    func update(running: Bool, active: Bool) {
        self.active = active
        if running, stream == nil {
            let stream = CaptureStream(opener: CaptureConnector()) { [weak self] request, done in
                Task { @MainActor [weak self] in done(self?.draw(request) ?? .unavailable) }
            }
            self.stream = stream
            stream.start()
        } else if !running, let stream {
            stream.stop()
            self.stream = nil
        }
    }

    /// The answer to `request`, drawn now.
    func draw(_ request: CaptureProtocol.Request) -> CaptureProtocol.Answer {
        guard active, let screen = screen(), screen.window != nil else { return .unavailable }
        let start = ContinuousClock.now
        let answer: CaptureProtocol.Answer
        switch request.kind {
        case let .region(id): answer = region(id, request, screen)
        case .top: answer = top(request, screen)
        }
        let elapsed = (ContinuousClock.now - start).components
        let milliseconds = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
        Self.log.info(
            "capture \(String(describing: request.kind), privacy: .public) \(request.width)x\(request.height) drawn in \(milliseconds, format: .fixed(precision: 1)) ms")
        return answer
    }

    /// The view under the region as the screen shows it, scaled to the
    /// picture.
    private func region(_ id: UInt32, _ request: CaptureProtocol.Request, _ screen: GuestMetalView)
        -> CaptureProtocol.Answer
    {
        guard let view = screen.shownView(forRegion: id), view.window != nil, !view.isHidden else { return .none }
        var drawn = false
        let pixels = Self.render(width: request.width, height: request.height) { _ in
            drawn = view.drawHierarchy(
                in: CGRect(x: 0, y: 0, width: request.width, height: request.height), afterScreenUpdates: false)
        }
        guard drawn, let pixels else { return .unavailable }
        return .picture([.init(x: 0, y: 0, width: request.width, height: request.height, pixels: pixels)])
    }

    /// Everything the device draws over the guest's display that a capture
    /// shows, as one transparent picture of the display, sent as the part
    /// that holds anything.
    private func top(_ request: CaptureProtocol.Request, _ screen: GuestMetalView) -> CaptureProtocol.Answer {
        guard let display = screen.guestScreenRect else { return .unavailable }
        let canvas = CaptureCanvas(display: display, width: request.width, height: request.height)
        // The launcher's views over the display, in their order: the overlay's
        // (without an app's motion) and a tablet's dock out over an app.
        let launcher = screen.subviews.filter { view in
            (view is LauncherOverlayView || view is LauncherFloatingDock) && !view.isHidden && view.alpha > 0
        }.flatMap { view in
            view is LauncherOverlayView
                ? view.subviews.filter { !($0 is LauncherMotionView) && !$0.isHidden && $0.alpha > 0 } : [view]
        }
        let keys = keyboard().map { $0.intersection(display) }.flatMap { $0.isEmpty ? nil : $0 }
        let card = HostScreens.current
        guard !launcher.isEmpty || keys != nil || card != nil else { return .none }
        let traits = screen.traitCollection
        guard let pixels = Self.render(width: request.width, height: request.height, draw: { context in
            context.scaleBy(x: canvas.scale.width, y: canvas.scale.height)
            context.translateBy(x: -display.minX, y: -display.minY)
            for view in launcher {
                view.drawHierarchy(in: screen.convert(view.bounds, from: view), afterScreenUpdates: false)
            }
            if let keys { Self.drawKeyboard(in: keys, traits: traits) }
            if let card { Self.drawCard(card, over: display, traits: traits) }
        }) else { return .unavailable }
        return pixels.withUnsafeBytes { bytes in
            guard let drawn = CapturePixels.drawnBounds(bytes, width: request.width, height: request.height) else {
                return .none
            }
            return .picture([.init(x: drawn.x, y: drawn.y, width: drawn.width, height: drawn.height,
                                   pixels: CapturePixels.crop(bytes, width: request.width, drawn))])
        }
    }

    /// Draws into a fresh transparent RGBA picture, alpha premultiplied,
    /// with UIKit's coordinates: the origin at the top left, one unit a
    /// pixel.
    private static func render(width: Int, height: Int, draw: (CGContext) -> Void) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(context)
        draw(context)
        UIGraphicsPopContext()
        return Data(bytes: bytes, count: width * height * 4)
    }

    /// A keyboard of keys in the current appearance where the device's own
    /// keyboard, drawn by the system where no capture reaches, covers
    /// Android's input method.
    private static func drawKeyboard(in frame: CGRect, traits: UITraitCollection) {
        let dark = traits.userInterfaceStyle == .dark
        let background = dark ? UIColor(white: 0.17, alpha: 1) : UIColor(red: 0.82, green: 0.83, blue: 0.85, alpha: 1)
        let letter = dark ? UIColor(white: 0.42, alpha: 1) : .white
        let function = dark ? UIColor(white: 0.27, alpha: 1) : UIColor(red: 0.67, green: 0.70, blue: 0.74, alpha: 1)
        background.setFill()
        UIRectFill(frame)
        for key in KeyboardSketch.keys(in: frame.size) {
            let rect = key.frame.offsetBy(dx: frame.minX, dy: frame.minY)
            (key.key == .function ? function : letter).setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: min(rect.height, rect.width) * 0.16).fill()
        }
    }

    /// The card that stands for a screen of the device's own covering the
    /// guest's display.
    private static func drawCard(_ screen: HostScreen, over display: CGRect, traits: UITraitCollection) {
        let frame = HostScreen.cardFrame(in: display)
        UIColor.secondarySystemBackground.resolvedColor(with: traits).setFill()
        UIBezierPath(roundedRect: frame, cornerRadius: frame.height * 0.2).fill()
        let label = UIColor.label.resolvedColor(with: traits)
        let symbol = switch screen {
        case .quickLook: "eye"
        case .camera: "camera"
        case .photos: "photo.on.rectangle"
        }
        let side = frame.height * 0.3
        if let image = UIImage(systemName: symbol)?.withTintColor(label, renderingMode: .alwaysOriginal) {
            let size = image.size.width > 0 ? CGSize(width: side * image.size.width / image.size.height, height: side)
                : .zero
            image.draw(in: CGRect(x: frame.midX - size.width / 2, y: frame.minY + frame.height * 0.16,
                                  width: size.width, height: size.height))
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let text = NSAttributedString(string: screen.cardText, attributes: [
            .font: UIFont.systemFont(ofSize: frame.height * 0.15, weight: .semibold),
            .foregroundColor: label,
            .paragraphStyle: paragraph,
        ])
        text.draw(in: CGRect(x: frame.minX + frame.width * 0.06, y: frame.minY + frame.height * 0.55,
                             width: frame.width * 0.88, height: frame.height * 0.4))
    }
}

/// The screens of the device's own that the guest opened (Quick Look, the
/// camera, the photo picker), for the card a capture shows in their place
/// while one is up.
@MainActor
enum HostScreens {
    private final class Shown {
        weak var controller: UIViewController?
        let screen: HostScreen
        init(_ controller: UIViewController, _ screen: HostScreen) {
            self.controller = controller
            self.screen = screen
        }
    }

    private static var shown: [Shown] = []

    static func opened(_ controller: UIViewController, as screen: HostScreen) {
        shown.removeAll { $0.controller == nil }
        shown.append(Shown(controller, screen))
    }

    /// The newest one still presented.
    static var current: HostScreen? {
        shown.removeAll { $0.controller == nil }
        return shown.last { entry in
            guard let controller = entry.controller else { return false }
            return controller.presentingViewController != nil && !controller.isBeingDismissed
        }?.screen
    }
}
