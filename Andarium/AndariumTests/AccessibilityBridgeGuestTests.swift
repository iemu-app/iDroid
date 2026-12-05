// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import Andarium

/// Opt-in (`ANDARIUM_A11Y_TESTS=1`): VoiceOver's elements of a real Android,
/// from its own accessibility tree, behind the production scene root. The
/// launch starts the guest and turns the bridge on where no VoiceOver runs:
///
///     TEST_RUNNER_ANDARIUM_A11Y_TESTS=1 TEST_RUNNER_ANDARIUM_START=normal \
///         TEST_RUNNER_ANDARIUM_ACCESSIBILITY_BRIDGE=1 \
///         TEST_RUNNER_ANDARIUM_A11Y_PROBE_APK=<AndariumAccessibilityProbe.apk> \
///         xcodebuild test -scheme Andarium -destination 'platform=iOS Simulator,…' \
///         -only-testing:AndariumTests/AccessibilityBridgeGuestTests
///
/// It needs a system image whose host services offer `a11y`. It installs the
/// probe (`tests/integration/android/a11y`), checks the display's elements
/// against its widgets (labels, values, traits, actions, frames inside
/// Android's screen in its order, the device's own web view of its WebView in
/// the WebView's place), and that what the elements do reaches the
/// guest: an activation clicks, a custom action runs, an increment moves the
/// seek bar, a scroll moves the list, a dialog's button closes it, and the
/// live region's change is announced. It removes the probe at the end.
@MainActor
struct AccessibilityBridgeGuestTests {
    private static var environment: [String: String] { ProcessInfo.processInfo.environment }
    private static var enabled: Bool { environment["ANDARIUM_A11Y_TESTS"] == "1" }
    private static let package = "org.example.andarium.a11yprobe"

    /// The application's own adb client for the key of this boot, once Android
    /// has booted (`AdbOverVsockTests.readyOperations`).
    private func readyOperations() async throws -> AdbGuestOperations {
        let store = AppEntry.fromArguments().adbKeyStore
        let deadline = ContinuousClock.now + .seconds(15 * 60)
        var lastError = "none"
        while ContinuousClock.now < deadline {
            do {
                if let identity = try store.existingIdentity() {
                    let operations = AdbGuestOperations(
                        identity: identity, clock: GuestRunClock(), device: "device", run: GuestRunMark.random())
                    let booted = try await operations.shell("getprop sys.boot_completed")
                    if booted.text.hasPrefix("1") { return operations }
                    lastError = "boot_completed reads \(booted.text.debugDescription)"
                } else {
                    lastError = "the application has not made the guest's key yet"
                }
            } catch {
                lastError = String(describing: error)
            }
            try await Task.sleep(for: .seconds(5))
        }
        Issue.record("Android did not finish booting in 15 minutes; last: \(lastError)")
        throw CancellationError()
    }

