// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore
import AndariumCoreTestSupport

private func releaseIdentity(
    _ id: String = "20261031-los24-r4", build: Int = 100, sha: String = String(repeating: "a", count: 64),
    proof: Bool = false
) -> ReleaseIdentity {
    ReleaseIdentity(
        releaseID: id, buildFingerprint: "fp-\(id)", buildNumber: build, securityPatch: "2026-10-01",
        systemDiskSHA256: sha, isUnsignedProof: proof
    )
}

private func makeStorage(release: ReleaseIdentity = releaseIdentity()) throws -> (TwoDiskStorage, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("andarium-core-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let storage = TwoDiskStorage(
        locations: GuestLocations(directory: root.appendingPathComponent("Guest")),
        release: release, releaseDirectory: root.appendingPathComponent("andarium-system")
    )
    return (storage, root)
}

private let host = HostDevice(
    name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
)

/// Set up never replaces files the rules would not let a new guest replace
/// when an unsigned proof is involved: a guest whose settings file is missing
/// but whose data and record are intact is not erased by Set up. Erase is the
/// way out, and stays with the explicit Erase action.
struct UnsignedProofSetUpTests {
    private static let proof = "unsigned-proof-p1"
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )

    /// A guest `release` set up, its data written, and its settings file lost.
    private func guestWithoutSettings(
        _ release: ReleaseIdentity
    ) async throws -> (TwoDiskStorage, URL, String?, Data) {
        let (storage, root) = try makeStorage(release: release)
        _ = try await storage.create(Guest.fresh(on: host))
        try storage.files.writeData("android data")
        try FileManager.default.removeItem(at: storage.locations.settings)
        #expect(try storage.load() == nil)
        return (storage, root, storage.files.readData(), try Data(contentsOf: storage.locations.directory.appendingPathComponent("instance.json")))
    }

    private func untouched(_ storage: TwoDiskStorage, data: String?, record: Data) throws {
        #expect(storage.files.readData() == data)
        #expect(try Data(contentsOf: storage.locations.directory.appendingPathComponent("instance.json")) == record)
        #expect(!FileManager.default.fileExists(atPath: storage.locations.settings.path))
    }

    @Test func aProofDoesNotSetUpOverTheDataOfASignedGuest() async throws {
        let (signed, root, data, record) = try await guestWithoutSettings(releaseIdentity())
        defer { try? FileManager.default.removeItem(at: root) }
        let proof = TwoDiskStorage(
            locations: signed.locations, release: releaseIdentity(Self.proof, build: 300, proof: true),
            releaseDirectory: signed.releaseDirectory
        )
        // What is there is looked at first, so the refusal is the one that offers Repair and
        // Erase, not the proof's mismatch that offers neither.
        await #expect(throws: StorageError.setUpRefused(.incompleteStorage)) {
            try await proof.create(Guest.fresh(on: host))
        }
        try untouched(proof, data: data, record: record)
    }

    @Test func aSignedReleaseDoesNotSetUpOverTheDataOfAProofsGuest() async throws {
        let (made, root, data, record) = try await guestWithoutSettings(releaseIdentity(Self.proof, build: 300, proof: true))
        defer { try? FileManager.default.removeItem(at: root) }
        let signed = TwoDiskStorage(locations: made.locations, release: releaseIdentity(build: 400), releaseDirectory: made.releaseDirectory)
        await #expect(throws: StorageError.setUpRefused(.incompleteStorage)) { try await signed.create(Guest.fresh(on: host)) }
        try untouched(signed, data: data, record: record)
        // Nor does the same proof set itself up again over its own data.
        await #expect(throws: StorageError.setUpRefused(.incompleteStorage)) { try await made.create(Guest.fresh(on: host)) }
        try untouched(made, data: data, record: record)
    }

    @Test func aProofSetsUpWhereTheRulesCreate() async throws {
        let proof = releaseIdentity(Self.proof, build: 300, proof: true)
        let (storage, root) = try makeStorage(release: proof)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await storage.create(Guest.fresh(on: host))
        let state = try #require(try InstanceFiles(directory: storage.locations.directory).readState())
        #expect(state.releaseID == Self.proof && state.isUnsignedProof)

        // A record with no data behind it holds nothing to keep once it is erased: a signed
        // guest's, and a proof's. Set Up itself leaves a record to Erase (SetUpGuardTests).
        for earlier in [releaseIdentity(), releaseIdentity("unsigned-proof-p0", build: 250, proof: true)] {
            let (first, otherRoot) = try makeStorage(release: earlier)
            defer { try? FileManager.default.removeItem(at: otherRoot) }
            _ = try await first.create(Guest.fresh(on: host))
            let second = TwoDiskStorage(locations: first.locations, release: proof, releaseDirectory: first.releaseDirectory)
            await #expect(throws: StorageError.setUpRefused(.incompleteStorage)) { try await second.create(Guest.fresh(on: host)) }
            try await second.erase()
            _ = try await second.create(Guest.fresh(on: host))
            #expect(try InstanceFiles(directory: first.locations.directory).readState()?.releaseID == Self.proof)
        }
    }

    /// A signed update to a release did not finish, and a proof carries that
    /// release's ID: starting, Try Again and the restore all leave the files
    /// as they are, and the plan is the mismatch Home words.
    @Test func aProofOfTheIDOfAnUnfinishedSignedUpdateStartsNothingAndRestoresNothing() async throws {
        let id = "20261102-los24-r5"
        let (before, root) = try makeStorage(release: releaseIdentity("20261031-los24-r4", build: 100))
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = try await before.create(Guest.fresh(on: host))
        try await before.prepareStart(guest)
        try before.files.writeData("android data")
        try before.completeRun()
        let signed = TwoDiskStorage(
            locations: before.locations, release: releaseIdentity(id, build: 200, sha: String(repeating: "b", count: 64)),
            releaseDirectory: before.releaseDirectory
        )
        try await signed.prepareStart(guest)
        let files = InstanceFiles(directory: before.locations.directory)
        let record = try Data(contentsOf: files.state)
        let snapshot = files.dataSnapshot(for: id)
        #expect(try files.readState()?.pendingUpdate?.toReleaseID == id)
        #expect(files.snapshotData(for: id) == "android data")

        let proof = TwoDiskStorage(
            locations: before.locations,
            release: releaseIdentity(id, build: 200, sha: String(repeating: "c", count: 64), proof: true),
            releaseDirectory: before.releaseDirectory
        )
        #expect(proof.startPlan() == .blocked(.mismatch))
        await #expect(throws: InstanceError.refused(StartBlock.mismatch.explanation)) { try await proof.prepareStart(guest) }
        #expect(throws: InstanceError.refused(StartBlock.mismatch.explanation)) { try proof.restoreUpdate() }
        await #expect(throws: StorageError.setUpRefused(.incompleteStorage)) {
            try await proof.create(Guest.fresh(on: host))
        }
        #expect(try Data(contentsOf: files.state) == record)
        #expect(before.files.readData() == "android data")
        #expect(files.snapshotData(for: id) == "android data")

        // The signed release keeps Try Again, which changes the record's last start only.
        try await signed.prepareStart(guest)
        #expect(try files.readState()?.pendingUpdate?.toReleaseID == id)
        #expect(FileManager.default.fileExists(atPath: snapshot.path))
    }

    @Test func aRecordNobodyCanReadIsNotReplacedByAProof() async throws {
        let proof = releaseIdentity(Self.proof, build: 300, proof: true)
        let (storage, root) = try makeStorage(release: proof)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: storage.locations.directory, withIntermediateDirectories: true)
        let record = storage.locations.directory.appendingPathComponent("instance.json")
        try Data("not json".utf8).write(to: record)
        try storage.files.writeData("android data")
        await #expect(throws: (any Error).self) { try await storage.create(Guest.fresh(on: host)) }
        #expect(try Data(contentsOf: record) == Data("not json".utf8))
        #expect(storage.files.readData() == "android data")
    }
}

