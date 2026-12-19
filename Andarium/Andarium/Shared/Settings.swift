// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings while the guest runs, opened from the side keys. It slides up over
/// the guest, which keeps running behind it: install an app from Files and
/// browse the guest's files (the first sections, where the side keys' tip
/// points), watch the stats, set how far the closed side keys fade when left
/// alone, change the permissions and the network, connect a computer with adb,
/// make a bug report, turn Android's screen reader on and off, choose what
/// Android does when they leave (its own Background section) and, last,
/// Factory Reset. An operation on the guest dismisses Settings and shows the
/// full-screen progress, and then how it ended. It opens at half height, or at
/// the full height, and while VoiceOver runs it has the full height alone.
struct SessionSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    /// The command whose copy button was pressed last, until its feedback ends.
    @State private var copied: String?
    @State private var copyReset: Task<Void, Never>?
    @State private var confirmingStop = false
    @State private var filesBarInset: CGFloat = 0
    @State private var filesBarHeight: CGFloat = 0
    @State private var detent: PresentationDetent
    /// VoiceOver runs: the full height alone, and nothing behind the sheet
    /// takes a touch.
    private let voiceOver: Bool
    /// The Add to Home Screen page is pushed.
    @State private var addToHomeOpen = false
    /// The Port forwarding page is pushed.
    @State private var portForwardingOpen = false
    /// The ADB Keys page is pushed.
    @State private var adbKeysOpen = false
    @AppStorage(LauncherMode.desktopKey) private var pcModeOn = false

    init(large: Bool, voiceOver: Bool = false) {
        self.voiceOver = voiceOver
        _detent = State(initialValue: large || voiceOver ? .large : .medium)
    }

    var body: some View {
        let session = model.session
        NavigationStack(path: fileRoute) {
            ScrollViewReader { proxy in
                List {
                    if offersInstall { apps }
                    if normalSession, model.capabilities.guestFiles, model.fileBrowser != nil { files }
                    if model.capabilities.statistics { stats(session) }
                    sideKeys
                    if normalSession { PerformanceSection() }
                    if normalSession { permissions }
                    if normalSession { network }
                    if normalSession, model.guestOffersPCMode { pcMode }
                    if model.host.supportsPointer { pointer }
                    if let probe = model.inputProbe { inputProbe(probe) }
                    if normalSession, model.capabilities.adbOverNetwork || model.offersPortForwarding {
                        developer(session)
                    }
                    if normalSession, model.capabilities.bugReport { diagnostics }
                    if normalSession, model.offersAccessibilityBridge {
                        accessibilityBridge(session)
                    } else if normalSession, model.capabilities.screenReader {
                        accessibility(session)
                    }
                    clipboard
                    background
                    if normalSession { factoryReset }
                }
                .task {
                    guard let target = model.sessionPreset.settingsScroll else { return }
                    try? await Task.sleep(for: .milliseconds(500))
                    proxy.scrollTo(target, anchor: .top)
                }
                .task {
                    // A launch argument of the preview opens the page directly.
                    guard model.sessionPreset.portForwardPage, model.offersPortForwarding else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    portForwardingOpen = true
                }
                .task {
                    guard model.sessionPreset.addToHomePage, model.hostOffersAddToHomeScreen else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    addToHomeOpen = true
                }
            }
            .listSectionSpacing(.compact)
            .endingAboveFilesBar(filesBarHeight)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", action: close)
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                if let browser = model.fileBrowser {
                    FolderPage(browser: browser, route: route, close: close)
                }
            }
            .navigationDestination(isPresented: $portForwardingOpen) { PortForwardingPage() }
            .navigationDestination(isPresented: $addToHomeOpen) {
                AddToHomeScreenPage(query: model.sessionPreset.addToHomeQuery ?? "")
            }
            .navigationDestination(isPresented: $adbKeysOpen) {
                AdbKeysPage()
            }
        }
        #if FEEDBACK_MAIL
        .sendFeedbackSheet(model)
        #endif
        // A picker that failed (Install APK and the file browser's Import are
        // here): the alert is the sheet's own, which keeps the sheet open.
        .background {
            Color.clear
                .accessibilityHidden(true)
                .alert(
                    model.documentPickerProblem?.title ?? "",
                    isPresented: Binding(
                        get: { model.documentPickerProblem != nil },
                        set: { if !$0 { model.documentPickerProblem = nil } }),
                    presenting: model.documentPickerProblem
                ) { _ in
                    Button("OK", role: .cancel) {}
                } message: { problem in
                    Text(problem.message.keepingTogether)
                }
        }
        // The rows' own alerts (iOS refuses a device) and Factory Reset's
        // question, the sheet's own so that they show over it.
        .background {
            Color.clear
                .accessibilityHidden(true)
                .microphoneAccessAlert()
                .locationAccessAlert()
                .cameraAccessAlert()
                .factoryResetAlert()
        }
        .environment(\.filesBarHeight, filesBarHeight)
        // The bar is outside the pages, so folders slide under it.
        .safeAreaBar(edge: .bottom) {
            if let browser = model.fileBrowser,
               (model.filesAvailable && browser.browsing) || browser.transfer != nil || browser.conflict != nil {
                FilesBar(browser: browser, usable: model.filesAvailable, bottomInset: filesBarInset)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .readFilesBarHeight(into: $filesBarHeight)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { filesBarInset = $0 }
        .animation(.snappy, value: model.fileBrowser?.browsing)
        // A running transfer would end with the sheet, and so would a forward's
        // draft that is not applied.
        .interactiveDismissDisabled(model.fileBrowser?.running == true || model.session.portForwarding.draftPending)
        .confirmationDialog("Stop the transfer?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop and Close", role: .destructive) {
                model.fileBrowser?.closeTransfer()
                dismiss()
            }
            Button("Keep Going", role: .cancel) {}
        }
        // A browser wants the room.
        .onChange(of: model.fileBrowser?.browsing) { _, browsing in
            if browsing == true { detent = .large }
        }
        .task { await model.watchSettings() }
        .onDisappear {
            model.fileBrowser?.sheetClosed()
            model.documentPickerProblem = nil
        }
        .presentationDetents(voiceOver ? [.large] : [.medium, .large], selection: $detent)
        .presentationSizing(SettingsSizing(page: voiceOver))
        .presentationBackground(Color(.systemGroupedBackground))
        .presentationBackgroundInteraction(voiceOver ? .disabled : .enabled(upThrough: .medium))
        // VoiceOver turned on with the sheet up. It stays at the full height
        // when VoiceOver turns off again, until it is dragged down.
        .onChange(of: voiceOver) { _, on in
            if on { detent = .large }
        }
        // The picker takes a copy of the file (`CopyDocumentPicker`).
        .documentCopyPicker(isPresented: $importing, types: InstallRefusal.pickerTypes) { result in
            switch result {
            case .success(let picked):
                guard let url = picked.urls.first else { return }
                model.installPicked(url, staged: picked.folder)
                dismiss()
            case .failure(let error):
                model.documentPickerFailed(error, title: AppModel.installFailure)
            }
        }
    }

    private var fileRoute: Binding<[FolderRoute]> {
        Binding(get: { model.fileBrowser?.route ?? [] }, set: { model.fileBrowser?.route = $0 })
    }

    /// Done, here or on a folder. A running transfer would end with the
    /// sheet, so that is asked first.
    private func close() {
        if model.fileBrowser?.running == true {
            confirmingStop = true
        } else {
            dismiss()
        }
    }

    /// The guest's operations are for a session whose Android runs.
    private var normalSession: Bool {
        if case .running(.normal) = model.phase { return true }
        return false
    }

    /// Whether this session has Install APK: the rule the side keys' tip
    /// reads to point here, one function for both.
    private var offersInstall: Bool {
        guard case .running(let mode) = model.phase else { return false }
        return model.capabilities.offersApkInstall(in: mode)
    }

    // MARK: Clipboard

    /// The system's Paste control, which sends the text of the device's
    /// pasteboard to Android's: the one way to paste without a keyboard, and
    /// the one that reads the pasteboard with no prompt. It is here only while
    /// the run has the clipboard.
    @ViewBuilder
    private var clipboard: some View {
        if normalSession, let paste = model.clipboardPaste {
            Section {
                ClipboardPasteControl(paste: paste)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("settings-clipboard-paste")
            } header: {
                Text(ClipboardWords.title)
            }
            .id("clipboard")
        }
    }

    // MARK: Background

    /// Home's "When you leave", the same row with the same choices and notes,
    /// so the choice can change while Android runs: the leave after reads it
    /// (`AppModel.setBackgroundMode`). A section of its own, under the title
    /// Home's has, below the others, drawn where Home's is (there is a choice).
    @ViewBuilder
    private var background: some View {
        if normalSession, let guest = model.guest, model.backgroundOffer.isChoice {
            let inForce = model.backgroundOffer.effective(guest.background)
            Section {
                BackgroundModeRow(inForce: inForce, padded: false, identifier: "settings-background-menu")
            } header: {
                Text(BackgroundWords.sectionTitle)
            } footer: {
                Text(BackgroundWords.note(inForce))
            }
            .id("background")
        }
    }

    // MARK: Permissions

    /// The permission rows of Home (`PermissionRowState`)
    /// and Haptics. The location, the microphone and the haptics change at
    /// once; the camera changes at once only where the run's Android follows a
    /// change (its release says so to the runtime), and the notes say what
    /// holds for any other: the change applies at the next start.
    private var permissions: some View {
        Section {
            // Bluetooth and the clipboard are read when Android starts: they
            // are Home's alone.
            ForEach(CapabilitiesSection.rows(hapticsAvailable: model.hapticsAvailable, bluetoothOffered: false), id: \.self) { row in
                switch row {
                case .location: SettingsPermissionRow(state: model.permissionRow(.location))
                case .microphone: SettingsPermissionRow(state: model.permissionRow(.microphone))
                case .camera: SettingsPermissionRow(state: model.permissionRow(.camera))
                case .bluetooth, .clipboard: EmptyView()
                case .haptics:
                    Toggle(isOn: Binding(get: { model.hapticsOn }, set: { model.setHaptics($0) })) {
                        HStack(spacing: 12) {
                            IconTile(symbol: HapticsRow.symbol)
                            Text("Haptics")
                        }
                    }
                    .accessibilityIdentifier("settings-haptics")
                }
            }
        } header: {
            Text("Permissions")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(PermissionWords.sessionNotes(
                    access: model.cameraAccess, cameraWaits: model.session.cameraChangeWaits), id: \.self) { Text($0) }
            }
        }
        .id("permissions")
    }

    // MARK: Network

    /// How Android reaches the network (`NetworkSection` on Home): the run
    /// keeps the network it started with, so the notes say a change waits for
    /// the next start.
    private var network: some View {
        Section {
            NetworkMenu(identifier: "settings-network-mode") {
                HStack(spacing: 12) {
                    IconTile(symbol: NetworkModeWords.symbol)
                    Text(NetworkModeWords.rowTitle)
                }
            }
            .accessibilityHint(NetworkModeWords.hint)
        } header: {
            Text(NetworkModeWords.sectionTitle)
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(NetworkModeWords.notes, id: \.self) { Text($0) }
            }
        }
        .id("network")
    }

    // MARK: Factory Reset

    /// Factory Reset, last: confirmed, Android powers off, the virtual machine
    /// is erased and Home shows with its choices
    /// (`AppModel.factoryResetFromSettings`).
    private var factoryReset: some View {
        Section {
            Button {
                model.confirmingFactoryReset = true
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "arrow.counterclockwise", color: .red)
                    Text("Factory Reset\u{2026}")
                        .foregroundStyle(.red)
                    Spacer()
                }
            }
            .disabled(model.busy != nil)
            .accessibilityIdentifier("settings-factory-reset")
        }
        .id("factory-reset")
    }

    // MARK: Accessibility

    /// Android's screen reader, TalkBack or another, and Android's own
    /// Accessibility page. The switch follows what Android reports, read while
    /// Settings is open (`AppModel.watchSettings`), and the line under it says
    /// every state the switch cannot: not read yet, no answer, no screen reader
    /// in the image, one that only Android's page can turn off, a change under
    /// way or failed, a transfer that holds the channel.
    private func accessibility(_ session: SessionState) -> some View {
        let reader = session.reader
        let row = model.screenReaderRow
        let unavailable = row == .unavailable
        return Section {
            Toggle(isOn: Binding(get: { reader.isOn }, set: { model.setScreenReader($0) })) {
                HStack(spacing: 12) {
                    IconTile(symbol: "accessibility", color: unavailable ? .gray : .accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ScreenReaderWords.title)
                        if let line = row.line {
                            Text(line)
                                .font(.footnote)
                                .foregroundStyle(row.isFailure ? Color.red : Color.secondary)
                        }
                        if case .failed(_, let reason) = row {
                            Text(reason.keepingTogether)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .disabled(!model.screenReaderCanChange)
            .accessibilityIdentifier("settings-talkback")
            if row.offersTryAgain {
                Button(ScreenReaderWords.tryAgain) {
                    switch row {
                    case .failed(let on, _): model.setScreenReader(on)
                    default: Task { await model.refreshScreenReader() }
                    }
                }
                .accessibilityIdentifier("settings-talkback-try-again")
            }
            Button {
                // Android's page opens on the virtual machine's screen, behind the sheet.
                dismiss()
                model.openAccessibilitySettings()
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "slider.horizontal.3", color: reader.isOn ? .accentColor : .gray)
                    Text(ScreenReaderWords.androidSettings)
                        .foregroundStyle(reader.isOn ? Color.accentColor : Color.secondary)
                    Spacer()
                }
            }
            // VoiceOver can read Android's page only while the screen reader is on.
            .disabled(!reader.isOn)
            .accessibilityIdentifier("settings-accessibility-settings")
        } header: {
            Text(ScreenReaderWords.section)
        } footer: {
            Text(unavailable ? ScreenReaderWords.footerUnavailable : ScreenReaderWords.footer)
        }
        .id("accessibility")
    }

    /// For a guest whose accessibility tree VoiceOver reads itself: the
    /// bridge without VoiceOver or Switch Control, which the system does not
    /// say Voice Control and Full Keyboard Access are; direct touch while it
    /// is on; and Android's own Accessibility page.
    private func accessibilityBridge(_ session: SessionState) -> some View {
        Section {
            Toggle(isOn: Binding(get: { model.accessibilityAlwaysOn }, set: { model.setAccessibilityAlwaysOn($0) })) {
                HStack(spacing: 12) {
                    IconTile(symbol: "accessibility")
                    Text(AccessibilityBridgeWords.alwaysOn)
                }
            }
            .accessibilityIdentifier("settings-accessibility-always-on")
            if session.accessibilityBridgeOn {
                Toggle(isOn: Binding(get: { session.directTouch }, set: { model.setDirectTouch($0) })) {
                    HStack(spacing: 12) {
                        IconTile(symbol: "hand.point.up.left", color: .orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(AccessibilityBridgeWords.directTouch)
                            Text(AccessibilityBridgeWords.directTouchFooter)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityIdentifier("settings-direct-touch")
            }
            Button {
                // Android's page opens on the virtual machine's screen, behind the sheet.
                dismiss()
                model.openAndroidAccessibilitySettings()
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "slider.horizontal.3")
                    Text(ScreenReaderWords.androidSettings)
                    Spacer()
                }
            }
            .accessibilityIdentifier("settings-accessibility-settings")
        } header: {
            Text(ScreenReaderWords.section)
        } footer: {
            Text(AccessibilityBridgeWords.alwaysOnFooter)
        }
        .id("accessibility")
    }

    // MARK: File browser

    private var files: some View {
        Section("File browser") {
            NavigationLink(value: FolderRoute(path: GuestPath.root)) {
                HStack(spacing: 12) {
                    IconTile(symbol: "folder.fill")
                    Text("Internal storage")
                }
            }
        }
    }

    // MARK: Diagnostics

    /// Tapping the row starts at once.
    private var diagnostics: some View {
        Section("Diagnostics") {
            #if FEEDBACK_MAIL
            if model.feedbackAddress != nil { SendFeedbackEntrance() }
            #endif
            Button {
                dismiss()
                model.createBugReport()
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "ladybug.fill")
                    Text("Create bug report\u{2026}")
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                }
            }
            // The guest's one adb channel is busy with the transfer.
            .disabled(model.fileBrowser?.busy == true)
        }
        .id("diagnostics")
    }

    // MARK: Apps

    private var apps: some View {
        Section("Apps") {
            Button {
                importing = true
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "square.and.arrow.down.fill")
                    // The name gets its width first: it wraps only when the
                    // line is too narrow for it alone, and the hint beside
                    // it gives way.
                    Text("Install APK\u{2026}")
                        .foregroundStyle(Color.accentColor)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    Text("From Files")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .disabled(model.fileBrowser?.busy == true)
            // Offered while Android runs and its image lists apps.
            if model.offersAddToHomeScreen { AddToHomeScreenRow { addToHomeOpen = true } }
        }
    }

    // MARK: Developer

    /// ADB over network with its footer, and, as a group of its own under that
    /// footer, the entrance to port forwarding, so the footer describes the
    /// toggle alone.
    @ViewBuilder
    private func developer(_ session: SessionState) -> some View {
        if model.capabilities.adbOverNetwork { adbOverNetwork(session) }
        if model.offersPortForwarding {
            Section {
                PortForwardingRow { portForwardingOpen = true }
            } header: {
                // The group stands alone only where there is no ADB section above it.
                if !model.capabilities.adbOverNetwork { Text("Developer") }
            }
            .id(model.capabilities.adbOverNetwork ? "port-forwarding" : "developer")
        }
    }

    /// The Developer section: ADB over network with its footer.
    private func adbOverNetwork(_ session: SessionState) -> some View {
        Section {
            Toggle(isOn: Binding(get: { session.adb }, set: { model.setAdbOverNetwork($0) })) {
                HStack(spacing: 12) {
                    IconTile(symbol: "terminal.fill", color: session.adb ? .accentColor : .gray)
                    Text("ADB over network")
                }
            }
            .disabled(!session.adb && !model.adbOverNetworkAvailable)
            AdbPortField(port: model.adbNetworkPort) { model.setAdbNetworkPort($0) }
            AdbKeysRow { adbKeysOpen = true }
            if session.adb {
                if let address = session.adbAddress {
                    connectCommand(
                        "adb connect \(address):\(String(model.adbNetworkPort))",
                        heading: "On a computer on the same network, run:")
                } else {
                    Text("Only apps on this device can connect until this device joins Wi-Fi.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
                // The listener is open to the device's own apps with or without Wi-Fi.
                connectCommand(
                    "adb connect 127.0.0.1:\(String(model.adbNetworkPort))",
                    heading: "In an app on this device, run:")
            }
        } header: {
            Text("Developer")
        } footer: {
            if let problem = session.adbProblem {
                Text(problem).foregroundStyle(.red)
            } else if session.adb {
                Text("Android asks before a new computer or app connects. This turns off when Android stops or USB debugging goes off.")
            } else if !model.adbOverNetworkAvailable {
                Text("Turn on USB debugging in Android\u{2019}s Developer options first.")
            } else {
                Text("Lets a computer on your network, or an app on this device, connect with adb.")
            }
        }
        .id("developer")
    }

    /// The command to type, under the line that says where, with a button that
    /// copies it.
    private func connectCommand(_ command: String, heading: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(heading)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Text(command)
                    .font(.system(.callout, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = command
                    withAnimation(.snappy) { copied = command }
                    // The feedback of an earlier press does not end this one's.
                    copyReset?.cancel()
                    copyReset = Task {
                        try? await Task.sleep(for: .seconds(1.6))
                        guard !Task.isCancelled else { return }
                        withAnimation(.snappy) { copied = nil }
                    }
                } label: {
                    Image(systemName: copied == command ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 15, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(copied == command ? "Copied" : "Copy command")
                // Two rows have this button: the command tells them apart.
                .accessibilityValue(command)
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .frame(minHeight: 46)
            .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 12, style: .continuous))
        }
        .padding(.vertical, 4)
    }

    // MARK: Pointer

    /// Off, Android sees a mouse with its own cursor; on, the pointer's clicks
    /// are touches, as a game that only understands touch needs.
    /// PC mode, switched while the guest runs: its windows become full-screen
    /// apps again, or the app in front a window (`LauncherDesktopRow`).
    private var pcMode: some View {
        Section {
            Toggle(isOn: $pcModeOn) {
                rowLabel("PC Mode", symbol: "macwindow.on.rectangle")
            }
            .accessibilityIdentifier("session-pc-mode-switch")
        } footer: {
            Text("Apps open in windows over a taskbar.")
        }
    }

    private var pointer: some View {
        Section {
            Toggle(isOn: Binding(get: { model.pointerAsTouch }, set: { model.setPointerAsTouch($0) })) {
                rowLabel("Use the pointer as touch", symbol: "cursorarrow.click")
            }
            .accessibilityIdentifier("pointerAsTouch")
        }
    }

    /// The text field a UI test types into while Settings is open.
    private func inputProbe(_ probe: InputProbe) -> some View {
        @Bindable var probe = probe
        return Section {
            TextField(text: $probe.fieldText) { Text(verbatim: "Input probe") }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("inputProbeField")
        }
    }

    // MARK: Side keys

    /// How far the closed side keys fade once left alone, from 20 to 100
    /// percent (`SideKeysOverlay`).
    private var sideKeys: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                // The slider is the row's one stop: it carries the title and the
                // value, so the line above it is for the eye alone. Each text is
                // hidden as well as the line: hiding the line alone left its title
                // a stop of its own once Settings was hosted a second time.
                LabeledContent {
                    value(Self.percent(model.sideKeysIdleOpacity))
                        .accessibilityHidden(true)
                } label: {
                    rowLabel("Side keys opacity when idle", symbol: "capsule.portrait")
                        .accessibilityHidden(true)
                }
                .accessibilityHidden(true)
                Slider(
                    value: Binding(
                        get: { model.sideKeysIdleOpacity },
                        set: { model.sideKeysIdleOpacity = SideKeysPreference.clampedIdleOpacity($0) }),
                    in: SideKeysPreference.minimumIdleOpacity...1,
                    step: SideKeysPreference.idleOpacityStep
                )
                .accessibilityLabel("Side keys opacity when idle")
                .accessibilityValue(Self.percent(model.sideKeysIdleOpacity))
                .accessibilityIdentifier("sideKeysIdleOpacity")
            }
        }
        .id("sideKeys")
    }

    private static func percent(_ opacity: Double) -> String {
        opacity.formatted(.percent.precision(.fractionLength(0)))
    }

    // MARK: Stats

    private func stats(_ session: SessionState) -> some View {
        @Bindable var session = session
        let memoryMiB = model.guest?.memoryMiB ?? Limits.defaultMemoryRangeMiB.lowerBound
        let jit = model.runOnJit
        return Section("Stats") {
            LabeledContent {
                HStack(spacing: 10) {
                    // The engine this run is on, where there is one to say.
                    if let jit { JitTag(jit: jit) }
                    Sparkline(values: session.readout.history)
                        .frame(width: 44, height: 18)
                    value(session.readout.cpuText)
                        .frame(minWidth: 44, alignment: .trailing)
                }
            } label: {
                rowLabel("CPU", symbol: "cpu")
            }
            // The rows read the statistics while the section shows; the CPU
            // row stands for it, since a modifier on the section would apply
            // to every row.
            .onAppear { model.statistics(.settings, visible: true) }
            .onDisappear { model.statistics(.settings, visible: false) }
            LabeledContent {
                usage(session.readout.memoryText(of: memoryMiB), share: session.readout.memoryFraction(of: memoryMiB))
            } label: {
                rowLabel("Memory", symbol: "memorychip")
            }
            LabeledContent {
                usage(session.readout.vramText, share: session.readout.vramFraction)
            } label: {
                rowLabel("VRAM", symbol: "cube")
            }
            LabeledContent {
                value(session.readout.fpsText)
            } label: {
                rowLabel("Frame rate", symbol: "speedometer")
            }
            Toggle(isOn: $session.showStats.animation(.snappy)) {
                rowLabel("Show on screen", symbol: "rectangle.topthird.inset.filled")
            }
        }
        .id("stats")
    }

    /// A figure of memory in use after a bar of its share, as the CPU
    /// figure follows its sparkline.
    private func usage(_ text: String, share: Double?) -> some View {
        HStack(spacing: 10) {
            ShareBar(share: share)
                .frame(width: 44, height: 6)
            value(text)
        }
    }

    private func rowLabel(_ title: LocalizedStringKey, symbol: String) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol)
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .font(.system(.body, design: .rounded).weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .contentTransition(.numericText())
    }
}

