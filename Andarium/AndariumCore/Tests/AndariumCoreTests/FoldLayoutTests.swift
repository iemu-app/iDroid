// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The layout on the folding iPhone's displays (`FoldLayout.swift`), one test per
// pose and rotation of the Spread design. The readings are what the iPhone Duo
// Simulator reports in each pose (iOS 27.2): the cover 466 x 678 with the
// strip its camera keeps, the inner display 951 x 669 held upright (the fold
// down its middle) and 669 x 951 turned (the fold across it), the system's
// fold band 40 points wide with its margins, active while the device is bent
// and inactive flat.

/// The display and its pose, as the system reports them.
private enum Pose {
    case cover
    case coverLeadingStrip
    case upright(bent: Bool)
    case turned(bent: Bool)
}

private func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x, y: y, width: w, height: h)
}

/// A reading in a pose, with the status bar shown (Home) or hidden (the
/// session). The cover keeps its strip either way.
private func reading(_ pose: Pose, statusBarHidden: Bool = true) -> FoldReading {
    switch pose {
    case .cover:
        // The camera, and the system's block at the strip's top once the status
        // bar is hidden; shown, the block is taller.
        return FoldReading(
            window: rect(0, 0, 466, 678), safeArea: rect(0, 0, 382, 644), hinge: .closed,
            occlusions: [rect(399.7, 29.3, 37, 37), statusBarHidden ? rect(382, 0, 84, 82) : rect(382, 0, 84, 174)])
    case .coverLeadingStrip:
        // The cover turned to landscape, where the camera is on the leading side.
        return FoldReading(
            window: rect(0, 0, 678, 466), safeArea: rect(84, 0, 594, 432), hinge: .closed,
            occlusions: [rect(29.3, 29.3, 37, 37), rect(0, 0, 84, 82)])
    case .upright(let bent):
        return FoldReading(
            window: rect(0, 0, 951, 669), safeArea: statusBarHidden ? rect(0, 0, 951, 635) : rect(0, 0, 867, 635),
            hinge: bent ? .partiallyOpen : .fullyOpen,
            division: .init(frame: rect(455.5, 0, 40, 669), isActive: bent),
            occlusions: statusBarHidden ? [] : [rect(867, 0, 84, 124)])
    case .turned(let bent):
        return FoldReading(
            window: rect(0, 0, 669, 951), safeArea: statusBarHidden ? rect(0, 0, 669, 917) : rect(0, 82, 669, 835),
            hinge: bent ? .partiallyOpen : .fullyOpen,
            division: .init(frame: rect(0, 455.5, 669, 40), isActive: bent),
            occlusions: statusBarHidden ? [] : [rect(525, 0, 144, 82)])
    }
}

private let plainPhone = FoldReading.plain(window: rect(0, 0, 402, 874), safeArea: rect(0, 62, 402, 778))
private let plainPad = FoldReading.plain(window: rect(0, 0, 834, 1194), safeArea: rect(0, 24, 834, 1146))

struct FoldPoseTests {
    @Test func aDisplayThatReportsNoHingeIsPlain() {
        #expect(plainPhone.pose == .plain)
        #expect(plainPad.pose == .plain)
        #expect(!plainPhone.pose.folds)
        #expect(SessionPlan(plainPhone) == nil)
        #expect(SessionPlan(plainPad) == nil)
        #expect(FoldHalves(plainPhone) == nil)
        #expect(HomePages(plainPhone, frame: plainPhone.safeArea) == nil)
        #expect(FoldSheet.detentHeight(plainPhone) == nil)
    }

    @Test func onlyTheInnerDisplayBentAtTheFoldIsPlacedAroundTheHinge() {
        // The one decision: flat, upright or turned, every screen is laid out
        // as on an iPad; the cover and a display with no hinge have no spread.
        #expect(reading(.upright(bent: true)).pose.spreads)
        #expect(reading(.turned(bent: true)).pose.spreads)
        #expect(!reading(.upright(bent: false)).pose.spreads)
        #expect(!reading(.turned(bent: false)).pose.spreads)
        #expect(!reading(.cover).pose.spreads)
        #expect(!reading(.coverLeadingStrip).pose.spreads)
        #expect(!plainPhone.pose.spreads)
        #expect(!plainPad.pose.spreads)
    }

    @Test func flatTheInnerDisplayHasNoHingeAwareLayoutAtAllAsOnAnIPad() throws {
        // Every layout that is decided from the hinge answers as it does on a
        // display with no hinge, in both holding directions.
        for pose in [Pose.upright(bent: false), .turned(bent: false)] {
            let read = reading(pose, statusBarHidden: false)
            #expect(HomePages(read, frame: read.safeArea) == nil, "\(pose)")
            #expect(FoldSheet.detentHeight(read) == nil, "\(pose)")
            let session = reading(pose)
            let plan = try #require(SessionPlan(session))
            #expect(plan.keys == .edge && plan.guest == session.window, "\(pose)")
            #expect(plan.hud == session.sessionSafeArea, "\(pose)")
            #expect(FoldHalves(read) == nil, "\(pose)")
        }
        // Bent, the same asks answer with the fold.
        for pose in [Pose.upright(bent: true), .turned(bent: true)] {
            let read = reading(pose, statusBarHidden: false)
            #expect(HomePages(read, frame: read.safeArea) != nil, "\(pose)")
            #expect(FoldHalves(read) != nil, "\(pose)")
        }
        #expect(FoldSheet.detentHeight(reading(.turned(bent: true))) != nil)
        // The cover and a display with no hinge have no halves either.
        #expect(FoldHalves(reading(.cover)) == nil)
        #expect(FoldHalves(plainPad) == nil)
    }

