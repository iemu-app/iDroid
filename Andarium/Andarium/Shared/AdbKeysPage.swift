// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

extension AppModel {
    /// The running guest's adb keys after `request` (`RuntimeDriver.adbKeys`).
    /// The preview, which has no guest, keeps a made-up list.
    func adbKeys(_ request: AdbKeysRequest) async throws -> AdbKeysReply {
        guard let driver else { return PreviewAdbKeys.shared.answer(request) }
        return try await driver.adbKeys(request)
    }

    /// The guest's keys can be asked for now; the preview always can.
    var adbKeysOffered: Bool { driver?.adbKeysOffered ?? true }
}

/// The row in Settings' Developer section that opens the keys.
struct AdbKeysRow: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                IconTile(symbol: "key.fill", color: .gray)
                Text("ADB Keys")
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(.tertiaryLabel))
                    .accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier("settings-adb-keys")
    }
}

/// Settings > ADB Keys: the computers the virtual machine trusts over adb,
/// which are the lines of its adb_keys, whoever added them: this page, or
/// the virtual machine's "Allow USB debugging?" prompt with "Always allow".
/// The list is asked again every few seconds while the page shows, and a key
/// leaves it the moment Android stops trusting it.
struct AdbKeysPage: View {
    @Environment(AppModel.self) private var model
    @State private var reply: AdbKeysReply?
    @State private var unreachable = false
    @State private var now = Date()
    @State private var adding = false
    @State private var removing: Set<String> = []

    /// How often the list is asked again while the page shows.
    static let interval = Duration.seconds(3)

    var body: some View {
        List {
            if !model.adbKeysOffered {
                Text("The virtual machine lists its keys once it has started.")
                    .foregroundStyle(.secondary)
            } else if let reply {
                keys(reply)
            } else if unreachable {
                Text("The virtual machine didn\u{2019}t answer.")
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
            }
        }
        .navigationTitle("ADB Keys")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Key", systemImage: "plus") { adding = true }
                    .disabled(!model.adbKeysOffered)
                    .accessibilityIdentifier("adb-keys-add")
            }
        }
        .sheet(isPresented: $adding) {
            AdbKeyAddSheet { lines in try await add(lines) }
        }
        .task { await watch() }
    }

    @ViewBuilder
    private func keys(_ reply: AdbKeysReply) -> some View {
        let trusted = reply.trusted(at: now)
        Section {
            if trusted.isEmpty {
                Text("No keys")
                    .foregroundStyle(.secondary)
            }
            ForEach(trusted, id: \.line) { key in
                AdbKeyRow(key: key, busy: removing.contains(key.line))
                    .swipeActions {
                        Button("Remove", role: .destructive) {
                            Task { await remove(key.line) }
                        }
                    }
                    .contextMenu {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            Task { await remove(key.line) }
                        }
                    }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                // The application's own reading of the setting, which ADB over
                // network also follows.
                if model.session.usbDebugging == false {
                    Text("USB debugging is off in the virtual machine, so it trusts none of these keys.")
                        .foregroundStyle(.red)
                }
                if let window = reply.window {
                    Text("Computers allowed in the virtual machine\u{2019}s \u{201C}Allow USB debugging?\u{201D} prompt are listed here too. Android removes a key whose computer hasn\u{2019}t connected for \(Self.duration(window)).")
                } else {
                    Text("Computers allowed in the virtual machine\u{2019}s \u{201C}Allow USB debugging?\u{201D} prompt are listed here too.")
                }
                if unreachable {
                    Text("The virtual machine didn\u{2019}t answer.")
                        .foregroundStyle(.red)
                }
            }
        }
    }

    /// Asks for the list now and again every few seconds, and wakes when the
    /// next key is due to leave it.
    private func watch() async {
        while !Task.isCancelled {
            await model.refreshUsbDebugging()
            await perform(.list)
            var wait = Self.interval
            if let next = reply?.nextExpiry(after: Date()) {
                wait = min(wait, .milliseconds(max(0, Int(next.timeIntervalSinceNow * 1000)) + 50))
            }
            try? await Task.sleep(for: wait)
            now = Date()
        }
    }

    @discardableResult
    private func perform(_ request: AdbKeysRequest) async -> AdbKeysReply? {
        guard model.adbKeysOffered else { return nil }
        do {
            let answer = try await model.adbKeys(request)
            reply = answer
            unreachable = false
            now = Date()
            return answer
        } catch {
            unreachable = true
            return nil
        }
    }

    private func remove(_ line: String) async {
        removing.insert(line)
        defer { removing.remove(line) }
        await perform(.remove(line))
    }

    /// Adds the keys one after another; the first the guest refuses ends it.
    private func add(_ lines: [AdbKeyLine]) async throws {
        for line in lines {
            guard let answer = await perform(.add(line.line)) else { throw AdbKeyAddSheet.Failure.unreachable }
            if answer.failure == .invalid { throw AdbKeyAddSheet.Failure.refused }
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 2))
    }
}

