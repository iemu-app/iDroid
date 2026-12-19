// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation
import Testing

@testable import AndariumCore

/// The screens the application knows by hardware model identifier
/// (`DeviceScreens`), and the fallback for the others.
struct DeviceScreensTests {
    /// Every iPhone with a notch or a Dynamic Island, by model identifier, as the
    /// Simulator's device types and public device specifications list them.
    private static let housed = [
        "iPhone10,3", "iPhone10,6", "iPhone11,2", "iPhone11,4", "iPhone11,6", "iPhone11,8",
        "iPhone12,1", "iPhone12,3", "iPhone12,5",
        "iPhone13,1", "iPhone13,2", "iPhone13,3", "iPhone13,4",
        "iPhone14,2", "iPhone14,3", "iPhone14,4", "iPhone14,5", "iPhone14,7", "iPhone14,8",
        "iPhone15,2", "iPhone15,3", "iPhone15,4", "iPhone15,5",
        "iPhone16,1", "iPhone16,2",
        "iPhone17,1", "iPhone17,2", "iPhone17,3", "iPhone17,4", "iPhone17,5",
        "iPhone18,1", "iPhone18,2", "iPhone18,3", "iPhone18,4", "iPhone18,5",
        "iPhone19,2", "iPhone19,3", "iPhone19,7",
    ]

    @Test func everyIPhoneWithANotchOrAnIslandIsInTheTable() throws {
        for model in Self.housed {
            let screens = DeviceScreens.screens(model: model, reading: nil)
            #expect(screens.count == 1, "\(model)")
            let screen = try #require(screens.first)
            #expect(screen.housing != nil && !screen.interfaceTurns, "\(model)")
        }
        // The table holds no more than these and the folding iPhone.
        #expect(Set(DeviceScreens.table.keys) == Set(Self.housed + ["iPhone19,4"]))
    }

    /// What every housing in the table is: centred at the top, inside the
    /// screen, under the safe area's top, with the home indicator below.
    @Test func everyHousingIsCentredAtTheTopUnderTheSafeArea() throws {
        for model in Self.housed {
            let screen = try #require(DeviceScreens.screens(model: model, reading: nil).first)
            let housing = try #require(screen.housing)
            let frame = housing.frame
            #expect(housing.edge == .top, "\(model)")
            #expect(abs(frame.midX - screen.size.width / 2) < 0.01, "\(model)")
            #expect(frame.minY >= 0 && frame.maxY <= screen.housingInset, "\(model)")
            #expect(frame.width > 90 && frame.width < screen.size.width * 0.7, "\(model)")
            #expect(housing.cornerRadius > 0 && housing.cornerRadius <= frame.height / 2 + 6, "\(model)")
            #expect(screen.homeIndicator == 34, "\(model)")
            #expect(screen.size.height > screen.size.width, "\(model)")
            let corners = screen.corners
            #expect(corners == CornerRadii(corners.topLeft) && corners.topLeft > 30 && corners.topLeft < 70, "\(model)")
        }
    }

    @Test func anIslandIsAPillBelowTheTopAndANotchHangsFromIt() throws {
        // iPhone 17 Pro and 18 Pro: islands 14 points down, the 18 Pro's narrower.
        let seventeen = try #require(DeviceScreens.screens(model: "iPhone18,1", reading: nil).first?.housing)
        #expect(seventeen.frame.minY == 14 && seventeen.frame.width == 125.33)
        #expect(seventeen.cornerRadius == seventeen.frame.height / 2)
        let eighteen = try #require(DeviceScreens.screens(model: "iPhone19,2", reading: nil).first)
        #expect(eighteen.housing?.frame.width == 94.67)
        #expect(eighteen.housingInset == 62 && eighteen.corners == CornerRadii(62))
        // The Air's island is lower, under a taller safe area.
        let air = try #require(DeviceScreens.screens(model: "iPhone18,4", reading: nil).first)
        #expect(air.housing?.frame.minY == 20 && air.housingInset == 68)
        // iPhone 17e: a notch from the top edge.
        let notch = try #require(DeviceScreens.screens(model: "iPhone18,5", reading: nil).first)
        #expect(notch.housing?.frame.minY == 0 && notch.housingInset == 47)
    }

