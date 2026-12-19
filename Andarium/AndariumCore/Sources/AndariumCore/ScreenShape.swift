// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// The camera housing of a screen: the Dynamic Island, the notch, or the
/// folding iPhone's cover camera.
public struct SensorHousing: Equatable, Sendable {
    /// The screen edge whose safe-area inset iOS keeps for the housing: the
    /// top for an island or a notch, a side for a camera in a strip of its own.
    public enum Edge: Equatable, Sendable {
        case top, left, right
    }

    /// The housing's frame in points, the screen upright.
    public var frame: CGRect
    /// The radius of its corners that touch no edge of the screen.
    public var cornerRadius: CGFloat
    public var edge: Edge

    public init(frame: CGRect, cornerRadius: CGFloat, edge: Edge = .top) {
        self.frame = frame
        self.cornerRadius = cornerRadius
        self.edge = edge
    }
}

/// The radii of a screen's four corners, in points, the screen upright.
public struct CornerRadii: Equatable, Sendable {
    public var topLeft: CGFloat
    public var topRight: CGFloat
    public var bottomRight: CGFloat
    public var bottomLeft: CGFloat

    public init(topLeft: CGFloat, topRight: CGFloat, bottomRight: CGFloat, bottomLeft: CGFloat) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    public init(_ all: CGFloat) {
        self.init(topLeft: all, topRight: all, bottomRight: all, bottomLeft: all)
    }

    public static let square = CornerRadii(0)
}

/// One screen of a device: its size, its camera housing, what iOS keeps clear
/// for the housing and the home indicator while the status bar is hidden, and
/// its corners. Points, the screen upright (portrait, the way its interface
/// first lays out).
public struct ScreenShape: Equatable, Sendable {
    public var size: CGSize
    public var housing: SensorHousing?
    /// The safe area's inset on the housing's edge.
    public var housingInset: CGFloat
    /// The safe area's inset at the bottom, which the home indicator keeps:
    /// the same in every orientation the interface takes.
    public var homeIndicator: CGFloat
    public var corners: CornerRadii
    /// Whether the interface on this screen turns with the device (an iPad's,
    /// the folding iPhone's inner display) or stays upright (an iPhone's).
    public var interfaceTurns: Bool

    public init(
        size: CGSize, housing: SensorHousing? = nil, housingInset: CGFloat = 0, homeIndicator: CGFloat = 0,
        corners: CornerRadii = .square, interfaceTurns: Bool = false
    ) {
        self.size = size
        self.housing = housing
        self.housingInset = housingInset
        self.homeIndicator = homeIndicator
        self.corners = corners
        self.interfaceTurns = interfaceTurns
    }

    /// The screen turned a quarter: its size, corners and home indicator, with
    /// no housing, since which side it would be on is not known.
    var turned: ScreenShape {
        ScreenShape(
            size: CGSize(width: size.height, height: size.width), homeIndicator: homeIndicator,
            corners: CornerRadii(
                topLeft: corners.bottomLeft, topRight: corners.topLeft, bottomRight: corners.topRight,
                bottomLeft: corners.bottomRight),
            interfaceTurns: interfaceTurns)
    }
}

/// What the application reads of the screen its scene is on, for a device the
/// table does not know.
public struct ScreenShapeReading: Equatable, Sendable {
    /// The screen's size in points, as the interface is turned now.
    public var screenSize: CGSize
    /// Whether the scene fills the screen (`SceneCoverage`).
    public var coversScreen: Bool
    /// The scene's safe-area insets with the status bar hidden.
    public var topInset: CGFloat
    public var bottomInset: CGFloat
    /// The scene's corner radius as UIKit's container-concentric corners give
    /// it: the screen's own where the scene covers it.
    public var cornerRadius: CGFloat
    public var isPhone: Bool

    public init(
        screenSize: CGSize, coversScreen: Bool, topInset: CGFloat, bottomInset: CGFloat, cornerRadius: CGFloat,
        isPhone: Bool
    ) {
        self.screenSize = screenSize
        self.coversScreen = coversScreen
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.cornerRadius = cornerRadius
        self.isPhone = isPhone
    }
}

/// The screens of the devices the application knows, by hardware model
/// identifier (`uname`'s machine, a model code such as iPhone19,2), with a
/// fallback for the others. iOS has no public interface that gives the
/// housing's frame, only the safe area beside it, so every iPhone with a notch
/// or a Dynamic Island is in the table, with the screens of the folding iPhone.
public enum DeviceScreens {
    /// The identifier of the device the process runs on: `uname`'s machine,
    /// or, in the Simulator, whose machine is the Mac's architecture, the model
    /// the Simulator plays.
    public static func modelIdentifier(machine: String, environment: [String: String]) -> String {
        if let simulated = environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty { return simulated }
        return machine
    }

