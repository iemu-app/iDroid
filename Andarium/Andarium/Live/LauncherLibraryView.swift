// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// The App Library, Home's last page (`LauncherLibrary`): a search field
/// that opens its list over the page (`LauncherLibrarySearchView`), as a pull
/// down does under the finger, then the suggestions, the apps added lately and a
/// folder for each category, each a tile of its first apps, which a tap
/// opens; a folder of more than four shows three and the next four small,
/// whose tap opens the folder. Nothing on it is edited; an app dragged from
/// it goes onto Home.
struct LauncherLibraryView: View {
    let model: LauncherHomeModel
    let size: CGSize
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let searching = model.searchOpen && model.searchesLibrary && !model.leftLibrary
        ZStack {
            tiles(searching: searching)
                .allowsHitTesting(!searching)
                .accessibilityHidden(searching)
            (colorScheme == .dark ? Color.black : Color.white)
                .opacity(0.35 * model.libraryOut)
                .allowsHitTesting(false)
            if model.searchOpen || model.searchPull > 0, model.searchesLibrary {
                LauncherLibrarySearchView(model: model)
                    .opacity(LauncherHomeMetrics.ramp(model.libraryOut, from: 0.3, to: 0.95))
                    .allowsHitTesting(searching)
                    .accessibilityHidden(!searching)
                    .transition(.opacity)
            }
        }
    }

    private func tiles(searching: Bool) -> some View {
        let library = model.library
        let side: CGFloat = 20
        let spacing: CGFloat = 20
        let usable = min(size.width - side * 2, 1100)
        let columns = max(2, Int((usable + spacing) / (170 + spacing)))
        let tile = (usable - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        return ScrollView {
            VStack(spacing: 20) {
                Button { model.openSearch(library: true) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .accessibilityHidden(true)
                        Text(String(localized: "App Library"))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(.thinMaterial, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Search"))
                // The list's own field takes its place once it is open.
                .opacity(searching ? 0 : 1)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(tile), spacing: spacing), count: columns),
                          spacing: 18) {
                    if !library.suggestions.isEmpty {
                        LauncherLibraryTile(model: model, title: String(localized: "Suggestions"),
                                            apps: library.suggestions, panel: nil, size: tile)
                    }
                    if !library.recentlyAdded.isEmpty {
                        LauncherLibraryTile(model: model, title: String(localized: "Recently Added"),
                                            apps: library.recentlyAdded, panel: .recentlyAdded, size: tile)
                    }
                    ForEach(library.folders) { folder in
                        LauncherLibraryTile(model: model, title: LauncherLibraryNames.name(folder.category),
                                            apps: folder.apps, panel: .category(folder.category), size: tile)
                    }
                }
                .blur(radius: 24 * model.libraryOut)
                .scaleEffect(1 - 0.06 * model.libraryOut, anchor: .top)
            }
            .frame(width: usable)
            .padding(.top, model.insets.top + 8)
            .padding(.bottom, model.insets.bottom + 20)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 1 - $0.contentInsets.top } action: { _, down in
            model.scrolled(.library, down: down)
        }
    }
}

/// The names of the App Library's folders.
enum LauncherLibraryNames {
    static func name(_ category: LauncherCategory) -> String {
        switch category {
        case .social: String(localized: "library.social", defaultValue: "Social")
        case .entertainment: String(localized: "Entertainment")
        case .games: String(localized: "Games")
        case .creativity: String(localized: "Creativity")
        case .productivity: String(localized: "Productivity & Finance")
        case .information: String(localized: "Information & Reading")
        case .utilities: String(localized: "Utilities")
        case .travel: String(localized: "Travel")
        case .shopping: String(localized: "Shopping & Food")
        case .health: String(localized: "Health & Fitness")
        case .education: String(localized: "Education")
        case .other: String(localized: "library.other", defaultValue: "Other")
        }
    }

    static func name(_ panel: LauncherLibraryPanel) -> String {
        switch panel {
        case let .category(category): name(category)
        case .recentlyAdded: String(localized: "Recently Added")
        }
    }
}

/// A tile of the App Library: up to four apps; or, for a folder of more,
/// three and the next four small, which open the folder.
private struct LauncherLibraryTile: View {
    let model: LauncherHomeModel
    let title: String
    let apps: [LauncherApp]
    /// The folder the small apps open; nil for the suggestions, all apps.
    let panel: LauncherLibraryPanel?
    let size: CGFloat

