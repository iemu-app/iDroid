// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Home's shape on a kind of screen: the grid of a page as the screen stands
/// in its main orientation (a phone's upright, a tablet's on its side), and
/// how many apps and folders the dock pins.
public struct LauncherHomeShape: Hashable, Sendable {
    public let grid: LauncherGrid
    public let dockCapacity: Int

    public init(grid: LauncherGrid, dockCapacity: Int) {
        self.grid = grid
        self.dockCapacity = min(max(dockCapacity, 0), LauncherLayout.largestDock)
    }

    public static let phone = LauncherHomeShape(grid: LauncherGrid(columns: 4, rows: 6), dockCapacity: 4)
    public static let tablet = LauncherHomeShape(grid: LauncherGrid(columns: 6, rows: 5), dockCapacity: 6)

    /// A phone's Home, or a tablet's (in PC mode too).
    public static func of(_ mode: LauncherMode) -> LauncherHomeShape {
        mode == .phone ? .phone : .tablet
    }

    /// The grid a page shows on a screen this size: the shape's in its main
    /// orientation, and in the other the same cells with columns and rows
    /// swapped, an item going to the cell of the same place counted row by
    /// row.
    public func grid(width: Double, height: Double) -> LauncherGrid {
        guard width != height, (width > height) != (grid.columns > grid.rows), grid.columns != grid.rows else {
            return grid
        }
        return LauncherGrid(columns: grid.rows, rows: grid.columns)
    }
}

/// Home in version 3 of the layout: each item of a page at a cell of the
/// shape's grid, where nothing packs toward the top left and an empty cell
/// stays empty; the dock; the Today page's widgets. Each edit takes the
/// effective layout and gives a normalized one.
public enum LauncherPlacement {
    /// An item at its cell.
    struct Placed: Equatable {
        var item: LauncherItem
        var slot: LauncherSlot
    }

    /// Which item covers each cell of a page.
    struct Board {
        let grid: LauncherGrid
        private(set) var cells: [LauncherItemID?]

        init(grid: LauncherGrid, placed: [Placed] = []) {
            self.grid = grid
            cells = Array(repeating: nil, count: grid.columns * grid.rows)
            for entry in placed { put(entry.item.id, span: entry.item.span, at: entry.slot) }
        }

        var count: Int { cells.count }

        func occupant(_ index: Int) -> LauncherItemID? {
            cells.indices.contains(index) ? cells[index] : nil
        }

        /// The indices of the cells an item of `span` covers at `slot`.
        func covered(_ span: LauncherSpan, at slot: LauncherSlot) -> [Int] {
            var indices: [Int] = []
            for y in slot.row..<(slot.row + span.rows) {
                for x in slot.column..<(slot.column + span.columns) { indices.append(y * grid.columns + x) }
            }
            return indices
        }

        func inBounds(_ span: LauncherSpan, at slot: LauncherSlot) -> Bool {
            slot.column >= 0 && slot.row >= 0 && slot.column + span.columns <= grid.columns
                && slot.row + span.rows <= grid.rows
        }

        func fits(_ span: LauncherSpan, at slot: LauncherSlot) -> Bool {
            inBounds(span, at: slot) && covered(span, at: slot).allSatisfy { cells[$0] == nil }
        }

        /// The first cell at or after `index`, row by row, where an item of
        /// `span` fits.
        func firstFit(_ span: LauncherSpan, from index: Int = 0) -> LauncherSlot? {
            guard index < count else { return nil }
            return (max(index, 0)..<count).lazy.map { LauncherSlot(index: $0, on: grid) }.first { fits(span, at: $0) }
        }

        /// The first cell at or after `index` where an item of `span` fits,
        /// or else the last one before it.
        func nearestFit(_ span: LauncherSpan, around index: Int) -> LauncherSlot? {
            let start = min(max(index, 0), count - 1)
            if let slot = firstFit(span, from: start) { return slot }
            return (0..<start).reversed().lazy.map { LauncherSlot(index: $0, on: grid) }.first { fits(span, at: $0) }
        }

        mutating func put(_ id: LauncherItemID, span: LauncherSpan, at slot: LauncherSlot) {
            guard inBounds(span, at: slot) else { return }
            for index in covered(span, at: slot) { cells[index] = id }
        }

        mutating func clear(_ id: LauncherItemID) {
            for index in cells.indices where cells[index] == id { cells[index] = nil }
        }
    }

    /// A version 3 layout as edits change it.
    struct Work {
        let grid: LauncherGrid
        private(set) var pages: [[Placed]]
        /// Whether the person left each page out of Home.
        private(set) var away: [Bool]
        var dock: [LauncherItem]
        var today: [LauncherWidget]
        var hidden: [LauncherAppKey]

