// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// The app's mark drawn live, as the iDroid Emu icon draws it: the cube's white
/// strokes and the dot of its "i" (`AppMarkGeometry`, written by
/// `scripts/app-icon.py`). A lit dot is mint with a ring around it; an unlit
/// one is dim, and a guest that stopped unexpectedly shows a red one.
struct AppMark: View {
    var lit: Bool
    var width: CGFloat = 150
    /// A red dot for a guest that stopped unexpectedly.
    var fault = false
    /// Draws the icon's navy square behind the mark. Without it the mark is
    /// cropped to its strokes and stands on whatever is behind it.
    var tile = true

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        Canvas { context, size in
            let box = tile ? CGRect(x: 0, y: 0, width: AppMarkGeometry.canvas, height: AppMarkGeometry.canvas)
                : Self.strokeBounds
            let scale = size.width / box.width
            let place = CGAffineTransform(scaleX: scale, y: scale).translatedBy(x: -box.minX, y: -box.minY)
            if tile {
                let square = Path(roundedRect: CGRect(origin: .zero, size: size),
                                  cornerRadius: size.width * Self.cornerRatio, style: .continuous)
                context.fill(square, with: .color(dark ? .iconNavyDark : .iconNavy))
                if dark {
                    // The deeper navy of the dark appearance needs an edge on a black screen.
                    context.stroke(square.strokedPath(StrokeStyle(lineWidth: 1)), with: .color(.white.opacity(0.14)))
                }
            }
            context.stroke(Self.strokes.applying(place), with: .color(.white),
                           style: StrokeStyle(lineWidth: AppMarkGeometry.stroke * scale, lineCap: .round, lineJoin: .round))

            let centre = AppMarkGeometry.dotCenter.applying(place)
            let radius = AppMarkGeometry.dotRadius * scale
            let dot = CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
            let colour: Color = fault ? Self.faultRed : lit ? .iconMint : .white.opacity(0.32)
            if lit || fault {
                let ring = dot.insetBy(dx: -radius * 0.62, dy: -radius * 0.62)
                context.stroke(Path(ellipseIn: ring), with: .color(colour.opacity(0.4)), lineWidth: radius * 0.3)
            }
            context.fill(Path(ellipseIn: dot), with: .color(colour))
        }
        .frame(width: width, height: width * (tile ? 1 : Self.strokeBounds.height / Self.strokeBounds.width))
        .accessibilityHidden(true)
    }

    /// iOS's app-icon corner, as a share of the side.
    private static let cornerRatio: CGFloat = 0.2237
    private static let faultRed = Color(hex: 0xFF5A5F)

    private static let strokes: Path = {
        var path = Path()
        for segment in AppMarkGeometry.strokes {
            switch segment {
            case .move(let point): path.move(to: point)
            case .line(let point): path.addLine(to: point)
            case .curve(let control1, let control2, let point):
                path.addCurve(to: point, control1: control1, control2: control2)
            case .close: path.closeSubpath()
            }
        }
        return path
    }()

    /// The strokes' extent, their width included, and the dot's ring.
    private static let strokeBounds: CGRect = strokes.boundingRect
        .insetBy(dx: -AppMarkGeometry.stroke / 2, dy: -AppMarkGeometry.stroke / 2)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    /// The icon's colours: its background, the dark appearance's, and the dot.
    static let iconNavy = Color(hex: AppMarkGeometry.navy)
    static let iconNavyDark = Color(hex: AppMarkGeometry.navyDark)
    static let iconMint = Color(hex: AppMarkGeometry.mint)
}
