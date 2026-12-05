// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

/// Android's accessibility tree for VoiceOver (`a11y`): the messages, the
/// tree and its changes, which nodes become elements and what they say, and
/// where they are.
struct AndroidAccessibilityTests {
    typealias Node = AndroidAccessibilityNode
    typealias Window = AndroidAccessibilityWindow

    private static let screen = AndroidRect(left: 0, top: 0, right: 1080, bottom: 2400)
    private static let statusBar = AndroidRect(left: 0, top: 0, right: 1080, bottom: 120)
    private static let navigationBar = AndroidRect(left: 0, top: 2270, right: 1080, bottom: 2400)

    private func rect(_ left: Int, _ top: Int, _ right: Int, _ bottom: Int) -> AndroidRect {
        AndroidRect(left: left, top: top, right: right, bottom: bottom)
    }

    /// A tree from windows and nodes; each node's parent comes from the
    /// children lists.
    private func tree(_ windows: [Window], _ nodes: [Node]) -> AndroidAccessibilityTree {
        var parents: [Int: Int] = [:]
        for node in nodes { for child in node.children { parents[child] = node.id } }
        let linked = nodes.map { node -> Node in
            var node = node
            node.parent = parents[node.id]
            return node
        }
        var tree = AndroidAccessibilityTree()
        #expect(tree.apply(AndroidAccessibilityUpdate(sequence: 1, full: true, windows: windows, nodes: linked)) == .applied)
        return tree
    }

    private func appWindow(root: Int, id: Int = 10, active: Bool = true, title: String? = "Probe") -> Window {
        Window(id: id, kind: .application, layer: 1, bounds: Self.screen, root: root, title: title, active: active)
    }

    private func makePlan(_ tree: AndroidAccessibilityTree, regions: [AndroidAccessibilityRegion] = []) -> AndroidAccessibilityPlan {
        AndroidAccessibilityPlan(tree: tree, regions: regions)
    }

    private func element(_ plan: AndroidAccessibilityPlan, _ id: Int) throws -> AndroidAccessibilityElement {
        try #require(plan.element(.node(id)), "node \(id) is no element")
    }

    // MARK: Messages

