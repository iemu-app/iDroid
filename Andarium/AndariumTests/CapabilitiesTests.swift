// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Andarium

/// iOS's microphone permission as a test plays it: the access the system
/// reports, and the question it asks the person, answered when the test says.
@MainActor
final class FakeMicrophone: MicrophoneAccessSource {
    var state: MicrophoneState
    private(set) var asked = 0
    private var pending: [@MainActor @Sendable (MicrophoneState) -> Void] = []

    init(_ state: MicrophoneState = .notAsked) { self.state = state }

    func request(_ answered: @escaping @MainActor @Sendable (MicrophoneState) -> Void) {
        asked += 1
        pending.append(answered)
    }

    /// The person answers the question iOS is showing.
    func answer(_ state: MicrophoneState) {
        self.state = state
        pending.removeFirst()(state)
    }
}

/// What the guest was told about its microphone, in order.
@MainActor
final class GuestMicrophone {
    private(set) var told: [Bool] = []
    func tell(_ on: Bool) { told.append(on) }
}

/// Microphone asks iOS when On is chosen, or under Ask when Android first
/// uses it; a refusal makes On Ask, and the guest hears the microphone only
/// while the choice is not Off and iOS allows it.
@MainActor
struct CapabilitiesFlowTests {
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private struct Setup {
        let model: AppModel
        let driver: StubDriver
        let system: FakeMicrophone
        let guest: GuestMicrophone
    }

