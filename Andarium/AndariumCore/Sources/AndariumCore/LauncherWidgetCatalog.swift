// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A widget that can be added to Home, in its sizes: one the host draws, or
/// an Android application's (`provider`), which the guest names.
public struct LauncherWidgetOffer: Identifiable, Equatable, Sendable {
    public var kind: LauncherWidgetKind
    public var name: String
    public var about: String
    /// Its sizes, from the smallest; never empty.
    public var spans: [LauncherSpan]
    /// An Android widget's AppWidget provider and the user whose it is.
    public var provider: LauncherAppKey?

    public var id: String {
        provider.map { "\($0.user) \($0.component.identifier)" } ?? kind.rawValue
    }

    /// A widget the host draws.
    public init(kind: LauncherWidgetKind, name: String, about: String, spans: [LauncherSpan]) {
        self.kind = kind
        self.name = name
        self.about = about
        self.spans = spans.isEmpty ? [.one] : spans
    }

    /// An Android application's widget.
    public init(provider: LauncherAppKey, name: String, about: String, spans: [LauncherSpan]) {
        self.init(kind: .android, name: name, about: about, spans: spans)
        self.provider = provider
    }

    /// The widget as Home's layout keeps it.
    public func widget(id: String, span: LauncherSpan) -> LauncherWidget {
        LauncherWidget(id: id, kind: kind, span: span, provider: provider)
    }
}

/// The widgets of one source in the gallery: a kind the host draws, or one
/// Android application's.
public struct LauncherWidgetGroup: Identifiable, Equatable, Sendable {
    /// The application whose widgets these are; nil for the host's own.
    public var app: LauncherApp?
    public var name: String
    public var offers: [LauncherWidgetOffer]

    public var id: String { app.map { "app \($0.key.user) \($0.component.identifier)" } ?? "host \(offers.first?.id ?? "")" }
}

/// What the widget gallery lists: the host's widgets, each by itself, then
/// Android's by the application they are of.
public enum LauncherWidgetCatalog {
    /// `android` in groups under the applications of `apps`; one whose
    /// application the launcher does not list is not offered.
    public static func groups(host: [LauncherWidgetOffer], android: [LauncherWidgetOffer], apps: [LauncherApp])
        -> [LauncherWidgetGroup] {
        var groups = host.map { LauncherWidgetGroup(app: nil, name: $0.name, offers: [$0]) }
        var byOwner: [Owner: [LauncherWidgetOffer]] = [:]
        for offer in android {
            guard let provider = offer.provider else { continue }
            byOwner[Owner(provider), default: []].append(offer)
        }
        for app in apps {
            // An application with several icons has its widgets under the first.
            guard let offers = byOwner.removeValue(forKey: Owner(app.key)) else { continue }
            groups.append(LauncherWidgetGroup(app: app, name: app.label, offers: offers))
        }
        return groups
    }

    private struct Owner: Hashable {
        let package: String
        let user: Int
        init(_ key: LauncherAppKey) {
            package = key.component.packageName
            user = key.user
        }
    }

    /// The groups a search finds: by their own name all of one's widgets,
    /// else the widgets whose names match.
    public static func search(_ groups: [LauncherWidgetGroup], for text: String) -> [LauncherWidgetGroup] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return groups }
        func matches(_ name: String) -> Bool {
            name.range(of: text, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
        }
        return groups.compactMap { group in
            if matches(group.name) { return group }
            var found = group
            found.offers = group.offers.filter { matches($0.name) }
            return found.offers.isEmpty ? nil : found
        }
    }
}
