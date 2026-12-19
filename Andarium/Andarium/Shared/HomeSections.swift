// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// A titled section of Home: rows in one glass panel under a small heading,
/// and a note beneath.
struct HomeSection<Content: View, Footer: View>: View {
    private let title: Text
    private let content: Content
    private let footer: Footer

    init(title: LocalizedStringKey, @ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.title = Text(title)
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            title.homeSectionHeading()
            VStack(spacing: 0) { content }
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
            footer
        }
    }
}

extension View {
    /// The small heading above a section's panel.
    func homeSectionHeading() -> some View {
        font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 18)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A note beneath a group whose switch says it for VoiceOver: drawn, and with
/// VoiceOver running not read a second time as a loose element.
struct SpokenNote: View {
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverRunning
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        SectionNote(text).accessibilityHidden(voiceOverRunning)
    }
}

/// One panel of a section that has several, with its note beneath and no
/// heading of its own: the section's heading is above the first group.
struct HomeGroup<Content: View, Footer: View>: View {
    private let content: Content
    private let footer: Footer

    init(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) { content }
                .glassEffect(.regular, in: .rect(cornerRadius: 26))
            footer
        }
    }
}

extension HomeSection where Footer == EmptyView {
    init(title: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.init(title: title, content: content, footer: { EmptyView() })
    }
}

/// A note beneath a section.
struct SectionNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 18)
    }
}

/// One row of a section: the icon tile, the title (and a line under it) and
/// the control on the right. VoiceOver reads the row as its control, which
/// carries the title as its label, preceded by the line under it: "note, title".
struct OptionRow<Control: View>: View {
    let title: String
    /// The tile's glyph: an SF Symbol, unless `asset` names an image.
    var symbol: String?
    var detail: String?
    /// What the line under the title does when it is touched; the line then
    /// reads as a button. None leaves it plain text.
    var detailAction: (() -> Void)?
    /// The capability is off and unreachable: the tile and the words dim.
    var dimmed = false
    /// A template image of the asset catalog drawn in place of a symbol, at
    /// `assetHeight` points (`IconTile(asset:glyphSize:)`).
    var asset: String?
    var assetHeight: CGFloat = 16
    @ViewBuilder var control: Control

    private var tile: IconTile {
        let color: Color = dimmed ? .gray : .accentColor
        if let asset { return IconTile(asset: asset, glyphSize: assetHeight, color: color) }
        return IconTile(symbol: symbol ?? "", color: color)
    }

