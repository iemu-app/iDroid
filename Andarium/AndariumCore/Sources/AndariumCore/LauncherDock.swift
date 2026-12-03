// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What Home's dock shows: the pinned apps and folders of the layout's dock;
/// on a tablet, after a divider, the apps of the most recent tasks and the
/// App Library's button.
public struct LauncherDockContent: Equatable, Sendable {
    public var pinned: [LauncherShownItem]
    public var recents: [LauncherApp]
    public var library: Bool

    public init(pinned: [LauncherShownItem] = [], recents: [LauncherApp] = [], library: Bool = false) {
        self.pinned = pinned
        self.recents = recents
        self.library = library
    }
}

public enum LauncherDock {
    /// How many recent apps a tablet's dock shows.
    public static let recentCount = 3

    /// The dock of `layout` (version 3; an older one pins nothing), with
    /// the apps the launcher lists: a pinned app that is listed and not
    /// hidden, a pinned folder with its apps that are (none: it does not
    /// show); on a tablet, the recent apps and the App Library's button.
    public static func content(_ layout: LauncherLayout, apps: [LauncherApp], tasks: [LauncherTask], tablet: Bool)
        -> LauncherDockContent {
        var byKey: [LauncherAppKey: LauncherApp] = [:]
        for app in apps where byKey[app.key] == nil { byKey[app.key] = app }
        let hidden = Set(layout.hidden)
        var seen = Set<LauncherAppKey>()
        func show(_ key: LauncherAppKey) -> LauncherApp? {
            guard !hidden.contains(key), let app = byKey[key], seen.insert(key).inserted else { return nil }
            return app
        }
        let pinned = (layout.version >= 3 ? layout.dock : []).compactMap { item -> LauncherShownItem? in
            switch item {
            case let .app(key):
                return show(key).map(LauncherShownItem.app)
            case let .folder(folder):
                let shown = folder.apps.compactMap(show)
                return shown.isEmpty ? nil : .folder(folder, apps: shown)
            case .widget:
                return nil
            }
        }
        guard tablet else { return LauncherDockContent(pinned: pinned) }
        let excluded = Set(pinned.flatMap { item -> [LauncherAppKey] in
            switch item {
            case let .app(app): [app.key]
            case let .folder(_, apps): apps.map(\.key)
            case .widget: []
            }
        })
        return LauncherDockContent(pinned: pinned, recents: recents(tasks, apps: apps, excluding: excluded),
                                   library: true)
    }

    /// The apps of the most recent tasks, newest first: each task's app (the
    /// launcher activity it started from, or else its user's first app of
    /// the same package), once, none of `excluding`, at most `count`.
    public static func recents(_ tasks: [LauncherTask], apps: [LauncherApp], excluding: Set<LauncherAppKey>,
                               count: Int = recentCount) -> [LauncherApp] {
        var byKey: [LauncherAppKey: LauncherApp] = [:]
        var byPackage: [String: LauncherApp] = [:]
        for app in apps {
            if byKey[app.key] == nil { byKey[app.key] = app }
            let package = "\(app.key.user) \(app.component.packageName)"
            if byPackage[package] == nil { byPackage[package] = app }
        }
        var seen = excluding
        var result: [LauncherApp] = []
        for task in tasks where result.count < count {
            guard let component = task.component else { continue }
            let key = LauncherAppKey(component: component, user: task.user)
            guard let app = byKey[key] ?? byPackage["\(task.user) \(component.packageName)"],
                  seen.insert(app.key).inserted
            else { continue }
            result.append(app)
        }
        return result
    }
}