struct StorageTests {
    @Test func aStorageWithNothingInItHasNoGuest() throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try storage.load() == nil)
    }

    @Test func createWritesTheSettingsAndTheInstanceButNoData() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }

        let created = try await storage.create(Guest.fresh(on: host))
        #expect(created.usedBytes == 0)
        // The runtime makes both folders at the first start.
        #expect(!FileManager.default.fileExists(atPath: storage.locations.dataFolder.path))
        #expect(!FileManager.default.fileExists(atPath: storage.locations.metadataFolder.path))
        #expect(storage.dataFolderPath == storage.locations.directory.appendingPathComponent("data").path)
        #expect(storage.metadataFolderPath == storage.locations.directory.appendingPathComponent("metadata").path)
        let state = try #require(try InstanceFiles(directory: storage.locations.directory).readState())
        #expect(state.releaseID == "20261031-los24-r4" && state.createdWith == "20261031-los24-r4")
        #expect(state.dataLayout == InstanceFiles.folderDataLayout)
        #expect(try storage.load()?.cores == created.cores)
    }

    @Test func theDataIsWhatTheFoldersOccupy() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await storage.create(Guest.fresh(on: host))
        let manager = FileManager.default
        let app = storage.locations.dataFolder.appendingPathComponent("app/base.apk")
        try manager.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: 3 * 1024 * 1024).write(to: app)
        try manager.createDirectory(at: storage.locations.metadataFolder, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1024 * 1024).write(to: storage.locations.metadataFolder.appendingPathComponent("misc"))
        let used = try #require(try storage.load()?.usedBytes)
        #expect(used >= 4 * 1024 * 1024 && used < 9 * 1024 * 1024)
    }

    /// The figure Home shows after a run: the measure follows the folders as
    /// the guest writes to them, with no reload of the guest.
    @Test func theMeasureFollowsTheDataAsItGrows() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await storage.create(Guest.fresh(on: host))
        #expect(storage.measuredUsedBytes() == 0)
        let file = storage.locations.dataFolder.appendingPathComponent("blob")
        let handle = try { () -> FileHandle in
            try FileManager.default.createDirectory(at: storage.locations.dataFolder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file.path, contents: Data(repeating: 1, count: 1 << 20))
            return try FileHandle(forWritingTo: file)
        }()
        defer { try? handle.close() }
        let first = storage.measuredUsedBytes()
        #expect(first >= 1 << 20 && first < 4 << 20)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 2, count: 8 << 20))
        try handle.synchronize()
        let second = storage.measuredUsedBytes()
        #expect(second >= first + (8 << 20))
    }

    /// The plan is the first start until the runtime has made the data
    /// folder, and an erased and recreated guest is back to it.
    @Test func theFirstStartLastsUntilTheDataFolderExistsAndAnEraseReturnsToIt() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = try await storage.create(Guest.fresh(on: host))
        #expect(storage.startPlan() == .firstStart)
        // The first start is prepared and under way; the runtime makes the
        // folders and Android sets itself up.
        try await storage.prepareStart(guest)
        #expect(storage.startPlan() == .firstStart)
        try storage.files.writeData("android data")
        #expect(storage.startPlan() == .normal)
        // The plan lasts across a clean shutdown and a new process.
        try storage.bootCompleted()
        try storage.completeRun()
        #expect(storage.startPlan() == .normal)

        try await storage.erase()
        _ = try await storage.create(Guest.fresh(on: host))
        #expect(storage.startPlan() == .firstStart)
    }

    @Test func eraseDeletesTheDataTheRecordAndTheChoicesSoNoGuestIsLeft() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        var guest = Guest.fresh(on: host)
        guest.cores = 3
        let created = try await storage.create(guest)
        try storage.files.writeData("android data")
        try storage.files.writeMetadata("metadata")
        // The copies an update left are erased with the rest, an earlier
        // layout's data disk and its copy too.
        let manager = FileManager.default
        let copies = [InstanceFiles.snapshotPrefix + "r2", InstanceFiles.metadataSnapshotPrefix + "r2"]
            .map { storage.locations.directory.appendingPathComponent($0) }
        for copy in copies { try manager.createDirectory(at: copy, withIntermediateDirectories: true) }
        let disks = [InstanceFiles.legacyDataDisk, InstanceFiles.legacyDiskSnapshotPrefix + "r1"]
            .map { storage.locations.directory.appendingPathComponent($0) }
        for disk in disks { try Data(repeating: 2, count: 4096).write(to: disk) }
        #expect(try storage.load()?.cores == 3 && created.cores == 3)

        try await storage.erase()
        #expect(!manager.fileExists(atPath: storage.locations.dataFolder.path))
        #expect(!manager.fileExists(atPath: storage.locations.metadataFolder.path))
        #expect(!manager.fileExists(atPath: storage.locations.settings.path))
        #expect(!manager.fileExists(atPath: storage.locations.instance.path))
        for leftover in copies + disks { #expect(!manager.fileExists(atPath: leftover.path), "\(leftover.lastPathComponent)") }
        // The next launch finds no guest, so it shows the first-launch screen,
        // and a guest set up afterwards starts from the defaults.
        #expect(try storage.load() == nil)
        #expect(storage.startPlan() == .firstStart)
        let next = try await storage.create(Guest.fresh(on: host))
        #expect(next.cores == host.processorCount)
    }

    @Test func aGuestWhoseDataFolderWentAwayStartsAfresh() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        let created = try await storage.create(Guest.fresh(on: host))
        try await storage.prepareStart(created)
        try storage.files.writeData("android data")
        try storage.files.writeMetadata("metadata")
        try storage.completeRun()
        #expect(storage.startPlan() == .normal)
        // Data that is gone is no data: the start is a new installation's, and
        // the metadata left without it goes.
        try FileManager.default.removeItem(at: storage.locations.dataFolder)
        #expect(storage.startPlan() == .firstStart)
        try await storage.prepareStart(created)
        #expect(!FileManager.default.fileExists(atPath: storage.locations.metadataFolder.path))
        #expect(storage.files.firstBootPending)
    }

    @Test func anUpdateSnapshotsTheFoldersAndARestorePutsThemBack() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        let created = try await storage.create(Guest.fresh(on: host))
        try await storage.prepareStart(created)
        try storage.files.writeMetadata("metadata")
        let folder = storage.locations.dataFolder
        let packages = folder.appendingPathComponent("system/packages.xml")
        try manager.createDirectory(at: packages.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("guest data".utf8).write(to: packages)
        #expect(setxattr(folder.path, "com.kernarium.guest.stat", "stat", 4, 0, XATTR_NOFOLLOW) == 0)

        let newer = TwoDiskStorage(
            locations: storage.locations, release: releaseIdentity("20261101-los24-r5", build: 200),
            releaseDirectory: storage.releaseDirectory
        )
        try await newer.prepareStart(created)
        let saved = storage.locations.directory.appendingPathComponent("data.pre-20261101-los24-r5")
        #expect(try String(contentsOf: saved.appendingPathComponent("system/packages.xml"), encoding: .utf8) == "guest data")
        #expect(getxattr(saved.path, "com.kernarium.guest.stat", nil, 0, 0, XATTR_NOFOLLOW) == 4)
        let savedMetadata = storage.locations.directory.appendingPathComponent("metadata.pre-20261101-los24-r5")
        #expect(manager.fileExists(atPath: savedMetadata.path))

        try Data("damaged".utf8).write(to: packages)
        try storage.files.writeMetadata("damaged")
        try newer.restoreUpdate()
        #expect(try String(contentsOf: packages, encoding: .utf8) == "guest data")
        #expect(storage.files.readMetadata() == "metadata")
        #expect(!manager.fileExists(atPath: saved.path) && !manager.fileExists(atPath: savedMetadata.path))
    }

    /// The serial number and eth0 address the runtime keeps beside the data
    /// folder, and the Bluetooth address and salt it keeps in the file beside
    /// those, belong to the installation: a start and a clean shutdown leave
    /// them, and an erase deletes them, and what a cut-short write of either
    /// left, so that the next installation has values of its own (the content
    /// is synthetic).
    @Test func theInstallationIdentityLastsUntilTheGuestIsErased() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = try await storage.create(Guest.fresh(on: host))
        let content = Data(#"{"ethernet_mac": "02:aa:bb:cc:dd:ee", "schema": 1, "serialno": "0123456789abcdef"}"#.utf8)
        let bluetoothContent = Data(
            (#"{"bluetooth_address": "0a:51:62:73:84:95", "bluetooth_salt": ""#
                + String(repeating: "ab", count: 32)
                + #"", "schema": 1, "serialno": "0123456789abcdef"}"#).utf8)
        let directory = storage.locations.directory
        let identity = directory.appendingPathComponent(InstanceFiles.identityFile)
        let bluetooth = directory.appendingPathComponent(InstanceFiles.bluetoothFile)
        let leftovers = [
            directory.appendingPathComponent(InstanceFiles.identityFile + ".tmp-77"),
            directory.appendingPathComponent(InstanceFiles.bluetoothFile + ".tmp-78-0a1b2c3d"),
        ]
        try storage.files.writeData("android data")
        try content.write(to: identity)
        try bluetoothContent.write(to: bluetooth)

        try await storage.prepareStart(guest)
        try storage.save(guest)
        try storage.bootCompleted()
        try storage.completeRun()
        #expect(try Data(contentsOf: identity) == content)
        #expect(try Data(contentsOf: bluetooth) == bluetoothContent)

        for leftover in leftovers { try Data("half".utf8).write(to: leftover) }
        try await storage.erase()
        for gone in [identity, bluetooth] + leftovers {
            #expect(!FileManager.default.fileExists(atPath: gone.path), "\(gone.lastPathComponent)")
        }
    }

    /// A link that points nowhere at the name of an identity file is still there, and an
    /// erase takes it out with the rest: it is the installation's, and the next one must not
    /// find a name that something else could follow.
    @Test func eraseAlsoRemovesALinkThatPointsNowhereWhereTheIdentityFilesGo() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await storage.create(Guest.fresh(on: host))
        let directory = storage.locations.directory
        let links = [
            directory.appendingPathComponent(InstanceFiles.bluetoothFile),
            directory.appendingPathComponent(InstanceFiles.bluetoothFile + ".tmp-5-0a1b2c3d"),
            directory.appendingPathComponent(InstanceFiles.identityFile + ".tmp-6"),
        ]
        for link in links {
            try FileManager.default.createSymbolicLink(
                at: link, withDestinationURL: root.appendingPathComponent("not-there"))
        }
        try await storage.erase()
        for link in links {
            #expect((try? FileManager.default.attributesOfItem(atPath: link.path)) == nil, "\(link.lastPathComponent)")
        }
    }

    @Test func eraseWithNoGuestChangesNothing() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        try await storage.erase()
        #expect(try storage.load() == nil)
    }

    @Test func aGuestOfTheFirstReleaseIsErasedLikeAnyOtherAndItsImageGoes() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = storage.locations.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The first release kept one image and an instance.json of schema 0.
        try Data(count: 4096).write(to: directory.appendingPathComponent("guest.img"))
        try Data(#"{"schema": 0, "data_layout": "single-image"}"#.utf8).write(to: storage.locations.instance)
        #expect(throws: InstanceError.self) { try storage.completeRun() }
        await #expect(throws: InstanceError.self) { try await storage.prepareStart(Guest.fresh(on: host)) }

        try await storage.erase()
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("guest.img").path))
        #expect(try InstanceFiles(directory: directory).readState() == nil)
        // A guest set up afterwards records the current release.
        _ = try await storage.create(Guest.fresh(on: host))
        #expect(try InstanceFiles(directory: directory).readState()?.releaseID == "20261031-los24-r4")
    }

    @Test func startingAppliesTheUpdateRules() async throws {
        let (first, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = try await first.create(Guest.fresh(on: host))
        // The first start finds no data and keeps the new instance; the
        // runtime then makes the folders.
        try await first.prepareStart(guest)
        try first.files.writeData("android data")
        try await first.prepareStart(guest)
        try first.completeRun()
        #expect(try InstanceFiles(directory: first.locations.directory).readState()?.lastCompleted != nil)

        // A newer release snapshots the data first.
        let newer = TwoDiskStorage(
            locations: first.locations, release: releaseIdentity("20261102-los24-r5", build: 200, sha: String(repeating: "b", count: 64)),
            releaseDirectory: first.releaseDirectory
        )
        try await newer.prepareStart(guest)
        #expect(FileManager.default.fileExists(atPath: InstanceFiles(directory: first.locations.directory).dataSnapshot(for: "20261102-los24-r5").path))
        // Until it completes, a start tries the update again, and the older
        // release is refused.
        try await newer.prepareStart(guest)
        #expect(newer.startPlan() == .unfinishedUpdate(to: "20261102-los24-r5", canRetry: true, canRestore: true))
        try newer.completeRun()
        await #expect(throws: InstanceError.self) { try await first.prepareStart(guest) }
    }

    @Test func startTriesAnUnfinishedUpdateAgainAndRestoreOnlyPutsTheDataBack() async throws {
        let (first, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = try await first.create(Guest.fresh(on: host))
        try await first.prepareStart(guest)
        try first.files.writeData("android data")
        try first.completeRun()

        let newer = TwoDiskStorage(
            locations: first.locations, release: releaseIdentity("20261102-los24-r5", build: 200, sha: String(repeating: "b", count: 64)),
            releaseDirectory: first.releaseDirectory
        )
        #expect(newer.startPlan() == .update(from: "20261031-los24-r4", to: "20261102-los24-r5"))
        try await newer.prepareStart(guest)
        // The update's start never completed; Android wrote to the data.
        try first.files.writeData("android data, upgraded")
        #expect(newer.startPlan() == .unfinishedUpdate(to: "20261102-los24-r5", canRetry: true, canRestore: true))

        // Start tries it again, keeping the snapshot and the data as they are.
        try await newer.prepareStart(guest)
        #expect(first.files.readData() == "android data, upgraded")
        #expect(newer.startPlan() == .unfinishedUpdate(to: "20261102-los24-r5", canRetry: true, canRestore: true))

        // Restore puts back the data the update started from and nothing
        // more: no snapshot, no pending update, the update waiting to start.
        try newer.restoreUpdate()
        #expect(first.files.readData() == "android data")
        #expect(newer.startPlan() == .update(from: "20261031-los24-r4", to: "20261102-los24-r5"))
        #expect(!FileManager.default.fileExists(atPath: InstanceFiles(directory: first.locations.directory).dataSnapshot(for: "20261102-los24-r5").path))
        // Nothing is left to restore, and the next start updates afresh.
        #expect(throws: InstanceError.self) { try newer.restoreUpdate() }
        try await newer.prepareStart(guest)
        #expect(newer.startPlan() == .unfinishedUpdate(to: "20261102-los24-r5", canRetry: true, canRestore: true))

        // Completing ends it.
        try newer.completeRun()
        #expect(newer.startPlan() == .normal)
    }

    @Test func erasingIsTheWayOutOfARefusal() async throws {
        let (first, root) = try makeStorage(release: releaseIdentity("20261102-los24-r5", build: 200))
        defer { try? FileManager.default.removeItem(at: root) }
        let guest = try await first.create(Guest.fresh(on: host))
        try await first.prepareStart(guest)
        try first.files.writeData("android data")
        try first.completeRun()

        let older = TwoDiskStorage(
            locations: first.locations, release: releaseIdentity("20261031-los24-r4", build: 100),
            releaseDirectory: first.releaseDirectory
        )
        #expect(older.startPlan() == .blocked(.olderAndroid))
        await #expect(throws: InstanceError.self) { try await older.prepareStart(guest) }
        try await older.erase()
        #expect(older.startPlan() == .firstStart)
        let again = try await older.create(guest)
        try await older.prepareStart(again)
    }

    @Test func theGuestIsExcludedFromBackupsUnlessTheUserAsks() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        var guest = try await storage.create(Guest.fresh(on: host))
        try storage.files.writeData("android data")
        try storage.files.writeMetadata("metadata")

        // A URL caches the resource values it has read, so each read starts
        // from the path. macOS applies a cleared flag through the backup
        // service, so it reads back a moment after the call returns; the
        // wait is bounded.
        func excluded(_ url: URL) throws -> Bool? {
            try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        }
        func settles(_ url: URL, to value: Bool) throws -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while try excluded(url) != value {
                if Date() > deadline { return false }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return true
        }
        try storage.save(guest)
        let paths = [
            storage.locations.directory, storage.locations.dataFolder, storage.locations.metadataFolder,
            storage.locations.settings, storage.locations.instance,
        ]
        for url in paths {
            #expect(try settles(url, to: true), "\(url.lastPathComponent)")
        }

        guest.includeInBackups = true
        try storage.save(guest)
        for url in paths {
            #expect(try settles(url, to: false), "\(url.lastPathComponent)")
        }
    }
}

