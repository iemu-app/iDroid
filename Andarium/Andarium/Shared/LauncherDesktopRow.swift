// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// PC mode, a tablet's choice (`LauncherMode`): Android's apps open as
/// desktop windows over a taskbar the device draws, instead of filling the
/// screen. It is kept for the install, off at first, and reaches a running
/// guest at once, whose Settings switch it too; a phone's screen is a
/// phone's, so the row shows only where the guest's display is 600 points
/// across or more.
struct LauncherDesktopRow: View {
    @AppStorage(LauncherMode.desktopKey) private var desktop = false

    /// Whether the display the next start gives the guest is a tablet's.
    static func offered(_ model: AppModel) -> Bool {
        guard let points = model.displayPoints else { return false }
        return Int(min(points.width, points.height)) >= LauncherMode.largeScreenWidth
    }

    var body: some View {
        OptionRow(title: String(localized: "PC Mode"), symbol: "macwindow.on.rectangle",
                  detail: String(localized: "Apps open in windows over a taskbar.")) {
            Toggle(String(localized: "PC Mode"), isOn: $desktop)
                .labelsHidden()
                .accessibilityIdentifier("home-pc-mode-switch")
        }
        .id("pc-mode")
    }
}
