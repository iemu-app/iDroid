// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A device of this host that the guest may use and that iOS guards with a
/// permission of its own.
public enum GuestDevice: String, CaseIterable, Sendable {
    case location, microphone, camera
}

/// The person's choice for a `GuestDevice`, stored per guest as its raw
/// value. Whatever the choice, the guest has the device only while iOS allows
/// Andarium to use it; the choice decides when iOS is asked.
public enum PermissionChoice: String, CaseIterable, Codable, Sendable {
    /// The guest never has the device, and iOS is not asked.
    case off
    /// iOS is asked the first time Android uses the device, if it has not
    /// been asked yet; from then on the guest has it while iOS allows it.
    case ask
    /// iOS is asked when the person chooses this, if it has not been asked
    /// yet; the guest has the device while iOS allows it.
    case on

    /// What a guest stored before there were three choices means: its switch
    /// on is on, and off is ask.
    public init(storedSwitch on: Bool) {
        self = on ? .on : .ask
    }

    /// Reads the choice stored under `key`: a choice, a switch an earlier
    /// version stored (`init(storedSwitch:)`), or ask where there is neither
    /// or the value is no choice.
    static func decode<Key: CodingKey>(_ key: Key, in values: KeyedDecodingContainer<Key>) -> PermissionChoice {
        if let choice = try? values.decodeIfPresent(PermissionChoice.self, forKey: key) { return choice }
        if let on = try? values.decodeIfPresent(Bool.self, forKey: key) { return PermissionChoice(storedSwitch: on) }
        return .ask
    }

    /// Whether the guest has the device, where `allowed` says that iOS lets
    /// Andarium use it: any choice but off.
    public func gives(allowed: Bool) -> Bool {
        self != .off && allowed
    }

    /// Whether Android's use of the device asks iOS now, where `notAsked`
    /// says that iOS has not asked the person yet: only under ask, since on
    /// asked when it was chosen and off asks nothing.
    public func asksAtUse(notAsked: Bool) -> Bool {
        self == .ask && notAsked
    }
}
