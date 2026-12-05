// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

// MARK: Network

/// How Android reaches the network (`Guest.network`): one row with a menu of
/// the three choices and a note per choice beneath, in a section of its own
/// after Permissions on Home and in the session's Settings. The runtime reads
/// the choice when Android starts, so a change applies at the next start, and
/// the note says so.
struct NetworkSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.guest != nil {
            HomeSection(title: NetworkModeWords.sectionTitle) {
                OptionRow(title: NetworkModeWords.rowTitle, symbol: NetworkModeWords.symbol) {
                    NetworkMenu()
                        .labelsHidden()
                        .fixedSize()
                }
                .accessibilityHint(NetworkModeWords.hint)
            } footer: {
                ForEach(NetworkModeWords.notes, id: \.self) { SectionNote($0) }
            }
            .id("network")
        }
    }
}

/// The menu of the Network row: the three choices by name, with the label
/// the screen draws (Home hides it, Settings shows the tile and the title).
struct NetworkMenu<Label: View>: View {
    @Environment(AppModel.self) private var model
    var identifier = "home-network-mode"
    @ViewBuilder var label: Label

    var body: some View {
        Picker(selection: Binding(
            get: { model.networkMode },
            set: { model.setNetworkMode($0) }
        )) {
            ForEach(GuestNetworkMode.allCases, id: \.self) { mode in
                Text(NetworkModeWords.name(mode)).tag(mode)
            }
        } label: {
            label
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier(identifier)
    }
}

extension NetworkMenu where Label == Text {
    init() {
        self.init { Text(NetworkModeWords.rowTitle) }
    }
}

/// Every word of the Network choice, in one place. The UI says "this device"
/// for the iPhone, iPad or Mac and names no protocol.
enum NetworkModeWords {
    static let sectionTitle: LocalizedStringKey = "Network"
    static let rowTitle = String(localized: "Network")
    /// A globe with the network around it.
    static let symbol = "network"

    /// A choice as its menu names it.
    static func name(_ mode: GuestNetworkMode) -> String {
        switch mode {
        case .host:
            String(localized: "Standard", comment: "A network choice: Android uses this device's own connection, the default and the fastest.")
        case .transparentProxy:
            String(localized: "VPN compatible", comment: "A network choice: Android runs a network of its own, so VPN and firewall apps work in Android, a little slower.")
        case .none:
            String(localized: "No network", comment: "A network choice: Android has no internet or local network.")
        }
    }

    /// What a choice does, as its note beneath the row says it.
    static func note(_ mode: GuestNetworkMode) -> String {
        switch mode {
        case .host:
            String(localized: "Standard: Android uses this device\u{2019}s connection directly. The fastest choice.")
        case .transparentProxy:
            String(localized: "VPN compatible: Android runs a network of its own, so VPN and firewall apps work in Android. A little slower.")
        case .none:
            String(localized: "No network: Android can\u{2019}t reach the internet or your local network.")
        }
    }

    /// That a change waits for the next start.
    static let nextStart = String(localized: "A change of Network applies the next time the virtual machine starts.")

    /// The notes under the row, top to bottom: each choice, then when a change applies.
    static var notes: [String] { GuestNetworkMode.allCases.map { note($0) } + [nextStart] }

    /// What VoiceOver adds after the row's choice.
    static let hint = String(localized: "Chooses how Android reaches the internet. Applies the next time the virtual machine starts.")
}

extension AppModel {
    /// The guest's network as the Network row shows it.
    var networkMode: GuestNetworkMode { guest?.network ?? .standard }

    /// The Network row: kept with the guest and read when Android next starts,
    /// so a run keeps the network it started with.
    func setNetworkMode(_ mode: GuestNetworkMode) {
        guard guest != nil, guest?.network != mode else { return }
        guest?.network = mode
        persistNow()
    }
}
