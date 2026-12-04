// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// Slide Over: its host services frames, when and what the host draws for it,
// and the gestures on its handle.
struct LauncherSlideOverTests {
    private static let notes = LauncherBubbles.Bubble(
        key: "key_app_bubble:0:com.example.notes", package: "com.example.notes", user: 0, label: "Notes", app: true)
    private static let maps = LauncherBubbles.Bubble(
        key: "key_app_bubble:10:com.example.maps", package: "com.example.maps", user: 10, label: "Maps", app: true)
    private static let chat = LauncherBubbles.Bubble(
        key: "0|com.example.chat|7|null|10123", package: "com.example.chat", user: 0, label: "Ana", app: false)
    private static let mail = AndroidComponent(identifier: "com.example.mail/com.example.mail.MainActivity")!

    private static var three: LauncherBubbles {
        LauncherBubbles(bubbles: [notes, maps, chat], selected: maps.key, expanded: true, side: .left,
                        panel: CGRect(x: 32, y: 120, width: 820, height: 1680))
    }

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

    @Test func everySlideOverFrameSurvives() throws {
        let messages: [LauncherMessage] = [
            .bubbles(Self.three),
            .bubbles(LauncherBubbles(bubbles: [Self.chat], selected: Self.chat.key, expanded: false, side: .right)),
            .bubbles(LauncherBubbles()),
            .slideOver(enabled: true),
            .slideOver(enabled: false),
            .bubble(.show(key: Self.notes.key)),
            .bubble(.collapse),
            .bubble(.drag(key: Self.maps.key)),
            .bubble(.drop(.left)),
            .bubble(.drop(.right)),
            .bubble(.dismiss(key: Self.chat.key)),
            .bubble(.fullscreen(key: Self.notes.key)),
            .bubble(.open(LauncherAppKey(component: Self.mail, user: 10), side: .left)),
            .bubble(.open(LauncherAppKey(component: Self.mail, user: 0), side: nil)),
        ]
        for message in messages {
            #expect(try roundTrip(message) == .launcher(message))
        }
    }