    var body: some View {
        HStack(spacing: 12) {
            tile
                .opacity(dimmed ? 0.55 : 1)
            VStack(alignment: .leading, spacing: 1) {
                // A long title (a translation) wraps rather than being cut.
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(dimmed ? 0.55 : 1)
                    // The control's own label says it.
                    .accessibilityHidden(true)
                if let detail {
                    if let detailAction {
                        Button(action: detailAction) {
                            HStack(spacing: 4) {
                                Text(detail)
                                Image(systemName: "info.circle")
                            }
                            .font(.footnote)
                            .foregroundStyle(Color.accentColor)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("option-detail-button")
                    } else {
                        // The note is shown whole, however many lines a
                        // translation or a narrow window gives it.
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            control
        }
        .padding(.horizontal, 16)
        .padding(.vertical, detail == nil ? 0 : 6)
        .frame(minHeight: 54)
        .accessibilityElement(children: .combine)
        .modifier(SpokenTitleAfterNote(title: title, note: detailAction == nil ? detail : nil))
    }
}

/// iOS 27 reads a row that has a note as "note, title", the title being the
/// control's own label. iOS 26 reads it as the note alone and keeps the title
/// only as a custom action, so there the label says what iOS 27 says: the note,
/// the joint SwiftUI puts between two labels (an ideographic comma in Japanese
/// and Chinese, a right-to-left mark and the Arabic comma in Arabic) and the
/// title. A note that is a button takes the row's node on both versions and
/// stays as it is, as does a row without a note, which iOS 26 reads as its
/// title.
private struct SpokenTitleAfterNote: ViewModifier {
    let title: String
    let note: String?
    @Environment(\.locale) private var locale

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            content
        } else if let note {
            let joint =
                switch locale.language.languageCode?.identifier {
                case "ja", "zh": "\u{3001}"
                case "ar": "\u{200F}\u{060C} "
                default: ", "
                }
            // A String, so that no catalog key is extracted from it.
            let spoken: String = "\(note)\(joint)\(title)"
            content.accessibilityLabel(spoken)
        } else {
            content
        }
    }
}

/// The rule between two rows of a section.
struct RowDivider: View {
    var body: some View { Divider().padding(.leading, 58) }
}

// MARK: System

/// The guest's system in one section, as rows of one shape: CPU and
/// memory states the vCPUs and RAM, with Edit opening the sheet that changes
/// them; Display states the guest's resolution and how much of the screen it
/// takes, with Change opening their choices (`DisplayRow`), and on a tablet PC
/// mode follows it (`LauncherDesktopRow`); Storage states what the guest's data
/// takes; Snapshots states how many there are and the space they use, with
/// Manage opening them. Where the install has virtual machines to choose from,
/// the Profiles row takes the place of Snapshots (`ProfilesRow`), with its
/// notes beneath the section, and stands there before a guest exists too.
/// Before a guest exists CPU and memory and Display are the choices Start sets
/// it up with (`AppModel.choices`), and there is no Storage or Snapshots yet.
struct SystemSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HomeSection(title: "Virtual machine") {
            SystemRow(
                symbol: "cpu", title: String(localized: "CPU and memory"), subtitle: Self.summary(of: model.choices),
                button: SystemRowButton(
                    title: SystemRowButton.edit, identifier: "home-system-edit",
                    accessibilityName: String(localized: "Edit system"),
                    action: { model.sheet = .system }
                )
            )
            RowDivider()
            DisplayRow()
            if LauncherDesktopRow.offered(model) {
                RowDivider()
                LauncherDesktopRow()
            }
            if let guest = model.guest {
                RowDivider()
                StorageRow(guest: guest)
            }
            if let switcher = model.machines {
                RowDivider()
                ProfilesRow(switcher: switcher)
            } else if model.guest != nil {
                RowDivider()
                SnapshotsRow()
            }
        } footer: {
            if let switcher = model.machines {
                ProfileNotes(switcher: switcher)
            }
        }
    }

    /// "6 vCPUs · 2.5 GiB".
    static func summary(of guest: Guest) -> String {
        MixedDirectionText.line([CountWords.vcpus(guest.cores), Formats.size(mib: guest.memoryMiB)])
    }
}

/// The button at the end of a Virtual machine row.
struct SystemRowButton {
    let title: String
    let identifier: String
    /// What VoiceOver says when the title alone is not enough.
    var accessibilityName: String?
    /// What VoiceOver says the button does, when its name does not.
    var accessibilityHint: String?
    /// What Voice Control answers to, when the name VoiceOver says is not what is drawn; empty: that name.
    var inputLabels: [String] = []
    var isEnabled = true
    /// Drawn as `isEnabled: false` is, and still tapped and read as an ordinary
    /// button: the action tells the person why there is nothing more to do.
    var looksDisabled = false
    let action: () -> Void

    static let edit = String(localized: "Edit")
    static let manage = SnapshotWords.manage

    /// Every title a button of the section has: each button is as wide as the
    /// widest of them, at any text size, so the buttons of the rows share one
    /// width and one edge in every language.
    static let allTitles = [edit, manage]
}

extension VerticalAlignment {
    private struct HeaderCenterID: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[VerticalAlignment.center] }
    }

    /// The middle of a row's title and the line under it. The icon tile and
    /// the button centre on it, so what hangs below the text (a bar and a
    /// note) never moves them off the words they belong to.
    static let headerCenter = VerticalAlignment(HeaderCenterID.self)
}