    @Test func theCoverIsAHingeWithNoFoldBand() {
        #expect(reading(.cover).pose == .cover)
        #expect(reading(.coverLeadingStrip).pose == .cover)
        #expect(!reading(.cover).pose.isInner)
    }

    @Test func theInnerDisplayIsToldByItsFoldBandWhateverTheHingeStatusSays() {
        #expect(reading(.upright(bent: true)).pose == .upright(bent: true))
        #expect(reading(.upright(bent: false)).pose == .upright(bent: false))
        #expect(reading(.turned(bent: true)).pose == .turned(bent: true))
        #expect(reading(.turned(bent: false)).pose == .turned(bent: false))
        var odd = reading(.upright(bent: true))
        odd.hinge = .closed
        #expect(odd.pose == .upright(bent: true))
        for pose in [FoldPose.upright(bent: true), .upright(bent: false), .turned(bent: true), .turned(bent: false)] {
            #expect(pose.isInner && pose.folds)
        }
    }

    @Test func aBandWiderThanTallRunsAcrossAndOneTallerThanWideDown() {
        #expect(reading(.upright(bent: true)).division!.frame.height > reading(.upright(bent: true)).division!.frame.width)
        #expect(reading(.turned(bent: true)).division!.frame.width > reading(.turned(bent: true)).division!.frame.height)
    }

    @Test func theSessionsSafeAreaKeepsTheHomeIndicatorAndLosesTheStatusBar() {
        // Home and the session read different safe areas in the same pose, and
        // the next start's display must be the session's.
        for pose in [Pose.upright(bent: true), .upright(bent: false), .turned(bent: true), .turned(bent: false)] {
            let home = reading(pose, statusBarHidden: false)
            let session = reading(pose, statusBarHidden: true)
            #expect(home.safeArea != session.safeArea)
            #expect(home.sessionSafeArea == session.safeArea)
            #expect(session.sessionSafeArea == session.safeArea)
        }
        #expect(reading(.upright(bent: true)).sessionSafeArea == rect(0, 0, 951, 635))
        #expect(reading(.turned(bent: true)).sessionSafeArea == rect(0, 0, 669, 917))
    }

    @Test func theCoversSessionSafeAreaKeepsTheCamerasStrip() {
        #expect(reading(.cover).sessionSafeArea == rect(0, 0, 382, 644))
        #expect(reading(.cover, statusBarHidden: false).sessionSafeArea == rect(0, 0, 382, 644))
    }
}

struct SessionPlanTests {
    /// A session's plan, or with `coversScreen` false that of a guest that
    /// does not cover the screen.
    private func plan(_ pose: Pose, statusBarHidden: Bool = true, coversScreen: Bool = true) throws -> SessionPlan {
        try #require(SessionPlan(reading(pose, statusBarHidden: statusBarHidden), coversScreen: coversScreen))
    }

    // MARK: Cover

    @Test func aNormalSessionCoversTheWholeCoverWithTheKeysOnItsEdge() throws {
        let plan = try plan(.cover)
        #expect(plan.guest == rect(0, 0, 466, 678))
        #expect(plan.keys == .edge)
        // The statistics and the notices keep beside the camera's strip.
        #expect(plan.hud == rect(0, 0, 382, 644))
        #expect(try self.plan(.coverLeadingStrip).guest == rect(0, 0, 678, 466))
    }

    @Test func recoveryOnTheCoverKeepsAPhoneAndPutsTheKeysInTheStrip() throws {
        let plan = try plan(.cover, coversScreen: false)
        #expect(plan.guest == rect(0, 0, 382, 644))
        // The strip below the system's block at its top, to the home
        // indicator's edge: 84 x 558 points, as the design draws it.
        #expect(plan.keys == .rail(rect(382, 86, 84, 558)))
        // Notices hang from the guest's top.
        #expect(plan.hud == plan.guest)
    }

    @Test func theRailStartsBelowWhateverTheSystemKeepsAtTheStripsTop() throws {
        // With the status bar shown the system's block is 174 points tall.
        let plan = try plan(.cover, statusBarHidden: false, coversScreen: false)
        #expect(plan.keys == .rail(rect(382, 178, 84, 466)))
        #expect(plan.guest == rect(0, 0, 382, 644))
    }

    @Test func aStripOnTheLeadingSideHoldsTheRailThere() throws {
        let plan = try plan(.coverLeadingStrip, coversScreen: false)
        #expect(plan.guest == rect(84, 0, 594, 432))
        #expect(plan.keys == .rail(rect(0, 86, 84, 346)))
    }

