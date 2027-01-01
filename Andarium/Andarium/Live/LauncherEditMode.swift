// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// What the edit mode's menu opens in place of Home's icons, or over them.
enum LauncherEditor {
    /// Every page small, to leave out of Home, put in order or take away.
    case pages
    /// The size of Home's icons.
    case customize
    /// What is behind them.
    case wallpaper
}

/// A question before something leaves Home, which the container puts to the
/// person as a system alert.
struct LauncherConfirmation {
    let title: String
    let message: String
    let button: String
    var destroys = false
    let perform: () -> Void
}

// Home's edit mode, as iOS's: a long press on an empty place, or an item
// that a finger takes along, starts it. The icons jiggle with a button that
// takes each off Home, a finger that slides on one moves it, a page follows
// the last, and where Android's status bar was are the menu and the button
// that ends it (`LauncherEditStrip`).
extension LauncherHomeModel {
    /// Whether the strip at the top stands in for Android's status bar.
    var showsStrip: Bool { editing || editor == .wallpaper }

    /// Whether a finger that slides on an item takes it along. In the App
    /// Library, which scrolls, it has to rest on one first.
    var slides: Bool {
        editing && editor == nil && picker == nil && page != .library && !searchOpen && openLibraryFolder == nil
    }

    func startEditing() {
        guard rich, !editing, !dragging, !panelOpen else { return }
        impact()
        editing = true
    }

    func endEditing() {
        if editor == .pages { editor = nil }
        editing = false
    }

    /// The edit mode's menu, or the dots of the pages, opened one.
    func open(_ editor: LauncherEditor) {
        withAnimation(.spring(duration: 0.35)) {
            // Only the pages are a part of the edit mode, as on iOS.
            if editor != .pages { editing = false }
            self.editor = editor
        }
    }

    func closeEditor() {
        withAnimation(.spring(duration: 0.35)) { editor = nil }
    }

    /// Asks before an item leaves Home.
    func askToRemove(_ id: LauncherItemID) {
        switch id {
        case let .app(key):
            guard let app = apps.first(where: { $0.key == key }) else { return }
            confirm(LauncherConfirmation(
                title: String(localized: "Remove “\(app.label)”?"),
                message: String(localized: "Removing it from the Home Screen keeps the app in the App Library."),
                button: String(localized: "Remove from Home Screen")
            ) { [weak self] in self?.removeGently(id) })
        case let .widget(widgetID):
            let widget = layout.allItems.lazy.compactMap { item -> LauncherWidget? in
                if case let .widget(widget) = item, widget.id == widgetID { return widget }
                return nil
            }.first
            guard let widget else { return }
            confirm(LauncherConfirmation(
                title: String(localized: "Remove the “\(LauncherHostWidgets.name(of: widget, in: self))” widget?"),
                message: String(localized: "Removing this widget deletes no apps or data."),
                button: String(localized: "Remove"), destroys: true
            ) { [weak self] in self?.removeGently(id) })
        case .folder:
            break
        }
    }

    private func removeGently(_ id: LauncherItemID) {
        withAnimation(.spring(duration: 0.35)) { remove(id) }
    }

    // MARK: Pages

    /// Every page of Home as it would show, those left out as well, by its
    /// place in the layout.
    func everyPage(on grid: LauncherGrid) -> [LauncherScreen] {
        var whole = layout
        whole.hiddenPages = []
        return LauncherPlacement.screens(whole, apps: apps, grid: grid).filter { layout.pages.indices.contains($0.page) }
    }

    func showPage(_ page: Int, _ shows: Bool) {
        var hidden = layout.hiddenPages
        if shows { hidden.remove(page) } else { hidden.insert(page) }
        arrangePages(Array(layout.pages.indices), hidden: hidden)
    }

    func arrangePages(_ order: [Int], hidden: Set<Int>) {
        let shape = shape
        edit { LauncherPlacement.arrangingPages(order, hidden: hidden, in: $0, shape: shape) }
    }

