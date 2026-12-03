// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import CoreLocation
import Foundation
import Testing
@testable import Andarium

/// iOS's location permission as a test plays it: the access the system
/// reports, and the question it asks the person, answered when the test says.
@MainActor
final class FakeLocationAccess: LocationAccessSource {
    var state: LocationAuthorization
    var changed: (@MainActor () -> Void)?
    private(set) var asked = 0

    init(_ state: LocationAuthorization = .notDetermined) { self.state = state }

    func request() { asked += 1 }

    /// The person answers the question iOS is showing, or changes the access
    /// in Settings while Andarium is open.
    func answer(_ state: LocationAuthorization) {
        self.state = state
        changed?()
    }
}

/// The position source and the guest's receiver as a test plays them: the
/// stream of the reading it was last started for is where a test delivers.
@MainActor
final class RecordingReceiver: LocationUpdates, LocationSink {
    private(set) var reading = false
    private(set) var stream: LocationStream?
    private(set) var reports: [LocationFix] = []
    private(set) var clears = 0
    func start(_ stream: LocationStream) {
        self.stream = stream
        reading = true
    }
    func stop() { reading = false }
    func discard() { reading = false }
    func report(_ fix: LocationFix) { reports.append(fix) }
    func clear() { clears += 1 }
    /// A position its manager delivers.
    func deliver(_ fix: LocationFix) { stream?.deliver(fix) }
}

/// Location asks iOS when On is chosen, or under Ask when the guest's receiver
/// first powers on; a refusal makes On Ask, and the guest has a position only
/// while the choice is not Off and iOS allows it, tagged as iOS gives it. A
/// change applies at once in a run. Nothing here reads a real location.
@MainActor
struct LocationFlowTests {
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    private struct Setup {
        let model: AppModel
        let driver: StubDriver
        let system: FakeLocationAccess
        let receiver: RecordingReceiver
        let session: LocationSession
        var applied: Int { appliedCount.value }
        let appliedCount: Counter

        /// The guest's receiver powers on or off, as `LiveRuntime` hears it:
        /// the session follows, and powering on is Android's use of the
        /// location.
        func receiverPower(_ powered: Bool) {
            session.receiverPower(powered)
            if powered { model.guestUses(.location) }
        }
    }

    @MainActor final class Counter { var value = 0 }