    /// A model with the device's wiring: a driver that keeps the guest, and
    /// the microphone controller on a fake permission in `access`. The
    /// guest's choice is `chosen`, Off unless a test says otherwise.
    private func setup(
        _ access: MicrophoneState = .notAsked, controller: Bool = true, chosen: PermissionChoice = .off
    ) -> Setup {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18",
            architecture: "arm64, 4 KiB pages", appVersion: "1"
        )
        var stored = Guest.fresh(on: host)
        stored.microphone = chosen
        let model = AppModel(
            guest: stored, host: host, system: system, capabilities: .device,
            createRequirementBytes: 1
        )
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        // A test never opens the system's Settings.
        model.openSettings = {}
        let fake = FakeMicrophone(access)
        let guest = GuestMicrophone()
        if controller {
            model.microphone = MicrophoneController(model: model, source: fake) { guest.tell($0) }
        }
        return Setup(model: model, driver: driver, system: fake, guest: guest)
    }

    // MARK: Not asked yet -> allowed or refused

    @Test func aNewGuestAsksAndNothingIsAskedBeforeAndroidUsesIt() {
        let s = setup(chosen: Guest.fresh(on: host).microphone)
        #expect(s.model.guest?.microphone == .ask)
        #expect(s.model.microphoneShown == .ask)
        #expect(!s.model.microphoneOpen)
        #expect(s.system.asked == 0)
    }

    @Test func choosingOnAsksIOSAtOnceAndTheGuestWaitsForTheAnswer() {
        let s = setup()
        #expect(s.model.microphoneState == .notAsked)
        s.model.setMicrophone(.on)
        #expect(s.system.asked == 1)
        #expect(s.model.guest?.microphone == .on)
        #expect(s.model.microphoneShown == .on)
        // The guest hears nothing until the person has answered.
        #expect(s.guest.told == [false])
        s.system.answer(.granted)
        #expect(s.model.microphoneState == .granted)
        #expect(s.model.microphoneShown == .on)
        #expect(s.model.permissionPrompt == nil)
        #expect(s.guest.told == [false, true])
        #expect(s.driver.savedGuest?.microphone == .on)
    }

    @Test func aRefusalMakesOnAskAndTheGuestStaysDeaf() {
        let s = setup()
        s.model.setMicrophone(.on)
        s.system.answer(.denied)
        #expect(s.model.microphoneState == .denied)
        #expect(s.model.guest?.microphone == .ask)
        #expect(s.model.microphoneShown == .ask)
        #expect(s.driver.savedGuest?.microphone == .ask)
        #expect(s.guest.told == [false, false])
    }

    @Test func iOSIsAskedOnlyOnce() {
        let s = setup()
        s.model.setMicrophone(.on)
        s.system.answer(.granted)
        s.model.setMicrophone(.off)
        s.model.setMicrophone(.on)
        #expect(s.system.asked == 1)
        #expect(s.guest.told == [false, true, false, true])
    }

    // MARK: Ask

    /// The runtime's report of the guest's recording, as `LiveRuntime` hands
    /// it to the model.
    private func recording(_ state: Int32, in s: Setup) {
        s.model.microphoneCaptureChanged(LiveRuntime.microphoneCapture(runtimeState: state))
    }

    /// Ask asks iOS the first time Android records (the runtime reports the
    /// recording, silenced while the guest has no microphone), and the guest
    /// hears it from iOS's yes on, in the same recording.
    @Test func askAsksIOSWhenAndroidFirstRecordsAndTheRecordingHearsFromTheYes() {
        let s = setup(chosen: .ask)
        s.model.microphone?.guestStarting()
        #expect(s.guest.told == [false])
        recording(Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_SILENCED), in: s)
        #expect(s.system.asked == 1)
        #expect(s.guest.told == [false, false])
        s.system.answer(.granted)
        #expect(s.guest.told == [false, false, true])
        #expect(s.model.guest?.microphone == .ask && s.model.microphoneOpen)
        // The recording picks the microphone up; nothing more is asked.
        recording(Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_RECORDING), in: s)
        #expect(s.system.asked == 1)
        // Asked once: a later recording asks nothing.
        recording(Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_IDLE), in: s)
        recording(Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_RECORDING), in: s)
        #expect(s.system.asked == 1)
    }

    /// A recording asks only as it begins: the states a recording goes
    /// through ask nothing more, and a state this application does not know
    /// is a recording that gets silence.
    @Test func onlyARecordingThatBeginsIsAUse() {
        #expect(LiveRuntime.microphoneCapture(runtimeState: Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_IDLE)) == .idle)
        #expect(LiveRuntime.microphoneCapture(runtimeState: 9) == .silenced)
        let s = setup(chosen: .ask)
        recording(Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_SILENCED), in: s)
        recording(Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_SILENCED), in: s)
        #expect(s.system.asked == 1, "the question is up once")
        let off = setup(chosen: .off)
        recording(Int32(KERNARIUM_RUNTIME_MICROPHONE_STATE_SILENCED), in: off)
        #expect(off.system.asked == 0)
    }

    @Test func askThatIOSRefusesGivesNothingAndStaysAsk() {
        let s = setup(chosen: .ask)
        s.model.guestUses(.microphone)
        s.system.answer(.denied)
        #expect(s.model.guest?.microphone == .ask)
        #expect(!s.model.microphoneOpen)
        #expect(s.guest.told.allSatisfy { !$0 })
        #expect(s.model.permissionPrompt == nil)
        s.model.guestUses(.microphone)
        #expect(s.system.asked == 1)
    }

    /// Where iOS has answered already, Ask is On for the guest; Off and On ask
    /// nothing when Android uses the microphone.
    @Test func askWhereIOSHasAllowedItIsOnAndUseAsksNothingUnderTheOthers() {
        let allowed = setup(.granted, chosen: .ask)
        allowed.model.microphone?.guestStarting()
        #expect(allowed.guest.told == [true])
        allowed.model.guestUses(.microphone)
        #expect(allowed.system.asked == 0)
        for choice in [PermissionChoice.off, .on] {
            let s = setup(chosen: choice)
            s.model.guestUses(.microphone)
            #expect(s.system.asked == 0, "\(choice)")
        }
        let away = setup(chosen: .ask)
        away.model.applicationActive = false
        away.model.guestUses(.microphone)
        #expect(away.system.asked == 0)
    }

    // MARK: Refused -> Settings

    @Test func afterARefusalChoosingOnExplainsAndOffersSettings() {
        let s = setup(.denied)
        var opened = 0
        s.model.openSettings = { opened += 1 }
        s.model.setMicrophone(.on)
        // Nothing is asked and nothing is turned on: the person is told.
        #expect(s.model.permissionPrompt == .microphone)
        #expect(s.model.guest?.microphone == .off)
        #expect(s.system.asked == 0)
        #expect(s.guest.told.isEmpty)
        #expect(opened == 0)
        s.model.openMicrophoneSettings()
        #expect(opened == 1)
        #expect(s.model.microphoneAwaitsSettings)
    }

    @Test func allowingItInSettingsMakesTheRowTheyTappedOnWhenAndariumIsActive() {
        let s = setup(.denied)
        s.model.setMicrophone(.on)
        s.model.openMicrophoneSettings()
        // Nothing changes while the person is in Settings...
        #expect(s.model.microphoneShown == .off)
        // ...and back in Andarium with access, the row is on and the guest hears.
        s.system.state = .granted
        s.model.microphone?.refresh()
        #expect(s.model.microphoneState == .granted)
        #expect(s.model.microphoneShown == .on)
        #expect(s.guest.told.last == true)
        #expect(!s.model.microphoneAwaitsSettings)
    }

    @Test func comingBackWithoutAccessLeavesItAsItWasAndForgetsTheRequest() {
        let s = setup(.denied)
        s.model.setMicrophone(.on)
        s.model.openMicrophoneSettings()
        s.model.microphone?.refresh()
        #expect(s.model.microphoneShown == .off)
        #expect(!s.model.microphoneAwaitsSettings)
        // Allowing it later, unprompted, does not change the choice.
        s.system.state = .granted
        s.model.microphone?.refresh()
        #expect(s.model.microphoneShown == .off)
        #expect(s.guest.told.allSatisfy { !$0 })
    }

    // MARK: Allowed -> taken away

    @Test func accessTakenAwayWhileInTheBackgroundMakesOnAskOnActivation() {
        let s = setup(.granted)
        s.model.setMicrophone(.on)
        #expect(s.model.microphoneShown == .on)
        #expect(s.guest.told == [true])
        // Settings > Andarium > Microphone is switched off; Andarium becomes active.
        s.system.state = .denied
        s.model.microphone?.refresh()
        #expect(s.model.microphoneState == .denied)
        #expect(s.model.microphoneShown == .ask)
        #expect(s.model.guest?.microphone == .ask)
        #expect(s.driver.savedGuest?.microphone == .ask)
        #expect(s.guest.told == [true, false])
    }

    /// The choice is Ask then, and Ask with access is On for the guest: access
    /// given back hears again, with the choice left as Ask.
    @Test func accessGivenBackLaterLeavesTheChoiceAskAndTheGuestHears() {
        let s = setup(.granted)
        s.model.setMicrophone(.on)
        s.system.state = .denied
        s.model.microphone?.refresh()
        s.system.state = .granted
        s.model.microphone?.refresh()
        #expect(s.model.microphoneState == .granted)
        #expect(s.model.microphoneShown == .ask)
        #expect(s.guest.told.last == true)
    }

    // MARK: The guest's input

    @Test func theGuestGetsNoInputWhileIOSRefuses() {
        let s = setup(.denied, chosen: .ask)
        s.model.setMicrophone(.on)
        s.model.microphone?.guestStarting()
        #expect(s.guest.told == [false])
    }

    @Test func aStartingGuestFollowsTheChoice() {
        let s = setup(.granted)
        s.model.microphone?.guestStarting()
        #expect(s.guest.told == [false])
        s.model.setMicrophone(.on)
        s.model.microphone?.guestStarting()
        #expect(s.guest.told == [false, true, true])
    }

    @Test func choosingOffTellsTheGuest() {
        let s = setup(.granted)
        s.model.setMicrophone(.on)
        s.model.setMicrophone(.off)
        #expect(s.model.microphoneShown == .off)
        #expect(s.guest.told == [true, false])
        #expect(s.driver.savedGuest?.microphone == .off)
    }

    @Test func theControllerReadsTheAccessWhenItStarts() {
        #expect(setup(.denied).model.microphoneState == .denied)
        #expect(setup(.granted).model.microphoneState == .granted)
        #expect(setup(.notAsked).model.microphoneState == .notAsked)
    }

    // MARK: The order of the rows

    /// Location sits above Microphone, Camera follows Microphone, Bluetooth
    /// follows Camera, Clipboard follows Bluetooth and Haptics comes last; the
    /// section draws its rows in this order, which VoiceOver reads.
    @Test func capabilitiesAreListedLocationMicrophoneCameraBluetoothClipboardHaptics() {
        #expect(CapabilitiesSection.Row.allCases == [.location, .microphone, .camera, .bluetooth, .clipboard, .haptics])
        #expect(
            CapabilitiesSection.rows(hapticsAvailable: true, bluetoothOffered: true)
                == [.location, .microphone, .camera, .bluetooth, .haptics])
        #expect(
            CapabilitiesSection.rows(hapticsAvailable: true, bluetoothOffered: true, clipboardOffered: true)
                == [.location, .microphone, .camera, .bluetooth, .clipboard, .haptics])
    }

    /// An iPad, a Mac and the Simulator have no Taptic Engine: nothing to
    /// switch, so no row (and no disabled one).
    @Test func hapticsHasNoRowWithoutADeviceThatHasThem() {
        #expect(CapabilitiesSection.rows(hapticsAvailable: false, bluetoothOffered: false) == [.location, .microphone, .camera])
        #expect(
            CapabilitiesSection.rows(hapticsAvailable: false, bluetoothOffered: true)
                == [.location, .microphone, .camera, .bluetooth])
        #expect(!setup().model.hapticsAvailable)
    }

    // MARK: The preview

    @Test func thePreviewWithoutAControllerTakesAccessAsGiven() {
        let s = setup(controller: false)
        s.model.setMicrophone(.on)
        #expect(s.model.microphoneState == .granted)
        #expect(s.model.microphoneShown == .on)
    }

    @Test func hapticsAreOnByDefaultAndAskForNothing() {
        let s = setup()
        s.model.hapticsAvailable = true
        #expect(s.model.guest?.haptics == true)
        #expect(s.model.hapticsOn)
        #expect(s.model.permissionPrompt == nil)
        #expect(s.system.asked == 0)
        s.model.setHaptics(false)
        #expect(s.model.guest?.haptics == false)
        #expect(!s.model.hapticsOn)
        // Kept as chosen, and the driver is told at once.
        #expect(s.driver.savedGuest?.haptics == false)
        #expect(!s.driver.haptics)
        s.model.setHaptics(true)
        #expect(s.model.hapticsOn)
        #expect(s.driver.savedGuest?.haptics == true)
        #expect(s.driver.haptics)
        #expect(s.system.asked == 0)
        // The other choices were never touched.
        #expect(s.model.guest?.location == .ask && s.model.guest?.microphone == .off)
    }

    /// A harness launch that silences haptics runs as if the switch were off:
    /// the device plays nothing, and the person's choice, as shown and as
    /// stored, is not touched, whether the switch is turned meanwhile or not.
    @Test func aLaunchThatSilencesHapticsPlaysNoneAndKeepsTheChoice() {
        let s = setup()
        s.model.hapticsAvailable = true
        #expect(s.model.hapticsPlays)
        s.model.hapticsSilencedByLaunch = true
        #expect(!s.model.hapticsPlays)
        #expect(s.model.hapticsOn)
        #expect(s.model.guest?.haptics == true)
        // Turning the switch on changes nothing for this launch ...
        s.model.setHaptics(true)
        #expect(!s.model.hapticsPlays)
        #expect(s.driver.savedGuest?.haptics == true)
        // ... and off is kept as the person chose it.
        s.model.setHaptics(false)
        #expect(!s.model.hapticsOn && !s.model.hapticsPlays)
        #expect(s.driver.savedGuest?.haptics == false)
        // The guest still has its vibrator: the boot request is the device's.
        #expect(LiveRuntime.hostFeatures(hapticsAvailable: true) == UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_HAPTICS))
        s.model.hapticsSilencedByLaunch = false
        s.model.setHaptics(true)
        #expect(s.model.hapticsPlays)
    }

    /// The application's own touch feedback (the side keys' click, the rulers'
    /// tick) is not the guest's vibrator's, so the Haptics switch does not
    /// govern it; a launch that silences haptics does, because the taps and
    /// drags of an automated run reach it.
    @Test func aLaunchThatSilencesHapticsSilencesTheInterfaceFeedbackToo() {
        let s = setup()
        #expect(s.model.interfaceFeedbackPlays)
        #expect(InterfaceFeedback.playing(.selection, in: s.model) == .selection)
        s.model.setHaptics(false)
        #expect(!s.model.hapticsOn)
        #expect(s.model.interfaceFeedbackPlays)
        #expect(InterfaceFeedback.playing(.impact(weight: .light), in: s.model) == .impact(weight: .light))
        s.model.hapticsSilencedByLaunch = true
        #expect(!s.model.interfaceFeedbackPlays)
        #expect(InterfaceFeedback.playing(.selection, in: s.model) == nil)
        #expect(InterfaceFeedback.playing(.impact(weight: .light), in: s.model) == nil)
        // The person's choice is still the person's.
        s.model.setHaptics(true)
        #expect(s.model.hapticsOn && s.driver.savedGuest?.haptics == true)
        // A view with no model (a preview) plays as it always did.
        #expect(InterfaceFeedback.playing(.selection, in: nil) == .selection)
    }

    @Test func aGuestStoredBeforeTheSwitchReadsAsOn() throws {
        let old = Data(#"{"cores":2,"memoryMiB":1024,"capacityGiB":8,"microphone":false,"includeInBackups":false}"#.utf8)
        let guest = try JSONDecoder().decode(Guest.self, from: old)
        let model = AppModel(
            guest: guest, host: host,
            system: SystemInfo(version: "17", release: "r2", kernel: "Linux 6.18", architecture: "arm64, 4 KiB pages", appVersion: "1"),
            capabilities: .device, createRequirementBytes: 1)
        #expect(model.hapticsOn)
    }

    @Test func theHapticsSwitchNeedsNoDeviceToBeKept() {
        // The model keeps the choice whatever the device has; the row is what is absent there.
        let s = setup()
        #expect(!s.model.hapticsAvailable)
        s.model.setHaptics(false)
        #expect(s.model.guest?.haptics == false)
        #expect(s.driver.savedGuest?.haptics == false)
    }

    @Test func hapticsSymbolExistsOnTheOSFloor() {
        #expect(UIImage(systemName: HapticsRow.symbol) != nil)
    }
}
