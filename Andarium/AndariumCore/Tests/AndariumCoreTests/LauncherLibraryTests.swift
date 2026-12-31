// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The App Library: the details apps.json carries, the categories (the
// manifest's, the model's, the intents'), the model's batches and cache with a
// stand-in model, and the library's suggestions, recently added apps and
// folders.
struct LauncherLibraryTests {
    private static func app(_ name: String, user: Int = 0, details: LauncherAppDetails? = nil) -> LauncherApp {
        let package = "com.example.\(name.lowercased())"
        return LauncherApp(key: LauncherAppKey(component: AndroidComponent(identifier: "\(package)/\(package).Main")!,
                                               user: user),
                           label: name, details: details)
    }

    /// A stand-in for the on-device model: its answers by package (none for
    /// a package it refuses), the packages it fails for now, what it was
    /// asked, and whether it is available.
    private actor Model: LauncherCategoryModel {
        var state: LauncherCategoryModelAvailability
        let answers: [String: LauncherCategory]
        /// Fails a batch of more than one query.
        let failsBatches: Bool
        let failing: Set<String>
        private(set) var asked: [[String]] = []

        init(_ answers: [String: LauncherCategory], state: LauncherCategoryModelAvailability = .available,
             failsBatches: Bool = false, failing: Set<String> = []) {
            self.answers = answers
            self.state = state
            self.failsBatches = failsBatches
            self.failing = failing
        }

        func availability() async -> LauncherCategoryModelAvailability { state }

        func categories(for queries: [LauncherCategoryQuery]) async throws -> [LauncherCategory?] {
            asked.append(queries.map(\.package))
            struct Failure: Error {}
            if failsBatches, queries.count > 1 { throw Failure() }
            if queries.contains(where: { failing.contains($0.package) }) { throw Failure() }
            return queries.map { answers[$0.package] }
        }
    }

    // MARK: Details

