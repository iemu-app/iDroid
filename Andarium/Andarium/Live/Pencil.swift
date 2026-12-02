// SPDX-License-Identifier: GPL-2.0-or-later

import GuestHostCore

/// The guest's stylus while a run goes on: an Apple Pencil on an iPad.
///
/// The guest has the stylus from boot, unplugged. The first touch or hover of
/// a pencil over the display while the guest is in front plugs it, and it
/// stays plugged until the run ends, since iOS says nothing of a pencil that
/// goes. The pencil is the guest's stylus once the guest has registered it;
/// until then, and for good on a kernel that never registers it, its touches
/// are a finger's and its use only plugs the stylus. Leaving the front, a
/// restart of the guest and the end of the run take the pen out of range.
@MainActor
final class PencilSession: GuestStylusSink {
    /// What the guest view hands the pencil to.
    let input = GuestStylusInput()

    private let runtime: any HardwareInputRuntime
    private var running = false
    /// What the runtime has been asked and took.
    private var plugged = false
    /// What the guest says it has registered.
    private var registered = false

    init(runtime: any HardwareInputRuntime) {
        self.runtime = runtime
        input.sink = self
    }

    /// The run has started and its devices exist (`running`), and the guest
    /// is in front (`foreground`).
    func update(running: Bool, foreground: Bool) {
        if self.running != running {
            self.running = running
            // The runtime forgets what it was asked at the run's end, and what
            // the guest had registered went with the guest.
            plugged = false
            registered = false
        }
        input.isActive = running && foreground
        route()
    }

    /// The guest restarted itself: the runtime plugs the stylus into the next
    /// boot as it was, and the guest registers it again.
    func guestRestarted() {
        registered = false
        route()
    }

    /// The guest registered its stylus, or no longer has it.
    func guestRegistered(_ on: Bool) {
        guard running else { return }
        registered = on
        route()
    }

    private func route() {
        input.routes = running && plugged && registered
    }

    // MARK: The events of the guest view

    func stylusUsed() {
        guard running, !plugged else { return }
        // The guest's driver answers the plug with its registration, which
        // routes the pencil.
        plugged = runtime.setConnected(.stylus, true)
    }

    func stylus(_ report: StylusReport) {
        guard plugged else { return }
        runtime.sendStylus(report)
    }
}