/// A second line under a row's line, in the accent colour where it says what
/// the next start does.
struct SystemRowNote {
    let text: String
    var accented = false
}

/// One row of the Virtual machine section: the icon tile, the title with one
/// line under it (or two), anything further under that in the same column (a
/// note), and the row's button at the end, where it has one. The text column
/// reads as one accessibility element; the button is the other.
struct SystemRow<Below: View>: View {
    let symbol: String
    let title: String
    let subtitle: String
    let button: SystemRowButton?
    /// What VoiceOver reads for the title and the line under it, where
    /// the written line does not read well.
    var spoken: String?
    var note: SystemRowNote?
    @ViewBuilder var below: Below

    var body: some View {
        HStack(alignment: .headerCenter, spacing: 12) {
            tile
            VStack(alignment: .leading, spacing: 8) {
                heading.alignmentGuide(.headerCenter) { $0[VerticalAlignment.center] }
                below
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if let button { capsule(button) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var tile: some View {
        IconTile(symbol: symbol).accessibilityHidden(true)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let note {
                Text(note.text)
                    .font(.footnote)
                    .foregroundStyle(note.accented ? Color.accentColor : Color.secondary)
            }
        }
        .modifier(SpokenLine(text: spoken))
    }

    @ViewBuilder
    private func capsule(_ button: SystemRowButton) -> some View {
        if button.looksDisabled {
            // Drawn by a disabled button, so that it is the system's own
            // disabled look, and tapped through a clear one over it, which
            // is the one VoiceOver reads.
            Button(action: {}) {
                SystemCapsule(title: button.title, isEnabled: false)
            }
            .buttonStyle(.plain)
            .disabled(true)
            .accessibilityHidden(true)
            .overlay {
                Button(action: button.action) {
                    Color.clear.contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .modifier(RowButtonAccessibility(button: button))
            }
        } else {
            Button(action: button.action) {
                SystemCapsule(title: button.title, isEnabled: button.isEnabled)
            }
            .buttonStyle(.plain)
            .disabled(!button.isEnabled)
            .modifier(RowButtonAccessibility(button: button))
        }
    }
}

/// What a row's button says to VoiceOver, to Voice Control and to a UI test.
private struct RowButtonAccessibility: ViewModifier {
    let button: SystemRowButton

    func body(content: Content) -> some View {
        content
            .accessibilityIdentifier(button.identifier)
            .accessibilityLabel(button.accessibilityName ?? button.title)
            .accessibilityHint(button.accessibilityHint ?? "")
            .modifier(VoiceControlNames(names: button.inputLabels))
    }
}

private struct VoiceControlNames: ViewModifier {
    let names: [String]

    func body(content: Content) -> some View {
        if names.isEmpty {
            content
        } else {
            content.accessibilityInputLabels(names)
        }
    }
}

/// What a control at the end of a Virtual machine row draws: a capsule as wide
/// as the widest title the section's buttons have (`SystemRowButton.allTitles`).
struct SystemCapsule: View {
    let title: String
    var isEnabled = true

    var body: some View {
        ZStack {
            ForEach(SystemRowButton.allTitles, id: \.self) { Text($0).hidden() }
            Text(title)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(isEnabled ? Color.accentColor : Color(.tertiaryLabel))
        .padding(.horizontal, 16)
        .frame(minHeight: 34)
        .background(
            isEnabled ? Color.accentColor.opacity(0.13) : Color(.quaternarySystemFill),
            in: .capsule
        )
        .contentShape(.capsule)
        .fixedSize()
    }
}

extension SystemRow where Below == EmptyView {
    init(
        symbol: String, title: String, subtitle: String, spoken: String? = nil, note: SystemRowNote? = nil,
        button: SystemRowButton?
    ) {
        self.init(
            symbol: symbol, title: title, subtitle: subtitle, button: button, spoken: spoken, note: note,
            below: { EmptyView() })
    }
}

/// A row's title and line as one element that VoiceOver reads as `text`;
/// without `text` the words are read as they are written.
private struct SpokenLine: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text {
            content.accessibilityElement(children: .ignore).accessibilityLabel(text)
        } else {
            content
        }
    }
}

/// The third row of Virtual machine: how many snapshots there are and the space
/// all of them use, with Manage opening the Snapshots sheet. Home reads them
/// when none was read, after an operation and when a run ends, not each time
/// it appears (`SnapshotsModel.reload`).
struct SnapshotsRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let store = model.snapshots
        SystemRow(
            symbol: "clock.arrow.circlepath", title: SnapshotWords.title,
            // Not yet read: the line holds its height and says nothing.
            subtitle: store.listing == nil
                ? "\u{00A0}" : SnapshotWords.homeSubtitle(count: store.count, total: store.total),
            button: SystemRowButton(
                title: SnapshotWords.manage, identifier: "home-snapshots-manage",
                accessibilityName: SnapshotWords.manageAccessibility,
                action: { model.sheet = .snapshots }
            )
        )
        .task { await store.reload() }
    }
}

/// The row that stands for Snapshots where the install has virtual machines
/// to choose from: which one is in use with its snapshots, the choice for the
/// next start when it is another, and Manage, which opens the Profiles sheet.
struct ProfilesRow: View {
    @Environment(AppModel.self) private var model
    let switcher: VirtualMachineSwitcher