struct DiskPathTests {
    @Test func theRuntimesKernelArgumentRefusesWhatItCannotCarry() {
        #expect(DiskPath.isUsable("/private/var/containers/Bundle/Application/0E1F-2A/Andarium.app/andarium-system/guest/system.img"))
        #expect(!DiskPath.isUsable(""))
        #expect(!DiskPath.isUsable("/Library/Application Support/andarium-system/guest/system.img"))
        for refused in ["/a\tb", "/a\nb", "/a,b", "/a:b", "/a\"b", "/caf\u{e0}/system.img"] {
            #expect(!DiskPath.isUsable(refused), "\(refused.debugDescription)")
        }
    }

    /// The guest's folders are shared with darwinfs, not named in a kernel
    /// argument: any path will do.
    @Test func aGuestMayLiveAtAPathWithASpace() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-core-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Application Support").appendingPathComponent("Guest")
        let storage = TwoDiskStorage(
            locations: GuestLocations(directory: directory), release: releaseIdentity(),
            releaseDirectory: root.appendingPathComponent("andarium-system")
        )
        let guest = try await storage.create(Guest.fresh(on: host))
        try await storage.prepareStart(guest)
        try await storage.erase()
    }

    @Test func theReleaseDirectoryNeedsAUsablePathToo() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-core-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let release = root.appendingPathComponent("Andarium 2.app/andarium-system")
        let storage = TwoDiskStorage(
            locations: GuestLocations(directory: root.appendingPathComponent("Guest")), release: releaseIdentity(),
            releaseDirectory: release
        )
        await #expect(throws: StorageError.unusableDiskPath(release.path)) { try await storage.create(Guest.fresh(on: host)) }
    }
}