    /// A model with the device's wiring: a driver that keeps the guest, the
    /// location controller on a fake permission in `access`, and a session
    /// set the way `LiveRuntime.updateLocation` sets it, for a normal run in
    /// front (`running`). The guest's choice is `chosen`, Off unless a test
    /// says otherwise.
    private func setup(
        _ access: LocationAuthorization = .notDetermined, controller: Bool = true, running: Bool = true,
        chosen: PermissionChoice = .off
    ) -> Setup {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18",
            architecture: "arm64, 4 KiB pages", appVersion: "1"
        )
        var guest = Guest.fresh(on: host)
        guest.location = chosen
        let model = AppModel(guest: guest, host: host, system: system, capabilities: .device, createRequirementBytes: 1)
        let driver = StubDriver(plan: .normal)
        model.driver = driver
        // A test never opens the system's Settings.
        model.openSettings = {}
        let fake = FakeLocationAccess(access)
        let receiver = RecordingReceiver()
        let session = LocationSession(updates: receiver, sink: receiver)
        let counter = Counter()
        if controller {
            model.location = LocationController(model: model, source: fake) { [weak model] in
                counter.value += 1
                guard let model else { return }
                session.update(
                    enabled: model.locationOpen, authorization: model.locationAuthorization,
                    foreground: true, running: running)
            }
        }
        return Setup(
            model: model, driver: driver, system: fake, receiver: receiver, session: session, appliedCount: counter)
    }

    /// A position measured now, as the system clock says: the session trusts
    /// only what was measured after the reading began.
    private func fix(approximate: Bool = false) -> LocationFix {
        LocationFix(
            utcNanoseconds: Int64(clock_gettime_nsec_np(CLOCK_REALTIME)), latitude: 37.3349, longitude: -122.009,
            approximate: approximate, horizontalAccuracy: approximate ? 5000 : 8)
    }

    // MARK: Not asked yet -> allowed or refused

    @Test func aNewGuestAsksAndNothingIsAskedBeforeAndroidUsesIt() {
        let s = setup(chosen: Guest.fresh(on: host).location)
        #expect(s.model.guest?.location == .ask)
        #expect(s.model.locationShown == .ask)
        #expect(!s.model.locationOpen)
        #expect(s.system.asked == 0)
    }

    @Test func choosingOnAsksIOSAtOnceAndNothingIsSharedUntilTheAnswer() {
        let s = setup()
        s.model.setLocation(.on)
        #expect(s.system.asked == 1)
        #expect(s.model.guest?.location == .on)
        #expect(s.model.locationShown == .on)
        s.session.receiverPower(true)
        #expect(!s.session.isLocating)

        s.system.answer(.precise)
        #expect(s.model.locationAuthorization == .precise)
        #expect(s.model.locationShown == .on)
        #expect(s.session.isLocating)
        #expect(s.driver.savedGuest?.location == .on)
        // Nothing asked again.
        #expect(s.system.asked == 1)
    }

    @Test func aRefusalMakesOnAskAndTheGuestGetsNothing() {
        let s = setup()
        s.model.setLocation(.on)
        s.receiverPower(true)
        s.system.answer(.denied)
        #expect(s.model.locationAuthorization == .denied)
        #expect(s.model.guest?.location == .ask)
        #expect(s.model.locationShown == .ask)
        #expect(s.driver.savedGuest?.location == .ask)
        #expect(!s.session.isLocating)
        #expect(s.receiver.reports.isEmpty)
        // Android using it again asks nothing: iOS has answered.
        s.receiverPower(false)
        s.receiverPower(true)
        #expect(s.system.asked == 1)
    }

    // MARK: Ask

    /// Ask asks iOS the first time the guest's receiver powers on, and the
    /// guest has positions from iOS's yes on, in the same run.
    @Test func askAsksIOSWhenTheReceiverFirstPowersOnAndTheGuestHasPositionsFromTheYes() {
        let s = setup(chosen: .ask)
        // The run starts, as `LiveRuntime.updateLocation` starts the session.
        s.model.location?.refresh()
        #expect(s.system.asked == 0)
        s.receiverPower(true)
        #expect(s.system.asked == 1)
        #expect(!s.session.isLocating)
        s.system.answer(.precise)
        #expect(s.model.locationOpen && s.session.isLocating)
        s.receiver.deliver(fix())
        #expect(s.receiver.reports.count == 1)
        // The choice stays Ask, and iOS is not asked again.
        #expect(s.model.guest?.location == .ask)
        s.receiverPower(false)
        s.receiverPower(true)
        #expect(s.system.asked == 1 && s.session.isLocating)
    }

    @Test func askThatIOSRefusesGivesNothingAndStaysAsk() {
        let s = setup(chosen: .ask)
        s.receiverPower(true)
        s.system.answer(.denied)
        #expect(s.model.guest?.location == .ask)
        #expect(!s.model.locationOpen && !s.session.isLocating)
        #expect(s.model.permissionPrompt == nil)
        s.receiverPower(true)
        #expect(s.system.asked == 1)
    }

    /// Where iOS has answered already, Ask asks nothing: allowed, the guest
    /// has positions as under On; refused, it has none.
    @Test(arguments: [LocationAuthorization.precise, .approximate, .denied, .restricted, .servicesOff])
    func askWhereIOSHasAnsweredAsksNothing(_ access: LocationAuthorization) {
        let s = setup(access, chosen: .ask)
        s.model.location?.refresh()
        s.receiverPower(true)
        #expect(s.system.asked == 0)
        #expect(s.model.locationOpen == access.allowsLocating)
        #expect(s.session.isLocating == access.allowsLocating)
    }

    @Test func offAsksNothingAndGivesNothing() {
        let s = setup(.precise, chosen: .off)
        s.model.location?.refresh()
        s.receiverPower(true)
        #expect(s.system.asked == 0 && !s.model.locationOpen && !s.session.isLocating)
    }

    @Test func androidsUseOutOfTheForegroundAsksNothing() {
        let s = setup(chosen: .ask)
        s.model.applicationActive = false
        s.receiverPower(true)
        #expect(s.system.asked == 0)
    }

    // MARK: Refused: nothing to ask

    @Test(arguments: [LocationAuthorization.denied, .restricted, .servicesOff])
    func choosingOnWhereIOSRefusesExplainsAndAsksNothing(_ access: LocationAuthorization) {
        let s = setup(access)
        s.model.setLocation(.on)
        #expect(s.model.permissionPrompt == .location)
        #expect(s.model.guest?.location == .off)
        #expect(s.model.locationShown == .off)
        #expect(s.system.asked == 0)
        #expect(LocationWords.alert(for: access) != nil)
    }

    @Test func settingsHasTheWayOutOfARefusalButNotOutOfARestriction() {
        #expect(LocationWords.alert(for: .denied)?.offersSettings == true)
        #expect(LocationWords.alert(for: .servicesOff)?.offersSettings == true)
        #expect(LocationWords.alert(for: .approximate)?.offersSettings == true)
        #expect(LocationWords.alert(for: .restricted)?.offersSettings == false)
        #expect(LocationWords.alert(for: .precise) == nil)
        #expect(LocationWords.alert(for: .notDetermined) == nil)
    }

    @Test func allowingItInSettingsMakesTheRowTheyTappedOn() {
        let s = setup(.denied)
        s.model.setLocation(.on)
        s.model.openLocationSettings()
        #expect(s.model.locationAwaitsSettings)
        #expect(s.model.locationShown != .on)
        // The person allows it in Settings and returns.
        s.system.state = .precise
        s.model.location?.refresh()
        #expect(s.model.locationAuthorization == .precise)
        #expect(s.model.locationShown == .on)
        #expect(s.model.guest?.location == .on)
        #expect(!s.model.locationAwaitsSettings)
        #expect(s.driver.savedGuest?.location == .on)
    }

    @Test func goingToSettingsAndComingBackWithoutAllowingLeavesItAsItWas() {
        let s = setup(.denied)
        s.model.setLocation(.on)
        s.model.openLocationSettings()
        s.model.location?.refresh()
        #expect(s.model.locationShown == .off)
        #expect(!s.model.locationAwaitsSettings || s.model.locationAuthorization == .denied)
        // A later allowance, with no tap, does not change the choice.
        s.model.locationAwaitsSettings = false
        s.system.state = .precise
        s.model.location?.refresh()
        #expect(s.model.locationShown == .off && !s.model.locationOpen)
    }

    // MARK: Access taken away or changed while it is on

    @Test func accessTakenAwayInSettingsMakesOnAskAndStopsTheGuestsPosition() {
        let s = setup(.precise, chosen: .on)
        s.model.location?.refresh()
        s.receiverPower(true)
        s.receiver.deliver(fix())
        #expect(s.receiver.reports.count == 1 && s.session.isLocating)
        let clears = s.receiver.clears

        s.system.answer(.denied)
        #expect(s.model.locationShown == .ask)
        #expect(s.model.guest?.location == .ask)
        #expect(s.driver.savedGuest?.location == .ask)
        #expect(!s.session.isLocating)
        #expect(s.receiver.clears > clears)
    }

    @Test func locationServicesTurnedOffStopsIt() {
        let s = setup(.precise, chosen: .on)
        s.model.location?.refresh()
        s.receiverPower(true)
        s.system.answer(.servicesOff)
        #expect(s.model.locationShown != .on)
        #expect(!s.session.isLocating)
        #expect(LocationWords.detail(for: .servicesOff, shownOn: false) == LocationWords.servicesOff)
    }

    @Test func approximateAccessStaysOnAndTagsWhatTheGuestGets() {
        let s = setup(.approximate, chosen: .on)
        s.model.location?.refresh()
        #expect(s.model.locationShown == .on)
        s.receiverPower(true)
        #expect(s.session.isLocating)
        // A precise position under reduced access is dropped, however it is
        // tagged: iOS gives no approximate position that fine.
        s.receiver.deliver(fix(approximate: false))
        #expect(s.receiver.reports.isEmpty)
        let area = fix(approximate: true)
        s.receiver.deliver(area)
        #expect(s.receiver.reports == [area])
        #expect(LocationWords.detail(for: .approximate, shownOn: true) == LocationWords.approximate)
        #expect(LocationWords.detail(for: .approximate, shownOn: false) == nil)
    }

    @Test func aChangeOfAccuracyInSettingsClearsTheHeldPositionAndKeepsTheChoice() {
        let s = setup(.precise, chosen: .on)
        s.model.location?.refresh()
        s.receiverPower(true)
        s.receiver.deliver(fix())
        let before = s.receiver.stream
        let clears = s.receiver.clears
        s.system.answer(.approximate)
        #expect(s.model.locationShown == .on)
        #expect(s.receiver.clears == clears + 1)
        // A position still on its way from before the change belongs to the
        // old reading, whatever it is tagged now.
        before?.deliver(fix(approximate: true))
        #expect(s.receiver.reports.count == 1)
        #expect(s.receiver.stream !== before)
        s.receiver.deliver(fix(approximate: true))
        #expect(s.receiver.reports.count == 2)
        #expect(s.receiver.reports.last?.approximate == true)
    }

    /// On was stored while iOS allowed it once; iOS asks again, and no
    /// question is under way: the choice is Ask, which asks at Android's next
    /// use.
    @Test func accessThatWasOnlyForOnceHasEndedByTheNextLaunch() {
        let s = setup(.notDetermined, chosen: .on)
        s.model.location?.refresh()
        #expect(s.model.locationAuthorization == .notDetermined)
        #expect(s.model.guest?.location == .ask)
        #expect(s.model.locationShown == .ask)
        #expect(s.driver.savedGuest?.location == .ask)
        #expect(s.system.asked == 0)
        s.receiverPower(true)
        #expect(s.system.asked == 1)
    }

    @Test func aQuestionOnScreenIsNotMistakenForOnceAccessEnding() {
        let s = setup()
        s.model.setLocation(.on)
        s.model.location?.refresh()
        #expect(s.model.guest?.location == .on)
        #expect(s.model.locationShown == .on)
    }

    // MARK: Live

    @Test func aChangeAppliesAtOnceInARunAndTheGuestsPositionGoesWithIt() {
        let s = setup(.precise)
        s.model.location?.refresh()
        s.model.setLocation(.on)
        s.receiverPower(true)
        #expect(s.session.isLocating)
        s.receiver.deliver(fix())
        #expect(s.receiver.reading)

        let clears = s.receiver.clears
        s.model.setLocation(.off)
        #expect(!s.session.isLocating && !s.receiver.reading)
        #expect(s.receiver.clears > clears)
        #expect(s.driver.savedGuest?.location == .off)

        // Ask where iOS allows it is the same as On for the guest.
        s.model.setLocation(.ask)
        #expect(s.session.isLocating && s.receiver.reading)
        #expect(s.driver.savedGuest?.location == .ask)
        s.model.setLocation(.on)
        #expect(s.session.isLocating && s.receiver.reading)
    }

    @Test func noRunMeansNoReadingWhateverTheChoice() {
        let s = setup(.precise, running: false)
        s.model.location?.refresh()
        s.model.setLocation(.on)
        s.session.receiverPower(true)
        #expect(!s.session.isLocating)
    }

    @Test func aPreviewWithoutAControllerTakesTheAccessAsGiven() {
        let s = setup(controller: false)
        s.model.setLocation(.on)
        #expect(s.model.locationAuthorization == .precise)
        #expect(s.model.locationShown == .on)
        s.model.setLocation(.off)
        #expect(s.model.locationShown == .off)
    }

    @Test func theControllerReadsTheAccessWhenItIsMade() {
        #expect(setup(.denied).model.locationAuthorization == .denied)
        #expect(setup(.approximate).model.locationAuthorization == .approximate)
        #expect(setup(.notDetermined).model.locationAuthorization == .notDetermined)
    }

    @Test func choosingOffForgetsAPendingTripToSettings() {
        let s = setup(.denied)
        s.model.setLocation(.on)
        s.model.openLocationSettings()
        s.model.setLocation(.off)
        #expect(!s.model.locationAwaitsSettings)
    }
}

