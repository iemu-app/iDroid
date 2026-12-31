// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A folder of the App Library, as iOS sorts apps.
public enum LauncherCategory: String, CaseIterable, Sendable {
    case social
    case entertainment
    case games
    case creativity
    case productivity
    case information
    case utilities
    case travel
    case shopping
    case health
    case education
    case other

    /// The category of an app's `ApplicationInfo.category`, by name.
    public static func manifest(_ name: String?) -> LauncherCategory? {
        switch name {
        case "game": .games
        case "audio", "video": .entertainment
        case "image": .creativity
        case "social": .social
        case "news": .information
        case "maps": .travel
        case "productivity": .productivity
        case "accessibility": .utilities
        default: nil
        }
    }

    /// The tags of what an app handles that name a category, the one that
    /// decides first.
    public static let tags: [(tag: String, category: LauncherCategory)] = [
        ("browser", .utilities), ("maps", .travel), ("phone", .social), ("messaging", .social),
        ("mail", .productivity), ("camera", .creativity), ("gallery", .creativity), ("music", .entertainment),
        ("video", .entertainment), ("calendar", .productivity), ("contacts", .social), ("calculator", .utilities),
        ("files", .utilities), ("store", .utilities), ("weather", .information), ("fitness", .health),
        ("documents", .productivity), ("settings", .utilities), ("alarm", .utilities),
    ]

    /// The category of what an app handles: the first of `tags` it has.
    public static func heuristic(_ handles: [String]) -> LauncherCategory? {
        let handled = Set(handles)
        return tags.first { handled.contains($0.tag) }?.category
    }

    /// An app's category: its manifest's; else from what it handles; else
    /// the model's answer; else `other`.
    public static func of(_ details: LauncherAppDetails?, answer: LauncherCategory?) -> LauncherCategory {
        if let category = manifest(details?.category) { return category }
        if let category = heuristic(details?.handles ?? []) { return category }
        return answer ?? .other
    }
}

/// What the model is asked about an app: its name, its package, its
/// manifest's category and what it handles.
public struct LauncherCategoryQuery: Hashable, Sendable {
    public var package: String
    public var label: String
    public var manifest: String?
    public var handles: [String]
    public var version: Int

    public init(package: String, label: String, manifest: String? = nil, handles: [String] = [], version: Int = 0) {
        self.package = package
        self.label = label
        self.manifest = manifest
        self.handles = handles
        self.version = version
    }

    /// The query of an app: one a package.
    public init(_ app: LauncherApp) {
        self.init(package: app.component.packageName, label: app.label, manifest: app.details?.category,
                  handles: app.details?.handles ?? [], version: app.details?.version ?? 0)
    }

    /// Its answer's key in the cache: the package and its version code.
    public var key: String { "\(package)@\(version)" }
}

/// Whether the model answers now, and why not.
public enum LauncherCategoryModelAvailability: Equatable, Sendable {
    case available
    case deviceNotEligible
    case intelligenceOff
    case notReady
    /// No model on this system (the iOS Simulator without one).
    case absent
}

/// The on-device model that sorts apps into categories.
public protocol LauncherCategoryModel: Sendable {
    func availability() async -> LauncherCategoryModelAvailability
    /// The category of each query, in its order; nil where the model gives
    /// none for what the query is (it refuses it, say). An error is one to
    /// try again later.
    func categories(for queries: [LauncherCategoryQuery]) async throws -> [LauncherCategory?]
}

/// The model's answers, by package and version code (`LauncherCategoryQuery.key`),
/// as the host keeps them.
public struct LauncherCategoryCache: Equatable, Sendable {
    public static let version = 3
    public static let maximumEntries = 4000
    public static let maximumBytes = 1 << 20

    public private(set) var answers: [String: LauncherCategory]

    public init(answers: [String: LauncherCategory] = [:]) {
        self.answers = answers
    }

    public subscript(query: LauncherCategoryQuery) -> LauncherCategory? {
        answers[query.key]
    }

    /// Records an answer; an older version's answer for the package goes.
    public mutating func record(_ category: LauncherCategory, for query: LauncherCategoryQuery) {
        let prefix = "\(query.package)@"
        answers = answers.filter { !$0.key.hasPrefix(prefix) }
        guard answers.count < Self.maximumEntries else { return }
        answers[query.key] = category
    }

