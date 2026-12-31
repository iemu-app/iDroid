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

/// The guest's host services (`app.iemu.idroid.host`, vsock 5567): text copied on
/// either side reaches the other's clipboard, Android takes the device's
/// appearance, languages and text size, "Share via iOS" in Android's share
/// sheet opens this one, http(s) links Android opens show in Safari or sign
/// in with `ASWebAuthenticationSession`, its sms:, tel: and mailto: links open
/// in the device's Messages, Phone and Mail, the device's voices are Android's
/// text-to-speech engine (`SpeechBridge`), and the device's keyboard types
/// into Android's editors (`GuestTextInputView`), whose window Android keeps
/// as tall as the part of its screen the keyboard covers. While iDroidLauncher
/// is Android's Home, the device draws Home and the multitasking cards
/// (`LauncherHost`).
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
    private(set) var capabilities: Set<String> = []
    /// The running guest's screen came to offer tablet and PC mode, or no
    /// longer does (`LauncherMode.offersChoice`).
    var pcModeChoiceChanged: (Bool) -> Void = { _ in }
    /// Whether something keeps Android's screen on, as a guest that reports
    /// it says (`screen.keep_on`); nil once no such guest is connected.
    var screenKeptOnChanged: (Bool?) -> Void = { _ in }
    /// Whether Android's sound reaches its output, as a guest that reports it
    /// says (`sound`); false once no such guest is connected.
    var soundDidChange: ((Bool) -> Void)?
    /// The device shows Android's display only through the runtime's copy of
    /// it (`setDisplayMirror`).
    private var displayMirrored = false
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
    private var export: PhotoExport?
    /// Android's shared storage as a folder of the device, for a guest that
    /// keeps it there; set before each run.
    var sharedStorage: URL?
    /// The guest's /data as a folder of the device, for a guest that keeps it
    /// there; set before each run. The native launcher reads its files there.
    var dataFolder: URL?
    /// The guest's native Home is on its display, before it has said that it booted.
    var homeShown: () -> Void = {}
    /// It is drawn, icons and all.
    var homeDrawn: () -> Void = {}
    private lazy var launcher: LauncherHost = {
        let made = LauncherHost(
            send: { [weak self] message in self?.stream?.send(.launcher(message)) },
            screen: { [weak self] in self?.screen }, dataFolder: { [weak self] in self?.dataFolder })
        made.choiceChanged = { [weak self] offered in self?.pcModeChoiceChanged(offered) }
        made.homeShown = { [weak self] in self?.homeShown() }
        made.homeDrawn = { [weak self] in self?.homeDrawn() }
        return made
    }()
    private lazy var lentFiles = LentFiles(send: { [weak self] message in self?.stream?.send(message) })
    private lazy var camera = CameraBridge(
        send: { [weak self] message in self?.stream?.send(message) },
        lend: { [weak self] url, handle in
            guard let self else { throw CancellationError() }
            return try self.lentFiles.lend(url, handle: handle)
        })
    private lazy var photoPicker = PhotoPickerBridge(
        send: { [weak self] message in self?.stream?.send(message) },
        lend: { [weak self] url, handle in
            guard let self else { throw CancellationError() }
            return try self.lentFiles.lend(url, handle: handle)
        })
    private let shares = ShareReceiver()
    private var delivering = false
    /// Not lazy: the device hands it the notifications the person opens from launch on.
    private let notifications = GuestNotifications()
    /// The guest's playing media session on the device's Now Playing.
    let nowPlaying = GuestNowPlaying()
    /// The guest's adb keys, which Settings lists and edits.
    let adbKeys = GuestAdbKeys()
    /// VoiceOver and the device's other assistive technologies on Android's
    /// own accessibility tree, for a guest that offers it (`a11y`).
    let accessibility = GuestAccessibility(forced: AccessibilityBridgeLaunch.forced(in: ProcessInfo.processInfo.environment))
    private lazy var location = LocationBridge(send: { [weak self] message in self?.stream?.send(message) })
    private lazy var geocoder = GeocodeBridge(send: { [weak self] message in self?.stream?.send(message) })
    private lazy var speech = HostServicesSpeech(send: { [weak self] message in self?.stream?.send(message) })
    private lazy var spelling = SpellBridge(send: { [weak self] message in self?.stream?.send(message) })
    private var networkPath: NetworkPathWatcher?
    private var sentMetered: Bool?
    /// What Android's captures show of the device's own drawing.
    private lazy var capture = GuestCapture(
        screen: { [weak self] in self?.screen }, keyboard: { [weak self] in self?.guestKeyboardFrame })
    private lazy var preview = PreviewBridge(
        send: { [weak self] message in self?.stream?.send(message) },
        changed: { [weak self] paths in self?.sharedStorageChanged(paths) })
    /// Android's chooser sessions whose sheet is open.
    private var sheets: [Int: UIActivityViewController] = [:]
    private var signIn: ASWebAuthenticationSession?
    private var signInAnchor: SignInAnchor?

    init() {
        input.send = { [weak self] edit, sequence in
            self?.stream?.send(.keyboardEdit(edit, sequence: sequence))
        }
        input.dismissed = { [weak self] in
            guard let self, self.connected, self.capabilities.contains("ime") else { return }
            self.stream?.send(.keyboardDismissed)
        }
        // iOS turns dark at sunset, and changes the text size, under an
        // application that stays in front; Android follows at once. Behind the
        // screen iOS draws both appearances in turn for its snapshots.
        input.registerForTraitChanges(
            [UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]
        ) { [weak self] (_: GuestTextInputView, _: UITraitCollection) in
            guard let self, active else { return }
            sendDeviceConfig()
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
        screen.takesPassingKeys = { [weak input] in
            input?.isFirstResponder == true && input?.mirror.editor?.takesKeys == true
        }
        launcher.attach(screen)
        input.removeFromSuperview()
        input.frame = screen.bounds
        input.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.addSubview(input)
    }

    /// The boot screen is on its way out.
    func bootScreenClosed() { launcher.bootScreenClosed() }

    /// The guest starts its screen: its native Home is made ready for it.
    func prepareHome() {
        launcher.prepare()
        // The process's first look at the clipboard takes the main thread a
        // while, and the guest's connection looks at it.
        _ = UIPasteboard.general.changeCount
    }

    /// The run is over, or its guest restarts, whether or not its services
    /// were ever there.
    func guestGone() {
        launcher.end()
    }

    func update(running: Bool, active: Bool) {
        let becameActive = active && !self.active
        let resigned = !active && self.active
        self.active = active
        // Leaving the foreground: a guest that takes it ends its cached system
        // apps before iOS holds it.
        if resigned, connected, capabilities.contains(HostServicesMessage.backgroundCapability) {
            stream?.send(.background)
        }
        capture.update(running: running, active: active)
        launcher.update(active: active)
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
            displayMirrored = false
            soundDidChange?(false)
            endEditing()
            GuestWebViews.shared.send = nil
            GuestWebViews.shared.removeAll()
            GuestWebViews.shared.dns = .standard
            launcher.end()
            adbKeys.disconnect()
            accessibility.disconnect()
            watcher?.stop()
            watcher = nil
            export?.stop()
            export = nil
        }
        if connected, becameActive {
            synchronize()
            // A location request that waited for the person can ask now.
            location.update()
        }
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
            watchNetworkPath()
            notifications.connect { [weak self] message in self?.stream?.send(message) }
            if capabilities.contains("nowplaying") {
                nowPlaying.connect { [weak self] message in self?.stream?.send(message) }
            }
            if capabilities.contains("speech") {
                speech.connect { [weak self] in self?.stream?.send(.speechChanged) }
            }
            GuestWebViews.shared.send = capabilities.contains("webview")
                ? { [weak self] message in self?.stream?.send(.webView(message)) } : nil
            GuestWebViews.shared.takesTouchCopies = capabilities.contains(WebViewMessage.edgesCapability)
            GuestWebViews.shared.apiOffered = capabilities.contains(WebViewMessage.apiCapability)
            GuestWebViews.shared.proxyOffered = capabilities.contains(WebViewMessage.proxyCapability)
            launcher.connected(capabilities: self.capabilities)
            if capabilities.contains(AdbKeysRequest.capability) {
                adbKeys.connect { [weak self] message in self?.stream?.send(message) }
            }
            accessibility.connect(offered: capabilities.contains(AndroidAccessibilityMessage.capability)) {
                [weak self] message in self?.stream?.send(message)
            }
            if displayMirrored { setDisplayMirror(true) }
            synchronize()
            deliverShares()
        case .disconnected:
            connected = false
            // A guest that went away plays nothing; the next says again.
            soundDidChange?(false)
            endEditing()
            watcher?.stop()
            watcher = nil
            export?.stop()
            export = nil
            photoPicker.dismiss()
            lentFiles.stop()
            preview.reset()
            location.stop()
            geocoder.stop()
            notifications.disconnect()
            nowPlaying.disconnect()
            speech.disconnect()
            networkPath?.stop()
            networkPath = nil
            GuestWebViews.shared.send = nil
            GuestWebViews.shared.removeAll()
            GuestWebViews.shared.dns = .standard
            launcher.disconnected()
            adbKeys.disconnect()
            accessibility.disconnect()
            screenKeptOnChanged(nil)
        case let .message(.clipboard(text, sensitive)):
            guard capabilities.contains("clipboard") else { return }
            let options: [UIPasteboard.OptionsKey: Any] = sensitive
                ? [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)] : [:]
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]], options: options)
            pasteboardSeen = UIPasteboard.general.changeCount
        case let .message(.clipboardRead(request, id)):
            // Reading the text now is what may have the device ask the
            // person; an offer the clipboard moved on from gets nothing.
            let pasteboard = UIPasteboard.general
            var text: String?
            if capabilities.contains("clipboard"), pasteboard.changeCount == id, pasteboard.hasStrings,
               let string = pasteboard.string, string.utf8.count <= HostServicesMessage.maximumClipboard {
                text = string
            }
            stream?.send(.clipboardReply(request: request, text: text))
        case let .message(.share(text, subject, files)):
            share(text: text, subject: subject, files: files)
        case let .message(.shareSheet(sheet)):
            shareSheet(sheet)
        case let .message(.photos(request, .pick(maximum, filter))):
            if active {
                photoPicker.pick(request, maximum: maximum, filter: filter)
            } else {
                stream?.send(.photosReply(request: request, .error("not active")))
            }
        case let .message(.photos(request, photo)):
            lentFiles.handle(request, photo)
        case let .message(.photosDismiss(request)):
            photoPicker.dismiss(request)
        case let .message(.cameraDismiss(request)):
            camera.dismiss(request)
        case let .message(.shareTargets(targets)):
            shares.keep(targets)
        case let .message(.notificationPost(notification)):
            notifications.post(notification)
        case let .message(.notificationRemove(key)):
            notifications.remove(key)
        case let .message(.nowPlaying(playing)):
            nowPlaying.update(playing)
        case let .message(.locationRequest(gps, network)):
            location.request(gps: gps, network: network)
        case let .message(.geocode(request, geocode)):
            geocoder.request(request, geocode)
        case let .message(.previewData(id, offset, data)):
            preview.receive(id: id, offset: offset, data: data)
        case let .message(.preview(request, item)):
            if active {
                preview.use(sharedStorage: sharedStorage)
                preview.preview(request, item)
            } else {
                stream?.send(.previewReply(request: request, error: "not active"))
            }
        case let .message(.previewDismiss(request)):
            preview.dismiss(request)
        case let .message(.cameraCapture(request, video, seconds)):
            if active {
                camera.capture(request, video: video, seconds: seconds)
            } else {
                stream?.send(.photosReply(request: request, .error("not active")))
            }
        case let .message(.shareDismiss(session)):
            sheets.removeValue(forKey: session)?.dismiss(animated: true)
        case let .message(.keyboard(event)):
            keyboard(event)
        case let .message(.webView(message)):
            guard capabilities.contains("webview") else { return }
            GuestWebViews.shared.handle(message)
        case let .message(.launcher(message)):
            guard capabilities.contains("launcher") else { return }
            launcher.handle(message)
        case let .message(.screenKeepOn(on)):
            guard capabilities.contains("screen") else { return }
            screenKeptOnChanged(on)
        case let .message(.sound(playing)):
            guard capabilities.contains(HostServicesMessage.soundCapability) else { return }
            soundDidChange?(playing)
        case let .message(.open(url, callbackScheme)):
            open(url, callbackScheme: callbackScheme)
        case let .message(.link(link)):
            open(link)
        case let .message(.speechVoices(request)):
            speech.answerVoices(request)
        case let .message(.speechSpeak(request)):
            speech.speak(request)
        case let .message(.speechAck(id, bytes)):
            speech.taken(id, bytes: bytes)
        case let .message(.speechStop(id)):
            speech.stop(id)
        case let .message(.adbKeysReply(request, reply)):
            adbKeys.answer(request, reply)
        case let .message(.spellCheck(request, spell)):
            spelling.check(request, spell)
        case let .message(.accessibility(message)):
            guard capabilities.contains(AndroidAccessibilityMessage.capability) else { return }
            accessibility.handle(message)
        case let .message(.networkDNS(dns)):
            GuestWebViews.shared.dns = dns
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

    /// A text message, call or email of Android's in the device's Messages,
    /// Phone or Mail; iOS asks before it places a call. A device that cannot
    /// open it (the Simulator has none of them) leaves it, as does Andarium in
    /// the background.
    private func open(_ link: GuestLink) {
        guard let url = link.deviceURL(), let scheme = url.scheme else {
            print("Andarium: an Android link has no form the device opens")
            return
        }
        guard active else {
            print("Andarium: an Android \(scheme): link came while Andarium was in the background")
            return
        }
        UIApplication.shared.open(url) { opened in
            if !opened { print("Andarium: the device cannot open an Android \(scheme): link") }
        }
    }

    /// What the Files app changes in shared storage goes to Android's media
    /// index.
    private func watchSharedStorage() {
        watcher?.stop()
        watcher = nil
        export?.stop()
        export = nil
        guard let sharedStorage, capabilities.contains("media") else { return }
        let stream = self.stream
        watcher = SharedStorageWatcher(root: sharedStorage) { paths in
            reportSharedStorageChanges(paths)
            stream?.send(.mediaScan(paths: paths))
        }
        // Android's photos go to the device's library and leave shared storage.
        export = PhotoExport(root: sharedStorage) { [weak self] paths in
            self?.sharedStorageChanged(paths)
        }
        export?.start()
    }

    /// What Andarium itself changed in shared storage reaches the guest's
    /// mount and then Android's media index, away from the main thread, since
    /// the runtime may be busy suspending or resuming the guest.
    private func sharedStorageChanged(_ paths: [String]) {
        let stream = self.stream
        DispatchQueue.global(qos: .utility).async {
            reportSharedStorageChanges(paths)
            stream?.send(.mediaScan(paths: paths))
        }
    }

    /// What the person shared from another application goes to the guest once
    /// one is connected that takes it.
    private func deliverShares() {
        IncomingShares.shared.arrived = { [weak self] in self?.deliverShares() }
        guard connected, capabilities.contains("share.receive"), !delivering, let stream else { return }
        let folders = IncomingShares.shared.take()
        guard !folders.isEmpty else { return }
        delivering = true
        Task {
            let left = await shares.deliver(folders, over: stream)
            for folder in left {
                IncomingShares.shared.received(URL(string: "\(ShareInbox.scheme)://share/\(folder)")!)
            }
            delivering = false
        }
    }

    /// The guest's network takes on the cost of the device's path, now and as it changes.
    private func watchNetworkPath() {
        networkPath?.stop()
        sentMetered = nil
        networkPath = NetworkPathWatcher { [weak self] metered in
            Task { @MainActor in
                guard let self, self.connected, self.sentMetered != metered else { return }
                self.sentMetered = metered
                self.stream?.send(.networkState(metered: metered))
            }
        }
    }

    /// The guest's editor is gone: the device's keyboard closes, and a
    /// hardware keyboard's keys are the display's again without a touch.
    private func endEditing() {
        input.end()
        if input.isFirstResponder { input.resignFirstResponder() }
        screen?.reclaimHardwareFocus()
    }

    /// The device's keyboard over the guest's screen while it types into
    /// Android, in the screen view's points.
    private var guestKeyboardFrame: CGRect? {
        guard let screen, let keyboardTop, input.isFirstResponder else { return nil }
        return CGRect(x: screen.bounds.minX, y: keyboardTop, width: screen.bounds.width,
                      height: max(0, screen.bounds.maxY - keyboardTop))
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

    /// Says whether the device shows Android's display only through the
    /// runtime's copy of it, in the Picture in Picture window: a guest that
    /// takes it composes every layer itself meanwhile, video included. A guest
    /// that connects while it holds is told again. Returns whether the guest
    /// was told.
    @discardableResult
    func setDisplayMirror(_ on: Bool) -> Bool {
        displayMirrored = on
        guard connected, capabilities.contains(HostServicesMessage.mirrorCapability) else { return false }
        stream?.send(.displayMirror(on: on))
        return true
    }

    private func sendKeyboardHeight() {
        guard connected, capabilities.contains("ime") else { return }
        let pixels = keyboardTop.map { screen?.guestRowsCovered(below: $0) ?? 0 } ?? 0
        guard pixels != sentHeight else { return }
        sentHeight = pixels
        stream?.send(.keyboardHeight(pixels: pixels))
    }

    /// Sends the device's settings, and its clipboard when it changed: as an
    /// offer to a guest that takes one, which reads no text and so asks the
    /// person nothing until an application in the guest reads its clipboard.
    private func synchronize() {
        guard let stream else { return }
        sendDeviceConfig()
        let pasteboard = UIPasteboard.general
        guard active, capabilities.contains("clipboard"), pasteboard.changeCount != pasteboardSeen else { return }
        pasteboardSeen = pasteboard.changeCount
        if capabilities.contains("clipboard.offer") {
            if pasteboard.hasStrings { stream.send(.clipboardOffer(id: pasteboard.changeCount)) }
            return
        }
        guard pasteboard.hasStrings, let text = pasteboard.string,
              text.utf8.count <= HostServicesMessage.maximumClipboard
        else { return }
        stream.send(.clipboard(text: text, sensitive: false))
    }

    /// Sends the device's settings that Android follows.
    private func sendDeviceConfig() {
        guard connected, capabilities.contains("config") else { return }
        stream?.send(.config(Self.deviceConfig()))
    }

    private static func deviceConfig() -> HostServicesConfig {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let traits = scene?.traitCollection ?? UITraitCollection.current
        let night: Bool? = switch deviceAppearance(of: scene) {
        case .dark: true
        case .light: false
        default: nil
        }
        let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).pointSize
        let hourFormat = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current)
        return HostServicesConfig(
            night: night, locales: Locale.preferredLanguages,
            fontScale: HostServicesConfig.fontScale(bodyPointSize: Double(body)),
            hour24: HostServicesConfig.hour24(hourFormat: hourFormat))
    }

    /// Opens the share sheet on what Android shared. The files wait in a
    /// directory of their own until the sheet closes.
    private func share(text: String?, subject: String?, files: [HostServicesMessage.SharedFile]) {
        guard active, let (items, directory) = stage(text: text, subject: subject, files: files), !items.isEmpty
        else { return }
        let presented = BugReportSharing.present(items: items) { _ in
            try? FileManager.default.removeItem(at: directory)
        }
        if !presented { try? FileManager.default.removeItem(at: directory) }
    }

    /// Android's system chooser as the device's share sheet: the Android
    /// activities that take the content sit beside the device's own targets.
    /// Picking one tells Android which to start; anything else ends the
    /// chooser.
    private func shareSheet(_ sheet: HostServicesMessage.ShareSheet) {
        let session = sheet.session
        guard active, let (staged, directory) = stage(text: sheet.text, subject: sheet.subject, files: sheet.files)
        else {
            stream?.send(.shareCancel(session: session))
            return
        }
        // A share of nothing the device can take still lists Android's targets.
        let items: [Any] = staged.isEmpty ? [sheet.title ?? ""] : staged
        let targets = sheet.targets.map { target in
            AndroidShareTarget(target: target) { [weak self] id in
                self?.stream?.send(.sharePick(session: session, target: id))
            }
        }
        let presented = BugReportSharing.present(items: items, activities: targets) { [weak self] type, _ in
            try? FileManager.default.removeItem(at: directory)
            guard let self, self.sheets.removeValue(forKey: session) != nil else { return }
            if !(type.map(AndroidShareTarget.isAndroid) ?? false) {
                self.stream?.send(.shareCancel(session: session))
            }
        }
        guard let presented else {
            try? FileManager.default.removeItem(at: directory)
            stream?.send(.shareCancel(session: session))
            return
        }
        sheets[session] = presented
    }

    /// Android's text and files as activity items; the files are written to
    /// a directory of their own, which the caller removes.
    private func stage(text: String?, subject: String?, files: [HostServicesMessage.SharedFile]) -> ([Any], URL)? {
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
            return nil
        }
        return (items, directory)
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

/// An Android activity Android's chooser offers, in the device's share sheet.
private final class AndroidShareTarget: UIActivity {
    private static let prefix = "app.iemu.idroid.android-target."
    private let target: HostServicesMessage.ShareTarget
    private let picked: (Int) -> Void

    init(target: HostServicesMessage.ShareTarget, picked: @escaping (Int) -> Void) {
        self.target = target
        self.picked = picked
        super.init()
    }

    static func isAndroid(_ type: UIActivity.ActivityType) -> Bool {
        type.rawValue.hasPrefix(prefix)
    }

    override class var activityCategory: UIActivity.Category { .share }
    override var activityType: UIActivity.ActivityType? { .init(Self.prefix + String(target.id)) }
    override var activityTitle: String? { target.label }
    override var activityImage: UIImage? { UIImage(data: target.icon) }
    override func canPerform(withActivityItems activityItems: [Any]) -> Bool { true }

    override func perform() {
        picked(target.id)
        activityDidFinish(true)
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