    var body: some View {
        let padding = size * 0.1
        let spacing = size * 0.1
        let big = (size - padding * 2 - spacing) / 2
        let folded = panel != nil && apps.count > 4
        let shown = Array(apps.prefix(folded ? 3 : 4))
        VStack(spacing: 6) {
            Grid(horizontalSpacing: spacing, verticalSpacing: spacing) {
                GridRow {
                    slot(shown, 0, big)
                    slot(shown, 1, big)
                }
                GridRow {
                    slot(shown, 2, big)
                    if folded, let panel {
                        cluster(Array(apps.dropFirst(3).prefix(4)), panel: panel, size: big)
                    } else {
                        slot(shown, 3, big)
                    }
                }
            }
            .padding(padding)
            .frame(width: size, height: size)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: size * 0.2, style: .continuous))
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func slot(_ apps: [LauncherApp], _ index: Int, _ size: CGFloat) -> some View {
        if apps.indices.contains(index) {
            LauncherAppIcon(model: model, app: apps[index], place: .library, size: size, labeled: false)
                .frame(width: size, height: size)
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }

    private func cluster(_ apps: [LauncherApp], panel: LauncherLibraryPanel, size: CGFloat) -> some View {
        let spacing = size * 0.08
        let small = (size - spacing) / 2
        return Button { model.showLibraryFolder(panel) } label: {
            Grid(horizontalSpacing: spacing, verticalSpacing: spacing) {
                GridRow {
                    image(apps, 0, small)
                    image(apps, 1, small)
                }
                GridRow {
                    image(apps, 2, small)
                    image(apps, 3, small)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LauncherLibraryNames.name(panel))
        .accessibilityValue(String(localized: "Folder"))
    }

    @ViewBuilder
    private func image(_ apps: [LauncherApp], _ index: Int, _ size: CGFloat) -> some View {
        if apps.indices.contains(index) {
            LauncherIconImage(image: model.icons[apps[index].component.identifier], app: apps[index], size: size)
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }
}

/// A folder of the App Library over Home: its name and every app of it; a
/// tap outside closes it.
struct LauncherLibraryFolderPanel: View {
    let model: LauncherHomeModel
    let panel: LauncherLibraryPanel
    let size: CGSize

    var body: some View {
        let apps: [LauncherApp] = switch panel {
        case let .category(category): model.library.folders.first { $0.category == category }?.apps ?? []
        case .recentlyAdded: model.library.recentlyAdded
        }
        let columns = size.width >= 600 ? 5 : 4
        let width = min(size.width - 32, CGFloat(columns) * 100 + 40)
        ZStack {
            Color.black.opacity(0.2)
                .contentShape(Rectangle())
                .onTapGesture { model.closeLibraryFolder() }
                .accessibilityHidden(true)
            VStack(spacing: 14) {
                Text(LauncherLibraryNames.name(panel))
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: columns), spacing: 0) {
                        ForEach(apps) { app in
                            LauncherAppIcon(model: model, app: app, place: .library)
                                .frame(height: LauncherHomeGeometry.folderRow)
                        }
                    }
                }
                .frame(maxHeight: size.height * 0.6)
                .fixedSize(horizontal: false, vertical: true)
                .scrollBounceBehavior(.basedOnSize)
            }
            .padding(20)
            .frame(width: width)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
        }
        .frame(width: size.width, height: size.height)
    }
}

/// The Today page, Home's first: its widgets alone, in rows of up to four
/// cells, over a blur of Home. A long press on an empty place, or the
/// button below them, opens the widget picker for it; a widget dragged here
/// joins it.
struct LauncherTodayView: View {
    let model: LauncherHomeModel
    let size: CGSize
    let grid: LauncherGrid

    var body: some View {
        let columns = 4
        let width = min(size.width - 32, 480)
        let side = width / CGFloat(columns)
        let cells = LauncherPlacement.today(model.layout.today, columns: columns)
        let rows = cells.map { $0.row + $0.span.rows }.max() ?? 0
        ScrollView {
            VStack(spacing: 20) {
                ZStack(alignment: .topLeading) {
                    ForEach(cells) { cell in
                        if case let .widget(widget) = cell.item {
                            LauncherWidgetView(model: model, widget: widget)
                                .padding(6)
                                .frame(width: side * CGFloat(cell.span.columns),
                                       height: side * CGFloat(cell.span.rows))
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .named(LauncherHomeGeometry.space))
                                } action: { frame in
                                    model.geometry.today[widget.id] = frame
                                }
                                .offset(x: side * CGFloat(cell.column), y: side * CGFloat(cell.row))
                        }
                    }
                }
                .frame(width: width, height: side * CGFloat(rows), alignment: .topLeading)
                if model.rich {
                    Button { model.openPicker() } label: {
                        Label(String(localized: "Add Widget"), systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .frame(height: 36)
                            .background(.thinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, model.insets.top + 12)
            .padding(.bottom, model.insets.bottom + 20)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 1 - $0.contentInsets.top } action: { _, down in
            model.scrolled(.today, down: down)
        }
        .background {
            Rectangle()
                .fill(.ultraThinMaterial)
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.5) { model.openPicker() }
        }
    }
}