    @Test func theFoldingIPhoneHasItsCoverAndItsInnerDisplay() throws {
        let screens = DeviceScreens.screens(model: "iPhone19,4", reading: nil)
        try #require(screens.count == 2)
        let cover = screens[0]
        #expect(cover.size == CGSize(width: 466, height: 678))
        #expect(cover.housing?.edge == .right && cover.housingInset == 84)
        #expect(!cover.interfaceTurns)
        // The cover's corners are small on the hinge's side.
        #expect(cover.corners == CornerRadii(topLeft: 8, topRight: 59, bottomRight: 59, bottomLeft: 8))
        let inner = screens[1]
        #expect(inner.size == CGSize(width: 669, height: 951))
        #expect(inner.housing == nil && inner.interfaceTurns && inner.homeIndicator == 34)
    }

    @Test func theSimulatorPlaysTheModelItNames() {
        #expect(DeviceScreens.modelIdentifier(machine: "iPhone19,2", environment: [:]) == "iPhone19,2")
        #expect(DeviceScreens.modelIdentifier(
            machine: "arm64", environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone18,4"]) == "iPhone18,4")
        #expect(DeviceScreens.modelIdentifier(machine: "arm64", environment: ["SIMULATOR_MODEL_IDENTIFIER": ""])
            == "arm64")
    }

    // MARK: The fallback

    private func reading(
        _ width: CGFloat, _ height: CGFloat, top: CGFloat, bottom: CGFloat, corner: CGFloat = 0,
        covers: Bool = true, phone: Bool = true
    ) -> ScreenShapeReading {
        ScreenShapeReading(
            screenSize: CGSize(width: width, height: height), coversScreen: covers, topInset: top,
            bottomInset: bottom, cornerRadius: corner, isPhone: phone)
    }

    @Test func anUnknownPhoneWithAnIslandsInsetGetsACentredPill() throws {
        let screen = DeviceScreens.fallback(reading(402, 874, top: 62, bottom: 34, corner: 62))
        let housing = try #require(screen.housing)
        #expect(abs(housing.frame.midX - 201) < 0.01)
        #expect(housing.frame.minY == 14 && housing.frame.size == DeviceScreens.islandSize)
        #expect(screen.housingInset == 62 && screen.homeIndicator == 34 && screen.corners == CornerRadii(62))
        // Near what the table has for the screen of that size.
        let known = try #require(DeviceScreens.screens(model: "iPhone18,1", reading: nil).first?.housing)
        #expect(abs(known.frame.minX - housing.frame.minX) < 1 && abs(known.frame.minY - housing.frame.minY) < 1)
        // A model the table knows takes the table's, whatever was read.
        #expect(DeviceScreens.screens(model: "iPhone18,1", reading: reading(402, 874, top: 1, bottom: 1)).first?.housing
            == known)
        #expect(DeviceScreens.screens(model: "iPhone99,1", reading: reading(402, 874, top: 62, bottom: 34, corner: 62))
            == [screen])
    }

    @Test func anUnknownPhoneWithANotchsInsetGetsACentredNotch() throws {
        let screen = DeviceScreens.fallback(reading(390, 844, top: 47, bottom: 34))
        let housing = try #require(screen.housing)
        #expect(housing.frame.minY == 0 && abs(housing.frame.height - 33.67) < 0.01)
        #expect(abs(housing.frame.midX - 195) < 0.01 && abs(housing.frame.width - 172) < 0.5)
        // The status bar is at least the safe area's height: the cutout reaches it.
        #expect(screen.housingInset == 47)
    }

    @Test func aPhoneWithAHomeButtonHasNoHousingAndNoIndicator() {
        let screen = DeviceScreens.fallback(reading(375, 667, top: 20, bottom: 0))
        #expect(screen.housing == nil && screen.homeIndicator == 0 && screen.corners == .square)
    }

    @Test func anIPadIsUprightWithItsCornersAndIndicatorAndTurns() {
        let landscape = DeviceScreens.fallback(reading(1210, 834, top: 0, bottom: 20, corner: 30, phone: false))
        #expect(landscape.size == CGSize(width: 834, height: 1210))
        #expect(landscape.housing == nil && landscape.homeIndicator == 20 && landscape.corners == CornerRadii(30))
        #expect(landscape.interfaceTurns)
        // A window's corners are the window's, not the screen's.
        let window = DeviceScreens.fallback(reading(834, 1210, top: 0, bottom: 20, corner: 12, covers: false, phone: false))
        #expect(window.corners == .square)
    }

    @Test func nothingReadAndNothingKnownIsNoScreen() {
        #expect(DeviceScreens.screens(model: "iPad99,1", reading: nil).isEmpty)
    }
}

