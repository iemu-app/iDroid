// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// The words of the device's assistive technologies on Android's own
/// accessibility tree: Settings' Accessibility section for a guest that
/// offers it, the side keys' actions, Android's display in direct touch, and
/// the actions and hints its elements add to Android's own words.
nonisolated enum AccessibilityBridgeWords {
    // MARK: Settings

    static var alwaysOn: String { String(localized: "Use Without VoiceOver") }
    static var alwaysOnFooter: String {
        String(localized: "VoiceOver and Switch Control read and control Android\u{2019}s screen whenever they are on. Turn this on to use Voice Control, Full Keyboard Access or Speak Screen with Android.")
    }
    static var directTouch: String { String(localized: "Direct Touch") }
    static var directTouchFooter: String {
        String(localized: "Your touches go straight to Android, for games and apps that give no accessibility information. VoiceOver is silent on Android\u{2019}s screen until you turn this off.")
    }

    // MARK: Actions

    static var stopDirectTouch: String { String(localized: "Stop Direct Touch") }
    static var longPress: String { String(localized: "Long Press") }
    static var expand: String { String(localized: "Expand") }
    static var collapse: String { String(localized: "Collapse") }
    static var dismiss: String { String(localized: "Dismiss") }
    static var notifications: String { String(localized: "Notifications") }
    static var quickSettings: String { String(localized: "Quick Settings") }

    // MARK: Elements

    /// A window with no accessibility information, where Android gives it no title.
    static var untitledApp: String { String(localized: "Android app") }
    static var noInformation: String {
        String(localized: "This app gives no accessibility information. Double-tap to touch it directly.")
    }
    /// Which rows of a list show after a scroll.
    static func rows(first: Int, last: Int, of count: Int) -> String {
        String(localized: "Rows \(first) to \(last) of \(count)")
    }
    /// An error Android shows for a field.
    static func error(_ text: String) -> String { String(localized: "Error: \(text)") }

    // MARK: Direct touch

    static var directTouchValue: String { String(localized: "Direct touch") }
    static var directTouchOff: String { String(localized: "Direct touch is off. VoiceOver reads Android\u{2019}s screen.") }
    /// What touching the display does in direct touch and how to come back:
    /// the side keys take VoiceOver's touches even over a direct-touch display.
    static func directTouchHint(_ edge: KeysEdge?) -> String {
        let way: String = switch edge {
        case .right: String(localized: "To come back, touch the side keys on the right edge and choose Stop Direct Touch.")
        case .left: String(localized: "To come back, touch the side keys on the left edge and choose Stop Direct Touch.")
        case nil: String(localized: "To come back, touch the side keys and choose Stop Direct Touch.")
        }
        return ScreenReaderWords.sentences(ScreenReaderWords.displayHintDirect, way)
    }
}
