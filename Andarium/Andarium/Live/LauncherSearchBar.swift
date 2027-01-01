// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// Home's search button above the dock and the field of its search, which are
/// one capsule, as on iOS: it comes down a little with a pull on Home, widens
/// into the field once the pull is far enough, goes up with the keyboard, and
/// closing shrinks back into the button. The button is the dots of Home's
/// screens, the one shown bright, for a moment after the page turned, while a
/// drag is over Home and while Home is edited, when a tap on them shows every
/// page to edit.
struct LauncherHomeSearchBar: View {
    let model: LauncherHomeModel
    let count: Int
    let size: CGSize
    @FocusState private var searching: Bool
    @State private var turned = false
    @State private var rest: Task<Void, Never>?
    /// The button's and the dots' widths.
    @State private var button: CGFloat = 76
    @State private var dots: CGFloat = 40
    private static let height: CGFloat = 48

    var body: some View {
        let current = if case let .screen(index) = model.page ?? .screen(0) { index } else { -1 }
        let wide = model.searchWide
        let showsDots = count > 1 && (turned || model.dragging || model.editing) && !wide
        ZStack {
            HStack(spacing: 8) {
                ForEach(0..<count, id: \.self) { index in
                    Circle()
                        .fill(.primary.opacity(index == current ? 0.8 : 0.3))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 12)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { dots = $0 }
            .frame(height: LauncherHomeMetrics.dots)
            .contentShape(Rectangle().inset(by: -8))
            .onTapGesture { if model.editing, model.placed { model.open(.pages) } }
            .allowsHitTesting(model.editing)
            .opacity(showsDots ? 1 : 0)
            .accessibilityHidden(true)
            Button { model.openSearch() } label: {
                Label(String(localized: "Search"), systemImage: "magnifyingglass")
                    .font(.footnote)
                    .imageScale(.small)
                    .labelIconToTitleSpacing(4)
                    .frame(height: LauncherHomeMetrics.dots)
                    .padding(.horizontal, 12)
                    .fixedSize()
                    .contentShape(Rectangle().inset(by: -8))
            }
            .buttonStyle(.plain)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { button = $0 }
            .opacity(showsDots || wide ? 0 : 1)
            .allowsHitTesting(!showsDots && !wide)
            .accessibilityHidden(showsDots || wide || current < 0)
            if model.showsSearch {
                LauncherSearchField(model: model, placeholder: String(localized: "Search"), open: true,
                                    searching: $searching)
                    .opacity(wide ? 1 : 0)
                    .allowsHitTesting(model.searchOpen && !model.leftLibrary)
                    .accessibilityHidden(!model.searchOpen || model.leftLibrary)
                    .transition(.opacity)
            }
        }
        .modifier(Widening(amount: wide ? 1 : 0, scale: 1 + 0.12 * model.pull.progress,
                           from: CGSize(width: showsDots ? dots : button, height: LauncherHomeMetrics.dots),
                           to: CGSize(width: min(size.width, 640) - 24, height: Self.height)))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(LauncherHomeGeometry.space)) } action: { frame in
            if !model.searchesLibrary { model.geometry.searchBar = frame }
        }
        .frame(width: size.width, height: Self.height)
        .offset(y: middle(wide: wide) - Self.height / 2)
        .opacity(current >= 0 || wide ? 1 : 0)
        .animation(.easeInOut(duration: 0.2), value: showsDots)
        .animation(.spring(duration: 0.35), value: model.searchKeyboard)
        .onChange(of: model.page) {
            turned = true
            rest?.cancel()
            rest = Task {
                try? await Task.sleep(for: .seconds(1.2))
                if !Task.isCancelled { turned = false }
            }
        }
    }

    /// Where the middle of the capsule is: the button's place, lower by the
    /// pull, or for the field above the keyboard, without one at the button's
    /// foot.
    private func middle(wide: Bool) -> CGFloat {
        let foot = LauncherHomeMetrics.dotsTop(size, model: model) + LauncherHomeMetrics.dots
        guard wide, model.searchOpen else {
            return foot - LauncherHomeMetrics.dots / 2 + (model.searchOpen ? 0 : model.homeDrop)
        }
        return LauncherHomeMetrics.fieldFoot(size, model: model) - Self.height / 2
    }

    /// What the field takes of the view's foot, with the keyboard below it.
    static func room(_ size: CGSize, model: LauncherHomeModel) -> CGFloat {
        size.height - LauncherHomeMetrics.fieldFoot(size, model: model) + height
    }
}

