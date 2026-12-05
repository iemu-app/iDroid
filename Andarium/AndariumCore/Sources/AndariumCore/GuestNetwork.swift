// SPDX-License-Identifier: GPL-2.0-or-later

/// How the guest reaches the network, the person's choice for the guest
/// (`Guest.network`). The runtime reads it when the guest starts
/// (`network_mode` of the boot request), so a change applies at the next
/// start.
public enum GuestNetworkMode: String, CaseIterable, Codable, Hashable, Sendable {
    /// The guest's sockets are this device's own, and Android sees this
    /// device's network: the default, and the fastest.
    case host
    /// Android has a network stack of its own, whose traffic the kernel hands
    /// to this device's sockets: VPN apps, firewalls and tunnels work in
    /// Android, at some cost in speed.
    case transparentProxy = "tproxy"
    /// No network: Android has only its loopback.
    case none = "null"

    /// A new guest's choice, and a guest's stored before the choice existed.
    public static let standard: GuestNetworkMode = .host

    /// What a stored word reads as: a word this version does not know (one a
    /// later version stored) is the standard choice, so the guest still
    /// starts.
    public init(stored word: String?) {
        self = word.flatMap(Self.init(rawValue:)) ?? .standard
    }
}