    @Test func aCoverWithNoStripHasNoRail() throws {
        var bare = reading(.cover)
        bare.safeArea = bare.window
        bare.occlusions = []
        let plan = try #require(SessionPlan(bare, coversScreen: false))
        #expect(plan.guest == bare.window)
        #expect(plan.keys == .edge)
    }

    // MARK: Inner, upright

    @Test(arguments: [true, false])
    func heldUprightTheGuestSpansBothHalvesBentOrFlat(bent: Bool) throws {
        let plan = try plan(.upright(bent: bent))
        #expect(plan.guest == rect(0, 0, 951, 669))
        #expect(plan.keys == .edge)
        // A guest that does not cover the screen keeps above the home indicator.
        #expect(try self.plan(.upright(bent: bent), coversScreen: false).guest == rect(0, 0, 951, 635))
    }

    @Test func heldUprightTheStatisticsHangFromTheTrailingHalfWhileBentAndFromTheTopWhenFlat() throws {
        // Bent, beside the keys and clear of the fold's band and its margins;
        // flat, from the top of the display as on an iPad.
        #expect(try plan(.upright(bent: true)).hud == rect(495.5, 0, 455.5, 635))
        #expect(try plan(.upright(bent: false)).hud == rect(0, 0, 951, 635))
    }

    @Test func bendingTheHingeHeldUprightNeverResizesTheGuest() throws {
        #expect(try plan(.upright(bent: true)).guest == plan(.upright(bent: false)).guest)
        #expect(!SessionPlan.resizesGuest(from: try plan(.upright(bent: true)), to: try plan(.upright(bent: false))))
    }

    @Test func theUprightPlanIsTheSameWhenHomeReadItWithTheStatusBarShown() throws {
        #expect(try plan(.upright(bent: true), statusBarHidden: false) == plan(.upright(bent: true)))
    }

    // MARK: Inner, turned

    @Test func turnedAndFlatTheSessionIsLaidOutAsOnAnIPad() throws {
        let plan = try plan(.turned(bent: false))
        #expect(plan.guest == rect(0, 0, 669, 951))
        #expect(plan.keys == .edge)
        #expect(plan.hud == rect(0, 0, 669, 917))
    }

    @Test func standingTheGuestIsTheUpperHalfAndTheLowerHalfIsTheDeck() throws {
        let plan = try plan(.turned(bent: true))
        #expect(plan.guest == rect(0, 0, 669, 455.5))
        #expect(plan.keys == .deck(rect(0, 495.5, 669, 421.5)))
        #expect(plan.hud == rect(0, 495.5, 669, 421.5))
        #expect(try self.plan(.turned(bent: true), coversScreen: false) == plan)
    }

    // MARK: What stays clear of the fold

    @Test func whileBentNothingOfAndariumsOnTheInnerDisplayTouchesTheFoldBand() throws {
        for pose in [Pose.upright(bent: true), .turned(bent: true)] {
            let reading = reading(pose)
            let band = try #require(reading.division).frame
            let plan = try #require(SessionPlan(reading))
            // The statistics and the notices.
            #expect(!plan.hud.intersects(band), "\(pose)")
            // The deck, and the guest above it when standing.
            if case .deck(let deck) = plan.keys {
                #expect(!deck.intersects(band), "\(pose)")
                #expect(!plan.guest.intersects(band), "\(pose)")
            }
        }
    }

    @Test func flatNothingOfTheSessionIsPlacedByTheFoldAsOnAnIPad() throws {
        for pose in [Pose.upright(bent: false), .turned(bent: false)] {
            let reading = reading(pose)
            let plan = try #require(SessionPlan(reading))
            #expect(plan.keys == .edge, "\(pose)")
            #expect(plan.guest == reading.window, "\(pose)")
            #expect(plan.hud == reading.sessionSafeArea, "\(pose)")
        }
    }

    // MARK: Which changes resize Android

    @Test func theGuestIsResizedWhereItsShapeChangesAndNowhereElse() throws {
        let cover = try plan(.cover)
        let upBook = try plan(.upright(bent: true))
        let upFlat = try plan(.upright(bent: false))
        let turnedFlat = try plan(.turned(bent: false))
        let standing = try plan(.turned(bent: true))
        // The fold and the unfold.
        #expect(SessionPlan.resizesGuest(from: cover, to: upBook))
        #expect(SessionPlan.resizesGuest(from: upFlat, to: cover))
        #expect(SessionPlan.resizesGuest(from: cover, to: turnedFlat))
        #expect(SessionPlan.resizesGuest(from: standing, to: cover))
        // Held upright the hinge moves nothing.
        #expect(!SessionPlan.resizesGuest(from: upBook, to: upFlat))
        #expect(!SessionPlan.resizesGuest(from: upFlat, to: upBook))
        // The turn.
        #expect(SessionPlan.resizesGuest(from: upBook, to: standing))
        #expect(SessionPlan.resizesGuest(from: upFlat, to: turnedFlat))
        // Standing and flat, turned: the one hinge move that resizes Android.
        #expect(SessionPlan.resizesGuest(from: turnedFlat, to: standing))
        #expect(SessionPlan.resizesGuest(from: standing, to: turnedFlat))
        // The same shape again.
        #expect(!SessionPlan.resizesGuest(from: cover, to: cover))
        #expect(!SessionPlan.resizesGuest(from: standing, to: standing))
        // A display that does not fold is not part of a transition.
        #expect(!SessionPlan.resizesGuest(from: nil, to: nil))
        #expect(SessionPlan.resizesGuest(from: nil, to: cover))
    }