    func askToRemove(page: Int) {
        confirm(LauncherConfirmation(
            title: String(localized: "Remove this page?"),
            message: String(localized: "Its apps stay in the App Library. Its widgets are removed."),
            button: String(localized: "Remove"), destroys: true
        ) { [weak self] in
            guard let self else { return }
            withAnimation(.spring(duration: 0.35)) {
                self.arrangePages(self.layout.pages.indices.filter { $0 != page },
                                  hidden: self.layout.hiddenPages.subtracting([page]))
            }
        })
    }
}

/// The jiggle of an item that can be moved, with iOS's own values: turning
/// by 0.03 radians and moving by 0.4 points either way, each at a pace of its
/// own, from a moment of its own. A large one turns less, so that its corners
/// move as far as an icon's.
private struct LauncherJiggle: ViewModifier {
    let on: Bool
    /// The longer side, in points.
    let size: CGFloat
    /// Ends at once, for a picture of the item.
    let still: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var phase = Phase.rest
    @State private var wait = Double.random(in: 0..<0.25)

    private enum Phase { case rest, one, other }

    private func value(_ most: Double) -> Double {
        switch phase {
        case .rest: 0
        case .one: -most
        case .other: most
        }
    }

    private func swing(_ duration: Double) -> Animation? {
        switch phase {
        case .other: .timingCurve(0.36, 0, 0.63, 1, duration: duration).repeatForever(autoreverses: true).delay(wait)
        case .one: nil
        case .rest: still ? nil : .easeOut(duration: 0.1)
        }
    }

    func body(content: Content) -> some View {
        let wanted = on && !reduced && !still
        content
            .animation(swing(0.128)) { $0.rotationEffect(.radians(value(0.03 * min(1, 62 / max(size, 1))))) }
            .animation(swing(0.134)) { $0.offset(x: value(0.4)) }
            .animation(swing(0.142)) { $0.offset(y: value(0.4)) }
            .onChange(of: wanted, initial: true) {
                phase = wanted ? .one : .rest
                guard wanted else { return }
                // From one end to the other, over and over.
                DispatchQueue.main.async { if phase == .one { phase = .other } }
            }
    }
}

/// The button at the top left of an item that takes it off Home. A tap on it
/// is `LauncherHomeDrag`'s, as the item under it takes taps too.
struct LauncherMinus: View {
    static let size: CGFloat = 25.6

    /// How far its middle is inside the corner of an item with this radius, as on iOS.
    static func inset(corner: CGFloat) -> CGFloat { max(0, 0.2929 * corner - 1.886) }

    var body: some View {
        Image(systemName: "minus")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.black.opacity(0.85))
            .frame(width: Self.size, height: Self.size)
            .background(.regularMaterial, in: Circle())
            .environment(\.colorScheme, .light)
            .shadow(color: .black.opacity(0.12), radius: 1.5, y: 0.5)
            .accessibilityHidden(true)
    }
}

extension View {
    /// An item as the edit mode shows it: jiggling, with the button that
    /// takes it off Home where it has one.
    func launcherEdited(_ id: LauncherItemID, in model: LauncherHomeModel, at place: LauncherPlace, size: CGFloat,
                        corner: CGFloat, removes: Bool = true) -> some View {
        let edits = model.editing && !place.keeps
        let still = model.posing == id
        let inset = LauncherMinus.inset(corner: corner) - LauncherMinus.size / 2
        return overlay(alignment: .topLeading) {
            ZStack {
                if edits, removes, !still {
                    LauncherMinus().transition(.scale(scale: 0.2).combined(with: .opacity))
                }
            }
            .offset(x: inset, y: inset)
            .animation(still ? nil : .spring(duration: 0.25), value: edits)
        }
        .modifier(LauncherJiggle(on: edits, size: size, still: still))
    }
}

/// The strip that stands in for Android's status bar while Home is edited:
/// Home's background, as Android draws its icons over Home, with the menu at
/// the left and the button that ends the edit mode at the right, beside the
/// camera, as on iOS.
final class LauncherEditStrip: UIView {
    private let hosting: UIHostingController<LauncherEditStripView>