    @Test func aFullTreeDecodesWithItsWindowsAndNodes() throws {
        let header: [String: Any] = [
            "t": "a11y.tree", "seq": 4, "full": true, "screen": true, "focus": 2,
            "windows": [["id": 7, "type": "application", "layer": 3, "bounds": [0, 0, 1080, 2400], "root": 1,
                         "title": "Probe", "active": true]],
        ]
        let nodes: [[String: Any]] = [
            ["id": 1, "children": [2], "bounds": [0, 0, 1080, 2400], "class": "android.widget.FrameLayout",
             "flags": 8192 | 256],
            ["id": 2, "parent": 1, "bounds": [10, 20, 300, 140], "class": "android.widget.Button", "text": "OK",
             "flags": 1 | 4 | 256 | 8192, "actions": ["click", "focus", "unknownAction"], "clickLabel": "Confirm",
             "custom": [["id": 77, "label": "Archive"]], "live": 1, "range": ["type": 0, "min": 0, "max": 10, "current": 3]],
        ]
        let body = try JSONSerialization.data(withJSONObject: nodes)
        let message = try HostServicesMessage.decode(
            header: try JSONSerialization.data(withJSONObject: header), body: body)
        guard case let .accessibility(.tree(update)) = message else {
            Issue.record("not a tree: \(message)")
            return
        }
        #expect(update.sequence == 4 && update.full && update.screenChanged && update.focus == 2)
        #expect(update.windows == [Window(id: 7, kind: .application, layer: 3, bounds: Self.screen, root: 1,
                                         title: "Probe", active: true)])
        let button = try #require(update.nodes.first { $0.id == 2 })
        #expect(button.parent == 1 && button.text == "OK" && button.className == "android.widget.Button")
        #expect(button.flags == [.clickable, .focusable, .enabled, .visible])
        #expect(button.actions == [.click, .focus])
        #expect(button.clickLabel == "Confirm")
        #expect(button.customActions == [Node.CustomAction(id: 77, label: "Archive")])
        #expect(button.liveRegion == .polite)
        #expect(button.range == Node.Range(kind: .integer, minimum: 0, maximum: 10, current: 3))
    }

    @Test func aMalformedTreeIsIgnoredNotFatal() throws {
        let header = try JSONSerialization.data(withJSONObject: ["t": "a11y.tree", "seq": 1, "windows": []])
        #expect(try HostServicesMessage.decode(header: header, body: Data("not json".utf8)) == .unknown(type: "a11y.tree"))
        let unknown = try JSONSerialization.data(withJSONObject: ["t": "a11y.something"])
        #expect(try HostServicesMessage.decode(header: unknown, body: Data()) == .unknown(type: "a11y.something"))
    }

    @Test func messagesSurviveTheirFrames() throws {
        let messages: [AndroidAccessibilityMessage] = [
            .state(on: true, explore: true), .state(on: false, explore: false), .refresh,
            .action(request: 3, node: 9, .standard(.click)), .action(request: nil, node: 9, .standard(.scrollForward)),
            .action(request: 4, node: 9, .accessibilityFocus), .action(request: 5, node: 9, .setProgress(42.5)),
            .action(request: 6, node: 9, .setText("hello")), .action(request: 7, node: 9, .setSelection(start: 1, end: 4)),
            .action(request: 8, node: 9, .custom(id: 1234)), .global(request: 2, .back), .global(request: nil, .notifications),
            .announce(text: "Saved", assertive: true), .reply(request: 3, ok: true),
            .tree(AndroidAccessibilityUpdate(
                sequence: 2, full: false, windows: [appWindow(root: 1)],
                nodes: [Node(id: 1, children: [2], bounds: Self.screen, text: "a")], removed: [5, 6], focus: 1)),
        ]
        for message in messages {
            var decoder = HostServicesDecoder()
            let decoded = try decoder.feed(HostServicesMessage.accessibility(message).frame())
            #expect(decoded == [.accessibility(message)], "\(message)")
        }
        #expect(HostServicesStream.capabilities.contains("a11y"))
    }

    // MARK: Tree

    @Test func changesApplyToTheTreeTheyFollow() {
        var tree = AndroidAccessibilityTree()
        let window = appWindow(root: 1)
        // Changes before any full tree ask for one.
        #expect(tree.apply(AndroidAccessibilityUpdate(sequence: 1, full: false, windows: [window], nodes: [])) == .needsFullTree)
        #expect(tree.apply(AndroidAccessibilityUpdate(
            sequence: 1, full: true, windows: [window],
            nodes: [Node(id: 1, children: [2, 3], bounds: Self.screen), Node(id: 2, parent: 1, bounds: rect(0, 0, 10, 10), text: "a"),
                    Node(id: 3, parent: 1, bounds: rect(0, 10, 10, 20), text: "b")])) == .applied)
        #expect(tree.apply(AndroidAccessibilityUpdate(
            sequence: 2, full: false, windows: [window],
            nodes: [Node(id: 1, children: [2, 4], bounds: Self.screen), Node(id: 2, parent: 1, bounds: rect(0, 0, 10, 10), text: "A"),
                    Node(id: 4, parent: 1, bounds: rect(0, 20, 10, 30), text: "c")],
            removed: [3])) == .applied)
        #expect(tree.sequence == 2)
        #expect(tree[2]?.text == "A" && tree[3] == nil && tree[4]?.text == "c")
        #expect(tree.children(of: tree[1]!).map(\.id) == [2, 4])
        // A missed update: the tree stays and a full one is wanted.
        #expect(tree.apply(AndroidAccessibilityUpdate(sequence: 4, full: false, windows: [], nodes: [])) == .needsFullTree)
        #expect(tree[4] != nil && tree.windows == [window])
        #expect(tree.window(of: 4) == window)
        #expect(tree.ancestors(of: 4).map(\.id) == [1])
        tree.reset()
        #expect(tree.nodes.isEmpty && tree.sequence == nil)
    }

    // MARK: Elements

    /// The probe's widgets, as Android's own views export them.
    private func probe() -> AndroidAccessibilityTree {
        let visible: Node.Flags = [.visible, .enabled, .important]
        return tree([
            Window(id: 1, kind: .system, layer: 30, bounds: Self.statusBar, root: 100),
            appWindow(root: 1),
            Window(id: 2, kind: .system, layer: 20, bounds: Self.navigationBar, root: 200),
        ], [
            Node(id: 100, children: [101], bounds: Self.statusBar, flags: visible),
            Node(id: 101, bounds: rect(40, 20, 200, 100), className: "android.widget.TextView", text: "9:41", flags: visible),
            Node(id: 200, children: [201], bounds: Self.navigationBar, flags: visible),
            Node(id: 201, bounds: rect(480, 2280, 600, 2390), className: "android.widget.ImageView",
                 contentDescription: "Home", flags: visible.union([.clickable, .focusable]), actions: [.click]),
            Node(id: 1, children: [2], bounds: Self.screen, className: "android.widget.FrameLayout", flags: visible),
            Node(id: 2, children: [3, 4, 5, 6, 7, 8, 9, 20, 30, 40], bounds: rect(0, 120, 1080, 2270), flags: visible),
            Node(id: 3, bounds: rect(40, 140, 1040, 220), className: "android.widget.TextView", text: "Probe",
                 flags: visible.union(.heading)),
            Node(id: 4, bounds: rect(40, 240, 500, 340), className: "android.widget.Button", text: "Press",
                 flags: visible.union([.clickable, .focusable]), actions: [.click, .focus, .longClick],
                 clickLabel: "Count", longClickLabel: "Reset"),
            Node(id: 5, bounds: rect(40, 360, 1040, 460), className: "android.widget.CheckBox", text: "Remember",
                 stateDescription: "Checked", flags: visible.union([.clickable, .focusable, .checkable, .checked]),
                 actions: [.click]),
            Node(id: 6, bounds: rect(40, 480, 1040, 580), className: "android.widget.Switch", text: "Wi-Fi",
                 stateDescription: "Off", flags: visible.union([.clickable, .focusable, .checkable]), actions: [.click]),
            Node(id: 7, bounds: rect(40, 600, 1040, 700), className: "android.widget.SeekBar",
                 contentDescription: "Volume", flags: visible.union(.focusable),
                 actions: [.scrollForward, .scrollBackward, .setProgress],
                 range: Node.Range(kind: .integer, minimum: 0, maximum: 100, current: 25)),
            Node(id: 8, bounds: rect(40, 720, 1040, 820), className: "android.widget.EditText", text: nil, hint: "Name",
                 flags: visible.union([.clickable, .focusable, .editable]), actions: [.click, .setText]),
            Node(id: 9, bounds: rect(40, 840, 1040, 940), className: "android.widget.EditText", text: "Ada",
                 hint: "Search", viewId: "probe:id/search", flags: visible.union([.clickable, .focusable, .editable]),
                 actions: [.click, .setText]),
            // A settings row: title, summary and a switch widget that is no element itself.
            Node(id: 20, children: [21, 22, 23], bounds: rect(0, 960, 1080, 1100), className: "android.widget.LinearLayout",
                 flags: visible.union([.clickable, .focusable]), actions: [.click]),
            Node(id: 21, bounds: rect(40, 970, 700, 1030), className: "android.widget.TextView", text: "Bluetooth", flags: visible),
            Node(id: 22, bounds: rect(40, 1030, 700, 1090), className: "android.widget.TextView", text: "Off", flags: visible),
            Node(id: 23, bounds: rect(900, 990, 1040, 1070), className: "android.widget.Switch",
                 flags: visible.union([.checkable, .checked])),
            // A list whose items take no click.
            Node(id: 30, children: [31, 32], bounds: rect(0, 1100, 1080, 1500), className: "android.widget.ListView",
                 flags: visible.union([.scrollable, .focusable]), actions: [.scrollForward, .scrollDown],
                 collection: Node.Collection(rows: 40, columns: 1)),
            Node(id: 31, children: [33], bounds: rect(0, 1100, 1080, 1200), flags: visible),
            Node(id: 33, bounds: rect(40, 1110, 1040, 1190), className: "android.widget.TextView", text: "Item 1", flags: visible),
            Node(id: 32, children: [34], bounds: rect(0, 1200, 1080, 1300), flags: visible),
            Node(id: 34, bounds: rect(40, 1210, 1040, 1290), className: "android.widget.TextView", text: "Item 2", flags: visible),
            // An unlabeled image button, and a live status line.
            Node(id: 40, children: [41], bounds: rect(0, 1500, 1080, 1700), flags: visible),
            Node(id: 41, bounds: rect(40, 1510, 160, 1630), className: "android.widget.ImageButton",
                 flags: visible.union([.clickable, .focusable]), actions: [.click]),
        ])
    }

    @Test func theProbesWidgetsReadAsVoiceOverExpects() throws {
        let plan = makePlan(probe())
        let heading = try element(plan, 3)
        #expect(heading.label == "Probe" && heading.traits == [.header])
        let button = try element(plan, 4)
        #expect(button.label == "Press" && button.traits == [.button] && button.hints == ["Count"])
        #expect(button.actions == [.longPress(label: "Reset")])
        let checkBox = try element(plan, 5)
        #expect(checkBox.label == "Remember" && checkBox.value == .toggle(true))
        #expect(checkBox.traits == [.button, .toggle])
        let toggle = try element(plan, 6)
        #expect(toggle.label == "Wi-Fi" && toggle.value == .toggle(false))
        let slider = try element(plan, 7)
        #expect(slider.label == "Volume" && slider.value == .fraction(0.25) && slider.traits == [.adjustable])
        let empty = try element(plan, 8)
        #expect(empty.label == "Name" && empty.value == nil && empty.traits == [.textEntry])
        let search = try element(plan, 9)
        #expect(search.label == "Search" && search.value == .text("Ada") && search.traits == [.textEntry, .searchField])
        // The row speaks for its title, summary and switch.
        let row = try element(plan, 20)
        #expect(row.label == "Bluetooth, Off" && row.value == .toggle(true) && row.traits == [.button, .toggle])
        for merged in [21, 22, 23] { #expect(plan.element(.node(merged)) == nil) }
        // A list's items that say something are elements, the list is not.
        #expect(plan.element(.node(30)) == nil)
        #expect(try element(plan, 31).label == "Item 1")
        #expect(try element(plan, 32).label == "Item 2")
        #expect(plan.element(.node(33)) == nil)
        let unlabeled = try element(plan, 41)
        #expect(unlabeled.label.isEmpty && unlabeled.traits == [.button])
        // Containers, the window's own above all, are no elements.
        for container in [1, 2, 40] { #expect(plan.element(.node(container)) == nil) }
    }

    @Test func windowsReadFromTheTopOfTheScreenDown() throws {
        let plan = makePlan(probe())
        let order = plan.elements.compactMap(\.node)
        #expect(order == [101, 3, 4, 5, 6, 7, 8, 9, 20, 31, 32, 41, 201])
        #expect(try element(plan, 101).traits == [.staticText])
        // The status bar offers the shade.
        #expect(try element(plan, 101).actions == [.notifications, .quickSettings])
        #expect(try element(plan, 201).actions.isEmpty)
        // A new screen starts at the active window's first element.
        #expect(plan.screenFocus == .node(3))
        // Each element keeps to its window.
        #expect(try element(plan, 201).frame == rect(480, 2280, 600, 2390))
    }

    @Test func textInsideAClickableCardIsTheCardsNotItsOwn() throws {
        let visible: Node.Flags = [.visible, .enabled, .important]
        let plan = makePlan(tree([appWindow(root: 1)], [
            Node(id: 1, children: [2, 5], bounds: Self.screen, flags: visible),
            Node(id: 2, children: [3, 4], bounds: rect(0, 0, 1080, 400), contentDescription: nil,
                 flags: visible.union(.clickable), actions: [.click]),
            Node(id: 3, bounds: rect(0, 0, 1080, 200), text: "Title", flags: visible),
            Node(id: 4, bounds: rect(0, 200, 300, 400), className: "android.widget.Button", text: "Share",
                 flags: visible.union([.clickable, .focusable]), actions: [.click]),
            // Text with no focusable ancestor is an element of its own.
            Node(id: 5, bounds: rect(0, 500, 1080, 600), text: "Footnote", flags: visible),
        ]))
        #expect(plan.elements.compactMap(\.node) == [2, 4, 5])
        #expect(try element(plan, 2).label == "Title")
        #expect(try element(plan, 5).traits == [.staticText])
    }

    @Test func aDescriptionSpeaksForEverythingUnderIt() throws {
        let visible: Node.Flags = [.visible, .enabled, .important]
        let plan = makePlan(tree([appWindow(root: 1)], [
            Node(id: 1, children: [2], bounds: Self.screen, flags: visible),
            Node(id: 2, children: [3], bounds: rect(0, 0, 500, 500), contentDescription: "Album, 12 songs",
                 roleDescription: "Card", flags: visible.union(.clickable), actions: [.click]),
            Node(id: 3, bounds: rect(0, 0, 500, 100), text: "Album", flags: visible),
        ]))
        // A button says its role through its trait, not Android's words.
        #expect(try element(plan, 2).label == "Album, 12 songs")
        let plain = makePlan(tree([appWindow(root: 1)], [
            Node(id: 1, children: [2], bounds: Self.screen, flags: visible),
            Node(id: 2, bounds: rect(0, 0, 500, 500), text: "Ada", roleDescription: "Avatar", flags: visible),
        ]))
        #expect(try element(plain, 2).label == "Ada, Avatar")
    }

    @Test func aLabelForAFieldJoinsItsWords() throws {
        let visible: Node.Flags = [.visible, .enabled, .important]
        let plan = makePlan(tree([appWindow(root: 1)], [
            Node(id: 1, children: [2, 3], bounds: Self.screen, flags: visible),
            Node(id: 2, bounds: rect(0, 0, 500, 100), text: "E-mail", flags: visible),
            Node(id: 3, bounds: rect(0, 100, 500, 200), text: "a@b", hint: "you@example.com", error: "Not an address",
                 flags: visible.union([.focusable, .editable, .invalid]), labeledBy: 2),
        ]))
        let field = try element(plan, 3)
        #expect(field.label == "E-mail, you@example.com" && field.value == .text("a@b"))
        #expect(field.error == "Not an address")
        // A field that shows its hint has no value of its own.
        let hinted = makePlan(tree([appWindow(root: 1)], [
            Node(id: 1, children: [3], bounds: Self.screen, flags: visible),
            Node(id: 3, bounds: rect(0, 100, 500, 200), text: "you@example.com", hint: "you@example.com",
                 flags: visible.union([.focusable, .editable, .showingHint])),
        ]))
        #expect(try element(hinted, 3).value == nil)
    }

    @Test func disabledSelectedAndPartlyCheckedNodesSaySo() throws {
        let visible: Node.Flags = [.visible, .important]
        let plan = makePlan(tree([appWindow(root: 1)], [
            Node(id: 1, children: [2, 3, 4], bounds: Self.screen, flags: visible.union(.enabled)),
            Node(id: 2, bounds: rect(0, 0, 500, 100), text: "Send", flags: visible.union([.clickable, .focusable]),
                 actions: [.click]),
            Node(id: 3, bounds: rect(0, 100, 500, 200), text: "Inbox",
                 flags: visible.union([.clickable, .enabled, .selected]), actions: [.click]),
            Node(id: 4, bounds: rect(0, 200, 500, 300), text: "All", stateDescription: "Some",
                 flags: visible.union([.clickable, .enabled, .checkable, .partiallyChecked]), actions: [.click]),
        ]))
        #expect(try element(plan, 2).traits == [.button, .notEnabled])
        #expect(try element(plan, 3).traits == [.button, .selected])
        #expect(try element(plan, 4).value == .text("Some"))
    }

    @Test func aRegionTakesThePlaceOfTheNodeThatNamesIt() throws {
        let visible: Node.Flags = [.visible, .enabled, .important]
        let webRect = rect(0, 400, 1080, 1800)
        let tree = tree([appWindow(root: 1)], [
            Node(id: 1, children: [2, 3, 5], bounds: Self.screen, flags: visible),
            Node(id: 2, bounds: rect(0, 120, 300, 300), text: "Back", flags: visible.union(.clickable), actions: [.click]),
            Node(id: 3, children: [4], bounds: webRect, className: "android.webkit.WebView",
                 uniqueId: "app.iemu.idroid.region:65536", flags: visible.union(.focusable)),
            Node(id: 4, bounds: webRect, text: "inside", flags: visible),
            Node(id: 5, bounds: rect(0, 1900, 1080, 2000), text: "After", flags: visible.union(.clickable), actions: [.click]),
        ])
        let shown = makePlan(tree, regions: [AndroidAccessibilityRegion(id: 65536, rect: webRect)])
        #expect(shown.items == [
            .element(try element(shown, 2)), .region(65536), .element(try element(shown, 5)),
        ])
        // A WebView whose region is not shown is a node like any other.
        let hidden = makePlan(tree)
        #expect(hidden.elements.compactMap(\.node) == [2, 3, 5])
    }

    @Test func aRegionNoNodeNamesTakesTheNodeThatCoversIt() throws {
        let visible: Node.Flags = [.visible, .enabled, .important]
        // The native launcher's Home fills the home window; the status bar is over it.
        let tree = tree([
            Window(id: 1, kind: .system, layer: 30, bounds: Self.statusBar, root: 100),
            Window(id: 5, kind: .application, layer: 1, bounds: Self.screen, root: 1, title: "Home"),
        ], [
            Node(id: 100, children: [101], bounds: Self.statusBar, flags: visible),
            Node(id: 101, bounds: rect(40, 20, 200, 100), text: "9:41", flags: visible),
            Node(id: 1, bounds: Self.screen, className: "android.widget.FrameLayout", flags: visible),
        ])
        let home = AndroidAccessibilityRegion(id: 0xC000, rect: Self.screen)
        let plan = makePlan(tree, regions: [home])
        #expect(plan.items == [.element(try element(plan, 101)), .region(0xC000)])
        // A region that a node names is never matched by size elsewhere.
        let named = AndroidAccessibilityRegion(id: 65536, rect: Self.screen)
        var withName = tree
        _ = withName.apply(AndroidAccessibilityUpdate(sequence: 2, full: false, windows: tree.windows, nodes: [
            Node(id: 1, children: [2], bounds: Self.screen, flags: visible),
            Node(id: 2, parent: 1, bounds: rect(0, 0, 10, 10), uniqueId: "app.iemu.idroid.region:65536", flags: visible),
        ]))
        #expect(makePlan(withName, regions: [named]).items.last == .region(65536))
    }

    @Test func anApplicationThatGivesNothingOffersDirectTouch() throws {
        let tree = tree([appWindow(root: 1, title: "Game")], [
            Node(id: 1, children: [2], bounds: Self.screen, flags: [.visible, .enabled, .important]),
            Node(id: 2, bounds: Self.screen, className: "android.view.SurfaceView", flags: [.visible, .enabled]),
        ])
        let plan = makePlan(tree)
        let placeholder = try #require(plan.element(.window(10)))
        #expect(placeholder.label == "Game" && placeholder.node == nil && placeholder.actions == [.directTouch])
        #expect(placeholder.frame == Self.screen)
        #expect(plan.screenFocus == .window(10))
    }

    @Test func elementsKeepToTheirWindowAndDropWhatIsOutside() throws {
        let visible: Node.Flags = [.visible, .enabled, .important]
        let dialog = rect(100, 800, 980, 1600)
        let plan = makePlan(tree([Window(id: 3, kind: .application, layer: 2, bounds: dialog, root: 1, active: true)], [
            Node(id: 1, children: [2, 3], bounds: dialog, flags: visible),
            Node(id: 2, bounds: rect(50, 1500, 600, 1700), text: "Cut", flags: visible.union(.clickable), actions: [.click]),
            Node(id: 3, bounds: rect(1000, 0, 1080, 100), text: "Gone", flags: visible.union(.clickable), actions: [.click]),
        ]))
        #expect(try element(plan, 2).frame == rect(100, 1500, 600, 1600))
        #expect(plan.element(.node(3)) == nil)
    }

    @Test func theElementForANodeIsItsOwnOrItsSpokesmans() throws {
        let tree = probe()
        let plan = makePlan(tree)
        #expect(plan.element(standingFor: 22, in: tree)?.key == .node(20))
        #expect(plan.element(standingFor: 4, in: tree)?.key == .node(4))
        #expect(plan.element(standingFor: 2, in: tree) == nil)
    }

    // MARK: Actions

    @Test func voiceOversScrollsFindTheScrollingNode() {
        let visible: Node.Flags = [.visible, .enabled, .important]
        var tree = tree([appWindow(root: 1)], [
            Node(id: 1, children: [2], bounds: Self.screen, className: "androidx.viewpager2.widget.ViewPager2",
                 flags: visible.union(.scrollable), actions: [.scrollForward, .scrollBackward, .scrollRight, .scrollLeft]),
            Node(id: 2, children: [3], bounds: Self.screen, className: "androidx.recyclerview.widget.RecyclerView",
                 flags: visible.union(.scrollable), actions: [.scrollForward, .scrollDown]),
            Node(id: 3, bounds: rect(0, 0, 1080, 200), text: "Row", flags: visible.union(.clickable), actions: [.click]),
        ])
        #expect(tree.scroll(from: 3, .up)! == (2, .scrollDown))
        // The list cannot scroll back: the pager's scroll back is the next that does.
        #expect(tree.scroll(from: 3, .down)! == (1, .scrollBackward))
        #expect(tree.scroll(from: 3, .left)! == (1, .scrollRight))
        #expect(tree.scroll(from: 3, .right)! == (1, .scrollLeft))
        #expect(tree.scroll(from: 3, .next)! == (2, .scrollForward))
        _ = tree.apply(AndroidAccessibilityUpdate(sequence: 2, full: false, windows: tree.windows, nodes: [
            Node(id: 1, children: [2], bounds: Self.screen, flags: visible),
        ]))
        #expect(tree.scroll(from: 3, .previous) == nil)
    }

    @Test func movingPastAListsEdgeScrollsIt() throws {
        let tree = probe()
        let plan = makePlan(tree)
        // On from the row before the list to its first item: nothing to scroll back to.
        #expect(plan.edgeScroll(from: .node(20), to: .node(31), in: tree) == nil)
        // On to the list's last item: the list scrolls forward.
        let forward = try #require(plan.edgeScroll(from: .node(31), to: .node(32), in: tree))
        #expect(forward == (30, .scrollForward))
        // Back from the element after the list to its last item: the list scrolls no way back from there.
        #expect(plan.edgeScroll(from: .node(41), to: .node(32), in: tree) == nil)
        // A jump, by touch, scrolls nothing.
        #expect(plan.edgeScroll(from: .node(4), to: .node(32), in: tree) == nil)
        #expect(plan.edgeScroll(from: nil, to: .node(32), in: tree) == nil)
        // Back onto a list's first item, where the list scrolls back too.
        var back = tree
        _ = back.apply(AndroidAccessibilityUpdate(sequence: 2, full: false, windows: tree.windows, nodes: [
            Node(id: 30, parent: 2, children: [31, 32], bounds: rect(0, 1100, 1080, 1500), className: "android.widget.ListView",
                 flags: [.visible, .enabled, .important, .scrollable, .focusable],
                 actions: [.scrollForward, .scrollBackward], collection: Node.Collection(rows: 40, columns: 1)),
        ]))
        let backPlan = makePlan(back)
        let backward = try #require(backPlan.edgeScroll(from: .node(32), to: .node(31), in: back))
        #expect(backward == (30, .scrollBackward))
    }

    @Test func aListSaysWhichRowsShow() throws {
        let visible: Node.Flags = [.visible, .enabled, .important]
        let tree = tree([appWindow(root: 1)], [
            Node(id: 1, children: [2, 3], bounds: Self.screen, flags: visible.union(.scrollable),
                 actions: [.scrollForward], collection: Node.Collection(rows: 40, columns: 1)),
            Node(id: 2, children: [4], bounds: rect(0, 0, 100, 100), flags: visible,
                 item: Node.CollectionItem(row: 12, column: 0)),
            Node(id: 3, bounds: rect(0, 100, 100, 200), flags: visible, item: Node.CollectionItem(row: 13, column: 0, rowSpan: 2)),
            Node(id: 4, bounds: rect(0, 0, 100, 100), text: "Twelve", flags: visible,
                 item: Node.CollectionItem(row: 99, column: 0)),
        ])
        let rows = try #require(tree.shownRows(of: 1))
        #expect(rows == (12, 14, 40))
        #expect(tree.shownRows(of: 2) == nil)
    }

    @Test func slidersStepByTheirScrollsOrATwentieth() {
        let visible: Node.Flags = [.visible, .enabled, .important, .focusable]
        let tree = tree([appWindow(root: 1)], [
            Node(id: 1, children: [2, 3, 4], bounds: Self.screen, flags: visible),
            Node(id: 2, bounds: rect(0, 0, 500, 100), flags: visible, actions: [.scrollForward, .scrollBackward, .setProgress],
                 range: Node.Range(kind: .integer, minimum: 0, maximum: 100, current: 50)),
            Node(id: 3, bounds: rect(0, 100, 500, 200), flags: visible, actions: [.setProgress],
                 range: Node.Range(kind: .integer, minimum: 0, maximum: 10, current: 10)),
            Node(id: 4, bounds: rect(0, 200, 500, 300), flags: visible, actions: [.setProgress],
                 range: Node.Range(kind: .float, minimum: 0, maximum: 1, current: 0.5)),
        ])
        #expect(tree.adjustment(of: 2, increment: true) == .standard(.scrollForward))
        #expect(tree.adjustment(of: 2, increment: false) == .standard(.scrollBackward))
        #expect(tree.adjustment(of: 3, increment: true) == nil)
        #expect(tree.adjustment(of: 3, increment: false) == .setProgress(9))
        #expect(tree.adjustment(of: 4, increment: true) == .setProgress(0.55))
        #expect(tree.adjustment(of: 1, increment: true) == nil)
    }

    // MARK: Bridge, frames, values

    @Test func theBridgeRunsForTheAssistiveTechnologiesOfAGuestThatOffersIt() {
        #expect(!AndroidAccessibilityBridgeState(guestOffers: false, voiceOver: true).isOn)
        #expect(!AndroidAccessibilityBridgeState(guestOffers: true).isOn)
        let voiceOver = AndroidAccessibilityBridgeState(guestOffers: true, voiceOver: true)
        #expect(voiceOver.isOn && voiceOver.showsElements && voiceOver.explores)
        #expect(voiceOver.message == .state(on: true, explore: true))
        let switchControl = AndroidAccessibilityBridgeState(guestOffers: true, switchControl: true)
        #expect(switchControl.showsElements && !switchControl.explores)
        let kept = AndroidAccessibilityBridgeState(guestOffers: true, alwaysOn: true)
        #expect(kept.message == .state(on: true, explore: false))
        let forced = AndroidAccessibilityBridgeState(guestOffers: true, forced: true)
        #expect(forced.showsElements && !forced.explores)
        let direct = AndroidAccessibilityBridgeState(guestOffers: true, voiceOver: true, directTouch: true)
        #expect(direct.showsDirectTouch && !direct.showsElements && direct.message == .state(on: true, explore: false))
        #expect(AndroidAccessibilityBridgeState(guestOffers: true, directTouch: true).message == .state(on: false, explore: false))
    }

    @Test func guestPixelsMapIntoTheView() throws {
        // A 1080-pixel-wide guest drawn at a third, under a 20-point bar.
        let mapping = try #require(GuestPixelMapping(unitPixel: CGRect(x: 0, y: 20, width: 1.0 / 3, height: 1.0 / 3)))
        let frame = mapping.viewRect(rect(300, 600, 600, 900))
        #expect(abs(frame.minX - 100) < 1e-9 && abs(frame.minY - 220) < 1e-9)
        #expect(abs(frame.width - 100) < 1e-9 && abs(frame.height - 100) < 1e-9)
        #expect(GuestPixelMapping(unitPixel: nil) == nil)
        #expect(GuestPixelMapping(unitPixel: .zero) == nil)
    }

    @Test func valuesReadAsVoiceOverSpeaksThem() {
        let english = Locale(identifier: "en_US")
        #expect(AndroidAccessibilityElement.Value.toggle(true).spoken(locale: english) == "1")
        #expect(AndroidAccessibilityElement.Value.toggle(false).spoken(locale: english) == "0")
        #expect(AndroidAccessibilityElement.Value.fraction(0.25).spoken(locale: english) == "25%")
        #expect(AndroidAccessibilityElement.Value.text("Off").spoken(locale: english) == "Off")
    }

    @Test func overlapAndIntersection() {
        #expect(rect(0, 0, 10, 10).intersection(rect(5, 5, 20, 20)) == rect(5, 5, 10, 10))
        #expect(rect(0, 0, 10, 10).intersection(rect(10, 10, 20, 20)) == .zero)
        #expect(rect(0, 0, 10, 10).overlap(rect(0, 0, 10, 10)) == 1)
        #expect(abs(rect(0, 0, 10, 10).overlap(rect(0, 0, 10, 5)) - 0.5) < 1e-9)
    }
}
