// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// An app dragged out of a tablet's dock over the app in front: the frames
// that open it in Android's split screen and say the split's axis, and where
// a drop lands.
struct LauncherDockDropTests {
    private static let maps = LauncherAppKey(
        component: AndroidComponent(identifier: "com.example.maps/com.example.maps.Maps")!, user: 10)

    /// A landscape iPad's screen with the bar's 40 points at its foot and the
    /// dock above it in the middle.
    private static let landscape = LauncherDockDrop(
        screen: CGRect(x: 0, y: 0, width: 1180, height: 820), floor: 780, axis: .leftRight, splits: true,
        slideOver: true, dock: CGRect(x: 390, y: 672, width: 400, height: 96))
    /// The same standing up: Android splits it top and bottom.
    private static let portrait = LauncherDockDrop(
        screen: CGRect(x: 0, y: 0, width: 820, height: 1180), floor: 1140, axis: .topBottom, splits: true,
        slideOver: true, dock: CGRect(x: 210, y: 1032, width: 400, height: 96))

    private func roundTrip(_ message: LauncherMessage) throws -> HostServicesMessage {
        var decoder = HostServicesDecoder()
        let messages = try decoder.feed(try HostServicesMessage.launcher(message).frame())
        return try #require(messages.first)
    }

    private func header(_ message: LauncherMessage) throws -> String {
        let frame = try HostServicesMessage.launcher(message).frame()
        let length = Int(frame[0]) | Int(frame[1]) << 8
        return String(decoding: frame[8..<(8 + length)], as: UTF8.self)
    }

    private func decode(_ header: String) throws -> HostServicesMessage {
        try HostServicesMessage.decode(header: Data(header.utf8), body: Data())
    }

    // MARK: Frames

    @Test func theSplitFramesSurvive() throws {
        let messages: [LauncherMessage] = [
            .splitOpen(Self.maps, position: .first),
            .splitOpen(LauncherAppKey(component: Self.maps.component, user: 0), position: .second),
            .bar(LauncherBar(smallestWidth: 820, kind: .gestures, shown: true, height: 60, split: .leftRight)),
            .bar(LauncherBar(smallestWidth: 820, kind: .buttons, shown: true, height: 96, split: .topBottom)),
        ]
        for message in messages {
            #expect(try roundTrip(message) == .launcher(message))
        }
        #expect(try header(.splitOpen(Self.maps, position: .second))
            == #"{"component":"com.example.maps\/com.example.maps.Maps","position":"second","t":"launcher.split.open","user":10}"#)
        #expect(LauncherMessage.splitOpenCapability == "launcher.split.open")
    }

