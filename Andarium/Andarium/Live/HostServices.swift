// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AuthenticationServices
import Foundation
import SafariServices
import UIKit
import UniformTypeIdentifiers

private nonisolated struct HostServicesConnector: GuestStreamOpener {
    func openStream() throws -> Int32 {
        let descriptor = kernarium_runtime_loader_connect_vsock(HostServicesStream.port, 250)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: -descriptor) ?? .EIO) }
        return descriptor
    }
}

/// The guest's host services (`org.idroid.host`, vsock 5557): text copied on
/// either side reaches the other's clipboard, Android takes the device's
/// appearance, languages and text size, "Share via iOS" in Android's share
/// sheet opens this one, http(s) links Android opens show in Safari or sign
/// in with `ASWebAuthenticationSession`, and the device's keyboard types into Android's
/// editors (`GuestTextInputView`), whose window Android keeps as tall as the
/// part of its screen the keyboard covers.
///
/// The connection exists while a normal boot runs past sys.boot_completed. A
/// system image without the service refuses it, and the stream tries again
/// at most every 30 s.
///
/// The device's clipboard is read only when Andarium becomes active and the
/// clipboard changed since either side last wrote it; reading what another
/// application copied is what iOS asks the person about. The first
/// connection of a run takes the change count as it is, so a boot never asks.
@MainActor
final class HostServices {
    private var stream: HostServicesStream?
    /// Tells the events of a stopped stream from the current one's.
    private var generation = 0
    private var capabilities: Set<String> = []
    private var connected = false
    private var active = false
    private var pasteboardSeen: Int?
    private weak var screen: GuestMetalView?
    private let input = GuestTextInputView()
    /// The part of the screen's view the device's keyboard covers, from the
    /// last frame UIKit announced; nil while it covers none.
    private var keyboardTop: CGFloat?
    private var sentHeight: Int?
    private var observers: [NSObjectProtocol] = []
    private var watcher: SharedStorageWatcher?
    /// Android's shared storage as a folder of the device, for a guest that
    /// keeps it there; set before each run.
    var sharedStorage: URL?
    private var signIn: ASWebAuthenticationSession?
    private var signInAnchor: SignInAnchor?