    var body: some View {
        let store = model.snapshots
        let summary = ProfilesSummary(
            inUse: switcher.inUseName,
            snapshots: store.listing == nil ? nil : ProfileWords.snapshots(store.count, total: store.total),
            next: switcher.isChangePending ? switcher.nextName : nil,
            isReadable: switcher.isReadable)
        SystemRow(
            symbol: "square.stack.3d.up.fill", title: ProfileWords.title, subtitle: summary.line,
            spoken: summary.spoken(), note: summary.note,
            button: SystemRowButton(
                title: SnapshotWords.manage, identifier: "home-profiles-manage",
                accessibilityName: ProfileWords.manage,
                inputLabels: [SnapshotWords.manage, ProfileWords.manage, ProfileWords.title],
                action: { model.sheet = .profiles }
            )
        )
        .task { await store.reload() }
        .onAppear { switcher.refresh() }
    }
}

// MARK: Permissions

/// What the guest may use of this device: the location, the microphone and the
/// camera, each Off, Ask or On (`PermissionChoice`), in a build that has it and
/// for a release that names it Bluetooth and the clipboard, which apply at the
/// next start, and the haptics on a device that has them. Home and the
/// session's Settings show the same permission rows (`PermissionRowState`).
/// Before a guest exists they are the choices Start sets it up with. The motion
/// sensors are always the guest's where the device has them, so there is no
/// row for them.
struct CapabilitiesSection: View {
    @Environment(AppModel.self) private var model

    /// The rows, top to bottom; VoiceOver reads them in this order.
    enum Row: CaseIterable {
        case location, microphone, camera, bluetooth, clipboard, haptics
    }

    /// The rows a device shows: Haptics only where there is a Taptic Engine
    /// to switch (an iPad, a Mac and the Simulator have none, and a switch
    /// that could do nothing is not shown), and Bluetooth only where it is
    /// offered (`AppModel.bluetoothOffered`), and Clipboard only where the
    /// version and the release offer it (`AppModel.clipboardRowShown`).
    static func rows(hapticsAvailable: Bool, bluetoothOffered: Bool, clipboardOffered: Bool = false) -> [Row] {
        Row.allCases.filter { row in
            switch row {
            case .haptics: hapticsAvailable
            case .bluetooth: bluetoothOffered
            case .clipboard: clipboardOffered
            case .location, .microphone, .camera: true
            }
        }
    }