    /// The screens of `model`, else the fallback from `reading`; none without
    /// either.
    public static func screens(model: String, reading: ScreenShapeReading?) -> [ScreenShape] {
        if let known = table[model] { return known }
        return reading.map { [fallback($0)] } ?? []
    }

    /// A device the table does not know: its screen as the application reads
    /// it, upright. A phone with a home indicator has a sensor housing, which
    /// is its top inset: a centred island where the inset is an island's (59
    /// points or more), else a centred notch of a notch's proportions. A
    /// screen the scene does not cover gives no corners, since the scene's are
    /// a window's.
    public static func fallback(_ reading: ScreenShapeReading) -> ScreenShape {
        let short = min(reading.screenSize.width, reading.screenSize.height)
        let long = max(reading.screenSize.width, reading.screenSize.height)
        let size = reading.isPhone ? reading.screenSize : CGSize(width: short, height: long)
        let corners = reading.coversScreen ? CornerRadii(max(0, reading.cornerRadius)) : .square
        guard reading.isPhone else {
            return ScreenShape(
                size: size, homeIndicator: max(0, reading.bottomInset), corners: corners, interfaceTurns: true)
        }
        let top = max(0, reading.topInset)
        guard reading.bottomInset > 0, top > 0 else {
            return ScreenShape(size: size, homeIndicator: max(0, reading.bottomInset), corners: corners)
        }
        let housing: SensorHousing
        if top >= Self.islandSafeTop {
            let frame = CGRect(
                x: (size.width - Self.islandSize.width) / 2, y: top - Self.islandBelowSafeTop,
                width: Self.islandSize.width, height: Self.islandSize.height)
            housing = SensorHousing(frame: frame, cornerRadius: Self.islandSize.height / 2)
        } else {
            let width = (size.width * Self.notchWidthShare).rounded()
            let height = max(0, top - Self.notchAboveSafeTop)
            housing = SensorHousing(
                frame: CGRect(x: (size.width - width) / 2, y: 0, width: width, height: height),
                cornerRadius: Self.notchRadius)
        }
        return ScreenShape(
            size: size, housing: housing, housingInset: top, homeIndicator: reading.bottomInset, corners: corners)
    }

    /// The fallback's island: the size of the Dynamic Island of the iPhone 14
    /// Pro through the 17 Pro, whose top is about 48 points above the safe
    /// area's (59 points on the first of them), and the inset from which a
    /// housing is taken for an island.
    static let islandSize = CGSize(width: 125.33, height: 36.67)
    static let islandBelowSafeTop: CGFloat = 48
    static let islandSafeTop: CGFloat = 59
    /// The fallback's notch: its share of the screen's width, how far the safe
    /// area reaches below it, and the radius of its lower corners.
    static let notchWidthShare: CGFloat = 0.44
    static let notchAboveSafeTop: CGFloat = 13.33
    static let notchRadius: CGFloat = 20

    // MARK: - The table

    // Sizes, safe-area insets, housings and corner radii follow public device
    // specifications: points, the screen upright, the status bar hidden.

    /// An iPhone with a Dynamic Island centred at the top.
    private static func island(
        _ width: CGFloat, _ height: CGFloat, island: CGSize, top: CGFloat, safeTop: CGFloat, corner: CGFloat
    ) -> [ScreenShape] {
        let frame = CGRect(x: (width - island.width) / 2, y: top, width: island.width, height: island.height)
        return [ScreenShape(
            size: CGSize(width: width, height: height),
            housing: SensorHousing(frame: frame, cornerRadius: island.height / 2),
            housingInset: safeTop, homeIndicator: 34, corners: CornerRadii(corner))]
    }

    /// An iPhone with a notch centred at the top: its width at the screen's
    /// edge and its depth.
    private static func notch(
        _ width: CGFloat, _ height: CGFloat, notch: CGSize, radius: CGFloat, safeTop: CGFloat, corner: CGFloat
    ) -> [ScreenShape] {
        let frame = CGRect(x: (width - notch.width) / 2, y: 0, width: notch.width, height: notch.height)
        return [ScreenShape(
            size: CGSize(width: width, height: height),
            housing: SensorHousing(frame: frame, cornerRadius: radius),
            housingInset: safeTop, homeIndicator: 34, corners: CornerRadii(corner))]
    }

