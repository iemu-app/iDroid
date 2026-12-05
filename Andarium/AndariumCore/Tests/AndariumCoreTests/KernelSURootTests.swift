// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

/// A release's KernelSU record, the start it asks for, the runtime's record of
/// a KernelSU boot, and the boot screen's manager step.
struct KernelSUReleaseTests {
    private static let package = "com.resukisu.resukisu"
    private static let path = "/product/app/KernelSUManager/KernelSUManager.apk"

    private func manifest(_ root: Any?) throws -> Data {
        var object: [String: Any] = ["schema_version": 9, "release_id": "r1"]
        if let root { object["root"] = root }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func kernelSU(package: Any = Self.package, path: Any = Self.path) -> [String: Any] {
        ["kernelsu": ["manager_package": package, "manager_path": path]]
    }

    @Test func aKernelSURecordIsReadWithItsManager() throws {
        let data = try manifest(kernelSU())
        #expect(KernelSURelease(manifest: data) == KernelSURelease(managerPackage: Self.package))
        // It is no Magisk root, and a release folder carries it whatever files are there.
        #expect(RootRelease(manifest: data) == nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(ReleaseRoot.carried(in: folder, manifest: data) == .kernelSU(.init(managerPackage: Self.package)))
        #expect(ReleaseRoot.carried(in: folder, manifest: data)?.kind == .kernelSU)
    }

    @Test func aRecordThisReaderDoesNotAcceptIsNoRoot() throws {
        for root in [
            kernelSU(package: "resukisu"), kernelSU(package: "com..resukisu"), kernelSU(package: "com.1resukisu"),
            kernelSU(package: "com.resukisu; reboot"), kernelSU(package: 7),
            kernelSU(package: "a." + String(repeating: "b", count: 127)),
            ["kernelsu": ["manager_package": Self.package]] as [String: Any],
            kernelSU().merging(["apk": [:] as [String: Any]]) { first, _ in first },
            [:] as [String: Any],
        ] {
            #expect(KernelSURelease(manifest: try manifest(root)) == nil, "\(root)")
        }
        #expect(KernelSURelease(manifest: try manifest(nil)) == nil)
        #expect(KernelSURelease(manifest: Data("not json".utf8)) == nil)
        #expect(KernelSURelease.isPackageName("app.iemu.idroid_2.Manager"))
    }
}

struct KernelSUStartTests {
    private func guest(on: Bool, attention: RootState.Attention? = nil) -> Guest {
        var guest = Guest(cores: 2, memoryMiB: 2048)
        guest.root.on = on
        guest.root.attention = attention
        return guest
    }