        init(_ layout: LauncherLayout, grid: LauncherGrid) {
            self.grid = grid
            pages = layout.pages.map { page in
                page.compactMap { item in layout.places[item.id].map { Placed(item: item, slot: $0) } }
            }
            away = pages.indices.map(layout.hiddenPages.contains)
            dock = layout.dock
            today = layout.today
            hidden = layout.hidden
        }

        var layout: LauncherLayout {
            var places: [LauncherItemID: LauncherSlot] = [:]
            let pages = pages.map { page in
                page.sorted { $0.slot.index(on: grid) < $1.slot.index(on: grid) }.map { entry -> LauncherItem in
                    places[entry.item.id] = entry.slot
                    return entry.item
                }
            }
            return LauncherLayout(version: 3, pages: pages, hidden: hidden, grid: grid, places: places, dock: dock,
                                  today: today, hiddenPages: Set(away.indices.filter { away[$0] }))
        }

        func board(_ page: Int) -> Board {
            Board(grid: grid, placed: pages.indices.contains(page) ? pages[page] : [])
        }

        /// Page `page`, made (after the last) when it is past the last.
        mutating func page(_ page: Int) -> Int {
            if pages.indices.contains(page) { return page }
            addPage([])
            return pages.count - 1
        }

        /// A new page, after the last or at `index`.
        mutating func addPage(_ placed: [Placed], at index: Int? = nil, away: Bool = false) {
            let index = min(max(index ?? pages.count, 0), pages.count)
            pages.insert(placed, at: index)
            self.away.insert(away, at: index)
        }

        mutating func removeEmptyPages() {
            away = away.indices.filter { !pages[$0].isEmpty }.map { away[$0] }
            pages.removeAll { $0.isEmpty }
        }

        /// The pages as they are at these places, in this order.
        mutating func arrangePages(_ order: [Int], away: Set<Int>) {
            self.away = order.map(away.contains)
            pages = order.map { pages[$0] }
        }

        mutating func add(_ item: Placed, to page: Int) { pages[page].append(item) }

        /// Another item in the place of one.
        mutating func replace(_ index: Int, of page: Int, by item: LauncherItem) { pages[page][index].item = item }

        func find(_ id: LauncherItemID) -> (page: Int, index: Int)? {
            for (page, entries) in pages.enumerated() {
                if let index = entries.firstIndex(where: { $0.item.id == id }) { return (page, index) }
            }
            return nil
        }

        /// Whether the app has a place on Home: on a page or in the dock, alone or in a folder.
        func holds(_ key: LauncherAppKey) -> Bool {
            pages.contains { $0.contains { $0.item.apps.contains(key) } } || dock.contains { $0.apps.contains(key) }
        }

        /// Whether that place shows: not one on a page left out of Home.
        func shows(_ key: LauncherAppKey) -> Bool {
            pages.indices.contains { !away[$0] && pages[$0].contains { $0.item.apps.contains(key) } }
                || dock.contains { $0.apps.contains(key) }
        }

        /// Takes an item from where it is: a page, the dock, the Today page
        /// (a widget), a folder or the hidden apps (an app). An app the
        /// layout does not hold comes from the App Library.
        mutating func take(_ id: LauncherItemID) -> LauncherItem? {
            if let (page, index) = find(id) { return pages[page].remove(at: index).item }
            if let index = dock.firstIndex(where: { $0.id == id }) { return dock.remove(at: index) }
            if case let .widget(widget) = id, let index = today.firstIndex(where: { $0.id == widget }) {
                return .widget(today.remove(at: index))
            }
            guard case let .app(key) = id else { return nil }
            for page in pages.indices {
                for index in pages[page].indices {
                    guard case var .folder(folder) = pages[page][index].item,
                          let at = folder.apps.firstIndex(of: key) else { continue }
                    folder.apps.remove(at: at)
                    pages[page][index].item = .folder(folder)
                    return .app(key)
                }
            }
            for index in dock.indices {
                guard case var .folder(folder) = dock[index], let at = folder.apps.firstIndex(of: key) else { continue }
                folder.apps.remove(at: at)
                dock[index] = .folder(folder)
                return .app(key)
            }
            hidden.removeAll { $0 == key }
            return .app(key)
        }