    @Test func theGuestsSizeInEachPoseIsWhatAndroidIsToldAt160DotsAPoint() throws {
        // Android sees the whole cover (466 x 678), and the inner display
        // whole, 951 x 669 or 669 x 951, or its upper half while standing.
        #expect(try plan(.cover).guest.size == CGSize(width: 466, height: 678))
        #expect(try plan(.upright(bent: true)).guest.size == CGSize(width: 951, height: 669))
        #expect(try plan(.turned(bent: false)).guest.size == CGSize(width: 669, height: 951))
        #expect(try plan(.turned(bent: true)).guest.size == CGSize(width: 669, height: 455.5))
    }
}

struct FoldScreensTests {
    @Test func homeHasOnePageEachSideOfTheFoldUprightWhileBent() throws {
        // Home lays out in the window less the status bar's safe area.
        let reading = reading(.upright(bent: true), statusBarHidden: false)
        let pages = try #require(HomePages(reading, frame: reading.safeArea))
        #expect(pages.upright)
        #expect(pages.first == 455.5)
        #expect(pages.gap == 40)
        #expect(pages.second == 371.5)
        #expect(pages == HomePages(reading, frame: reading.safeArea))
    }

    @Test func homeHasAnUpperAndALowerPageTurnedWhileBent() throws {
        let reading = reading(.turned(bent: true), statusBarHidden: false)
        let pages = try #require(HomePages(reading, frame: reading.safeArea))
        #expect(!pages.upright)
        #expect(pages.first == 373.5)
        #expect(pages.gap == 40)
        #expect(pages.second == 421.5)
    }

    @Test func flatHomeIsLaidOutAsOnAnIPadInBothDirections() {
        for pose in [Pose.upright(bent: false), .turned(bent: false)] {
            let reading = reading(pose, statusBarHidden: false)
            #expect(HomePages(reading, frame: reading.safeArea) == nil, "\(pose)")
        }
    }

    @Test func homeKeepsItsColumnOnTheCoverAndOnADisplayThatDoesNotFold() {
        let cover = reading(.cover, statusBarHidden: false)
        #expect(HomePages(cover, frame: cover.safeArea) == nil)
        #expect(HomePages(plainPad, frame: plainPad.safeArea) == nil)
    }

    @Test func aPageTooSmallIsNoPage() {
        let reading = reading(.upright(bent: true), statusBarHidden: false)
        #expect(HomePages(reading, frame: rect(0, 0, 560, 635)) == nil)
    }

    @Test func overlaysSitOnTheHalfWhereTheSystemPutsItsAlertsWhileBent() throws {
        // Leading when upright, lower when turned.
        let upright = try #require(FoldHalves(reading(.upright(bent: true), statusBarHidden: false)))
        #expect(upright.card == rect(0, 0, 455.5, 635))
        #expect(upright.second == rect(495.5, 0, 371.5, 635))
        let turned = try #require(FoldHalves(reading(.turned(bent: true), statusBarHidden: false)))
        #expect(turned.card == rect(0, 495.5, 669, 421.5))
        #expect(turned.first == rect(0, 82, 669, 373.5))
    }

    @Test func aBentCardIsNeverPaddedOutward() throws {
        let book = try #require(FoldHalves(reading(.upright(bent: true), statusBarHidden: false)))
        // A navigation bar takes the top 60 points of the space: a view keeps
        // to its area, and is never padded outward.
        let space = CGRect(x: 0, y: 60, width: 867, height: 575)
        #expect(book.insets(for: .card, in: space).trailing == space.maxX - book.card.maxX)
        let around = book.insets(for: .boot, in: space)
        #expect(around.top >= 0 && around.leading >= 0 && around.bottom >= 0 && around.trailing >= 0)
        // A space of the half's own leaves no padding.
        #expect(book.insets(for: .card, in: book.card) == FoldInsets())
    }

    @Test func theBootSitsOnTheUpperHalfWhenStandingAndOnTheAlertsHalfWhileBentUpright() throws {
        let standing = try #require(FoldHalves(reading(.turned(bent: true), statusBarHidden: false)))
        #expect(standing.area(for: .boot) == rect(0, 82, 669, 373.5))
        #expect(standing.area(for: .boot) == standing.first)
        let book = try #require(FoldHalves(reading(.upright(bent: true), statusBarHidden: false)))
        #expect(book.area(for: .boot) == book.card)
    }

    @Test func aCardKeepsTheHalfWhereTheSystemPutsItsAlertsWhileBent() throws {
        for pose in [Pose.upright(bent: true), .turned(bent: true)] {
            let halves = try #require(FoldHalves(reading(pose, statusBarHidden: false)))
            #expect(halves.area(for: .card) == halves.card)
        }
    }

