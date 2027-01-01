// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// What Home's edit mode changes: the pages left out of Home and their order,
// the widgets the gallery offers, and the background.
struct LauncherEditTests {
    private static func key(_ name: String, user: Int = 0) -> LauncherAppKey {
        LauncherAppKey(component: AndroidComponent(identifier: "com.example.\(name)/com.example.\(name).Main")!, user: user)
    }

    private static let shape = LauncherHomeShape(grid: LauncherGrid(columns: 2, rows: 1), dockCapacity: 2)
    private static let (a, b, c, d, e) = (key("a"), key("b"), key("c"), key("d"), key("e"))
    private static let apps = [a, b, c, d, e].map { LauncherApp(key: $0, label: $0.component.packageName) }

    private static func layout(_ pages: [[LauncherAppKey]], without hiddenPages: Set<Int> = [],
                               hidden: [LauncherAppKey] = []) -> LauncherLayout {
        var places: [LauncherItemID: LauncherSlot] = [:]
        for page in pages {
            for (column, key) in page.enumerated() { places[.app(key)] = LauncherSlot(column: column, row: 0) }
        }
        return LauncherLayout(pages: pages.map { $0.map(LauncherItem.app) }, hidden: hidden, grid: shape.grid,
                              places: places, hiddenPages: hiddenPages)
    }

    private func pages(_ layout: LauncherLayout) -> [[LauncherAppKey]] { layout.pages.map { $0.flatMap(\.apps) } }

    private func screens(_ layout: LauncherLayout) -> [Int] {
        LauncherPlacement.screens(layout, apps: Self.apps, grid: Self.shape.grid).map(\.page)
    }

    @Test func aPageLeftOutOfHomeIsKeptInTheFile() throws {
        let layout = Self.layout([[Self.a], [Self.b], [Self.c]], without: [1])
        #expect(try LauncherLayout.decode(layout.encoded()) == layout)
        #expect(screens(layout) == [0, 2])
        // The file of a Home with every page is what it was before pages could be left out.
        #expect(!String(decoding: Self.layout([[Self.a]]).encoded(), as: UTF8.self).contains("hiddenPages"))
        for wrong in ["[3]", "[-1]", "[\"1\"]", "1"] {
            let file = String(decoding: layout.encoded(), as: UTF8.self).replacing("\"hiddenPages\":[1]", with: "\"hiddenPages\":\(wrong)")
            #expect(throws: LauncherFileError.self) { try LauncherLayout.decode(Data(file.utf8)) }
        }
        #expect(!layout.arranges(like: Self.layout([[Self.a], [Self.b], [Self.c]])))
    }

    @Test func whatIsAddedGoesToAPageThatShows() {
        // The last page is left out: a new app goes after the one before it.
        let layout = Self.layout([[Self.a], [Self.b, Self.c]], without: [1])
        let shown = LauncherPlacement.effective(layout, apps: Self.apps, shape: Self.shape)
        #expect(pages(shown) == [[Self.a, Self.d], [Self.b, Self.c], [Self.e]])
        #expect(shown.hiddenPages == [1])
        #expect(screens(shown) == [0, 2])
        // An app of that page comes back to Home from the App Library.
        let back = LauncherPlacement.adding(Self.b, in: shown, shape: Self.shape)
        #expect(pages(back) == [[Self.a, Self.d], [Self.c], [Self.e, Self.b]])
        #expect(back.hiddenPages == [1])
        // One that shows stays where it is.
        #expect(LauncherPlacement.adding(Self.a, in: shown, shape: Self.shape) == shown)
    }

    @Test func aPageThatGoesLeavesTheOthersAsTheyWere() {
        // The first page empties and goes: the one left out is the first now.
        let layout = Self.layout([[Self.a], [Self.b], [Self.c]], without: [1])
        let moved = LauncherPlacement.moving(.app(Self.a), page: 2, slot: LauncherSlot(column: 1, row: 0), in: layout,
                                             shape: Self.shape)
        #expect(pages(moved) == [[Self.b], [Self.c, Self.a]])
        #expect(moved.hiddenPages == [0])
        // The last page that shows empties: Home has a page with nothing on it.
        let emptied = LauncherPlacement.removing(.app(Self.a), in: Self.layout([[Self.a], [Self.b]], without: [1]),
                                                 shape: Self.shape)
        #expect(pages(emptied) == [[Self.b]])
        #expect(emptied.hiddenPages == [0])
        #expect(screens(emptied) == [1])
    }

