// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// One screen of Home: its items at their cells, over a background whose
/// long press starts the edit mode, and a tap ends it.
struct LauncherScreenView: View {
    let model: LauncherHomeModel
    let screen: LauncherScreen
    /// Its place among the screens.
    let index: Int
    let grid: LauncherGrid
    let area: CGRect

    var body: some View {
        let width = area.width / CGFloat(grid.columns)
        let height = area.height / CGFloat(grid.rows)
        let icon = LauncherHomeMetrics.icon(cell: CGSize(width: width, height: height), model: model)
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .launcherEmptyPlace(of: model)
            ForEach(screen.cells) { cell in
                LauncherCellView(model: model, cell: cell, anchor: .screen(index, cell.id), icon: icon)
                    .frame(width: width * CGFloat(cell.span.columns), height: height * CGFloat(cell.span.rows))
                    .offset(x: area.minX + width * CGFloat(cell.column), y: area.minY + height * CGFloat(cell.row))
                    // Its picture is on its way there from the finger.
                    .launcherStill(model.carried == cell.id)
            }
        }
    }
}

private struct LauncherCellView: View {
    let model: LauncherHomeModel
    let cell: LauncherCell
    let anchor: LauncherAnchor
    let icon: CGFloat

    var body: some View {
        let target = model.hover == .combine(cell.id)
        switch cell.item {
        case let .app(app):
            LauncherAppIcon(model: model, app: app, place: .home, target: target, size: icon, anchor: anchor,
                            labeled: !model.largeIcons)
        case let .folder(folder, apps):
            LauncherFolderIcon(model: model, folder: folder, apps: apps, place: .home, target: target, size: icon,
                               anchor: anchor, labeled: !model.largeIcons)
        case let .widget(widget):
            LauncherWidgetView(model: model, widget: widget)
                .padding(6)
        }
    }
}

extension View {
    /// A place of Home with nothing on it: a long press there starts the edit
    /// mode, and a tap ends it.
    func launcherEmptyPlace(of model: LauncherHomeModel) -> some View {
        onTapGesture { if model.editing { model.endEditing() } }
            .onLongPressGesture(minimumDuration: 0.5) { model.startEditing() }
    }

    /// Goes to its place at once, and leaves the one before, whatever glides
    /// around it.
    func launcherStill(_ still: Bool) -> some View {
        transaction { if still { $0.animation = nil } }
            .transition(still ? .identity : .opacity)
    }
}

/// An app's icon image, or its placeholder.
struct LauncherIconImage: View {
    let image: UIImage?
    let app: LauncherApp
    var size: CGFloat = LauncherAppIcon.size

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                AndroidAppPlaceholder(id: app.component.identifier, label: app.label)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Keeps the frame of an icon the launcher's motion may ask for.
    func launcherAnchor(_ anchor: LauncherAnchor?, in model: LauncherHomeModel) -> some View {
        onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(LauncherHomeGeometry.space))
        } action: { frame in
            if let anchor { model.geometry.anchors[anchor] = frame }
        }
    }
}

/// One app: its icon, its name (not in the dock) and its count. A tap opens
/// it; a long press offers its details and its removal, or from the App
/// Library its place on Home.
struct LauncherAppIcon: View {
    let model: LauncherHomeModel
    let app: LauncherApp
    let place: LauncherPlace
    /// An app dragged here would make a folder with it.
    var target = false
    var size: CGFloat = Self.size
    var anchor: LauncherAnchor?
    var labeled = true
    static let size: CGFloat = 60
    @Environment(\.colorScheme) private var colorScheme

    /// On Home's background the name's colour follows that.
    private var names: LauncherNameStyle {
        place == .home ? model.wallpapers.names(dark: colorScheme == .dark) : LauncherNameStyle()
    }

    private var handle: LauncherItemHandle {
        LauncherItemHandle(item: LauncherLifted(id: .app(app.key), place: place),
                           reach: labeled ? LauncherItemHandle.named : LauncherItemHandle.bare,
                           picture: .drawn { LauncherIconImage(image: model.icons[app.component.identifier], app: app,
                                                               size: size) }, removes: !place.keeps) {
            model.actions(on: app, at: place)
        }
    }