/// What the row says in each state, and what Core Location's answers make of
/// the access.
@MainActor
struct LocationAccessMappingTests {
    @Test func theRowSaysWhyItCannotBeUsed() {
        #expect(LocationWords.detail(for: .denied, shownOn: false) == "Not allowed in Settings")
        #expect(LocationWords.detail(for: .restricted, shownOn: false) != nil)
        #expect(LocationWords.detail(for: .servicesOff, shownOn: false) != nil)
        #expect(LocationWords.detail(for: .precise, shownOn: true) == nil)
        #expect(LocationWords.detail(for: .notDetermined, shownOn: true) == nil)
    }

    @Test(arguments: [
        (CLAuthorizationStatus.notDetermined, CLAccuracyAuthorization.fullAccuracy, true, LocationAuthorization.notDetermined),
        (.restricted, .fullAccuracy, true, .restricted),
        (.restricted, .fullAccuracy, false, .restricted),
        (.denied, .fullAccuracy, true, .denied),
        (.denied, .fullAccuracy, false, .servicesOff),
        (.authorizedWhenInUse, .fullAccuracy, true, .precise),
        (.authorizedWhenInUse, .reducedAccuracy, true, .approximate),
        (.authorizedAlways, .fullAccuracy, true, .precise),
        (.authorizedAlways, .reducedAccuracy, true, .approximate),
        (.authorizedWhenInUse, .fullAccuracy, false, .servicesOff),
        (.notDetermined, .fullAccuracy, false, .servicesOff),
    ])
    func coreLocationsAnswersMakeTheAccess(
        status: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization, services: Bool, expected: LocationAuthorization
    ) {
        #expect(LocationAuthorization(status: status, accuracy: accuracy, servicesEnabled: services) == expected)
    }

