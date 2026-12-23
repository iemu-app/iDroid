// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Whether this launch offers the two background modes that keep Android
/// running behind the screen: Keep media playing (`BackgroundMode.media`) and
/// Picture in Picture (`BackgroundMode.pictureInPicture`). On, which is every
/// launch that does not say otherwise, they are offered where they work
/// (`BackgroundModeOffer`). Off, the only mode is Pause everywhere: nothing
/// names the others, and a guest's stored choice is neither read into
/// behaviour nor changed. A launch can also state the mode its run has in
/// place of the guest's stored choice, which stays as it is, so that a run
/// with nobody at the screen can leave for the window. Both are for tests; a
/// person has neither setting.
public struct BackgroundModeAvailability: Equatable, Sendable {
    public var isOn: Bool
    /// The mode the launch states for its run, or nil.
    public var stated: BackgroundMode?

    public static let off = BackgroundModeAvailability(isOn: false)
    public static let on = BackgroundModeAvailability(isOn: true)

    public init(isOn: Bool, stated: BackgroundMode? = nil) {
        self.isOn = isOn
        self.stated = stated
    }

    /// The value a harness launch states (the application's launch setting,
    /// `ANDARIUM_BACKGROUND_MODES`): "off" is off, the name of a mode ("pause",
    /// "media" or "pictureInPicture") is on with that mode stated, and no value
    /// or any other value is on.
    public init(launchValue: String?) {
        self.init(isOn: launchValue != "off", stated: launchValue.flatMap(BackgroundMode.init(rawValue:)))
    }
}