/// A key: its computer's name, the fingerprint the prompt shows, and when
/// Android stops trusting it.
private struct AdbKeyRow: View {
    let key: AdbKeysReply.Key
    let busy: Bool

    var body: some View {
        let parsed = AdbKeyLine(key.line)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if let comment = parsed?.comment, !comment.isEmpty {
                    Text(comment)
                } else {
                    Text("Unnamed key")
                }
                Text(parsed?.fingerprint ?? key.line)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .textSelection(.enabled)
                if let expires = key.expires {
                    Text("Expires \(expires.formatted(.relative(presentation: .named)))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Doesn\u{2019}t expire")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if busy { ProgressView() }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("adb-key-\(parsed?.fingerprint ?? key.line)")
    }
}

/// Adds keys pasted from a computer's adbkey.pub, one per line.
struct AdbKeyAddSheet: View {
    enum Failure: Error {
        case unreachable
        case refused
    }

    /// Where adb keeps the computer's key.
    static let unixKeyPath = "~/.android/adbkey.pub"
    static let windowsKeyPath = "%USERPROFILE%\\.android\\adbkey.pub"

    let add: ([AdbKeyLine]) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var working = false
    @State private var problem: LocalizedStringKey?

    var body: some View {
        let keys = AdbKeyLine.lines(in: text)
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .frame(minHeight: 140)
                        .accessibilityIdentifier("adb-key-text")
                    PasteButton(payloadType: String.self) { strings in
                        guard let pasted = strings.first else { return }
                        Task { @MainActor in text = pasted }
                    }
                } header: {
                    Text("Public Key")
                } footer: {
                    Text("Paste adbkey.pub from the computer: \(Self.unixKeyPath) on macOS and Linux, \(Self.windowsKeyPath) on Windows.")
                }
                if let keys, !keys.isEmpty {
                    Section("Fingerprint") {
                        ForEach(keys, id: \.base64) { key in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(key.comment.isEmpty ? String(localized: "Unnamed key") : key.comment)
                                Text(key.fingerprint)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } else if keys == nil {
                    Text("This isn\u{2019}t an adb public key.")
                        .foregroundStyle(.red)
                }
                if let problem {
                    Text(problem).foregroundStyle(.red)
                }
            }
            .navigationTitle("Add Key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Add") { Task { await confirm(keys ?? []) } }
                            .disabled(keys?.isEmpty ?? true)
                            .accessibilityIdentifier("adb-key-add-confirm")
                    }
                }
            }
        }
        .interactiveDismissDisabled(working)
    }

    private func confirm(_ keys: [AdbKeyLine]) async {
        working = true
        defer { working = false }
        do {
            try await add(keys)
            dismiss()
        } catch Failure.refused {
            problem = "The virtual machine refused the key."
        } catch {
            problem = "The virtual machine didn\u{2019}t answer."
        }
    }
}

/// The preview's keys, which keep the changes made to them: a computer
/// allowed in Android's prompt a day ago and one added that never expires.
@MainActor
final class PreviewAdbKeys {
    static let shared = PreviewAdbKeys()
    static let window: TimeInterval = 7 * 24 * 3600
    private var keys: [String: Date]

    private init() {
        let now = Date()
        keys = [
            "\(Self.sample(1)) dev@workstation": now.addingTimeInterval(-24 * 3600),
            "\(Self.sample(2)) build@ci-runner": now.addingTimeInterval(-3 * 3600),
        ]
    }

    func answer(_ request: AdbKeysRequest) -> AdbKeysReply {
        var failure: AdbKeysReply.Failure?
        switch request {
        case .list: break
        case let .add(line):
            if let key = AdbKeyLine(line) { keys[key.line] = Date() } else { failure = .invalid }
        case let .remove(line): keys[line] = nil
        }
        let listed = keys.sorted { $0.key < $1.key }.map { line, last in
            AdbKeysReply.Key(line: line, lastConnected: last, expires: last.addingTimeInterval(Self.window))
        }
        return AdbKeysReply(keys: listed, window: Self.window, debugging: true, failure: failure)
    }

    /// A made-up key in adbd's form.
    private static func sample(_ seed: UInt8) -> String {
        var data = Data([UInt8(AdbPublicKey.wordCount), 0, 0, 0])
        data.append(contentsOf: (0..<(AdbPublicKey.structureSize - 4)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed) &* 97) })
        return data.base64EncodedString()
    }
}