        /// Puts an app or a folder at `slot` of page `page`: in the cell if
        /// it is empty; over another app or folder, that one and the ones
        /// after it move along to the next empty cell (back toward the
        /// item's old cell, for an item from an earlier cell of the page);
        /// over a widget, at the next empty cell. What a page cannot hold
        /// goes to a page after it.
        mutating func placeIcon(_ item: LauncherItem, page: Int, at slot: LauncherSlot, from: Int? = nil) {
            let page = self.page(page)
            var board = board(page)
            let count = board.count
            let index = min(max(slot.index(on: grid), 0), count - 1)
            func put(_ item: LauncherItem, _ index: Int) {
                let slot = LauncherSlot(index: index, on: grid)
                pages[page].append(Placed(item: item, slot: slot))
                board.put(item.id, span: .one, at: slot)
            }
            func lift(_ index: Int) -> LauncherItem? {
                guard let id = board.occupant(index), let at = pages[page].firstIndex(where: { $0.item.id == id })
                else { return nil }
                board.clear(id)
                return pages[page].remove(at: at).item
            }
            func isWidget(_ index: Int) -> Bool {
                if case .widget = board.occupant(index) { return true }
                return false
            }
            guard let occupant = board.occupant(index) else { return put(item, index) }
            if case .widget = occupant {
                if let free = board.firstFit(.one, from: index) ?? board.firstFit(.one) {
                    return put(item, free.index(on: grid))
                }
                return overflow(item, after: page)
            }
            // Along the chain of icons from the cell to the next empty one.
            let step = (from ?? count) < index ? -1 : 1
            var carry = item
            var at = index
            while true {
                while (0..<count).contains(at), isWidget(at) { at += step }
                guard (0..<count).contains(at) else { return overflow(carry, after: page) }
                guard let displaced = lift(at) else { return put(carry, at) }
                put(carry, at)
                carry = displaced
                at += step
            }
        }

        /// Puts a widget with its top left at `slot` of page `page` (moved
        /// in to fit), or at the nearest place where it covers no other
        /// widget; the apps and folders it covers move to the next empty
        /// cells. Without such a place, it goes alone on a new page after.
        mutating func placeWidget(_ widget: LauncherWidget, page: Int, at slot: LauncherSlot) {
            var widget = widget
            widget.span = grid.clamp(widget.span)
            let span = widget.span
            let page = self.page(page)
            var board = board(page)
            let anchor = LauncherSlot(column: min(max(slot.column, 0), grid.columns - span.columns),
                                      row: min(max(slot.row, 0), grid.rows - span.rows))
            func clearOfWidgets(_ slot: LauncherSlot) -> Bool {
                board.inBounds(span, at: slot) && board.covered(span, at: slot).allSatisfy {
                    if case .widget = board.occupant($0) { return false }
                    return true
                }
            }
            let start = anchor.index(on: grid)
            let candidates = [anchor] + (start..<board.count).map { LauncherSlot(index: $0, on: grid) }
                + (0..<start).reversed().map { LauncherSlot(index: $0, on: grid) }
            guard let place = candidates.first(where: clearOfWidgets) else {
                addPage([Placed(item: .widget(widget), slot: LauncherSlot(column: 0, row: 0))], at: page + 1)
                return
            }
            var displaced: [LauncherItem] = []
            for index in board.covered(span, at: place) {
                guard let id = board.occupant(index), let at = pages[page].firstIndex(where: { $0.item.id == id })
                else { continue }
                board.clear(id)
                displaced.append(pages[page].remove(at: at).item)
            }
            pages[page].append(Placed(item: .widget(widget), slot: place))
            board.put(.widget(widget.id), span: span, at: place)
            for item in displaced {
                guard let free = board.firstFit(.one, from: place.index(on: grid)) ?? board.firstFit(.one) else {
                    overflow(item, after: page)
                    continue
                }
                pages[page].append(Placed(item: item, slot: free))
                board.put(item.id, span: .one, at: free)
            }
        }

        mutating func place(_ item: LauncherItem, page: Int, at slot: LauncherSlot, from: Int? = nil) {
            if case let .widget(widget) = item {
                placeWidget(widget, page: page, at: slot)
            } else {
                placeIcon(item, page: page, at: slot, from: from)
            }
        }

        /// What a page cannot hold: the first empty place on a page after
        /// it that shows, or a new last page.
        mutating func overflow(_ item: LauncherItem, after page: Int) {
            var item = item
            if case var .widget(widget) = item {
                widget.span = grid.clamp(widget.span)
                item = .widget(widget)
            }
            for next in (page + 1)..<max(pages.count, page + 1) where !away[next] {
                if let slot = board(next).firstFit(item.span) {
                    pages[next].append(Placed(item: item, slot: slot))
                    return
                }
            }
            addPage([Placed(item: item, slot: LauncherSlot(column: 0, row: 0))])
        }