    @Test func aWidgetWithoutRoomGoesOnAPageOfItsOwn() {
        let layout = Self.layout([[Self.a, Self.b], [Self.c]], without: [1])
        let widget = LauncherWidget(id: "w", kind: .clock, span: LauncherSpan(columns: 2, rows: 1))
        let added = LauncherPlacement.adding(widget, page: 0, in: layout, shape: Self.shape)
        #expect(added.pages.map { $0.map(\.id) } == [[.app(Self.a), .app(Self.b)], [.widget("w")], [.app(Self.c)]])
        #expect(added.hiddenPages == [2])
    }

    @Test func pagesAreArranged() {
        let layout = Self.layout([[Self.a], [Self.b], [Self.c]], hidden: [Self.d])
        let turned = LauncherPlacement.arrangingPages([2, 0, 1], hidden: [0], in: layout, shape: Self.shape)
        #expect(pages(turned) == [[Self.c], [Self.a], [Self.b]])
        #expect(turned.hiddenPages == [1])
        #expect(screens(turned) == [0, 2])
        // A page taken away leaves its apps in the App Library.
        let without = LauncherPlacement.arrangingPages([0, 2], hidden: [], in: layout, shape: Self.shape)
        #expect(pages(without) == [[Self.a], [Self.c]])
        #expect(without.hidden == [Self.d, Self.b])
        // Home keeps a page, and each page is there once.
        for (order, hidden) in [([0, 1, 2], Set([0, 1, 2])), ([], []), ([0, 0, 1], []), ([0, 3], [])] {
            #expect(LauncherPlacement.arrangingPages(order, hidden: hidden, in: layout, shape: Self.shape) == layout)
        }
    }

    @Test func theGalleryListsTheHostsWidgetsThenAndroidsByApplication() {
        let clock = LauncherWidgetOffer(kind: .clock, name: "Clock", about: "", spans: [])
        #expect(clock.spans == [.one])
        func offer(_ owner: LauncherAppKey, _ name: String) -> LauncherWidgetOffer {
            let provider = AndroidComponent(identifier: "\(owner.component.packageName)/\(owner.component.packageName).\(name)")!
            return LauncherWidgetOffer(provider: LauncherAppKey(component: provider, user: owner.user), name: name, about: "",
                                       spans: [LauncherSpan(columns: 2, rows: 1)])
        }
        let (agenda, month, notes) = (offer(Self.b, "Agenda"), offer(Self.b, "Month"), offer(Self.a, "Notes"))
        let groups = LauncherWidgetCatalog.groups(host: [clock], android: [agenda, notes, offer(Self.key("gone"), "Gone"), month,
                                                                           offer(Self.key("a", user: 10), "Work")],
                                                  apps: Self.apps)
        #expect(groups.map(\.offers) == [[clock], [notes], [agenda, month]])
        #expect(groups.map { $0.app?.key } == [nil, Self.a, Self.b])
        #expect(Set(groups.map(\.id)).count == 3)
        #expect(LauncherWidgetCatalog.search(groups, for: " ") == groups)
        #expect(LauncherWidgetCatalog.search(groups, for: "month").map(\.offers) == [[month]])
        #expect(LauncherWidgetCatalog.search(groups, for: "example.b").map(\.offers) == [[agenda, month]])
        #expect(LauncherWidgetCatalog.search(groups, for: "zzz").isEmpty)
        let placed = agenda.widget(id: "w", span: LauncherSpan(columns: 2, rows: 1))
        #expect(placed.kind == .android && placed.provider == agenda.provider)
    }

    @Test func theBackgroundIsKept() {
        let wallpaper = LauncherWallpaper(style: .gradient, color: LauncherColor(red: 0.2, green: 0.4, blue: 0.6), blurred: true)
        #expect(LauncherWallpaper.decode(wallpaper.encoded()) == wallpaper)
        #expect(LauncherWallpaper.decode(Data("{}".utf8)) == LauncherWallpaper())
        #expect(wallpaper.stops(dark: true) == wallpaper.stops(dark: false))
        #expect(wallpaper.stops(dark: true)[0].luminance > wallpaper.stops(dark: true)[1].luminance)
        #expect(LauncherWallpaper().stops(dark: true) != LauncherWallpaper().stops(dark: false))
        #expect(LauncherWallpaper(style: .photo).stops(dark: true).isEmpty)
    }
}
