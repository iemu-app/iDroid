// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// Where the person's choice of the bridge to Android's accessibility tree is
/// kept.
nonisolated enum GuestAccessibilityChoice {
    static let alwaysOnKey = "accessibilityBridgeAlwaysOn"
}

/// The device's assistive technologies on Android's own accessibility tree
/// (`a11y`), as the screens see it: whether the guest offers it and whether
/// it is on, which the runtime reports, and the person's choices, which go
/// to the runtime. A guest that offers it has no screen reader of its own,
/// so neither its switch nor the card that asks about it shows.
extension AppModel {
    /// The guest's host services answered (`offered`, nil once they went
    /// away) or the bridge turned on or off.
    func accessibilityBridgeChanged(offered: Bool?, on: Bool) {
        let session = session
        let offerChanged = session.accessibilityBridge != offered
        session.accessibilityBridge = offered
        session.accessibilityBridgeOn = on
        if offered == nil, session.directTouch {
            session.directTouch = false
            accessibilityChoicesChanged?()
        }
        if offerChanged { evaluateScreenReaderCard() }
    }

    /// Whether Settings shows the bridge's choices in place of Android's
    /// screen reader.
    var offersAccessibilityBridge: Bool {
        guard case .running(.normal) = phase else { return false }
        return session.accessibilityBridge == true
    }

    func setAccessibilityAlwaysOn(_ on: Bool) {
        accessibilityAlwaysOn = on
        UserDefaults.standard.set(on, forKey: GuestAccessibilityChoice.alwaysOnKey)
        accessibilityChoicesChanged?()
    }

    /// Touches straight to Android, or VoiceOver's elements again; VoiceOver
    /// says which.
    func setDirectTouch(_ on: Bool) {
        guard session.directTouch != on else { return }
        session.directTouch = on
        accessibilityChoicesChanged?()
        announce(on ? AccessibilityBridgeWords.directTouchHint(session.keysEdge)
                    : AccessibilityBridgeWords.directTouchOff, highPriority: true)
    }

    /// Opens Android's Accessibility page from the bridge's section; Settings
    /// closes for it. It is the session's operation, as the screen reader's
    /// opening of it is.
    func openAndroidAccessibilitySettings() {
        guard offersAccessibilityBridge, spacePause == nil, let driver else { return }
        let current = session
        current.reader.run { [weak self] in
            guard let self, session === current, !Task.isCancelled else { return }
            do {
                try await driver.openAccessibilitySettings()
            } catch {
                guard session === current, !Task.isCancelled, !(error is CancellationError) else { return }
                alert = AppAlert(title: ScreenReaderWords.androidSettings, message: error.localizedDescription)
            }
        }
    }
}