    var body: some View {
        HomeSection(title: "Permissions") {
            let rows = Self.rows(
                hapticsAvailable: model.hapticsAvailable, bluetoothOffered: model.bluetoothOffered,
                clipboardOffered: model.clipboardRowShown)
            ForEach(Array(rows.enumerated()), id: \.element) { index, row in
                if index > 0 { RowDivider() }
                switch row {
                case .location: PermissionRow(state: model.permissionRow(.location))
                case .microphone: PermissionRow(state: model.permissionRow(.microphone))
                case .camera: PermissionRow(state: model.permissionRow(.camera))
                case .bluetooth: BluetoothRow()
                case .clipboard: ClipboardRow()
                case .haptics: HapticsRow()
                }
            }
        } footer: {
            ForEach(PermissionWords.notes(access: model.cameraAccess), id: \.self) { SectionNote($0) }
        }
        .id("capabilities")
    }
}

/// The words of the permission rows that are not one device's.
enum PermissionWords {
    /// The Microphone row's line while iOS refuses access.
    static let microphoneDenied = String(localized: "Not allowed in Settings")

    /// A choice as its menu names it.
    static func name(_ choice: PermissionChoice) -> String {
        switch choice {
        case .off:
            String(
                localized: "Off",
                comment:
                    "A permission's choice: the virtual machine never gets this device (location, microphone, camera).")
        case .ask:
            String(
                localized: "Ask",
                comment: "A permission's choice: iOS asks for access the first time Android uses this device.")
        case .on:
            String(
                localized: "On",
                comment: "A permission's choice: iOS asks for access now, and the virtual machine gets this device.")
        }
    }

    /// What Ask does, under the rows.
    static let askNote = String(localized: "Ask: iOS asks for access the first time Android uses it.")

    /// The notes under the rows, top to bottom: what Ask does, and that the
    /// device has no camera to share.
    static func notes(access: CameraAccess) -> [String] {
        [askNote] + CameraWords.notes(access: access)
    }

    /// That the last change of the camera waits for the next start
    /// (`CameraModeChange.nextStart`): the session's Settings says so, since
    /// Home shows only before a run.
    static let cameraNextStart = String(
        localized: "A change of Camera applies the next time the virtual machine starts.")

    /// The notes under the rows of the session's Settings.
    static func sessionNotes(access: CameraAccess, cameraWaits: Bool) -> [String] {
        [askNote] + (access.offered && cameraWaits ? [cameraNextStart] : []) + CameraWords.notes(access: access)
    }
}

/// One permission row as every screen that has it draws it: its words, the
/// choice it shows and what choosing does.
struct PermissionRowState {
    let title: String
    let symbol: String
    /// The choice the menu shows (`AppModel.microphoneShown` and the others).
    let shown: PermissionChoice
    var detail: String?
    var detailAction: (() -> Void)?
    /// The device is out of reach: the tile and the words dim.
    var dimmed = false
    /// Nothing can be chosen (a device without a camera).
    var disabled = false
    var hint = ""
    let identifier: String
    let choose: (PermissionChoice) -> Void
}

extension AppModel {
    /// The row of `device`, as Home and Settings draw it.
    func permissionRow(_ device: GuestDevice) -> PermissionRowState {
        switch device {
        case .location:
            let access = locationAuthorization
            let shown = locationShown
            let approximate = access.isApproximate && shown != .off
            return PermissionRowState(
                title: LocationWords.title, symbol: "location.fill", shown: shown,
                detail: LocationWords.detail(for: access, shownOn: shown != .off),
                detailAction: approximate ? { [weak self] in self?.permissionPrompt = .location } : nil,
                dimmed: access.refuses, hint: LocationWords.hint(for: access, shownOn: shown != .off),
                identifier: "permission-location", choose: { [weak self] in self?.setLocation($0) })
        case .microphone:
            let denied = microphoneState == .denied
            return PermissionRowState(
                title: String(localized: "Microphone"), symbol: "mic.fill", shown: microphoneShown,
                detail: denied ? PermissionWords.microphoneDenied : nil, dimmed: denied,
                hint: denied
                    ? String(
                        localized:
                            "\(AppName.display) is not allowed to use the microphone. Turning this on offers to open Settings."
                    ) : "",
                identifier: "permission-microphone", choose: { [weak self] in self?.setMicrophone($0) })
        case .camera:
            let access = cameraAccess
            return PermissionRowState(
                title: CameraWords.title, symbol: "camera.fill", shown: cameraShown,
                detail: CameraWords.detail(for: access), dimmed: access.refuses, disabled: !access.offered,
                hint: CameraWords.hint(for: access),
                identifier: "permission-camera", choose: { [weak self] in self?.setCamera($0) })
        }
    }
}

/// The menu of a permission row: Off, Ask and On.
struct PermissionMenu: View {
    let state: PermissionRowState