    @Test func noPlaceOfAScreenCrossesTheFoldBandWhileBent() throws {
        for pose in [Pose.upright(bent: true), .turned(bent: true)] {
            let read = reading(pose, statusBarHidden: false)
            let band = try #require(read.division?.frame)
            let halves = try #require(FoldHalves(read))
            for screen in [FoldScreen.card, .boot] {
                #expect(!halves.area(for: screen).intersects(band), "\(screen) bent \(pose)")
            }
        }
    }

    @Test func theFileBrowsersImportIsInTheToolbarOnTheCoverAlone() {
        #expect(FoldPose.cover.importIsInToolbar)
        for pose in [FoldPose.plain, .upright(bent: true), .upright(bent: false), .turned(bent: true), .turned(bent: false)] {
            #expect(!pose.importIsInToolbar)
        }
    }

    @Test func aSheetTurnedAndBentRisesToTwelvePointsBelowTheFoldAndStops() {
        for hidden in [true, false] {
            let reading = reading(.turned(bent: true), statusBarHidden: hidden)
            // The safe area ends at 917 whether or not the status bar shows.
            #expect(FoldSheet.detentHeight(reading) == 917 - 495.5 - 12)
        }
    }

    @Test func aSheetKeepsTheSystemsPlacementOnTheCoverUprightAndWhileFlat() {
        #expect(FoldSheet.detentHeight(reading(.cover)) == nil)
        #expect(FoldSheet.detentHeight(reading(.upright(bent: true))) == nil)
        #expect(FoldSheet.detentHeight(reading(.upright(bent: false))) == nil)
        #expect(FoldSheet.detentHeight(reading(.turned(bent: false))) == nil)
    }

    @Test func aSheetNeverShrinksBelowTwoHundredPoints() {
        var small = reading(.turned(bent: true))
        small.safeArea = rect(0, 0, 669, 600)
        #expect(FoldSheet.detentHeight(small) == 200)
    }
}

struct FoldRotationTests {
    @Test func theInnerDisplayTurnsAsAnIPadDoesAndTheCoverAsAnIPhoneDoes() {
        // An iPad turns.
        #expect(FoldPose.plain.interfaceRotates(idiomIsPhone: false))
        // An iPhone does not, and neither does the cover.
        #expect(!FoldPose.plain.interfaceRotates(idiomIsPhone: true))
        #expect(!FoldPose.cover.interfaceRotates(idiomIsPhone: true))
        // The inner display turns in every pose, though the device is a phone.
        for pose in [FoldPose.upright(bent: true), .upright(bent: false), .turned(bent: true), .turned(bent: false)] {
            #expect(pose.interfaceRotates(idiomIsPhone: true), "\(pose)")
        }
    }

    @Test func theHostDrivesTheGuestInASessionOnTheInnerDisplayAndNotOnTheCover() {
        let sessionPhases: [Phase] = [.booting(.normal), .running(.normal)]
        for phase in sessionPhases {
            let inner = SessionOrientationPolicy(
                phase: phase, interfaceRotates: FoldPose.upright(bent: true).interfaceRotates(idiomIsPhone: true))
            #expect(inner.hostDrivesGuestRotation, "\(phase)")
            let cover = SessionOrientationPolicy(
                phase: phase, interfaceRotates: FoldPose.cover.interfaceRotates(idiomIsPhone: true))
            #expect(!cover.hostDrivesGuestRotation, "\(phase)")
        }
        for phase in [Phase.home, .failed] {
            let inner = SessionOrientationPolicy(
                phase: phase, interfaceRotates: FoldPose.turned(bent: false).interfaceRotates(idiomIsPhone: true))
            #expect(!inner.hostDrivesGuestRotation, "\(phase)")
        }
    }

    @Test func movingBetweenTheCoverAndTheInnerDisplayIsAChangeTheSceneRootActsOn() {
        final class Token {}
        let scene = Token(), driver = Token()
        func inputs(rotates: Bool) -> SceneUpdateInputs {
            SceneUpdateInputs(
                scene: ObjectIdentifier(scene), driver: ObjectIdentifier(driver),
                sceneSize: CGSize(width: 466, height: 678), screenSize: CGSize(width: 466, height: 678),
                interfaceOrientation: 1, phase: .running(.normal), interfaceRotates: rotates)
        }
        #expect(inputs(rotates: true) != inputs(rotates: false))
        #expect(inputs(rotates: true) == inputs(rotates: true))
    }
}

/// The side keys, the statistics and the notices of a session on a folding display: Andarium's own pieces keep
/// to the session's safe area whatever the guest takes, and the cover's closed keys, where the guest covers the
/// whole cover, the camera's column included, sit on the display's own edge below the camera, not in an open
/// column over Android's content.
struct SessionPlanKeysTests {
    private let poses: [Pose] = [
        .cover, .coverLeadingStrip, .upright(bent: true), .upright(bent: false), .turned(bent: true), .turned(bent: false),
    ]

