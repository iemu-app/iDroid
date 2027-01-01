// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// What Home's search shows over Home, which `LauncherHomeView` blurs: the
/// suggested apps at the top, and the apps whose name holds what is typed in
/// its field (`LauncherHomeSearchBar`), with a web search of it for a guest
/// that takes `launcher.search`. As on iOS, a tap beside the apps closes the
/// search, as does a finger that goes up, at once, before it lifts; one that
/// goes down pulls the apps along a little and lets them back. An app dragged
/// from it goes onto Home.
struct LauncherSpotlightView: View {
    @Bindable var model: LauncherHomeModel
    let size: CGSize
    /// The last of the apps shows: a finger going up has nothing to scroll.
    @State private var atEnd = true
    /// The person asked for one row of suggestions.
    @AppStorage("NativeHomeFewSuggestions") private var few = false

    private var columns: Int { size.width >= 600 ? 6 : 4 }

    var body: some View {
        let text = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        ScrollView {
            VStack(spacing: 12) {
                if text.isEmpty {
                    suggestions
                } else {
                    results(text)
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .contentMargins(.top, model.insets.top + 6, for: .scrollContent)
        .scrollBounceBehavior(.always)
        .scrollDismissesKeyboard(text.isEmpty ? .never : .immediately)
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY >= $0.contentSize.height - 1 } action: { _, end in
            atEnd = end
        }
        .opacity(model.suggestionsShown)
        .offset(y: model.pull.suggestions)
        .contentShape(Rectangle())
        .onTapGesture { model.closeSearch() }
        .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { value in
            let up = -value.translation.height
            guard model.searchOpen, text.isEmpty, atEnd, up > 16, up > abs(value.translation.width) * 1.5 else { return }
            model.closeSearch()
        })
        .padding(.bottom, LauncherHomeSearchBar.room(size, model: model) + 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.spring(duration: 0.35), value: model.searchKeyboard)
    }

    @ViewBuilder
    private var suggestions: some View {
        let apps = model.library.searchSuggestions
        if !apps.isEmpty {
            HStack {
                Text(String(localized: "Suggestions"))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if apps.count > columns {
                    Button(few ? String(localized: "Show More") : String(localized: "Show Less")) {
                        withAnimation(.spring(duration: 0.3)) { few.toggle() }
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            icons(few ? Array(apps.prefix(columns)) : apps)
        }
    }

    @ViewBuilder
    private func results(_ text: String) -> some View {
        let apps = LauncherDrawer.apps(model.apps, matching: text)
        if !apps.isEmpty { icons(apps) }
        if model.offersSearch {
            Button { model.webSearch() } label: {
                Label(String(localized: "Search the Web for “\(text)”"), systemImage: "globe")
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24, style: .continuous))
        } else if apps.isEmpty {
            Text(String(localized: "No Results"))
                .foregroundStyle(.secondary)
                .padding(.top, 40)
        }
    }

    private func found(_ app: LauncherApp) -> LauncherItemHandle {
        LauncherItemHandle(item: LauncherLifted(id: .app(app.key), place: .found), reach: LauncherItemHandle.named,
                           picture: .drawn { LauncherIconImage(image: model.icons[app.component.identifier], app: app) }) {
            model.actions(on: app, at: .found)
        }
    }

    private func icons(_ apps: [LauncherApp]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns), spacing: 14) {
            ForEach(apps) { app in
                let handle = found(app)
                Button { model.launch(app) } label: {
                    VStack(spacing: 5) {
                        LauncherIconImage(image: model.icons[app.component.identifier], app: app)
                            .launcherMarked(handle, in: model)
                        Text(app.label)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(app.label)
                .launcherActions(handle)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 14)
        .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
    }
}

/// The App Library's list on its page, as iOS's: every app by name, with an
/// index of the letters at the side, under the page's search field
/// (`LauncherLibrarySearchBar`), whose button beside it closes the list. A
/// swipe sideways turns the page back to Home's screens and closes it too.
/// What is typed keeps the apps whose name holds it; an app dragged from the
/// list goes onto Home.
struct LauncherLibrarySearchView: View {
    let model: LauncherHomeModel
    /// What Andarium's side keys take of the edge, with the room a finger has on them.
    private static let sideKeys: CGFloat = 36
    /// From this many apps on iOS heads the letters in the list.
    private static let headed = 75

    var body: some View {
        let text = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let apps = LauncherDrawer.apps(model.apps, matching: text)
        let sections = text.isEmpty ? Self.sections(apps) : []
        let bottom = max(model.insets.bottom, model.searchKeyboard)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if !text.isEmpty {
                        rows(apps)
                    }
                    ForEach(sections, id: \.letter) { section in
                        Section {
                            rows(section.apps)
                        } header: {
                            header(section.letter, shown: apps.count >= Self.headed)
                        }
                        .id(section.letter)
                    }
                    if apps.isEmpty {
                        Text(String(localized: "No Results"))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    }
                }
                .padding(.leading, 20)
                .padding(.trailing, Self.sideKeys + 24)
            }
            .contentMargins(.bottom, bottom + 12, for: .scrollContent)
            .scrollDismissesKeyboard(.immediately)
            .scrollIndicators(.hidden)
            // What scrolls under the field blurs away.
            .scrollEdgeEffectStyle(.soft, for: .top)
            .safeAreaBar(edge: .top, spacing: 8) { Color.clear.frame(height: LauncherLibraryView.barFoot(model)) }
            .offset(y: model.pull.distance * 0.45)
            .overlay(alignment: .trailing) {
                if sections.count > 1 {
                    LauncherLetterIndex(letters: sections.map(\.letter)) { proxy.scrollTo($0, anchor: .top) }
                        .padding(.top, LauncherLibraryView.barFoot(model) + 8)
                        .padding(.bottom, bottom + 8)
                        .padding(.trailing, Self.sideKeys)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
    }

    /// A letter over its apps: seen in a long list, and always there for
    /// VoiceOver, which goes by it.
    @ViewBuilder
    private func header(_ letter: String, shown: Bool) -> some View {
        if shown {
            Text(verbatim: letter)
                .font(.headline)
                .padding(.vertical, 4)
                .accessibilityAddTraits(.isHeader)
        } else {
            Color.clear
                .frame(height: 1)
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: letter))
                .accessibilityAddTraits(.isHeader)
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

    private func rows(_ apps: [LauncherApp]) -> some View {
        ForEach(apps) { app in
            let handle = LauncherItemHandle(
                item: LauncherLifted(id: .app(app.key), place: .found), reach: LauncherItemHandle.row,
                picture: .drawn { LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: 44) }
            ) {
                model.actions(on: app, at: .found)
            }
            VStack(spacing: 0) {
                Button { model.launch(app) } label: {
                    HStack(spacing: 14) {
                        LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: 44)
                            .launcherMarked(handle, in: model)
                        Text(app.label)
                            .lineLimit(1)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(app.label)
                .launcherActions(handle)
                Divider().padding(.leading, 58)
            }
        }
    }
}

/// The alphabet at the side of the App Library's list: a finger on a letter,
/// or moving along them, brings its section to the top, or the next one there
/// is. Where the letters would be too small, a dot stands for every other one.
private struct LauncherLetterIndex: View {
    /// The sections there are.
    let letters: [String]
    let jump: (String) -> Void
    @State private var last: String?
    /// How often a section came up: each time ticks.
    @State private var jumps = 0

    private static let alphabet = (UInt8(ascii: "A")...UInt8(ascii: "Z")).map { String(UnicodeScalar($0)) } + ["#"]

    private func section(for letter: String) -> String? {
        if letters.contains(letter) { return letter }
        return letters.filter { $0 != "#" }.sorted().first { $0 > letter && letter != "#" } ?? letters.last
    }

    var body: some View {
        GeometryReader { geometry in
            let count = Self.alphabet.count
            let row = min(15, geometry.size.height / CGFloat(count))
            let height = row * CGFloat(count)
            VStack(spacing: 0) {
                ForEach(Array(Self.alphabet.enumerated()), id: \.element) { index, letter in
                    Text(verbatim: row < 12 && index % 2 == 1 && index < count - 1 ? "•" : letter)
                        .font(.system(size: row < 12 ? 9 : 11, weight: .semibold))
                        .frame(width: 24, height: row)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let index = min(max(Int(value.location.y / row), 0), count - 1)
                guard let letter = section(for: Self.alphabet[index]), letter != last else { return }
                last = letter
                jumps += 1
                jump(letter)
            }.onEnded { _ in last = nil })
            .frame(height: height)
            .frame(maxHeight: .infinity)
        }
        .frame(width: 24)
        .interfaceFeedback(.selection, trigger: jumps)
        // The sections' headers are what VoiceOver goes by.
        .accessibilityHidden(true)
    }
}
