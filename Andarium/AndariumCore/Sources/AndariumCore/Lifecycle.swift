// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

public enum Phase: Equatable, Sendable {
    case home
    case booting(BootKind)
    case running(StartMode)
    case failed
}

public enum HomeNotice: Equatable, Sendable {
    /// iOS ended Andarium while the guest was paused out of the foreground.
    case closedInBackground
    /// The previous session ended badly, as its session record says.
    case sessionEnded(SessionEndNotice)
}

/// Whether a start may go ahead.
public enum StartVerdict: Equatable, Sendable {
    case allowed(BootKind)
    /// This process has an active or failed run and cannot start another.
    case relaunchRequired
    case noGuest
    /// The device's GPU cannot draw the guest (`HostDevice.runsGuestGraphics`).
    case needsNewerChip
    /// The host has less free space than Android's own writes need.
    case lowSpace(neededBytes: UInt64, freeBytes: UInt64)
    /// An update did not complete and this start cannot try it again (this
    /// Android is not the one updating): Restore or Erase is the way on.
    case unfinishedUpdate
    /// The guest cannot start with this Android; erasing it is the way out.
    case blocked(StartBlock)
}

/// A clean power-off returns to Home. A failed run requires a fresh process;
/// a restart Android asks for happens inside the run.
public struct Lifecycle: Equatable, Sendable {
    /// A process holds at most one guest: that of its virtual machine.
    public var guest: Guest?
    /// Moves only through the methods below in the application; the preview
    /// and the tests set it to reach a screen directly.
    public var phase: Phase = .home
    public var notice: HomeNotice?

    public init(guest: Guest?) {
        self.guest = guest
    }

    public mutating func create(_ guest: Guest) {
        self.guest = guest
        notice = nil
    }

    /// Erase guest: nothing is left of the guest, its choices included, and
    /// Home shows the choices for a new one: the virtual machine is as it was
    /// before a guest was set up in it.
    public mutating func erase() {
        guest = nil
        notice = nil
    }

    /// Android's data erased, by its own factory reset or the answer to its
    /// rescue: the guest and its choices kept.
    public mutating func factoryReset() {
        guard let guest else { return }
        self.guest = guest.erased
    }

    /// `plan` is what the instance on disk says a start would be. Start
    /// tries an unfinished update again when it can; a start that cannot
    /// waits for Restore or Erase.
    public func startVerdict(
        _ mode: StartMode, host: HostDevice, plan: StartPlan = .normal
    ) -> StartVerdict {
        guard phase == .home else { return .relaunchRequired }
        guard host.runsGuestGraphics else { return .needsNewerChip }
        guard guest != nil else { return .noGuest }
        guard host.hasRoom(for: Limits.startReserveBytes) else {
            return .lowSpace(neededBytes: Limits.startReserveBytes, freeBytes: host.freeStorageBytes)
        }
        switch plan {
        case .blocked(let reason):
            return .blocked(reason)
        case .unfinishedUpdate:
            return plan.allowsStart(mode) ? .allowed(.upgrade) : .unfinishedUpdate
        case .firstStart, .normal, .update:
            return .allowed(plan.bootKind(mode))
        }
    }

    /// Whether the person's launch of the application starts Android at once
    /// instead of showing Home: a start would be allowed as it is, there is
    /// room for Android's first start, no update is left unfinished and no
    /// earlier run ended in a way Home tells of. Otherwise Home shows, with
    /// the card that says what stands in the way.
    public func startsAtLaunch(host: HostDevice, plan: StartPlan) -> Bool {
        guard case .allowed = startVerdict(.normal, host: host, plan: plan) else { return false }
        if case .unfinishedUpdate = plan { return false }
        if case .sessionEnded = notice { return false }
        return host.hasRoom(for: Limits.firstStartReserveBytes)
    }

    /// Starts the guest if the host allows it; the verdict says why not. An
    /// allowed start is handed to the runtime next, and the caller saves the
    /// guest before it hands the start over.
    @discardableResult
    public mutating func start(
        _ mode: StartMode, host: HostDevice, plan: StartPlan = .normal
    ) -> StartVerdict {
        let verdict = startVerdict(mode, host: host, plan: plan)
        if case let .allowed(kind) = verdict { phase = .booting(kind) }
        return verdict
    }

    /// The boot reached Android.
    public mutating func finishBoot(_ kind: BootKind) {
        phase = .running(.normal)
    }

    public mutating func powerOff() {
        phase = .home
    }

    public mutating func fail() {
        phase = .failed
    }

    /// Android's own Restart boots the guest again in place.
    public mutating func restart() {
        phase = .booting(.restart)
    }
}

/// The person's answer to Android's rescue (`RunEnd.rescuePrompt`).
public enum RescueAnswer: Equatable, Sendable {
    /// Start Android again with its data as it is.
    case tryAgain
    /// Erase Android's data, as its own factory reset does, and start it
    /// afresh; the shared storage in the Files app and the installation's
    /// identity stay.
    case erase
}