    @Test func aPositionFromCoreLocationBecomesAnUntaggedFix() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000.5)
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.3349, longitude: -122.009), altitude: 20,
            horizontalAccuracy: 6, verticalAccuracy: 4, course: 90, courseAccuracy: 12, speed: 1.5,
            speedAccuracy: 0.2, timestamp: when)
        let precise = try #require(HostLocation.fix(from: location))
        // The class is the session's to give: the reading's grant.
        #expect(!precise.approximate)
        #expect(precise.latitude == 37.3349 && precise.longitude == -122.009)
        #expect(precise.utcNanoseconds == 1_800_000_000_500_000_000)
        #expect(precise.altitude == 20 && precise.ellipsoidalAltitude != nil)
        #expect(precise.horizontalAccuracy == 6 && precise.verticalAccuracy == 4)
        #expect(precise.speed == 1.5 && precise.speedAccuracy == 0.2)
        #expect(precise.course == 90 && precise.courseAccuracy == 12)
    }

    @Test func anInvalidPositionIsDroppedAndInvalidFieldsAreLeftOut() throws {
        let invalid = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 1, longitude: 2), altitude: 0, horizontalAccuracy: -1,
            verticalAccuracy: -1, timestamp: Date())
        #expect(HostLocation.fix(from: invalid) == nil)
        // A region's centre: the area is the accuracy, and nothing else is known.
        let area = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 1, longitude: 2), altitude: 0, horizontalAccuracy: 5000,
            verticalAccuracy: -1, timestamp: Date())
        let fix = try #require(HostLocation.fix(from: area))
        #expect(fix.altitude == nil && fix.verticalAccuracy == nil)
        #expect(fix.speed == nil && fix.course == nil)
        #expect(fix.horizontalAccuracy == 5000)
    }

    @Test func anErrorOfTheManagerBecomesTheSessionsFailure() {
        #expect(HostLocation.failure(from: CLError(.denied)) == .denied)
        #expect(HostLocation.failure(from: CLError(.locationUnknown)) == .unavailable)
        #expect(HostLocation.failure(from: CLError(.network)) == .unavailable)
        // An error about something the session does not ask for is none.
        #expect(HostLocation.failure(from: CLError(.headingFailure)) == nil)
        #expect(HostLocation.failure(from: CLError(.regionMonitoringDenied)) == nil)
        struct Other: Error {}
        #expect(HostLocation.failure(from: Other()) == nil)
    }

    @Test func theRuntimesFixCarriesAFlagForEachValidField() {
        let full = LocationFix(
            utcNanoseconds: 42, latitude: -33.8568, longitude: 151.2153, approximate: false, altitude: 3,
            ellipsoidalAltitude: 4, horizontalAccuracy: 5, verticalAccuracy: 6, speed: 7, speedAccuracy: 8,
            course: 9, courseAccuracy: 10)
        let runtime = RuntimeLocationSink.runtimeFix(full)
        #expect(runtime.struct_size == UInt32(MemoryLayout<kernarium_runtime_location_fix>.size))
        #expect(runtime.utc_ns == 42 && runtime.latitude == -33.8568 && runtime.longitude == 151.2153)
        let every = [
            KERNARIUM_RUNTIME_LOCATION_HAS_ALTITUDE, KERNARIUM_RUNTIME_LOCATION_HAS_ELLIPSOIDAL_ALTITUDE,
            KERNARIUM_RUNTIME_LOCATION_HAS_HORIZONTAL_ACCURACY, KERNARIUM_RUNTIME_LOCATION_HAS_VERTICAL_ACCURACY,
            KERNARIUM_RUNTIME_LOCATION_HAS_SPEED, KERNARIUM_RUNTIME_LOCATION_HAS_SPEED_ACCURACY,
            KERNARIUM_RUNTIME_LOCATION_HAS_COURSE, KERNARIUM_RUNTIME_LOCATION_HAS_COURSE_ACCURACY,
        ].reduce(UInt32(0)) { $0 | UInt32($1) }
        #expect(runtime.flags == every)
        #expect(runtime.altitude == 3 && runtime.ellipsoidal_altitude == 4)
        #expect(runtime.horizontal_accuracy == 5 && runtime.vertical_accuracy == 6)
        #expect(runtime.speed == 7 && runtime.speed_accuracy == 8)
        #expect(runtime.course == 9 && runtime.course_accuracy == 10)

        // An approximate fix with nothing but a position and its area.
        let area = LocationFix(
            utcNanoseconds: 1, latitude: 1, longitude: 2, approximate: true, horizontalAccuracy: 5000)
        let bare = RuntimeLocationSink.runtimeFix(area)
        #expect(bare.flags == UInt32(KERNARIUM_RUNTIME_LOCATION_APPROXIMATE | KERNARIUM_RUNTIME_LOCATION_HAS_HORIZONTAL_ACCURACY))
        #expect(bare.altitude == 0 && bare.speed == 0 && bare.course == 0)
    }

    @Test func withNoGuestTheRuntimeRefusesAndNothingFails() {
        // The loader answers -ENODEV when no runtime is loaded, for a fix and
        // for a clear alike.
        let sink = RuntimeLocationSink()
        sink.report(LocationFix(utcNanoseconds: 1, latitude: 1, longitude: 2, approximate: false))
        sink.clear()
        #expect(kernarium_runtime_loader_report_location(nil) <= 0)
    }
}

