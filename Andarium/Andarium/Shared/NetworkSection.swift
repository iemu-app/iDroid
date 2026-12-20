// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

// MARK: Network

/// How Android reaches the network (`Guest.network`): one row with a menu of
/// the three choices and the chosen one's notes beneath, in a section of its
/// own after Permissions on Home and in the session's Settings. The runtime
/// reads the choice when Android starts, so a change applies at the next
/// start, and the last note says so. Before a guest exists the row is the
/// choice Start sets the guest up with. With the virtual network, which other
/// devices reach only through port forwarding, the section carries the entry
/// to it (`PortForwardingRow`) once a guest exists.
struct NetworkSection: View {
    @Environment(AppModel.self) private var model
    @State private var portForwardingOpen = false

    var body: some View {
        HomeSection(title: NetworkModeWords.sectionTitle) {
            OptionRow(title: NetworkModeWords.rowTitle, symbol: NetworkModeWords.symbol) {
                NetworkMenu()
                    .labelsHidden()
                    .fixedSize()
            }
            .accessibilityHint(NetworkModeWords.hint)
            if model.offersPortForwarding {
                RowDivider()
                PortForwardingRow { portForwardingOpen = true }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 54)
            }
        } footer: {
            NetworkNotes(mode: model.networkMode, note: SectionNote.init)
        }
        .navigationDestination(isPresented: $portForwardingOpen) { PortForwardingPage() }
        .id("network")
    }
}

/// The chosen network's notes as bullets, then when a change applies, each
/// drawn by `note` (Home's section note, or Settings' footer text).
struct NetworkNotes<Note: View>: View {
    let mode: GuestNetworkMode
    let note: (String) -> Note

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(NetworkModeWords.notes(mode), id: \.self) { line in
                note("\u{2022} " + line)
            }
            note(NetworkModeWords.nextStart)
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
/// for the iPhone, iPad or Mac.
enum NetworkModeWords {
    static let sectionTitle: LocalizedStringKey = "Network"
    static let rowTitle = String(localized: "Network")
    /// A globe with the network around it.
    static let symbol = "network"

    /// A choice as its menu names it.
    static func name(_ mode: GuestNetworkMode) -> String {
        switch mode {
        case .host:
            String(localized: "Host network", comment: "A network choice: Android uses this device's own network stack, the default and the fastest.")
        case .transparentProxy:
            String(localized: "Virtual network", comment: "A network choice: Android runs Linux's own network stack, so VPN apps work in Android; other devices reach it through port forwarding.")
        case .none:
            String(localized: "No network", comment: "A network choice: Android has no internet or local network.")
        }
    }

    /// What a choice does, as the bullets beneath the row say it while it is chosen.
    static func notes(_ mode: GuestNetworkMode) -> [String] {
        switch mode {
        case .host:
            [
                String(localized: "Uses this device\u{2019}s own network stack directly.", comment: "A bullet under the Host network choice."),
                String(localized: "VPN apps don\u{2019}t work in Android.", comment: "A bullet under the Host network choice."),
                String(
                    localized: "Android listening on 0.0.0.0 is this device listening on 0.0.0.0: other devices can connect directly.",
                    comment: "A bullet under the Host network choice. 0.0.0.0 is the address that means every interface; keep it as is."),
                String(
                    localized: "Android can\u{2019}t listen on a port that this device already uses.",
                    comment: "A bullet under the Host network choice: a port another app of this device holds."),
            ]
        case .transparentProxy:
            [
                String(localized: "Uses Linux\u{2019}s own network stack.", comment: "A bullet under the Virtual network choice."),
                String(localized: "VPN apps work in Android.", comment: "A bullet under the Virtual network choice."),
                String(
                    localized: "Other devices connect only through port forwarding.",
                    comment: "A bullet under the Virtual network choice; Port forwarding is the entry beneath the choice."),
            ]
        case .none:
            [String(localized: "Android can\u{2019}t reach the internet or your local network.", comment: "The bullet under the No network choice.")]
        }
    }

    /// That a change waits for the next start.
    static let nextStart = String(localized: "A change of Network applies the next time the virtual machine starts.")

    /// What VoiceOver adds after the row's choice.
    static let hint = String(localized: "Chooses how Android reaches the internet. Applies the next time the virtual machine starts.")
}

extension AppModel {
    /// The guest's network as the Network row shows it, or before a guest
    /// exists the one Start sets it up with (`choices`).
    var networkMode: GuestNetworkMode { choices.network }

    /// The Network row: kept with the guest and read when Android next starts,
    /// so a run keeps the network it started with.
    func setNetworkMode(_ mode: GuestNetworkMode) {
        guard choices.network != mode else { return }
        choices.network = mode
        persistNow()
    }
}