        /// After the last item of the last page that shows: the first place
        /// there at or after the last item's cell where it fits, or a new page.
        mutating func append(_ item: LauncherItem) {
            var item = item
            if case var .widget(widget) = item {
                widget.span = grid.clamp(widget.span)
                item = .widget(widget)
            }
            if let last = pages.indices.last(where: { !away[$0] }) {
                let after = pages[last].map { $0.slot.index(on: grid) + 1 }.max() ?? 0
                if let slot = board(last).firstFit(item.span, from: after) {
                    pages[last].append(Placed(item: item, slot: slot))
                    return
                }
            }
            addPage([Placed(item: item, slot: LauncherSlot(column: 0, row: 0))])
        }
    }

    // MARK: The layout on a grid

    /// A version 3 layout on `shape`. An older version's pages are laid out
    /// on its grid as version 2 showed them: each page's items in order, row
    /// by row, each at the first place at or after the one before it where it
    /// fits, what a page cannot hold on the next; the dock and the Today page
    /// are empty. A version 3 layout of another grid has each page's items
    /// moved in order to the cell of the same place counted row by row (or
    /// the nearest after it where it fits, else before it), and the dock's
    /// items past the shape's capacity after the last page's.
    public static func migrated(_ layout: LauncherLayout, shape: LauncherHomeShape) -> LauncherLayout {
        let grid = shape.grid
        if layout.version >= 3, layout.grid == grid { return normalized(layout, shape: shape) }
        var work = Work(LauncherLayout(version: 3, hidden: layout.hidden, grid: grid), grid: grid)
        if layout.version >= 3, let old = layout.grid {
            work.dock = layout.dock
            work.today = layout.today
            for (place, page) in layout.pages.enumerated() {
                work.addPage([], away: layout.hiddenPages.contains(place))
                let current = work.pages.count - 1
                var board = Board(grid: grid)
                let ordered = page.map { ($0, layout.places[$0.id]?.index(on: old) ?? Int.max) }.sorted { $0.1 < $1.1 }
                var left: [LauncherItem] = []
                for (item, index) in ordered {
                    var item = item
                    if case var .widget(widget) = item {
                        widget.span = grid.clamp(widget.span)
                        item = .widget(widget)
                    }
                    guard let slot = board.nearestFit(item.span, around: index) else {
                        left.append(item)
                        continue
                    }
                    board.put(item.id, span: item.span, at: slot)
                    work.add(Placed(item: item, slot: slot), to: current)
                }
                for item in left { work.append(item) }
            }
        } else {
            for page in layout.pages {
                var board = Board(grid: grid)
                var placed: [Placed] = []
                var cursor = 0
                for var item in page {
                    if case var .widget(widget) = item {
                        widget.span = grid.clamp(widget.span)
                        item = .widget(widget)
                    }
                    var slot = board.firstFit(item.span, from: cursor)
                    if slot == nil {
                        work.addPage(placed)
                        placed = []
                        board = Board(grid: grid)
                        slot = LauncherSlot(column: 0, row: 0)
                    }
                    let at = slot ?? LauncherSlot(column: 0, row: 0)
                    board.put(item.id, span: item.span, at: at)
                    placed.append(Placed(item: item, slot: at))
                    cursor = at.index(on: grid)
                }
                if !placed.isEmpty { work.addPage(placed) }
            }
        }
        return normalized(work.layout, shape: shape)
    }

    /// The apps a fresh Home's dock starts with: the first app that handles
    /// each of these, in this order.
    public static let dockDefaults = ["phone", "messaging", "browser", "camera", "mail", "music", "gallery", "store"]

    /// Home as it shows on `shape`: the layout `migrated`, without the apps
    /// the launcher does not list (once it lists any), and with each app it
    /// lists but neither places nor hides after the last item of the last
    /// page, in the launcher's order. A fresh Home (nothing placed, docked or
    /// hidden) first puts in the dock an app for each of `dockDefaults`.
    public static func effective(_ layout: LauncherLayout, apps: [LauncherApp], shape: LauncherHomeShape)
        -> LauncherLayout {
        var result = migrated(layout, shape: shape)
        if !apps.isEmpty {
            let listed = Set(apps.map(\.key))
            func keep(_ item: LauncherItem) -> LauncherItem? {
                switch item {
                case let .app(key):
                    return listed.contains(key) ? item : nil
                case var .folder(folder):
                    folder.apps = folder.apps.filter(listed.contains)
                    return .folder(folder)
                case .widget:
                    return item
                }
            }
            result.pages = result.pages.map { $0.compactMap(keep) }
            result.dock = result.dock.compactMap(keep)
        }
        var work = Work(normalized(result, shape: shape), grid: shape.grid)
        var seen = Set(work.hidden)
        var unplaced = apps.filter { !work.holds($0.key) && seen.insert($0.key).inserted }
        let fresh = layout.pages.isEmpty && layout.dock.isEmpty && layout.hidden.isEmpty && layout.today.isEmpty
        if fresh {
            for tag in dockDefaults where work.dock.count < min(shape.dockCapacity, 4) {
                guard let index = unplaced.firstIndex(where: { $0.details?.handles.contains(tag) == true }) else {
                    continue
                }
                work.dock.append(.app(unplaced.remove(at: index).key))
            }
        }
        for app in unplaced { work.append(.app(app.key)) }
        return normalized(work.layout, shape: shape)
    }

