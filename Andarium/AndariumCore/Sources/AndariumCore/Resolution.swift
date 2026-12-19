// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import GuestHostCore

public typealias ResolutionChoices = GuestHostCore.ResolutionChoices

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
        return size(home: home, topInset: topInset, bottomInset: bottomInset, isPhone: isPhone)
    }

    /// The size in a window, or in a scene whose guest keeps to the safe area.
    public static func size(home: CGSize, topInset: CGFloat, bottomInset: CGFloat, isPhone: Bool) -> CGSize {
        let keepsTopInset = isPhone && bottomInset > 0
        let top = max(topInset, 0)
        return CGSize(width: home.width, height: home.height + (keepsTopInset ? 0 : top))
    }
}

/// Whether the guest's display covers the whole scene: in a scene that covers
/// its screen, in every phase (Home states what a start gives).
public enum SessionFill {
    public static func coversScene(phase: Phase, coversScreen: Bool) -> Bool {
        coversScreen
    }
}