// Android's shared storage as host files: a new guest takes the folder on
// any volume, keeps that choice, and takes the folder's files with it when
// erased; a guest stored before the choice existed keeps them in /data.
struct SharedStorageTests {
    private func makeShared() throws -> (TwoDiskStorage, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("andarium-core-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = TwoDiskStorage(
            locations: GuestLocations(
                directory: root.appendingPathComponent("Guest"),
                sharedStorage: root.appendingPathComponent("Documents")),
            release: releaseIdentity(), releaseDirectory: root.appendingPathComponent("andarium-system")
        )
        return (storage, root)
    }

    @Test func aNewGuestKeepsItsFilesInTheFolder() async throws {
        let (storage, root) = try makeShared()
        defer { try? FileManager.default.removeItem(at: root) }
        let created = try await storage.create(Guest.fresh(on: host))
        let shared = try #require(storage.locations.sharedStorage)
        #expect(created.sharedStorageInFiles)
        #expect(try storage.load()?.sharedStorageInFiles == true)
        #expect(try storage.sharedStoragePath(for: created) == shared.path)
        var earlier = created
        earlier.sharedStorageInFiles = false
        #expect(try storage.sharedStoragePath(for: earlier) == nil)
        // A guest made without the folder keeps its files in /data.
        let (alone, otherRoot) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: otherRoot) }
        #expect(try await alone.create(Guest.fresh(on: host)).sharedStorageInFiles == false)
    }

    @Test func eraseEmptiesTheFolderOnlyOfAGuestThatUsedIt() async throws {
        let (storage, root) = try makeShared()
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = try #require(storage.locations.sharedStorage)
        var guest = try await storage.create(Guest.fresh(on: host))
        let photo = shared.appendingPathComponent("DCIM/a.jpg")
        try FileManager.default.createDirectory(at: photo.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: photo)
        guest.sharedStorageInFiles = false
        try storage.save(guest)
        try await storage.erase()
        #expect(FileManager.default.fileExists(atPath: photo.path))
        guest.sharedStorageInFiles = true
        try storage.save(guest)
        try await storage.erase()
        #expect(!FileManager.default.fileExists(atPath: photo.path))
        #expect(FileManager.default.fileExists(atPath: shared.path))
    }

    @Test func aGuestStoredBeforeTheChoiceKeepsItsFilesInData() throws {
        let stored = #"{"capacityGiB":8,"cores":4,"includeInBackups":false,"memoryMiB":4096,"microphone":false}"#
        let guest = try JSONDecoder().decode(Guest.self, from: Data(stored.utf8))
        #expect(!guest.sharedStorageInFiles)
        // The choice of /data in a folder that an earlier version stored is
        // no choice any more: every guest keeps it there.
        let folder = #"{"capacityGiB":8,"cores":4,"dataInFolder":true,"includeInBackups":false,"memoryMiB":4096,"microphone":false,"sharedStorageInFiles":true}"#
        #expect(try JSONDecoder().decode(Guest.self, from: Data(folder.utf8)).sharedStorageInFiles)
    }
}