/// A location manager as a test scripts it: it counts what it is asked to do
/// and delivers what the test says, through its delegate as Core Location
/// does.
final class ScriptedManager: CLLocationManager {
    nonisolated(unsafe) private(set) var starts = 0
    nonisolated(unsafe) private(set) var stops = 0
    /// What the system's cache holds, and the accuracy it says it gives.
    nonisolated(unsafe) var cached: CLLocation?
    nonisolated(unsafe) var accuracy = CLAccuracyAuthorization.fullAccuracy

    override func startUpdatingLocation() { starts += 1 }
    override func stopUpdatingLocation() { stops += 1 }
    override var location: CLLocation? { cached }
    override var accuracyAuthorization: CLAccuracyAuthorization { accuracy }

    /// Core Location delivering positions to the delegate it has.
    func deliver(_ locations: [CLLocation]) { delegate?.locationManager?(self, didUpdateLocations: locations) }
    func fail(_ error: Error) { delegate?.locationManager?(self, didFailWithError: error) }
}

/// The real `HostLocation` with scripted managers: one manager for each
/// reading of the session, and what an earlier one delivers goes nowhere.
@MainActor
struct HostLocationReadingTests {
    /// The managers the host made, in order.
    @MainActor private final class Made { var managers: [ScriptedManager] = [] }