    @Test func theSplitsAxisIsReadFromTheBarAndAnUnknownOneIsNone() throws {
        let said = try decode(#"{"t":"launcher.bar","sw":820,"kind":"gestures","shown":true,"height":60,"split":"topbottom"}"#)
        #expect(said == .launcher(.bar(LauncherBar(smallestWidth: 820, kind: .gestures, shown: true, height: 60,
                                                     split: .topBottom))))
        // An older guest says none; an axis this side does not know is none.
        for header in [#"{"t":"launcher.bar","sw":820,"kind":"gestures","shown":true,"height":60}"#,
                       #"{"t":"launcher.bar","sw":820,"kind":"gestures","shown":true,"height":60,"split":"diagonal"}"#] {
            guard case let .launcher(.bar(bar)) = try decode(header) else {
                Issue.record("no bar")
                continue
            }
            #expect(bar.split == nil)
        }
        // A bar that says none says nothing of it on the wire.
        #expect(try !header(.bar(LauncherBar(smallestWidth: 820, kind: .none, shown: false, height: 0))).contains("split"))
    }

    @Test func aSplitOpenWithoutAKnownSideOrAppIsRefused() {
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.split.open","component":"com.example.maps/com.example.maps.Maps","user":0}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.split.open","component":"com.example.maps/com.example.maps.Maps","user":0,"position":"left"}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.split.open","user":0,"position":"first"}"#)
        }
    }

    @Test func theAxisIsTheGuestsAndElseFollowsTheScreensShape() {
        #expect(LauncherSplitAxis.of(.topBottom, screen: CGSize(width: 1180, height: 820)) == .topBottom)
        #expect(LauncherSplitAxis.of(.leftRight, screen: CGSize(width: 820, height: 1180)) == .leftRight)
        #expect(LauncherSplitAxis.of(nil, screen: CGSize(width: 1180, height: 820)) == .leftRight)
        #expect(LauncherSplitAxis.of(nil, screen: CGSize(width: 820, height: 1180)) == .topBottom)
    }

    // MARK: Where a drop lands

    @Test func nearASideEdgeTheAppSplitsThereAndOverTheRestItSlidesOver() {
        let drop = Self.landscape
        // The band is 18% of the width: 212 points.
        #expect(drop.target(at: CGPoint(x: 20, y: 400)) == .split(.first))
        #expect(drop.target(at: CGPoint(x: 211, y: 100)) == .split(.first))
        #expect(drop.target(at: CGPoint(x: 1170, y: 400)) == .split(.second))
        #expect(drop.target(at: CGPoint(x: 969, y: 700)) == .split(.second))
        // The top and bottom of a screen split side by side are no split's.
        #expect(drop.target(at: CGPoint(x: 590, y: 10)) == .slideOver(.right))
        #expect(drop.target(at: CGPoint(x: 400, y: 400)) == .slideOver(.left))
        #expect(drop.target(at: CGPoint(x: 600, y: 400)) == .slideOver(.right))
    }

    @Test func standingUpTheTopAndTheBandAboveTheDockSplit() {
        let drop = Self.portrait
        // The band is 18% of the 1140 points above the floor: 205 points.
        #expect(drop.target(at: CGPoint(x: 400, y: 30)) == .split(.first))
        #expect(drop.target(at: CGPoint(x: 10, y: 200)) == .split(.first))
        // The bottom band counts from the dock's top (1032, less the margin).
        #expect(drop.target(at: CGPoint(x: 400, y: 900)) == .split(.second))
        #expect(drop.target(at: CGPoint(x: 400, y: 800)) == .slideOver(.left))
        // Beside the dock and below the floor it is the bottom's still.
        #expect(drop.target(at: CGPoint(x: 100, y: 1100)) == .split(.second))
        #expect(drop.target(at: CGPoint(x: 700, y: 1170)) == .split(.second))
        // The left and right edges of a screen split top and bottom are Slide Over's.
        #expect(drop.target(at: CGPoint(x: 5, y: 600)) == .slideOver(.left))
        #expect(drop.target(at: CGPoint(x: 815, y: 600)) == .slideOver(.right))
    }

    @Test func backOnTheDockNothingHappens() {
        for drop in [Self.landscape, Self.portrait] {
            let dock = drop.dock!
            #expect(drop.target(at: CGPoint(x: dock.midX, y: dock.midY)) == .none)
            #expect(drop.target(at: CGPoint(x: dock.minX - 6, y: dock.minY - 6)) == .none)
        }
        // Just beyond the margin it is the screen's again.
        #expect(Self.landscape.target(at: CGPoint(x: 590, y: 672 - 13)) == .slideOver(.right))
    }

    @Test func aFingerBesideTheGuestsScreenIsAtItsNearestEdge() {
        // Native scale: the guest's screen is a part of the device's.
        let drop = LauncherDockDrop(screen: CGRect(x: 100, y: 50, width: 1000, height: 700), floor: 750,
                                    axis: .leftRight, splits: true, slideOver: true)
        #expect(drop.target(at: CGPoint(x: 40, y: 400)) == .split(.first))
        #expect(drop.target(at: CGPoint(x: 1150, y: 400)) == .split(.second))
        #expect(drop.target(at: CGPoint(x: 600, y: 10)) == .slideOver(.right))
    }

    @Test func whatTheGuestDoesNotOfferIsNotATarget() {
        var drop = Self.landscape
        drop.slideOver = false
        #expect(drop.target(at: CGPoint(x: 20, y: 400)) == .split(.first))
        #expect(drop.target(at: CGPoint(x: 590, y: 400)) == .none)
        drop = Self.landscape
        drop.splits = false
        #expect(drop.target(at: CGPoint(x: 20, y: 400)) == .slideOver(.left))
        #expect(drop.target(at: CGPoint(x: 1170, y: 400)) == .slideOver(.right))
        drop.slideOver = false
        #expect(!drop.offered)
        #expect(drop.target(at: CGPoint(x: 20, y: 400)) == .none)
        // A screen of no size takes nothing.
        let empty = LauncherDockDrop(screen: .zero, floor: 0, axis: .leftRight, splits: true, slideOver: true)
        #expect(empty.target(at: .zero) == .none)
        #expect(empty.preview(of: .split(.first)) == nil)
    }

    @Test func aNarrowScreenSplitsAtLeastAtItsEdgesAndAtMostAtItsMiddle() {
        #expect(LauncherDockDrop.edge(1180) == 1180 * LauncherDockDrop.edgeShare)
        #expect(LauncherDockDrop.edge(300) == LauncherDockDrop.leastEdge)
        #expect(LauncherDockDrop.edge(100) == 50)
    }

    // MARK: What shows while the app is held there

    @Test func theFeedbackIsTheSideTheSplitGivesOrSlideOversPanel() {
        let landscape = Self.landscape
        #expect(landscape.preview(of: .none) == nil)
        #expect(landscape.preview(of: .split(.first)) == CGRect(x: 8, y: 8, width: 574, height: 764))
        #expect(landscape.preview(of: .split(.second)) == CGRect(x: 598, y: 8, width: 574, height: 764))
        let portrait = Self.portrait
        #expect(portrait.preview(of: .split(.first)) == CGRect(x: 8, y: 8, width: 804, height: 554))
        #expect(portrait.preview(of: .split(.second)) == CGRect(x: 8, y: 578, width: 804, height: 554))
        // Slide Over's panel: a third of the width, bounded, under the status bar.
        let right = landscape.preview(of: .slideOver(.right))
        #expect(right == CGRect(x: 1180 - 8 - 377.6, y: 32, width: 377.6, height: 780 - 32 - 8))
        #expect(landscape.preview(of: .slideOver(.left))?.minX == 8)
        #expect(landscape.preview(of: .slideOver(nil)) == right)
        #expect(portrait.preview(of: .slideOver(.left))?.width == 280)
    }
}