/// The shapes Android is told of (`GuestDisplayCutout`) and their text.
struct GuestDisplayCutoutTests {
    private func shapes(_ model: String, scale: Double, reading: ScreenShapeReading? = nil) -> [GuestScreenShape] {
        GuestDisplayCutout.shapes(of: DeviceScreens.screens(model: model, reading: reading), scale: scale)
    }

    @Test func anIPhone18ProAtNative() throws {
        let shape = try #require(shapes("iPhone19,2", scale: 3).first)
        // The island's span from the top edge to the safe area (62 points), the
        // home indicator's 34 points along the bottom, the island itself and
        // the 62-point corners.
        #expect(shape.text == "1206x2622/T460,0,746,186/B0,2520,1206,2622/H461,42,745,152,55/C186,186,186,186")
        #expect(GuestDisplayCutout.argument([shape]) == shape.text)
    }

    @Test func theShapeFollowsTheChoiceSoOneDpIsOnePoint() throws {
        let half = try #require(shapes("iPhone19,2", scale: 1.5).first)
        #expect(half.text == "603x1311/T230,0,373,93/B0,1260,603,1311/H230,21,373,76,28/C93,93,93,93")
        let quarter = try #require(shapes("iPhone19,2", scale: 0.75).first)
        #expect((quarter.width, quarter.height) == (301, 655))
        // At every choice the status bar's height is the safe area's 62 dp.
        for scale in [0.75, 1.5, 3.0] {
            let shape = try #require(shapes("iPhone19,2", scale: scale).first)
            let top = try #require(shape.top)
            #expect(abs(Double(top.bottom) / scale - 62) < 1.4, "\(scale)")
        }
    }

    @Test func theDisplaySizeIsTheOneTheGuestGetsCoveringTheScreen() throws {
        for model in ["iPhone19,2", "iPhone18,4", "iPhone15,2", "iPhone13,1"] {
            let screen = try #require(DeviceScreens.screens(model: model, reading: nil).first)
            for scale in ResolutionChoices(nativeScale: 3).scales {
                let shape = try #require(GuestDisplayCutout.shapes(of: [screen], scale: scale).first)
                let layout = try #require(GuestDisplayLayout(scale: .factor(scale), points: screen.size, nativeScale: 3))
                #expect((shape.width, shape.height) == (layout.width, layout.height), "\(model) \(scale)")
            }
        }
    }

    @Test func aNotchHangsFromTheTopEdge() throws {
        let shape = try #require(shapes("iPhone14,5", scale: 3).first)
        let housing = try #require(shape.housing)
        #expect(housing.top == 0 && shape.top?.top == 0)
        // The status bar reaches the safe area's 47 points.
        #expect(shape.top?.bottom == 141)
    }