    @Test func theSwitchAndThePauseDecideTheStart() {
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .kernelSU) == .on)
        #expect(guest(on: false).rootStart(mode: .normal, releaseRoot: .kernelSU) == .off)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: nil) == .off)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .kernelSU, withoutRootOnce: true) == .off)
        #expect(guest(on: true, attention: .failedStart).rootStart(mode: .normal, releaseRoot: .kernelSU) == .off)
    }

    @Test func safeModeIsKernelSUsAndOpenWhilePaused() {
        let paused = guest(on: true, attention: .failedStart)
        #expect(paused.rootStart(mode: .normal, releaseRoot: .kernelSU, safeModeOnce: true) == .safe)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .kernelSU, safeModeOnce: true) == .safe)
        // Magisk has none, and root off has none.
        #expect(paused.rootStart(mode: .normal, releaseRoot: .magisk, safeModeOnce: true) == .off)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .magisk, safeModeOnce: true) == .on)
        #expect(guest(on: false).rootStart(mode: .normal, releaseRoot: .kernelSU, safeModeOnce: true) == .off)
    }

    @Test func theManagerBookkeepingIsSavedAndEndsWithThePeriod() throws {
        var state = RootState()
        state.setOn(true)
        state.managerOpened = true
        state.managerHidden = true
        state.startSafeMode = true
        let decoded = try JSONDecoder().decode(RootState.self, from: JSONEncoder().encode(state))
        #expect(decoded.managerOpened == true && decoded.managerHidden && !decoded.startSafeMode)
        // An older state has neither.
        let older = try JSONDecoder().decode(RootState.self, from: Data(#"{"on":true}"#.utf8))
        #expect(older.managerOpened == nil && !older.managerHidden)
        var off = decoded
        off.setOn(false)
        #expect(off.managerOpened == nil && off.managerHidden)
        var replaced = decoded
        replaced.dataReplaced()
        #expect(replaced.managerOpened == nil && !replaced.managerHidden)
        // What a step learned is adopted only while root is on.
        var learned = RootState()
        learned.managerOpened = false
        var now = RootState()
        now.setOn(true)
        now.adoptApp(from: learned)
        #expect(now.managerOpened == false)
        var turnedOff = RootState()
        turnedOff.adoptApp(from: learned)
        #expect(turnedOff.managerOpened == nil)
    }
}

struct KernelSUSessionRecordTests {
    private func record(_ kernelSU: String?, end: String = "guest-panic", ramdisk: String = "stock") throws -> SessionRecord {
        var text = "uml-session 8\nstate ended\nend \(end)\nstatus 0\npid 1\nboot unfinished\nrestarts 0\nramdisk \(ramdisk)\n"
        if let kernelSU { text += "kernelsu \(kernelSU)\n" }
        return try #require(SessionRecord(text: text))
    }

    @Test func theRecordNamesTheSwitchABootStated() throws {
        #expect(try record("on").kernelSU == .on)
        #expect(try record("safe").kernelSU == .safe)
        #expect(try record("off").kernelSU == .off)
        #expect(try record(nil).kernelSU == nil)
        #expect(try record("sideways").kernelSU == nil)
        #expect(try record("on").bootedRooted)
        #expect(try record("safe").bootedRooted)
        #expect(!(try record("off").bootedRooted))
        #expect(!(try record(nil).bootedRooted))
        #expect(try record(nil, ramdisk: "root").bootedRooted)
    }

    @Test func aKernelSUStartThatEndedBeforeAndroidBootedIsAFailedStart() throws {
        #expect(RootFallbackRule.endedBeforeBoot(try record("on")))
        #expect(RootFallbackRule.endedBeforeBoot(try record("safe")))
        #expect(!RootFallbackRule.endedBeforeBoot(try record("off")))
        #expect(!RootFallbackRule.endedBeforeBoot(try record(nil)))
        #expect(!RootFallbackRule.endedBeforeBoot(try record("on", end: "stopped")))
    }

    @Test func theReportSaysKernelSUsOwnLines() {
        var state = RootState()
        state.setOn(true)
        state.managerOpened = true
        let release = KernelSURelease(managerPackage: "com.resukisu.resukisu")
        let text = RootReport.text(state: state, release: nil, kernelSU: release, lastKernelSU: .safe)
        #expect(text.contains("root switch: on"))
        #expect(text.contains("last start's KernelSU switch: safe"))
        #expect(text.contains("the release carries root: KernelSU (manager com.resukisu.resukisu)"))
        #expect(text.contains("KernelSU manager opened in this period of root: yes"))
        #expect(!text.contains("Magisk"))
        #expect(RootReport.text(state: RootState(), release: nil, kernelSU: release).contains("switch: unknown"))
    }
}

struct KernelSUManagerStepTests {
    private static let package = "com.resukisu.resukisu"
    private let release = KernelSURelease(managerPackage: Self.package)
    private let noWait: @Sendable (Duration) async -> Void = { _ in }
    private var rooted: RootState {
        var state = RootState()
        state.setOn(true)
        return state
    }

    private static let listed = "package:\(package)\n"
    private static let resolved = "priority=0 preferredOrder=0\n\(package)/.ui.MainActivity\n"
    private static let focused = "  topDisplayFocusedRootTask=Task{a1 #12 type=standard A=10150:\(package)}\n"

    /// A guest whose manager is listed for user 0 or not, whose show and hide
    /// end with `exit`, and whose manager opens.
    private func shell(listed: Bool, probeExit: Int = 0, exit: Int = 0, failure: String = "") -> RootScriptedShell {
        RootScriptedShell { command in
            switch command {
            case KernelSUManager.probeCommand(package: Self.package):
                return GuestShellOutput(text: listed ? Self.listed : "", exitCode: probeExit)
            case KernelSUManager.showCommand(package: Self.package):
                return GuestShellOutput(text: failure.isEmpty ? "Package \(Self.package) installed for user: 0\n" : failure, exitCode: exit)
            case KernelSUManager.hideCommand(package: Self.package):
                return GuestShellOutput(text: failure.isEmpty ? "Success\n" : failure, exitCode: exit)
            case MagiskApp.userStateCommand: return GuestShellOutput(text: "RUNNING_UNLOCKED\n", exitCode: 0)
            case MagiskApp.resolveCommand(package: Self.package): return GuestShellOutput(text: Self.resolved, exitCode: 0)
            case MagiskApp.focusCommand: return GuestShellOutput(text: Self.focused, exitCode: 0)
            default:
                return command.hasPrefix("am start")
                    ? GuestShellOutput(text: "Starting: Intent { }\n", exitCode: 0) : GuestShellOutput(text: "", exitCode: 1)
            }
        }
    }

    @Test func theProbeReadsOnlyTheExactPackage() {
        func presence(_ text: String, _ exit: Int? = 0) -> KernelSUManager.Presence {
            KernelSUManager.presence(of: GuestShellOutput(text: text, exitCode: exit), package: Self.package)
        }
        #expect(presence(Self.listed) == .shown)
        #expect(presence("") == .hidden)
        #expect(presence("package:\(Self.package).extra\n") == .hidden)
        #expect(presence(Self.listed, 1) == .unknown)
        #expect(presence("Error: unknown user\n") == .unknown)
    }

    @Test func aHiddenManagerIsShownAndOpenedOnceInAPeriod() async {
        let guest = shell(listed: false)
        let showed = RootCounter()
        let outcome = await KernelSUManagerStep.show(
            shell: guest, release: release, state: rooted, safeMode: false, showing: { await showed.bump() },
            sleep: noWait)
        guard case .shown(let state) = outcome else { Issue.record("not shown: \(outcome)"); return }
        #expect(state.managerOpened == true)
        #expect(await showed.value == 1)
        #expect(guest.commands == [
            KernelSUManager.probeCommand(package: Self.package), KernelSUManager.showCommand(package: Self.package),
            MagiskApp.userStateCommand, MagiskApp.resolveCommand(package: Self.package),
            MagiskApp.startCommand(component: "\(Self.package)/.ui.MainActivity"), MagiskApp.focusCommand,
        ])
        // The next start of the period finds it shown and opened: nothing to do.
        let again = shell(listed: true)
        let next = await KernelSUManagerStep.show(
            shell: again, release: release, state: state, safeMode: false, showing: { await showed.bump() },
            sleep: noWait)
        #expect(next == .notNeeded)
        #expect(again.commands == [KernelSUManager.probeCommand(package: Self.package)])
        #expect(await showed.value == 1)
    }

    @Test func safeModeOpensTheManagerEveryTime() async {
        var opened = rooted
        opened.managerOpened = true
        let shell = shell(listed: true)
        let outcome = await KernelSUManagerStep.show(
            shell: shell, release: release, state: opened, safeMode: true, showing: {}, sleep: noWait)
        guard case .shown(let state) = outcome else { Issue.record("not opened: \(outcome)"); return }
        #expect(state.managerOpened == true)
        #expect(!shell.commands.contains(KernelSUManager.showCommand(package: Self.package)))
        #expect(shell.commands.contains(MagiskApp.focusCommand))
    }

    @Test func aShowThatFailsIsAFailure() async {
        for failing in [
            shell(listed: false, exit: 1), shell(listed: false, failure: "Failure [not installed for 0]\n"),
            shell(listed: false, probeExit: 1, exit: 1),
        ] {
            let outcome = await KernelSUManagerStep.show(
                shell: failing, release: release, state: rooted, safeMode: false, showing: {}, sleep: noWait)
            #expect(outcome.isFailure)
        }
        // A probe that cannot be read is answered by the show itself.
        let unread = shell(listed: false, probeExit: 1)
        let outcome = await KernelSUManagerStep.show(
            shell: unread, release: release, state: rooted, safeMode: false, showing: {}, sleep: noWait)
        #expect(!outcome.isFailure)
    }

    @Test func aManagerThatDoesNotOpenIsRecordedAndIsNoFailure() async {
        let shell = RootScriptedShell { command in
            command == KernelSUManager.probeCommand(package: Self.package)
                ? GuestShellOutput(text: Self.listed, exitCode: 0) : GuestShellOutput(text: "", exitCode: 1)
        }
        let outcome = await KernelSUManagerStep.show(
            shell: shell, release: release, state: rooted, safeMode: false, showing: {},
            opening: .init(unlockPolls: 1, pollInterval: .zero, attempts: 2, retryInterval: .zero, commandLimit: .seconds(1)),
            sleep: noWait)
        guard case .shown(let state) = outcome else { Issue.record("not recorded: \(outcome)"); return }
        #expect(state.managerOpened == false)
    }

    @Test func theStepIsBoundedAndACancelReleasesIt() async {
        let stuck = RootScriptedShell { _ in
            try await Task.sleep(for: .seconds(3600))
            return GuestShellOutput(text: "", exitCode: 0)
        }
        let start = ContinuousClock.now
        let outcome = await KernelSUManagerStep.show(
            shell: stuck, release: release, state: rooted, safeMode: false, showing: {}, limit: .milliseconds(50),
            sleep: noWait)
        #expect(outcome.isFailure)
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test func aStartWithoutRootHidesTheManager() async {
        let shown = shell(listed: true)
        #expect(await KernelSUManagerStep.hide(shell: shown, release: release))
        #expect(shown.commands == [
            KernelSUManager.probeCommand(package: Self.package), KernelSUManager.hideCommand(package: Self.package),
        ])
        let hidden = shell(listed: false)
        #expect(await KernelSUManagerStep.hide(shell: hidden, release: release))
        #expect(hidden.commands == [KernelSUManager.probeCommand(package: Self.package)])
        #expect(!(await KernelSUManagerStep.hide(shell: shell(listed: true, exit: 1), release: release)))
        #expect(KernelSUManager.hideCommand(package: Self.package) == "pm uninstall -k --user 0 com.resukisu.resukisu")
        #expect(KernelSUManager.showCommand(package: Self.package) == "pm install-existing --user 0 com.resukisu.resukisu")
    }
}
