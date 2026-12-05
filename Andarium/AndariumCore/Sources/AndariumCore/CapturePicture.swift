// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// Where a capture's picture of the display lies: the guest display's
/// rectangle in the view's points and the picture's size in pixels, which
/// covers that rectangle.
public struct CaptureCanvas: Equatable, Sendable {
    public var display: CGRect
    public var width: Int
    public var height: Int

    public init(display: CGRect, width: Int, height: Int) {
        self.display = display
        self.width = width
        self.height = height
    }

    /// Picture pixels per point, across and down; zero for an empty display.
    public var scale: CGSize {
        guard display.width > 0, display.height > 0 else { return .zero }
        return CGSize(width: CGFloat(width) / display.width, height: CGFloat(height) / display.height)
    }

    /// A rectangle of the view, in the picture's pixels.
    public func picture(_ rect: CGRect) -> CGRect {
        let scale = scale
        return CGRect(x: (rect.minX - display.minX) * scale.width, y: (rect.minY - display.minY) * scale.height,
                      width: rect.width * scale.width, height: rect.height * scale.height)
    }

    /// The picture's whole rectangle.
    public var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }
}

/// The parts of an RGBA picture (4 bytes a pixel, alpha last, rows without
/// padding) that hold anything.
public enum CapturePixels {
    /// The smallest rectangle around every pixel with any alpha, as x, y,
    /// width and height; nil for a picture of nothing.
    public static func drawnBounds(_ pixels: UnsafeRawBufferPointer, width: Int, height: Int)
        -> (x: Int, y: Int, width: Int, height: Int)?
    {
        guard width > 0, height > 0, pixels.count >= width * height * 4 else { return nil }
        var top = height, bottom = -1, left = width, right = -1
        for row in 0..<height {
            let line = row * width * 4
            var first = -1, last = -1
            var column = 0
            while column < width {
                if pixels[line + column * 4 + 3] != 0 {
                    first = column
                    break
                }
                column += 1
            }
            guard first >= 0 else { continue }
            column = width - 1
            while column >= first {
                if pixels[line + column * 4 + 3] != 0 {
                    last = column
                    break
                }
                column -= 1
            }
            top = min(top, row)
            bottom = row
            left = min(left, first)
            right = max(right, last)
        }
        guard bottom >= 0 else { return nil }
        return (left, top, right - left + 1, bottom - top + 1)
    }

    /// The bytes of a rectangle of the picture, rows without padding.
    public static func crop(_ pixels: UnsafeRawBufferPointer, width: Int,
                            _ rect: (x: Int, y: Int, width: Int, height: Int)) -> Data
    {
        var data = Data(capacity: rect.width * rect.height * 4)
        for row in rect.y..<(rect.y + rect.height) {
            let start = (row * width + rect.x) * 4
            data.append(contentsOf: pixels[start..<(start + rect.width * 4)])
        }
        return data
    }
}

/// A drawing of a keyboard for captures, where the device's own keyboard
/// covers the guest's input method: the system draws that keyboard in
/// another process, so no capture can have it. Rows of keys as an iPhone's
/// letters keyboard has them.
public enum KeyboardSketch {
    public enum Key: Equatable, Sendable {
        case letter
        /// Shift, delete, the numbers key and return.
        case function
        case space
    }

    /// The keys of a keyboard `size` large, each with its frame.
    public static func keys(in size: CGSize) -> [(frame: CGRect, key: Key)] {
        guard size.width > 0, size.height > 0 else { return [] }
        let gap = size.width / 10 * 0.14
        let key = (size.width - gap * 11) / 10
        // Four rows in the upper part; an iPhone keeps the bottom for its
        // keyboard switch and dictation.
        let rows = min(size.height * 0.78, (key * 1.35 + gap) * 4 + gap)
        let rowHeight = (rows - gap * 5) / 4
        func y(_ row: Int) -> CGFloat { gap + CGFloat(row) * (rowHeight + gap) }
        var keys: [(CGRect, Key)] = []
        func letters(_ count: Int, row: Int, from x: CGFloat) {
            for index in 0..<count {
                keys.append((CGRect(x: x + CGFloat(index) * (key + gap), y: y(row), width: key, height: rowHeight),
                             .letter))
            }
        }
        letters(10, row: 0, from: gap)
        letters(9, row: 1, from: gap + (key + gap) / 2)
        let wide = key * 1.35
        keys.append((CGRect(x: gap, y: y(2), width: wide, height: rowHeight), .function))
        letters(7, row: 2, from: (size.width - (key * 7 + gap * 6)) / 2)
        keys.append((CGRect(x: size.width - gap - wide, y: y(2), width: wide, height: rowHeight), .function))
        let side = key * 2.5 + gap
        keys.append((CGRect(x: gap, y: y(3), width: side, height: rowHeight), .function))
        keys.append((CGRect(x: gap * 2 + side, y: y(3), width: size.width - gap * 4 - side * 2, height: rowHeight),
                     .space))
        keys.append((CGRect(x: size.width - gap - side, y: y(3), width: side, height: rowHeight), .function))
        return keys
    }
}

/// A screen of the device's own that an Android application opened and that
/// covers the guest's display; a capture shows a card saying so in its place.
public enum HostScreen: Sendable, Equatable {
    case quickLook
    case camera
    case photos

    /// What the card says.
    public var cardText: String {
        switch self {
        case .quickLook:
            String(localized: "Quick Look is open on this device", bundle: .module,
                   comment: "A card in an Android screenshot or screen recording, where iOS shows Quick Look over Android.")
        case .camera:
            String(localized: "The camera is open on this device", bundle: .module,
                   comment: "A card in an Android screenshot or screen recording, where iOS shows its camera over Android.")
        case .photos:
            String(localized: "The photo picker is open on this device", bundle: .module,
                   comment: "A card in an Android screenshot or screen recording, where iOS shows its photo picker over Android.")
        }
    }

    /// The card's frame in a display `size` points large: centred, at most
    /// 340 points wide, a third as tall as it is wide.
    public static func cardFrame(in display: CGRect) -> CGRect {
        let width = min(display.width * 0.8, 340)
        let height = width / 3
        return CGRect(x: display.midX - width / 2, y: display.midY - height / 2, width: width, height: height)
    }
}