    /// A cache file; anything out of shape is an empty cache.
    public static func decode(_ data: Data) -> LauncherCategoryCache {
        guard data.count <= maximumBytes,
              let fields = try? LauncherJSON.object(data), LauncherJSON.int(fields["version"]) == version,
              let entries = fields["answers"] as? [String: Any], entries.count <= maximumEntries
        else { return LauncherCategoryCache() }
        var answers: [String: LauncherCategory] = [:]
        for (key, value) in entries {
            guard let name = value as? String, let category = LauncherCategory(rawValue: name) else { continue }
            answers[key] = category
        }
        return LauncherCategoryCache(answers: answers)
    }

    public func encoded() -> Data {
        let fields: [String: Any] = ["version": Self.version, "answers": answers.mapValues(\.rawValue)]
        return (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
    }
}

/// Asks the model, off the main thread and a batch at a time, about the
/// apps whose manifest names no category, which handle nothing that names
/// one, and which it has not answered for at their version.
public actor LauncherCategorizer {
    public static let batchSize = 8

    private let model: (any LauncherCategoryModel)?
    private var cache: LauncherCategoryCache
    private var running = false

    public init(model: (any LauncherCategoryModel)?, cache: LauncherCategoryCache = LauncherCategoryCache()) {
        self.model = model
        self.cache = cache
    }

    public var answers: LauncherCategoryCache { cache }

    /// The queries the model is asked: one a package, none with a manifest
    /// category, a category from what it handles, or an answer.
    public static func pending(_ apps: [LauncherApp], cache: LauncherCategoryCache) -> [LauncherCategoryQuery] {
        var seen = Set<String>()
        return apps.map(LauncherCategoryQuery.init).filter {
            LauncherCategory.manifest($0.manifest) == nil && LauncherCategory.heuristic($0.handles) == nil
                && cache[$0] == nil && seen.insert($0.package).inserted
        }
    }

    /// Asks about `apps`' pending queries while the model is available: a
    /// batch it fails one by one, and a query it fails alone stops the run
    /// until the next. A query it gives no category is `other`. The cache
    /// when an answer was added; nil when none was, the model is not
    /// available, or a run is going already.
    public func categorize(_ apps: [LauncherApp]) async -> LauncherCategoryCache? {
        guard let model, !running else { return nil }
        let pending = Self.pending(apps, cache: cache)
        guard !pending.isEmpty else { return nil }
        running = true
        defer { running = false }
        guard await model.availability() == .available else { return nil }
        var added = false
        var index = 0
        while index < pending.count {
            let batch = Array(pending[index..<min(index + Self.batchSize, pending.count)])
            index += batch.count
            var answers = (try? await model.categories(for: batch)) ?? []
            if answers.count != batch.count {
                answers = []
                for query in batch {
                    guard await model.availability() == .available,
                          let answer = try? await model.categories(for: [query]), answer.count == 1
                    else { break }
                    answers.append(answer[0])
                }
            }
            for (query, answer) in zip(batch, answers) {
                cache.record(answer ?? .other, for: query)
                added = true
            }
            if answers.count != batch.count { break }
        }
        return added ? cache : nil
    }
}

/// A folder of the App Library: its category and apps, the most used first.
public struct LauncherLibraryFolder: Equatable, Sendable, Identifiable {
    public var category: LauncherCategory
    public var apps: [LauncherApp]

    public var id: LauncherCategory { category }
}

/// The App Library: every app the launcher lists, in folders of its
/// category, below the suggestions (the most used lately) and the apps added
/// lately.
public struct LauncherLibrary: Equatable, Sendable {
    public static let suggestionCount = 4
    /// The suggestions of the search over Home, two rows of a phone's.
    public static let searchSuggestionCount = 8
    public static let recentlyAddedCount = 12
    /// How long an app is recently added.
    public static let recentWindow: TimeInterval = 30 * 24 * 3600
    /// The apps installed this soon after the first are the image's own.
    public static let imageWindow: TimeInterval = 3600

    public var suggestions: [LauncherApp]
    /// The same, more of them, for the search over Home; the first apps by
    /// name make up a row where few were used.
    public var searchSuggestions: [LauncherApp]
    public var recentlyAdded: [LauncherApp]
    public var folders: [LauncherLibraryFolder]

    public init(suggestions: [LauncherApp] = [], searchSuggestions: [LauncherApp] = [],
                recentlyAdded: [LauncherApp] = [], folders: [LauncherLibraryFolder] = []) {
        self.suggestions = suggestions
        self.searchSuggestions = searchSuggestions
        self.recentlyAdded = recentlyAdded
        self.folders = folders
    }