    var body: some View {
        Picker(state.title, selection: Binding(get: { state.shown }, set: { state.choose($0) })) {
            ForEach(PermissionChoice.allCases, id: \.self) { choice in
                Text(PermissionWords.name(choice)).tag(choice)
            }
        }
        .pickerStyle(.menu)
        .disabled(state.disabled)
        .accessibilityIdentifier(state.identifier)
    }
}

/// A permission row of Home: the tile, the title and its
/// line, and the menu.
struct PermissionRow: View {
    let state: PermissionRowState

    var body: some View {
        OptionRow(
            title: state.title, symbol: state.symbol, detail: state.detail, detailAction: state.detailAction,
            dimmed: state.dimmed
        ) {
            PermissionMenu(state: state)
                .labelsHidden()
                .fixedSize()
        }
        .accessibilityHint(state.hint)
    }
}

/// What the guest's Bluetooth Low Energy apps see: this device's radio, from
/// the next start, for devices that need no pairing. The switch is read when
/// the guest starts and never during a run, so it is on Home, which shows only
/// while no guest runs. The Simulator has no radio: the switch is disabled with
/// a note.
struct BluetoothRow: View {
    @Environment(AppModel.self) private var model

    /// The Bluetooth mark, drawn from its geometry as a template image of the
    /// asset catalog (`BluetoothMark.imageset`): SF Symbols has no public
    /// glyph for it. It is 18 points tall in the tile, which is the size and
    /// weight of the neighbouring symbols.
    static let iconAsset = "BluetoothMark"
    static let iconHeight: CGFloat = 18

    var body: some View {
        let access = model.bluetoothAccess
        OptionRow(
            title: BluetoothWords.title,
            detail: BluetoothWords.detail(for: access), dimmed: access.refuses,
            asset: Self.iconAsset, assetHeight: Self.iconHeight
        ) {
            Toggle(
                BluetoothWords.title,
                isOn: Binding(
                    get: { model.bluetoothShownOn },
                    set: { model.setBluetooth($0) }
                )
            )
            .labelsHidden()
            .disabled(!access.offered)
            .accessibilityIdentifier("home-bluetooth-switch")
        }
        .accessibilityHint(BluetoothWords.hint(for: access))
    }
}

/// Text copied in Android and on this device, from the next start. The switch
/// is read when the guest starts and never during a run, so it is on Home,
/// which shows only while no guest runs. Drawn only where automatic sync is
/// offered (`ClipboardFeature`).
struct ClipboardRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        OptionRow(title: ClipboardWords.title, symbol: "doc.on.clipboard") {
            Toggle(
                ClipboardWords.title,
                isOn: Binding(
                    get: { model.clipboardShownOn },
                    set: { model.setClipboard($0) }
                )
            )
            .labelsHidden()
            .accessibilityIdentifier("home-clipboard-switch")
        }
    }
}

