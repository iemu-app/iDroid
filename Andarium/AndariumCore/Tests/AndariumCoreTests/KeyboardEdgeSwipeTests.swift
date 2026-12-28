// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Testing
@testable import AndariumCore

struct KeyboardEdgeSwipeTests {
    private func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }

    @Test func aTouchThatSoonMovesIsASwipeFromWhereItBegan() {
        var swipe = KeyboardEdgeSwipe()
        swipe.began(1, at: point(200, 873), time: 5, alone: true)
        #expect(swipe.moved(1, to: point(200, 866), time: 5.01) == nil)
        #expect(swipe.moved(1, to: point(200, 860), time: 5.02) == .init(point: point(200, 873), time: 5))
        // It is told once.
        #expect(swipe.moved(1, to: point(200, 800), time: 5.03) == nil)
    }

    @Test func aSidewaysMoveIsASwipeToo() {
        var swipe = KeyboardEdgeSwipe()
        swipe.began(1, at: point(200, 873), time: 5, alone: true)
        #expect(swipe.moved(1, to: point(188, 872), time: 5.05) != nil)
    }

    @Test func aTouchThatRestsFirstIsTheKeyboards() {
        var swipe = KeyboardEdgeSwipe()
        swipe.began(1, at: point(200, 873), time: 5, alone: true)
        #expect(swipe.moved(1, to: point(200, 872), time: 5.3) == nil)
        #expect(swipe.moved(1, to: point(200, 860), time: 5.4) == nil)
        #expect(swipe.moved(1, to: point(200, 700), time: 5.41) == nil)
    }

    @Test func aTouchBesideAnotherFingerIsTheKeyboards() {
        var swipe = KeyboardEdgeSwipe()
        swipe.began(1, at: point(200, 873), time: 5, alone: true)
        swipe.began(2, at: point(100, 873), time: 5.01, alone: false)
        #expect(swipe.moved(1, to: point(200, 800), time: 5.05) == nil)
        #expect(swipe.moved(2, to: point(100, 800), time: 5.05) == nil)
    }

    @Test func aTapAndAnotherTouchAreNone() {
        var swipe = KeyboardEdgeSwipe()
        swipe.began(1, at: point(200, 873), time: 5, alone: true)
        #expect(swipe.moved(2, to: point(200, 700), time: 5.02) == nil)
        swipe.ended(2)
        swipe.ended(1)
        #expect(swipe.moved(1, to: point(200, 700), time: 5.05) == nil)
    }

    @Test func theFootIsTheSafeAreaOrAThinStrip() {
        // An iPhone 16 Pro, and an iPhone with a Home button.
        #expect(KeyboardEdgeSwipe.inFoot(y: 840, height: 874, inset: 34))
        #expect(!KeyboardEdgeSwipe.inFoot(y: 839, height: 874, inset: 34))
        #expect(KeyboardEdgeSwipe.inFoot(y: 660, height: 667, inset: 0))
        #expect(!KeyboardEdgeSwipe.inFoot(y: 658, height: 667, inset: 0))
    }
}
