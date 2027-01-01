// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// Where Android's own widgets would come from. Nothing in the guest hosts
/// them yet, so `LauncherHomeModel.androidWidgets` is nil: the gallery then
/// lists the host's widgets alone, and one that the layout has anyway shows
/// that it is not available. The layout keeps an Android widget by its
/// AppWidget provider and user, which is what a host in the guest binds.
protocol LauncherWidgetHosting: AnyObject {
    /// The widgets that Android's applications offer, sized in Home's cells.
    var offers: [LauncherWidgetOffer] { get }
    /// An offered widget's picture for the gallery.
    func picture(of offer: LauncherWidgetOffer, span: LauncherSpan) -> UIImage?
    /// What draws a widget that is on Home and takes its touches; nil until
    /// it is there.
    func view(for widget: LauncherWidget) -> UIView?
}

/// The widgets the host draws.
enum LauncherHostWidgets {
    static var offers: [LauncherWidgetOffer] {
        [
            LauncherWidgetOffer(kind: .clock, name: String(localized: "Clock"),
                                about: String(localized: "See the time and the date."),
                                spans: [LauncherSpan(columns: 2, rows: 2), LauncherSpan(columns: 4, rows: 2)]),
            LauncherWidgetOffer(kind: .weather, name: String(localized: "Weather"),
                                about: String(localized: "See the weather where you are."),
                                spans: [LauncherSpan(columns: 2, rows: 2), LauncherSpan(columns: 4, rows: 2)]),
            LauncherWidgetOffer(kind: .search, name: String(localized: "Search"),
                                about: String(localized: "Find an app or search the web."),
                                spans: [LauncherSpan(columns: 4, rows: 1)]),
        ]
    }

    static func symbol(_ kind: LauncherWidgetKind) -> String {
        switch kind {
        case .clock: "clock.fill"
        case .weather: "cloud.sun.fill"
        case .search: "magnifyingglass"
        default: "square.grid.2x2.fill"
        }
    }

    static func color(_ kind: LauncherWidgetKind) -> Color {
        switch kind {
        case .clock: .black
        case .weather: .blue
        default: .gray
        }
    }

    /// What a widget on Home is called: its application, or the host's kind.
    static func name(of widget: LauncherWidget, in model: LauncherHomeModel) -> String {
        if let package = widget.provider?.component.packageName,
           let app = model.apps.first(where: { $0.component.packageName == package }) {
            return app.label
        }
        return offers.first { $0.kind == widget.kind }?.name ?? String(localized: "Android Widget")
    }
}

/// The widget gallery, a sheet over Home as on iOS: a search, and the
/// sources of widgets; one opens its widgets, each size a page, with the
/// button that adds it to the page shown.
struct LauncherWidgetGallery: View {
    let model: LauncherHomeModel
    @State private var query = ""
    @State private var open: LauncherWidgetGroup?

    private var groups: [LauncherWidgetGroup] {
        LauncherWidgetCatalog.groups(host: LauncherHostWidgets.offers, android: model.androidWidgets?.offers ?? [],
                                     apps: model.apps)
    }

    var body: some View {
        let found = LauncherWidgetCatalog.search(groups, for: query)
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(String(localized: "Search Widgets"), text: $query)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Clear Text"))
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.horizontal, 26)
            .padding(.top, 30)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(found) { group in
                        Button { open = group } label: { row(group) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.immediately)
        }
        .sheet(item: $open) { group in
            LauncherWidgetGroupView(model: model, group: group) { open = nil }
                .presentationDragIndicator(.visible)
        }
    }

    private func row(_ group: LauncherWidgetGroup) -> some View {
        HStack(spacing: 16) {
            LauncherWidgetGroupIcon(model: model, group: group, size: 48)
            Text(group.name).font(.body)
            Spacer()
        }
        .frame(height: 72)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.separator).frame(height: 0.5).padding(.leading, 64)
        }
        .padding(.leading, 26)
        .contentShape(Rectangle())
    }
}

/// An application's icon, or for the host's own widgets a symbol in its place.
private struct LauncherWidgetGroupIcon: View {
    let model: LauncherHomeModel
    let group: LauncherWidgetGroup
    let size: CGFloat

    var body: some View {
        if let app = group.app {
            LauncherIconImage(image: model.icons[app.component.identifier], app: app, size: size)
        } else {
            let kind = group.offers.first?.kind ?? .android
            Image(systemName: LauncherHostWidgets.symbol(kind))
                .font(.system(size: size * 0.5))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(LauncherHostWidgets.color(kind).gradient,
                            in: RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

/// One source's widgets, every size of each on a page.
private struct LauncherWidgetGroupView: View {
    let model: LauncherHomeModel
    let group: LauncherWidgetGroup
    let close: () -> Void
    @State private var page: Int? = 0

    private struct Choice {
        let offer: LauncherWidgetOffer
        let span: LauncherSpan
    }

    var body: some View {
        let choices = group.offers.flatMap { offer in offer.spans.map { Choice(offer: offer, span: $0) } }
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                LauncherWidgetGroupIcon(model: model, group: group, size: 30)
                Text(group.name).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Close"))
            }
            .padding(.leading, 22)
            .padding(.trailing, 12)
            .padding(.top, 16)
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(choices.indices, id: \.self) { index in
                            choice(choices[index])
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .id(index)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $page)
                .scrollIndicators(.hidden)
            }
            HStack(spacing: 10) {
                ForEach(choices.indices, id: \.self) { index in
                    Circle().fill(.primary.opacity(index == page ? 0.9 : 0.35)).frame(width: 8, height: 8)
                }
            }
            .opacity(choices.count > 1 ? 1 : 0)
            .padding(.vertical, 14)
            .accessibilityHidden(true)
            Button {
                let chosen = choices[min(max(page ?? 0, 0), choices.count - 1)]
                model.addWidget(chosen.offer, span: chosen.span)
            } label: {
                Label(String(localized: "Add Widget"), systemImage: "plus.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: 420)
                    .frame(height: 50)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .background(group.app == nil ? LauncherHostWidgets.color(group.offers[0].kind) : .blue, in: Capsule())
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
    }

    private func choice(_ choice: Choice) -> some View {
        // As large as it would be on Home.
        let area = model.geometry.grid
        let cell = CGSize(width: area.width / CGFloat(max(model.grid.columns, 1)),
                          height: area.height / CGFloat(max(model.grid.rows, 1)))
        let size = CGSize(width: cell.width * CGFloat(choice.span.columns) - 12,
                          height: cell.height * CGFloat(choice.span.rows) - 12)
        return VStack(spacing: 6) {
            Text(choice.offer.name).font(.title2.weight(.bold))
            Text(choice.offer.about)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if choice.offer.kind == .weather {
                Text(String(localized: "Weather data by Open-Meteo.com"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Group {
                if choice.offer.provider != nil {
                    if let picture = model.androidWidgets?.picture(of: choice.offer, span: choice.span) {
                        Image(uiImage: picture).resizable().scaledToFit()
                    } else {
                        LauncherWidgetGroupIcon(model: model, group: group, size: 64)
                    }
                } else {
                    LauncherWidgetFace(model: model, widget: choice.offer.widget(id: "offer", span: choice.span), sample: true)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: size.width, height: size.height)
            .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
            Spacer(minLength: 12)
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .accessibilityElement(children: .combine)
    }
}
