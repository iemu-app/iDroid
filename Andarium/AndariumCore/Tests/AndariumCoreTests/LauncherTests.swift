// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation
import Testing
@testable import AndariumCore

// The native launcher: its host services messages, the files iDroidLauncher
// writes and how the host reads them, Home's order and edits, the recent
// tasks and their frames, the status bar's appearance, and the gesture bar.
struct LauncherTests {
    private static let mail = AndroidComponent(identifier: "com.example.mail/com.example.mail.MainActivity")!
    private static let maps = AndroidComponent(identifier: "com.example.maps/com.example.maps.Maps")!
    private static let notes = AndroidComponent(identifier: "com.example.notes/com.example.notes.List$Main")!
    private static let clock = AndroidComponent(identifier: "com.example.clock/com.example.clock.Clock")!

    private static func key(_ component: AndroidComponent, user: Int = 0) -> LauncherAppKey {
        LauncherAppKey(component: component, user: user)
    }

    private static func app(_ component: AndroidComponent, _ label: String, user: Int = 0) -> LauncherApp {
        LauncherApp(key: key(component, user: user), label: label)
    }

    private func roundTrip(_ message: HostServicesMessage) throws -> HostServicesMessage {
        var decoder = HostServicesDecoder()
        let messages = try decoder.feed(try message.frame())
        #expect(messages.count == 1)
        return try #require(messages.first)
    }

    private func header(_ message: HostServicesMessage) throws -> (String, Data) {
        let frame = try message.frame()
        let headerLength = Int(frame[0]) | Int(frame[1]) << 8
        let header = String(decoding: frame[8..<(8 + headerLength)], as: UTF8.self)
        return (header, frame.subdata(in: (8 + headerLength)..<frame.count))
    }

    private func decode(_ header: String, body: Data = Data()) throws -> HostServicesMessage {
        try HostServicesMessage.decode(header: Data(header.utf8), body: body)
    }

    // MARK: Messages

    @Test func everyLauncherMessageSurvivesItsFrame() throws {
        let layout = LauncherLayout(items: [Self.key(Self.mail), Self.key(Self.maps, user: 10)],
                                    hidden: [Self.key(Self.notes)])
        let messages: [LauncherMessage] = [
            .role(home: true),
            .role(home: false),
            .home(LauncherHomeState(visible: true, region: 7, navigation: .gestures, gestureInset: 66)),
            .home(LauncherHomeState(visible: false, region: 7, navigation: .buttons, gestureInset: 0)),
            .home(LauncherHomeState(visible: false, region: 7, navigation: .gestures, gestureInset: 66, rotation: 3)),
            .splitSelect(task: 31, position: .second),
            .files(changed: ["apps", "icons"], generation: 12),
            .tasks(LauncherTaskList(tasks: [
                LauncherTask(id: 31, component: Self.mail, label: "Mail", user: 0),
                LauncherTask(id: 29, component: nil, label: "", user: 10),
            ], foreground: 31)),
            .tasks(LauncherTaskList(tasks: [], foreground: nil)),
            .tasks(LauncherTaskList(tasks: [
                LauncherTask(id: 31, component: Self.mail, label: "Mail", user: 0, split: 30),
                LauncherTask(id: 30, component: Self.maps, label: "Maps", user: 0, split: 31),
            ], foreground: 30)),
            .tasks(LauncherTaskList(tasks: [
                LauncherTask(id: 40, component: Self.notes, label: "Notes", user: 0,
                             window: LauncherTask.Window(running: true, visible: false, freeform: true)),
            ], foreground: nil)),
            .bar(LauncherBar(smallestWidth: 1024, kind: .taskbar, shown: true, height: 112)),
            .overview(.toggle),
            .overview(.show),
            .overview(.hide),
            .overview(.back),
            .bar(LauncherBar(smallestWidth: 820, kind: .buttons, shown: true, height: 96, dark: true, keyboard: true)),
            .bar(LauncherBar(smallestWidth: 393, kind: .none, shown: false, height: 0)),
            .open(Self.key(Self.maps, user: 10)),
            .task(id: 31, action: .front),
            .task(id: 29, action: .remove),
            .split(first: 31, second: 29),
            .goHome(),
            .goHome(animate: false),
            .goHome(animate: false, cards: true),
            .open(Self.key(Self.mail), animate: false),
            .task(id: 31, action: .front, animate: false),
            .mode(.phone),
            .mode(.tablet),
            .mode(.pc),
            .back,
            .panel(.notifications),
            .panel(.settings),
            .task(id: 40, action: .minimize),
            .cards(shown: true),
            .cards(shown: false),
            .layout(layout),
            .layout(LauncherLayout(version: 2)),
            .layout(LauncherLayout(version: 3, grid: LauncherGrid(columns: 4, rows: 6))),
            .layout(LauncherLayout(version: 3, pages: [[.app(Self.key(Self.maps))]], grid: LauncherGrid(columns: 6, rows: 5),
                                   places: [.app(Self.key(Self.maps)): LauncherSlot(column: 5, row: 4)],
                                   dock: [.app(Self.key(Self.mail))],
                                   today: [LauncherWidget(id: "t", kind: .weather, span: LauncherSpan(columns: 4, rows: 2))])),
            .layout(LauncherLayout(version: 2, pages: [[
                .app(Self.key(Self.mail)),
                .folder(LauncherFolder(id: "f1", name: "Work", apps: [Self.key(Self.maps), Self.key(Self.notes)])),
                .widget(LauncherWidget(id: "w1", kind: .clock, span: LauncherSpan(columns: 2, rows: 2))),
            ]], hidden: [Self.key(Self.clock)])),
            .appearance(darkIcons: true),
            .info(Self.key(Self.notes)),
            .search(query: "weather in Taipei"),
        ]
        for message in messages {
            #expect(try roundTrip(.launcher(message)) == .launcher(message))
        }
    }

