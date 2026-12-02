// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Why a guest cannot start with the Android this build carries. Only erasing
/// the guest ends each of these.
public enum StartBlock: Equatable, Sendable {
    /// The Android in this build is older than the one the data was started
    /// with; Android's key store and package manager do not go back.
    case olderAndroid
    /// The data uses a newer layout than this build can migrate.
    case newerDataLayout
    /// The guest's files do not match the Android in this build: another
    /// system disk under the same release, data nothing recorded, or an
    /// unsigned proof meeting data of another system (or the data a proof
    /// created meeting another system).
    case mismatch
    /// The guest keeps its data on a disk image, as virtual machines made on a
    /// volume that does not tell names apart by case once did, and this
    /// build keeps the data in folders: there is no migration.
    case dataOnDisk
}

extension StartBlock {
    public var title: String { String(localized: "This virtual machine cannot start", bundle: .module) }

    /// What Home says; erasing the guest is the way out of each.
    public var explanation: String {
        switch self {
        case .olderAndroid:
            String(localized: "This app version is older than the one the virtual machine last started with, and its data does not go back. Install a newer version of \(AppName.display), or erase the virtual machine to start again with this one.", bundle: .module)
        case .newerDataLayout:
            String(localized: "The virtual machine’s data uses a newer layout than this app version can open. Erase the virtual machine to start again with this one.", bundle: .module)
        case .mismatch:
            String(localized: "The virtual machine’s files do not match this app version. Erase the virtual machine to start again.", bundle: .module)
        case .dataOnDisk:
            String(localized: "This virtual machine keeps its data in a disk image, which this app version no longer opens. Erase the virtual machine and set it up again.", bundle: .module)
        }
    }
}

/// How the guest the user picks up on Home would start, from the instance on
/// disk (`InstanceFiles.startPlan`); nothing is changed to find out.
public enum StartPlan: Equatable, Sendable {
    /// The guest has no data yet: Android sets itself up.
    case firstStart
    /// The Android the data was last started with.
    case normal
    /// A newer Android on the same data layout. An unfinished update's data
    /// is restored first; the data is snapshotted before Android upgrades it.
    case update(from: String, to: String)
    /// An update started and did not reach `sys.boot_completed`; one that did
    /// counts as applied and is not this. Start tries the
    /// update again when this Android is the one that was updating
    /// (`canRetry`); Restore puts back the data the update started from
    /// (`canRestore`, only while that copy exists); erasing the guest starts
    /// over.
    case unfinishedUpdate(to: String, canRetry: Bool, canRestore: Bool)
    /// Nothing but erasing the guest helps.
    case blocked(StartBlock)

    /// Whether the large Start button can start the guest. A blocked guest,
    /// and an update that cannot be tried again with this Android, wait for
    /// Restore or Erase.
    public var allowsStart: Bool {
        switch self {
        case .blocked: false
        case .unfinishedUpdate(_, let canRetry, _): canRetry
        case .firstStart, .normal, .update: true
        }
    }

    /// Whether a start in `mode` can go ahead; the screens offer no start
    /// that cannot, and refuse none with a message. Recovery does not finish
    /// an update, so it waits for Restore or Erase as the rest do.
    public func allowsStart(_ mode: StartMode) -> Bool {
        switch self {
        case .unfinishedUpdate(_, let canRetry, _): mode == .normal && canRetry
        case .blocked, .firstStart, .normal, .update: allowsStart
        }
    }

    /// What a start in `mode` is, for the words and steps of the boot.
    public func bootKind(_ mode: StartMode) -> BootKind {
        if mode == .recovery { return .recovery }
        switch self {
        case .firstStart: return .firstStart
        case .update, .unfinishedUpdate: return .upgrade
        case .normal, .blocked: return .normal
        }
    }
}

extension InstanceRules {
    /// Whether an instance of data layout `from` can be taken to `to`: the one
    /// migration keeps the data folder of an instance of data layout 1 and
    /// removes its data disk (`InstanceFiles.apply`).
    public static func migrates(from: Int, to: Int) -> Bool {
        from == InstanceFiles.diskDataLayout && to == InstanceFiles.folderDataLayout
    }

    /// What a start would do, in the terms of Home. It follows `decide` and
    /// adds what Home needs to offer the ways out of an unfinished update.
    public static func plan(
        state: InstanceState?, dataExists: Bool, snapshotExists: Bool, release: ReleaseIdentity
    ) -> StartPlan {
        let decision = decide(
            state: state, dataExists: dataExists, snapshotExists: snapshotExists, release: release
        )
        switch decision.action {
        case .create: return .firstStart
        case .boot, .retry, .restore: return .normal
        case .update:
            return .update(from: state?.pendingUpdate?.from.releaseID ?? state?.releaseID ?? "", to: release.releaseID)
        case .migrate:
            let layout = state?.pendingUpdate?.from.dataLayout ?? state?.dataLayout ?? release.dataLayout
            guard migrates(from: layout, to: release.dataLayout) else { return .blocked(.newerDataLayout) }
            return .update(from: state?.pendingUpdate?.from.releaseID ?? state?.releaseID ?? "", to: release.releaseID)
        case .refuseDowngrade: return .blocked(.olderAndroid)
        case .refuseConflict: return .blocked(.mismatch)
        case .refusePending:
            guard let pending = state?.pendingUpdate else { return .blocked(.mismatch) }
            return .unfinishedUpdate(
                to: pending.toReleaseID,
                canRetry: release.releaseID == pending.toReleaseID && dataExists,
                canRestore: snapshotExists
            )
        case .reset: return .firstStart
        }
    }
}

extension InstanceFiles {
    /// The plan for `release` from the files, or nil when `instance.json`
    /// cannot be read (a guest an earlier layout made): a start then fails
    /// with the reason, as it always did. A guest whose data is on a disk
    /// image alone is blocked wherever a start would migrate it or put its
    /// data back, since neither can take a disk image to the folders.
    public func startPlan(for release: ReleaseIdentity) -> StartPlan? {
        let recorded: InstanceState?
        do {
            recorded = try readState()
        } catch {
            return nil
        }
        let plan = InstanceRules.plan(
            state: recorded, dataExists: hasData,
            snapshotExists: recorded?.pendingUpdate.map(snapshotExists) ?? false, release: release
        )
        switch plan {
        case .update, .unfinishedUpdate:
            if keepsDataOnDiskOnly { return .blocked(.dataOnDisk) }
        case .normal, .firstStart, .blocked:
            break
        }
        return plan
    }
}
