// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The port ADB over the network listens on: the person's choice, which the
/// application keeps across runs and erases of the guest, and
/// `AdbNetworkBridge.defaultPort` until one is made.
public enum AdbNetworkPort {
    /// The defaults key the choice is kept under.
    public static let defaultsKey = "AdbNetworkPort"
    /// The ports a person may choose: the registered and dynamic ones, which
    /// need no privilege to bind.
    public static let range: ClosedRange<UInt16> = 1024...65535

    /// The port kept in `defaults`, or the default where none, or one outside
    /// `range`, is kept.
    public static func stored(in defaults: UserDefaults) -> UInt16 {
        guard let value = defaults.object(forKey: defaultsKey) as? Int, let port = UInt16(exactly: value),
              range.contains(port)
        else { return AdbNetworkBridge.defaultPort }
        return port
    }

    /// Keeps `port`; the default is kept as no choice.
    public static func store(_ port: UInt16, in defaults: UserDefaults) {
        if port == AdbNetworkBridge.defaultPort {
            defaults.removeObject(forKey: defaultsKey)
        } else {
            defaults.set(Int(port), forKey: defaultsKey)
        }
    }

    /// The port `text` names: ASCII digits only, around which spaces are
    /// ignored, within `range`; nil for anything else.
    public static func parse(_ text: String) -> UInt16? {
        let digits = text.trimmingCharacters(in: .whitespaces)
        guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = UInt16(digits), range.contains(value)
        else { return nil }
        return value
    }
}
