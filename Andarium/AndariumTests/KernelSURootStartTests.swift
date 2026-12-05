// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// What a start does about root with a release that carries KernelSU, as the
/// model plays it against a driver that records: the switch the guest is
/// written with before the runtime is handed the start (`startRooted`,
/// `startSafeMode`), the boot screen's manager step, the pause and its
/// starts, and the words.
@MainActor
final class KernelSURootStartTests {
    init() async { await AndroidAppsHubLock.shared.acquire() }
    deinit { Task { await AndroidAppsHubLock.shared.release() } }

    private nonisolated static let package = "com.resukisu.resukisu"
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    /// A guest whose manager is listed for user 0 or not, and opens.
    private final class Shell: GuestShell, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        private var listed: Bool
        init(listed: Bool) { self.listed = listed }
        var commands: [String] { lock.withLock { asked } }
        func run(_ command: String, limit: Duration) async throws -> GuestShellOutput {
            lock.withLock { asked.append(command) }
            let package = KernelSURootStartTests.package
            switch command {
            case "pm list packages --user 0 \(package)":
                return GuestShellOutput(text: lock.withLock { listed } ? "package:\(package)\n" : "", exitCode: 0)
            case "pm install-existing --user 0 \(package)":
                lock.withLock { listed = true }
                return GuestShellOutput(text: "Package \(package) installed for user: 0\n", exitCode: 0)
            case "pm uninstall -k --user 0 \(package)":
                lock.withLock { listed = false }
                return GuestShellOutput(text: "Success\n", exitCode: 0)
            default: break
            }
            if command.hasPrefix("am get-started-user-state") { return GuestShellOutput(text: "RUNNING_UNLOCKED\n", exitCode: 0) }
            if command.hasPrefix("cmd package resolve-activity") {
                return GuestShellOutput(text: "priority=0\n\(package)/.ui.MainActivity\n", exitCode: 0)
            }
            if command.hasPrefix("am start") { return GuestShellOutput(text: "Starting: Intent { }\n", exitCode: 0) }
            if command.hasPrefix("dumpsys activity activities") {
                return GuestShellOutput(text: "  topDisplayFocusedRootTask=Task{a #6 type=standard A=10150:\(package)}\n", exitCode: 0)
            }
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
        driver.kernelSURelease = KernelSURelease(managerPackage: Self.package)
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

    @Test func aRootedBootShowsTheManagerAndOpensItOnceInThePeriod() async {
        let shell = Shell(listed: false)
        let (model, driver) = model(rootOn: true, shell: shell)
        model.start(.normal)
        var steps = 0
        await model.runRootAppStep(kind: .normal) { steps += 1 }
        #expect(steps == 1 && model.rootAppInstalling)
        #expect(shell.commands.contains("pm install-existing --user 0 \(Self.package)"))
        #expect(shell.commands.contains { $0.hasPrefix("am start") })
        #expect(model.guest?.root.managerOpened == true)
        #expect(driver.savedGuest?.root.managerOpened == true)
        #expect(model.alert == nil)
        // The next rooted start finds the manager shown and opened: it asks once.
        let again = Shell(listed: true)
        driver.guestShell = again
        endRun(model)
        model.start(.normal)
        await model.runRootAppStep(kind: .normal) { steps += 1 }
        #expect(steps == 1)
        #expect(again.commands == ["pm list packages --user 0 \(Self.package)"])
    }

    @Test func aBootWithoutRootHidesTheManagerOnceAndThenAsksNothing() async {
        let shell = Shell(listed: true)
        let (model, driver) = model(rootOn: false, shell: shell)
        model.start(.normal)
        await model.runRootAppStep(kind: .normal) {}
        #expect(shell.commands == [
            "pm list packages --user 0 \(Self.package)", "pm uninstall -k --user 0 \(Self.package)",
        ])
        #expect(model.guest?.root.managerHidden == true && driver.savedGuest?.root.managerHidden == true)
        #expect(!model.rootAppInstalling && model.alert == nil)
        let next = Shell(listed: false)
        driver.guestShell = next
        endRun(model)
        model.start(.normal)
        await model.runRootAppStep(kind: .normal) {}
        #expect(next.commands.isEmpty)
        // Root on again shows it, and a later start without root hides it again.
        model.confirmRoot()
        endRun(model)
        model.start(.normal)
        await model.runRootAppStep(kind: .normal) {}
        #expect(next.commands.contains("pm install-existing --user 0 \(Self.package)"))
        #expect(model.guest?.root.managerHidden == false)
    }

    @Test func aManagerThatCannotBeShownIsAnAlert() async {
        let failing = StubShell { command in
            command.hasPrefix("pm list") ? GuestShellOutput(text: "", exitCode: 0)
                : GuestShellOutput(text: "Failure [not installed for 0]\n", exitCode: 1)
        }
        let (model, _) = model(rootOn: true, shell: failing)
        model.start(.normal)
        await model.runRootAppStep(kind: .normal) {}
        #expect(model.alert?.title == RootWords.managerFailedTitle)
        #expect(!model.rootAppInstalling)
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

    @Test func thePauseOffersSafeModeWhichStartsOnceWithModulesOffAndKeepsThePause() async {
        let shell = Shell(listed: true)
        let (model, driver) = model(rootOn: true, shell: shell)
        model.guest?.root.attention = .failedStart
        model.guest?.root.managerOpened = true
        model.startRootSafeMode()
        #expect(driver.begunGuests.last?.root.startRooted == true)
        #expect(driver.begunGuests.last?.root.startSafeMode == true)
        #expect(driver.currentSessionRecord()?.kernelSU == .safe)
        #expect(model.guest?.root.attention == .failedStart)
        // Safe mode opens the manager, so that the person can remove a module.
        await model.runRootAppStep(kind: .normal) {}
        #expect(shell.commands.contains { $0.hasPrefix("am start") })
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
        #expect(RootWords.stepTitle(.kernelSU) == "KernelSU manager")
        #expect(RootWords.pausedText(.kernelSU).contains("safe mode"))
        #expect(RootWords.note(.magisk) == RootWords.note && RootWords.pausedText(.magisk) == RootWords.pausedText)
    }

    @Test func theBugReportSaysKernelSU() {
        let (model, _) = model(rootOn: true)
        model.start(.normal)
        let entry = model.rootReportEntry()
        let text = entry.map { String(decoding: $0.data, as: UTF8.self) } ?? ""
        #expect(text.contains("KernelSU (manager \(Self.package))"))
        #expect(text.contains("last start's KernelSU switch: on"))
    }

    @Test func magisksAcknowledgementsAreNotShownForKernelSU() {
        let (model, _) = model(rootOn: true)
        #expect(!(model.rootAvailable && model.rootKind == .magisk))
    }
}

/// A guest shell that answers by command.
private final class StubShell: GuestShell, @unchecked Sendable {
    private let answer: @Sendable (String) -> GuestShellOutput
    init(_ answer: @escaping @Sendable (String) -> GuestShellOutput) { self.answer = answer }
    func run(_ command: String, limit: Duration) async throws -> GuestShellOutput { answer(command) }
}