/// What the guest plays on this device's Taptic Engine: Android's vibrator
/// and haptic feedback. A game controller's rumble is the controller's and
/// stays as it is. It asks iOS for nothing, so it is a switch, on until the
/// person turns it off.
struct HapticsRow: View {
    @Environment(AppModel.self) private var model

    /// The vibrating phone, which reads as haptics where "waveform" reads as
    /// sound.
    static let symbol = "iphone.radiowaves.left.and.right"

    var body: some View {
        OptionRow(title: String(localized: "Haptics"), symbol: Self.symbol) {
            Toggle(
                "Haptics",
                isOn: Binding(
                    get: { model.hapticsOn },
                    set: { model.setHaptics($0) }
                )
            )
            .labelsHidden()
            .accessibilityIdentifier("home-haptics-switch")
        }
    }
}

/// When iOS has refused the microphone there is nothing to ask again: say so,
/// and offer Andarium's page in Settings.
struct MicrophoneAccessAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        content.alert(
            "Allow microphone access",
            isPresented: Binding(
                get: { model.permissionPrompt == .microphone },
                set: { if !$0 { model.permissionPrompt = nil } }
            )
        ) {
            Button("Open Settings") { model.openMicrophoneSettings() }
            Button("Not now", role: .cancel) {}
        } message: {
            Text(String(localized: "Turn on Microphone for \(AppName.display) in Settings.").keepingTogether)
        }
    }
}

extension View {
    func microphoneAccessAlert() -> some View { modifier(MicrophoneAccessAlert()) }
}

/// When iOS refuses the location, or gives only an approximate one, there is
/// nothing to ask: say why, and offer Andarium's page in Settings where it has
/// the way out.
struct LocationAccessAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        let words = LocationWords.alert(for: model.locationAuthorization)
        content.alert(
            words?.title ?? "",
            isPresented: Binding(
                get: { model.permissionPrompt == .location && words != nil },
                set: { if !$0, model.permissionPrompt == .location { model.permissionPrompt = nil } }
            )
        ) {
            if words?.offersSettings == true {
                Button("Open Settings") { model.openLocationSettings() }
                Button("Not now", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text((words?.message ?? "").keepingTogether)
        }
    }
}

extension View {
    func locationAccessAlert() -> some View { modifier(LocationAccessAlert()) }
}

/// When iOS refuses the camera, or the device's settings restrict it, there is
/// nothing to ask: say why, and offer Andarium's page in Settings where it has
/// the way out.
struct CameraAccessAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        let words = CameraWords.alert(for: model.cameraAccess)
        content.alert(
            words?.title ?? "",
            isPresented: Binding(
                get: { model.permissionPrompt == .camera && words != nil },
                set: { if !$0, model.permissionPrompt == .camera { model.permissionPrompt = nil } }
            )
        ) {
            if words?.offersSettings == true {
                Button("Open Settings") { model.openCameraSettings() }
                Button("Not now", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text((words?.message ?? "").keepingTogether)
        }
    }
}

extension View {
    func cameraAccessAlert() -> some View { modifier(CameraAccessAlert()) }
}

/// When iOS refuses Bluetooth, or the device's settings restrict it, there is
/// nothing to ask: say why, and offer Andarium's page in Settings where it has
/// the way out.
struct BluetoothAccessAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        let words = BluetoothWords.alert(for: model.bluetoothAccess)
        content.alert(
            words?.title ?? "",
            isPresented: Binding(
                get: { model.permissionPrompt == .bluetooth && words != nil },
                set: { if !$0, model.permissionPrompt == .bluetooth { model.permissionPrompt = nil } }
            )
        ) {
            if words?.offersSettings == true {
                Button("Open Settings") { model.openBluetoothSettings() }
                Button("Not now", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text((words?.message ?? "").keepingTogether)
        }
    }
}

extension View {
    func bluetoothAccessAlert() -> some View { modifier(BluetoothAccessAlert()) }
}