    /// The App Library of `apps`, each in its category (`LauncherCategory.of`
    /// with the model's answer from `cache`). The suggestions are the apps
    /// used lately, ranked by how recently plus how much, and after them the
    /// apps of the most recent tasks; the apps added lately were installed
    /// in the last `recentWindow` and not with the image (within
    /// `imageWindow` of the first install), newest first. A folder's apps are
    /// the most used first, then by name; the folders, the most used first,
    /// then in the categories' order, `other` last.
    public static func make(_ apps: [LauncherApp], cache: LauncherCategoryCache, tasks: [LauncherTask] = [],
                            now: Date = Date(), locale: Locale = .current) -> LauncherLibrary {
        var seen = Set<LauncherAppKey>()
        let apps = apps.filter { seen.insert($0.key).inserted }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive, .numeric]
        func byName(_ a: LauncherApp, _ b: LauncherApp) -> Bool {
            let order = a.label.compare(b.label, options: options, locale: locale)
            if order != .orderedSame { return order == .orderedAscending }
            if a.component.identifier != b.component.identifier { return a.component.identifier < b.component.identifier }
            return a.key.user < b.key.user
        }
        func usage(_ app: LauncherApp) -> Int { app.details?.usage ?? 0 }
        func used(_ app: LauncherApp) -> Int { app.details?.used ?? 0 }

        // Suggestions: a rank by recency plus a rank by use, the smaller first.
        let active = apps.filter { used($0) > 0 || usage($0) > 0 }
        let recency = Dictionary(uniqueKeysWithValues: active.sorted { used($0) > used($1) }.enumerated()
            .map { ($1.key, $0) })
        let amount = Dictionary(uniqueKeysWithValues: active.sorted { usage($0) > usage($1) }.enumerated()
            .map { ($1.key, $0) })
        let ranked = active.sorted { a, b in
            let left = (recency[a.key] ?? 0) + (amount[a.key] ?? 0)
            let right = (recency[b.key] ?? 0) + (amount[b.key] ?? 0)
            if left != right { return left < right }
            if used(a) != used(b) { return used(a) > used(b) }
            return byName(a, b)
        }
        func suggested(_ count: Int) -> [LauncherApp] {
            let first = Array(ranked.prefix(count))
            return first + LauncherDock.recents(tasks, apps: apps, excluding: Set(first.map(\.key)),
                                                count: count - first.count)
        }
        let suggestions = suggested(suggestionCount)
        // The search has a row at least on a system whose apps nobody used yet.
        var searchSuggestions = suggested(searchSuggestionCount)
        let present = Set(searchSuggestions.map(\.key))
        searchSuggestions += apps.filter { !present.contains($0.key) }.sorted(by: byName)
            .prefix(max(0, suggestionCount - searchSuggestions.count))

        // Recently added.
        let installs = apps.compactMap { app -> Int? in
            guard let installed = app.details?.installed, installed > 0 else { return nil }
            return installed
        }
        let first = installs.min() ?? 0
        let nowMs = Int(now.timeIntervalSince1970 * 1000)
        let recentlyAdded = apps.filter { app in
            guard let installed = app.details?.installed, installed > 0 else { return false }
            return installed > first + Int(imageWindow * 1000) && nowMs - installed < Int(recentWindow * 1000)
        }.sorted { a, b in
            let left = a.details?.installed ?? 0, right = b.details?.installed ?? 0
            return left != right ? left > right : byName(a, b)
        }.prefix(recentlyAddedCount).map { $0 }

        // Folders.
        var grouped: [LauncherCategory: [LauncherApp]] = [:]
        for app in apps {
            let category = LauncherCategory.of(app.details, answer: cache[LauncherCategoryQuery(app)])
            grouped[category, default: []].append(app)
        }
        let order = Dictionary(uniqueKeysWithValues: LauncherCategory.allCases.enumerated().map { ($1, $0) })
        let folders = grouped.map { category, apps in
            LauncherLibraryFolder(category: category, apps: apps.sorted { a, b in
                if usage(a) != usage(b) { return usage(a) > usage(b) }
                return byName(a, b)
            })
        }.sorted { a, b in
            if (a.category == .other) != (b.category == .other) { return b.category == .other }
            let left = a.apps.reduce(0) { $0 + usage($1) }, right = b.apps.reduce(0) { $0 + usage($1) }
            if left != right { return left > right }
            return order[a.category, default: 0] < order[b.category, default: 0]
        }
        return LauncherLibrary(suggestions: suggestions, searchSuggestions: searchSuggestions,
                               recentlyAdded: recentlyAdded, folders: folders)
    }
}
