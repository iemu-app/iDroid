// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// The search over Home's screens, as Spotlight's: the suggested apps at the
/// top and the field at the foot, above the keyboard, over Home, which
/// `LauncherHomeView` blurs. What is typed keeps the apps whose name holds it
/// and, for a guest that takes `launcher.search`, offers a web search of it.
/// A pull down on Home brings it out under the finger (`searchOut`), and it
/// takes the keyboard once it is open. A tap beside the apps or a swipe down
/// closes it; an app dragged from it goes onto Home.
struct LauncherSpotlightView: View {
    @Bindable var model: LauncherHomeModel
    let size: CGSize
    @FocusState private var searching: Bool
    @State private var keyboard: CGFloat = 0
    /// The person asked for one row of suggestions.
    @AppStorage("NativeHomeFewSuggestions") private var few = false

    private var columns: Int { size.width >= 600 ? 6 : 4 }

    var body: some View {
        let text = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let out = model.searchOut
        let field = LauncherHomeMetrics.ramp(out, from: 0.6, to: 0.9)
        // Without the keyboard the field is where Home's search button is.
        let foot = size.height - LauncherHomeMetrics.dotsTop(size, model: model) - LauncherHomeMetrics.dots
        VStack(spacing: 8) {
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
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .opacity(LauncherHomeMetrics.ramp(out, from: 0.15, to: 0.95))
            .offset(y: model.searchDrop)
            .contentShape(Rectangle())
            .onTapGesture { model.closeSearch() }
            .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
                let down = value.translation.height
                if text.isEmpty, down > 80, down > abs(value.translation.width) * 1.5 { model.closeSearch() }
            })
            self.field(typed: !text.isEmpty)
                .padding(.horizontal, 12)
                .frame(maxWidth: 142 + (min(size.width, 640) - 142) * field)
                .opacity(field)
        }
        .padding(.bottom, keyboard > 0 ? keyboard + 8 : foot)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.spring(duration: 0.35), value: keyboard)
        .launcherSearchKeyboard($searching, height: $keyboard, model: model)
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

    private func icons(_ apps: [LauncherApp]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns), spacing: 14) {
            ForEach(apps) { app in
                Button { model.launch(app) } label: {
                    VStack(spacing: 5) {
                        LauncherIconImage(image: model.icons[app.component.identifier], app: app)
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
                .launcherFoundApp(app, model: model)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 14)
        .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
    }

    private func field(typed: Bool) -> some View {
        LauncherSearchField(model: model, placeholder: String(localized: "Search"), typed: typed, searching: $searching)
            .frame(height: 48)
            .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// The App Library's list on its page, as iOS's: every app by name in
/// sections of its first letter with an index of the letters at the side, the
/// search field at the top and a button beside it that closes the list, as a
/// swipe down from the top of the list does. A swipe sideways turns the page
/// back to Home's screens and closes it too. What is typed keeps the apps
/// whose name holds it; an app dragged from the list goes onto Home.
struct LauncherLibrarySearchView: View {
    @Bindable var model: LauncherHomeModel
    @FocusState private var searching: Bool
    @State private var atTop = true
    @State private var keyboard: CGFloat = 0
    /// What Andarium's side keys take of the edge, with the room a finger has on them.
    private static let sideKeys: CGFloat = 36

    var body: some View {
        let text = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let apps = LauncherDrawer.apps(model.apps, matching: text)
        let sections = text.isEmpty ? Self.sections(apps) : []
        let bottom = max(model.insets.bottom, keyboard)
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
                            Text(verbatim: section.letter)
                                .font(.headline)
                                .padding(.vertical, 4)
                                .accessibilityAddTraits(.isHeader)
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
            // Until the list is open the page's own field shows.
            .safeAreaBar(edge: .top, spacing: 8) { header(typed: !text.isEmpty).opacity(model.searchOpen ? 1 : 0) }
            .offset(y: model.searchDrop * 0.5)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y <= -geometry.contentInsets.top + 1
            } action: { _, top in
                atTop = top
            }
            .overlay(alignment: .trailing) {
                if sections.count > 1 {
                    LauncherLetterIndex(letters: sections.map(\.letter)) { proxy.scrollTo($0, anchor: .top) }
                        .padding(.top, model.insets.top + 56)
                        .padding(.bottom, bottom + 8)
                        .padding(.trailing, Self.sideKeys)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { value in
            let down = value.translation.height
            if atTop, down > 80, down > abs(value.translation.width) * 1.5 { model.closeSearch() }
        })
        .launcherSearchKeyboard($searching, height: $keyboard, model: model)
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
            VStack(spacing: 0) {
                Button { model.launch(app) } label: {
                    HStack(spacing: 14) {
                        LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: 44)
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
                .launcherFoundApp(app, model: model)
                Divider().padding(.leading, 58)
            }
        }
    }

    private func header(typed: Bool) -> some View {
        HStack(spacing: 12) {
            LauncherSearchField(model: model, placeholder: String(localized: "App Library"), typed: typed,
                                searching: $searching)
                .frame(height: 44)
                .glassEffect(.regular.interactive(), in: .capsule)
            Button { model.closeSearch() } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(String(localized: "Close"))
        }
        .padding(.horizontal, 16)
        .padding(.top, model.insets.top + 4)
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

/// The field of both searches, and the button that empties it.
private struct LauncherSearchField: View {
    @Bindable var model: LauncherHomeModel
    let placeholder: String
    let typed: Bool
    var searching: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .accessibilityHidden(true)
            TextField(placeholder, text: $model.query)
                .focused(searching)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit { model.submitSearch() }
                .frame(maxHeight: .infinity)
            if typed {
                Button { model.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Clear Text"))
            }
        }
        .padding(.horizontal, 16)
    }
}

private extension View {
    /// The search takes the keyboard as it opens, and hears how much of the
    /// screen's foot the keyboard covers.
    func launcherSearchKeyboard(
        _ searching: FocusState<Bool>.Binding, height: Binding<CGFloat>, model: LauncherHomeModel
    ) -> some View {
        onAppear {
            DispatchQueue.main.async { searching.wrappedValue = model.searchOpen && !model.pageTurning }
        }
            .onChange(of: model.searchOpen) { _, open in searching.wrappedValue = open && !model.pageTurning }
            .onDisappear { searching.wrappedValue = false }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
                let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                height.wrappedValue = frame?.height ?? 0
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                height.wrappedValue = 0
            }
    }

    /// What an app found can do besides opening: its menu, and a drag onto Home.
    func launcherFoundApp(_ app: LauncherApp, model: LauncherHomeModel) -> some View {
        contextMenu {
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
}