    @Test func theHostsSlideOverFramesAreTheProtocols() throws {
        #expect(try header(.slideOver(enabled: true)) == #"{"enabled":true,"t":"launcher.slideover"}"#)
        #expect(try header(.bubble(.show(key: "k1"))) == #"{"action":"show","key":"k1","t":"launcher.bubble"}"#)
        #expect(try header(.bubble(.collapse)) == #"{"action":"collapse","t":"launcher.bubble"}"#)
        #expect(try header(.bubble(.drop(.left))) == #"{"action":"drop","side":"left","t":"launcher.bubble"}"#)
        #expect(try header(.bubble(.open(LauncherAppKey(component: Self.mail, user: 10), side: .right)))
            == #"{"action":"open","component":"com.example.mail\/com.example.mail.MainActivity","side":"right","#
            + #""t":"launcher.bubble","user":10}"#)
        #expect(try header(.bubbles(LauncherBubbles(bubbles: [Self.notes], selected: Self.notes.key, expanded: true,
                                                    side: .left, panel: CGRect(x: 1, y: 2, width: 3, height: 4))))
            == #"{"bubbles":[{"app":true,"key":"key_app_bubble:0:com.example.notes","label":"Notes","#
            + #""package":"com.example.notes","user":0}],"expanded":true,"panel":[1,2,4,6],"#
            + #""selected":"key_app_bubble:0:com.example.notes","side":"left","t":"launcher.bubbles"}"#)
    }

    @Test func theGuestsBubblesAreReadStrictly() throws {
        let read = try decode(#"{"t":"launcher.bubbles","bubbles":[{"key":"a","package":"p","user":0,"label":"A\nB","#
            + #""app":true}],"selected":"gone","expanded":true,"side":"right","panel":[10,20,5,40]}"#)
        // A selected key not listed is none, a frame out of shape unknown, a label one line.
        #expect(read == .launcher(.bubbles(LauncherBubbles(
            bubbles: [LauncherBubbles.Bubble(key: "a", package: "p", user: 0, label: "A B", app: true)],
            selected: nil, expanded: true, side: .right, panel: nil))))
        for broken in [
            #"{"t":"launcher.bubbles","bubbles":[],"side":"left"}"#,
            #"{"t":"launcher.bubbles","bubbles":[],"expanded":1,"side":"left"}"#,
            #"{"t":"launcher.bubbles","bubbles":[],"expanded":false,"side":"top"}"#,
            #"{"t":"launcher.bubbles","bubbles":[{"package":"p"}],"expanded":false,"side":"left"}"#,
            #"{"t":"launcher.bubbles","bubbles":[{"key":""}],"expanded":false,"side":"left"}"#,
            #"{"t":"launcher.bubble","action":"show"}"#,
            #"{"t":"launcher.bubble","action":"drop","side":"up"}"#,
            #"{"t":"launcher.bubble","action":"spin","key":"a"}"#,
            #"{"t":"launcher.bubble","action":"open","component":"nope","user":0}"#,
            #"{"t":"launcher.slideover"}"#,
        ] {
            #expect(throws: HostServicesMessage.Failure.malformed) { try decode(broken) }
        }
        let long = String(repeating: "k", count: LauncherBubbles.longestKey + 1)
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.bubble","action":"show","key":"\#(long)"}"#)
        }
        let many = (0..<40).map { #"{"key":"k\#($0)"}"# }.joined(separator: ",")
        let bounded = try decode(#"{"t":"launcher.bubbles","bubbles":[\#(many)],"expanded":false,"side":"left"}"#)
        guard case let .launcher(.bubbles(state)) = bounded else { throw HostServicesMessage.Failure.malformed }
        #expect(state.bubbles.count == LauncherBubbles.maximumBubbles)
    }

    // MARK: What shows

    @Test func slideOverIsTabletModesFromAGuestThatOffersIt() {
        #expect(LauncherSlideOver.enabled(mode: .tablet, offered: true))
        #expect(!LauncherSlideOver.enabled(mode: .tablet, offered: false))
        #expect(!LauncherSlideOver.enabled(mode: .pc, offered: true))
        #expect(!LauncherSlideOver.enabled(mode: .phone, offered: true))
        #expect(!LauncherSlideOver.enabled(mode: nil, offered: true))
    }

    @Test func theHandleShowsUnderThePanelAndTheTabWhileItIsAway() {
        var bubbles = Self.three
        #expect(LauncherSlideOver.chrome(bubbles, overCards: false) == .handle(panel: Self.three.panel!))
        #expect(LauncherSlideOver.chrome(bubbles, overCards: true) == .none)
        bubbles.panel = nil
        #expect(LauncherSlideOver.chrome(bubbles, overCards: false) == .none)
        bubbles.expanded = false
        #expect(LauncherSlideOver.chrome(bubbles, overCards: false) == .tab(.left))
        #expect(LauncherSlideOver.chrome(LauncherBubbles(), overCards: false) == .none)
        #expect(LauncherSlideOver.chrome(nil, overCards: false) == .none)
    }

    @Test func aSidewaysSwipeWalksTheBarsOrder() {
        let bubbles = Self.three
        #expect(bubbles.selectedBubble == Self.maps)
        #expect(bubbles.target(of: .previous) == Self.chat)
        #expect(bubbles.target(of: .next) == Self.notes)
        var first = bubbles
        first.selected = Self.notes.key
        #expect(first.target(of: .next) == nil)
        var last = bubbles
        last.selected = Self.chat.key
        #expect(last.target(of: .previous) == nil)
        var none = bubbles
        none.selected = nil
        #expect(none.target(of: .previous) == nil)
    }

    @Test func theHandleIsCentredInTheRoomUnderThePanel() throws {
        let panel = CGRect(x: 600, y: 40, width: 300, height: 600)
        let handle = try #require(LauncherSlideOver.handle(under: panel, floor: 664))
        #expect(handle.pill.midX == panel.midX)
        #expect(handle.pill.width == 108)
        #expect(handle.pill.height == LauncherSlideOver.handleHeight)
        #expect(abs(handle.pill.midY - 652) < 1e-9)
        #expect(handle.touch == CGRect(x: 600, y: 640, width: 300, height: 24))
        let wide = try #require(LauncherSlideOver.handle(under: CGRect(x: 0, y: 0, width: 1000, height: 10), floor: 30))
        #expect(wide.pill.width == LauncherSlideOver.longestHandle)
        #expect(LauncherSlideOver.handle(under: panel, floor: 642) == nil)
    }

    @Test func theTabIsAtTheEdgeOfItsSide() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let left = LauncherSlideOver.tab(at: .left, of: screen)
        #expect(left.pill.minX == LauncherSlideOver.tabInset)
        #expect(left.pill.midY == 400)
        #expect(left.touch.minX == 0)
        let right = LauncherSlideOver.tab(at: .right, of: screen)
        #expect(right.pill.maxX == 1000 - LauncherSlideOver.tabInset)
        #expect(right.touch.maxX == 1000)
        // A tap or a swipe in brings the panel back; a swipe out does not.
        #expect(LauncherSlideOver.tabReveals(translationX: 2, side: .right))
        #expect(LauncherSlideOver.tabReveals(translationX: -40, side: .right))
        #expect(!LauncherSlideOver.tabReveals(translationX: 40, side: .right))
        #expect(LauncherSlideOver.tabReveals(translationX: 40, side: .left))
        #expect(!LauncherSlideOver.tabReveals(translationX: -40, side: .left))
    }

    @Test func aLiftedPanelGoesToTheHalfItIsLetGoOver() {
        let screen = CGRect(x: 100, y: 0, width: 1000, height: 800)
        #expect(LauncherSlideOver.side(forDropAt: 300, on: screen) == .left)
        #expect(LauncherSlideOver.side(forDropAt: 700, on: screen) == .right)
    }

    // MARK: The handle's gestures

    /// Plays a path of (x, y, time) points through a gesture; whether the
    /// panel lifted on the way, and the outcome.
    private func play(_ path: [(Double, Double, Double)], ticks: [Double] = [])
        -> (lifted: Bool, outcome: LauncherSlideOverGesture.Outcome) {
        var gesture = LauncherSlideOverGesture()
        let first = path[0]
        gesture.begin(at: CGPoint(x: first.0, y: first.1), time: first.2)
        var lifted = false
        var pending = ticks
        for point in path.dropFirst().dropLast() {
            while let tick = pending.first, tick < point.2 {
                lifted = gesture.tick(at: tick) || lifted
                pending.removeFirst()
            }
            lifted = gesture.move(to: CGPoint(x: point.0, y: point.1), time: point.2) || lifted
        }
        let last = path[path.count - 1]
        for tick in pending where tick < last.2 { lifted = gesture.tick(at: tick) || lifted }
        return (lifted, gesture.end(at: CGPoint(x: last.0, y: last.1), time: last.2))
    }

    @Test func aQuickSwipeSidewaysSwitchesBubbles() {
        #expect(play([(500, 900, 0), (520, 900, 0.03), (560, 901, 0.08), (580, 901, 0.1)]).outcome
            == .switchBubble(.previous))
        #expect(play([(500, 900, 0), (480, 900, 0.03), (440, 899, 0.08), (420, 899, 0.1)]).outcome
            == .switchBubble(.next))
        // Short but quick.
        #expect(play([(500, 900, 0), (510, 900, 0.01), (522, 900, 0.03), (525, 900, 0.04)]).outcome
            == .switchBubble(.previous))
        // Short and slow.
        #expect(play([(500, 900, 0), (510, 900, 0.1), (518, 900, 0.2), (520, 900, 0.24)]).outcome == .cancel)
        // A quick flick far across stays a switch.
        let flick = play([(500, 900, 0), (560, 900, 0.04), (640, 900, 0.08), (700, 900, 0.12)])
        #expect(!flick.lifted)
        #expect(flick.outcome == .switchBubble(.previous))
    }

    @Test func aSwipeUpPutsThePanelAway() {
        #expect(play([(500, 900, 0), (500, 880, 0.03), (500, 850, 0.06), (500, 840, 0.08)]).outcome == .putAway)
        #expect(play([(500, 900, 0), (500, 885, 0.2), (500, 875, 0.4), (500, 870, 0.6)]).outcome == .cancel)
        #expect(play([(500, 900, 0), (500, 930, 0.05), (500, 960, 0.1)]).outcome == .cancel)
        // A tap.
        #expect(play([(500, 900, 0), (501, 901, 0.08)]).outcome == .cancel)
    }

    @Test func aHeldFingerLiftsThePanelToTheSideItIsLetGoOver() {
        let ticks = stride(from: 0.016, to: 1.0, by: 0.016).map { $0 }
        let held = play([(500, 900, 0), (501, 900, 0.2), (520, 900, 0.5), (200, 700, 0.9), (180, 690, 1.0)],
                        ticks: ticks)
        #expect(held.lifted)
        #expect(held.outcome == .drop(x: 180))
        // A slow pull far sideways lifts it too.
        let pulled = play([(500, 900, 0), (515, 900, 0.1), (540, 900, 0.2), (580, 900, 0.3), (620, 900, 0.4),
                           (900, 880, 0.8)])
        #expect(pulled.lifted)
        #expect(pulled.outcome == .drop(x: 900))
    }

    @Test func aLiftedPanelGoesBackWhereItWasWhenTheTouchIsLost() {
        var gesture = LauncherSlideOverGesture()
        gesture.begin(at: CGPoint(x: 500, y: 900), time: 0)
        let early = gesture.tick(at: 0.1)
        #expect(!early)
        let held = gesture.tick(at: 0.35)
        #expect(held)
        #expect(gesture.phase == .moving)
        _ = gesture.move(to: CGPoint(x: 100, y: 800), time: 0.5)
        let lost = gesture.cancel()
        #expect(lost == .drop(x: 500))
        #expect(gesture.phase == .idle)
        gesture.begin(at: CGPoint(x: 500, y: 900), time: 1)
        let unlifted = gesture.cancel()
        #expect(unlifted == .cancel)
        let idle = gesture.end(at: .zero, time: 2)
        #expect(idle == .cancel)
    }
    @Test func aPanelHomePutAwayComesBackWithTheNextApp() {
        var back = LauncherSlideOverReturn()
        var shown = Self.three
        back.bubblesChanged(shown)
        #expect(back.screenChanged(appInFront: true) == nil)
        // Home comes and Android puts the panel away.
        #expect(back.screenChanged(appInFront: false) == nil)
        shown.expanded = false
        shown.panel = nil
        back.bubblesChanged(shown)
        #expect(back.waiting == Self.maps.key)
        #expect(back.screenChanged(appInFront: false) == nil, "Home stays")
        #expect(back.screenChanged(appInFront: true) == Self.maps.key, "an app comes to the front")
        #expect(back.screenChanged(appInFront: false) == nil)
        #expect(back.screenChanged(appInFront: true) == nil, "once")
    }

    @Test func aPanelThePersonPutAwayOrClosedStaysAway() {
        for command in [LauncherBubbleCommand.collapse, .drag(key: Self.maps.key), .dismiss(key: Self.maps.key),
                        .fullscreen(key: Self.maps.key)] {
            var back = LauncherSlideOverReturn()
            var shown = Self.three
            back.bubblesChanged(shown)
            back.hostAsks(command)
            shown.expanded = false
            back.bubblesChanged(shown)
            #expect(back.waiting == nil, "\(command)")
            _ = back.screenChanged(appInFront: false)
            #expect(back.screenChanged(appInFront: true) == nil, "\(command)")
        }
    }

    @Test func aWaitingBubbleThatGoesOrShowsAgainIsForgotten() {
        var back = LauncherSlideOverReturn()
        var shown = Self.three
        back.bubblesChanged(shown)
        _ = back.screenChanged(appInFront: false)
        shown.expanded = false
        back.bubblesChanged(shown)
        #expect(back.waiting == Self.maps.key)
        shown.bubbles.removeAll { $0.key == Self.maps.key }
        shown.selected = Self.notes.key
        back.bubblesChanged(shown)
        #expect(back.waiting == nil, "its bubble is gone")
        shown = Self.three
        back.bubblesChanged(shown)
        shown.expanded = false
        back.bubblesChanged(shown)
        #expect(back.waiting == Self.maps.key)
        shown.expanded = true
        back.bubblesChanged(shown)
        #expect(back.waiting == nil, "the panel shows again by itself")
        #expect(back.screenChanged(appInFront: true) == nil)
    }

    @Test func aPanelPutAwayAsAnAppComesFromHomeComesBackAtOnce() {
        var back = LauncherSlideOverReturn()
        var shown = Self.three
        back.bubblesChanged(shown)
        _ = back.screenChanged(appInFront: false)
        #expect(back.screenChanged(appInFront: true) == nil)
        shown.expanded = false
        #expect(back.bubblesChanged(shown) == Self.maps.key)
        #expect(back.waiting == nil)
        // A later collapse in the app is not the arrival's.
        shown.expanded = true
        back.bubblesChanged(shown)
        shown.expanded = false
        #expect(back.bubblesChanged(shown) == nil)
        #expect(back.waiting == Self.maps.key)
    }
}

