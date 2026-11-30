// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// The resolutions of the guest's display a screen offers: native (one guest
/// pixel to each pixel of the screen), half of it and a quarter of it, each
/// side's pixels divided linearly. Native 3.0 gives 0.75, 1.5 and 3.0; native
/// 2.0 gives 0.5, 1.0 and 2.0. The density is 160 dpi a point of scale
/// (`GuestDisplayLayout`), so one Android dp is one point at every choice.
///
/// A choice is `.native` for the last of them and a factor for the rest, so
/// what is stored follows the screen the application runs on.
public struct ResolutionChoices: Equatable, Sendable {
    /// Each choice's share of native, the least first.
    public static let fractions = [0.25, 0.5, 1.0]
    /// The index of half of native, the default of a low-memory device.
    public static let halfIndex = 1

    /// The screen's native scale, as `UIScreen.nativeScale` says it.
    public let nativeScale: Double
    /// Every choice's factor, the least first; the last is native's.
    public let scales: [Double]

    public init(nativeScale: Double) {
        let native = nativeScale.isFinite && nativeScale > 0 ? nativeScale : 1
        self.nativeScale = native
        scales = Self.fractions.map { native * $0 }
    }

    public var count: Int { scales.count }
    public var nativeIndex: Int { scales.count - 1 }

    /// The choice at `index`: `.native` for the last, else its factor.
    public func scale(at index: Int) -> GuestDisplayScale {
        index == nativeIndex ? .native : .factor(scales[index])
    }

    /// The index of the choice nearest `scale`; the lower one where two are
    /// as near. Native is the last.
    public func index(nearest scale: GuestDisplayScale) -> Int {
        guard let wanted = scale.resolved(nativeScale: nativeScale) else { return nativeIndex }
        var best = 0
        for index in scales.indices where abs(scales[index] - wanted) < abs(scales[best] - wanted) - 1e-9 {
            best = index
        }
        return best
    }

    /// `scale` as this screen has it: itself where it is a choice, else the
    /// choice nearest it.
    public func resolve(_ scale: GuestDisplayScale) -> GuestDisplayScale {
        self.scale(at: index(nearest: scale))
    }

    /// What a choice is named for, when it is an end of the list: the end of
    /// native is "Native" and the other is "Fastest".
    public enum End: Equatable, Sendable {
        case native, fastest
    }

    public func end(at index: Int) -> End? {
        if index == nativeIndex { return .native }
        return index == 0 ? .fastest : nil
    }
}

/// The size of the guest's display in points for the session that has not
/// begun, which Home states the resolution of. A normal session in a scene that
/// covers its screen draws the guest over the whole screen, so the display is
/// the scene: Android keeps its own content clear of the sensor housing and
/// the home indicator (`GuestDisplayCutout`). In a window the guest stays in
/// the window's safe area, and the session hides the status bar, so an iPad's
/// status bar row goes to the display.
public enum SessionDisplayArea {
    /// `scene` is the scene's size; `coversScreen`, whether it fills its
    /// screen (`SceneCoverage`). `home` is the size Home lays a view out in,
    /// safe area excluded and the window controls' corner offset taken, as
    /// `GuestLayer` takes it in a window; `topInset` and `bottomInset` are the
    /// safe area's, as Home sees it. In a window, a phone with a home indicator
    /// (`bottomInset` above zero) has a sensor housing, which is its top inset
    /// and stays when the bar hides; a phone with a home button has only the
    /// bar's.
    public static func size(
        scene: CGSize, coversScreen: Bool, home: CGSize, topInset: CGFloat, bottomInset: CGFloat, isPhone: Bool
    ) -> CGSize {
        if coversScreen { return scene }
        let keepsTopInset = isPhone && bottomInset > 0
        let top = max(topInset, 0)
        return CGSize(width: home.width, height: home.height + (keepsTopInset ? 0 : top))
    }
}

/// Whether the guest's display covers the whole scene: in a scene that covers
/// its screen, for a normal start and run. Recovery draws no cutout of its own,
/// so its display stays inside the safe area, and Home states what a normal
/// start gives.
public enum SessionFill {
    public static func coversScene(phase: Phase, coversScreen: Bool) -> Bool {
        guard coversScreen else { return false }
        switch phase {
        case .booting(let kind): return kind != .recovery
        case .running(let mode): return mode == .normal
        case .home, .failed: return true
        }
    }
}
