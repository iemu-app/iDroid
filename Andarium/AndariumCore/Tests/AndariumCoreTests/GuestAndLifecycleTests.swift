// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore
import AndariumCoreTestSupport

private let ipad = HostDevice(
    name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
)
private let fullIpad = HostDevice(
    name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 1_000_000_000
)

struct GuestTests {
    @Test func aFreshGuestTakesTheHostsChoices() {
        let guest = Guest.fresh(on: ipad)
        #expect(guest.cores == 6)
        // The safe limit is 4096 MiB here: nothing to round down or clamp.
        #expect(guest.memoryMiB == 4096)
        #expect(!guest.includeInBackups)
        #expect(guest.microphone == .ask && guest.camera == .ask && guest.location == .ask)
        #expect(guest.haptics)
    }

    @Test func erasedKeepsTheChoices() {
        var guest = Guest.fresh(on: ipad)
        guest.microphone = .on
        guest.camera = .off
        guest.includeInBackups = true
        guest.memoryMiB = 2048
        guest.usedBytes = 5_000_000_000

        let erased = guest.erased
        #expect(erased.usedBytes == 0)
        #expect(erased.microphone == .on && erased.camera == .off && erased.location == .ask)
        #expect(erased.includeInBackups)
        #expect(erased.memoryMiB == 2048)
    }