/// A launch where no size can start (`MemoryPolicy.hasRoom`) shows a memory of
/// zero for that run alone: the guest it saves does not replace the size the
/// person had, so that a later launch with room starts from that size, or from
/// the default where none was ever kept, and not from the least size.
struct NoRoomMemoryIsNotKeptTests {
    private let none = MemoryPolicy(
        processorCount: 6, bound: { _ in 0 }, defaultMemory: { _ in 0 }, safeMemory: { _ in 0 },
        graphicsMemory: { _, _ in 1000 })
    private let room = MemoryPolicy(maximumsMiB: [4096, 4096, 4096, 4096, 4096, 4096])

    private func device(_ memory: MemoryPolicy) -> HostDevice {
        HostDevice(name: "iPad", processorCount: 6, memory: memory, freeStorageBytes: 40_000_000_000)
    }

    @Test func aLaunchWithNoRoomDoesNotReplaceTheSizeThePersonHad() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await storage.create(Guest(cores: 4, memoryMiB: 3072))
        let shown = LaunchOverrides().applied(to: try #require(try storage.load()), on: device(none))
        #expect(shown.memoryMiB == 0)
        // The run's end saves the guest it shows.
        try storage.save(shown)
        #expect(try #require(try storage.load()).memoryMiB == 3072)
        // Every other choice is saved as it is.
        var changed = shown
        changed.cores = 2
        try storage.save(changed)
        let reread = try #require(try storage.load())
        #expect(reread.cores == 2 && reread.memoryMiB == 3072)
        let later = LaunchOverrides().applied(to: reread, on: device(room))
        #expect(later.memoryMiB == 3072)
    }