    /// The layout as edits leave it, in version 3 on `shape`: an app placed
    /// once at most (the dock before the pages) and never while hidden, an
    /// id used once, a folder of one app dissolved into it in its place, no
    /// empty folder, page or widget in the dock; each item of a page at a cell
    /// where it fits (one without, at the first such cell of its page, or
    /// after the last page), and the dock's items past its capacity after
    /// the last page's.
    public static func normalized(_ layout: LauncherLayout, shape: LauncherHomeShape) -> LauncherLayout {
        let grid = shape.grid
        var hidden: [LauncherAppKey] = []
        var placed = Set<LauncherAppKey>()
        for key in layout.hidden where placed.insert(key).inserted { hidden.append(key) }
        var ids = Set<String>()
        func clean(_ item: LauncherItem) -> LauncherItem? {
            switch item {
            case let .app(key):
                return placed.insert(key).inserted ? item : nil
            case var .folder(folder):
                guard ids.insert(folder.id).inserted else { return nil }
                folder.apps = folder.apps.filter { placed.insert($0).inserted }
                switch folder.apps.count {
                case 0: return nil
                case 1: return .app(folder.apps[0])
                default: return .folder(folder)
                }
            case var .widget(widget):
                guard ids.insert(widget.id).inserted else { return nil }
                widget.span = grid.clamp(widget.span)
                return .widget(widget)
            }
        }
        var dock = layout.dock.compactMap { item -> LauncherItem? in
            if case .widget = item { return nil }
            return clean(item)
        }
        let spill = Array(dock.dropFirst(shape.dockCapacity))
        dock = Array(dock.prefix(shape.dockCapacity))
        var work = Work(LauncherLayout(version: 3, hidden: hidden, grid: grid, dock: dock), grid: grid)
        for (place, page) in layout.pages.enumerated() {
            var board = Board(grid: grid)
            var kept: [Placed] = []
            var loose: [LauncherItem] = []
            let ordered = page.map { ($0, layout.grid == grid ? layout.places[$0.id] : nil) }
                .sorted { ($0.1?.index(on: grid) ?? Int.max) < ($1.1?.index(on: grid) ?? Int.max) }
            for (original, place) in ordered {
                guard let item = clean(original) else { continue }
                if let place, board.fits(item.span, at: place) {
                    board.put(item.id, span: item.span, at: place)
                    kept.append(Placed(item: item, slot: place))
                } else {
                    loose.append(item)
                }
            }
            var over: [LauncherItem] = []
            for item in loose {
                guard let slot = board.firstFit(item.span) else {
                    over.append(item)
                    continue
                }
                board.put(item.id, span: item.span, at: slot)
                kept.append(Placed(item: item, slot: slot))
            }
            work.addPage(kept, away: layout.hiddenPages.contains(place))
            for item in over { work.overflow(item, after: work.pages.count - 1) }
        }
        work.removeEmptyPages()
        for item in spill { work.append(item) }
        work.today = layout.today.compactMap { widget in
            guard case let .widget(clean) = clean(.widget(widget)) else { return nil }
            return clean
        }
        return work.layout
    }

    /// Home's screens on display grid `grid` (the shape's, or its columns and
    /// rows swapped): one a page that is not left out of Home, at least one. On the shape's grid each item
    /// is at its cell; on the other, at the cell of the same place counted
    /// row by row, or the nearest after it where it fits, else before it;
    /// one that fits nowhere does not show there.
    public static func screens(_ layout: LauncherLayout, apps: [LauncherApp], grid: LauncherGrid) -> [LauncherScreen] {
        let home = layout.grid ?? grid
        var screens: [LauncherScreen] = []
        for (page, items) in LauncherArrangement.shown(layout, apps: apps).enumerated()
            where !layout.hiddenPages.contains(page) {
            var cells: [LauncherCell] = []
            if home == grid {
                for (index, item) in items {
                    guard let slot = layout.places[item.id] else { continue }
                    cells.append(LauncherCell(item: item, index: index, column: slot.column, row: slot.row,
                                              span: grid.clamp(item.span)))
                }
            } else {
                var board = Board(grid: grid)
                let ordered = items.compactMap { entry in layout.places[entry.item.id].map { (entry, $0.index(on: home)) } }
                    .sorted { $0.1 < $1.1 }
                for ((index, item), at) in ordered {
                    let span = grid.clamp(item.span)
                    guard let slot = board.nearestFit(span, around: at) else { continue }
                    board.put(item.id, span: span, at: slot)
                    cells.append(LauncherCell(item: item, index: index, column: slot.column, row: slot.row, span: span))
                }
            }
            screens.append(LauncherScreen(page: page, cells: cells))
        }
        return screens.isEmpty ? [LauncherScreen(page: layout.pages.count, cells: [])] : screens
    }

