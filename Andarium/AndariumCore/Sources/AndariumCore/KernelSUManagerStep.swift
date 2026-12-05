// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The KernelSU manager the system image preloads, and how the guest is asked
/// about it. While root is off the manager is disabled for user 0 with its data
/// kept, so that the launcher does not show it and it cannot run (a package
/// listing still names it, disabled); while root is on it is enabled again.
/// The shell may disable and enable a preloaded app for a user, but may not
/// uninstall one for a user. Neither step touches the image or the manager's
/// data.
public enum KernelSUManager {
    /// What the guest says of the manager for user 0.
    public enum Presence: Equatable, Sendable {
        case shown
        case hidden
        /// The guest could not be asked, or its answer was not the list.
        case unknown
    }

    /// One `package:<name>` line per package enabled for user 0 whose name
    /// contains the filter.
    static func probeCommand(package: String) -> String { "pm list packages --user 0 -e \(package)" }
    /// Enables it for user 0, with the data it kept.
    static func showCommand(package: String) -> String { "pm enable --user 0 \(package)" }
    /// Disables it for user 0 and keeps its data; the image's copy stays.
    static func hideCommand(package: String) -> String { "pm disable-user --user 0 \(package)" }

    /// The presence an answer states. Only the exact package counts, and a
    /// line that is not `package:<name>` is no answer.
    static func presence(of output: GuestShellOutput, package: String) -> Presence {
        guard output.exitCode == 0 else { return .unknown }
        var found = Presence.hidden
        for line in output.text.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("package:"), !text.contains(" ") else { return .unknown }
            if text.dropFirst("package:".count) == package { found = .shown }
        }
        return found
    }

    public static func presence(shell: any GuestShell, package: String, limit: Duration) async -> Presence {
        guard let output = try? await shell.run(probeCommand(package: package), limit: limit) else { return .unknown }
        return presence(of: output, package: package)
    }

    /// Whether a package manager command's answer says it did what it was
    /// asked: it ended well and printed no failure.
    static func succeeded(_ output: GuestShellOutput) -> Bool {
        output.exitCode == 0
            && !output.text.split(whereSeparator: \.isNewline).contains {
                $0.hasPrefix("Failure") || $0.hasPrefix("Error") || $0.contains("Exception")
            }
    }

    static func run(_ command: String, shell: any GuestShell, limit: Duration) async -> Bool {
        guard let output = try? await shell.run(command, limit: limit) else { return false }
        return succeeded(output)
    }
}

/// The boot screen's KernelSU manager step: after Android has booted, a boot
/// that ran with KernelSU on (or in its safe mode) shows the preloaded manager
/// and a boot without it hides it, by what the runtime's record of the boot
/// says (`SessionRecord.kernelSU`). The first time in a period of root being
/// on, and at every start in safe mode, the manager is then opened on the
/// guest's screen (`MagiskAppOpening`, with the manager's package), so that the
/// person meets it, and its own setup, first. The check, the change and the
/// opening are bounded together by `limit`; past it, or on a failure, the boot
/// goes on with root on and the manager as it was, and Home says so. A manager
/// that was shown and did not open is no failure: the state records it.
public enum KernelSUManagerStep {
    /// The hard bound on the check, the change and the opening together.
    public static let limit = RootAppStep.limit
    /// The bound on each package manager command.
    public static let commandLimit = Duration.seconds(10)

    public enum Outcome: Equatable, Sendable {
        /// The manager was already shown and nothing was opened.
        case notNeeded
        /// The manager was shown, or opened; the state records the opening.
        case shown(RootState)
        /// The check or the change failed, or the bound passed.
        case failed

        public var isFailure: Bool { self == .failed }
    }

    /// Runs the step for a boot with KernelSU on (`safeMode` for its safe
    /// mode). `showing` is told once, when the step is about to change or open
    /// something and not before, so that the screen adds its step only then.
    public static func show(
        shell: any GuestShell, release: KernelSURelease, state: RootState, safeMode: Bool,
        showing: @escaping @Sendable () async -> Void,
        limit: Duration = KernelSUManagerStep.limit,
        opening: MagiskAppOpening.Policy = .standard,
        sleep: @escaping @Sendable (Duration) async -> Void = MagiskAppOpening.pause,
        clocking: RootAppStep.Clocking = .live
    ) async -> Outcome {
        let package = release.managerPackage
        let deadline = clocking.now().advanced(by: limit)
        let opens = state.managerOpened == nil || safeMode
        let shown = await RootAppStep.bounded(until: deadline, clocking) { () -> Bool? in
            let presence = await KernelSUManager.presence(shell: shell, package: package, limit: commandLimit)
            if Task.isCancelled { return nil }
            guard presence != .shown else { return false }
            await showing()
            let done = await KernelSUManager.run(
                KernelSUManager.showCommand(package: package), shell: shell, limit: commandLimit)
            return done ? true : nil
        }
        guard let changed = shown ?? nil else { return .failed }
        guard opens else { return changed ? .shown(state) : .notNeeded }
        if !changed { await showing() }
        var opened = false
        if clocking.now() < deadline {
            opened = await RootAppStep.bounded(until: deadline, clocking) {
                await MagiskAppOpening.run(shell: shell, package: package, policy: opening, sleep: sleep)
            } ?? false
        }
        var learned = state
        learned.managerOpened = opened
        return .shown(learned)
    }

    /// Hides the manager for a boot without KernelSU: whether the guest says
    /// it is hidden now. Each command is bounded by `limit`.
    public static func hide(
        shell: any GuestShell, release: KernelSURelease, limit: Duration = KernelSUManagerStep.commandLimit
    ) async -> Bool {
        let package = release.managerPackage
        switch await KernelSUManager.presence(shell: shell, package: package, limit: limit) {
        case .hidden: return true
        case .shown, .unknown:
            return await KernelSUManager.run(KernelSUManager.hideCommand(package: package), shell: shell, limit: limit)
        }
    }
}
