// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Metal
import Testing
import UIKit
@testable import Andarium

/// The bridge to Android's accessibility tree without a guest: what it tells
/// the guest, the elements it gives the display's container, and what they
/// send when VoiceOver uses them.
@MainActor
struct GuestAccessibilityTests {
    typealias Node = AndroidAccessibilityNode

    private final class Sent {
        var messages: [AndroidAccessibilityMessage] = []
    }

    private let screen = AndroidRect(left: 0, top: 0, right: 1000, bottom: 2000)

    private func connected(forced: Bool = true) -> (GuestAccessibility, Sent) {
        let bridge = GuestAccessibility(forced: forced)
        bridge.setForTesting(voiceOver: false)
        let sent = Sent()
        bridge.connect(offered: true) { message in
            if case let .accessibility(accessibility) = message { sent.messages.append(accessibility) }
        }
        return (bridge, sent)
    }

    private func tree(sequence: Int = 1, full: Bool = true, _ nodes: [Node]) -> AndroidAccessibilityMessage {
        .tree(AndroidAccessibilityUpdate(
            sequence: sequence, full: full,
            windows: [AndroidAccessibilityWindow(id: 1, kind: .application, bounds: screen, root: 1, active: true)],
            nodes: nodes))
    }

    private let visible: Node.Flags = [.visible, .enabled, .important]

    private func probe() -> [Node] {
        [
            Node(id: 1, children: [2, 3, 4, 5], bounds: screen, flags: visible),
            Node(id: 2, parent: 1, bounds: AndroidRect(left: 0, top: 100, right: 500, bottom: 200), text: "Press",
                 viewId: "probe:id/press", flags: visible.union([.clickable, .focusable]), actions: [.click, .longClick],
                 customActions: [Node.CustomAction(id: 99, label: "Reset count")]),
            Node(id: 3, parent: 1, bounds: AndroidRect(left: 0, top: 200, right: 500, bottom: 300), contentDescription: "Volume",
                 stateDescription: "25%", flags: visible.union(.focusable), actions: [.scrollForward, .scrollBackward],
                 range: Node.Range(kind: .integer, minimum: 0, maximum: 100, current: 25)),
            Node(id: 4, parent: 1, bounds: AndroidRect(left: 0, top: 300, right: 500, bottom: 400), hint: "Name",
                 flags: visible.union([.clickable, .focusable, .editable]), actions: [.click]),
            Node(id: 5, parent: 1, children: [6], bounds: AndroidRect(left: 0, top: 400, right: 1000, bottom: 1400),
                 uniqueId: "app.iemu.idroid.region:65536", flags: visible.union(.focusable)),
            Node(id: 6, parent: 5, bounds: AndroidRect(left: 0, top: 400, right: 1000, bottom: 1400), text: "page", flags: visible),
        ]
    }

    @Test func theGuestHearsWhenToRunAndHow() {
        let bridge = GuestAccessibility(forced: false)
        bridge.setForTesting(voiceOver: false)
        let sent = Sent()
        bridge.connect(offered: true) { message in
            if case let .accessibility(accessibility) = message { sent.messages.append(accessibility) }
        }
        #expect(sent.messages == [.state(on: false, explore: false)])
        bridge.setForTesting(voiceOver: true)
        #expect(sent.messages.last == .state(on: true, explore: true))
        // Direct touch: Android stops exploring, the display is one element.
        bridge.update(alwaysOn: false, directTouch: true)
        #expect(sent.messages.last == .state(on: true, explore: false))
        #expect(bridge.state.showsDirectTouch)
        bridge.update(alwaysOn: false, directTouch: false)
        bridge.setForTesting(voiceOver: false, switchControl: true)
        #expect(sent.messages.last == .state(on: true, explore: false))
        bridge.setForTesting(voiceOver: false)
        #expect(sent.messages.last == .state(on: false, explore: false))
        // A guest that does not offer it is told nothing.
        let quiet = GuestAccessibility(forced: true)
        var told = 0
        quiet.connect(offered: false) { _ in told += 1 }
        #expect(told == 0 && !quiet.state.isOn)
    }

