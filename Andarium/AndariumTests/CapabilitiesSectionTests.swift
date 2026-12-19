// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AndariumCoreTestSupport
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// The Permissions section as the application draws it: Location, Microphone
/// and Camera with their menus, and the Haptics switch only on a device that
/// has haptics, its value the guest's choice, kept and passed to the driver.
/// The Simulator has no Taptic Engine, so a test states the capability the way
/// the runtime does for a device.
@MainActor
@Suite(.serialized)
struct CapabilitiesSectionTests {
    private let host = HostDevice(
        name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private func model(hapticsAvailable: Bool) -> (model: AppModel, driver: StubDriver) {
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host,
            system: SystemInfo(version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1
        )
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        model.hapticsAvailable = hapticsAvailable
        return (model, driver)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private func switches(in view: UIView) -> [UISwitch] {
        var found: [UISwitch] = []
        if let control = view as? UISwitch { found.append(control) }
        for child in view.subviews { found += switches(in: child) }
        return found
    }

    /// Every accessibility label the view draws.
    private func labels(in root: NSObject, depth: Int = 0) -> [String] {
        guard depth < 64 else { return [] }
        var found = root.accessibilityLabel.map { [$0] } ?? []
        var children = (root.accessibilityElements ?? []).compactMap { $0 as? NSObject }
        if let view = root as? UIView { children += view.subviews }
        for child in children { found += labels(in: child, depth: depth + 1) }
        return found
    }

    /// Hosts the section on the application's window, laid out at a phone's
    /// width, and waits for its three permission rows and `count` switches to
    /// be drawn.
    private func host(_ model: AppModel, count: Int, in lease: HostWindow.Lease) async throws -> UIHostingController<some View> {
        let controller = UIHostingController(rootView: CapabilitiesSection().environment(model).frame(width: 390))
        lease.window.rootViewController = controller
        controller.view.layoutIfNeeded()
        let drawn = await eventually {
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            let words = labels(in: controller.view).joined(separator: "\n")
            return ["Location", "Microphone", "Camera"].allSatisfy(words.contains)
                && switches(in: controller.view).count == count
        }
        try #require(drawn, "the section drew \(labels(in: controller.view)) and \(switches(in: controller.view).count) switches")
        return controller
    }

    @Test func theSwitchIsThereOnADeviceWithHapticsAndAbsentOnOneWithout() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        // Location, Microphone and Camera are menus; Haptics, last, the one switch.
        let with = model(hapticsAvailable: true)
        let controller = try await host(with.model, count: 1, in: lease)
        #expect(switches(in: controller.view).count == 1)
        let without = model(hapticsAvailable: false)
        let other = try await host(without.model, count: 0, in: lease)
        #expect(switches(in: other.view).isEmpty)
    }

    @Test func theBluetoothRowIsBetweenCameraAndHapticsWhereItIsOffered() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (offered, driver) = model(hapticsAvailable: true)
        offered.bluetoothReleaseOffers = true
        // The rows of Bluetooth LE run with the launch's value on, as a launch that states it has it.
        offered.bluetoothLE = .on
        // A preview takes the access as given.
        offered.bluetoothAccess = .allowed
        let controller = try await host(offered, count: 2, in: lease)
        // The switches are Bluetooth's, then Haptics': the permission rows above them are menus.
        let bluetooth = try #require(switches(in: controller.view).dropLast().last)
        #expect(!bluetooth.isOn)
        bluetooth.setOn(true, animated: false)
        bluetooth.sendActions(for: .valueChanged)
        #expect(await eventually { offered.guest?.bluetooth == true })
        #expect(driver.savedGuest?.bluetooth == true)
        // Only Bluetooth's own choice changed: the others, Haptics included, are as they were.
        #expect(offered.guest?.haptics == true && offered.guest?.camera == .ask)
        #expect(switches(in: controller.view).map(\.isOn) == [true, true])
        let notOffered = model(hapticsAvailable: true)
        let other = try await host(notOffered.model, count: 1, in: lease)
        #expect(switches(in: other.view).count == 1)
    }

    @Test func aDeviceWithoutBluetoothShowsTheRowWithItsSwitchDisabled() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (simulated, _) = model(hapticsAvailable: false)
        simulated.bluetoothReleaseOffers = true
        simulated.bluetoothLE = .on
        simulated.bluetoothAccess = .unavailable
        let controller = try await host(simulated, count: 1, in: lease)
        let bluetooth = try #require(switches(in: controller.view).last)
        #expect(!bluetooth.isEnabled && !bluetooth.isOn)
    }

    @Test func theSwitchIsTheGuestsChoiceAndRoundTrips() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, driver) = model(hapticsAvailable: true)
        let controller = try await host(model, count: 1, in: lease)
        var haptics = try #require(switches(in: controller.view).last)
        // On for a new guest.
        #expect(haptics.isOn)

        haptics.setOn(false, animated: false)
        haptics.sendActions(for: .valueChanged)
        #expect(await eventually { model.guest?.haptics == false })
        #expect(!driver.haptics)
        #expect(driver.savedGuest?.haptics == false)
        // The other three are as they were.
        #expect(model.guest?.location == .ask && model.guest?.microphone == .ask && model.guest?.camera == .ask)

        haptics = try #require(switches(in: controller.view).last)
        #expect(!haptics.isOn)
        haptics.setOn(true, animated: false)
        haptics.sendActions(for: .valueChanged)
        #expect(await eventually { model.guest?.haptics == true })
        #expect(driver.haptics)
        #expect(driver.savedGuest?.haptics == true)
    }

    @Test func theRowShowsTheChoiceItIsGiven() async throws {
        let lease = try await HostWindow.take()
        defer { lease.give() }
        let (model, _) = model(hapticsAvailable: true)
        model.guest?.haptics = false
        let controller = try await host(model, count: 1, in: lease)
        #expect(try #require(switches(in: controller.view).last).isOn == false)
    }
}