    init(model: LauncherHomeModel) {
        hosting = UIHostingController(rootView: LauncherEditStripView(model: model, size: .zero))
        super.init(frame: .zero)
        clipsToBounds = true
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(hosting.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Over the top of the guest's screen.
    func place(over guest: CGRect, height: CGFloat) {
        let frame = CGRect(x: guest.minX, y: guest.minY, width: guest.width, height: height)
        guard self.frame != frame || hosting.rootView.size != guest.size else { return }
        self.frame = frame
        hosting.view.frame = bounds
        hosting.rootView = LauncherEditStripView(model: hosting.rootView.model, size: guest.size)
    }
}

struct LauncherEditStripView: View {
    let model: LauncherHomeModel
    /// The whole of the guest's screen.
    let size: CGSize

    var body: some View {
        let height = model.insets.top
        let pages = model.editor == .pages
        let folder = model.openFolder != nil && !model.leftFolder
        ZStack(alignment: .top) {
            backdrop
                .frame(width: size.width, height: size.height)
                .frame(width: size.width, height: height, alignment: .top)
                .clipped()
            HStack {
                if model.editor == .wallpaper {
                    word(String(localized: "Cancel")) { model.endWallpaper(keep: false) }
                } else if !pages, !folder, model.page != .library {
                    menu.transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                Spacer()
                if model.editor == .wallpaper {
                    word(String(localized: "Done")) { model.endWallpaper(keep: true) }
                } else if !folder {
                    Button { model.endEditing() } label: { Self.glyph("checkmark") }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .accessibilityLabel(String(localized: "Done"))
                }
            }
            // Android's status bar leaves 8 points below itself to Home.
            .frame(height: max(height - 4, Self.button.height))
            .padding(.horizontal, size.width > 600 ? 24 : 36)
        }
        .frame(width: size.width, height: height, alignment: .top)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.2), value: model.page)
        .animation(.easeInOut(duration: 0.2), value: folder)
    }

    private static let button = CGSize(width: 66, height: 28)

    private static func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .bold))
            .frame(width: button.width, height: button.height)
            .contentShape(Capsule())
    }

    private func word(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 12)
                .frame(minWidth: Self.button.width, minHeight: Self.button.height)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .glassEffect(.regular.interactive(), in: .capsule)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var backdrop: some View {
        if model.editor == .wallpaper {
            Color.black
        } else {
            ZStack {
                LauncherBackgroundView(store: model.wallpapers)
                // What the Today page and an open folder lay over it.
                if model.page == .today { Rectangle().fill(.ultraThinMaterial) }
                if model.openFolder != nil, !model.leftFolder { Color.black.opacity(0.2) }
            }
        }
    }

    private var menu: some View {
        Menu {
            Button { model.openPicker() } label: {
                Label(String(localized: "Add Widget"), systemImage: "widget.small.badge.plus")
            }
            Button { model.open(.customize) } label: {
                Label(String(localized: "Customize"), systemImage: "paintbrush")
            }
            Button { model.open(.wallpaper) } label: {
                Label(String(localized: "Edit Wallpaper"), systemImage: "photo.on.rectangle")
            }
            if model.placed {
                Button { model.open(.pages) } label: {
                    Label(String(localized: "Edit Pages"), systemImage: "square.on.square")
                }
            }
        } label: {
            Self.glyph("paintbrush.fill")
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel(String(localized: "Edit"))
    }
}

/// Every page of Home, small, in place of Home: the check below one leaves it
/// out of Home, one left out has a button that takes it away, and a finger
/// that slides on one moves it.
struct LauncherPagesEditor: View {
    let model: LauncherHomeModel
    let size: CGSize
    let grid: LauncherGrid
    /// The page in the finger, where its middle is and was, and the order meanwhile.
    @State private var moved: Int?
    @State private var middle = CGPoint.zero
    @State private var start: CGPoint?
    @State private var order: [Int]?
    private static let space = "launcher.pages"