    /// A record that cannot be read, or decoded, is not "nothing stored": the
    /// save of a memory of zero fails with the error and the record stays as it
    /// is, for the size in it is the person's.
    @Test func aRecordThatCannotBeReadIsNotReplacedByTheZeroOfALaunchWithNoRoom() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await storage.create(Guest(cores: 4, memoryMiB: 3072))
        let file = storage.locations.settings
        let shown = LaunchOverrides().applied(to: try #require(try storage.load()), on: device(none))
        #expect(shown.memoryMiB == 0)

        // Denied.
        let record = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try storage.save(shown) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try Data(contentsOf: file) == record)
        #expect(try #require(try storage.load()).memoryMiB == 3072)

        // Not a record.
        let garbage = Data("{ not a record".utf8)
        try garbage.write(to: file)
        #expect(throws: (any Error).self) { try storage.save(shown) }
        #expect(try Data(contentsOf: file) == garbage)

        // A size to keep needs no reading, and is saved as it is.
        try storage.save(Guest(cores: 4, memoryMiB: 2048))
        #expect(try #require(try storage.load()).memoryMiB == 2048)
    }

    @Test func aGuestSetUpWithNoRoomTakesTheDefaultOnceThereIsRoom() async throws {
        let (storage, root) = try makeStorage()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await storage.create(Guest.fresh(on: device(none)))
        let stored = try #require(try storage.load())
        let later = LaunchOverrides().applied(to: stored, on: device(room))
        let wanted = room.defaultMemoryMiB(vCPUs: later.cores)
        #expect(wanted > Limits.minimumMemoryMiB)
        #expect(later.memoryMiB == wanted)
    }
}
