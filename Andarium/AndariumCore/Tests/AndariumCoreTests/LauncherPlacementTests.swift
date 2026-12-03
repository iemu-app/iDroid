// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// Version 3 of Home: layout.json with items at cells, the dock and the Today
// page, the move from version 2 and between grids, the screens, the drops
// and the edits on a grid, and the dock's content.
struct LauncherPlacementTests {
    private static let names = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot", "Golf", "Hotel"]

    private static func key(_ name: String, user: Int = 0) -> LauncherAppKey {
        let package = "com.example.\(name.lowercased())"
        return LauncherAppKey(component: AndroidComponent(identifier: "\(package)/\(package).Main")!, user: user)
    }

    private static let apps = names.map { LauncherApp(key: key($0), label: $0) }
    private static let (a, b, c, d, e, f) = (key("Alpha"), key("Bravo"), key("Charlie"), key("Delta"), key("Echo"),
                                            key("Foxtrot"))
    private static let (g, h) = (key("Golf"), key("Hotel"))

    /// A 3×2 grid with a dock of 2, small enough to fill.
    private static let small = LauncherHomeShape(grid: LauncherGrid(columns: 3, rows: 2), dockCapacity: 2)

    private static func folder(_ id: String, _ keys: LauncherAppKey..., name: String = "") -> LauncherItem {
        .folder(LauncherFolder(id: id, name: name, apps: keys))
    }

    private static func widget(_ id: String, _ columns: Int, _ rows: Int, kind: LauncherWidgetKind = .clock)
        -> LauncherWidget {
        LauncherWidget(id: id, kind: kind, span: LauncherSpan(columns: columns, rows: rows))
    }

    /// A version 3 layout from pages of (item, column, row).
    private static func layout(_ pages: [[(LauncherItem, Int, Int)]], dock: [LauncherItem] = [],
                               today: [LauncherWidget] = [], hidden: [LauncherAppKey] = [],
                               grid: LauncherGrid = small.grid) -> LauncherLayout {
        var places: [LauncherItemID: LauncherSlot] = [:]
        let items = pages.map { page in
            page.map { item, column, row in
                places[item.id] = LauncherSlot(column: column, row: row)
                return item
            }
        }
        return LauncherLayout(version: 3, pages: items, hidden: hidden, grid: grid, places: places, dock: dock,
                              today: today)
    }

    private static func name(_ id: LauncherItemID) -> String {
        switch id {
        case let .app(key): String(key.component.packageName.split(separator: ".").last ?? "")
        case let .folder(id), let .widget(id): id
        }
    }

    /// Each page's items as "name@column,row", in the page's order.
    private func places(_ layout: LauncherLayout) -> [[String]] {
        layout.pages.map { page in
            page.map { item in
                let slot = layout.places[item.id]
                return "\(Self.name(item.id))@\(slot.map { "\($0.column),\($0.row)" } ?? "-")"
            }
        }
    }

    private func dock(_ layout: LauncherLayout) -> [String] {
        layout.dock.map { Self.name($0.id) }
    }

    // MARK: The file