    var body: some View {
        let pages = model.everyPage(on: grid)
        let order = order ?? pages.map(\.page)
        let layout = Layout(count: pages.count, size: size, area: model.geometry.grid)
        ScrollView {
            ZStack(alignment: .topLeading) {
                ForEach(pages, id: \.page) { page in
                    let index = order.firstIndex(of: page.page) ?? 0
                    let place = moved == page.page ? middle : layout.place(index)
                    cell(page, layout: layout, last: pages.count - model.layout.hiddenPages.count == 1)
                        .position(place)
                        .zIndex(moved == page.page ? 1 : 0)
                        .gesture(slide(page.page, order: order, layout: layout))
                }
            }
            .coordinateSpace(.named(Self.space))
            .frame(width: size.width, height: layout.height)
            .frame(minHeight: size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .frame(width: size.width, height: size.height)
    }

    /// Where the small pages are: two beside each other, three from the fifth on.
    private struct Layout {
        let columns: Int
        let pitch: CGSize
        let scale: CGFloat
        /// The part of a page that shows: its grid, with a margin.
        let area: CGRect
        let count: Int
        let width: CGFloat
        static let foot: CGFloat = 66

        init(count: Int, size: CGSize, area: CGRect) {
            let columns = size.width > size.height ? 4 : count > 4 ? 3 : 2
            self.columns = max(min(columns, count), 1)
            self.count = count
            self.area = area.insetBy(dx: -area.minX, dy: -24)
            width = size.width
            let across = min(size.width * 0.9 / CGFloat(columns), 260)
            scale = across * 0.8 / max(size.width, 1)
            pitch = CGSize(width: across, height: self.area.height * scale + Self.foot + 24)
        }

        var rows: Int { max((count + columns - 1) / columns, 1) }
        var height: CGFloat { CGFloat(rows) * pitch.height + 140 }
        var page: CGSize { CGSize(width: area.width * scale, height: area.height * scale) }

        func place(_ index: Int) -> CGPoint {
            let left = (width - pitch.width * CGFloat(columns)) / 2
            return CGPoint(x: left + pitch.width * (CGFloat(index % columns) + 0.5),
                           y: 70 + pitch.height * (CGFloat(index / columns) + 0.5))
        }

        func index(at point: CGPoint) -> Int {
            let left = (width - pitch.width * CGFloat(columns)) / 2
            let column = min(max(Int((point.x - left) / pitch.width), 0), columns - 1)
            let row = min(max(Int((point.y - 70) / pitch.height), 0), rows - 1)
            return min(row * columns + column, count - 1)
        }
    }

    private func slide(_ page: Int, order: [Int], layout: Layout) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(Self.space))
            .onChanged { value in
                if moved == nil {
                    moved = page
                    self.order = order
                }
                guard moved == page, var now = self.order, let from = now.firstIndex(of: page),
                      let first = order.firstIndex(of: page)
                else { return }
                // It keeps its place under the finger.
                let start = self.start ?? layout.place(first)
                self.start = start
                middle = CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height)
                let to = layout.index(at: middle)
                guard to != from else { return }
                now.remove(at: from)
                now.insert(page, at: to)
                withAnimation(.spring(duration: 0.3)) { self.order = now }
            }
            .onEnded { _ in
                guard moved == page, let now = self.order, let to = now.firstIndex(of: page) else { return }
                withAnimation(.spring(duration: 0.3)) { middle = layout.place(to) } completion: {
                    // The pages take their new numbers where they are.
                    moved = nil
                    start = nil
                    self.order = nil
                    guard now != Array(now.indices) else { return }
                    let hidden = model.layout.hiddenPages
                    model.arrangePages(now, hidden: hidden)
                }
            }
    }

    private func cell(_ page: LauncherScreen, layout: Layout, last: Bool) -> some View {
        let shows = !model.layout.hiddenPages.contains(page.page)
        let name = String(localized: "Page \(page.page + 1)")
        return VStack(spacing: 0) {
            LauncherPagePicture(model: model, screen: page, grid: grid, area: layout.area, scale: layout.scale)
                .opacity(shows ? 1 : 0.5)
                .frame(width: layout.page.width, height: layout.page.height)
                .glassEffect(.regular, in: .rect(cornerRadius: 22))
                .overlay(alignment: .topLeading) {
                    if !shows {
                        Button { model.askToRemove(page: page.page) } label: { LauncherMinus() }
                            .buttonStyle(.plain)
                            .offset(x: -8, y: -8)
                            .accessibilityLabel(String(localized: "Remove"))
                            .transition(.scale(scale: 0.2).combined(with: .opacity))
                    }
                }
                .contentShape(Rectangle())
            Button {
                withAnimation(.spring(duration: 0.25)) { model.showPage(page.page, !shows) }
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 17, weight: .bold))
                    .opacity(!shows ? 0 : last ? 0.4 : 1)
                    .frame(width: 36, height: 36)
                    .contentShape(Circle().inset(by: -6))
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            // Home keeps a page.
            .disabled(shows && last)
            .frame(height: Layout.foot, alignment: .center)
            .accessibilityLabel(name)
            .accessibilityValue(shows ? String(localized: "Shown") : String(localized: "Not shown"))
            .accessibilityAddTraits(shows ? .isSelected : [])
        }
        .modifier(LauncherJiggle(on: moved != page.page, size: 180, still: false))
    }
}