    /// The Today page's widgets on a grid `columns` across, as many rows
    /// down as they take: each in order, row by row, at the first place at or
    /// after the one before it where it fits.
    public static func today(_ widgets: [LauncherWidget], columns: Int) -> [LauncherCell] {
        let rows = widgets.reduce(0) { $0 + min(max($1.span.rows, 1), LauncherSpan.largest) }
        let grid = LauncherGrid(columns: columns, rows: max(rows, 1))
        let items = widgets.enumerated().map { (index: $0.offset, item: LauncherShownItem.widget($0.element)) }
        return LauncherArrangement.pack(items, page: 0, grid: grid).first?.cells ?? []
    }

    // MARK: Drops

    /// Where `dragged` lands at a point of `screen` on display grid `grid`,
    /// given in cells from its top left: over the middle of another app's or
    /// a folder's icon, an app combines with it; anywhere else, an app or a
    /// folder goes to the cell under the point, and a widget to the place
    /// whose middle is the point. Nil where it is already.
    public static func drop(
        _ dragged: LauncherItemID, column: Double, row: Double, on screen: LauncherScreen, grid: LauncherGrid,
        layout: LauncherLayout
    ) -> LauncherDrop? {
        let home = layout.grid ?? grid
        func slot(_ x: Int, _ y: Int) -> LauncherSlot {
            LauncherSlot(index: y * grid.columns + x, on: home)
        }
        if case .widget = dragged {
            let item = layout.allItems.first { $0.id == dragged }
            let span = grid.clamp(item?.span ?? .one)
            let x = min(max(Int((column - Double(span.columns) / 2).rounded()), 0), grid.columns - span.columns)
            let y = min(max(Int((row - Double(span.rows) / 2).rounded()), 0), grid.rows - span.rows)
            if let at = screen.cells.first(where: { $0.id == dragged }), at.column == x, at.row == y { return nil }
            return .cell(page: screen.page, slot: slot(x, y))
        }
        let x = min(max(Int(column.rounded(.down)), 0), grid.columns - 1)
        let y = min(max(Int(row.rounded(.down)), 0), grid.rows - 1)
        if let cell = screen.cells.first(where: { $0.covers(column: x, row: y) }) {
            guard cell.id != dragged else { return nil }
            let combines: Bool = switch (dragged, cell.item) {
            case (.app, .app), (.app, .folder): true
            default: false
            }
            let across = column - Double(cell.column), down = row - Double(cell.row)
            // The icon is the cell's upper middle; its name is below it.
            if combines, (0.2...0.8).contains(across), (0.05...0.7).contains(down) { return .combine(cell.id) }
        }
        return .cell(page: screen.page, slot: slot(x, y))
    }

    /// The layout with `dragged` dropped there; a new folder takes `newID`.
    public static func dropping(
        _ dragged: LauncherItemID, _ drop: LauncherDrop, in layout: LauncherLayout, shape: LauncherHomeShape,
        newID: String
    ) -> LauncherLayout {
        switch drop {
        case let .combine(target):
            guard case let .app(key) = dragged else { return layout }
            return combining(key, onto: target, in: layout, shape: shape, newID: newID)
        case let .cell(page, slot):
            return moving(dragged, page: page, slot: slot, in: layout, shape: shape)
        case let .dock(index):
            return docking(dragged, at: index, in: layout, shape: shape)
        case let .today(index):
            return movingToToday(dragged, at: index, in: layout, shape: shape)
        case .onto, .place:
            return layout
        }
    }

    // MARK: Edits

    private static func edit(_ layout: LauncherLayout, shape: LauncherHomeShape, _ change: (inout Work) -> Bool)
        -> LauncherLayout {
        var work = Work(migrated(layout, shape: shape), grid: shape.grid)
        guard change(&work) else { return layout }
        return normalized(work.layout, shape: shape)
    }