    private func eventually(seconds: Double = 30, _ condition: () async throws -> Bool) async rethrows -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return try await condition()
    }

    private func descendants(of view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }

    private func probeLog(_ operations: AdbGuestOperations) async throws -> String {
        try await operations.shell("logcat -d -s A11yProbe:I", limit: .seconds(15)).text
    }

    @Test(.timeLimit(.minutes(25)))
    func theProbesWidgetsAreElementsThatDriveAndroid() async throws {
        guard Self.enabled else { return }
        // The probe where the launch names it, or else copied into tmp, where a device's run puts it.
        let named = Self.environment["ANDARIUM_A11Y_PROBE_APK"].map { URL(fileURLWithPath: $0) }
        let copied = FileManager.default.temporaryDirectory.appendingPathComponent("AndariumAccessibilityProbe.apk")
        let apk = try #require([named, copied].compactMap { $0 }.first { FileManager.default.isReadableFile(atPath: $0.path) },
                               "no probe: ANDARIUM_A11Y_PROBE_APK names it, or tmp holds it")
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let delegate = try #require(scene.delegate as? AndariumSceneDelegate)
        let model = try #require(delegate.model)
        let operations = try await readyOperations()
        #expect(await eventually(seconds: 120) { model.phase == .running(.normal) })
        let runtime = try #require(model.driver as? LiveRuntime)
        let bridge = runtime.hostServices.accessibility
        var announced: [String] = []
        bridge.posted = { notification, argument in
            if notification == .announcement, let words = argument as? NSAttributedString { announced.append(words.string) }
        }

        // The guest offers the bridge, which the launch turned on, and lists its service.
        #expect(await eventually(seconds: 120) { bridge.state.showsElements }, "\(bridge.state)")
        #expect(model.session.accessibilityBridge == true && model.session.accessibilityBridgeOn)
        #expect(!model.offersScreenReader && model.session.reader.card == nil)
        #expect(try await eventually {
            try await operations.shell("settings get secure enabled_accessibility_services").text
                .contains("app.iemu.idroid.host/app.iemu.idroid.host.AccessibilityBridge")
        })

        try await operations.installApk(at: apk) { _ in }
        do {
            try await driveTheProbe(operations, scene: scene, bridge: bridge, announced: { announced })
        } catch {
            _ = try? await operations.shell("pm uninstall \(Self.package)")
            throw error
        }
        let removed = try await operations.shell("pm uninstall \(Self.package)")
        #expect(removed.text.contains("Success"), "\(removed.text)")
        print("A11Y: announced \(announced)")
    }

    private func driveTheProbe(
        _ operations: AdbGuestOperations, scene: UIWindowScene, bridge: GuestAccessibility,
        announced: () -> [String]
    ) async throws {
        _ = try await operations.shell("logcat -c; input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard")
        let started = try await operations.shell("am start -W -n \(Self.package)/.ProbeActivity", limit: .seconds(60))
        #expect(started.exitCode == 0, "\(started.text)")

        let window = try #require(scene.windows.first { $0.isKeyWindow })
        let root = try #require(window.rootViewController?.view)
        let display = try #require(descendants(of: root).compactMap { $0 as? GuestMetalView }.first)
        let container = try #require(display.superview)
        func elements() -> [AndroidElement] {
            (container.accessibilityElements ?? []).compactMap { $0 as? AndroidElement }
        }
        func element(_ name: String) -> AndroidElement? {
            elements().first { $0.accessibilityIdentifier == "\(Self.package):id/\(name)" }
        }
        func labelled(_ label: String) -> AndroidElement? {
            elements().first { $0.accessibilityLabel == label }
        }
        #expect(await eventually(seconds: 60) { element("press") != nil && labelled("Item 1") != nil },
                "elements: \(elements().map { $0.accessibilityLabel ?? "-" })")

        // What each widget says, and its traits.
        let title = try #require(element("title"))
        #expect(title.accessibilityLabel == "Accessibility probe" && title.accessibilityTraits.contains(.header))
        let press = try #require(element("press"))
        // Android's words as Android shows them: the theme writes buttons in capitals.
        #expect(press.accessibilityLabel?.lowercased() == "press" && press.accessibilityTraits.contains(.button))
        #expect(press.accessibilityCustomActions?.map(\.name).contains("Reset count") == true)
        let status = try #require(element("status"))
        #expect(status.accessibilityLabel == "Pressed 0 times" && status.accessibilityTraits.contains(.staticText))
        let check = try #require(element("check"))
        #expect(check.accessibilityLabel == "Remember me" && check.accessibilityValue == "0")
        #expect(check.accessibilityTraits.contains(.toggleButton) && check.accessibilityTraits.contains(.button))
        let toggle = try #require(element("toggle"))
        #expect(toggle.accessibilityLabel == "Wi-Fi" && toggle.accessibilityValue == "0")
        #expect(toggle.accessibilityTraits.contains(.toggleButton))
        let seek = try #require(element("seek"))
        #expect(seek.accessibilityLabel == "Volume" && seek.accessibilityTraits.contains(.adjustable))
        #expect(seek.accessibilityValue?.contains("25") == true, "\(seek.accessibilityValue ?? "-")")
        let name = try #require(element("name"))
        #expect(name.accessibilityLabel == "Name" && name.accessibilityValue == nil)
        #expect(name.accessibilityTraits.contains(UITextField().accessibilityTraits))
        let open = try #require(element("open_dialog"))
        #expect(open.accessibilityLabel?.lowercased() == "open dialog" && open.accessibilityTraits.contains(.button))
        let item = try #require(labelled("Item 1"))
        // The list is no element; its items are.
        #expect(element("list") == nil)

        // Frames: inside Android's screen, in the widgets' order down it.
        let screen = try #require(display.guestScreenRect.map {
            UIAccessibility.convertToScreenCoordinates(display.convert($0, to: container), in: container)
        })
        let column = [title, press, status, check, toggle, seek, name, open, item]
        for element in column {
            let frame = element.accessibilityFrame
            #expect(!frame.isEmpty && screen.insetBy(dx: -1, dy: -1).contains(frame),
                    "\(element.accessibilityLabel ?? "-"): \(frame) outside \(screen)")
        }
        for (above, below) in zip(column, column.dropFirst()) {
            #expect(above.accessibilityFrame.midY < below.accessibilityFrame.midY,
                    "\(above.accessibilityLabel ?? "-") is not above \(below.accessibilityLabel ?? "-")")
        }
        // Their place in the reading order follows.
        let order = elements()
        let positions = column.compactMap { element in order.firstIndex { $0 === element } }
        #expect(positions == positions.sorted() && positions.count == column.count)
        // The WebView's place holds the device's web view, after the list.
        func isWeb(_ item: Any) -> Bool {
            guard let view = item as? UIView else { return false }
            return view is WKWebView || view.subviews.contains { $0 is WKWebView }
        }
        #expect(await eventually { (container.accessibilityElements ?? []).contains(where: isWeb) },
                "no web view among \(container.accessibilityElements ?? [])")
        let all = container.accessibilityElements ?? []
        let web = try #require(all.firstIndex(where: isWeb))
        let lastItem = try #require(all.lastIndex { ($0 as? AndroidElement)?.accessibilityLabel?.hasPrefix("Item ") == true })
        #expect(web > lastItem)
        #expect(element("web") == nil, "the WebView's own node is no element")

        // Activation clicks; the live region says the news.
        #expect(press.accessibilityActivate())
        #expect(try await eventually { try await probeLog(operations).contains("press 1") })
        #expect(await eventually { element("status")?.accessibilityLabel == "Pressed 1 time" })
        #expect(await eventually { announced().contains("Pressed 1 time") }, "\(announced())")
        // The application's own action.
        let reset = try #require(press.accessibilityCustomActions?.first { $0.name == "Reset count" })
        #expect(reset.actionHandler?(reset) == true)
        #expect(try await eventually { try await probeLog(operations).contains("reset") })
        // A check box and a switch turn on, and say so.
        #expect(check.accessibilityActivate())
        #expect(try await eventually { try await probeLog(operations).contains("check true") })
        #expect(await eventually { element("check")?.accessibilityValue == "1" })
        #expect(toggle.accessibilityActivate())
        #expect(try await eventually { try await probeLog(operations).contains("toggle true") })
        // The seek bar steps up.
        seek.accessibilityIncrement()
        #expect(try await eventually { try await probeLog(operations).contains("seek 30") })
        #expect(await eventually { element("seek")?.accessibilityValue?.contains("30") == true })
        // The field takes the input focus, which brings the device's keyboard.
        #expect(name.accessibilityActivate())
        #expect(try await eventually { try await probeLog(operations).contains("name focus true") })
        _ = try await operations.shell("input keyevent KEYCODE_ESCAPE")
        // Scrolls move the list, page by page: the last item comes in sight.
        #expect(element("list") == nil && labelled("Item 12") == nil)
        for _ in 0..<4 where labelled("Item 12") == nil {
            let shown = try #require(elements().first { $0.accessibilityLabel?.hasPrefix("Item ") == true })
            #expect(shown.accessibilityScroll(.up))
            _ = await eventually(seconds: 3) { labelled("Item 12") != nil }
        }
        #expect(labelled("Item 12") != nil, "elements: \(elements().map { $0.accessibilityLabel ?? "-" })")
        // A dialog's elements, and its button.
        #expect(open.accessibilityActivate())
        #expect(await eventually { labelled("Probe dialog") != nil && labelled("OK") != nil })
        #expect(labelled("Dialog body") != nil)
        #expect(try #require(labelled("OK")).accessibilityActivate())
        #expect(try await eventually { try await probeLog(operations).contains("dialog ok") })
        #expect(await eventually { element("press") != nil })
        // Escape is Android's back, which leaves the probe (after putting the keyboard away, where it shows).
        for _ in 0..<3 {
            guard let press = element("press") else { break }
            #expect(press.accessibilityPerformEscape())
            _ = await eventually(seconds: 5) { element("press") == nil }
        }
        #expect(element("press") == nil)
    }
}
