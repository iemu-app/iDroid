// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// What a start does about root with a release that carries KernelSU, as the
/// model plays it against a driver that records: the switch the guest is
/// written with before the runtime is handed the start (`startRooted`,
/// `startSafeMode`) and nothing else (the manager is a seed of the release, so
/// the boot screen has no step and asks the guest nothing), the pause and its
/// starts, and the words.
@MainActor
final class KernelSURootStartTests {
    init() async { await AndroidAppsHubLock.shared.acquire() }
    deinit { Task { await AndroidAppsHubLock.shared.release() } }

    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    /// A guest shell that records what it is asked and answers nothing.
    private final class Shell: GuestShell, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var commands: [String] { lock.withLock { asked } }
        func run(_ command: String, limit: Duration) async throws -> GuestShellOutput {
            lock.withLock { asked.append(command) }
            return GuestShellOutput(text: "", exitCode: 1)
        }
    }

    private func model(rootOn: Bool, shell: (any GuestShell)? = nil) -> (AppModel, StubDriver) {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1")
        var guest = Guest.fresh(on: host)
        guest.root.on = rootOn
        let model = AppModel(guest: guest, host: host, system: system, capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        driver.kernelSURelease = KernelSURelease()
        driver.guestShell = shell
        model.driver = driver
        model.rootAvailable = true
        model.rootKind = .kernelSU
        model.refreshPlan()
        return (model, driver)
    }

    /// The run under way boots and powers off, so that the next start begins one.
    private func endRun(_ model: AppModel) {
        model.bootTracker.reach(.ready, atSeconds: 30)
        model.runEnded(RunEnd(result: 0), uptimeSeconds: 60)
    }

    @Test func theSwitchDecidesKernelSUsWordForEveryStart() {
        let (on, onDriver) = model(rootOn: true)
        on.start(.normal)
        #expect(onDriver.begunGuests.last?.root.startRooted == true)
        #expect(onDriver.begunGuests.last?.root.startSafeMode == false)
        #expect(onDriver.currentSessionRecord()?.kernelSU == .on)
        #expect(onDriver.currentSessionRecord()?.ramdisk == .stock)

        let (off, offDriver) = model(rootOn: false)
        off.start(.normal)
        #expect(offDriver.begunGuests.last?.root.startRooted == false)
        #expect(offDriver.currentSessionRecord()?.kernelSU == .off)
    }

    @Test func theBootRequestStatesTheSwitchOnlyForAReleaseWithKernelSU() {
        let word = LiveRuntime.kernelSUWord
        #expect(word(false, true, false) == UInt32(KERNARIUM_RUNTIME_ANDROID_KERNELSU_UNSTATED))
        #expect(word(true, false, false) == UInt32(KERNARIUM_RUNTIME_ANDROID_KERNELSU_OFF))
        #expect(word(true, true, false) == UInt32(KERNARIUM_RUNTIME_ANDROID_KERNELSU_ON))
        #expect(word(true, true, true) == UInt32(KERNARIUM_RUNTIME_ANDROID_KERNELSU_SAFE))
    }

    @Test func aKernelSUBootAsksTheGuestNothingWhateverTheSwitch() async {
        for (rootOn, safeMode) in [(true, false), (false, false), (true, true)] {
            let shell = Shell()
            let (model, _) = model(rootOn: rootOn, shell: shell)
            if safeMode {
                model.guest?.root.attention = .failedStart
                model.startRootSafeMode()
            } else {
                model.start(.normal)
            }
            var steps = 0
            await model.runRootAppStep(kind: .normal) { steps += 1 }
            #expect(shell.commands.isEmpty)
            #expect(steps == 0 && !model.rootAppInstalling && model.alert == nil)
        }
    }

    @Test func aKernelSUBootThatEndedBeforeAndroidBootedPausesRoot() {
        let (model, _) = model(rootOn: true)
        model.start(.normal)
        model.runEnded(RunEnd(result: -100, restartedInALoop: true), uptimeSeconds: 100)
        #expect(model.guest?.root.attention == .failedStart)
        #expect(model.guest?.root.on == true)
        // A loop of boots with KernelSU off is no failed start with root.
        let (off, _) = self.model(rootOn: false)
        off.start(.normal)
        off.runEnded(RunEnd(result: -100, restartedInALoop: true), uptimeSeconds: 100)
        #expect(off.guest?.root.attention == nil)
    }

    @Test func thePauseOffersSafeModeWhichStartsOnceWithModulesOffAndKeepsThePause() {
        let (model, driver) = model(rootOn: true)
        model.guest?.root.attention = .failedStart
        model.startRootSafeMode()
        #expect(driver.begunGuests.last?.root.startRooted == true)
        #expect(driver.begunGuests.last?.root.startSafeMode == true)
        #expect(driver.currentSessionRecord()?.kernelSU == .safe)
        #expect(model.guest?.root.attention == .failedStart)
        // The next start is without root until the person tries root again.
        endRun(model)
        model.start(.normal)
        #expect(driver.begunGuests.last?.root.startRooted == false)
        #expect(driver.begunGuests.last?.root.startSafeMode == false)
        endRun(model)
        model.tryRootAgain()
        #expect(driver.begunGuests.last?.root.startRooted == true)
        #expect(driver.begunGuests.last?.root.startSafeMode == false)
        #expect(model.guest?.root.attention == nil)
    }

    @Test func aStartWithoutRootFromThePauseKeepsIt() {
        let (model, driver) = model(rootOn: true)
        model.guest?.root.attention = .failedStart
        model.start(.normal, withoutRoot: true)
        #expect(driver.begunGuests.last?.root.startRooted == false)
        #expect(model.guest?.root.attention == .failedStart)
    }

    @Test func safeModeIsKernelSUsAlone() {
        let (model, driver) = model(rootOn: true)
        model.rootKind = .magisk
        model.guest?.root.attention = .failedStart
        model.startRootSafeMode()
        #expect(driver.begun.isEmpty)
    }

    @Test func theWordsNameTheKernelSUManager() {
        #expect(RootWords.note(.kernelSU).contains("KernelSU manager"))
        #expect(RootWords.warningBody(.kernelSU).contains("KernelSU manager"))
        #expect(!RootWords.warningBody(.kernelSU).contains("Magisk"))
        #expect(!RootWords.warningBody(.kernelSU).contains("hidden"))
        #expect(RootWords.pausedText(.kernelSU).contains("safe mode"))
        #expect(RootWords.note(.magisk) == RootWords.note && RootWords.pausedText(.magisk) == RootWords.pausedText)
    }

    @Test func theBugReportSaysKernelSU() {
        let (model, _) = model(rootOn: true)
        model.start(.normal)
        let entry = model.rootReportEntry()
        let text = entry.map { String(decoding: $0.data, as: UTF8.self) } ?? ""
        #expect(text.contains("the release carries root: KernelSU"))
        #expect(text.contains("last start's KernelSU switch: on"))
    }

    @Test func magisksAcknowledgementsAreNotShownForKernelSU() {
        let (model, _) = model(rootOn: true)
        #expect(!(model.rootAvailable && model.rootKind == .magisk))
    }
}