    /// The layout with an item (on a page, in the dock or a folder, on the
    /// Today page, or an app from the App Library) at `slot` of page `page`;
    /// a page past the last is a new one.
    public static func moving(_ id: LauncherItemID, page: Int, slot: LauncherSlot, in layout: LauncherLayout,
                              shape: LauncherHomeShape) -> LauncherLayout {
        edit(layout, shape: shape) { work in
            let from = work.find(id).flatMap { $0.page == page ? work.pages[$0.page][$0.index].slot : nil }
            guard let item = work.take(id) else { return false }
            work.place(item, page: page, at: slot, from: from?.index(on: work.grid))
            return true
        }
    }

    /// The layout with app `key` in a new folder with app `target`, in the
    /// target's place (on a page or in the dock), or at the end of folder
    /// `target`.
    public static func combining(_ key: LauncherAppKey, onto target: LauncherItemID, in layout: LauncherLayout,
                                 shape: LauncherHomeShape, newID: String) -> LauncherLayout {
        edit(layout, shape: shape) { work in
            guard .app(key) != target else { return false }
            func combined(_ item: LauncherItem) -> LauncherItem? {
                switch item {
                case let .app(other): .folder(LauncherFolder(id: newID, name: "", apps: [other, key]))
                case var .folder(folder):
                    folder.apps.contains(key) ? nil : {
                        folder.apps.append(key)
                        return .folder(folder)
                    }()
                case .widget: nil
                }
            }
            let current = work.find(target).map { work.pages[$0.page][$0.index].item }
                ?? work.dock.first { $0.id == target }
            guard let current, combined(current) != nil, work.take(.app(key)) != nil else { return false }
            if let (page, index) = work.find(target), let made = combined(work.pages[page][index].item) {
                work.replace(index, of: page, by: made)
            } else if let index = work.dock.firstIndex(where: { $0.id == target }), let made = combined(work.dock[index]) {
                work.dock[index] = made
            } else {
                return false
            }
            return true
        }
    }

    /// The layout with app `key` at `index` of folder `id` (on a page or in
    /// the dock), counted before it leaves its place.
    public static func inserting(_ key: LauncherAppKey, intoFolder id: String, at index: Int,
                                 in layout: LauncherLayout, shape: LauncherHomeShape) -> LauncherLayout {
        edit(layout, shape: shape) { work in
            func folder(_ work: Work) -> LauncherFolder? {
                let item = work.find(.folder(id)).map { work.pages[$0.page][$0.index].item }
                    ?? work.dock.first { $0.id == .folder(id) }
                if case let .folder(folder) = item { return folder }
                return nil
            }
            guard let before = folder(work) else { return false }
            var target = index
            if let at = before.apps.firstIndex(of: key), at < index { target -= 1 }
            guard work.take(.app(key)) != nil, var after = folder(work) else { return false }
            after.apps.insert(key, at: min(max(target, 0), after.apps.count))
            if let (page, place) = work.find(.folder(id)) {
                work.replace(place, of: page, by: .folder(after))
            } else if let place = work.dock.firstIndex(where: { $0.id == .folder(id) }) {
                work.dock[place] = .folder(after)
            }
            return true
        }
    }

    /// The layout with app `key` out of folder `id`: at the first empty cell
    /// after a folder on a page, or after the last page's items for a
    /// folder in the dock.
    public static func takingOut(_ key: LauncherAppKey, of id: String, in layout: LauncherLayout,
                                 shape: LauncherHomeShape) -> LauncherLayout {
        edit(layout, shape: shape) { work in
            let item = work.find(.folder(id)).map { work.pages[$0.page][$0.index].item }
                ?? work.dock.first { $0.id == .folder(id) }
            guard item?.apps.contains(key) == true, work.take(.app(key)) != nil else { return false }
            if let (page, index) = work.find(.folder(id)) {
                let after = work.pages[page][index].slot.index(on: work.grid) + 1
                if let slot = work.board(page).firstFit(.one, from: after) {
                    work.add(Placed(item: .app(key), slot: slot), to: page)
                } else {
                    work.overflow(.app(key), after: page)
                }
            } else {
                work.append(.app(key))
            }
            return true
        }
    }

    /// The layout with an app or a folder at `index` of the dock, counted
    /// before it leaves its place. A full dock takes none from elsewhere,
    /// and the dock takes no widget.
    public static func docking(_ id: LauncherItemID, at index: Int, in layout: LauncherLayout,
                               shape: LauncherHomeShape) -> LauncherLayout {
        edit(layout, shape: shape) { work in
            if case .widget = id { return false }
            let from = work.dock.firstIndex { $0.id == id }
            guard from != nil || work.dock.count < shape.dockCapacity, let item = work.take(id) else { return false }
            var target = index
            if let from, from < index { target -= 1 }
            work.dock.insert(item, at: min(max(target, 0), work.dock.count))
            return true
        }
    }

