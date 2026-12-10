// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// Home before a guest exists sets the virtual machine up with its choices
/// and starts Android; the person's launch starts Android at once unless Home
/// has something to say first; and the session's Factory Reset powers Android
/// off, erases the virtual machine and shows Home with the choices it had.
@MainActor
struct SpecsAndLaunchTests {
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )
    private let system = SystemInfo(
        version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1")

    /// A model with a driver that keeps the guest and ends a run Android is
    /// asked to power off.
    private func make(_ guest: Guest?, plan: StartPlan = .normal, host: HostDevice? = nil) -> (AppModel, StubDriver) {
        let model = AppModel(
            guest: guest, host: host ?? self.host, system: system, capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: plan)
        driver.model = model
        model.driver = driver
        // A test never opens the system's Settings.
        model.openSettings = {}
        model.refreshPlan()
        return (model, driver)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// A guest in a run, as Settings over a session has it.
    private func running(_ guest: Guest) -> (AppModel, StubDriver) {
        let (model, driver) = make(guest)
        model.start(.normal)
        model.finishBoot(.normal)
        return (model, driver)
    }

    // MARK: Home before a guest exists

    @Test func homeWithoutAGuestStartsFromTheHostsDefaultsAndItsStartSetsUpAndStarts() async {
        let (model, driver) = make(nil, plan: .firstStart)
        #expect(model.specs == Guest.fresh(on: host))
        #expect(model.specs.microphone == .ask && model.specs.camera == .ask && model.specs.location == .ask)
        #expect(model.specs.haptics)
        // The rows change the page's choices while there is no guest.
        model.specsDraft = model.specs
        model.specsDraft?.cores = 2
        model.setMicrophone(.off)
        model.setHaptics(false)
        #expect(model.guest == nil)
        #expect(model.specs.cores == 2 && model.specs.microphone == .off && !model.specs.haptics)
        #expect(model.microphoneShown == .off && !model.hapticsOn)

        model.createFromSpecs()
        #expect(await eventually { !driver.begun.isEmpty })
        #expect(model.guest?.cores == 2 && model.guest?.microphone == .off && model.guest?.haptics == false)
        #expect(driver.begunGuests.first?.cores == 2)
        #expect(driver.begun.first?.kind == .firstStart)
        #expect(model.phase == .booting(.firstStart))
        #expect(model.specsDraft == nil && model.specsPrefill == nil)
    }

    /// Root and the network are rows of Home before a guest exists too: the
    /// new guest's first boot already has them.
    @Test func rootAndTheNetworkChosenBeforeAGuestExistsAreTheNewGuests() async {
        let (model, driver) = make(nil, plan: .firstStart)
        model.rootAvailable = true
        model.rootKind = .kernelSU
        model.setRoot(true)
        // Root asks first, and stays off until the person confirms.
        #expect(model.rootWarningShowing && !model.rootOn)
        model.confirmRoot()
        model.setNetworkMode(.transparentProxy)
        #expect(model.guest == nil)
        #expect(model.rootOn && model.networkMode == .transparentProxy)
        #expect(model.specs.root.on && model.specs.network == .transparentProxy)

        model.createFromSpecs()
        #expect(await eventually { !driver.begun.isEmpty })
        #expect(model.guest?.root.on == true && model.guest?.network == .transparentProxy)
        #expect(driver.begunGuests.first?.root.on == true)
        #expect(driver.begunGuests.first?.network == .transparentProxy)
    }

    @Test func choosingOnOnHomeWithoutAGuestAsksIOSThere() {
        let (model, _) = make(nil)
        let fake = FakeMicrophone(.notAsked)
        model.microphone = MicrophoneController(model: model, source: fake) { _ in }
        model.setMicrophone(.on)
        #expect(fake.asked == 1)
        #expect(model.specs.microphone == .on)
        fake.answer(.denied)
        #expect(model.specs.microphone == .ask)
    }

    @Test func eraseOnHomeShowsTheSpecsPageWithTheHostsDefaults() async {
        var guest = Guest.fresh(on: host)
        guest.cores = 3
        guest.microphone = .on
        let (model, driver) = make(guest)
        model.erase()
        #expect(await eventually { model.guest == nil && model.busy == nil })
        #expect(driver.erased == 1)
        #expect(model.specs == Guest.fresh(on: host))
    }

    // MARK: The launch

    @Test func theLaunchStartsAndroidWhereHomeHasNothingToSay() {
        for plan in [StartPlan.normal, .update(from: "r1", to: "r2")] {
            let (model, driver) = make(Guest.fresh(on: host), plan: plan)
            model.startAtLaunch()
            #expect(driver.begun.count == 1, "\(plan)")
            if case .booting = model.phase {} else { Issue.record("\(plan): \(model.phase)") }
        }
    }

    @Test func theLaunchShowsHomeForWhatHomeSaysFirst() {
        func staysHome(_ model: AppModel, _ driver: StubDriver, _ why: String) {
            model.startAtLaunch()
            #expect(model.phase == .home && driver.begun.isEmpty, "\(why)")
        }
        let unfinished = make(Guest.fresh(on: host), plan: .unfinishedUpdate(to: "r2", canRetry: true, canRestore: true))
        staysHome(unfinished.0, unfinished.1, "an update that did not finish")
        let blocked = make(Guest.fresh(on: host), plan: .blocked(.olderAndroid))
        staysHome(blocked.0, blocked.1, "a guest this Android cannot start")
        var short = host
        short.freeStorageBytes = Limits.firstStartReserveBytes - 1
        let low = make(Guest.fresh(on: host), host: short)
        staysHome(low.0, low.1, "less room than a first start needs")
        let alerted = make(Guest.fresh(on: host))
        alerted.0.alert = AppAlert(title: "Incomplete", message: "No system.")
        staysHome(alerted.0, alerted.1, "an alert of the launch")
        let rescue = make(Guest.fresh(on: host))
        rescue.0.rescuePrompt = true
        staysHome(rescue.0, rescue.1, "Android's rescue question")
        let ended = make(Guest.fresh(on: host))
        ended.0.notice = .sessionEnded(SessionEndNotice(title: "Android stopped", text: "It panicked."))
        staysHome(ended.0, ended.1, "an earlier run that ended badly")
        let none = make(nil)
        staysHome(none.0, none.1, "no guest: Home's choices for a new one")
        // iOS closing Andarium in the background is no reason to wait.
        let closed = make(Guest.fresh(on: host))
        closed.0.notice = .closedInBackground
        closed.0.startAtLaunch()
        #expect(closed.1.begun.count == 1)
    }

    @Test func onlyThePersonsOwnLaunchStartsAndroid() async {
        // A test's launch is no person's.
        #expect(!AppEntry.fromArguments().startsAtLaunch)
        let (model, driver) = make(Guest.fresh(on: host))
        await AppEntry(overrides: LaunchOverrides()).applyDeferred(to: model)
        #expect(driver.begun.isEmpty && model.phase == .home)
        await AppEntry(overrides: LaunchOverrides(), startsAtLaunch: true).applyDeferred(to: model)
        #expect(driver.begun.count == 1)
    }

    // MARK: Factory Reset

    @Test func factoryResetPowersOffErasesAndShowsTheSpecsPageWithTheChoices() async {
        var guest = Guest.fresh(on: host)
        guest.cores = 3
        guest.microphone = .on
        guest.camera = .off
        guest.haptics = false
        let (model, driver) = running(guest)
        #expect(model.phase == .running(.normal))
        model.sessionSettingsOpen = true
        model.factoryResetFromSettings()
        #expect(!model.sessionSettingsOpen)
        #expect(await eventually { model.guest == nil && model.busy == nil })
        #expect(driver.powerOffs == 1 && driver.erased == 1)
        #expect(model.phase == .home && model.alert == nil)
        let specs = model.specs
        #expect(specs.cores == 3 && specs.microphone == .on && specs.camera == .off && !specs.haptics)
        #expect(specs.usedBytes == 0)
        // Its Start sets a guest up with them and starts it.
        model.createFromSpecs()
        #expect(await eventually { driver.begun.count == 2 })
        #expect(driver.begunGuests.last?.cores == 3 && driver.begunGuests.last?.microphone == .on)
        #expect(model.specsPrefill == nil)
    }

    @Test func aPowerOffThatFailsLeavesAndroidRunningAndErasesNothing() async {
        let (model, driver) = running(Guest.fresh(on: host))
        driver.powerOffFails = true
        model.factoryResetFromSettings()
        #expect(await eventually { model.alert != nil })
        #expect(model.phase == .running(.normal) && model.guest != nil)
        #expect(driver.erased == 0 && model.busy == nil && model.specsPrefill == nil)
    }

    @Test func anEraseThatFailsKeepsTheGuestAndSaysSo() async {
        let (model, driver) = running(Guest.fresh(on: host))
        driver.eraseFails = true
        model.factoryResetFromSettings()
        #expect(await eventually { model.alert != nil && model.busy == nil })
        #expect(model.phase == .home && model.guest != nil && model.specsPrefill == nil)
    }

    @Test func factoryResetIsASessionsAlone() {
        let (model, driver) = make(Guest.fresh(on: host))
        model.factoryResetFromSettings()
        #expect(driver.powerOffs == 0 && model.guest != nil && model.busy == nil)
    }

    // MARK: Android's own factory reset

    /// Android's Erase all data ends the run with the runtime's own result:
    /// the guest is released, and Andarium erases the virtual machine and
    /// shows Home with the choices it had.
    @Test func androidsEraseAllDataErasesTheVirtualMachineAndShowsItsChoicesOnHome() async {
        let end = LiveRuntime.runEnd(
            result: Int32(KERNARIUM_RUNTIME_RESULT_FACTORY_RESET), memoryMiB: 2560, stoppedByUser: false)
        #expect(end.factoryReset && end.released && !end.poweredOff && !end.rescuePrompt && end.phase == .home)
        #expect(!LiveRuntime.runEnd(result: 0, memoryMiB: 2560, stoppedByUser: false).factoryReset)
        #expect(!LiveRuntime.runEnd(
            result: Int32(KERNARIUM_RUNTIME_RESULT_RESCUE_PROMPT), memoryMiB: 2560, stoppedByUser: false).factoryReset)

        var guest = Guest.fresh(on: host)
        guest.cores = 3
        guest.microphone = .on
        guest.camera = .off
        let (model, driver) = running(guest)
        model.restart()
        model.runEnded(end, uptimeSeconds: 40)
        #expect(model.phase == .home && !model.rescuePrompt)
        #expect(await eventually { model.guest == nil && model.busy == nil })
        #expect(driver.erased == 1 && driver.powerOffs == 0 && driver.rescueAnswers.isEmpty)
        #expect(model.alert == nil)
        let specs = model.specs
        #expect(specs.cores == 3 && specs.microphone == .on && specs.camera == .off && specs.usedBytes == 0)
        // Nothing starts until Home's Start.
        #expect(driver.begun.count == 1)
    }

    @Test func anEraseAfterAndroidsResetThatFailsKeepsTheGuestAndSaysSo() async {
        let (model, driver) = running(Guest.fresh(on: host))
        driver.eraseFails = true
        model.runEnded(RunEnd(result: Int32(KERNARIUM_RUNTIME_RESULT_FACTORY_RESET), factoryReset: true), uptimeSeconds: 5)
        #expect(await eventually { model.alert != nil && model.busy == nil })
        #expect(model.phase == .home && model.guest != nil && model.specsPrefill == nil)
    }

    @Test func thePreviewPlaysAndroidsResetAtOnce() {
        var guest = Guest.fresh(on: host)
        guest.cores = 2
        let model = AppModel(guest: guest, host: host, system: system, capabilities: .preview, createRequirementBytes: 1)
        model.phase = .running(.normal)
        model.runEnded(RunEnd(result: -103, factoryReset: true), uptimeSeconds: 1)
        #expect(model.guest == nil && model.phase == .home)
        #expect(model.specs.cores == 2)
    }

    @Test func thePreviewPlaysTheFactoryResetAtOnce() {
        var guest = Guest.fresh(on: host)
        guest.cores = 2
        let model = AppModel(guest: guest, host: host, system: system, capabilities: .preview, createRequirementBytes: 1)
        model.phase = .running(.normal)
        model.factoryResetFromSettings()
        #expect(model.guest == nil && model.phase == .home)
        #expect(model.specs.cores == 2)
    }
}