/// How a run ended, from the runtime's result.
public struct RunEnd: Equatable, Sendable {
    public var result: Int32
    /// The runtime stopped a guest that kept restarting: five times within
    /// seconds of booting, or eight times before the boot finished.
    public var restartedInALoop: Bool
    /// Why the run could not begin, when it did not.
    public var startFailure: String?
    /// The person stopped the run from the boot screen's notice. The end is
    /// still the runtime's (a host stop of an Android guest ends the process's
    /// guest for good), so `phase` does not change; the screen that follows
    /// says whose choice it was.
    public var stoppedByUser: Bool
    /// The size of memory, in MiB, that this device would not give the
    /// virtual machine: the run ended before its kernel started, because the
    /// host could not map the guest's memory (the runtime's own result,
    /// `KERNARIUM_RUNTIME_RESULT_MEMORY_REFUSED`), or the size was one
    /// the runtime does not admit. A smaller size starts, so the failure
    /// screen names the cause and what to change.
    public var memoryRefusedMiB: Int?
    /// Android's rescue, after boots that failed, asks whether to try again
    /// or to erase its data (RescueParty, the runtime's
    /// `KERNARIUM_RUNTIME_RESULT_RESCUE_PROMPT`): the runtime booted nothing
    /// more, and every start ends the same way until the person answers
    /// (`RescueAnswer`). The guest is released, so Home asks.
    public var rescuePrompt: Bool
    /// Android's own factory reset (Settings › Erase all data, the runtime's
    /// `KERNARIUM_RUNTIME_RESULT_FACTORY_RESET`): the runtime did not boot the
    /// guest again, and every start ends the same way until the application
    /// has erased the virtual machine. The guest is released.
    public var factoryReset: Bool
    /// The start ended before the runtime ran the guest: a Stop on the boot
    /// screen's JIT question, or at any point before `launch`. Nothing was
    /// written to the guest by a run, so what the start changed beforehand
    /// (the root choices) is put back.
    public var beforeRuntime: Bool

    public init(
        result: Int32, restartedInALoop: Bool = false, startFailure: String? = nil, stoppedByUser: Bool = false,
        memoryRefusedMiB: Int? = nil, rescuePrompt: Bool = false, factoryReset: Bool = false,
        beforeRuntime: Bool = false
    ) {
        self.result = result
        self.restartedInALoop = restartedInALoop
        self.startFailure = startFailure
        self.stoppedByUser = stoppedByUser
        self.memoryRefusedMiB = memoryRefusedMiB
        self.rescuePrompt = rescuePrompt
        self.factoryReset = factoryReset
        self.beforeRuntime = beforeRuntime
    }

    public var poweredOff: Bool { result == 0 && !restartedInALoop && startFailure == nil }

    /// The run released the guest: Android powered off, its rescue waits for
    /// an answer, or its factory reset for the erase. Another start may run in
    /// this process.
    public var released: Bool { poweredOff || rescuePrompt || factoryReset }

    /// Whether a size below the refused one is offered, so that the advice to
    /// lower the memory can be followed. `leastOfferedMiB` is the bottom of
    /// the memory ruler (`MemoryPolicy.minimumMiB`).
    public func canLowerMemory(leastOfferedMiB: Int) -> Bool {
        guard let memoryRefusedMiB else { return false }
        return memoryRefusedMiB > leastOfferedMiB
    }

    public var phase: Phase { released ? .home : .failed }

    /// The lines the failure screen offers to copy, in the person's language.
    /// `entitlements` is what this installation was signed with: a start the
    /// host refused for memory then names the capability it lacks
    /// (`EntitlementNotice.explaining`) in place of the loader's reason.
    public func report(
        appVersion: String, system: SystemInfo, guest: Guest?, uptimeSeconds: Int?,
        entitlements: MemoryEntitlements = .notApplicable
    ) -> String {
        let reason = if let installation = EntitlementNotice.explaining(self, entitlements: entitlements) {
            installation.refusalReason
        } else if let startFailure {
            String(localized: "it could not start (\(startFailure))", bundle: .module)
        } else if let memoryRefusedMiB {
            String(
                localized: "it could not start (this device could not give it \(Formats.size(mib: memoryRefusedMiB)) of memory)",
                bundle: .module)
        } else if stoppedByUser {
            String(localized: "it was stopped from the boot screen", bundle: .module)
        } else if restartedInALoop {
            String(localized: "the virtual machine kept restarting", bundle: .module)
        } else {
            String(localized: "runtime result \(Int(result))", bundle: .module)
        }
        return RunReport.text(
            appName: AppName.display, appVersion: appVersion, release: system.release, kernel: system.kernel,
            vCPUs: guest?.cores ?? 0, memoryMiB: guest?.memoryMiB ?? 0,
            uptimeSeconds: uptimeSeconds, memoryRefused: memoryRefusedMiB != nil
        ) { elapsed in
            if let elapsed {
                String(localized: "Virtual machine ended: \(reason) after \(elapsed)", bundle: .module)
            } else {
                String(localized: "Virtual machine ended: \(reason)", bundle: .module)
            }
        }
    }
}