    /// The layout with widget `id` at `index` of the Today page, counted
    /// before it leaves its place.
    public static func movingToToday(_ id: LauncherItemID, at index: Int, in layout: LauncherLayout,
                                     shape: LauncherHomeShape) -> LauncherLayout {
        guard case let .widget(widgetID) = id else { return layout }
        return edit(layout, shape: shape) { work in
            var target = index
            if let from = work.today.firstIndex(where: { $0.id == widgetID }), from < index { target -= 1 }
            guard case let .widget(widget) = work.take(id) else { return false }
            work.today.insert(widget, at: min(max(target, 0), work.today.count))
            return true
        }
    }

    /// The layout with an item off Home: an app or a folder's apps stay in
    /// the App Library alone; a widget is gone.
    public static func removing(_ id: LauncherItemID, in layout: LauncherLayout, shape: LauncherHomeShape)
        -> LauncherLayout {
        edit(layout, shape: shape) { work in
            guard work.find(id) != nil || work.dock.contains(where: { $0.id == id })
                || work.today.contains(where: { .widget($0.id) == id })
                || { if case let .app(key) = id { return work.holds(key) } else { return false } }(),
                let item = work.take(id)
            else { return false }
            for key in item.apps where !work.hidden.contains(key) { work.hidden.append(key) }
            return true
        }
    }

    /// The layout with app `key` from the App Library on Home, after the
    /// last item of the last page. An app that shows on Home stays where it
    /// is; one on a page left out of Home leaves that.
    public static func adding(_ key: LauncherAppKey, in layout: LauncherLayout, shape: LauncherHomeShape)
        -> LauncherLayout {
        edit(layout, shape: shape) { work in
            work.hidden.removeAll { $0 == key }
            if !work.shows(key), let item = work.take(.app(key)) { work.append(item) }
            return true
        }
    }

    /// The layout with a new widget: on page `page` at the first place where
    /// it covers nothing, or alone on a new page after it; or, with `page`
    /// nil, first on the Today page.
    public static func adding(_ widget: LauncherWidget, page: Int?, in layout: LauncherLayout,
                              shape: LauncherHomeShape) -> LauncherLayout {
        edit(layout, shape: shape) { work in
            guard let page else {
                work.today.insert(widget, at: 0)
                return true
            }
            var widget = widget
            widget.span = work.grid.clamp(widget.span)
            if work.pages.indices.contains(page), let slot = work.board(page).firstFit(widget.span) {
                work.add(Placed(item: .widget(widget), slot: slot), to: page)
            } else {
                work.addPage([Placed(item: .widget(widget), slot: LauncherSlot(column: 0, row: 0))], at: page + 1)
            }
            return true
        }
    }

    /// The layout with its pages in this order, each by its place now, and
    /// these of them (by their places now as well) left out of Home. The apps
    /// of a page that is not in `order` stay in the App Library alone, and its
    /// widgets are gone. At least one page shows, or nothing changes.
    public static func arrangingPages(_ order: [Int], hidden: Set<Int>, in layout: LauncherLayout,
                                      shape: LauncherHomeShape) -> LauncherLayout {
        edit(layout, shape: shape) { work in
            guard Set(order).count == order.count, order.allSatisfy(work.pages.indices.contains),
                  order.contains(where: { !hidden.contains($0) })
            else { return false }
            for page in work.pages.indices where !order.contains(page) {
                for key in work.pages[page].flatMap(\.item.apps) where !work.hidden.contains(key) {
                    work.hidden.append(key)
                }
            }
            work.arrangePages(order, away: hidden)
            return true
        }
    }

    /// The layout with folder `id` (on a page or in the dock) named `name`,
    /// on one line and within the longest name.
    public static func renaming(_ id: String, to name: String, in layout: LauncherLayout, shape: LauncherHomeShape)
        -> LauncherLayout {
        edit(layout, shape: shape) { work in
            let clipped = LauncherArrangement.clip(LauncherJSON.line(name), utf16: LauncherLayout.longestName)
            if let (page, index) = work.find(.folder(id)), case var .folder(folder) = work.pages[page][index].item {
                folder.name = clipped
                work.replace(index, of: page, by: .folder(folder))
            } else if let index = work.dock.firstIndex(where: { $0.id == .folder(id) }),
                      case var .folder(folder) = work.dock[index] {
                folder.name = clipped
                work.dock[index] = .folder(folder)
            } else {
                return false
            }
            return true
        }
    }

    /// The folder with id `id`, on a page or in the dock.
    public static func folder(_ id: String, in layout: LauncherLayout) -> LauncherFolder? {
        for item in layout.pages.flatMap({ $0 }) + layout.dock {
            if case let .folder(folder) = item, folder.id == id { return folder }
        }
        return nil
    }
}
