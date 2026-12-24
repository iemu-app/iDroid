// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// One screen of Home: its items at their cells, over a background whose
/// long press opens the widget picker.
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
                .onLongPressGesture(minimumDuration: 0.5) { model.openPicker() }
            ForEach(screen.cells) { cell in
                LauncherCellView(model: model, cell: cell, anchor: .screen(index, cell.id), icon: icon)
                    .frame(width: width * CGFloat(cell.span.columns), height: height * CGFloat(cell.span.rows))
                    .offset(x: area.minX + width * CGFloat(cell.column), y: area.minY + height * CGFloat(cell.row))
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
            LauncherAppIcon(model: model, app: app, place: .home, target: target, size: icon, anchor: anchor)
        case let .folder(folder, apps):
            LauncherFolderIcon(model: model, folder: folder, apps: apps, place: .home, target: target, size: icon,
                               anchor: anchor)
        case let .widget(widget):
            LauncherWidgetView(model: model, widget: widget)
                .padding(6)
        }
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

    var body: some View {
        Button { model.launch(app) } label: {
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
                    .opacity(anchor != nil && model.leftOut == anchor ? 0 : 1)
                    .launcherAnchor(anchor, in: model)
                if labeled {
                    Text(app.label)
                        .font(size > 64 ? .footnote : .caption)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.label)
        .accessibilityValue(app.badge > 0 ? String(localized: "\(app.badge) notifications") : "")
        .contextMenu { menu }
        .onDrag { model.provider(.app(app.key), from: place) } preview: {
            LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: size)
        }
    }

    @ViewBuilder
    private var menu: some View {
        if model.offersInfo {
            Button(String(localized: "App Info"), systemImage: "info.circle") { model.info(app.key) }
        }
        if model.offersSlideOver {
            Button(String(localized: "Open in Slide Over"), systemImage: "rectangle.righthalf.inset.filled") {
                model.slideOver(app.key)
            }
        }
        switch place {
        case .home, .dock:
            Button(String(localized: "Remove from Home Screen"), systemImage: "minus.circle", role: .destructive) {
                model.remove(.app(app.key))
            }
        case let .folder(id):
            Button(String(localized: "Remove from Folder"), systemImage: "folder.badge.minus") {
                model.takeOut(app.key, of: id)
            }
            Button(String(localized: "Remove from Home Screen"), systemImage: "minus.circle", role: .destructive) {
                model.remove(.app(app.key))
            }
        case .recent, .library:
            if !model.onHome(app.key) {
                Button(String(localized: "Add to Home Screen"), systemImage: "plus.square") { model.addToHome(app.key) }
            }
        }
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

    var body: some View {
        Button { model.showFolder(folder.id) } label: {
            VStack(spacing: 6) {
                tile
                    .scaleEffect(target ? 1.12 : 1)
                    .animation(.spring(duration: 0.2), value: target)
                    .launcherAnchor(anchor, in: model)
                if labeled {
                    Text(LauncherFolderPanel.name(of: folder))
                        .font(size > 64 ? .footnote : .caption)
                        .lineLimit(1)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LauncherFolderPanel.name(of: folder))
        .accessibilityValue(String(localized: "Folder"))
        .contextMenu {
            Button(String(localized: "Rename"), systemImage: "pencil") { model.showFolder(folder.id, renaming: true) }
            Button(String(localized: "Remove from Home Screen"), systemImage: "minus.circle", role: .destructive) {
                model.remove(.folder(folder.id))
            }
        }
        .onDrag { model.provider(.folder(folder.id), from: place) } preview: { tile }
    }

    /// The tile: the first nine apps, three by three, as iOS draws a folder.
    private var tile: some View {
        let spacing = size * 0.06
        let small = (size - spacing * 4) / 3
        let column = GridItem(.fixed(small), spacing: spacing)
        return LazyVGrid(columns: [column, column, column], spacing: spacing) {
            ForEach(apps.prefix(9)) { app in
                LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: small)
            }
        }
        .padding(spacing)
        .frame(width: size, height: size, alignment: .top)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
        .accessibilityHidden(true)
    }
}