    @Test func theContainerHoldsAndroidsElementsAndTheRegionsViews() throws {
        let (bridge, sent) = connected()
        bridge.handle(tree(probe()))
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 500, height: 1000))
        let display = GuestMetalView(frame: container.bounds, device: MTLCreateSystemDefaultDevice())
        container.addSubview(display)
        let overlay = UIView(frame: CGRect(x: 0, y: 900, width: 500, height: 100))
        display.addSubview(overlay)
        let web = UIView()
        let region = GuestDisplayLayer(id: 65536, rect: CGRect(x: 0, y: 400, width: 1000, height: 1000), z: 1, alpha: 1)
        let items = bridge.accessibilityElements(container: container, display: display, regions: [(region, web)])
        try #require(items.count == 5, "\(items)")
        let press = try #require(items[0] as? AndroidElement)
        #expect(press.accessibilityLabel == "Press" && press.accessibilityTraits.contains(.button))
        #expect(press.accessibilityIdentifier == "probe:id/press")
        #expect(press.accessibilityContainer as? UIView === container)
        let seek = try #require(items[1] as? AndroidElement)
        #expect(seek.accessibilityLabel == "Volume" && seek.accessibilityValue == "25%")
        #expect(seek.accessibilityTraits.contains(.adjustable))
        let name = try #require(items[2] as? AndroidElement)
        #expect(name.accessibilityLabel == "Name" && name.accessibilityTraits.contains(UITextField().accessibilityTraits))
        #expect(items[3] as? UIView === web)
        #expect(items[4] as? UIView === overlay)
        // The same objects next time, so VoiceOver keeps its place.
        let again = bridge.accessibilityElements(container: container, display: display, regions: [(region, web)])
        #expect(again.first as? AndroidElement === press)

        // What the elements do goes to the guest.
        sent.messages.removeAll()
        #expect(press.accessibilityActivate())
        #expect(sent.messages.last == .action(request: nil, node: 2, .standard(.click)))
        let names = press.accessibilityCustomActions?.map(\.name)
        #expect(names == ["Reset count", AccessibilityBridgeWords.longPress])
        let reset = try #require(press.accessibilityCustomActions?.first)
        #expect(reset.actionHandler?(reset) == true)
        #expect(sent.messages.last == .action(request: nil, node: 2, .custom(id: 99)))
        seek.accessibilityIncrement()
        #expect(sent.messages.last == .action(request: nil, node: 3, .standard(.scrollForward)))
        seek.accessibilityDecrement()
        #expect(sent.messages.last == .action(request: nil, node: 3, .standard(.scrollBackward)))
        press.accessibilityElementDidBecomeFocused()
        #expect(sent.messages.last == .action(request: nil, node: 2, .accessibilityFocus))
        #expect(press.accessibilityPerformEscape())
        #expect(sent.messages.last == .global(request: nil, .back))
        // Nothing scrolls here.
        #expect(!press.accessibilityScroll(.up))
    }

    @Test func movingOnToAListsLastItemScrollsTheList() throws {
        let (bridge, sent) = connected()
        let visible = self.visible
        bridge.handle(tree([
            Node(id: 1, children: [2, 3], bounds: screen, flags: visible),
            Node(id: 2, parent: 1, bounds: AndroidRect(left: 0, top: 0, right: 1000, bottom: 100), text: "Title",
                 flags: visible.union(.clickable), actions: [.click]),
            Node(id: 3, parent: 1, children: [4, 5], bounds: AndroidRect(left: 0, top: 100, right: 1000, bottom: 500),
                 flags: visible.union(.scrollable), actions: [.scrollForward]),
            Node(id: 4, parent: 3, bounds: AndroidRect(left: 0, top: 100, right: 1000, bottom: 300), text: "One", flags: visible),
            Node(id: 5, parent: 3, bounds: AndroidRect(left: 0, top: 300, right: 1000, bottom: 500), text: "Two", flags: visible),
        ]))
        let container = UIView()
        let display = GuestMetalView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        let elements = bridge.accessibilityElements(container: container, display: display, regions: [])
            .compactMap { $0 as? AndroidElement }
        try #require(elements.map(\.accessibilityLabel) == ["Title", "One", "Two"])
        sent.messages.removeAll()
        // A swipe from one to the next: the last item brings the list's next page.
        elements[1].accessibilityElementDidBecomeFocused()
        elements[1].accessibilityElementDidLoseFocus()
        elements[2].accessibilityElementDidBecomeFocused()
        #expect(sent.messages == [
            .action(request: nil, node: 4, .accessibilityFocus), .action(request: nil, node: 5, .accessibilityFocus),
            .action(request: nil, node: 3, .standard(.scrollForward)),
        ])
        // Landing there by touch from far away scrolls nothing.
        sent.messages.removeAll()
        elements[2].accessibilityElementDidLoseFocus()
        elements[0].accessibilityElementDidBecomeFocused()
        elements[0].accessibilityElementDidLoseFocus()
        elements[2].accessibilityElementDidBecomeFocused()
        #expect(!sent.messages.contains(.action(request: nil, node: 3, .standard(.scrollForward))))
    }

    @Test func aScrollSaysWhichRowsShowOnceAndroidHasScrolled() async throws {
        let (bridge, sent) = connected()
        bridge.notificationDelay = .milliseconds(10)
        var posted: [(UIAccessibility.Notification, Any?)] = []
        bridge.posted = { posted.append(($0, $1)) }
        let visible = self.visible
        func list(first: Int) -> [Node] {
            [
                Node(id: 1, children: [3], bounds: screen, flags: visible),
                Node(id: 3, parent: 1, children: [4, 5], bounds: AndroidRect(left: 0, top: 0, right: 1000, bottom: 400),
                     flags: visible.union(.scrollable), actions: [.scrollForward, .scrollDown],
                     collection: Node.Collection(rows: 30, columns: 1)),
                Node(id: 4, parent: 3, bounds: AndroidRect(left: 0, top: 0, right: 1000, bottom: 200), text: "Row \(first)",
                     flags: visible, item: Node.CollectionItem(row: first - 1, column: 0)),
                Node(id: 5, parent: 3, bounds: AndroidRect(left: 0, top: 200, right: 1000, bottom: 400),
                     text: "Row \(first + 1)", flags: visible, item: Node.CollectionItem(row: first, column: 0)),
            ]
        }
        bridge.handle(tree(list(first: 1)))
        let elements = bridge.accessibilityElements(
            container: UIView(), display: GuestMetalView(frame: .zero, device: MTLCreateSystemDefaultDevice()), regions: [])
            .compactMap { $0 as? AndroidElement }
        let row = try #require(elements.first)
        sent.messages.removeAll()
        #expect(row.accessibilityScroll(.up))
        guard case let .action(request?, 3, .standard(.scrollDown)) = try #require(sent.messages.last) else {
            Issue.record("no scroll down of the list: \(sent.messages)")
            return
        }
        bridge.handle(tree(sequence: 2, full: false, list(first: 9)))
        bridge.handle(.reply(request: request, ok: true))
        try await Task.sleep(for: .milliseconds(200))
        let scrolled = try #require(posted.last { $0.0 == .pageScrolled })
        #expect(scrolled.1 as? String == AccessibilityBridgeWords.rows(first: 9, last: 10, of: 30))
    }

    @Test func aMissedChangeAsksForTheWholeTree() {
        let (bridge, sent) = connected()
        bridge.handle(tree(probe()))
        sent.messages.removeAll()
        bridge.handle(tree(sequence: 3, full: false, []))
        #expect(sent.messages == [.refresh])
    }

    @Test func announcementsAndScreenChangesReachVoiceOver() async throws {
        let (bridge, _) = connected()
        bridge.notificationDelay = .milliseconds(10)
        var posted: [(UIAccessibility.Notification, Any?)] = []
        bridge.posted = { posted.append(($0, $1)) }
        bridge.handle(.announce(text: "Saved", assertive: false))
        let words = try #require(posted.last?.1 as? NSAttributedString)
        #expect(posted.last?.0 == .announcement && words.string == "Saved")
        #expect(words.attribute(.accessibilitySpeechQueueAnnouncement, at: 0, effectiveRange: nil) as? Bool == true)
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 500, height: 1000))
        let display = GuestMetalView(frame: container.bounds, device: MTLCreateSystemDefaultDevice())
        container.addSubview(display)
        _ = bridge.accessibilityElements(container: container, display: display, regions: [])
        bridge.handle(.tree(AndroidAccessibilityUpdate(
            sequence: 1, full: true,
            windows: [AndroidAccessibilityWindow(id: 1, kind: .application, bounds: screen, root: 1, active: true)],
            nodes: probe(), screenChanged: true)))
        try await Task.sleep(for: .milliseconds(200))
        let screenChange = try #require(posted.last)
        #expect(screenChange.0 == .screenChanged)
        #expect((screenChange.1 as? AndroidElement)?.key == .node(2))
    }

    @Test func aWindowWithNothingOffersDirectTouch() throws {
        let (bridge, _) = connected()
        var wanted: [Bool] = []
        bridge.directTouchWanted = { wanted.append($0) }
        bridge.handle(.tree(AndroidAccessibilityUpdate(
            sequence: 1, full: true,
            windows: [AndroidAccessibilityWindow(id: 7, kind: .application, bounds: screen, root: 1, title: "Game")],
            nodes: [Node(id: 1, bounds: screen, className: "android.view.SurfaceView", flags: [.visible, .enabled])])))
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 500, height: 1000))
        let display = GuestMetalView(frame: container.bounds, device: MTLCreateSystemDefaultDevice())
        let items = bridge.accessibilityElements(container: container, display: display, regions: [])
        let game = try #require(items.first as? AndroidElement)
        #expect(game.accessibilityLabel == "Game" && game.accessibilityHint == AccessibilityBridgeWords.noInformation)
        #expect(game.accessibilityCustomActions?.map(\.name) == [AccessibilityBridgeWords.directTouch])
        #expect(game.accessibilityActivate())
        #expect(wanted == [true])
    }

    @Test func theDisplayFollowsTheBridge() throws {
        let (bridge, _) = connected()
        let accessibility = GuestDisplayAccessibility(label: "Android screen", content: bridge)
        #expect(accessibility == GuestDisplayAccessibility(label: "Android screen", content: bridge))
        #expect(accessibility != GuestDisplayAccessibility(label: "Android screen"))
        // Off for a guest that went away: the container holds nothing of it.
        bridge.disconnect()
        let container = UIView()
        let display = GuestMetalView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        #expect(bridge.accessibilityElements(container: container, display: display, regions: []).isEmpty)
    }
}