    @Test func theHostsMessagesAreTheProtocolsFrames() throws {
        #expect(try header(.launcher(.goHome())).0 == #"{"t":"launcher.home.go"}"#)
        // The host draws the motion: Android plays none of its own.
        #expect(try header(.launcher(.goHome(animate: false))).0 == #"{"animate":false,"t":"launcher.home.go"}"#)
        // Home comes under the cards, which stay open.
        #expect(try header(.launcher(.goHome(animate: false, cards: true))).0
            == #"{"animate":false,"cards":true,"t":"launcher.home.go"}"#)
        #expect(try header(.launcher(.open(Self.key(Self.maps, user: 10), animate: false))).0
            == #"{"animate":false,"component":"com.example.maps\/com.example.maps.Maps","t":"launcher.open","user":10}"#)
        #expect(try header(.launcher(.task(id: 4, action: .front, animate: false))).0
            == #"{"action":"front","animate":false,"id":4,"t":"launcher.task"}"#)
        #expect(try header(.launcher(.open(Self.key(Self.maps, user: 10)))).0
            == #"{"component":"com.example.maps\/com.example.maps.Maps","t":"launcher.open","user":10}"#)
        #expect(try header(.launcher(.task(id: 4, action: .remove))).0 == #"{"action":"remove","id":4,"t":"launcher.task"}"#)
        #expect(try header(.launcher(.appearance(darkIcons: false))).0 == #"{"darkIcons":false,"t":"launcher.appearance"}"#)
        #expect(try header(.launcher(.split(first: 7, second: 3))).0 == #"{"first":7,"second":3,"t":"launcher.split"}"#)
        #expect(try header(.launcher(.mode(.tablet))).0 == #"{"mode":"tablet","t":"launcher.mode"}"#)
        #expect(try header(.launcher(.back)).0 == #"{"t":"launcher.back"}"#)
        #expect(try header(.launcher(.panel(.settings))).0 == #"{"panel":"settings","t":"launcher.panel"}"#)
        #expect(try header(.launcher(.task(id: 4, action: .minimize))).0 == #"{"action":"minimize","id":4,"t":"launcher.task"}"#)
        let layout = LauncherLayout(items: [Self.key(Self.mail)], hidden: [])
        let (layoutHeader, body) = try header(.launcher(.layout(layout)))
        #expect(layoutHeader == #"{"t":"launcher.layout"}"#)
        #expect(String(decoding: body, as: UTF8.self)
            == #"{"hidden":[],"items":[{"component":"com.example.mail\/com.example.mail.MainActivity","user":0}],"version":1}"#)
        #expect(HostServicesStream.capabilities.contains("launcher"))
        #expect(try header(.launcher(.search(query: "café"))).0 == #"{"query":"café","t":"launcher.search"}"#)
        let pages = LauncherLayout(version: 2, pages: [[
            .app(Self.key(Self.mail)),
            .folder(LauncherFolder(id: "f1", name: "Work", apps: [Self.key(Self.maps, user: 10)])),
            .widget(LauncherWidget(id: "w1", kind: .android, span: LauncherSpan(columns: 4, rows: 2),
                                   provider: Self.key(Self.clock))),
        ]])
        let expected = #"{"hidden":[],"pages":[[{"component":"com.example.mail\/com.example.mail.MainActivity","#
            + #""type":"app","user":0},{"apps":[{"component":"com.example.maps\/com.example.maps.Maps","user":10}],"#
            + #""id":"f1","name":"Work","type":"folder"},{"id":"w1","kind":"android","#
            + #""provider":"com.example.clock\/com.example.clock.Clock","span":[4,2],"type":"widget","user":0}]],"#
            + #""version":2}"#
        #expect(String(decoding: try header(.launcher(.layout(pages))).1, as: UTF8.self) == expected)
    }

