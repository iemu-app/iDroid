// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// The App Library's list over Home: every app by name in sections of its
/// first letter, a search field that keeps the ones whose name holds what
/// was typed, and, for a guest that takes `launcher.search`, a web search of
/// it. A swipe down from the top of the list closes it; an app dragged from
/// it goes onto Home.
struct LauncherSearchView: View {
    @Bindable var model: LauncherHomeModel
    @FocusState private var searching: Bool
    @State private var atTop = true
    @State private var keyboard: CGFloat = 0

    var body: some View {
        let text = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let apps = LauncherDrawer.apps(model.apps, matching: text)
        VStack(spacing: 12) {
            header(typed: !text.isEmpty)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if !text.isEmpty, model.offersSearch {
                        Button { model.webSearch() } label: {
                            Label(String(localized: "Search the Web for “\(text)”"), systemImage: "globe")
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 12)
                    }
                    if apps.isEmpty {
                        Text(String(localized: "No Results"))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else if !text.isEmpty {
                        ForEach(apps) { row($0) }
                    } else {
                        ForEach(Self.sections(apps), id: \.letter) { section in
                            Section {
                                ForEach(section.apps) { row($0) }
                            } header: {
                                Text(verbatim: section.letter)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 4)
                                    .background(.regularMaterial)
                                    .accessibilityAddTraits(.isHeader)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .contentMargins(.bottom, max(model.insets.bottom, keyboard) + 12, for: .scrollContent)
            .scrollDismissesKeyboard(.immediately)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y <= -geometry.contentInsets.top + 1
            } action: { _, top in
                atTop = top
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial)
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
            let down = value.translation.height
            if atTop, down > 80, down > abs(value.translation.width) * 1.5 { model.closeSearch() }
        })
        .onAppear {
            guard model.searchOnOpen else { return }
            DispatchQueue.main.async { searching = true }
        }
        .onDisappear { searching = false }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
            keyboard = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboard = 0
        }
    }

    /// The apps, in their order, in sections by their first letter, Latin
    /// letters each their own and anything else together.
    static func sections(_ apps: [LauncherApp]) -> [(letter: String, apps: [LauncherApp])] {
        var sections: [(letter: String, apps: [LauncherApp])] = []
        for app in apps {
            let first = String(app.label.prefix(1)).folding(options: [.diacriticInsensitive, .caseInsensitive,
                                                                       .widthInsensitive], locale: nil).uppercased()
            let letter = first.count == 1 && ("A"..."Z").contains(first) ? first : "#"
            if let index = sections.firstIndex(where: { $0.letter == letter }) {
                sections[index].apps.append(app)
            } else {
                sections.append((letter, [app]))
            }
        }
        return sections
    }

    private func row(_ app: LauncherApp) -> some View {
        Button { model.launch(app) } label: {
            HStack(spacing: 12) {
                LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: 40)
                Text(app.label)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.label)
        .contextMenu {
            if model.offersInfo {
                Button(String(localized: "App Info"), systemImage: "info.circle") { model.info(app.key) }
            }
            if model.offersSlideOver {
                Button(String(localized: "Open in Slide Over"), systemImage: "rectangle.righthalf.inset.filled") {
                    model.slideOver(app.key)
                }
            }
            if !model.onHome(app.key) {
                Button(String(localized: "Add to Home Screen"), systemImage: "plus.square") { model.addToHome(app.key) }
            }
        }
        .onDrag { model.provider(.app(app.key), from: .library) } preview: {
            LauncherIconImage(image: model.icons[app.component.identifier], app: app)
        }
    }

    private func header(typed: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(String(localized: "App Library"), text: $model.query)
                    .focused($searching)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit { model.submitSearch() }
                if typed {
                    Button { model.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Clear Text"))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(.thinMaterial, in: Capsule())
            Button(String(localized: "Cancel")) { model.closeSearch() }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
        }
        .padding(.horizontal, 16)
        .padding(.top, model.insets.top)
    }
}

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
        .onChange(of: model.renaming) {
            guard model.renaming else { return }
            name = folder.name
            naming = true
        }
        .onDisappear { model.geometry.folderPanel = .zero }
    }

    @ViewBuilder
    private var title: some View {
        if model.renaming {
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
        if model.renaming, name != folder.name { model.rename(folder.id, to: name) }
        model.renaming = false
    }

    private func finish() {
        commit()
        model.closeFolder()
    }
}

/// The built-in widgets to add to the page shown (a screen of Home or the
/// Today page), each in its sizes.
struct LauncherWidgetPicker: View {
    let model: LauncherHomeModel
    let size: CGSize

    private struct Choice: Identifiable {
        let kind: LauncherWidgetKind
        let columns: Int
        let rows: Int
        let symbol: String
        let name: String
        var id: String { "\(kind.rawValue) \(columns) \(rows)" }
    }

    private var choices: [Choice] {
        [
            Choice(kind: .clock, columns: 2, rows: 2, symbol: "clock", name: String(localized: "Clock")),
            Choice(kind: .clock, columns: 4, rows: 2, symbol: "clock", name: String(localized: "Clock")),
            Choice(kind: .search, columns: 4, rows: 1, symbol: "magnifyingglass", name: String(localized: "Search")),
            Choice(kind: .weather, columns: 2, rows: 2, symbol: "cloud.sun", name: String(localized: "Weather")),
            Choice(kind: .weather, columns: 4, rows: 2, symbol: "cloud.sun", name: String(localized: "Weather")),
        ]
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.2)
                .contentShape(Rectangle())
                .onTapGesture { model.picker = nil }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(String(localized: "Add Widget"))
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { model.picker = nil } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 32, height: 32)
                            .background(.thinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Close"))
                }
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(choices) { choice in
                            Button { model.addWidget(choice.kind, span: LauncherSpan(columns: choice.columns, rows: choice.rows)) } label: {
                                row(choice)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: size.height * 0.6)
                Text(String(localized: "Weather data by Open-Meteo.com"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(width: min(size.width - 32, 420))
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
        .frame(width: size.width, height: size.height)
    }

    private func row(_ choice: Choice) -> some View {
        HStack(spacing: 12) {
            Image(systemName: choice.symbol)
                .font(.title2)
                .frame(width: 44, height: 44)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(choice.name).font(.body.weight(.medium))
                Text(verbatim: "\(choice.columns) × \(choice.rows)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "plus.circle.fill")
                .font(.title2)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