    /// Whatever the guest takes, Andarium's own pieces keep to the session's safe area: the strip the home
    /// indicator keeps and the rounded corners are the guest's alone. Only the cover's rail, beside a guest that
    /// does not cover the screen, in the strip its camera keeps, is outside it by design.
    @Test(arguments: [true, false])
    func theControlsKeepToTheSessionsSafeAreaWhateverTheGuestTakes(coversScreen: Bool) throws {
        for pose in poses {
            for statusBarHidden in [true, false] {
                let read = reading(pose, statusBarHidden: statusBarHidden)
                let plan = try #require(SessionPlan(read, coversScreen: coversScreen))
                let safe = read.sessionSafeArea
                let why = "\(pose), covers the screen \(coversScreen), status bar hidden \(statusBarHidden)"
                #expect(safe.contains(plan.controls), "\(why): the controls \(plan.controls) are not in \(safe)")
                #expect(plan.controls.contains(plan.hud), "\(why): the hud \(plan.hud) is not in the controls")
                if case .deck(let deck) = plan.keys {
                    #expect(plan.controls.contains(deck), "\(why): the deck \(deck) is not in the controls")
                }
                // The guest takes at least what the controls do on an edge, never less.
                if plan.keys == .edge { #expect(plan.guest.contains(plan.controls), "\(why)") }
                // An always-open column is never over the guest: it is beside it, in the strip.
                if case .rail(let rail) = plan.keys {
                    #expect(plan.guest.intersection(rail).isEmpty, "\(why): the rail \(rail) is over the guest \(plan.guest)")
                }
            }
        }
    }

    /// Where the guest covers the cover, the statistics and the notices are laid out as the inner display and an
    /// iPhone lay them out: on the safe area, which keeps the camera's strip, the rounded corners and the home
    /// indicator's strip out of them, and where a guest that does not cover the screen has them too. The keys
    /// keep to a frame of their own (`SessionPlan.keysFrame`, below).
    @Test func theStatisticsAndTheNoticesKeepClearOfTheCameraAndTheStrip() throws {
        for pose in [Pose.cover, .coverLeadingStrip] {
            for statusBarHidden in [true, false] {
                let read = reading(pose, statusBarHidden: statusBarHidden)
                let plan = try #require(SessionPlan(read, coversScreen: true))
                let why = "\(pose), status bar hidden \(statusBarHidden)"
                #expect(plan.keys == .edge, "\(why)")
                let safe = read.sessionSafeArea
                #expect(plan.controls == safe && plan.hud == safe, "\(why)")
                #expect(plan.guest.contains(plan.controls), "\(why)")
                for piece in [plan.controls, plan.hud] {
                    #expect(safe.contains(piece), "\(why): \(piece) is not in the safe area \(safe)")
                    for occlusion in read.occlusions {
                        #expect(!piece.intersects(occlusion), "\(why): \(piece) meets what the system keeps at \(occlusion)")
                    }
                }
                let phone = try #require(SessionPlan(read, coversScreen: false))
                #expect(plan.hud == phone.hud, "\(why)")
            }
        }
    }

    /// The display's rounded shape: whether `point` is on the display and not cut off by a corner.
    private func isOnTheDisplay(_ point: CGPoint, window: CGRect, radii: (tl: CGFloat, tr: CGFloat, bl: CGFloat, br: CGFloat)) -> Bool {
        guard point.x >= window.minX, point.x <= window.maxX, point.y >= window.minY, point.y <= window.maxY else { return false }
        // Each corner: the centre of its arc, and which way is outward from it.
        let corners: [(centre: CGPoint, radius: CGFloat, outward: CGPoint)] = [
            (CGPoint(x: window.minX + radii.tl, y: window.minY + radii.tl), radii.tl, CGPoint(x: -1, y: -1)),
            (CGPoint(x: window.maxX - radii.tr, y: window.minY + radii.tr), radii.tr, CGPoint(x: 1, y: -1)),
            (CGPoint(x: window.minX + radii.bl, y: window.maxY - radii.bl), radii.bl, CGPoint(x: -1, y: 1)),
            (CGPoint(x: window.maxX - radii.br, y: window.maxY - radii.br), radii.br, CGPoint(x: 1, y: 1)),
        ]
        for corner in corners {
            let beyondTheCentre = (point.x - corner.centre.x) * corner.outward.x > 0 && (point.y - corner.centre.y) * corner.outward.y > 0
            if beyondTheCentre, hypot(point.x - corner.centre.x, point.y - corner.centre.y) > corner.radius { return false }
        }
        return true
    }

    /// What the Simulator reports of the cover's corners.
    private let coverRadii = (tl: CGFloat(8), tr: CGFloat(59), bl: CGFloat(8), br: CGFloat(59))

    /// The closed keys of the cover where the guest covers it, the camera's column too, sit on the edge the
    /// display ends in, as an iPhone's do, and not on the safe area's, which is inside the guest, in the middle of what
    /// is seen: the touch frame touches the display's edge at every place along it, on either edge, clear of
    /// the camera and the block the system keeps beside it, and of the rounded corners (the glass, which is
    /// inset from the edge by `ClosedKeysPlacement.edgeInset`), and is the size it is everywhere else. By
    /// default they are as far down as an iPhone's, 0.32 of the safe area.
    @Test func theClosedKeysTouchTheEdgeTheDisplayEndsInWhereTheGuestCoversTheCover() throws {
        for statusBarHidden in [true, false] {
            let read = reading(.cover, statusBarHidden: statusBarHidden)
            let plan = try #require(SessionPlan(read, coversScreen: true))
            let safe = read.sessionSafeArea
            #expect(plan.keys == .edge)
            #expect(read.window.contains(plan.keysFrame) && plan.guest.contains(plan.keysFrame))
            #expect(plan.keysFrame.minX == read.window.minX && plan.keysFrame.maxX == read.window.maxX, "the whole width")
            #expect(plan.keysFrame.minY == safe.minY && plan.keysFrame.maxY == safe.maxY, "the safe area's height")
            // The camera's block is cleared, with the gap the strip's column keeps below it.
            let block = read.occlusions.map(\.maxY).max() ?? 0
            #expect(plan.keysClearance == block + SessionPlan.railTopGap - safe.minY, "status bar hidden \(statusBarHidden)")
            let height = plan.keysFrame.height
            let fractions = ClosedKeysPlacement.fractions(inHeight: height, clearance: plan.keysClearance)
            let swept = Array(stride(from: CGFloat(0), through: 1, by: 0.05)) + [fractions.lowerBound, fractions.upperBound]
            for leading in [false, true] {
                for fraction in swept {
                    let local = ClosedKeysPlacement.frame(
                        in: plan.keysFrame.size, leading: leading, fraction: fraction, clearance: plan.keysClearance)
                    let frame = local.offsetBy(dx: plan.keysFrame.minX, dy: plan.keysFrame.minY)
                    let why = "\(leading ? "leading" : "trailing") edge, \(fraction) of the way down, status bar hidden \(statusBarHidden): \(frame)"
                    #expect(leading ? frame.minX == read.window.minX : frame.maxX == read.window.maxX, "not on the display's edge: \(why)")
                    #expect(frame.size == ClosedKeysPlacement.size, "\(why)")
                    #expect(plan.keysFrame.contains(frame), "\(why)")
                    for occlusion in read.occlusions {
                        #expect(!frame.intersects(occlusion), "under what the system keeps at \(occlusion): \(why)")
                    }
                    let glassX = leading ? frame.minX + ClosedKeysPlacement.edgeInset : frame.maxX - ClosedKeysPlacement.edgeInset
                    for y in [frame.minY, frame.maxY] {
                        #expect(isOnTheDisplay(CGPoint(x: glassX, y: y), window: read.window, radii: coverRadii), "in a rounded corner: \(why)")
                    }
                }
                // Where a drag or a move leaves the keys they are where the finger is: nothing of the range is clamped away.
                for fraction in [fractions.lowerBound, 0.5, 0.8] {
                    let frame = ClosedKeysPlacement.frame(
                        in: plan.keysFrame.size, leading: leading, fraction: fraction, clearance: plan.keysClearance)
                    #expect(abs(frame.midY - height * fraction) < 0.001, "\(leading), \(fraction): the keys are at \(frame.midY)")
                }
            }
            let initial = ClosedKeysPlacement.frame(
                in: plan.keysFrame.size, leading: false, fraction: ClosedKeysPlacement.initialFraction, clearance: plan.keysClearance)
            // In a session the block is the strip's own and the default is clear of it; with the status bar shown
            // (Home) the keys would start under the taller block and stay below it.
            let defaultY = max(plan.keysClearance + ClosedKeysPlacement.verticalKeep, height * 0.32)
            #expect(abs(initial.midY - defaultY) < 0.001, "the default height is an iPhone's: \(initial)")
            if statusBarHidden { #expect(abs(initial.midY - height * 0.32) < 0.001) }
        }
    }

    /// The open keys come out of the same edge, a group 112 points wide (Android) or 52 (Recovery) beside it,
    /// and never rest on the camera or the block the system keeps beside it, or in a rounded corner, wherever
    /// a drag or VoiceOver's moves took the closed keys they came from. The camera and its block are the
    /// reading's own.
    @Test func theOpenKeysStayClearOfTheCameraAndTheCornersWhereverTheyComeFrom() throws {
        for statusBarHidden in [true, false] {
            let read = reading(.cover, statusBarHidden: statusBarHidden)
            let plan = try #require(SessionPlan(read, coversScreen: true))
            let fractions = ClosedKeysPlacement.fractions(inHeight: plan.keysFrame.height, clearance: plan.keysClearance)
            let swept = Array(stride(from: CGFloat(0), through: 1, by: 0.02)) + [fractions.lowerBound, fractions.upperBound]
            for leading in [false, true] {
                for recovery in [false, true] {
                    for fraction in swept {
                        let local = OpenKeysPlacement.frame(
                            in: plan.keysFrame.size, leading: leading, recovery: recovery, fraction: fraction,
                            clearance: plan.keysClearance)
                        let frame = local.offsetBy(dx: plan.keysFrame.minX, dy: plan.keysFrame.minY)
                        let why = "\(leading ? "leading" : "trailing"), recovery \(recovery), \(fraction), status bar hidden \(statusBarHidden): \(frame)"
                        #expect(frame.size == OpenKeysPlacement.size(recovery: recovery), "\(why)")
                        #expect(read.window.contains(frame), "off the display: \(why)")
                        #expect(
                            leading ? frame.minX == read.window.minX + OpenKeysPlacement.edgeGap
                                : frame.maxX == read.window.maxX - OpenKeysPlacement.edgeGap, "not beside the edge: \(why)")
                        for occlusion in read.occlusions {
                            #expect(!frame.intersects(occlusion), "on what the system keeps at \(occlusion): \(why)")
                        }
                        for corner in [CGPoint(x: frame.minX, y: frame.minY), CGPoint(x: frame.maxX, y: frame.minY),
                            CGPoint(x: frame.minX, y: frame.maxY), CGPoint(x: frame.maxX, y: frame.maxY)] {
                            #expect(isOnTheDisplay(corner, window: read.window, radii: coverRadii), "in a rounded corner: \(why)")
                        }
                    }
                }
            }
        }
    }

    /// The turned cover has its strip on the leading side: the keys touch the display's trailing edge, as they
    /// did, and its leading edge, in the strip, below the camera's block.
    @Test func theTurnedCoversKeysAreOnTheDisplaysOwnEdgesToo() throws {
        let read = reading(.coverLeadingStrip)
        let plan = try #require(SessionPlan(read, coversScreen: true))
        #expect(plan.keysFrame.minX == read.window.minX && plan.keysFrame.maxX == read.window.maxX)
        for leading in [false, true] {
            for fraction in stride(from: CGFloat(0), through: 1, by: 0.05) {
                let size = plan.keysFrame.size
                let closed = ClosedKeysPlacement.frame(in: size, leading: leading, fraction: fraction, clearance: plan.keysClearance)
                    .offsetBy(dx: plan.keysFrame.minX, dy: plan.keysFrame.minY)
                let open = OpenKeysPlacement.frame(in: size, leading: leading, recovery: false, fraction: fraction, clearance: plan.keysClearance)
                    .offsetBy(dx: plan.keysFrame.minX, dy: plan.keysFrame.minY)
                #expect(leading ? closed.minX == read.window.minX : closed.maxX == read.window.maxX, "\(closed)")
                for frame in [closed, open] {
                    #expect(read.window.contains(frame))
                    for occlusion in read.occlusions { #expect(!frame.intersects(occlusion), "\(frame) is in \(occlusion)") }
                }
            }
        }
    }

    /// Nothing else moves: the frame of the keys is the controls' wherever the guest does not cover the cover,
    /// with no clearance, on every pose.
    @Test func theKeysFrameIsTheControlsExceptOnTheCoverWhereTheGuestCoversIt() throws {
        for pose in poses {
            for statusBarHidden in [true, false] {
                let read = reading(pose, statusBarHidden: statusBarHidden)
                for coversScreen in [false, true] {
                    let plan = try #require(SessionPlan(read, coversScreen: coversScreen))
                    let why = "\(pose), covers the screen \(coversScreen), status bar hidden \(statusBarHidden)"
                    var onTheCover = false
                    switch pose {
                    case .cover, .coverLeadingStrip: onTheCover = true
                    default: break
                    }
                    if onTheCover && coversScreen {
                        #expect(plan.keysFrame != plan.controls && plan.keysClearance > 0, "\(why)")
                    } else {
                        #expect(plan.keysFrame == plan.controls && plan.keysClearance == 0, "\(why)")
                    }
                }
            }
        }
    }

    /// An iPhone's, an iPad's and the inner display's keys, which keep no clearance, are placed as they always
    /// were: the closed ones on the frame's own edge, centred 18 points inside it, `fraction` of the way down,
    /// 70 points from its top and its foot at the least; the open ones 8 points from the edge, centred 118
    /// points from the top and the foot at the least; a drag between 0.1 and 0.9 of the height.
    @Test func theKeysSitOnTheirFramesEdgeAsTheyAlwaysDid() {
        for size in [CGSize(width: 402, height: 874), CGSize(width: 834, height: 1194), CGSize(width: 951, height: 635), CGSize(width: 100, height: 120)] {
            #expect(ClosedKeysPlacement.fractions(inHeight: size.height) == 0.1...0.9)
            for fraction in [CGFloat(0), 0.1, 0.32, 0.5, 0.9, 1] {
                for leading in [false, true] {
                    let closed = ClosedKeysPlacement.frame(in: size, leading: leading, fraction: fraction)
                    #expect(closed.midX == (leading ? 18 : size.width - 18), "\(size), \(leading)")
                    #expect(closed.midY == min(max(70, size.height * fraction), size.height - 70), "\(size), \(fraction)")
                    #expect(closed.size == CGSize(width: 36, height: 124))
                    for recovery in [false, true] {
                        let open = OpenKeysPlacement.frame(in: size, leading: leading, recovery: recovery, fraction: fraction)
                        let width: CGFloat = recovery ? 52 : 112
                        #expect(open.midX == (leading ? 8 + width / 2 : size.width - 8 - width / 2), "\(size), \(leading), \(recovery)")
                        #expect(open.midY == min(max(118, size.height * fraction), max(118, size.height - 118)), "\(size), \(fraction)")
                        #expect(open.size == CGSize(width: width, height: 196))
                    }
                }
            }
        }
    }
}