    @Test func theGuestsMessagesAreReadStrictly() throws {
        let home = try decode(#"{"t":"launcher.home","visible":true,"region":3,"nav":"gestures","gestureInset":63}"#)
        #expect(home == .launcher(.home(LauncherHomeState(visible: true, region: 3, navigation: .gestures, gestureInset: 63))))
        // A number is no boolean, and a boolean no number.
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.home","visible":1,"region":3}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.home","visible":true,"region":true}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) { try decode(#"{"t":"launcher.role"}"#) }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.overview","action":"spin"}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.tasks","tasks":[{"label":"no id"}]}"#)
        }
        // A mode this side does not know leaves the guest its touches; an
        // inset out of range is brought into it.
        let unknown = try decode(#"{"t":"launcher.home","visible":false,"region":3,"nav":"pie","gestureInset":-5}"#)
        #expect(unknown == .launcher(.home(LauncherHomeState(visible: false, region: 3, navigation: .buttons, gestureInset: 0))))
        let huge = try decode(#"{"t":"launcher.home","visible":true,"region":3,"nav":"gestures","gestureInset":99999}"#)
        #expect(huge == .launcher(.home(LauncherHomeState(visible: true, region: 3, navigation: .gestures,
                                                           gestureInset: LauncherHomeState.largestInset))))
        #expect(try decode(#"{"t":"launcher.spin"}"#) == .unknown(type: "launcher.spin"))
    }

    @Test func androidsRotationIsOneOfFourQuarterTurns() throws {
        let turned = try decode(#"{"t":"launcher.home","visible":false,"region":3,"nav":"gestures","gestureInset":63,"rotation":1}"#)
        #expect(turned == .launcher(.home(LauncherHomeState(visible: false, region: 3, navigation: .gestures,
                                                             gestureInset: 63, rotation: 1))))
        // An older guest says none; one out of range is no turn either.
        for rotation in ["", #","rotation":4"#, #","rotation":-1"#, #","rotation":"1""#] {
            let home = try decode(#"{"t":"launcher.home","visible":true,"region":3"# + rotation + "}")
            guard case let .launcher(.home(state)) = home else { Issue.record("not a home: \(home)"); continue }
            #expect(state.rotation == 0)
        }
        #expect(try header(.launcher(.home(LauncherHomeState(visible: true, region: 3, navigation: .buttons,
                                                             gestureInset: 0)))).0.contains("rotation") == false)
    }

    @Test func homeSaysWhetherTheShadeIsOverWhatShows() throws {
        let open = try decode(#"{"t":"launcher.home","visible":false,"region":3,"nav":"gestures","gestureInset":63,"shade":true}"#)
        #expect(open == .launcher(.home(LauncherHomeState(visible: false, region: 3, navigation: .gestures,
                                                           gestureInset: 63, shade: true))))
        // An older guest says nothing of it.
        for shade in ["", #","shade":false"#, #","shade":"true""#] {
            let home = try decode(#"{"t":"launcher.home","visible":true,"region":3"# + shade + "}")
            guard case let .launcher(.home(state)) = home else { Issue.record("not a home: \(home)"); continue }
            #expect(state.shade == false)
        }
        let state = LauncherHomeState(visible: false, region: 3, navigation: .buttons, gestureInset: 0, shade: true)
        #expect(try decode(header(.launcher(.home(state))).0) == .launcher(.home(state)))
        #expect(try header(.launcher(.home(LauncherHomeState(visible: true, region: 3, navigation: .buttons,
                                                             gestureInset: 0)))).0.contains("shade") == false)
    }

    @Test func aSplitRequestNamesItsTaskAndSide() throws {
        #expect(try decode(#"{"t":"launcher.split.select","task":12,"position":"first"}"#)
            == .launcher(.splitSelect(task: 12, position: .first)))
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.split.select","task":12,"position":"middle"}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.split.select","position":"second"}"#)
        }
    }

    @Test func aBarThisSideDoesNotKnowIsNotDrawn() throws {
        let bar = try decode(#"{"t":"launcher.bar","sw":834,"kind":"pie","shown":true,"height":-3,"dark":1}"#)
        #expect(bar == .launcher(.bar(LauncherBar(smallestWidth: 834, kind: .none, shown: true, height: 0))))
        guard case let .launcher(.bar(state)) = bar else { return }
        #expect(!state.drawn)
        #expect(LauncherBar(smallestWidth: 834, kind: .gestures, shown: true, height: 48).drawn)
        #expect(!LauncherBar(smallestWidth: 834, kind: .gestures, shown: false, height: 48).drawn)
        #expect(throws: HostServicesMessage.Failure.malformed) {
            try decode(#"{"t":"launcher.bar","kind":"buttons","shown":true,"height":96}"#)
        }
        #expect(throws: HostServicesMessage.Failure.malformed) { try decode(#"{"t":"launcher.mode","mode":"watch"}"#) }
    }

    @Test func theThreeButtonBarOverHomeIsTheGuests() {
        let home = LauncherHomeState(visible: true, region: 0xC000, navigation: .buttons, gestureInset: 126)
        #expect(home.navigationBar == 126)
        var gestures = home
        gestures.navigation = .gestures
        #expect(gestures.navigationBar == nil)
        var hidden = home
        hidden.visible = false
        #expect(hidden.navigationBar == nil)
        var none = home
        none.gestureInset = 0
        #expect(none.navigationBar == nil)
    }

    @Test func aScreenUnder600dpIsAPhones() {
        #expect(LauncherMode.of(smallestWidth: 393) == .phone)
        #expect(LauncherMode.of(smallestWidth: 599) == .phone)
        #expect(LauncherMode.of(smallestWidth: 600) == .tablet)
        #expect(LauncherMode.of(smallestWidth: 1024) == .tablet)
        // PC mode is a tablet's, chosen, with a guest that has desktop windows.
        #expect(LauncherMode.of(smallestWidth: 393, desktopChosen: true, desktopOffered: true) == .phone)
        #expect(LauncherMode.of(smallestWidth: 820, desktopChosen: true, desktopOffered: true) == .pc)
        #expect(LauncherMode.of(smallestWidth: 820, desktopChosen: true, desktopOffered: false) == .tablet)
        #expect(LauncherMode.of(smallestWidth: 820, desktopChosen: false, desktopOffered: true) == .tablet)
        // Only a tablet's screen offers the choice, and only with desktop windows.
        #expect(LauncherMode.offersChoice(smallestWidth: 834, desktopOffered: true))
        #expect(!LauncherMode.offersChoice(smallestWidth: 599, desktopOffered: true))
        #expect(!LauncherMode.offersChoice(smallestWidth: 834, desktopOffered: false))
    }

    @Test func theTaskbarShowsTheOpenWindowsInTheOrderTheyOpened() throws {
        func window(_ running: Bool, _ visible: Bool, _ freeform: Bool) -> LauncherTask.Window {
            LauncherTask.Window(running: running, visible: visible, freeform: freeform)
        }
        let list = LauncherTaskList(tasks: [
            LauncherTask(id: 12, component: Self.mail, label: "Mail", user: 0, window: window(true, true, true)),
            LauncherTask(id: 9, component: Self.maps, label: "Maps", user: 0, window: window(true, false, true)),
            LauncherTask(id: 15, component: Self.notes, label: "Notes", user: 0, window: window(true, true, false)),
            LauncherTask(id: 3, component: Self.clock, label: "Clock", user: 0, window: window(false, false, false)),
            LauncherTask(id: 2, component: nil, label: "", user: 0),
        ], foreground: 12)
        #expect(list.openWindows.map(\.id) == [9, 12, 15])
        // The window in front minimizes; a minimized one, or one behind, comes to the front.
        #expect(list.taskbarAction(for: list.tasks[0]) == .minimize)
        #expect(list.taskbarAction(for: list.tasks[1]) == .front)
        #expect(list.tasks[1].window?.minimized == true)
        #expect(list.taskbarAction(for: list.tasks[2]) == .front)
        // Window state comes whole or not at all.
        let partial = try decode(#"{"t":"launcher.tasks","foreground":null,"tasks":[{"id":1,"label":"A","user":0,"running":true}]}"#)
        #expect(partial == .launcher(.tasks(LauncherTaskList(tasks: [LauncherTask(id: 1, component: nil, label: "A", user: 0)]))))
    }

    @Test func aTaskWithoutAComponentKeepsItsLabelAndTheListIsBounded() throws {
        let entries = (0..<100).map { #"{"id":\#($0),"component":"not a component","label":"Task\n\#($0)","user":0}"# }
        let message = try decode(#"{"t":"launcher.tasks","foreground":null,"tasks":[\#(entries.joined(separator: ","))]}"#)
        guard case let .launcher(.tasks(list)) = message else {
            Issue.record("not a task list: \(message)")
            return
        }
        #expect(list.tasks.count == LauncherTaskList.maximumTasks)
        #expect(list.tasks[0] == LauncherTask(id: 0, component: nil, label: "Task 0", user: 0))
        #expect(list.foreground == nil)
    }

    // MARK: Files

    @Test func appsAreReadInTheLaunchersOrder() throws {
        let json = """
        {"version": 1, "generation": 5, "future": [1, 2], "apps": [
          {"component": "com.example.maps/com.example.maps.Maps", "label": "Maps", "user": 0, "badge": 3},
          {"component": "com.example.mail/com.example.mail.MainActivity", "label": " Mail\\nbox ", "user": 10},
          {"component": "com.example.maps/com.example.maps.Maps", "label": "Maps again", "user": 0}
        ]}
        """
        let apps = try LauncherApps.decode(Data(json.utf8))
        #expect(apps.generation == 5)
        #expect(apps.apps == [
            LauncherApp(key: Self.key(Self.maps), label: "Maps", badge: 3),
            LauncherApp(key: Self.key(Self.mail, user: 10), label: "Mail box", badge: 0),
        ])
    }

    @Test func anAppsFileOutOfShapeIsRefusedWhole() throws {
        let good = #"{"component":"com.example.maps/com.example.maps.Maps","label":"Maps","user":0}"#
        let cases: [(String, LauncherFileError)] = [
            (#"{"version":2,"generation":1,"apps":[]}"#, .unsupportedVersion),
            (#"{"generation":1,"apps":[]}"#, .malformed),
            (#"{"version":1,"apps":[]}"#, .malformed),
            (#"{"version":1,"generation":1,"apps":{}}"#, .malformed),
            (#"{"version":1,"generation":1,"apps":[\#(good),{"component":"maps","label":"x","user":0}]}"#, .malformed),
            (#"{"version":1,"generation":1,"apps":[{"component":"a.b/a.b.C","label":"x","user":true}]}"#, .malformed),
            (#"{"version":1,"generation":1,"apps":[{"component":"a.b/a.b.C","label":"x","user":-1}]}"#, .malformed),
            (#"{"version":1,"generation":1,"apps":[{"component":"a.b/a.b.C","label":"x","user":0,"badge":-2}]}"#, .malformed),
            (#"{"version":1,"generation":1,"apps":[{"component":"a.b/a.b.C","user":0}]}"#, .malformed),
            ("[1, 2]", .malformed),
            ("not json", .malformed),
        ]
        for (json, error) in cases {
            #expect(throws: error, "\(json)") { try LauncherApps.decode(Data(json.utf8)) }
        }
        let many = Array(repeating: good, count: LauncherApps.maximumApps + 1).joined(separator: ",")
        #expect(throws: LauncherFileError.malformed) {
            try LauncherApps.decode(Data(#"{"version":1,"generation":1,"apps":[\#(many)]}"#.utf8))
        }
        #expect(throws: LauncherFileError.tooLarge) {
            try LauncherApps.decode(Data(count: LauncherApps.maximumBytes + 1))
        }
    }

    @Test func aLabelIsOneLineOfAtMostTheLongestLabel() throws {
        let long = String(repeating: "あ", count: 300)
        let json = #"{"version":1,"generation":1,"apps":[{"component":"a.b/a.b.C","label":"\#(long)\t\u0007","user":0}]}"#
        let label = try LauncherApps.decode(Data(json.utf8)).apps[0].label
        #expect(label == String(repeating: "あ", count: LauncherApps.longestLabel))
    }

    @Test func aLayoutSurvivesItsFile() throws {
        let layout = LauncherLayout(items: [Self.key(Self.maps), Self.key(Self.mail, user: 10)], hidden: [Self.key(Self.notes)])
        #expect(try LauncherLayout.decode(layout.encoded()) == layout)
        #expect(try LauncherLayout.decode(Data(#"{"version":1}"#.utf8)) == LauncherLayout(items: []))
        #expect(throws: LauncherFileError.malformed) {
            try LauncherLayout.decode(Data(#"{"version":1,"items":[{"component":"a.b/a.b.C"}]}"#.utf8))
        }
        #expect(throws: LauncherFileError.malformed) {
            try LauncherLayout.decode(Data(#"{"version":1,"hidden":"all"}"#.utf8))
        }
        #expect(throws: LauncherFileError.unsupportedVersion) {
            try LauncherLayout.decode(Data(#"{"version":4,"items":[]}"#.utf8))
        }
    }

    @Test func anIconIsNamedByItsComponentsDigest() {
        #expect(LauncherFiles.iconName(for: Self.mail)
            == "301b76c96270c2719f1d1951d5f7374170a57f76d6b198d44b807efa5410490c.png")
    }

    @Test func onlyNamesThatNeedNoEscapeAreUsed() {
        #expect(LauncherFiles.hostName("app.iemu.idroid.launcher") == "app.iemu.idroid.launcher")
        #expect(LauncherFiles.hostName("layout.json") == "layout.json")
        #expect(LauncherFiles.hostName("Layout.json") == nil)
        #expect(LauncherFiles.hostName("é.json") == nil)
        #expect(LauncherFiles.hostName("a/b") == nil)
        #expect(LauncherFiles.hostName("..") == nil)
        #expect(LauncherFiles.hostName("") == nil)
    }

    /// A data folder holding the launcher's folder, removed by the caller.
    private func dataFolder() throws -> (root: URL, launcher: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launcher-\(UUID().uuidString)")
        let launcher = LauncherFiles.folder.reduce(root) { $0.appendingPathComponent($1) }
        try FileManager.default.createDirectory(at: launcher.appendingPathComponent("icons"),
                                                withIntermediateDirectories: true)
        return (root, launcher)
    }

    @Test func theHostReadsOnlyRegularFilesWithinTheirLimit() throws {
        let (root, launcher) = try dataFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{}".utf8).write(to: launcher.appendingPathComponent("apps.json"))
        #expect(try LauncherFiles.read(["apps.json"], in: root, limit: 10) == Data("{}".utf8))
        #expect(throws: LauncherFileError.missing) { try LauncherFiles.read(["layout.json"], in: root, limit: 10) }
        #expect(throws: LauncherFileError.tooLarge) { try LauncherFiles.read(["apps.json"], in: root, limit: 1) }
        #expect(throws: LauncherFileError.refused) { try LauncherFiles.read(["icons"], in: root, limit: 10) }
        #expect(throws: LauncherFileError.refused) { try LauncherFiles.read(["Apps.json"], in: root, limit: 10) }
        #expect(mkfifo(launcher.appendingPathComponent("fifo").path, 0o600) == 0)
        #expect(throws: LauncherFileError.refused) { try LauncherFiles.read(["fifo"], in: root, limit: 10) }
        #expect(throws: LauncherFileError.missing) {
            try LauncherFiles.read(["apps.json"], in: root.appendingPathComponent("absent"), limit: 10)
        }
    }

    @Test func aSymbolicLinkAnywhereInThePathIsRefused() throws {
        let (root, launcher) = try dataFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside.json")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: launcher.appendingPathComponent("apps.json"),
                                                   withDestinationURL: outside)
        #expect(throws: LauncherFileError.refused) { try LauncherFiles.read(["apps.json"], in: root, limit: 100) }
        // A linked folder on the way.
        let files = root.appendingPathComponent("data/app.iemu.idroid.launcher/files")
        let moved = root.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: files, to: moved)
        try FileManager.default.createSymbolicLink(at: files, withDestinationURL: moved)
        try Data("{}".utf8).write(to: moved.appendingPathComponent("launcher/layout.json"))
        #expect(throws: LauncherFileError.refused) { try LauncherFiles.read(["layout.json"], in: root, limit: 100) }
    }

    // MARK: Home

    @Test func theStatusBarIconsAreDarkOverALightHome() {
        #expect(abs(LauncherAppearance.luminance(red: 1, green: 1, blue: 1) - 1) < 1e-9)
        #expect(LauncherAppearance.luminance(red: 0, green: 0, blue: 0) == 0)
        #expect(LauncherAppearance.darkIcons(luminances: [0.9, 0.7]))
        #expect(!LauncherAppearance.darkIcons(luminances: [0.02, 0.05]))
        // Just either side of where black and white contrast alike.
        #expect(LauncherAppearance.darkIcons(luminances: [0.18]))
        #expect(!LauncherAppearance.darkIcons(luminances: [0.178]))
        #expect(!LauncherAppearance.darkIcons(luminances: []))
    }

    // MARK: Tasks

    @Test func aSidewaysSwipeGoesAlongTheRecentTasks() {
        let tasks = [3, 2, 1].map { LauncherTask(id: $0, component: nil, label: "\($0)", user: 0) }
        var list = LauncherTaskList(tasks: tasks, foreground: 3)
        #expect(list.target(of: .previous)?.id == 2)
        #expect(list.target(of: .next) == nil)
        list.foreground = 2
        #expect(list.target(of: .previous)?.id == 1)
        #expect(list.target(of: .next)?.id == 3)
        list.foreground = 1
        #expect(list.target(of: .previous) == nil)
        // From Home, to the most recent.
        list.foreground = nil
        #expect(list.target(of: .previous)?.id == 3)
        #expect(list.target(of: .next) == nil)
        list.foreground = 99
        #expect(list.target(of: .previous)?.id == 3)
        #expect(list.removing(3) == LauncherTaskList(tasks: Array(tasks.dropFirst()), foreground: 99))
        #expect(LauncherTaskList(tasks: tasks, foreground: 2).removing(2).foreground == nil)
    }

    @Test func theTwoTasksOfASplitScreenShareACard() {
        let list = LauncherTaskList(tasks: [
            LauncherTask(id: 9, component: Self.mail, label: "Mail", user: 0),
            LauncherTask(id: 8, component: Self.maps, label: "Maps", user: 0, split: 6),
            LauncherTask(id: 7, component: Self.notes, label: "Notes", user: 0, split: 5),
            LauncherTask(id: 6, component: Self.clock, label: "Clock", user: 0, split: 8),
            LauncherTask(id: 5, component: nil, label: "", user: 0),
        ], foreground: 8)
        // The pair takes the place of its more recent task; a task that names
        // a partner who does not name it back has a card of its own.
        #expect(list.cards.map { $0.map(\.id) } == [[9], [8, 6], [7], [5]])
        #expect(LauncherTaskList().cards.isEmpty)
    }

    @Test func theFramesOfTheMostRecentlyShownTasksAreKept() {
        var thumbnails = LauncherThumbnails<String>(capacity: 2)
        thumbnails.record("a", for: 1)
        thumbnails.record("b", for: 2)
        thumbnails.record("a2", for: 1)
        thumbnails.record("c", for: 3)
        #expect(thumbnails[1] == "a2")
        #expect(thumbnails[2] == nil)
        #expect(thumbnails[3] == "c")
        thumbnails.retain([3])
        #expect(thumbnails[1] == nil)
        #expect(thumbnails.count == 1)
        thumbnails.record("d", for: 4)
        #expect(thumbnails[3] == "c")
    }

    @Test func theFrameIsCopiedOnlyWhileATaskIsWhatShows() {
        let list = LauncherTaskList(tasks: [LauncherTask(id: 5, component: nil, label: "", user: 0)], foreground: 5)
        #expect(LauncherCapture.task(list, homeVisible: false, overviewShown: false, active: true, gesture: false) == 5)
        #expect(LauncherCapture.task(list, homeVisible: true, overviewShown: false, active: true, gesture: false) == nil)
        #expect(LauncherCapture.task(list, homeVisible: false, overviewShown: true, active: true, gesture: false) == nil)
        #expect(LauncherCapture.task(list, homeVisible: false, overviewShown: false, active: false, gesture: false) == nil)
        #expect(LauncherCapture.task(list, homeVisible: false, overviewShown: false, active: true, gesture: true) == nil)
        // The shade over the app is not the app's frame.
        #expect(LauncherCapture.task(list, homeVisible: false, overviewShown: false, shade: true, active: true,
                                     gesture: false) == nil)
        let home = LauncherTaskList(tasks: list.tasks, foreground: nil)
        #expect(LauncherCapture.task(home, homeVisible: false, overviewShown: false, active: true, gesture: false) == nil)
    }

    // MARK: Gesture bar (a phone's; LauncherMotionTests has a large screen's)

    /// Plays a path of (x, y, time) points through a gesture.
    private func play(_ path: [(Double, Double, Double)], ticks: [Double] = []) -> LauncherGesture.Outcome {
        LauncherMotionTests.play(path, ticks: ticks, track: LauncherGestureTrack())
    }

    @Test func aSwipeUpGoesHome() {
        // Quick and short.
        #expect(play([(200, 800, 0), (200, 780, 0.02), (200, 740, 0.05), (200, 700, 0.08)]) == .home)
        // Slow but far.
        #expect(play([(200, 800, 0), (200, 760, 0.3), (200, 720, 0.6), (200, 660, 0.9), (200, 650, 1.0)]) == .home)
        // Slow and short.
        #expect(play([(200, 800, 0), (200, 780, 0.3), (200, 760, 0.6), (200, 750, 0.9)]) == .cancel)
        // A tap.
        #expect(play([(200, 800, 0), (201, 801, 0.1)]) == .cancel)
    }

    /// A tap in the bar is for the application under it; a swipe takes its
    /// touch from the application as soon as it is one, up or sideways, and
    /// one that catches an app on its way back was never the application's.
    @Test func aTouchIsAndroidsUntilItIsASwipe() {
        for (x, y) in [(200.0, 760.0), (260.0, 800.0)] {
            var gesture = LauncherGesture()
            #expect(!gesture.leavesTouchToAndroid)
            gesture.begin(at: CGPoint(x: 200, y: 800), time: 0)
            #expect(gesture.leavesTouchToAndroid)
            gesture.move(to: CGPoint(x: 203, y: 796), time: 0.05)
            gesture.tick(at: 1)
            #expect(gesture.leavesTouchToAndroid)
            gesture.move(to: CGPoint(x: x, y: y), time: 1.1)
            #expect(!gesture.leavesTouchToAndroid)
            // Back where it began, it is still the swipe's.
            gesture.move(to: CGPoint(x: 200, y: 800), time: 1.2)
            #expect(!gesture.leavesTouchToAndroid)
            _ = gesture.end(at: CGPoint(x: 200, y: 800), time: 1.3)
            #expect(!gesture.leavesTouchToAndroid)
        }
        var caught = LauncherGesture()
        caught.begin(at: CGPoint(x: 200, y: 800), time: 0, caught: CGPoint(x: 0, y: 40))
        #expect(!caught.leavesTouchToAndroid)
    }

    @Test func aSwipeUpAndAPauseOpensTheCards() {
        let up: [(Double, Double, Double)] = [(200, 800, 0), (200, 760, 0.05), (200, 700, 0.1)]
        let ticks = stride(from: 0.116, to: 0.6, by: 0.016).map { $0 }
        #expect(play(up + [(200, 700, 0.6)], ticks: ticks) == .overview)
        // Paused, then flicked on up: Home.
        #expect(play(up + [(200, 699, 0.5), (200, 640, 0.53), (200, 560, 0.56)], ticks: ticks) == .home)
        // Paused, then pulled back down: back to the frame.
        #expect(play(up + [(200, 700, 0.5), (200, 760, 0.53), (200, 820, 0.56)], ticks: ticks) == .cancel)
        // Too low for a pause to count.
        let low: [(Double, Double, Double)] = [(200, 800, 0), (200, 780, 0.05), (200, 760, 0.1), (200, 760, 0.6)]
        #expect(play(low, ticks: ticks) == .cancel)
    }

    @Test func aSidewaysSwipeSwitchesTasks() {
        #expect(play([(100, 800, 0), (140, 802, 0.05), (220, 805, 0.15), (230, 805, 0.2)]) == .switchTask(.previous))
        #expect(play([(300, 800, 0), (260, 798, 0.05), (180, 796, 0.15), (170, 796, 0.2)]) == .switchTask(.next))
        // Short and slow.
        #expect(play([(100, 800, 0), (115, 800, 0.2), (130, 800, 0.4), (130, 800, 0.6)]) == .cancel)
        // Short but quick.
        #expect(play([(100, 800, 0), (115, 800, 0.01), (140, 800, 0.03), (160, 800, 0.05)]) == .switchTask(.previous))
        // Thrown back the other way.
        #expect(play([(100, 800, 0), (180, 800, 0.2), (170, 800, 0.22), (150, 800, 0.24)]) == .cancel)
    }

    @Test func theFrameShrinksWithTheSwipe() {
        var gesture = LauncherGesture()
        gesture.begin(at: CGPoint(x: 0, y: 800), time: 0)
        #expect(gesture.card == 0)
        gesture.move(to: CGPoint(x: 0, y: 740), time: 0.1)
        #expect(gesture.phase == .vertical)
        #expect(gesture.distance == 60)
        #expect(abs(gesture.card - 60 / gesture.track.cardTravel) < 1e-9)
        // A phone has no dock.
        #expect(gesture.dock == 0)
        gesture.cancel()
        #expect(gesture.phase == .idle)
        #expect(gesture.release == nil)
        #expect(gesture.end(at: .zero, time: 1) == .cancel)
        // A release is kept until the next gesture begins.
        gesture.begin(at: CGPoint(x: 0, y: 800), time: 2)
        gesture.move(to: CGPoint(x: 0, y: 700), time: 2.1)
        #expect(gesture.end(at: CGPoint(x: 0, y: 690), time: 2.12) == .home)
        #expect(gesture.release?.distance == 110)
        gesture.begin(at: CGPoint(x: 0, y: 800), time: 3)
        #expect(gesture.release == nil)
    }
}
