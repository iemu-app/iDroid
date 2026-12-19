// SPDX-License-Identifier: GPL-2.0-or-later
import AndariumCore
import AndariumCoreTestSupport
import Foundation
import Testing
@testable import Andarium

/// The model's resolution: what the guest draws at, what is kept, and what
/// Home states of it.
@MainActor
struct ResolutionModelTests {
    private let host = HostDevice(
        name: "iPad", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096]), freeStorageBytes: 40_000_000_000
    )
    /// An iPhone 18 Pro's screen, which a normal session's guest covers.
    private let phone = CGSize(width: 402, height: 874)

    private func model(native: Double = 3, limit: UInt64 = 0) -> AppModel {
        let system = SystemInfo(
            version: "17", release: "r2", kernel: "Linux 6.18",
            architecture: "arm64, 4 KiB pages", appVersion: "1"
        )
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host, system: system, capabilities: .device,
            createRequirementBytes: 1
        )
        model.screenNativeScale = native
        model.memoryLimitBytes = limit
        return model
    }

    @Test func nothingIsKeptUntilThePersonChooses() {
        let model = model()
        #expect(model.chosenScale == nil)
        #expect(model.displayOptions == DisplayOptions())
        // A launch that states the resolution (a harness) is not a choice.
        model.launchScale = .factor(1.5)
        #expect(model.displayOptions == DisplayOptions())
    }

    @Test func aChoiceOnHomeIsKeptWhateverItIs() {
        let model = model()
        model.chooseResolution(.factor(0.75))
        #expect(model.resolution == .factor(0.75))
        #expect(model.displayOptions == DisplayOptions(chosenScale: .factor(0.75)))
        model.chooseResolution(.native)
        #expect(model.resolution == .native)
        #expect(model.displayOptions == DisplayOptions(chosenScale: .native))
        model.chooseResolution(.factor(1.5))
        #expect(model.displayOptions == DisplayOptions(chosenScale: .factor(1.5)))
    }

    @Test func aKeptChoiceBeatsTheDefaultOnTheNextLaunch() {
        // A Mac (no limit) has native by default, and a kept half still wins.
        let kept = model(limit: 0)
        kept.chosenScale = .factor(1.5)
        #expect(kept.resolution == .factor(1.5))
        let small = model(limit: 2867 << 20)
        small.chosenScale = .native
        #expect(small.resolution == .native)
    }

    @Test func aPersonWhoNeverChoseGetsTheDeviceDefault() {
        // Native where the limit is above 4 GiB or there is none.
        #expect(model(native: 3, limit: 8 << 30).resolution == .native)
        #expect(model(native: 3, limit: 0).resolution == .native)
        #expect(model(native: 3, limit: (4 << 30) + 1).resolution == .native)
        // Half of native at 4 GiB and under: an iPad mini 6, 2.0 native, held to 2,867 MiB.
        #expect(model(native: 2, limit: 2867 << 20).resolution == .factor(1))
        #expect(model(native: 3, limit: 4 << 30).resolution == .factor(1.5))
    }

    @Test func theDefaultStatesTheDensityItIsNamedFor() throws {
        let high = model(native: 3, limit: 8 << 30)
        high.displayPointsDidChange(phone)
        let native = try #require(high.resolutionLayout)
        #expect((native.width, native.height, native.dotsPerInch) == (1206, 2622, 480))
        let low = model(native: 3, limit: 2867 << 20)
        low.displayPointsDidChange(phone)
        let half = try #require(low.resolutionLayout)
        #expect((half.width, half.height, half.dotsPerInch) == (603, 1311, 240))
    }

    @Test func theLaunchStatesTheResolutionWithoutKeepingIt() {
        let model = model(native: 3, limit: 8 << 30)
        model.chosenScale = .factor(1.5)
        model.launchScale = .factor(0.75)
        #expect(model.resolution == .factor(0.75))
        #expect(model.displayOptionsToKeep == nil)
        // What the person chose stays what is stored.
        #expect(model.displayOptions == DisplayOptions(chosenScale: .factor(1.5)))
        model.launchScale = nil
        #expect(model.resolution == .factor(1.5))
        #expect(model.displayOptionsToKeep == DisplayOptions(chosenScale: .factor(1.5)))
    }

    @Test func aNumberThatIsNoChoiceOfThisScreenGoesToTheNearestChoice() {
        // An earlier version's 2.5 on a 2.0 screen is native, its 1.5 there
        // the lower of the two choices as near (half).
        let model = model(native: 2)
        model.chosenScale = .factor(2.5)
        #expect(model.resolution == .native)
        model.launchScale = .factor(1.5)
        #expect(model.resolution == .factor(1))
        // The stored number stays as it was chosen.
        #expect(model.displayOptions == DisplayOptions(chosenScale: .factor(2.5)))
    }

    @Test func homeStatesTheResolutionTheGuestWillGet() throws {
        let model = model(native: 3)
        #expect(model.resolutionLayout == nil)
        model.displayPointsDidChange(phone)
        model.chosenScale = .native
        let native = try #require(model.resolutionLayout)
        #expect((native.width, native.height, native.dotsPerInch) == (1206, 2622, 480))
        model.chooseResolution(.factor(1.5))
        let half = try #require(model.resolutionLayout)
        #expect((half.width, half.height, half.dotsPerInch) == (603, 1311, 240))
        // Each choice's own layout.
        let all = (0..<model.resolutionChoices.count).compactMap { model.resolutionLayout(at: $0)?.width }
        #expect(all == [301, 603, 1206])
        #expect(model.resolutionLayout(at: 0)?.dotsPerInch == 120)
    }

    @Test func theStatedResolutionFollowsTheWindowAsItResizes() throws {
        let model = model(native: 2)
        model.chosenScale = .native
        model.displayPointsDidChange(CGSize(width: 834, height: 1210))
        #expect(try #require(model.resolutionLayout).width == 1668)
        model.displayPointsDidChange(CGSize(width: 600, height: 800))
        let window = try #require(model.resolutionLayout)
        #expect((window.width, window.height) == (1200, 1600))
    }

    @Test func theShapeAndroidIsToldOfFollowsTheTableAndTheChoice() {
        let model = model(native: 3)
        model.hardwareModel = "iPhone19,2"
        model.chosenScale = .native
        #expect(model.displayCutoutArgument(isMac: false)?.hasPrefix("1206x2622/T") == true)
        model.chosenScale = .factor(1.5)
        #expect(model.displayCutoutArgument(isMac: false)?.hasPrefix("603x1311/T") == true)
        // A Mac's window has none.
        #expect(model.displayCutoutArgument(isMac: true) == nil)
        // Nor has a device the table does not know before the window is read.
        model.hardwareModel = "iPad99,1"
        #expect(model.displayCutoutArgument(isMac: false) == nil)
    }

    @Test func aReleaseWithTheEdgesHelperIsToldTheShapeByTheHelperAlone() {
        let model = model(native: 3)
        model.hardwareModel = "iPhone19,2"
        model.chosenScale = .native
        #expect(model.displayCutoutArgument(isMac: false) != nil)
        model.system.displayEdges = 1
        #expect(model.displayCutoutArgument(isMac: false) == nil)
    }

    @Test func thePreviewStatesAScreenAndADisplayTheWindowDoesNotOverride() {
        let model = model(native: 3)
        model.statedNativeScale = 2.3
        model.statedDisplayPoints = phone
        model.screenDidChange(nativeScale: 3)
        model.displayPointsDidChange(CGSize(width: 834, height: 1190))
        #expect(model.screenNativeScale == 2.3)
        #expect(model.displayPoints == phone)
    }
}
