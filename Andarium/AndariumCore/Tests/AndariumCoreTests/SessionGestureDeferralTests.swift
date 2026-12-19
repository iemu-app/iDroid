// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// Which screen edges a run defers.
struct SessionGestureDeferralTests {
    private let screen = CGSize(width: 834, height: 1210)

    private func deferral(_ phase: Phase = .running(.normal), size: CGSize? = nil) -> ScreenEdges? {
        SessionGestureDeferral(phase: phase, sceneSize: size ?? screen, screenSize: screen).deferredEdges
    }

    @Test func screensOtherThanANormalRunKeepTheirOwnPreference() {
        for phase in [Phase.home, .booting(.normal), .booting(.restart), .failed] {
            #expect(deferral(phase) == nil)
        }
    }

    // MARK: The bottom edge, for the guest's display

    private func defersBottom(_ phase: Phase, size: CGSize? = nil) -> Bool {
        SessionGestureDeferral.defersBottomEdge(phase: phase, sceneSize: size ?? screen, screenSize: screen)
    }

    @Test func aReleasedEdgeIsNotDeferred() {
        let edges = SessionGestureDeferral(
            phase: .running(.normal), sceneSize: screen, screenSize: screen, released: .bottom)
        #expect(edges.deferredEdges == [.top, .left, .right])
        let home = SessionGestureDeferral(phase: .home, sceneSize: screen, screenSize: screen, released: .bottom)
        #expect(home.deferredEdges == nil)
    }

    @Test func aSwipeUpFromTheBottomReleasesTheBottomEdgeWhenItEnds() {
        var tracker = EdgeSwipeTracker()
        tracker.began(1, y: 1200, height: 1210)
        tracker.moved(1, y: 1150)
        // Taken back to the edge: still a swipe.
        tracker.moved(1, y: 1205)
        #expect(tracker.ended(1) == .bottom)
        // Its end released the edge once.
        #expect(tracker.ended(1) == [])
    }

    @Test func aTapOnTheBottomOrATouchAboveTheBandReleasesNothing() {
        var tracker = EdgeSwipeTracker()
        tracker.began(1, y: 1200, height: 1210)
        tracker.moved(1, y: 1195)
        #expect(tracker.ended(1) == [])
        tracker.began(2, y: 1100, height: 1210)
        tracker.moved(2, y: 600)
        #expect(tracker.ended(2) == [])
    }

    @Test func eachTouchIsTrackedOnItsOwn() {
        var tracker = EdgeSwipeTracker()
        tracker.began(1, y: 1209, height: 1210)
        tracker.began(2, y: 1209, height: 1210)
        tracker.moved(2, y: 1000)
        #expect(tracker.ended(1) == [])
        #expect(tracker.ended(2) == .bottom)
    }

    @Test func edgesShareUIRectEdgeRawValues() {
        // UIRectEdge: top 1, left 2, bottom 4, right 8.
        #expect(ScreenEdges.top.rawValue == 1)
        #expect(ScreenEdges.left.rawValue == 2)
        #expect(ScreenEdges.bottom.rawValue == 4)
        #expect(ScreenEdges.right.rawValue == 8)
        #expect(ScreenEdges.all.rawValue == 15)
    }

    @Test func homeAndTheBootSayItForTheNormalRunTheyLeadTo() {
        for phase in [Phase.home, .booting(.normal), .booting(.firstStart), .booting(.upgrade), .booting(.restart),
                      .running(.normal), .failed] {
            #expect(defersBottom(phase), "\(phase)")
        }
    }

    @Test func aWindowThatDoesNotFillTheScreenDefersNothingInAnyPhase() {
        let window = CGSize(width: 600, height: 900)
        for phase in [Phase.home, .booting(.normal), .running(.normal), .failed] {
            #expect(!defersBottom(phase, size: window), "\(phase)")
        }
    }

    /// A run says what its own deferral does, and Home and the boot say the same for the run they lead to.
    @Test func theBottomEdgeIsDeferredExactlyWhereARunDefersIt() {
        let window = CGSize(width: 600, height: 900)
        for size in [screen, window] {
            let edges = SessionGestureDeferral(phase: .running(.normal), sceneSize: size, screenSize: screen).deferredEdges
            #expect(defersBottom(.running(.normal), size: size) == (edges?.contains(.bottom) ?? false), "\(size)")
        }
    }
}