// MARK: Performance

/// Performance: what the guest runs with, in one section under one heading,
/// as rows top to bottom, each a panel with its note beneath: JIT's status
/// where a build can have it (`AppModel.jitAvailable`). The heading is drawn
/// once, above the first row (`rows`), and with no row the section draws
/// nothing, heading included, whatever the reason there is none. The rows are
/// closer together than two sections are. JIT is a status, not a switch: it
/// turns on by itself when a debugger the person attached prepares it
/// (`JitStatusGroup`), and where StikDebug can be opened its panel has the
/// control that asks StikDebug to attach (`AppModel.jitTurnOnOffered`); its note
/// says that JIT is experimental, in every state. AOT has no row: the
/// translated libraries are always on. "120 Hz" is in the Display sheet.
struct HomePerformanceSection: View {
    @Environment(AppModel.self) private var model
    #if !NO_JIT
    @AccessibilityFocusState private var jitRowFocused: Bool
    #endif

    /// A row of the section, top to bottom.
    enum Row: CaseIterable {
        case jit
    }

    /// The rows the build and the state draw; the section is these and nothing
    /// else, so a row that is left out here is left out of the section, and no
    /// row leaves no section. The JIT row needs a build that has the JIT
    /// (`AppModel.offersJit`: not the AltStore configuration's) and a runtime
    /// that offers it.
    static func rows(jitAvailable: Bool, offersJit: Bool) -> [Row] {
        Row.allCases.filter { row in
            switch row {
            case .jit: offersJit && jitAvailable
            }
        }
    }

    var body: some View {
        let rows = Self.rows(jitAvailable: model.jitAvailable, offersJit: model.offersJit)
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Performance").homeSectionHeading()
                VStack(alignment: .leading, spacing: Self.groupSpacing) {
                    #if !NO_JIT
                    if rows.contains(.jit) {
                        JitStatusGroup(
                            look: model.jitLook,
                            turnOn: model.jitTurnOnOffered ? { model.turnOnJit() } : nil,
                            focused: $jitRowFocused
                        )
                        // A debugger attached while Home was away, or from the
                        // computer, is served when Home shows.
                        .task { model.prepareJitIfAttached() }
                        // After a Stop at the boot screen's question: VoiceOver
                        // goes to the row, which says where JIT stands, once the
                        // screen has scrolled to it (`HomeView`).
                        .task(id: model.jitRowFocusPending) {
                            guard model.jitRowFocusPending else { return }
                            try? await Task.sleep(for: .milliseconds(600))
                            jitRowFocused = true
                            model.jitRowFocusPending = false
                        }
                    }
                    #endif
                }
            }
            .id("performance")
        }
    }

    /// The space between two rows of the section: half what Home leaves
    /// between two sections, so that the rows read as one section.
    static let groupSpacing: CGFloat = 14
}

// MARK: Backup

/// Whether iCloud and computer backups of this device take the guest's data.
struct BackupOption: View {
    @Binding var isOn: Bool

    var body: some View {
        OptionRow(title: String(localized: "Include in backups"), symbol: "icloud.fill") {
            Toggle("Include in backups", isOn: $isOn).labelsHidden()
        }
    }
}

/// What the Include in backups row does to iCloud and computer backups.
/// Snapshots are never in a backup, which the note says once there are some.
struct BackupNote: View {
    var hasSnapshots = false

    var body: some View {
        SectionNote(SnapshotWords.backupNote(hasSnapshots: hasSnapshots))
    }
}

struct BackupSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let guest = model.guest {
            HomeSection(title: "Backup") {
                BackupOption(
                    isOn: Binding(
                        get: { guest.includeInBackups },
                        set: { model.guest?.includeInBackups = $0 }
                    ))
            } footer: {
                BackupNote(hasSnapshots: model.snapshots.count > 0)
            }
            .id("backup")
        }
    }
}