/// The capsule between the button's size and the field's. Its size goes frame
/// by frame: the finger moves it up and down meanwhile, and SwiftUI would end
/// an animation of where its sides are at each of those moves, but not that of
/// how wide it is.
private struct Widening: ViewModifier, Animatable {
    var amount: CGFloat
    /// The button's as it is pulled.
    let scale: CGFloat
    let from: CGSize
    let to: CGSize

    nonisolated var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    func body(content: Content) -> some View {
        // The spring goes a little past both ends.
        content
            .frame(width: max(from.width + (to.width - from.width) * amount, LauncherHomeMetrics.dots),
                   height: max(from.height + (to.height - from.height) * amount, 1))
            .glassEffect(.regular.interactive(), in: .capsule)
            .scaleEffect(1 + (scale - 1) * (1 - min(max(amount, 0), 1)))
    }
}

/// The App Library's search at the top of its page, the same capsule closed
/// and open: a button that says what the page is, whose words go to its front
/// as it becomes the field and makes room for the button that closes it.
struct LauncherLibrarySearchBar: View {
    let model: LauncherHomeModel
    @FocusState private var searching: Bool
    static let height: CGFloat = 44

    var body: some View {
        let open = model.searchOpen && model.searchesLibrary && !model.leftLibrary
        HStack(spacing: 12) {
            LauncherSearchField(model: model, placeholder: String(localized: "App Library"), open: open,
                                searching: $searching)
                .frame(height: Self.height)
                .overlay {
                    if !open {
                        Button { model.openSearch(library: true) } label: {
                            Color.clear.contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Search"))
                    }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
            if open {
                Button { model.closeSearch() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.medium))
                        .frame(width: Self.height, height: Self.height)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel(String(localized: "Close"))
                .transition(.scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(LauncherHomeGeometry.space)) } action: { frame in
            if model.searchesLibrary { model.geometry.searchBar = frame }
        }
        .padding(.horizontal, 20)
        .offset(y: model.showsList ? model.pull.distance * 0.13 : 0)
    }
}

/// The field of both searches: the glass, its words, which are its placeholder
/// once it is open and in the middle before, and the button that empties it.
/// It takes the keyboard as the search opens.
private struct LauncherSearchField: View {
    @Bindable var model: LauncherHomeModel
    let placeholder: String
    let open: Bool
    var searching: FocusState<Bool>.Binding

    /// The room for the words, and what they take of it.
    @State private var room: CGFloat = 0
    @State private var words: CGFloat = 0
    private static let glass: CGFloat = 20
    private static let gap: CGFloat = 8

    var body: some View {
        let typed = open && !model.query.isEmpty
        HStack(spacing: Self.gap) {
            ZStack(alignment: .leading) {
                HStack(spacing: Self.gap) {
                    Image(systemName: "magnifyingglass")
                        .frame(width: Self.glass)
                    Text(placeholder)
                        .lineLimit(1)
                        .foregroundStyle(open ? HierarchicalShapeStyle.secondary : .primary)
                        .opacity(typed ? 0 : 1)
                }
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { words = $0 }
                // They go to the front as one.
                .offset(x: open ? 0 : max(0, (room - words) / 2))
                .accessibilityHidden(true)
                if open { field.padding(.leading, Self.glass + Self.gap) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { room = $0 }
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

    private var field: some View {
        TextField(text: $model.query) { Text(verbatim: "") }
            .focused(searching)
            .submitLabel(.search)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onSubmit { model.submitSearch() }
            .frame(maxHeight: .infinity)
            .accessibilityLabel(placeholder)
            .onAppear { DispatchQueue.main.async { focus() } }
            .onChange(of: model.searchOpen) { focus() }
            .onChange(of: model.leftLibrary) { focus() }
            .onDisappear {
                searching.wrappedValue = false
                model.searchKeyboard = 0
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
                let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                model.searchKeyboard = frame?.height ?? 0
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                model.searchKeyboard = 0
            }
    }

    /// A field that took the keyboard while the pager moves would stop it
    /// between two pages.
    private func focus() {
        searching.wrappedValue = model.searchOpen && !model.leftLibrary && !model.pageTurning
    }
}
