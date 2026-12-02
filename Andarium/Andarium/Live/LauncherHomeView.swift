// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// What the native Home shows and does, which `NativeLauncher` keeps.
@Observable
final class LauncherHomeModel {
    var apps: [LauncherApp] = []
    /// Icons by component.
    var icons: [String: UIImage] = [:]
    var hiddenCount = 0
    /// The parts of the region Android's bars cover.
    var insets = UIEdgeInsets.zero
    /// Whether the guest opens an app's details.
    var offersInfo = false
    @ObservationIgnored var open: (LauncherApp) -> Void = { _ in }
    @ObservationIgnored var info: (LauncherApp) -> Void = { _ in }
    @ObservationIgnored var remove: (LauncherApp) -> Void = { _ in }
    @ObservationIgnored var move: (LauncherAppKey, LauncherAppKey?) -> Void = { _, _ in }
    @ObservationIgnored var restore: () -> Void = {}
}

/// Home's background, behind Android's transparent HomeActivity, following
/// the device's appearance as Android's night mode does.
enum LauncherBackground {
    private static let light: [(Double, Double, Double)] = [(0.80, 0.87, 0.94), (0.60, 0.72, 0.85)]
    private static let dark: [(Double, Double, Double)] = [(0.10, 0.14, 0.21), (0.03, 0.05, 0.09)]

    static func colors(dark: Bool) -> [Color] {
        (dark ? Self.dark : light).map { Color(red: $0.0, green: $0.1, blue: $0.2) }
    }

    /// Whether the status bar's icons over it are dark.
    static func darkIcons(for traits: UITraitCollection) -> Bool {
        let stops = traits.userInterfaceStyle == .dark ? dark : light
        return LauncherAppearance.darkIcons(luminances: stops.map {
            LauncherAppearance.luminance(red: $0.0, green: $0.1, blue: $0.2)
        })
    }

    static func view(dark: Bool) -> some View {
        LinearGradient(colors: colors(dark: dark), startPoint: .top, endPoint: .bottom)
    }
}

/// The view in Home's display-layer region: the SwiftUI Home, laid out over
/// the whole region and told when the region moves or the appearance
/// changes.
final class LauncherHomeContainer: UIView {
    private let hosting: UIHostingController<LauncherHomeView>
    private let laidOut: () -> Void
    /// The cards' backdrop over Home while they are open, so the part of the
    /// screen they leave to Android's navigation bar matches them.
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))

    var dimmed = false {
        didSet { backdrop.isHidden = !dimmed }
    }

    init(model: LauncherHomeModel, laidOut: @escaping () -> Void) {
        hosting = UIHostingController(rootView: LauncherHomeView(model: model))
        self.laidOut = laidOut
        super.init(frame: .zero)
        backgroundColor = .clear
        // The region is a part of the guest's screen: the insets are Android's bars, not the device's.
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        hosting.view.frame = bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(hosting.view)
        backdrop.frame = bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.isHidden = true
        addSubview(backdrop)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Self, _: UITraitCollection) in
            view.laidOut()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        laidOut()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { laidOut() }
    }
}

/// The native Home: a grid of Android's launcher activities, each opening its
/// app on a tap, with its app's details and its removal on a long press,
/// and moved by dragging it onto another.
struct LauncherHomeView: View {
    let model: LauncherHomeModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            let columns = max(4, min(10, Int(geometry.size.width / 96)))
            ScrollView {
                if model.apps.isEmpty, model.hiddenCount > 0 {
                    Button(String(localized: "Restore Removed Apps")) { model.restore() }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height * 0.6)
                } else {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns),
                              spacing: 22) {
                        ForEach(model.apps) { app in
                            LauncherIconView(app: app, image: model.icons[app.component.identifier], model: model)
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
            .contentMargins(.top, model.insets.top, for: .scrollContent)
            .contentMargins(.bottom, model.insets.bottom, for: .scrollContent)
            .scrollIndicators(.hidden)
            .background { LauncherBackground.view(dark: colorScheme == .dark) }
        }
        .ignoresSafeArea()
    }
}

/// One app on Home: its icon, its name and its count.
private struct LauncherIconView: View {
    let app: LauncherApp
    let image: UIImage?
    let model: LauncherHomeModel
    private static let size: CGFloat = 60

    var body: some View {
        Button { model.open(app) } label: {
            VStack(spacing: 6) {
                icon
                    .overlay(alignment: .topTrailing) { badge }
                Text(app.label)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(app.label)
        .accessibilityValue(app.badge > 0 ? String(localized: "\(app.badge) notifications") : "")
        .contextMenu {
            if model.offersInfo {
                Button(String(localized: "App Info"), systemImage: "info.circle") { model.info(app) }
            }
            Button(String(localized: "Remove from Home Screen"), systemImage: "minus.circle", role: .destructive) {
                model.remove(app)
            }
            if model.hiddenCount > 0 {
                Divider()
                Button(String(localized: "Restore Removed Apps"), systemImage: "arrow.uturn.backward") {
                    model.restore()
                }
            }
        }
        .draggable(Self.token(app.key)) { icon }
        .dropDestination(for: String.self) { tokens, _ in
            guard let token = tokens.first, let key = Self.key(token), key != app.key else { return false }
            model.move(key, app.key)
            return true
        }
    }

    private var icon: some View {
        let shape = RoundedRectangle(cornerRadius: Self.size * 0.2237, style: .continuous)
        return Group {
            if let image {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFill()
            } else {
                AndroidAppPlaceholder(id: app.component.identifier, label: app.label)
            }
        }
        .frame(width: Self.size, height: Self.size)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
        .accessibilityHidden(true)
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

    /// What a drag of an app carries: its user and component.
    private static func token(_ key: LauncherAppKey) -> String { "\(key.user) \(key.component.identifier)" }

    private static func key(_ token: String) -> LauncherAppKey? {
        let parts = token.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let user = Int(parts[0]), user >= 0,
              let component = AndroidComponent(identifier: String(parts[1]))
        else { return nil }
        return LauncherAppKey(component: component, user: user)
    }
}