    private struct Rig {
        let made = Made()
        let receiver = RecordingReceiver()
        let host: HostLocation
        let session: LocationSession
        var managers: [ScriptedManager] { made.managers }

        init() {
            let made = made
            host = HostLocation(makeManager: {
                let manager = ScriptedManager()
                made.managers.append(manager)
                return manager
            })
            session = LocationSession(updates: host, sink: receiver)
        }
    }

    private func location(accuracy: Double = 8, ago: Double = 0.2) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.3349, longitude: -122.009), altitude: 0,
            horizontalAccuracy: accuracy, verticalAccuracy: -1, timestamp: Date(timeIntervalSinceNow: -ago))
    }

    private func started(_ access: LocationAuthorization = .precise) -> Rig {
        let rig = Rig()
        rig.session.update(enabled: true, authorization: access, foreground: true, running: true)
        rig.session.receiverPower(true)
        return rig
    }

    @Test func eachReadingGetsAManagerOfItsOwnAndAChangeDiscardsTheLast() {
        let rig = started()
        #expect(rig.managers.count == 1 && rig.managers[0].starts == 1)
        // A pause is not a change: the same manager goes on.
        rig.session.update(enabled: true, authorization: .precise, foreground: false, running: true)
        rig.session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        #expect(rig.managers.count == 1 && rig.managers[0].starts == 2 && rig.managers[0].stops == 1)
        // A change drops the manager and its delegate, and the next reading makes another.
        rig.session.update(enabled: false, authorization: .precise, foreground: true, running: true)
        #expect(rig.managers[0].stops == 2 && rig.managers[0].delegate == nil)
        rig.session.update(enabled: true, authorization: .precise, foreground: true, running: true)
        #expect(rig.managers.count == 2 && rig.managers[1].starts == 1 && rig.managers[1].delegate != nil)
    }

    @Test func aPositionReachesTheReceiverOnlyThroughItsReadingsManager() {
        let rig = started()
        let manager = rig.managers[0]
        manager.deliver([location(accuracy: 20)])
        #expect(rig.receiver.reports.count == 1)
        #expect(rig.receiver.reports[0].approximate == false)
    }

    @Test func aCallbackOfAnEarlierReadingGoesNowhereWhateverTheNewGrantIs() {
        // R2: the same 6 m position, queued with the old manager, is not
        // forwarded as a reduced one after Precise Location was turned off.
        let rig = started(.precise)
        let old = rig.managers[0]
        let queuedDelegate = old.delegate
        let queued = location(accuracy: 1200)
        old.deliver([queued])
        #expect(rig.receiver.reports.count == 1)

        rig.session.update(enabled: true, authorization: .approximate, foreground: true, running: true)
        let new = rig.managers[1]
        new.accuracy = .reducedAccuracy
        // The old manager's delegate is gone; one a callback still holds is
        // ended and its stream is no longer the session's.
        queuedDelegate?.locationManager?(old, didUpdateLocations: [queued])
        #expect(rig.receiver.reports.count == 1)
        // The new reading's own position, coarse enough, is the guest's, tagged by the grant.
        new.deliver([location(accuracy: 5000, ago: 0)])
        #expect(rig.receiver.reports.count == 2 && rig.receiver.reports[1].approximate)
        // A precise coordinate is not an approximate one, whatever the manager says.
        new.deliver([location(accuracy: 6, ago: 0)])
        #expect(rig.receiver.reports.count == 2)
    }

    @Test func theSystemsCacheIsNotSeededWhenAReadingStartsReducedAtLaunch() {
        // M1: a precise coordinate the system held from before the person
        // reduced the access is never offered, seeded or delivered.
        let rig = Rig()
        rig.session.update(enabled: true, authorization: .approximate, foreground: true, running: true)
        rig.session.receiverPower(true)
        let manager = rig.managers[0]
        manager.cached = location(accuracy: 1200, ago: 3600)
        #expect(rig.receiver.reports.isEmpty)
        manager.deliver([location(accuracy: 1200, ago: 3600)])
        #expect(rig.receiver.reports.isEmpty)
        // A reading its own manager makes is the guest's.
        manager.deliver([location(accuracy: 5000, ago: 0)])
        #expect(rig.receiver.reports.count == 1 && rig.receiver.reports[0].approximate)
    }

    @Test func theManagersErrorsReachTheSessionAsFailures() {
        let rig = started()
        let manager = rig.managers[0]
        manager.fail(CLError(.locationUnknown))
        #expect(rig.session.failure == .unavailable)
        manager.fail(CLError(.headingFailure))
        #expect(rig.session.failure == .unavailable)
        manager.fail(CLError(.denied))
        #expect(rig.session.failure == .denied && !rig.session.isLocating)
        #expect(rig.managers[0].delegate == nil)
    }
}