    @Test func aVersion3LayoutSurvivesItsFile() throws {
        let layout = Self.layout([
            [(.app(Self.a), 2, 0), (Self.folder("f", Self.b, Self.c, name: "Work"), 0, 1)],
            [(.widget(Self.widget("w", 2, 2)), 1, 0)],
        ], dock: [.app(Self.d), Self.folder("g", Self.e, Self.f)], today: [Self.widget("t", 3, 2, kind: .weather)],
           hidden: [Self.g])
        #expect(try LauncherLayout.decode(layout.encoded()) == layout)
        let text = String(decoding: Self.layout([[(.app(Self.a), 2, 1)]]).encoded(), as: UTF8.self)
        #expect(text == #"{"dock":[],"grid":[3,2],"hidden":[],"pages":[[{"at":[2,1],"#
            + #""component":"com.example.alpha\/com.example.alpha.Main","type":"app","user":0}]],"today":[],"version":3}"#)
        // Absent lists are empty.
        #expect(try LauncherLayout.decode(Data(#"{"version":3,"grid":[4,6]}"#.utf8))
            == LauncherLayout(version: 3, grid: LauncherGrid(columns: 4, rows: 6)))
    }

    @Test func aVersion3FileOutOfShapeIsRefusedWhole() {
        let app = #""type":"app","component":"com.example.alpha/com.example.alpha.Main","user":0"#
        let other = #""type":"app","component":"com.example.bravo/com.example.bravo.Main","user":0"#
        let refused = [
            #"{"version":3}"#,
            #"{"version":3,"grid":[0,6]}"#,
            #"{"version":3,"grid":[13,6]}"#,
            #"{"version":3,"grid":[4]}"#,
            #"{"version":3,"grid":[4,6],"pages":[[{\#(app)}]]}"#,
            #"{"version":3,"grid":[4,6],"pages":[[{\#(app),"at":[4,0]}]]}"#,
            #"{"version":3,"grid":[4,6],"pages":[[{\#(app),"at":[0,-1]}]]}"#,
            #"{"version":3,"grid":[4,6],"pages":[[{\#(app),"at":[0.5,0]}]]}"#,
            #"{"version":3,"grid":[4,6],"pages":[[{\#(app),"at":[1,1]},{\#(other),"at":[1,1]}]]}"#,
            #"{"version":3,"grid":[4,6],"pages":[[{"type":"widget","id":"w","kind":"clock","span":[2,2],"at":[3,0]}]]}"#,
            #"{"version":3,"grid":[4,6],"pages":[[{"type":"widget","id":"w","kind":"clock","span":[2,2],"at":[0,0]},{\#(app),"at":[1,1]}]]}"#,
            #"{"version":3,"grid":[4,6],"dock":[{"type":"widget","id":"w","kind":"clock","span":[1,1]}]}"#,
            #"{"version":3,"grid":[4,6],"dock":{}}"#,
            #"{"version":3,"grid":[4,6],"today":[{\#(app)}]}"#,
            #"{"version":3,"grid":[4,6],"today":[{"type":"widget","id":"w","kind":"clock","span":[1,1]}],"dock":[{"type":"folder","id":"w","apps":[]}]}"#,
            #"{"version":3,"grid":[4,6],"pages":[{}]}"#,
        ]
        for json in refused {
            #expect(throws: LauncherFileError.malformed, "\(json)") { try LauncherLayout.decode(Data(json.utf8)) }
        }
        let crowded = Array(repeating: #"{\#(app)}"#, count: LauncherLayout.largestDock + 1).joined(separator: ",")
        #expect(throws: LauncherFileError.malformed) {
            try LauncherLayout.decode(Data(#"{"version":3,"grid":[4,6],"dock":[\#(crowded)]}"#.utf8))
        }
    }

    // MARK: Shapes and moves between versions

    @Test func aPhoneIsFourBySixAndATabletSixByFiveTurnedAsTheScreenIs() {
        #expect(LauncherHomeShape.of(.phone) == LauncherHomeShape(grid: LauncherGrid(columns: 4, rows: 6), dockCapacity: 4))
        #expect(LauncherHomeShape.of(.tablet) == LauncherHomeShape.tablet)
        #expect(LauncherHomeShape.of(.pc) == LauncherHomeShape(grid: LauncherGrid(columns: 6, rows: 5), dockCapacity: 6))
        #expect(LauncherHomeShape.phone.grid(width: 390, height: 844) == LauncherGrid(columns: 4, rows: 6))
        #expect(LauncherHomeShape.phone.grid(width: 844, height: 390) == LauncherGrid(columns: 6, rows: 4))
        #expect(LauncherHomeShape.tablet.grid(width: 1194, height: 834) == LauncherGrid(columns: 6, rows: 5))
        #expect(LauncherHomeShape.tablet.grid(width: 834, height: 1194) == LauncherGrid(columns: 5, rows: 6))
    }

    @Test func aVersion2LayoutKeepsItsPagesFoldersAndWidgetsOnTheGrid() {
        let old = LauncherLayout(version: 2, pages: [
            [.widget(Self.widget("w", 2, 1)), .app(Self.a), Self.folder("f", Self.b, Self.c), .app(Self.d),
             .app(Self.e)],
            [.widget(Self.widget("v", 5, 9))],
        ], hidden: [Self.f])
        let migrated = LauncherPlacement.migrated(old, shape: Self.small)
        #expect(migrated.version == 3 && migrated.grid == Self.small.grid)
        // As version 2 showed them on this grid, a page's overflow on a page of its own.
        #expect(places(migrated) == [["w@0,0", "alpha@2,0", "f@0,1", "delta@1,1", "echo@2,1"], ["v@0,0"]])
        #expect(migrated.pages[1] == [.widget(Self.widget("v", 3, 2))])
        #expect(migrated.hidden == [Self.f] && migrated.dock.isEmpty && migrated.today.isEmpty)
        // Version 1 is one page of apps.
        let one = LauncherPlacement.migrated(LauncherLayout(items: [Self.a, Self.b, Self.c, Self.d]), shape: Self.small)
        #expect(places(one) == [["alpha@0,0", "bravo@1,0", "charlie@2,0", "delta@0,1"]])
        #expect(LauncherPlacement.migrated(migrated, shape: Self.small) == migrated)
    }

    @Test func anotherGridKeepsEachItemsPlaceCountedRowByRow() {
        // A tablet's 6×5 Home on a phone's 4×6 grid.
        let tablet = Self.layout([[(.app(Self.a), 0, 0), (.app(Self.b), 5, 0), (.app(Self.c), 2, 1),
                                   (.widget(Self.widget("w", 6, 1)), 0, 4)]],
                                 dock: [.app(Self.d), .app(Self.e), .app(Self.f), .app(Self.g), .app(Self.h)],
                                 grid: LauncherHomeShape.tablet.grid)
        let phone = LauncherPlacement.migrated(tablet, shape: .phone)
        // Places 0, 5, 8 and 24 on four columns, the widget cut to the grid and in the last row it fits;
        // the dock past four after the last item.
        #expect(places(phone) == [["alpha@0,0", "bravo@1,1", "charlie@0,2", "w@0,5"], ["hotel@0,0"]])
        #expect(dock(phone) == ["delta", "echo", "foxtrot", "golf"])
    }

    // MARK: Effective

    @Test func newAppsGoAfterTheLastItemAndUnlistedOnesGo() {
        let layout = Self.layout([[(.app(Self.a), 1, 0), (.app(Self.key("Gone")), 0, 1)]],
                                 dock: [Self.folder("f", Self.b, Self.key("Gone2"))], hidden: [Self.c])
        let apps = Array(Self.apps.prefix(6))
        let effective = LauncherPlacement.effective(layout, apps: apps, shape: Self.small)
        // The folder left with one app is that app; D, E and F follow Alpha, then a new page.
        #expect(dock(effective) == ["bravo"])
        #expect(places(effective) == [["alpha@1,0", "delta@2,0", "echo@0,1", "foxtrot@1,1"]])
        #expect(LauncherPlacement.effective(effective, apps: apps, shape: Self.small) == effective)
        // Before the launcher lists any app, nothing goes.
        #expect(LauncherPlacement.effective(layout, apps: [], shape: Self.small).pages[0].count == 2)
    }

    @Test func aFreshHomesDockTakesAnAppForEachUsualTask() {
        let apps = [
            LauncherApp(key: Self.a, label: "Alpha"),
            LauncherApp(key: Self.b, label: "Bravo", details: LauncherAppDetails(version: 1, handles: ["store"])),
            LauncherApp(key: Self.c, label: "Charlie", details: LauncherAppDetails(version: 1, handles: ["browser"])),
            LauncherApp(key: Self.d, label: "Delta", details: LauncherAppDetails(version: 1, handles: ["mail"])),
        ]
        let fresh = LauncherPlacement.effective(LauncherLayout(), apps: apps, shape: Self.small)
        #expect(dock(fresh) == ["charlie", "delta"])
        #expect(places(fresh) == [["alpha@0,0", "bravo@1,0"]])
        // A Home with anything on it keeps its dock.
        let kept = LauncherPlacement.effective(Self.layout([], hidden: [Self.a]), apps: apps, shape: Self.small)
        #expect(kept.dock.isEmpty)
    }

    // MARK: Screens

    @Test func aScreenShowsEachItemAtItsCellOrTurned() {
        let layout = Self.layout([[(.app(Self.a), 2, 0), (.widget(Self.widget("w", 2, 1)), 0, 1),
                                   (.app(Self.b), 2, 1)]])
        let screens = LauncherPlacement.screens(layout, apps: Self.apps, grid: Self.small.grid)
        #expect(screens.map { $0.cells.map { "\(Self.name($0.id))@\($0.column),\($0.row)" } }
            == [["alpha@2,0", "w@0,1", "bravo@2,1"]])
        // Turned: 2×3, each at the cell of its place counted row by row, or the next where it fits.
        let turned = LauncherPlacement.screens(layout, apps: Self.apps, grid: LauncherGrid(columns: 2, rows: 3))
        #expect(turned.map { $0.cells.map { "\(Self.name($0.id))@\($0.column),\($0.row)" } }
            == [["alpha@0,1", "w@0,2", "bravo@1,1"]])
        #expect(LauncherPlacement.screens(LauncherLayout(), apps: [], grid: Self.small.grid)
            == [LauncherScreen(page: 0, cells: [])])
    }

    @Test func theTodayPageStacksItsWidgetsInRows() {
        let cells = LauncherPlacement.today([Self.widget("a", 2, 2), Self.widget("b", 2, 2), Self.widget("c", 4, 2),
                                             Self.widget("d", 9, 1)], columns: 4)
        #expect(cells.map { "\(Self.name($0.id))@\($0.column),\($0.row)" } == ["a@0,0", "b@2,0", "c@0,2", "d@0,4"])
        #expect(cells.last?.span == LauncherSpan(columns: 4, rows: 1))
        #expect(LauncherPlacement.today([], columns: 4).isEmpty)
    }

    // MARK: Drops and edits

    @Test func aDropGoesToTheCellUnderItOrCombines() {
        let layout = Self.layout([[(.app(Self.a), 0, 0), (Self.folder("f", Self.b, Self.c), 1, 0),
                                   (.widget(Self.widget("w", 2, 1)), 0, 1)]])
        let grid = Self.small.grid
        let screen = LauncherPlacement.screens(layout, apps: Self.apps, grid: grid)[0]
        func drop(_ id: LauncherItemID, _ column: Double, _ row: Double) -> LauncherDrop? {
            LauncherPlacement.drop(id, column: column, row: row, on: screen, grid: grid, layout: layout)
        }
        #expect(drop(.app(Self.d), 0.5, 0.4) == .combine(.app(Self.a)))
        #expect(drop(.app(Self.d), 1.5, 0.4) == .combine(.folder("f")))
        #expect(drop(.app(Self.d), 0.1, 0.4) == .cell(page: 0, slot: LauncherSlot(column: 0, row: 0)))
        #expect(drop(.folder("f"), 0.5, 0.4) == .cell(page: 0, slot: LauncherSlot(column: 0, row: 0)))
        #expect(drop(.app(Self.d), 2.5, 1.5) == .cell(page: 0, slot: LauncherSlot(column: 2, row: 1)))
        #expect(drop(.app(Self.a), 0.5, 0.5) == nil)
        // A widget's middle is under the point.
        #expect(drop(.widget("w"), 2.0, 1.5) == .cell(page: 0, slot: LauncherSlot(column: 1, row: 1)))
        #expect(drop(.widget("w"), 1.0, 1.5) == nil)
        // On a turned grid the cell is the same place counted row by row.
        let turned = LauncherGrid(columns: 2, rows: 3)
        let other = LauncherPlacement.screens(layout, apps: Self.apps, grid: turned)[0]
        #expect(LauncherPlacement.drop(.app(Self.d), column: 1.5, row: 2.5, on: other, grid: turned, layout: layout)
            == .cell(page: 0, slot: LauncherSlot(column: 2, row: 1)))
    }

    @Test func anIconGoesToAnyEmptyCellAndPushesAlongTheOnesThere() {
        let layout = Self.layout([[(.app(Self.a), 0, 0), (.app(Self.b), 1, 0), (.app(Self.c), 0, 1)]])
        func move(_ key: LauncherAppKey, _ page: Int, _ column: Int, _ row: Int, in layout: LauncherLayout = layout)
            -> [[String]] {
            places(LauncherPlacement.moving(.app(key), page: page, slot: LauncherSlot(column: column, row: row),
                                            in: layout, shape: Self.small))
        }
        // An empty cell keeps the cells before it empty.
        #expect(move(Self.a, 0, 2, 1) == [["bravo@1,0", "charlie@0,1", "alpha@2,1"]])
        // Onto another: from before it, the ones between move back; from elsewhere, they move on.
        #expect(move(Self.a, 0, 1, 0) == [["bravo@0,0", "alpha@1,0", "charlie@0,1"]])
        #expect(move(Self.c, 0, 0, 0) == [["charlie@0,0", "alpha@1,0", "bravo@2,0"]])
        #expect(move(Self.d, 0, 0, 0) == [["delta@0,0", "alpha@1,0", "bravo@2,0", "charlie@0,1"]])
        // A full page passes its last on to the next page; a page past the last is new.
        let full = Self.layout([[(.app(Self.a), 0, 0), (.app(Self.b), 1, 0), (.app(Self.c), 2, 0),
                                 (.app(Self.d), 0, 1), (.app(Self.e), 1, 1), (.app(Self.f), 2, 1)],
                                [(.app(Self.g), 2, 1)]])
        #expect(move(Self.h, 0, 1, 1, in: full)
            == [["alpha@0,0", "bravo@1,0", "charlie@2,0", "delta@0,1", "hotel@1,1", "echo@2,1"], ["foxtrot@0,0", "golf@2,1"]])
        #expect(move(Self.g, 2, 1, 0, in: full).count == 2)
        #expect(move(Self.a, 2, 1, 0, in: full)
            == [["bravo@1,0", "charlie@2,0", "delta@0,1", "echo@1,1", "foxtrot@2,1"], ["golf@2,1"], ["alpha@1,0"]])
        // Over a widget, the next empty cell.
        let widget = Self.layout([[(.widget(Self.widget("w", 2, 1)), 0, 0)]])
        #expect(move(Self.a, 0, 0, 0, in: widget) == [["w@0,0", "alpha@2,0"]])
    }

    @Test func aWidgetMovesTheIconsItCovers() {
        let layout = Self.layout([[(.app(Self.a), 0, 0), (.app(Self.b), 1, 0), (.widget(Self.widget("w", 1, 1)), 2, 0)],
                                  [(.widget(Self.widget("v", 2, 2)), 0, 0)]])
        let moved = LauncherPlacement.moving(.widget("v"), page: 0, slot: LauncherSlot(column: 0, row: 0), in: layout,
                                             shape: Self.small)
        #expect(places(moved) == [["v@0,0", "w@2,0", "alpha@2,1"], ["bravo@0,0"]])
        // Clear of another widget, at the nearest place; an icon with no room left goes to the next page.
        let beside = LauncherPlacement.moving(.widget("v"), page: 0, slot: LauncherSlot(column: 1, row: 0),
                                              in: layout, shape: Self.small)
        #expect(places(beside) == [["v@0,0", "w@2,0", "alpha@2,1"], ["bravo@0,0"]])
    }

    @Test func theDockTakesAppsAndFoldersUpToItsCapacity() {
        let layout = Self.layout([[(.app(Self.a), 0, 0), (.app(Self.b), 1, 0), (.widget(Self.widget("w", 1, 1)), 2, 0)]],
                                 dock: [.app(Self.c)])
        let docked = LauncherPlacement.docking(.app(Self.a), at: 0, in: layout, shape: Self.small)
        #expect(dock(docked) == ["alpha", "charlie"])
        #expect(places(docked) == [["bravo@1,0", "w@2,0"]])
        // Full: nothing more comes in, but its own move along.
        #expect(LauncherPlacement.docking(.app(Self.b), at: 0, in: docked, shape: Self.small) == docked)
        #expect(dock(LauncherPlacement.docking(.app(Self.a), at: 2, in: docked, shape: Self.small)) == ["charlie", "alpha"])
        #expect(LauncherPlacement.docking(.widget("w"), at: 0, in: layout, shape: Self.small) == layout)
        // An app onto one in the dock makes a folder there; from the dock to a page.
        let folded = LauncherPlacement.combining(Self.b, onto: .app(Self.c), in: layout, shape: Self.small, newID: "n")
        #expect(folded.dock == [Self.folder("n", Self.c, Self.b)])
        let out = LauncherPlacement.moving(.app(Self.c), page: 0, slot: LauncherSlot(column: 0, row: 1), in: layout,
                                           shape: Self.small)
        #expect(out.dock.isEmpty && places(out) == [["alpha@0,0", "bravo@1,0", "w@2,0", "charlie@0,1"]])
    }

    @Test func foldersOnAPageAndInTheDockTakeAndGiveApps() {
        let layout = Self.layout([[(Self.folder("f", Self.a, Self.b), 1, 0), (.app(Self.c), 0, 1)]],
                                 dock: [Self.folder("g", Self.d, Self.e)])
        let made = LauncherPlacement.combining(Self.c, onto: .folder("f"), in: layout, shape: Self.small, newID: "n")
        #expect(made.pages == [[Self.folder("f", Self.a, Self.b, Self.c)]])
        #expect(LauncherPlacement.inserting(Self.c, intoFolder: "g", at: 1, in: layout, shape: Self.small).dock
            == [Self.folder("g", Self.d, Self.c, Self.e)])
        // Out of a folder (one app left: that app in its place) after it on its page, or after the
        // last page's items from the dock.
        #expect(places(LauncherPlacement.takingOut(Self.a, of: "f", in: layout, shape: Self.small))
            == [["bravo@1,0", "alpha@2,0", "charlie@0,1"]])
        let undocked = LauncherPlacement.takingOut(Self.d, of: "g", in: layout, shape: Self.small)
        #expect(undocked.dock == [.app(Self.e)] && places(undocked) == [["f@1,0", "charlie@0,1", "delta@1,1"]])
        #expect(LauncherPlacement.renaming("g", to: "Dock\nfolder", in: layout, shape: Self.small).dock
            == [Self.folder("g", Self.d, Self.e, name: "Dock folder")])
        #expect(LauncherPlacement.folder("g", in: layout) == LauncherFolder(id: "g", name: "", apps: [Self.d, Self.e]))
        // The same app twice, or an app onto itself, makes nothing.
        #expect(LauncherPlacement.combining(Self.a, onto: .folder("f"), in: layout, shape: Self.small, newID: "n") == layout)
        #expect(LauncherPlacement.combining(Self.c, onto: .app(Self.c), in: layout, shape: Self.small, newID: "n") == layout)
    }

    @Test func removingAddingAndTheTodayPage() {
        let layout = Self.layout([[(.app(Self.a), 0, 0), (.widget(Self.widget("w", 1, 1)), 2, 1)]],
                                 dock: [.app(Self.b)], today: [Self.widget("t", 2, 2)])
        let removed = LauncherPlacement.removing(.app(Self.b), in: layout, shape: Self.small)
        #expect(removed.dock.isEmpty && removed.hidden == [Self.b])
        #expect(LauncherPlacement.removing(.widget("t"), in: layout, shape: Self.small).today.isEmpty)
        #expect(LauncherPlacement.removing(.app(Self.h), in: layout, shape: Self.small) == layout)
        // Back from the App Library, after the last item; on Home already, it stays.
        let added = LauncherPlacement.adding(Self.b, in: removed, shape: Self.small)
        #expect(places(added) == [["alpha@0,0", "w@2,1"], ["bravo@0,0"]] && added.hidden.isEmpty)
        #expect(LauncherPlacement.adding(Self.a, in: layout, shape: Self.small) == layout)
        // A new widget: the first place it covers nothing, or a new page after; nil is the Today page.
        let small = LauncherPlacement.adding(Self.widget("n", 2, 1), page: 0, in: layout, shape: Self.small)
        #expect(places(small) == [["alpha@0,0", "n@1,0", "w@2,1"]])
        let big = LauncherPlacement.adding(Self.widget("n", 3, 2), page: 0, in: layout, shape: Self.small)
        #expect(places(big) == [["alpha@0,0", "w@2,1"], ["n@0,0"]])
        let today = LauncherPlacement.adding(Self.widget("n", 2, 1), page: nil, in: layout, shape: Self.small)
        #expect(today.today.map(\.id) == ["n", "t"])
        // Widgets move between a page and the Today page; an app does not go there.
        let moved = LauncherPlacement.movingToToday(.widget("w"), at: 1, in: layout, shape: Self.small)
        #expect(moved.today.map(\.id) == ["t", "w"] && places(moved) == [["alpha@0,0"]])
        #expect(LauncherPlacement.movingToToday(.app(Self.a), at: 0, in: layout, shape: Self.small) == layout)
        let back = LauncherPlacement.dropping(.widget("t"), .cell(page: 0, slot: LauncherSlot(column: 0, row: 1)),
                                              in: layout, shape: Self.small, newID: "x")
        #expect(back.today.isEmpty && places(back) == [["t@0,0", "alpha@2,0", "w@2,1"]])
    }

    @Test func normalizingPlacesEachItemOnceWhereItFits() {
        var layout = Self.layout([[(.app(Self.a), 0, 0), (.app(Self.b), 0, 0), (.app(Self.a), 1, 0)], []],
                                 dock: [.app(Self.b), .widget(Self.widget("w", 1, 1)), .app(Self.c), .app(Self.d)],
                                 hidden: [Self.e, Self.e])
        layout.pages[0].append(Self.folder("f", Self.e, Self.f))
        layout.places[.folder("f")] = LauncherSlot(column: 2, row: 1)
        let normal = LauncherPlacement.normalized(layout, shape: Self.small)
        // The dock first: B there; then A once (its place the file's last for it); the folder keeps F
        // alone, which takes its place; the dock past two after the last item.
        #expect(dock(normal) == ["bravo", "charlie"])
        #expect(places(normal) == [["alpha@1,0", "foxtrot@2,1"], ["delta@0,0"]])
        #expect(normal.hidden == [Self.e])
        #expect(!normal.pages.contains { $0.isEmpty })
    }

    // MARK: The dock's content

    @Test func aTabletsDockShowsTheRecentAppsNotPinned() {
        let layout = Self.layout([], dock: [.app(Self.a), Self.folder("f", Self.b, Self.c), .app(Self.key("Gone"))],
                                 hidden: [])
        func task(_ id: Int, _ key: LauncherAppKey, component: String? = nil) -> LauncherTask {
            LauncherTask(id: id, component: component.flatMap(AndroidComponent.init(identifier:)) ?? key.component,
                         label: "", user: key.user)
        }
        let tasks = [task(9, Self.d), task(8, Self.b), task(7, Self.d),
                     task(6, Self.e, component: "com.example.echo/com.example.echo.Viewer"), task(5, Self.f),
                     task(4, Self.g)]
        let content = LauncherDock.content(layout, apps: Self.apps, tasks: tasks, tablet: true)
        #expect(content.pinned.map(\.id) == [.app(Self.a), .folder("f")])
        #expect(content.recents.map(\.key) == [Self.d, Self.e, Self.f])
        #expect(content.library)
        let phone = LauncherDock.content(layout, apps: Self.apps, tasks: tasks, tablet: false)
        #expect(phone.recents.isEmpty && !phone.library && phone.pinned.count == 2)
        // A version 2 layout pins nothing.
        #expect(LauncherDock.content(LauncherLayout(version: 2), apps: Self.apps, tasks: tasks, tablet: true).pinned.isEmpty)
    }
}
