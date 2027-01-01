// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// An sRGB colour, each channel 0 to 1.
public struct LauncherColor: Hashable, Codable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var luminance: Double { LauncherAppearance.luminance(red: red, green: green, blue: blue) }

    /// The colour this far (0 to 1) on the way to another.
    public func mixed(with other: LauncherColor, by amount: Double) -> LauncherColor {
        func mix(_ from: Double, _ to: Double) -> Double { from + (to - from) * min(max(amount, 0), 1) }
        return LauncherColor(red: mix(red, other.red), green: mix(green, other.green), blue: mix(blue, other.blue))
    }

    static let white = LauncherColor(red: 1, green: 1, blue: 1)
    static let black = LauncherColor(red: 0, green: 0, blue: 0)
}

/// What is behind Home's icons: the application's own, which follows the
/// device's appearance, a colour, a gradient from it, or a photo.
public struct LauncherWallpaper: Equatable, Codable, Sendable {
    public enum Style: String, Codable, Sendable, CaseIterable {
        case standard
        case color
        case gradient
        case photo
    }

    public var style: Style
    /// Of `color` and `gradient`; kept while another style shows.
    public var color: LauncherColor
    /// Whether a photo is out of focus.
    public var blurred: Bool

    public init(style: Style = .standard, color: LauncherColor = Self.colors[0], blurred: Bool = false) {
        self.style = style
        self.color = color
        self.blurred = blurred
    }

    /// The colours to choose from.
    public static let colors: [LauncherColor] = [
        LauncherColor(red: 0.20, green: 0.47, blue: 0.84), LauncherColor(red: 0.17, green: 0.60, blue: 0.62),
        LauncherColor(red: 0.30, green: 0.62, blue: 0.36), LauncherColor(red: 0.98, green: 0.84, blue: 0.42),
        LauncherColor(red: 0.95, green: 0.60, blue: 0.30), LauncherColor(red: 0.88, green: 0.42, blue: 0.48),
        LauncherColor(red: 0.53, green: 0.40, blue: 0.78), LauncherColor(red: 0.16, green: 0.18, blue: 0.22),
    ]

    /// The application's own background, from the top down.
    public static func standard(dark: Bool) -> [LauncherColor] {
        dark ? [LauncherColor(red: 0.10, green: 0.14, blue: 0.21), LauncherColor(red: 0.03, green: 0.05, blue: 0.09)]
            : [LauncherColor(red: 0.80, green: 0.87, blue: 0.94), LauncherColor(red: 0.60, green: 0.72, blue: 0.85)]
    }

    /// The colours from the top down; none for a photo.
    public func stops(dark: Bool) -> [LauncherColor] {
        switch style {
        case .standard: Self.standard(dark: dark)
        case .color: [color, color]
        case .gradient: [color.mixed(with: .white, by: 0.25), color.mixed(with: .black, by: 0.45)]
        case .photo: []
        }
    }

    public static func decode(_ data: Data) -> LauncherWallpaper {
        (try? JSONDecoder().decode(LauncherWallpaper.self, from: data)) ?? LauncherWallpaper()
    }

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
}