    @Test func hapticsAreOnForANewGuestAndForOneStoredBefore() throws {
        #expect(Guest.fresh(on: ipad).haptics)
        // A record from before the switch has no such key: the guest behaves as it did.
        let before = Data(#"{"cores":2,"memoryMiB":1024,"capacityGiB":8,"microphone":true,"includeInBackups":false}"#.utf8)
        #expect(try JSONDecoder().decode(Guest.self, from: before).haptics)
        #expect(Guest(cores: 2, memoryMiB: 1024).haptics)
    }

    @Test func theHapticsChoiceIsKeptAsChosenThroughSaveAndErase() throws {
        var guest = Guest.fresh(on: ipad)
        guest.haptics = false
        let saved = try JSONEncoder().encode(guest)
        #expect(try JSONDecoder().decode(Guest.self, from: saved).haptics == false)
        #expect(try JSONDecoder().decode(Guest.self, from: JSONEncoder().encode(guest.erased)).haptics == false)
        #expect(guest.erased.haptics == false)
        guest.haptics = true
        #expect(try JSONDecoder().decode(Guest.self, from: JSONEncoder().encode(guest)).haptics)
        // It is a choice of its own: the other switches are as they were.
        let off = Data(#"{"cores":2,"memoryMiB":1024,"capacityGiB":8,"microphone":true,"includeInBackups":false,"haptics":false}"#.utf8)
        let decoded = try JSONDecoder().decode(Guest.self, from: off)
        #expect(!decoded.haptics && decoded.microphone == .on && decoded.location == .ask)
    }

    /// A switch stored before there were three choices: on stays on, and
    /// off becomes ask, for each of the three; a value that is neither a
    /// choice nor a switch is ask.
    @Test func aStoredSwitchReadsAsOnOrAsk() throws {
        for (stored, choice) in [("true", PermissionChoice.on), ("false", .ask)] {
            let data = Data(
                #"{"cores":2,"memoryMiB":1024,"microphone":\#(stored),"location":\#(stored),"camera":\#(stored),"includeInBackups":false}"#
                    .utf8)
            let guest = try JSONDecoder().decode(Guest.self, from: data)
            #expect(guest.microphone == choice && guest.location == choice && guest.camera == choice)
        }
        let odd = Data(#"{"cores":2,"memoryMiB":1024,"microphone":"maybe","camera":3,"includeInBackups":false}"#.utf8)
        let guest = try JSONDecoder().decode(Guest.self, from: odd)
        #expect(guest.microphone == .ask && guest.camera == .ask && guest.location == .ask)
    }

    @Test func eachChoiceIsStoredAsItsName() throws {
        var guest = Guest.fresh(on: ipad)
        guest.microphone = .off
        guest.location = .on
        let text = String(decoding: try JSONEncoder().encode(guest), as: UTF8.self)
        #expect(text.contains(#""microphone":"off""#) && text.contains(#""location":"on""#))
        #expect(text.contains(#""camera":"ask""#))
        #expect(try JSONDecoder().decode(Guest.self, from: Data(text.utf8)) == guest)
    }

    @Test func aChoiceGivesTheDeviceOnlyWhereIOSAllowsItAndAsksAtUseOnlyUnderAsk() {
        #expect(!PermissionChoice.off.gives(allowed: true))
        #expect(PermissionChoice.ask.gives(allowed: true) && PermissionChoice.on.gives(allowed: true))
        #expect(PermissionChoice.allCases.allSatisfy { !$0.gives(allowed: false) })
        #expect(PermissionChoice.ask.asksAtUse(notAsked: true))
        #expect(!PermissionChoice.ask.asksAtUse(notAsked: false))
        #expect(!PermissionChoice.on.asksAtUse(notAsked: true) && !PermissionChoice.off.asksAtUse(notAsked: true))
    }

    @Test func onlyTheChoicesAreStored() throws {
        var guest = Guest.fresh(on: ipad)
        guest.usedBytes = 123
        let data = try JSONEncoder().encode(guest)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("usedBytes"))

        let decoded = try JSONDecoder().decode(Guest.self, from: data)
        #expect(decoded.usedBytes == 0)
        #expect(decoded.cores == guest.cores)
    }

    /// The data has no capacity: one an earlier version stored, with a growth
    /// it waited for, is read past and dropped at the next save.
    @Test func aStoredCapacityIsNoChoiceAnyMore() throws {
        let stored = Data(#"{"cores":2,"memoryMiB":2048,"capacityGiB":16,"pendingCapacityGiB":24,"microphone":false,"includeInBackups":true}"#.utf8)
        let guest = try JSONDecoder().decode(Guest.self, from: stored)
        #expect(guest.cores == 2 && guest.memoryMiB == 2048 && guest.includeInBackups)
        let text = String(decoding: try JSONEncoder().encode(guest), as: UTF8.self)
        #expect(!text.contains("capacity") && !text.contains("Capacity"))
    }
}

struct LifecycleTests {
    @Test func noGuestCannotStart() {
        var life = Lifecycle(guest: nil)
        #expect(life.start(.normal, host: ipad) == .noGuest)
        #expect(life.phase == .home)
    }

    /// Metal 4 starts with the A14: an earlier chip cannot draw the guest, so
    /// nothing starts, with or without a guest, and the words name the chip.
    @Test func aDeviceThatCannotDrawTheGuestNeverStarts() {
        var older = ipad
        older.runsGuestGraphics = false
        var life = Lifecycle(guest: Guest.fresh(on: older))
        #expect(life.start(.normal, host: older) == .needsNewerChip)
        #expect(life.start(.normal, host: older, plan: .firstStart) == .needsNewerChip)
        #expect(life.phase == .home)
        #expect(Lifecycle(guest: nil).startVerdict(.normal, host: older) == .needsNewerChip)
        #expect(DeviceRequirement.title.contains("A14"))
        #expect(DeviceRequirement.explanation(deviceName: "iPhone").contains("this iPhone"))
        #expect(ipad.runsGuestGraphics)
    }

    @Test func aStartNeedsRoomForAndroidsOwnWrites() {
        var life = Lifecycle(guest: Guest.fresh(on: ipad))
        let verdict = life.start(.normal, host: fullIpad)
        #expect(verdict == .lowSpace(neededBytes: Limits.startReserveBytes, freeBytes: 1_000_000_000))
        #expect(life.phase == .home)
    }

    /// The person's launch goes straight to Android where Start would, and
    /// stays on Home where Home has something to say first.
    @Test func aLaunchStartsAndroidUnlessHomeHasSomethingToSay() {
        let life = Lifecycle(guest: Guest.fresh(on: ipad))
        for plan in [StartPlan.normal, .firstStart, .update(from: "r1", to: "r2")] {
            #expect(life.startsAtLaunch(host: ipad, plan: plan), "\(plan)")
        }
        // An update that did not finish, whether or not Start may try it
        // again, and a guest that cannot start with this Android.
        #expect(!life.startsAtLaunch(host: ipad, plan: .unfinishedUpdate(to: "r2", canRetry: true, canRestore: true)))
        #expect(!life.startsAtLaunch(host: ipad, plan: .unfinishedUpdate(to: "r2", canRetry: false, canRestore: false)))
        #expect(!life.startsAtLaunch(host: ipad, plan: .blocked(.olderAndroid)))
        // No guest: Home, whose Start sets one up.
        #expect(!Lifecycle(guest: nil).startsAtLaunch(host: ipad, plan: .normal))
        // Less room than Android's first start needs, though a start's reserve fits.
        var short = ipad
        short.freeStorageBytes = Limits.firstStartReserveBytes - 1
        #expect(short.hasRoom(for: Limits.startReserveBytes))
        #expect(!life.startsAtLaunch(host: short, plan: .normal))
        // A chip that cannot draw the guest.
        var older = ipad
        older.runsGuestGraphics = false
        #expect(!life.startsAtLaunch(host: older, plan: .normal))
        // A run under way or one that failed in this process.
        var running = life
        running.phase = .running(.normal)
        #expect(!running.startsAtLaunch(host: ipad, plan: .normal))
        // An earlier run that ended badly is told on Home; iOS closing the
        // application in the background is not a reason to wait.
        var ended = life
        ended.notice = .sessionEnded(SessionEndNotice(title: "Ended", text: "It ended."))
        #expect(!ended.startsAtLaunch(host: ipad, plan: .normal))
        var closed = life
        closed.notice = .closedInBackground
        #expect(closed.startsAtLaunch(host: ipad, plan: .normal))
    }

    @Test func aFirstStartBootsThenRuns() {
        var life = Lifecycle(guest: Guest.fresh(on: ipad))
        #expect(life.start(.normal, host: ipad, plan: .firstStart) == .allowed(.firstStart))
        #expect(life.phase == .booting(.firstStart))
        life.finishBoot(.firstStart)
        #expect(life.phase == .running(.normal))
    }

    @Test func eraseLeavesNoGuestAndNoNotice() {
        var life = Lifecycle(guest: Guest.fresh(on: ipad))
        life.notice = .closedInBackground
        life.erase()
        #expect(life.guest == nil)
        #expect(life.notice == nil)
        #expect(life.phase == .home)
        #expect(life.startVerdict(.normal, host: ipad) == .noGuest)
        life.create(Guest.fresh(on: ipad))
        #expect(life.guest != nil)
    }

    @Test func androidsDataErasedKeepsTheGuestAndItsChoices() {
        var guest = Guest.fresh(on: ipad)
        guest.memoryMiB = 2048
        guest.usedBytes = 4_000_000_000
        var life = Lifecycle(guest: guest)
        life.factoryReset()
        #expect(life.notice == nil)
        #expect(life.guest?.memoryMiB == 2048)
        #expect(life.guest?.usedBytes == 0)
    }

    @Test func theRunEndsInOneOfThreeWays() {
        var life = Lifecycle(guest: Guest.fresh(on: ipad))
        _ = life.start(.normal, host: ipad)
        life.finishBoot(.normal)
        life.restart()
        #expect(life.phase == .booting(.restart))
        life.powerOff()
        #expect(life.phase == .home)
        life.fail()
        #expect(life.phase == .failed)
    }

    @Test func aRunEndFollowsTheRuntimeResult() {
        #expect(RunEnd(result: 0).phase == .home)
        #expect(RunEnd(result: -5).phase == .failed)
        #expect(RunEnd(result: 0, restartedInALoop: true).phase == .failed)
        // Whose choice the end was does not change where it leads.
        #expect(RunEnd(result: -5, stoppedByUser: true).phase == .failed)
        #expect(RunEnd(result: 0, stoppedByUser: true).phase == .home)
        // Android's rescue and its factory reset release the guest for Home.
        #expect(RunEnd(result: -102, rescuePrompt: true).phase == .home)
        let reset = RunEnd(result: -103, factoryReset: true)
        #expect(reset.released && !reset.poweredOff && reset.phase == .home)
        // A start stopped before the runtime ran still ends at Home, and says so.
        let before = RunEnd(result: 0, stoppedByUser: true, beforeRuntime: true)
        #expect(before.phase == .home && before.beforeRuntime)
        #expect(!RunEnd(result: 0, stoppedByUser: true).beforeRuntime)
    }

    @Test func theFailureReportSaysTheStopWasTheirs() {
        let system = SystemInfo(
            version: "17", release: "20261031-los24-r4",
            kernel: "Linux 6.18.54", architecture: "arm64, 4 KiB pages", appVersion: "1.0 (1)"
        )
        let guest = Guest(cores: 2, memoryMiB: 1536)
        let report = RunEnd(result: -5, stoppedByUser: true)
            .report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: 197)
        #expect(report.hasSuffix("Virtual machine ended: it was stopped from the boot screen after 3:17"))
    }

    @Test func theFailureReportNamesTheMemoryTheDeviceWouldNotGive() {
        let system = SystemInfo(
            version: "17", release: "20261031-los24-r4",
            kernel: "Linux 6.18.54", architecture: "arm64, 4 KiB pages", appVersion: "1.0 (1)"
        )
        let guest = Guest(cores: 2, memoryMiB: 2048)
        let refused = RunEnd(result: -101, memoryRefusedMiB: 2048)
        // The run never began, so it did not run for any time.
        #expect(refused.report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: nil) == """
            \(AppName.display) 1.0 (1) · 20261031-los24-r4
            Linux 6.18.54 · 2 vCPUs · 2 GiB
            Virtual machine ended: it could not start (this device could not give it 2 GiB of memory)
            """)
        // The report of the run as the application makes it measures the time
        // from the call that began it, which the refusal ends within seconds:
        // the line still says the run never ran for any time.
        #expect(
            refused.report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: 3)
                == refused.report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: nil))
        // It is a failure that leads to the failure screen, and a clean
        // power-off with the same size in it is not one.
        #expect(refused.phase == .failed)
        #expect(!refused.poweredOff)
        // The report of a launch's own start failure keeps its own words.
        let launch = RunEnd(result: -1, startFailure: "2 GiB of memory is more than this device can give", memoryRefusedMiB: 2048)
        #expect(
            launch.report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: nil)
                .hasSuffix("it could not start (2 GiB of memory is more than this device can give)"))
        // Without the cause a result of -2, the library's own out-of-memory
        // status, is only a runtime result: a failed allocation of its own
        // returns it too.
        #expect(
            RunEnd(result: -2).report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: nil)
                .hasSuffix("Virtual machine ended: runtime result -2"))
    }

    @Test func lowerMemoryIsAdvisedOnlyWhereASmallerSizeIsOffered() {
        let refused = RunEnd(result: -101, memoryRefusedMiB: 2048)
        #expect(refused.canLowerMemory(leastOfferedMiB: 1536))
        // The size the ruler starts at cannot be lowered, and neither can one
        // below it (a device whose ruler holds a single size).
        #expect(!refused.canLowerMemory(leastOfferedMiB: 2048))
        #expect(!refused.canLowerMemory(leastOfferedMiB: 2560))
        // An end that names no refused memory has nothing to lower.
        #expect(!RunEnd(result: -2).canLowerMemory(leastOfferedMiB: 1536))
        #expect(!RunEnd(result: -5, stoppedByUser: true).canLowerMemory(leastOfferedMiB: 1536))
    }

    /// The start of a process with no room for any virtual machine ends before
    /// the runtime with the loader's own reason, and no size is one to lower.
    @Test func aProcessWithNoRoomEndsWithTheReasonAndNoAdviceToLowerTheMemory() {
        let system = SystemInfo(
            version: "17", release: "20261031-los24-r4",
            kernel: "Linux 6.18.54", architecture: "arm64, 4 KiB pages", appVersion: "1.0 (1)"
        )
        let guest = Guest(cores: 2, memoryMiB: 0)
        let end = RunEnd(
            result: -1, startFailure: MemoryRefusal.reason(memoryMiB: 0, ceilingMiB: 0), memoryRefusedMiB: 0)
        #expect(end.phase == .failed)
        #expect(!end.canLowerMemory(leastOfferedMiB: 0))
        #expect(
            end.report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: nil)
                .hasSuffix("Virtual machine ended: it could not start (this device has no room for the virtual machine\u{2019}s memory)"))
    }

    @Test func cleanPowerOffAllowsAnotherStartAndFailureRequiresRelaunch() {
        var life = Lifecycle(guest: Guest.fresh(on: ipad))
        #expect(life.start(.normal, host: ipad) == .allowed(.normal))
        life.finishBoot(.normal)
        life.powerOff()
        #expect(life.phase == .home)
        #expect(life.start(.normal, host: ipad) == .allowed(.normal))
        life.fail()
        #expect(life.start(.normal, host: ipad) == .relaunchRequired)
        #expect(life.phase == .failed)
    }

    @Test func theFailureReportSaysVCPUForASingleProcessor() {
        let system = SystemInfo(
            version: "17", release: "20261031-los24-r4",
            kernel: "Linux 6.18.54", architecture: "arm64, 4 KiB pages", appVersion: "1.0 (1)"
        )
        let guest = Guest(cores: 1, memoryMiB: 1536)
        let report = RunEnd(result: -5).report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: 74)
        #expect(report.contains("Linux 6.18.54 · 1 vCPU · 1.5 GiB\n"))
    }

    @Test func theFailureReportNamesTheBuildAndTheEnd() {
        let system = SystemInfo(
            version: "17", release: "20261031-los24-r4",
            kernel: "Linux 6.18.54", architecture: "arm64, 4 KiB pages", appVersion: "1.0 (1)"
        )
        let guest = Guest(cores: 2, memoryMiB: 1536)
        let report = RunEnd(result: -5).report(appVersion: "1.0 (1)", system: system, guest: guest, uptimeSeconds: 74)
        #expect(report == """
            \(AppName.display) 1.0 (1) · 20261031-los24-r4
            Linux 6.18.54 · 2 vCPUs · 1.5 GiB
            Virtual machine ended: runtime result -5 after 1:14
            """)
    }
}
