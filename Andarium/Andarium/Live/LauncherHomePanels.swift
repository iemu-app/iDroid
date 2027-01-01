// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// An open folder over Home: its name, which a tap on it edits, and its
/// apps, which move in it by dragging and out of it by dragging them off
/// the panel; a tap outside closes it.
struct LauncherFolderPanel: View {
    @Bindable var model: LauncherHomeModel
    let folder: LauncherFolder
    let apps: [LauncherApp]
    let size: CGSize
    let grid: LauncherGrid
    @State private var name = ""
    @FocusState private var naming: Bool

    /// The name a folder shows: its own, or "Folder".
    static func name(of folder: LauncherFolder) -> String {
        folder.name.isEmpty ? String(localized: "Folder") : folder.name
    }

    var body: some View {
        let columns = grid.columns >= 6 ? 4 : 3
        let width = min(size.width - 48, CGFloat(columns) * 104 + 40)
        let rows = max((apps.count + columns - 1) / columns, 1)
        let height = min(CGFloat(rows) * LauncherHomeGeometry.folderRow, size.height * 0.55)
        ZStack {
            Color.black.opacity(0.2)
                .contentShape(Rectangle())
                .onTapGesture { finish() }
                .accessibilityHidden(true)
            VStack(spacing: 14) {
                title
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: columns), spacing: 0) {
                        ForEach(apps) { app in
                            LauncherAppIcon(model: model, app: app, place: .folder(folder.id))
                                .frame(height: LauncherHomeGeometry.folderRow)
                        }
                    }
                    .onGeometryChange(for: CGRect.self) { proxy in
                        proxy.frame(in: .named(LauncherHomeGeometry.space))
                    } action: { frame in
                        model.geometry.folderGrid = frame
                        model.geometry.folderColumns = columns
                    }
                }
                .frame(height: height)
                .scrollBounceBehavior(.basedOnSize)
            }
            .padding(20)
            .frame(width: width)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 32, style: .continuous))
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(LauncherHomeGeometry.space))
            } action: { frame in
                model.geometry.folderPanel = frame
            }
        }
        .frame(width: size.width, height: size.height)
        .opacity(model.leftFolder ? 0 : 1)
        .allowsHitTesting(!model.leftFolder)
        .onAppear {
            name = folder.name
            if model.renaming { naming = true }
        }
        .onChange(of: model.editing) {
            if !model.editing, name != folder.name { model.rename(folder.id, to: name) }
        }
        .onChange(of: model.renaming) {
            guard model.renaming else { return }
            name = folder.name
            naming = true
        }
        .onDisappear { model.geometry.folderPanel = .zero }
    }

    @ViewBuilder
    private var title: some View {
        if model.editing {
            HStack {
                TextField(String(localized: "Folder Name"), text: $name)
                    .font(.title2.weight(.semibold))
                    .focused($naming)
                    .submitLabel(.done)
                    .onSubmit { commit() }
                if !name.isEmpty {
                    Button { name = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Clear Text"))
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .background(.thinMaterial, in: Capsule())
        } else if model.renaming {
            TextField(String(localized: "Folder Name"), text: $name)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .focused($naming)
                .submitLabel(.done)
                .onSubmit { commit() }
        } else {
            Button { model.renaming = true } label: {
                Text(Self.name(of: folder))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityHint(String(localized: "Rename"))
        }
    }

    private func commit() {
        if model.renaming || model.editing, name != folder.name { model.rename(folder.id, to: name) }
        model.renaming = false
    }

    private func finish() {
        commit()
        model.closeFolder()
    }
}
