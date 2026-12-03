// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The native Home: version 2 of layout.json (pages, folders, widgets), the
// screens a layout shows on a grid, where a drag lands, the edits, the app
// drawer's list, the drag tokens, the guest's offers and the weather widget's
// requests.
struct LauncherHomeTests {
    private static let names = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"]

    private static func key(_ name: String, user: Int = 0) -> LauncherAppKey {
        let package = "com.example.\(name.lowercased())"
        return LauncherAppKey(component: AndroidComponent(identifier: "\(package)/\(package).Main")!, user: user)
    }

    private static let apps = names.map { LauncherApp(key: key($0), label: $0) }
    private static let (a, b, c, d, e, f) = (key("Alpha"), key("Bravo"), key("Charlie"), key("Delta"), key("Echo"),
                                            key("Foxtrot"))

    private static func folder(_ id: String, _ keys: LauncherAppKey..., name: String = "") -> LauncherItem {
        .folder(LauncherFolder(id: id, name: name, apps: keys))
    }

    private static func widget(_ id: String, _ kind: LauncherWidgetKind, _ columns: Int, _ rows: Int) -> LauncherWidget {
        LauncherWidget(id: id, kind: kind, span: LauncherSpan(columns: columns, rows: rows))
    }

    private static func widget(_ id: String, _ columns: Int, _ rows: Int) -> LauncherWidget {
        widget(id, .clock, columns, rows)
    }

    private static func pages(_ pages: [[LauncherItem]], hidden: [LauncherAppKey] = []) -> LauncherLayout {
        LauncherLayout(version: 2, pages: pages, hidden: hidden)
    }

    private static func apps(_ keys: LauncherAppKey...) -> [LauncherItem] {
        keys.map(LauncherItem.app)
    }

    /// Each screen's cells as "id@column,row".
    private func places(_ screens: [LauncherScreen]) -> [[String]] {
        screens.map { screen in
            screen.cells.map { cell in
                let name: String = switch cell.id {
                case let .app(key): String(key.component.packageName.split(separator: ".").last ?? "")
                case let .folder(id), let .widget(id): id
                }
                return "\(name)@\(cell.column),\(cell.row)"
            }
        }
    }

    // MARK: The file