extension View {
    /// Settings over a session, which hides the status bar. The sheet is
    /// handed the model and keeps the status bar hidden too: on a Mac, SwiftUI
    /// reads a sheet's presentation preferences before the sheet inherits the
    /// session's environment, and a full-height sheet whose status bar differs
    /// from the session's flips its visibility on every layout until AppKit
    /// ends the application.
    func sessionSettings(isPresented: Binding<Bool>, large: Bool, model: AppModel) -> some View {
        sheet(isPresented: isPresented) {
            PresentedSessionSettings(large: large, model: model)
        }
    }
}

/// A permission row of the session's Settings: the tile, the title and its
/// line, and the menu of Off, Ask and On as a list row.
/// The port ADB over the network listens on, typed in the Developer
/// section. A port is taken when the field is left or submitted: one outside
/// `AdbNetworkPort.range` is not, and the field says which ports are.
struct AdbPortField: View {
    let port: UInt16
    let choose: (UInt16) -> Void
    @FocusState private var focused: Bool
    /// What the field holds while it is typed in; nil shows `port`.
    @State private var draft: String?
    @State private var refused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Port") {
                TextField("Port", text: Binding(get: { draft ?? String(port) }, set: { draft = $0 }))
                    // An iPad's number pad is a popover that a tap outside only
                    // closes, which would take the Done button's first tap: its
                    // keyboard with a return key takes the port at once.
                    .keyboardType(UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .numberPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(commit)
                    .accessibilityIdentifier("settings-adb-port")
            }
            if refused {
                Text("Choose a port from 1024 to 65535.")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .onChange(of: focused) { _, now in if !now { commit() } }
        .toolbar {
            if focused, UIDevice.current.userInterfaceIdiom != .pad {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focused = false }
                }
            }
        }
    }

    private func commit() {
        guard let text = draft else { return }
        draft = nil
        if let chosen = AdbNetworkPort.parse(text) {
            withAnimation(.snappy) { refused = false }
            choose(chosen)
        } else {
            withAnimation(.snappy) { refused = text.trimmingCharacters(in: .whitespaces) != String(port) }
        }
    }
}