    /// The folding iPhone: the cover, whose camera sits in a strip of its own
    /// on the trailing side, and the inner display, which has no housing iOS
    /// keeps clear of and whose interface turns.
    private static let duo: [ScreenShape] = [
        ScreenShape(
            size: CGSize(width: 466, height: 678),
            housing: SensorHousing(
                frame: CGRect(x: 399.67, y: 29.33, width: 37, height: 37), cornerRadius: 18.5, edge: .right),
            housingInset: 84, homeIndicator: 34,
            corners: CornerRadii(topLeft: 8, topRight: 59, bottomRight: 59, bottomLeft: 8)),
        ScreenShape(size: CGSize(width: 669, height: 951), homeIndicator: 34, corners: CornerRadii(55), interfaceTurns: true),
    ]

    static let table: [String: [ScreenShape]] = {
        var table: [String: [ScreenShape]] = [:]
        func add(_ models: [String], _ screens: [ScreenShape]) {
            for model in models { table[model] = screens }
        }
        // Notch.
        let x = notch(375, 812, notch: CGSize(width: 217.33, height: 30), radius: 20, safeTop: 44, corner: 39)
        add(["iPhone10,3", "iPhone10,6", "iPhone11,2", "iPhone12,3"], x) // X, XS, 11 Pro
        add(["iPhone11,4", "iPhone11,6", "iPhone12,5"], // XS Max, 11 Pro Max
            notch(414, 896, notch: CGSize(width: 218, height: 30), radius: 20, safeTop: 44, corner: 39))
        add(["iPhone11,8", "iPhone12,1"], // XR, 11
            notch(414, 896, notch: CGSize(width: 239.67, height: 33), radius: 22, safeTop: 48, corner: 41.5))
        // The mini's interface lays out 375 x 812 points, its pixels at 2.88 a point.
        add(["iPhone13,1"], // 12 mini
            notch(375, 812, notch: CGSize(width: 236.33, height: 34.33), radius: 23, safeTop: 50, corner: 44))
        add(["iPhone13,2", "iPhone13,3"], // 12, 12 Pro
            notch(390, 844, notch: CGSize(width: 219.33, height: 32), radius: 21, safeTop: 47, corner: 47.33))
        add(["iPhone13,4"], // 12 Pro Max
            notch(428, 926, notch: CGSize(width: 218.33, height: 32), radius: 21, safeTop: 47, corner: 53.33))
        add(["iPhone14,4"], // 13 mini
            notch(375, 812, notch: CGSize(width: 183.67, height: 37.5), radius: 23, safeTop: 50, corner: 44))
        add(["iPhone14,2", "iPhone14,5", "iPhone14,7", "iPhone17,5", "iPhone18,5"], // 13 Pro, 13, 14, 16e, 17e
            notch(390, 844, notch: CGSize(width: 170.33, height: 33.67), radius: 21, safeTop: 47, corner: 47.33))
        add(["iPhone14,3", "iPhone14,8"], // 13 Pro Max, 14 Plus
            notch(428, 926, notch: CGSize(width: 170, height: 33.67), radius: 21, safeTop: 47, corner: 53.33))
        // Dynamic Island.
        add(["iPhone15,2", "iPhone15,4", "iPhone16,1", "iPhone17,3"], // 14 Pro, 15, 15 Pro, 16
            island(393, 852, island: CGSize(width: 125, height: 36.67), top: 11.33, safeTop: 59, corner: 55))
        add(["iPhone15,3", "iPhone15,5", "iPhone16,2", "iPhone17,4"], // 14 Pro Max, 15 Plus, 15 Pro Max, 16 Plus
            island(430, 932, island: CGSize(width: 125.33, height: 36.67), top: 11.33, safeTop: 59, corner: 55))
        add(["iPhone17,1", "iPhone18,1", "iPhone18,3"], // 16 Pro, 17 Pro, 17
            island(402, 874, island: CGSize(width: 125.33, height: 36.67), top: 14, safeTop: 62, corner: 62))
        add(["iPhone17,2", "iPhone18,2"], // 16 Pro Max, 17 Pro Max
            island(440, 956, island: CGSize(width: 125.33, height: 36.67), top: 14, safeTop: 62, corner: 62))
        add(["iPhone18,4"], // Air
            island(420, 912, island: CGSize(width: 125.33, height: 36.67), top: 20, safeTop: 68, corner: 62))
        add(["iPhone19,2"], // 18 Pro
            island(402, 874, island: CGSize(width: 94.67, height: 36.67), top: 14, safeTop: 62, corner: 62))
        add(["iPhone19,3", "iPhone19,7"], // 18 Pro Max
            island(440, 956, island: CGSize(width: 94.67, height: 36.67), top: 14, safeTop: 62, corner: 62))
        add(["iPhone19,4"], duo) // Duo
        return table
    }()
}