    @Test func anAppsDetailsAreReadStrictly() throws {
        let json = #"{"version":1,"generation":1,"apps":["#
            + #"{"component":"a.b/a.b.C","label":"A","user":0,"version":42,"category":"game","installed":1700000000000,"#
            + #""handles":["browser","maps"],"used":1700000500000,"usage":95},"#
            + #"{"component":"c.d/c.d.E","label":"C","user":0}]}"#
        let apps = try LauncherApps.decode(Data(json.utf8)).apps
        #expect(apps[0].details == LauncherAppDetails(category: "game", version: 42, installed: 1_700_000_000_000,
                                                      handles: ["browser", "maps"], used: 1_700_000_500_000, usage: 95))
        #expect(apps[1].details == nil)
        let bad = [#""version":-1"#, #""version":1.5"#, #""version":1,"category":7"#, #""version":1,"category":"Game""#,
                   #""version":1,"handles":"maps""#, #""version":1,"handles":[1]"#, #""version":1,"used":true"#,
                   #""version":1,"usage":-3"#,
                   #""version":1,"handles":[\#(Array(repeating: #""maps""#, count: 33).joined(separator: ","))]"#]
        for fields in bad {
            let file = #"{"version":1,"generation":1,"apps":[{"component":"a.b/a.b.C","label":"A","user":0,\#(fields)}]}"#
            #expect(throws: LauncherFileError.malformed, "\(fields)") { try LauncherApps.decode(Data(file.utf8)) }
        }
    }

    // MARK: Categories

    @Test func theManifestComesFirstThenTheIntentsThenTheModel() {
        let game = LauncherAppDetails(category: "game", handles: ["browser"])
        #expect(LauncherCategory.of(game, answer: .social) == .games)
        let maps = LauncherAppDetails(handles: ["documents", "maps", "share"])
        #expect(LauncherCategory.of(maps, answer: .shopping) == .travel)
        #expect(LauncherCategory.of(maps, answer: nil) == .travel)
        let settings = LauncherAppDetails(handles: ["settings"])
        #expect(LauncherCategory.of(settings, answer: .travel) == .utilities)
        let untagged = LauncherAppDetails(handles: ["share"])
        #expect(LauncherCategory.of(untagged, answer: .shopping) == .shopping)
        #expect(LauncherCategory.of(untagged, answer: .other) == .other)
        #expect(LauncherCategory.of(nil, answer: nil) == .other)
        #expect(LauncherCategory.of(LauncherAppDetails(category: "future", handles: ["x"]), answer: nil) == .other)
        let manifest: [String: LauncherCategory] = [
            "game": .games, "audio": .entertainment, "video": .entertainment, "image": .creativity, "social": .social,
            "news": .information, "maps": .travel, "productivity": .productivity, "accessibility": .utilities,
        ]
        for (name, category) in manifest { #expect(LauncherCategory.manifest(name) == category, "\(name)") }
        #expect(LauncherCategory.heuristic(["camera"]) == .creativity)
        #expect(LauncherCategory.heuristic(["phone"]) == .social)
        #expect(LauncherCategory.heuristic(["fitness"]) == .health)
        #expect(LauncherCategory.heuristic([]) == nil)
        // The tags decide in their own order, not the list's.
        #expect(LauncherCategory.heuristic(["documents", "browser"]) == .utilities)
        #expect(LauncherCategory.heuristic(["camera", "messaging"]) == .social)
        #expect(LauncherCategory.heuristic(["alarm", "share"]) == .utilities)
    }

    @Test func theModelIsAskedInBatchesOnlyAboutAppsWithoutAnAnswer() async {
        let apps = (0..<10).map { Self.app("App\($0)", details: LauncherAppDetails(version: 3)) }
            + [Self.app("Game", details: LauncherAppDetails(category: "game", version: 1)),
               Self.app("Browser", details: LauncherAppDetails(version: 1, handles: ["browser"])),
               Self.app("App0", user: 10, details: LauncherAppDetails(version: 3))]
        var answers: [String: LauncherCategory] = [:]
        for index in 0..<10 { answers["com.example.app\(index)"] = index.isMultiple(of: 2) ? .social : .utilities }
        let model = Model(answers)
        let categorizer = LauncherCategorizer(model: model)
        let cache = await categorizer.categorize(apps)
        // Two batches, one query a package, none for the apps whose manifest or intents say.
        #expect(await model.asked.map(\.count) == [8, 2])
        #expect(cache?.answers.count == 10)
        #expect(cache?[LauncherCategoryQuery(apps[1])] == .utilities)
        // Asked once a version.
        #expect(await categorizer.categorize(apps) == nil)
        #expect(await model.asked.count == 2)
        let updated = [Self.app("App1", details: LauncherAppDetails(version: 4))]
        let next = await categorizer.categorize(updated)
        #expect(await model.asked.last == ["com.example.app1"])
        #expect(next?.answers.keys.filter { $0.hasPrefix("com.example.app1@") } == ["com.example.app1@4"])
    }

    @Test func anUnavailableOrFailingModelLeavesTheRestToTheIntents() async {
        let apps = [Self.app("Mail", details: LauncherAppDetails(version: 1, handles: ["share"])),
                    Self.app("Odd", details: LauncherAppDetails(version: 1))]
        for state in [LauncherCategoryModelAvailability.deviceNotEligible, .intelligenceOff, .notReady, .absent] {
            let model = Model(["com.example.mail": .social], state: state)
            #expect(await LauncherCategorizer(model: model).categorize(apps) == nil)
            #expect(await model.asked.isEmpty)
        }
        #expect(await LauncherCategorizer(model: nil).categorize(apps) == nil)
        // A batch that fails is asked one by one; an app the model gives no category is `other`.
        let model = Model(["com.example.mail": .social], failsBatches: true)
        let cache = await LauncherCategorizer(model: model).categorize(apps)
        #expect(await model.asked == [["com.example.mail", "com.example.odd"], ["com.example.mail"], ["com.example.odd"]])
        #expect(cache?[LauncherCategoryQuery(apps[0])] == .social)
        #expect(cache?[LauncherCategoryQuery(apps[1])] == .other)
        let library = LauncherLibrary.make(apps, cache: cache ?? LauncherCategoryCache())
        #expect(library.folders.map(\.category) == [.social, .other])
        // A query the model fails alone stops the run unanswered, to be asked again by the next.
        let more = apps + [Self.app("Late", details: LauncherAppDetails(version: 1))]
        let failing = Model(["com.example.mail": .social, "com.example.late": .games], failsBatches: true,
                            failing: ["com.example.odd"])
        let categorizer = LauncherCategorizer(model: failing)
        let partial = await categorizer.categorize(more)
        #expect(partial?.answers == ["com.example.mail@1": .social])
        #expect(await failing.asked == [["com.example.mail", "com.example.odd", "com.example.late"],
                                        ["com.example.mail"], ["com.example.odd"]])
        #expect(LauncherCategorizer.pending(more, cache: partial ?? LauncherCategoryCache()).map(\.package)
            == ["com.example.odd", "com.example.late"])
    }

    @Test func theCacheSurvivesItsFile() {
        var cache = LauncherCategoryCache()
        cache.record(.travel, for: LauncherCategoryQuery(package: "a.b", label: "A", version: 2))
        cache.record(.games, for: LauncherCategoryQuery(package: "c.d", label: "C", version: 9))
        cache.record(.social, for: LauncherCategoryQuery(package: "a.b", label: "A", version: 3))
        #expect(cache.answers == ["a.b@3": .social, "c.d@9": .games])
        #expect(LauncherCategoryCache.decode(cache.encoded()) == cache)
        #expect(LauncherCategoryCache.decode(Data("{".utf8)) == LauncherCategoryCache())
        #expect(LauncherCategoryCache.decode(Data(#"{"version":2,"answers":{"a@1":"games"}}"#.utf8))
            == LauncherCategoryCache())
        #expect(LauncherCategoryCache.decode(Data(#"{"version":3,"answers":{"a@1":"games","b@1":"nope"}}"#.utf8))
            == LauncherCategoryCache(answers: ["a@1": .games]))
    }

    // MARK: The library

    @Test func suggestionsAreTheAppsUsedMostAndLatest() {
        let apps = [
            Self.app("Old", details: LauncherAppDetails(version: 1, used: 1_000, usage: 500)),
            Self.app("Busy", details: LauncherAppDetails(version: 1, used: 9_000, usage: 400)),
            Self.app("Quick", details: LauncherAppDetails(version: 1, used: 10_000, usage: 5)),
            Self.app("Never", details: LauncherAppDetails(version: 1)),
            Self.app("Some", details: LauncherAppDetails(version: 1, used: 5_000, usage: 50)),
            Self.app("Task"),
        ]
        let task = LauncherTask(id: 1, component: apps[5].component, label: "", user: 0)
        let library = LauncherLibrary.make(apps, cache: LauncherCategoryCache(), tasks: [task])
        // Busy is second in both; Quick and Old tie, the latest used first.
        #expect(library.suggestions.map(\.label) == ["Busy", "Quick", "Old", "Some"])
        let few = LauncherLibrary.make(Array(apps.prefix(2)) + [apps[5]], cache: LauncherCategoryCache(), tasks: [task])
        #expect(few.suggestions.map(\.label) == ["Busy", "Old", "Task"])
    }

    @Test func theSearchSuggestsMoreAndNeverLessThanARow() {
        let used = (1...10).map {
            Self.app("App\($0)", details: LauncherAppDetails(version: 1, used: 1_000 * $0, usage: $0))
        }
        let library = LauncherLibrary.make(used, cache: LauncherCategoryCache())
        #expect(library.suggestions.map(\.label) == ["App10", "App9", "App8", "App7"])
        #expect(library.searchSuggestions.map(\.label)
            == ["App10", "App9", "App8", "App7", "App6", "App5", "App4", "App3"])
        // A row of the first by name, none twice, where few were used; all there are where that is less.
        let fresh = [Self.app("D"), Self.app("C"), Self.app("E"), Self.app("B"), used[0]]
        let first = LauncherLibrary.make(fresh, cache: LauncherCategoryCache())
        #expect(first.suggestions.map(\.label) == ["App1"])
        #expect(first.searchSuggestions.map(\.label) == ["App1", "B", "C", "D"])
        let two = LauncherLibrary.make(Array(fresh.prefix(2)), cache: LauncherCategoryCache())
        #expect(two.searchSuggestions.map(\.label) == ["C", "D"])
    }

    @Test func recentlyAddedLeavesOutTheImagesOwnApps() {
        let day = 24 * 3600 * 1000
        let start = 1_700_000_000_000
        let now = Date(timeIntervalSince1970: Double(start + 40 * day) / 1000)
        let apps = [
            Self.app("System", details: LauncherAppDetails(version: 1, installed: start)),
            Self.app("Settings", details: LauncherAppDetails(version: 1, installed: start + 60_000)),
            Self.app("Month", details: LauncherAppDetails(version: 1, installed: start + 5 * day)),
            Self.app("Week", details: LauncherAppDetails(version: 1, installed: start + 33 * day)),
            Self.app("Today", details: LauncherAppDetails(version: 1, installed: start + 40 * day - 1000)),
            Self.app("Unknown"),
        ]
        let library = LauncherLibrary.make(apps, cache: LauncherCategoryCache(), now: now)
        #expect(library.recentlyAdded.map(\.label) == ["Today", "Week"])
    }

    @Test func foldersHoldEveryAppTheMostUsedFirst() {
        let apps = [
            Self.app("Zeta", details: LauncherAppDetails(category: "game", version: 1, usage: 1)),
            Self.app("Alpha", details: LauncherAppDetails(category: "game", version: 1)),
            Self.app("Chess", details: LauncherAppDetails(category: "game", version: 1, usage: 30)),
            Self.app("Map", details: LauncherAppDetails(version: 1, handles: ["maps"], usage: 90)),
            Self.app("Thing", details: LauncherAppDetails(version: 1)),
            Self.app("Chat", details: LauncherAppDetails(version: 1)),
            Self.app("Chat", user: 10, details: LauncherAppDetails(version: 1)),
        ]
        var cache = LauncherCategoryCache()
        cache.record(.social, for: LauncherCategoryQuery(apps[5]))
        let library = LauncherLibrary.make(apps, cache: cache, locale: Locale(identifier: "en_US"))
        #expect(library.folders.map(\.category) == [.travel, .games, .social, .other])
        #expect(library.folders[1].apps.map(\.label) == ["Chess", "Zeta", "Alpha"])
        #expect(library.folders[2].apps.map(\.key.user) == [0, 10])
        #expect(library.folders.flatMap(\.apps).count == apps.count)
    }
}