    @Test func aVersion2LayoutSurvivesItsFile() throws {
        let layout = Self.pages([
            [.app(Self.a), Self.folder("f1", Self.b, Self.c, name: "Spiele 🎮"), .widget(Self.widget("w1", 2, 2))],
            [.widget(LauncherWidget(id: "w-2", kind: .android, span: LauncherSpan(columns: 4, rows: 3),
                                    provider: Self.key("Delta", user: 10))),
             .widget(Self.widget("w_3", .weather, 2, 1)), .app(Self.key("Echo", user: 10))],
        ], hidden: [Self.f])
        #expect(try LauncherLayout.decode(layout.encoded()) == layout)
        #expect(try LauncherLayout.decode(Data(#"{"version":2}"#.utf8)) == LauncherLayout(version: 2))
        // A folder may leave out its name; a kind this side does not know is kept.
        let other = try LauncherLayout.decode(Data(#"""
            {"version":2,"pages":[[{"type":"folder","id":"f","apps":[]},
            {"type":"widget","id":"w","kind":"future.kind-2","span":[3,1]}]]}
            """#.utf8))
        #expect(other == Self.pages([[Self.folder("f"),
                                      .widget(Self.widget("w", LauncherWidgetKind(rawValue: "future.kind-2"), 3, 1))]]))
    }

    @Test func versionOneIsOnePageOfApps() throws {
        let one = try LauncherLayout.decode(Data(#"""
            {"version":1,"items":[{"component":"com.example.alpha/com.example.alpha.Main","user":0}],
            "hidden":[{"component":"com.example.bravo/com.example.bravo.Main","user":0}]}
            """#.utf8))
        #expect(one == LauncherLayout(version: 1, pages: [[.app(Self.a)]], hidden: [Self.b]))
        // Written for a launcher that takes version 1 alone: a folder's apps
        // in its place, no widget, the pages one after the other.
        var rich = Self.pages([[.app(Self.a), .widget(Self.widget("w", 2, 2)), Self.folder("f", Self.b, Self.c)],
                               [.app(Self.d)]], hidden: [Self.e])
        rich.version = 1
        #expect(try LauncherLayout.decode(rich.encoded()) == LauncherLayout(items: [Self.a, Self.b, Self.c, Self.d],
                                                                            hidden: [Self.e]))
        #expect(rich.arranges(like: Self.pages(rich.pages, hidden: [Self.e])))
    }

    @Test func aVersion2FileOutOfShapeIsRefusedWhole() throws {
        let app = #"{"type":"app","component":"com.example.alpha/com.example.alpha.Main","user":0}"#
        let refused = [
            #"{"version":2,"pages":{}}"#,
            #"{"version":2,"pages":[{}]}"#,
            #"{"version":2,"pages":[[1]]}"#,
            #"{"version":2,"pages":[[{"component":"com.example.alpha/com.example.alpha.Main","user":0}]]}"#,
            #"{"version":2,"pages":[[{"type":"shortcut","id":"s"}]]}"#,
            #"{"version":2,"pages":[[{"type":"app","component":"alpha","user":0}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","apps":[]}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"a b","apps":[]}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"\#(String(repeating: "x", count: 65))","apps":[]}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"f","name":7,"apps":[]}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"f","name":"\#(String(repeating: "é", count: 257))","apps":[]}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"f"}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"f","apps":[1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"f","apps":[{"component":"alpha","user":0}]}]]}"#,
            #"{"version":2,"pages":[[{"type":"folder","id":"f","apps":[]}],[{"type":"widget","id":"f","kind":"clock","span":[1,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"Clock","span":[1,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","span":[1,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"clock","span":[0,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"clock","span":[13,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"clock","span":[1,1,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"clock","span":[true,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"clock","span":[1.5,1]}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"android","span":[1,1],"provider":"a.b/a.b.C"}]]}"#,
            #"{"version":2,"pages":[[{"type":"widget","id":"w","kind":"android","span":[1,1],"provider":"x","user":0}]]}"#,
            #"{"version":2,"pages":[[\#(app)]],"hidden":"none"}"#,
        ]
        for json in refused {
            #expect(throws: LauncherFileError.malformed, "\(json)") { try LauncherLayout.decode(Data(json.utf8)) }
        }
        // A folder's apps count among Home's entries.
        let many = Array(repeating: #"{"component":"a.b/a.b.C","user":0}"#,
                         count: LauncherLayout.maximumEntries).joined(separator: ",")
        #expect(throws: LauncherFileError.malformed) {
            try LauncherLayout.decode(Data(#"{"version":2,"pages":[[{"type":"folder","id":"f","apps":[\#(many)]}]]}"#.utf8))
        }
        #expect(throws: LauncherFileError.unsupportedVersion) {
            try LauncherLayout.decode(Data(#"{"version":4,"pages":[]}"#.utf8))
        }
    }

    @Test func aNewIDIsOneNoItemHas() {
        let layout = Self.pages([[Self.folder("f", Self.a, Self.b), .widget(Self.widget("w", 1, 1))]])
        let id = layout.newID()
        #expect(LauncherLayout.validID(id))
        #expect(id != "f" && id != "w")
    }

    // MARK: Screens

    @Test func appsTheLayoutDoesNotPlaceGoAtTheEndOfTheLastPage() {
        let layout = Self.pages([Self.apps(Self.c), [Self.folder("f", Self.a, Self.e)]], hidden: [Self.b])
        let effective = LauncherArrangement.effective(layout, apps: Self.apps)
        #expect(effective == Self.pages([Self.apps(Self.c), [Self.folder("f", Self.a, Self.e), .app(Self.d), .app(Self.f)]],
                                        hidden: [Self.b]))
        #expect(LauncherArrangement.effective(LauncherLayout(version: 2), apps: Array(Self.apps.prefix(2)))
            == Self.pages([Self.apps(Self.a, Self.b)]))
        #expect(LauncherArrangement.effective(effective, apps: Self.apps) == effective)
    }

    @Test func anAppShowsOnceAndAFolderWithItsAppsThatShow() {
        let absent = Self.key("Golf")
        let layout = Self.pages([[.app(Self.a), Self.folder("f", Self.b, absent, Self.a), .app(Self.b),
                                  Self.folder("g", absent), .app(Self.c), .app(absent)]], hidden: [Self.c])
        let screens = LauncherArrangement.screens(layout, apps: Self.apps, grid: LauncherGrid(columns: 4, rows: 4))
        #expect(places(screens) == [["alpha@0,0", "f@1,0"]])
        #expect(screens[0].cells[1].item == .folder(LauncherFolder(id: "f", name: "", apps: [Self.b, absent, Self.a]),
                                                    apps: [Self.apps[1]]))
        #expect(screens[0].cells.map(\.index) == [0, 1])
        #expect(LauncherArrangement.screens(LauncherLayout(), apps: [], grid: LauncherGrid(columns: 4, rows: 4))
            == [LauncherScreen(page: 0, cells: [])])
    }

    @Test func aPageTakesAsManyScreensAsItNeeds() {
        let layout = Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.d, Self.e), Self.apps(Self.f)])
        let screens = LauncherArrangement.screens(layout, apps: Self.apps, grid: LauncherGrid(columns: 2, rows: 2))
        #expect(places(screens) == [["alpha@0,0", "bravo@1,0", "charlie@0,1", "delta@1,1"], ["echo@0,0"],
                                    ["foxtrot@0,0"]])
        #expect(screens.map(\.page) == [0, 0, 1])
        #expect(screens[1].cells[0].index == 4)
    }

    @Test func appsFillTheRowsBesideAWidget() {
        let layout = Self.pages([[.widget(Self.widget("w", 2, 2))] + Self.apps(Self.a, Self.b, Self.c, Self.d, Self.e)])
        let screens = LauncherArrangement.screens(layout, apps: Self.apps, grid: LauncherGrid(columns: 4, rows: 3))
        #expect(places(screens) == [["w@0,0", "alpha@2,0", "bravo@3,0", "charlie@2,1", "delta@3,1", "echo@0,2"]])
        // A widget after the apps of a row takes the next rows; one too large is cut to the screen.
        let wide = Self.pages([Self.apps(Self.a) + [.widget(Self.widget("w", 6, 1)), .widget(Self.widget("v", 2, 9))]])
        let cut = LauncherArrangement.screens(wide, apps: Self.apps, grid: LauncherGrid(columns: 4, rows: 3))
        #expect(places(cut) == [["alpha@0,0", "w@0,1"], ["v@0,0"]])
        #expect(cut[0].cells[1].span == LauncherSpan(columns: 4, rows: 1))
        #expect(cut[1].cells[0].span == LauncherSpan(columns: 2, rows: 3))
    }

    @Test func theGridFitsTheArea() {
        #expect(LauncherGrid.fitting(width: 366, height: 690) == LauncherGrid(columns: 4, rows: 6))
        #expect(LauncherGrid.fitting(width: 1000, height: 900) == LauncherGrid(columns: 8, rows: 7))
        #expect(LauncherGrid.fitting(width: 100, height: 100) == LauncherGrid(columns: 4, rows: 3))
        #expect(LauncherGrid.fitting(width: .nan, height: -1) == LauncherGrid(columns: 4, rows: 3))
    }

    // MARK: Drops

    @Test func aDropLandsByWhereItIsOverTheScreen() {
        let layout = Self.pages([[.widget(Self.widget("w", 2, 2))] + Self.apps(Self.a, Self.b, Self.c)
                                 + [Self.folder("f", Self.d, Self.e)]])
        let grid = LauncherGrid(columns: 4, rows: 3)
        let screen = LauncherArrangement.screens(layout, apps: Self.apps, grid: grid)[0]
        func drop(_ id: LauncherItemID, _ column: Double, _ row: Double) -> LauncherDrop? {
            LauncherArrangement.drop(id, column: column, row: row, on: screen, grid: grid, layout: layout)
        }
        // Over the middle of an icon an app combines; off it, it takes the place.
        #expect(drop(.app(Self.f), 2.5, 0.4) == .combine(.app(Self.a)))
        #expect(drop(.app(Self.f), 3.5, 1.4) == .combine(.folder("f")))
        #expect(drop(.app(Self.f), 2.05, 0.4) == .onto(.app(Self.a)))
        #expect(drop(.app(Self.f), 2.5, 0.9) == .onto(.app(Self.a)))
        #expect(drop(.folder("f"), 2.5, 0.4) == .onto(.app(Self.a)))
        #expect(drop(.widget("w"), 2.5, 0.4) == .onto(.app(Self.a)))
        #expect(drop(.app(Self.f), 1.5, 1.5) == .onto(.widget("w")))
        #expect(drop(.app(Self.a), 2.5, 0.5) == nil)
        // An empty cell: after what comes before it.
        #expect(drop(.app(Self.a), 3.5, 2.5) == .place(page: 0, index: 5))
        #expect(drop(.app(Self.a), 9, 9) == .place(page: 0, index: 5))
        // A new page.
        let new = LauncherScreen(page: 1, cells: [])
        #expect(LauncherArrangement.drop(.app(Self.a), column: 0.5, row: 0.5, on: new, grid: grid, layout: layout)
            == .place(page: 1, index: 0))
    }

    // MARK: Edits

    @Test func twoAppsMakeAFolderInTheTargetsPlace() {
        let layout = Self.pages([Self.apps(Self.a, Self.b, Self.c)])
        let made = LauncherArrangement.dropping(.app(Self.c), .combine(.app(Self.a)), in: layout, newID: "n")
        #expect(made == Self.pages([[Self.folder("n", Self.a, Self.c), .app(Self.b)]]))
        let joined = LauncherArrangement.dropping(.app(Self.b), .combine(.folder("n")), in: made, newID: "x")
        #expect(joined == Self.pages([[Self.folder("n", Self.a, Self.c, Self.b)]]))
        // An app already in the folder, and a folder onto an app, make nothing.
        #expect(LauncherArrangement.combining(Self.a, onto: .folder("n"), in: joined, newID: "x") == joined)
        #expect(LauncherArrangement.dropping(.folder("n"), .combine(.app(Self.d)), in: joined, newID: "x") == joined)
        // From the drawer, onto an app.
        let hidden = Self.pages([Self.apps(Self.a)], hidden: [Self.d])
        #expect(LauncherArrangement.combining(Self.d, onto: .app(Self.a), in: hidden, newID: "n")
            == Self.pages([[Self.folder("n", Self.a, Self.d)]]))
    }

    @Test func aFolderOfOneAppLeftDissolvesIntoIt() {
        let layout = Self.pages([[Self.folder("f", Self.a, Self.c), .app(Self.b)]])
        #expect(LauncherArrangement.takingOut(Self.c, of: "f", in: layout) == Self.pages([Self.apps(Self.a, Self.c, Self.b)]))
        #expect(LauncherArrangement.removing(.app(Self.a), in: layout) == Self.pages([Self.apps(Self.c, Self.b)],
                                                                                    hidden: [Self.a]))
        #expect(LauncherArrangement.moving(.app(Self.c), page: 0, index: 2, in: layout)
            == Self.pages([Self.apps(Self.a, Self.b, Self.c)]))
        #expect(LauncherArrangement.takingOut(Self.b, of: "f", in: layout) == layout)
    }

    @Test func anAppMovesInAndAlongAFolder() {
        let layout = Self.pages([[Self.folder("f", Self.a, Self.b, Self.c), .app(Self.d)]])
        #expect(LauncherArrangement.inserting(Self.a, intoFolder: "f", at: 3, in: layout)
            == Self.pages([[Self.folder("f", Self.b, Self.c, Self.a), .app(Self.d)]]))
        #expect(LauncherArrangement.inserting(Self.c, intoFolder: "f", at: 0, in: layout)
            == Self.pages([[Self.folder("f", Self.c, Self.a, Self.b), .app(Self.d)]]))
        #expect(LauncherArrangement.inserting(Self.d, intoFolder: "f", at: 1, in: layout)
            == Self.pages([[Self.folder("f", Self.a, Self.d, Self.b, Self.c)]]))
    }

    @Test func aMovedItemTakesItsTargetsPlace() {
        let layout = Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.d), Self.apps(Self.e)])
        func drop(_ id: LauncherAppKey, _ drop: LauncherDrop) -> LauncherLayout {
            LauncherArrangement.dropping(.app(id), drop, in: layout, newID: "n")
        }
        #expect(drop(Self.a, .onto(.app(Self.c))) == Self.pages([Self.apps(Self.b, Self.c, Self.a, Self.d), Self.apps(Self.e)]))
        #expect(drop(Self.d, .onto(.app(Self.b))) == Self.pages([Self.apps(Self.a, Self.d, Self.b, Self.c), Self.apps(Self.e)]))
        #expect(drop(Self.a, .place(page: 0, index: 4)) == Self.pages([Self.apps(Self.b, Self.c, Self.d, Self.a),
                                                                       Self.apps(Self.e)]))
        #expect(drop(Self.a, .place(page: 1, index: 0)) == Self.pages([Self.apps(Self.b, Self.c, Self.d),
                                                                       Self.apps(Self.a, Self.e)]))
        // A page past the last is a new one; a page left empty is gone.
        #expect(drop(Self.b, .place(page: 2, index: 0)) == Self.pages([Self.apps(Self.a, Self.c, Self.d), Self.apps(Self.e),
                                                                       Self.apps(Self.b)]))
        #expect(drop(Self.e, .place(page: 0, index: 0)) == Self.pages([Self.apps(Self.e, Self.a, Self.b, Self.c, Self.d)]))
        // A widget and a folder move like an app.
        let mixed = Self.pages([[.widget(Self.widget("w", 2, 1)), Self.folder("f", Self.a, Self.b), .app(Self.c)]])
        #expect(LauncherArrangement.dropping(.widget("w"), .onto(.app(Self.c)), in: mixed, newID: "n")
            == Self.pages([[Self.folder("f", Self.a, Self.b), .app(Self.c), .widget(Self.widget("w", 2, 1))]]))
        #expect(LauncherArrangement.dropping(.folder("f"), .place(page: 1, index: 0), in: mixed, newID: "n")
            == Self.pages([[.widget(Self.widget("w", 2, 1)), .app(Self.c)], [Self.folder("f", Self.a, Self.b)]]))
    }

    @Test func removingFromHomeLeavesTheAppInTheDrawer() {
        let layout = Self.pages([[.app(Self.a), .widget(Self.widget("w", 2, 1)), Self.folder("f", Self.b, Self.c)],
                                 Self.apps(Self.d)])
        let noFolder = LauncherArrangement.removing(.folder("f"), in: layout)
        #expect(noFolder == Self.pages([[.app(Self.a), .widget(Self.widget("w", 2, 1))], Self.apps(Self.d)],
                                       hidden: [Self.b, Self.c]))
        // The apps Home does not show come back only from the drawer.
        #expect(LauncherArrangement.effective(noFolder, apps: Self.apps)
            == Self.pages([[.app(Self.a), .widget(Self.widget("w", 2, 1))], Self.apps(Self.d, Self.e, Self.f)],
                          hidden: [Self.b, Self.c]))
        #expect(LauncherArrangement.removing(.widget("w"), in: noFolder)
            == Self.pages([Self.apps(Self.a), Self.apps(Self.d)], hidden: [Self.b, Self.c]))
        #expect(LauncherArrangement.removing(.app(Self.d), in: noFolder)
            == Self.pages([[.app(Self.a), .widget(Self.widget("w", 2, 1))]], hidden: [Self.b, Self.c, Self.d]))
        #expect(LauncherArrangement.removing(.app(Self.e), in: noFolder) == noFolder)
    }

    @Test func anAppFromTheDrawerGoesOnTheFirstPageWithRoom() {
        let grid = LauncherGrid(columns: 2, rows: 2)
        let layout = Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.d), Self.apps(Self.e)], hidden: [Self.f])
        #expect(LauncherArrangement.adding(Self.f, in: layout, apps: Self.apps, grid: grid)
            == Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.d), Self.apps(Self.e, Self.f)]))
        let full = Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.d)], hidden: [Self.f])
        #expect(LauncherArrangement.adding(Self.f, in: full, apps: Self.apps, grid: grid)
            == Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.d), Self.apps(Self.f)]))
        // An app on Home stays where it is.
        let folded = Self.pages([[Self.folder("f", Self.a, Self.b)]])
        #expect(LauncherArrangement.adding(Self.a, in: folded, apps: Self.apps, grid: grid) == folded)
        // An app that does not show takes no room.
        let absent = Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.key("Golf"))], hidden: [Self.f])
        #expect(LauncherArrangement.adding(Self.f, in: absent, apps: Self.apps, grid: grid)
            == Self.pages([Self.apps(Self.a, Self.b, Self.c, Self.key("Golf"), Self.f)]))
    }

    @Test func aNewWidgetGoesFirstOnItsPageOrAloneAfterIt() {
        let grid = LauncherGrid(columns: 2, rows: 2)
        let clock = Self.widget("w", 2, 1)
        let layout = Self.pages([Self.apps(Self.a, Self.b), Self.apps(Self.c)])
        #expect(LauncherArrangement.adding(clock, page: 0, in: layout, apps: Self.apps, grid: grid)
            == Self.pages([[.widget(clock)] + Self.apps(Self.a, Self.b), Self.apps(Self.c)]))
        let big = Self.widget("w", 2, 2)
        #expect(LauncherArrangement.adding(big, page: 0, in: layout, apps: Self.apps, grid: grid)
            == Self.pages([Self.apps(Self.a, Self.b), [.widget(big)], Self.apps(Self.c)]))
        #expect(LauncherArrangement.adding(big, page: 0, in: LauncherLayout(version: 2), apps: Self.apps, grid: grid)
            == Self.pages([[.widget(big)]]))
    }

    @Test func aFolderNameIsOneLineWithinTheLongestName() {
        let layout = Self.pages([[Self.folder("f", Self.a, Self.b)]])
        #expect(LauncherArrangement.renaming("f", to: " Games\nand more ", in: layout)
            == Self.pages([[Self.folder("f", Self.a, Self.b, name: "Games and more")]]))
        let flags = String(repeating: "🇹🇼", count: 100)
        let renamed = LauncherArrangement.folder("f", in: LauncherArrangement.renaming("f", to: flags, in: layout))
        #expect(renamed?.name == String(repeating: "🇹🇼", count: 64))
        #expect(LauncherArrangement.renaming("g", to: "x", in: layout) == layout)
    }

    @Test func anEditKeepsWhatDoesNotShowAndPlacesAnAppOnce() {
        let absent = Self.key("Golf")
        let layout = Self.pages([[.app(absent), .app(Self.a), Self.folder("f", Self.b, Self.a), .app(Self.b),
                                  .widget(Self.widget("f", 1, 1)), .app(Self.c)], []], hidden: [Self.c, Self.c])
        #expect(LauncherArrangement.normalized(layout) == Self.pages([Self.apps(absent, Self.a, Self.b)],
                                                                     hidden: [Self.c]))
        #expect(LauncherArrangement.normalized(LauncherLayout(version: 1, pages: [[]])) == LauncherLayout(version: 1))
    }

    // MARK: The drawer, drags and offers

    @Test func theDrawerListsByLabelAndFindsIgnoringCaseDiacriticsAndWidth() {
        let labels = ["Zebra", "émile", "Apple", "banana", "Écrire", "app 10", "app 9"]
        let apps = labels.enumerated().map { index, label in
            LauncherApp(key: Self.key("App\(index)"), label: label)
        }
        let locale = Locale(identifier: "en_US")
        func list(_ query: String) -> [String] { LauncherDrawer.apps(apps, matching: query, locale: locale).map(\.label) }
        #expect(list("") == ["app 9", "app 10", "Apple", "banana", "Écrire", "émile", "Zebra"])
        #expect(list("E") == ["Apple", "Écrire", "émile", "Zebra"])
        #expect(list(" EMI ") == ["émile"])
        #expect(list("ＡＰＰＬ") == ["Apple"])
        #expect(list("kiwi").isEmpty)
        // The same app twice is listed once; another user's copy is its own.
        let twice = [apps[2], apps[2], LauncherApp(key: Self.key("App2", user: 10), label: "Apple")]
        #expect(LauncherDrawer.apps(twice, locale: locale).map(\.key.user) == [0, 10])
    }

    @Test func aDragCarriesItsItem() {
        let ids: [LauncherItemID] = [.app(Self.key("Alpha", user: 10)), .folder("f-1"), .widget("w_2")]
        for id in ids { #expect(LauncherDragToken.id(LauncherDragToken.token(id)) == id) }
        #expect(LauncherDragToken.token(.app(Self.a)) == "idroid-home:app:0:com.example.alpha/com.example.alpha.Main")
        for token in ["", "hello", "idroid-home:app:-1:com.example.alpha/com.example.alpha.Main",
                      "idroid-home:app:0:alpha", "idroid-home:folder:a b", "idroid-home:widget:", "idroid-home:pin:x"] {
            #expect(LauncherDragToken.id(token) == nil, "\(token)")
        }
    }

    @Test func theGuestsHelloSaysWhatItsLauncherTakes() {
        #expect(LauncherHomeOffers() == LauncherHomeOffers(capabilities: ["launcher", "launcher.info"]))
        let offers = LauncherHomeOffers(capabilities: ["launcher", "launcher.layout2", "launcher.search"])
        #expect(offers.layout2 && offers.search && !offers.panels && !offers.layout3 && !offers.library)
        #expect(offers.layoutVersion == 2 && LauncherHomeOffers().layoutVersion == 1)
        let three = LauncherHomeOffers(capabilities: ["launcher.layout2", "launcher.layout3", "launcher.library"])
        #expect(three.layout3 && three.library && three.layoutVersion == 3)
        // Version 3 comes with version 2.
        #expect(!LauncherHomeOffers(capabilities: ["launcher.layout3"]).layout3)
        #expect(LauncherHomeOffers(capabilities: ["launcher", "launcher.cards", "launcher.panels"]).panels)
    }

    // MARK: Weather

    @Test func theWeatherRequestCarriesTheLocationToATenthOfADegree() throws {
        let url = try #require(LauncherWeather.url(latitude: 25.0478, longitude: 121.5319))
        #expect(url.absoluteString == "https://api.open-meteo.com/v1/forecast?latitude=25.0&longitude=121.5"
            + "&current=temperature_2m,weather_code,is_day")
        #expect(LauncherWeather.tenth(-33.86) == "-33.9")
        #expect(LauncherWeather.tenth(-0.04) == "0.0")
        #expect(LauncherWeather.url(latitude: 91, longitude: 0) == nil)
        #expect(LauncherWeather.url(latitude: .nan, longitude: 0) == nil)
        #expect(LauncherWeather.url(latitude: 0, longitude: -181) == nil)
    }

    @Test func theWeatherAnswerIsReadStrictly() {
        let answer = #"{"latitude":25,"current":{"time":"2026-12-03T10:00","interval":900,"temperature_2m":21.4,"#
            + #""weather_code":61,"is_day":0}}"#
        #expect(LauncherWeather.report(Data(answer.utf8))
            == LauncherWeatherReport(celsius: 21.4, condition: .rain, day: false))
        #expect(LauncherWeather.report(Data(#"{"current":{"temperature_2m":-3,"weather_code":0}}"#.utf8))
            == LauncherWeatherReport(celsius: -3, condition: .clear, day: true))
        for bad in [#"{}"#, #"{"current":{"temperature_2m":true,"weather_code":0}}"#,
                    #"{"current":{"temperature_2m":1,"weather_code":"61"}}"#,
                    #"{"current":{"temperature_2m":1,"weather_code":2.5}}"#, "[]", "rain"] {
            #expect(LauncherWeather.report(Data(bad.utf8)) == nil, "\(bad)")
        }
    }

    @Test func weatherCodesNameTheSky() {
        let expected: [Int: LauncherWeatherCondition] = [
            0: .clear, 1: .mainlyClear, 2: .partlyCloudy, 3: .overcast, 45: .fog, 48: .fog, 53: .drizzle,
            57: .freezingDrizzle, 65: .rain, 66: .freezingRain, 73: .snow, 77: .snowGrains, 81: .rainShowers,
            86: .snowShowers, 95: .thunderstorm, 99: .thunderstormHail, 4: .unknown, -1: .unknown,
        ]
        for (code, condition) in expected { #expect(LauncherWeatherCondition(code: code) == condition, "\(code)") }
    }

    @Test func theWeatherIsRequestedAtMostEveryHalfHour() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = LauncherWeatherSchedule()
        #expect(schedule.due(at: start))
        schedule.requested(at: start)
        #expect(!schedule.due(at: start.addingTimeInterval(60)))
        #expect(schedule.wait(at: start.addingTimeInterval(60)) == 1740)
        #expect(schedule.due(at: start.addingTimeInterval(1800)))
        #expect(schedule.due(at: start.addingTimeInterval(-10)))
    }
}
