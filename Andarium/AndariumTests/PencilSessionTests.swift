// SPDX-License-Identifier: GPL-2.0-or-later

import GuestHostCore
import Testing
@testable import Andarium

/// iOS reports no keyboard and no mouse: the pencil is the only hardware.
@MainActor
private final class NoHardware: HardwarePresence {
    let keyboardConnected = false
    let mouseConnected = false
    var changed: (@MainActor () -> Void)?
    func start() {}
    func stop() {}
}

/// The session's pencil over a runtime that records, with the guest's
/// registrations as the test says.
@MainActor
private final class PencilRig {
    let runtime = RecordingHardwareInputRuntime()
    let session: KeyboardMouse

    init() {
        session = KeyboardMouse(runtime: runtime, presence: NoHardware(), rawMouse: nil, supportsMouse: true)
    }

    var pencil: PencilSession { session.pencil }
    var input: GuestStylusInput { session.pencil.input }
    var events: [HardwareInputEvent] { runtime.events }

    func start() { session.update(running: true, foreground: true) }
    func endTheRun() { session.update(running: false, foreground: false) }
    func guestRegistersTheStylus(_ on: Bool = true) { runtime.androidSays(.stylusRegistered, on) }
    func finish() { session.shutDown() }
}

private let touching = StylusReport(state: .touching, x: 10, y: 20, pressure: 0.5, altitude: 1, azimuth: 0.5)

/// When the guest has its stylus and the pencil is routed to it.
@MainActor
@Suite(.serialized)
struct PencilSessionTests {
    @Test func theFirstUsePlugsTheStylusAndItsRegistrationRoutesThePencil() {
        let rig = PencilRig()
        defer { rig.finish() }
        // Outside a run nothing is plugged.
        rig.pencil.stylusUsed()
        #expect(rig.events.isEmpty)
        rig.start()
        #expect(rig.input.isActive && !rig.input.routes)
        rig.pencil.stylusUsed()
        rig.pencil.stylusUsed()
        #expect(rig.events == [.connect(.stylus, true)])
        // Until the guest registers it, the pencil's touches are a finger's.
        #expect(!rig.input.routes)
        rig.guestRegistersTheStylus()
        #expect(rig.input.routes)
        rig.pencil.stylus(touching)
        #expect(rig.events == [.connect(.stylus, true), .stylus(touching)])
    }

    @Test func nothingReachesAStylusThatIsNotPlugged() {
        let rig = PencilRig()
        defer { rig.finish() }
        rig.start()
        rig.pencil.stylus(touching)
        // A registration that answers no plug of this run routes nothing.
        rig.guestRegistersTheStylus()
        #expect(rig.events.isEmpty && !rig.input.routes)
    }

    @Test func aRestartWaitsForTheNextRegistrationAndKeepsThePlug() {
        let rig = PencilRig()
        defer { rig.finish() }
        rig.start()
        rig.pencil.stylusUsed()
        rig.guestRegistersTheStylus()
        rig.session.guestRestarted()
        #expect(!rig.input.routes)
        // The runtime plugs it into the next boot: no second plug.
        rig.pencil.stylusUsed()
        rig.guestRegistersTheStylus()
        #expect(rig.input.routes)
        #expect(rig.events == [.connect(.stylus, true)])
        // The guest losing it unroutes the pencil.
        rig.guestRegistersTheStylus(false)
        #expect(!rig.input.routes)
    }

    @Test func theFrontAndTheRunDecideWhetherThePencilIsTheGuests() {
        let rig = PencilRig()
        defer { rig.finish() }
        rig.start()
        rig.pencil.stylusUsed()
        rig.guestRegistersTheStylus()
        rig.session.update(running: true, foreground: false)
        #expect(!rig.input.isActive && rig.input.routes)
        rig.start()
        #expect(rig.input.isActive)
        // The run's end forgets the plug: the next run plugs again.
        rig.endTheRun()
        #expect(!rig.input.isActive && !rig.input.routes)
        rig.start()
        rig.pencil.stylusUsed()
        #expect(rig.events == [.connect(.stylus, true), .connect(.stylus, true)])
        #expect(!rig.input.routes)
    }

    @Test func aPlugTheRuntimeRefusesIsAskedAgain() {
        let rig = PencilRig()
        defer { rig.finish() }
        rig.start()
        rig.runtime.accepts = false
        rig.pencil.stylusUsed()
        #expect(rig.events.isEmpty)
        rig.runtime.accepts = true
        rig.pencil.stylusUsed()
        #expect(rig.events == [.connect(.stylus, true)])
    }
}
