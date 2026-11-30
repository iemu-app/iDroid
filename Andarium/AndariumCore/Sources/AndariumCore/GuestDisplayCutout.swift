// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// What Android is told of the screen under a guest display that covers it:
/// the display cutout's bounding rectangles, the sensor housing's shape and the
/// screen's corner radii, in guest pixels, for one display size. Android
/// applies the shape while its built-in display has exactly that size, and no
/// shape at any other size: a window that does not fill the screen has no
/// cutout.
///
/// - The housing's rectangle reaches from its screen edge to the inset iOS
///   keeps on that edge (the safe area's top beside an island or a notch), so
///   Android's status bar, whose height is at least the cutout's, is as tall
///   as iOS's and its icons keep to either side of the island.
/// - The home indicator's inset is a cutout along the bottom edge, so Android's
///   content keeps clear of it whatever bar Android draws there.
public struct GuestScreenShape: Equatable, Sendable {
    /// A rectangle of whole guest pixels.
    public struct Rect: Equatable, Sendable {
        public var left: Int
        public var top: Int
        public var right: Int
        public var bottom: Int

        public init(left: Int, top: Int, right: Int, bottom: Int) {
            self.left = left
            self.top = top
            self.right = right
            self.bottom = bottom
        }

        var isEmpty: Bool { right <= left || bottom <= top }
        var text: String { "\(left),\(top),\(right),\(bottom)" }
    }

    public var width: Int
    public var height: Int
    /// The cutout's bounding rectangle on each edge, nil where it has none.
    public var left: Rect?
    public var top: Rect?
    public var right: Rect?
    public var bottom: Rect?
    /// The sensor housing and the radius of its corners that touch no edge of
    /// the display; Android draws the cutout's path from them.
    public var housing: Rect?
    public var housingRadius: Int
    /// Top left, top right, bottom right, bottom left.
    public var corners: [Int]

    /// Whether the shape gives Android anything: a cutout or a rounded corner.
    public var hasContent: Bool {
        [left, top, right, bottom, housing].contains { $0.map { !$0.isEmpty } ?? false }
            || corners.contains { $0 > 0 }
    }

    /// The entry as the boot argument carries it: `<width>x<height>`, then
    /// `/T`, `/B`, `/L` and `/R` with a bounding rectangle each (left, top,
    /// right, bottom), `/H` with the housing and its radius, and `/C` with the
    /// four corner radii. Only digits and the letters, commas, slashes and an
    /// `x`: Android's init drops a boot argument whose value holds an `=`.
    public var text: String {
        var text = "\(width)x\(height)"
        for (letter, rect) in [("T", top), ("B", bottom), ("L", left), ("R", right)] {
            if let rect, !rect.isEmpty { text += "/\(letter)\(rect.text)" }
        }
        if let housing, !housing.isEmpty { text += "/H\(housing.text),\(housingRadius)" }
        if corners.contains(where: { $0 > 0 }) { text += "/C" + corners.map(String.init).joined(separator: ",") }
        return text
    }
}

/// The value of the boot argument (`androidboot.kernarium.display_cutout`)
/// that gives Android the shape of each screen a guest display can cover.
public enum GuestDisplayCutout {
    /// The longest value the runtime passes; the kernel command line holds 4
    /// KiB for everything.
    public static let maximumLength = 512

    /// The shapes of `screens` at `scale`, the factor of guest pixels to a
    /// point. A screen whose interface stays upright while the guest turns its
    /// own display (an iPhone's, the folding iPhone's cover) has one, in
    /// portrait, which Android turns with its display. A screen whose interface
    /// turns, which the host follows by resizing the guest (an iPad's, the
    /// folding iPhone's inner display), has one for each shape of the display,
    /// with its home indicator at the bottom of both; its housing, if any, is
    /// left out, since which side it is on after a turn is not in the size.
    public static func shapes(of screens: [ScreenShape], scale: Double) -> [GuestScreenShape] {
        guard scale.isFinite, scale > 0 else { return [] }
        var shapes: [GuestScreenShape] = []
        for screen in screens {
            if let upright = shape(screen, scale: scale, withHousing: !screen.interfaceTurns) {
                shapes.append(upright)
            }
            if screen.interfaceTurns, let turned = shape(screen.turned, scale: scale, withHousing: false) {
                shapes.append(turned)
            }
        }
        // A shape with nothing in it is no shape, and two screens of one size
        // would leave Android two shapes to choose from: the first is kept.
        var seen = Set<String>()
        return shapes.filter { $0.hasContent && seen.insert("\($0.width)x\($0.height)").inserted }
    }

    /// The boot argument's value for `shapes`, or nil where there is none to
    /// give or the value would not fit.
    public static func argument(_ shapes: [GuestScreenShape]) -> String? {
        let value = shapes.map(\.text).joined(separator: ";")
        guard !value.isEmpty, value.utf8.count <= maximumLength else { return nil }
        return value
    }

    /// The pixels the guest's display has when it covers `points` at `scale`:
    /// those of `GuestDisplayLayout`, held to the largest display the runtime
    /// makes.
    static func pixels(_ points: CGFloat, scale: Double) -> Int {
        min(Int((Double(points) * scale).rounded(.down)), maximumDimension)
    }

    /// The largest side a guest display has (`GuestInputCoordinateSpace`).
    static let maximumDimension = 4095

    private static func shape(_ screen: ScreenShape, scale: Double, withHousing: Bool) -> GuestScreenShape? {
        let width = pixels(screen.size.width, scale: scale)
        let height = pixels(screen.size.height, scale: scale)
        guard width > 0, height > 0 else { return nil }
        func floor(_ value: CGFloat) -> Int { max(0, Int((Double(value) * scale).rounded(.down))) }
        func ceil(_ value: CGFloat) -> Int { max(0, Int((Double(value) * scale).rounded(.up))) }
        func round(_ value: CGFloat) -> Int { max(0, Int((Double(value) * scale).rounded())) }
        func clamped(_ rect: GuestScreenShape.Rect) -> GuestScreenShape.Rect {
            GuestScreenShape.Rect(
                left: min(rect.left, width), top: min(rect.top, height),
                right: min(rect.right, width), bottom: min(rect.bottom, height))
        }
        var shape = GuestScreenShape(width: width, height: height, housingRadius: 0, corners: [])
        if withHousing, let housing = screen.housing {
            let frame = housing.frame
            let inset = screen.housingInset
            switch housing.edge {
            case .top:
                shape.top = clamped(.init(
                    left: floor(frame.minX), top: 0, right: ceil(frame.maxX),
                    bottom: max(ceil(inset), ceil(frame.maxY))))
            case .right:
                shape.right = clamped(.init(
                    left: min(floor(screen.size.width - inset), floor(frame.minX)), top: 0, right: width,
                    bottom: ceil(frame.maxY)))
            case .left:
                shape.left = clamped(.init(
                    left: 0, top: 0, right: max(ceil(inset), ceil(frame.maxX)), bottom: ceil(frame.maxY)))
            }
            shape.housing = clamped(.init(
                left: round(frame.minX), top: round(frame.minY), right: round(frame.maxX), bottom: round(frame.maxY)))
            shape.housingRadius = round(housing.cornerRadius)
        }
        if screen.homeIndicator > 0 {
            shape.bottom = clamped(.init(
                left: 0, top: max(0, height - ceil(screen.homeIndicator)), right: width, bottom: height))
        }
        let corners = screen.corners
        shape.corners = [corners.topLeft, corners.topRight, corners.bottomRight, corners.bottomLeft].map(round)
        return shape
    }
}