    var body: some View {
        let away = model.isAway(.app(app.key), from: place)
        // While Home is edited a tap on an icon does nothing, as on iOS.
        Button { if !model.editing || place.keeps { model.launch(app) } } label: {
            VStack(spacing: 6) {
                LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: size)
                    .overlay(alignment: .topTrailing) { badge }
                    .background {
                        if target {
                            RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                                .fill(.ultraThinMaterial)
                                .frame(width: size * 1.3, height: size * 1.3)
                        }
                    }
                    .scaleEffect(target ? 1.08 : 1)
                    .animation(.spring(duration: 0.2), value: target)
                    .launcherEdited(.app(app.key), in: model, at: place, size: size, corner: size * 0.2237)
                    .opacity(away || anchor != nil && model.leftOut == anchor ? 0 : 1)
                    .launcherAnchor(anchor, in: model)
                    .launcherMarked(handle, in: model)
                if labeled {
                    Text(app.label)
                        .font(size > 64 ? .footnote : .caption)
                        .lineLimit(1)
                        .foregroundStyle(names.color)
                        .shadow(color: .black.opacity(names.shadow), radius: 2, y: 0.5)
                        .frame(maxWidth: .infinity)
                        .opacity(away ? 0 : 1)
                        .animation(.easeOut(duration: 0.2), value: away)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.label)
        .accessibilityValue(app.badge > 0 ? String(localized: "\(app.badge) notifications") : "")
        .launcherActions(handle)
    }

    @ViewBuilder
    private var badge: some View {
        if app.badge > 0 {
            Text(verbatim: app.badge > 99 ? "99+" : "\(app.badge)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .frame(minWidth: 20, minHeight: 20)
                .background(Capsule().fill(.red))
                .offset(x: 6, y: -6)
                .accessibilityHidden(true)
        }
    }
}

/// A folder on Home or in the dock: its first apps' icons on a tile, and its
/// name (not in the dock). A tap opens it; a long press renames it or takes
/// it off Home.
struct LauncherFolderIcon: View {
    let model: LauncherHomeModel
    let folder: LauncherFolder
    let apps: [LauncherApp]
    let place: LauncherPlace
    var target = false
    var size: CGFloat = LauncherAppIcon.size
    var anchor: LauncherAnchor?
    var labeled = true
    @Environment(\.colorScheme) private var colorScheme

    private var names: LauncherNameStyle { model.wallpapers.names(dark: colorScheme == .dark) }

    private var handle: LauncherItemHandle {
        LauncherItemHandle(item: LauncherLifted(id: .folder(folder.id), place: place),
                           reach: labeled ? LauncherItemHandle.named : LauncherItemHandle.bare,
                           picture: .seen(corner: size * 0.2237)) { model.actions(on: folder) }
    }

    var body: some View {
        let away = model.isAway(.folder(folder.id), from: place)
        Button { model.showFolder(folder.id) } label: {
            VStack(spacing: 6) {
                LauncherFolderTile(model: model, apps: apps, size: size)
                    .scaleEffect(target ? 1.12 : 1)
                    .animation(.spring(duration: 0.2), value: target)
                    // iOS has no button on a folder either: its menu takes it off Home.
                    .launcherEdited(.folder(folder.id), in: model, at: place, size: size, corner: size * 0.2237,
                                    removes: false)
                    .opacity(away ? 0 : 1)
                    .launcherAnchor(anchor, in: model)
                    .launcherMarked(handle, in: model)
                if labeled {
                    Text(LauncherFolderPanel.name(of: folder))
                        .font(size > 64 ? .footnote : .caption)
                        .lineLimit(1)
                        .foregroundStyle(names.color)
                        .shadow(color: .black.opacity(names.shadow), radius: 2, y: 0.5)
                        .frame(maxWidth: .infinity)
                        .opacity(away ? 0 : 1)
                        .animation(.easeOut(duration: 0.2), value: away)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LauncherFolderPanel.name(of: folder))
        .accessibilityValue(String(localized: "Folder"))
        .launcherActions(handle)
    }
}

/// A folder's tile: its first nine apps, three by three, as iOS draws a folder.
struct LauncherFolderTile: View {
    let model: LauncherHomeModel
    let apps: [LauncherApp]
    let size: CGFloat

    var body: some View {
        let (spacing, small) = Self.measures(size)
        let column = GridItem(.fixed(small), spacing: spacing)
        return LazyVGrid(columns: [column, column, column], spacing: spacing) {
            ForEach(apps.prefix(9)) { app in
                LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: small)
                    // One that was dropped on the folder is still on its way.
                    .opacity(model.carried == .app(app.key) ? 0 : 1)
            }
        }
        .padding(spacing)
        .frame(width: size, height: size, alignment: .top)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        .accessibilityHidden(true)
    }

    private static func measures(_ size: CGFloat) -> (spacing: CGFloat, small: CGFloat) {
        let spacing = size * 0.06
        return (spacing, (size - spacing * 4) / 3)
    }

    /// Where the tile over `frame` has its app at `index` of the first nine.
    static func slot(_ index: Int, in frame: CGRect) -> CGRect {
        let (spacing, small) = measures(frame.width)
        return CGRect(x: frame.minX + spacing + (small + spacing) * CGFloat(index % 3),
                      y: frame.minY + spacing + (small + spacing) * CGFloat(index / 3), width: small, height: small)
    }
}
