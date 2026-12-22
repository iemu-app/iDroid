// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// A harness launch that states a computer's adb key (`ANDARIUM_ADB_KEY`):
/// which launches have it, and what the model does with the running guest.
@MainActor
struct AdbKeyLaunchTests {
    /// A key as `adbkey.pub` holds it, whose modulus the application never reads.
    private static func key(_ fill: UInt8, comment: String = "") -> String {
        let structure = [UInt8(AdbPublicKey.wordCount), 0, 0, 0]
            + [UInt8](repeating: fill, count: AdbPublicKey.structureSize - 4)
        return Data(structure).base64EncodedString() + (comment.isEmpty ? "" : " " + comment)
    }

    private func running() -> (AppModel, StubDriver) {
        let host = HostDevice(
            name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000)
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host,
            system: SystemInfo(
                version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        driver.debugging = false
        driver.guestAdbKeys = []
        model.driver = driver
        model.phase = .running(.normal)
        return (model, driver)
    }

    @Test func onlyALaunchThatNamesATestGuestHasTheKey() {
        let environment = [AdbKeyLaunch.environmentName: Self.key(1, comment: "tester@computer") + "\n"]
        #expect(AdbKeyLaunch.stated(in: environment, instance: "ipad") == Self.key(1, comment: "tester@computer"))
        #expect(AdbKeyLaunch.stated(in: environment, instance: nil) == nil, "the person's own guest")
        #expect(AdbKeyLaunch.stated(in: [:], instance: "ipad") == nil)
        for text in ["", "1", "QUJD", Self.key(1) + "\n" + Self.key(2)] {
            #expect(AdbKeyLaunch.stated(in: [AdbKeyLaunch.environmentName: text], instance: "ipad") == nil, "\(text)")
        }
    }

    @Test func aRunningGuestTrustsTheKeyAndOpensOnce() async {
        let (model, driver) = running()
        let open = { await model.openAdb(toLaunchKey: Self.key(1)) { driver.debugging = true } }
        #expect(await open())
        #expect(driver.guestAdbKeys == [Self.key(1)])
        #expect(model.session.adb && driver.listening)
        // Open already: nothing is asked of the guest again.
        let asked = driver.adbKeyRequests.count
        #expect(await open())
        #expect(driver.adbKeyRequests.count == asked && driver.starts == 1)
    }

    @Test func aKeyTheGuestTrustsIsNotAddedAgain() async {
        let (model, driver) = running()
        driver.guestAdbKeys = [Self.key(1, comment: "earlier@computer")]
        #expect(await model.openAdb(toLaunchKey: Self.key(1)) { driver.debugging = true })
        #expect(driver.adbKeyRequests == [.list])
    }

    @Test func aGuestThatIsNotReadyStaysClosed() async {
        let starting = running()
        starting.0.phase = .home
        #expect(await !starting.0.openAdb(toLaunchKey: Self.key(1)) {})
        let offersNone = running()
        offersNone.1.guestAdbKeys = nil
        #expect(await !offersNone.0.openAdb(toLaunchKey: Self.key(1)) {})
        let refuses = running()
        refuses.1.adbKeysFailure = .unavailable
        #expect(await !refuses.0.openAdb(toLaunchKey: Self.key(1)) { refuses.1.debugging = true })
        let debuggingFails = running()
        #expect(await !debuggingFails.0.openAdb(toLaunchKey: Self.key(1)) { throw CancellationError() })
        for (model, driver) in [starting, offersNone, refuses, debuggingFails] {
            #expect(!model.session.adb && driver.starts == 0)
        }
    }
}
