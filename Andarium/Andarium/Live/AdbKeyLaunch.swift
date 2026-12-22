// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// The computer a harness launch opens its test guest to (`ANDARIUM_ADB_KEY`,
/// one line of that computer's `adbkey.pub`): each time Android has booted, its
/// key store trusts the key, USB debugging is on and so is ADB over network, as
/// a person would set them in Settings. A device run then needs neither a cable
/// nor anyone to answer Android's "Allow USB debugging?" prompt, on a release
/// runtime with ADB authorization on. Only a launch that names a test guest
/// (`ANDARIUM_GUEST_INSTANCE`) has it: the person's own guest never trusts a key
/// a launch stated. Anything that is not an adb public key is no setting.
nonisolated enum AdbKeyLaunch {
    static let environmentName = "ANDARIUM_ADB_KEY"

    static func stated(in environment: [String: String], instance: String?) -> String? {
        guard instance != nil, let text = environment[environmentName] else { return nil }
        return AdbKeyLine(text)?.line
    }
}

extension AppModel {
    /// Opens the running guest to the launch's key, unless it is open: false
    /// while Android is not up or does not take the key yet. `allowDebugging`
    /// turns the guest's USB debugging on.
    func openAdb(toLaunchKey key: String, allowDebugging: () async throws -> Void) async -> Bool {
        if session.adb { return true }
        guard case .running(.normal) = phase, adbKeysOffered else { return false }
        do {
            let known = try await adbKeys(.list)
            if !known.keys.contains(where: { AdbKeyLine($0.line)?.base64 == AdbKeyLine(key)?.base64 }) {
                guard try await adbKeys(.add(key)).failure == nil else { return false }
            }
            try await allowDebugging()
        } catch {
            return false
        }
        await refreshUsbDebugging()
        setAdbOverNetwork(true)
        if session.adb {
            let addresses = LanAddress.all(from: LanAddress.interfaceAddresses())
            print(ConsoleReport.adbOpen(addresses: addresses, port: adbNetworkPort))
        }
        return session.adb
    }

    /// Keeps the launch's guest open to its key for as long as the application
    /// runs, across Android's restarts.
    func keepAdbOpen(toLaunchKey key: String, runtime: LiveRuntime) {
        Task { [weak self, weak runtime] in
            while let self, let runtime {
                _ = await openAdb(toLaunchKey: key) { try await runtime.allowUsbDebugging() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
