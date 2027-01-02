// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// The menu iOS shows when the application's icon is held: one item, Manage
/// Emulator. Opening Andarium starts Android at once; the item is the way to
/// Andarium's own screen without that, to change a setting or a profile.
@MainActor
enum IconMenu {
    /// What iOS keeps of the item besides its words, and hands back.
    static let manageType = "manage"

    static var title: String {
        String(
            localized: "Manage Emulator",
            comment: "The item of the menu iOS shows when the app's icon is held: it opens the app's own screen, with its settings and profiles, without starting Android. Keep it short.")
    }

    static var items: [UIApplicationShortcutItem] {
        [
            UIApplicationShortcutItem(
                type: manageType, localizedTitle: title, localizedSubtitle: nil,
                icon: UIApplicationShortcutIcon(systemImageName: "slider.horizontal.3"))
        ]
    }

    /// Hands iOS the menu, which it keeps while Andarium is closed. Only the
    /// person's own launch does, the one kind that has a switcher.
    static func keep(for model: AppModel) {
        guard model.machines != nil else { return }
        UIApplication.shared.shortcutItems = items
    }
}

extension AppModel {
    /// The person opened Andarium with an item of the icon's menu: at a launch,
    /// before it starts Android, or while the application was behind the
    /// screen. False for an item this version does not know.
    @discardableResult
    func opened(with item: UIApplicationShortcutItem) -> Bool {
        guard item.type == IconMenu.manageType else { return false }
        switch phase {
        // Home is Andarium's own screen: the launch leaves Android off.
        case .home: if !launchApplied { staysOnHome = true }
        // Android goes on, and Andarium's own screen over it is Settings.
        case .booting, .running: sessionSettingsOpen = true
        case .failed: break
        }
        return true
    }
}