struct SettingsPermissionRow: View {
    let state: PermissionRowState

    var body: some View {
        Picker(selection: Binding(get: { state.shown }, set: { state.choose($0) })) {
            ForEach(PermissionChoice.allCases, id: \.self) { choice in
                Text(PermissionWords.name(choice)).tag(choice)
            }
        } label: {
            HStack(spacing: 12) {
                IconTile(symbol: state.symbol, color: state.dimmed ? .gray : .accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(state.title)
                    if let detail = state.detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .pickerStyle(.menu)
        .disabled(state.disabled)
        .accessibilityIdentifier("settings-\(state.identifier)")
        .accessibilityHint(state.hint)
    }
}

/// Factory Reset's question: what goes, and that it cannot be undone.
private struct FactoryResetAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var model = model
        content.alert("Factory Reset?", isPresented: $model.confirmingFactoryReset) {
            Button("Factory Reset", role: .destructive) { model.factoryResetFromSettings() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(String(localized: "Android shuts down, and everything the virtual machine has stored is deleted, its snapshots included. Then you choose its specs and permissions again, starting from the ones it has now. This can\u{2019}t be undone.").keepingTogether)
        }
    }
}

extension View {
    fileprivate func factoryResetAlert() -> some View { modifier(FactoryResetAlert()) }
}
/// A page's size while `page`, and the system's own otherwise. With the full
/// height as its only one, a sheet of the system's own size is a small card in
/// the middle of an iPad.
private struct SettingsSizing: PresentationSizing {
    let page: Bool

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        page
            ? PagePresentationSizing.page.proposedSize(for: root, context: context)
            : AutomaticPresentationSizing.automatic.proposedSize(for: root, context: context)
    }
}

/// The sheet as it is presented over a session. While VoiceOver runs it has the
/// full height alone: at less it is not modal, and VoiceOver gives a touch meant
/// for it to what is behind, where Android's screen reader makes the display one
/// element as large as the screen.
private struct PresentedSessionSettings: View {
    let large: Bool
    let model: AppModel
    /// Read when the sheet comes up and whenever VoiceOver turns on or off
    /// while it is up.
    @State private var voiceOver: Bool

    init(large: Bool, model: AppModel) {
        self.large = large
        self.model = model
        _voiceOver = State(initialValue: model.voiceOverRunning())
    }

    var body: some View {
        SessionSettingsSheet(large: large, voiceOver: voiceOver)
            .environment(model)
            .statusBarHidden(true)
            // On a turned inner display the sheet rises to the fold and
            // lets touches through to the guest above it.
            .foldSheet(model, reachesBehind: true, fullHeight: voiceOver)
            .onReceive(NotificationCenter.default.publisher(
                for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
                voiceOver = model.voiceOverRunning()
            }
            // A change between reading it in `init` and listening above is not heard.
            .onAppear { voiceOver = model.voiceOverRunning() }
    }
}