    init() {
        input.send = { [weak self] edit, sequence in
            self?.stream?.send(.keyboardEdit(edit, sequence: sequence))
        }
        let center = NotificationCenter.default
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                let hiding = note.name == UIResponder.keyboardWillHideNotification
                MainActor.assumeIsolated { self?.keyboardMoved(to: hiding ? nil : frame) }
            })
        }
    }

    /// The view that shows the guest's screen, which the keyboard's view
    /// lies over.
    func attach(_ screen: GuestMetalView) {
        guard self.screen !== screen else { return }
        self.screen = screen
        input.removeFromSuperview()
        input.frame = screen.bounds
        input.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.addSubview(input)
    }

    func update(running: Bool, active: Bool) {
        let becameActive = active && !self.active
        self.active = active
        if running, stream == nil {
            generation += 1
            let epoch = generation
            let stream = HostServicesStream(opener: HostServicesConnector()) { [weak self] event in
                guard let self else { return }
                Task { @MainActor in
                    guard self.generation == epoch else { return }
                    self.handle(event)
                }
            }
            self.stream = stream
            stream.start()
        } else if !running, let stream {
            stream.stop()
            self.stream = nil
            connected = false
            endEditing()
            watcher?.stop()
            watcher = nil
        }
        if connected, becameActive { synchronize() }
    }

    private func handle(_ event: HostServicesStream.Event) {
        switch event {
        case let .connected(capabilities):
            self.capabilities = Set(capabilities)
            connected = true
            if pasteboardSeen == nil { pasteboardSeen = UIPasteboard.general.changeCount }
            sentHeight = nil
            sendKeyboardHeight()
            watchSharedStorage()
            synchronize()
        case .disconnected:
            connected = false
            endEditing()
            watcher?.stop()
            watcher = nil
        case let .message(.clipboard(text, sensitive)):
            guard capabilities.contains("clipboard") else { return }
            let options: [UIPasteboard.OptionsKey: Any] = sensitive
                ? [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)] : [:]
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: options)
            pasteboardSeen = UIPasteboard.general.changeCount
        case let .message(.share(text, subject, files)):
            share(text: text, subject: subject, files: files)
        case let .message(.keyboard(event)):
            keyboard(event)
        case let .message(.open(url, callbackScheme)):
            open(url, callbackScheme: callbackScheme)
        case .message:
            break
        }
    }

    private func keyboard(_ event: GuestKeyboardEvent) {
        switch event {
        case let .start(editor, context):
            input.start(editor, context)
            if active, input.window != nil, !input.isFirstResponder { input.becomeFirstResponder() }
        case let .selection(context):
            input.report(context)
        case let .cursor(x, y, width, height):
            let rect = CGRect(x: x, y: y, width: width, height: height)
            input.caret = screen?.viewRect(forGuestPixels: rect) ?? .zero
        case .hide:
            endEditing()
        }
    }

    /// A link in Safari over Andarium, or a sign-in whose redirect goes back
    /// to Android.
    private func open(_ text: String, callbackScheme: String?) {
        guard active, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return }
        if let callbackScheme, signIn == nil, let window = BugReportSharing.keyWindow() {
            let anchor = SignInAnchor(window: window)
            let session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme)) {
                [weak self] redirect, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.signIn = nil
                    self.signInAnchor = nil
                    if let redirect { self.stream?.send(.openResult(url: redirect.absoluteString)) }
                }
            }
            session.presentationContextProvider = anchor
            signIn = session
            signInAnchor = anchor
            if !session.start() {
                signIn = nil
                signInAnchor = nil
            }
            return
        }
        guard let top = BugReportSharing.topViewController() else { return }
        top.present(SFSafariViewController(url: url), animated: true)
    }

    /// What the Files app changes in shared storage goes to Android's media
    /// index.
    private func watchSharedStorage() {
        watcher?.stop()
        watcher = nil
        guard let sharedStorage, capabilities.contains("media") else { return }
        let stream = self.stream
        watcher = SharedStorageWatcher(root: sharedStorage) { paths in
            stream?.send(.mediaScan(paths: paths))
        }
    }

    private func endEditing() {
        input.end()
        if input.isFirstResponder { input.resignFirstResponder() }
    }

    private func keyboardMoved(to frame: CGRect?) {
        keyboardTop = nil
        if let frame, let screen, let coordinates = screen.window?.windowScene?.screen.coordinateSpace {
            let local = screen.convert(frame, from: coordinates)
            // A docked keyboard spans the view; a floating one or the
            // shortcuts bar of a hardware keyboard leaves Android's layout be.
            if local.intersects(screen.bounds), local.width >= screen.bounds.width * 0.9, local.height > 100 {
                keyboardTop = local.minY
            }
        }
        sendKeyboardHeight()
    }

    private func sendKeyboardHeight() {
        guard connected, capabilities.contains("ime") else { return }
        let pixels = keyboardTop.map { screen?.guestRowsCovered(below: $0) ?? 0 } ?? 0
        guard pixels != sentHeight else { return }
        sentHeight = pixels
        stream?.send(.keyboardHeight(pixels: pixels))
    }

    /// Sends the device's settings, and its clipboard when it changed.
    private func synchronize() {
        guard let stream else { return }
        if capabilities.contains("config") { stream.send(.config(Self.deviceConfig())) }
        let pasteboard = UIPasteboard.general
        guard active, capabilities.contains("clipboard"), pasteboard.changeCount != pasteboardSeen else { return }
        pasteboardSeen = pasteboard.changeCount
        guard pasteboard.hasStrings, let text = pasteboard.string,
              text.utf8.count <= HostServicesMessage.maximumClipboard
        else { return }
        stream.send(.clipboard(text: text, sensitive: false))
    }

    private static func deviceConfig() -> HostServicesConfig {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let traits = scene?.traitCollection ?? UITraitCollection.current
        let night: Bool? = switch traits.userInterfaceStyle {
        case .dark: true
        case .light: false
        default: nil
        }
        let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize
        return HostServicesConfig(
            night: night, locales: Locale.preferredLanguages,
            fontScale: HostServicesConfig.fontScale(bodyPointSize: Double(body)))
    }

    /// Opens the share sheet on what Android shared. The files wait in a
    /// directory of their own until the sheet closes.
    private func share(text: String?, subject: String?, files: [HostServicesMessage.SharedFile]) {
        guard active else { return }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Shared from Android/\(UUID().uuidString)", directoryHint: .isDirectory)
        var items: [Any] = []
        if let text, !text.isEmpty { items.append(SharedText(text: text, subject: subject)) }
        do {
            if !files.isEmpty { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            var used: Set<String> = []
            for file in files {
                let url = directory.appending(path: Self.uniqueName(file.name, used: &used), directoryHint: .notDirectory)
                try file.data.write(to: url)
                items.append(url)
            }
        } catch {
            print("Andarium: shared files could not be staged: \(error.localizedDescription)")
            try? FileManager.default.removeItem(at: directory)
            return
        }
        guard !items.isEmpty else { return }
        let presented = BugReportSharing.present(items: items) { _ in
            try? FileManager.default.removeItem(at: directory)
        }
        if !presented { try? FileManager.default.removeItem(at: directory) }
    }

    /// A file name of Android's, kept to its last component and made unique
    /// within one share.
    private static func uniqueName(_ name: String, used: inout Set<String>) -> String {
        var base = (name as NSString).lastPathComponent
        if base.isEmpty || base == "." || base == ".." { base = "Shared" }
        var candidate = base
        var number = 2
        while used.contains(candidate.lowercased()) {
            let stem = (base as NSString).deletingPathExtension
            let ext = (base as NSString).pathExtension
            candidate = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
            number += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }
}

/// Shared text, with the subject Android gave it for activities that use one.
private final class SharedText: NSObject, UIActivityItemSource {
    private let text: String
    private let subject: String?

    init(text: String, subject: String?) {
        self.text = text
        self.subject = subject
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { text }

    func activityViewController(
        _ controller: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? { text }

    func activityViewController(
        _ controller: UIActivityViewController, subjectForActivityType activityType: UIActivity.ActivityType?
    ) -> String { subject ?? "" }
}

/// The window a sign-in sheet is presented over.
private final class SignInAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let window: UIWindow

    init(window: UIWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