    @Test func theFoldingIPhoneHasTheCoverAndBothShapesOfTheInnerDisplay() throws {
        let all = shapes("iPhone19,4", scale: 3)
        #expect(all.map { "\($0.width)x\($0.height)" } == ["1398x2034", "2007x2853", "2853x2007"])
        // The cover's camera is on the right edge, its strip 84 points wide
        // from the top to the camera's foot.
        let cover = all[0]
        #expect(cover.top == nil)
        #expect(cover.right == GuestScreenShape.Rect(left: 1146, top: 0, right: 1398, bottom: 199))
        #expect(cover.corners == [24, 177, 177, 24])
        // The inner display has no housing; its home indicator is at the bottom
        // whichever way the interface is turned.
        for inner in all[1...] {
            #expect(inner.housing == nil && inner.top == nil && inner.right == nil)
            #expect(inner.bottom == GuestScreenShape.Rect(left: 0, top: inner.height - 102, right: inner.width, bottom: inner.height))
            #expect(inner.corners == [165, 165, 165, 165])
        }
        #expect(GuestDisplayCutout.argument(all)?.components(separatedBy: ";").count == 3)
    }

    @Test func anIPadHasBothShapesWithCornersAndTheIndicatorOnly() throws {
        let reading = ScreenShapeReading(
            screenSize: CGSize(width: 834, height: 1210), coversScreen: true, topInset: 24, bottomInset: 20,
            cornerRadius: 30, isPhone: false)
        let all = shapes("iPad17,1", scale: 2, reading: reading)
        #expect(GuestDisplayCutout.argument(all)
            == "1668x2420/B0,2380,1668,2420/C60,60,60,60;2420x1668/B0,1628,2420,1668/C60,60,60,60")
    }

    @Test func aScreenWithNothingToTellGivesNoArgument() {
        let homeButton = ScreenShapeReading(
            screenSize: CGSize(width: 375, height: 667), coversScreen: true, topInset: 20, bottomInset: 0,
            cornerRadius: 0, isPhone: true)
        #expect(shapes("iPhone99,9", scale: 2, reading: homeButton).isEmpty)
        #expect(GuestDisplayCutout.argument([]) == nil)
        #expect(shapes("iPhone19,2", scale: 0).isEmpty)
        #expect(shapes("iPhone19,2", scale: .nan).isEmpty)
    }

    /// Android's init drops a boot argument whose value has an `=`, and the
    /// kernel splits one at white space: the text has neither, and the runtime
    /// takes it whole.
    @Test func theTextIsOneArgumentOfTheRuntimesAlphabet() throws {
        let allowed = Set("0123456789TBLRHCx,/;")
        var all: [GuestScreenShape] = []
        for model in Array(DeviceScreens.table.keys) {
            for scale in [0.5, 0.75, 1.0, 1.5, 2.0, 3.0] {
                let shapes = shapes(model, scale: scale)
                all += shapes
                let argument = try #require(GuestDisplayCutout.argument(shapes), "\(model)")
                #expect(argument.allSatisfy(allowed.contains), "\(argument)")
                #expect(argument.utf8.count <= GuestDisplayCutout.maximumLength)
            }
        }
        #expect(all.allSatisfy { $0.hasContent })
    }

    @Test func aValueTooLongForTheRuntimeIsNone() {
        let shape = GuestScreenShape(width: 1, height: 1, housingRadius: 0, corners: [1, 1, 1, 1])
        let many = Array(repeating: shape, count: 40)
        #expect(GuestDisplayCutout.argument(many) == nil)
    }

    @Test func everyRectangleIsInsideItsDisplay() {
        for model in Array(DeviceScreens.table.keys) {
            for scale in [0.5, 0.75, 1.5, 3.0] {
                for shape in shapes(model, scale: scale) {
                    for rect in [shape.left, shape.top, shape.right, shape.bottom, shape.housing].compactMap({ $0 }) {
                        #expect(rect.left >= 0 && rect.top >= 0 && rect.right <= shape.width
                            && rect.bottom <= shape.height && rect.right > rect.left && rect.bottom > rect.top,
                            "\(model) \(scale) \(shape.text)")
                    }
                    #expect(shape.corners.allSatisfy { $0 * 2 <= min(shape.width, shape.height) })
                }
            }
        }
    }
}