/// A page's items where they are, without names, this much smaller.
private struct LauncherPagePicture: View {
    let model: LauncherHomeModel
    let screen: LauncherScreen
    let grid: LauncherGrid
    let area: CGRect
    let scale: CGFloat

    var body: some View {
        let whole = model.geometry.grid
        let cell = CGSize(width: whole.width / CGFloat(grid.columns), height: whole.height / CGFloat(grid.rows))
        let icon = LauncherHomeMetrics.icon(cell: cell, model: model)
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(screen.cells) { place in
                face(place.item, icon: icon)
                    .frame(width: cell.width * CGFloat(place.span.columns), height: cell.height * CGFloat(place.span.rows))
                    .offset(x: whole.minX + cell.width * CGFloat(place.column),
                            y: whole.minY - area.minY + cell.height * CGFloat(place.row))
            }
        }
        .frame(width: area.width, height: area.height, alignment: .topLeading)
        .scaleEffect(scale)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func face(_ item: LauncherShownItem, icon: CGFloat) -> some View {
        switch item {
        case let .app(app):
            LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: icon)
        case let .folder(_, apps):
            LauncherFolderTile(model: model, apps: apps, size: icon)
        case let .widget(widget):
            LauncherWidgetFace(model: model, widget: widget).padding(6)
        }
    }
}

/// The size of Home's icons, in a panel at the foot of Home; a tap beside it
/// closes it. Android has no counterpart of iOS's dark, clear and tinted icons.
struct LauncherCustomizePanel: View {
    let model: LauncherHomeModel
    let size: CGSize

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { model.closeEditor() }
                .accessibilityHidden(true)
            VStack(spacing: 24) {
                Text(String(localized: "Customize"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 44) {
                    choice(String(localized: "icons.small", defaultValue: "Small"), large: false)
                    choice(String(localized: "icons.large", defaultValue: "Large"), large: true)
                }
            }
            .padding(.top, 24)
            .padding(.bottom, 28)
            .frame(width: min(size.width - 16, 480))
            .glassEffect(.regular, in: .rect(cornerRadius: 46))
            .padding(.bottom, 8)
        }
        .frame(width: size.width, height: size.height)
    }

    private func choice(_ name: String, large: Bool) -> some View {
        let chosen = model.largeIcons == large
        return Button {
            withAnimation(.spring(duration: 0.35)) { model.largeIcons = large }
        } label: {
            VStack(spacing: 12) {
                VStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: large ? 15 : 11, style: .continuous)
                        .fill(.primary.opacity(0.85))
                        .frame(width: large ? 62 : 46, height: large ? 62 : 46)
                    if !large {
                        Capsule().fill(.primary.opacity(0.5)).frame(width: 34, height: 5)
                    }
                }
                .frame(width: 64, height: 64)
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    .background(.primary.opacity(chosen ? 0.18 : 0), in: Capsule())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
