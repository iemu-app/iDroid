// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Home as the native launcher shows it, and the edits the person makes,
/// each a whole new `layout.json` for the launcher to write.
public enum LauncherArrangement {
    /// The apps on Home in order: the layout's items that name an app, then
    /// the apps it neither places nor hides, in the launcher's order.
    public static func apps(_ apps: [LauncherApp], layout: LauncherLayout) -> [LauncherApp] {
        var byKey: [LauncherAppKey: LauncherApp] = [:]
        for app in apps where byKey[app.key] == nil { byKey[app.key] = app }
        var placed = Set<LauncherAppKey>()
        var shown: [LauncherApp] = []
        for key in layout.items {
            guard let app = byKey[key], placed.insert(key).inserted, !layout.hidden.contains(key) else { continue }
            shown.append(app)
        }
        let hidden = Set(layout.hidden)
        for app in apps where !placed.contains(app.key) && !hidden.contains(app.key) {
            placed.insert(app.key)
            shown.append(app)
        }
        return shown
    }

    /// The layout with `key` off Home.
    public static func removing(_ key: LauncherAppKey, shown: [LauncherApp], layout: LauncherLayout) -> LauncherLayout {
        var order = shown.map(\.key)
        order.removeAll { $0 == key }
        var hidden = layout.hidden
        if !hidden.contains(key) { hidden.append(key) }
        return LauncherLayout(items: placing(order, layout: layout, dropping: [key]), hidden: hidden)
    }

    /// The layout with `key` moved to where `target` is, the apps from
    /// there on moving one place along; to the end without a target.
    public static func moving(
        _ key: LauncherAppKey, to target: LauncherAppKey?, shown: [LauncherApp], layout: LauncherLayout
    ) -> LauncherLayout {
        var order = shown.map(\.key)
        guard let from = order.firstIndex(of: key), key != target else { return layout }
        let movingForward = target.flatMap { order.firstIndex(of: $0) }.map { $0 > from } ?? true
        order.remove(at: from)
        if let target, let at = order.firstIndex(of: target) {
            // Forward, the app takes the target's place and the target moves back.
            order.insert(key, at: movingForward ? at + 1 : at)
        } else {
            order.append(key)
        }
        return LauncherLayout(items: placing(order, layout: layout, dropping: []), hidden: layout.hidden)
    }

    /// The layout with every removed app back on Home, after the others.
    public static func restoringHidden(layout: LauncherLayout) -> LauncherLayout {
        LauncherLayout(items: layout.items, hidden: [])
    }

    /// Home's new order, then the layout's items that name no app shown now
    /// (an app being updated, another user's), which the file keeps.
    private static func placing(
        _ order: [LauncherAppKey], layout: LauncherLayout, dropping: Set<LauncherAppKey>
    ) -> [LauncherAppKey] {
        let shown = Set(order)
        var kept = Set<LauncherAppKey>()
        let absent = layout.items.filter { !shown.contains($0) && !dropping.contains($0) && kept.insert($0).inserted }
        return order + absent
    }
}

/// The light or dark status bar icons over the native Home: dark where the
/// background is light enough that black contrasts with it more than white
/// does (WCAG's relative luminance, whose crossing point is about 0.179).
public enum LauncherAppearance {
    /// The relative luminance of an sRGB colour, each channel 0...1.
    public static func luminance(red: Double, green: Double, blue: Double) -> Double {
        func linear(_ channel: Double) -> Double {
            let value = min(max(channel, 0), 1)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// Whether the icons over colours of these luminances, averaged, are dark.
    public static func darkIcons(luminances: [Double]) -> Bool {
        guard !luminances.isEmpty else { return false }
        let average = luminances.reduce(0, +) / Double(luminances.count)
        // Black's contrast (L + 0.05) / 0.05 against white's 1.05 / (L + 0.05).
        return (average + 0.05) * (average + 0.05) > 0.05 * 1.05
    }
}
