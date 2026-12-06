// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

/// A release's KernelSU record, the start it asks for, the runtime's record of
/// a KernelSU boot, and the root state, which keeps nothing of the manager.
struct KernelSUReleaseTests {
    private func manifest(_ root: Any?) throws -> Data {
        var object: [String: Any] = ["schema_version": 9, "release_id": "r1"]
        if let root { object["root"] = root }
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func theEmptyKernelSURecordSaysTheKernelHasKernelSU() throws {
        let data = try manifest(["kernelsu": [:] as [String: Any]])
        #expect(KernelSURelease(manifest: data) == KernelSURelease())
        // It is no Magisk root, and a release folder carries it whatever files are there.
        #expect(RootRelease(manifest: data) == nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(ReleaseRoot.carried(in: folder, manifest: data) == .kernelSU(KernelSURelease()))
        #expect(ReleaseRoot.carried(in: folder, manifest: data)?.kind == .kernelSU)
    }

    @Test func aRecordThisReaderDoesNotAcceptIsNoRoot() throws {
        for root in [
            // The record of releases before seeds, which named a preloaded manager.
            ["kernelsu": ["manager_package": "com.resukisu.resukisu", "manager_path": "/product/app/x.apk"]],
            ["kernelsu": ["anything": 1]] as [String: Any],
            ["kernelsu": [] as [Any]] as [String: Any],
            ["kernelsu": [:] as [String: Any], "apk": [:] as [String: Any]],
            [:] as [String: Any],
        ] {
            #expect(KernelSURelease(manifest: try manifest(root)) == nil, "\(root)")
        }
        #expect(KernelSURelease(manifest: try manifest(nil)) == nil)
        #expect(KernelSURelease(manifest: Data("not json".utf8)) == nil)
    }
}

struct KernelSUStartTests {
    private func guest(on: Bool, attention: RootState.Attention? = nil) -> Guest {
        var guest = Guest(cores: 2, memoryMiB: 2048)
        guest.root.on = on
        guest.root.attention = attention
        return guest
    }

    @Test func theSwitchAndThePauseDecideTheStart() {
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .kernelSU) == .on)
        #expect(guest(on: false).rootStart(mode: .normal, releaseRoot: .kernelSU) == .off)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: nil) == .off)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .kernelSU, withoutRootOnce: true) == .off)
        #expect(guest(on: true, attention: .failedStart).rootStart(mode: .normal, releaseRoot: .kernelSU) == .off)
    }

    @Test func safeModeIsKernelSUsAndOpenWhilePaused() {
        let paused = guest(on: true, attention: .failedStart)
        #expect(paused.rootStart(mode: .normal, releaseRoot: .kernelSU, safeModeOnce: true) == .safe)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .kernelSU, safeModeOnce: true) == .safe)
        // Magisk has none, and root off has none.
        #expect(paused.rootStart(mode: .normal, releaseRoot: .magisk, safeModeOnce: true) == .off)
        #expect(guest(on: true).rootStart(mode: .normal, releaseRoot: .magisk, safeModeOnce: true) == .on)
        #expect(guest(on: false).rootStart(mode: .normal, releaseRoot: .kernelSU, safeModeOnce: true) == .off)
    }

    @Test func theStateKeepsNothingOfTheManager() throws {
        var state = RootState()
        state.setOn(true)
        state.startSafeMode = true
        let encoded = try JSONEncoder().encode(state)
        let keys = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any]).keys
        #expect(!keys.contains { $0.hasPrefix("manager") })
        let decoded = try JSONDecoder().decode(RootState.self, from: encoded)
        #expect(decoded.on && !decoded.startSafeMode)
        // A state an earlier application saved with the manager's bookkeeping
        // reads, without it.
        let older = try JSONDecoder().decode(
            RootState.self, from: Data(#"{"on":true,"managerOpened":true,"managerHidden":true}"#.utf8))
        #expect(older.on)
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(older)) as? [String: Any]
        #expect(saved?.keys.contains { $0.hasPrefix("manager") } == false)
    }
}

struct KernelSUSessionRecordTests {
    private func record(_ kernelSU: String?, end: String = "guest-panic", ramdisk: String = "stock") throws -> SessionRecord {
        var text = "uml-session 8\nstate ended\nend \(end)\nstatus 0\npid 1\nboot unfinished\nrestarts 0\nramdisk \(ramdisk)\n"
        if let kernelSU { text += "kernelsu \(kernelSU)\n" }
        return try #require(SessionRecord(text: text))
    }

    @Test func theRecordNamesTheSwitchABootStated() throws {
        #expect(try record("on").kernelSU == .on)
        #expect(try record("safe").kernelSU == .safe)
        #expect(try record("off").kernelSU == .off)
        #expect(try record(nil).kernelSU == nil)
        #expect(try record("sideways").kernelSU == nil)
        #expect(try record("on").bootedRooted)
        #expect(try record("safe").bootedRooted)
        #expect(!(try record("off").bootedRooted))
        #expect(!(try record(nil).bootedRooted))
        #expect(try record(nil, ramdisk: "root").bootedRooted)
    }

    @Test func aKernelSUStartThatEndedBeforeAndroidBootedIsAFailedStart() throws {
        #expect(RootFallbackRule.endedBeforeBoot(try record("on")))
        #expect(RootFallbackRule.endedBeforeBoot(try record("safe")))
        #expect(!RootFallbackRule.endedBeforeBoot(try record("off")))
        #expect(!RootFallbackRule.endedBeforeBoot(try record(nil)))
        #expect(!RootFallbackRule.endedBeforeBoot(try record("on", end: "stopped")))
    }

    @Test func theReportSaysKernelSUsOwnLines() {
        var state = RootState()
        state.setOn(true)
        let release = KernelSURelease()
        let text = RootReport.text(state: state, release: nil, kernelSU: release, lastKernelSU: .safe)
        #expect(text.contains("root switch: on"))
        #expect(text.contains("last start's KernelSU switch: safe"))
        #expect(text.contains("the release carries root: KernelSU\n"))
        #expect(!text.contains("manager"))
        #expect(!text.contains("Magisk"))
        #expect(RootReport.text(state: RootState(), release: nil, kernelSU: release).contains("switch: unknown"))
    }
}
