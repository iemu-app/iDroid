// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import FoundationModels

/// The App Library's categories from Apple's on-device model (Foundation
/// Models' `SystemLanguageModel`, Apple Intelligence): guided generation of
/// what an app is for and then its category, from its name, package and
/// manifest category, an app at a time. Nothing leaves the device.
nonisolated struct LauncherSystemCategoryModel: LauncherCategoryModel {
    func availability() async -> LauncherCategoryModelAvailability {
        switch SystemLanguageModel.default.availability {
        case .available: .available
        case .unavailable(.deviceNotEligible): .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled): .intelligenceOff
        case .unavailable(.modelNotReady): .notReady
        case .unavailable: .absent
        }
    }

    /// Each app is asked on its own, in a session of its own: a list's
    /// answers drift from its order.
    func categories(for queries: [LauncherCategoryQuery]) async throws -> [LauncherCategory?] {
        let options = GenerationOptions(samplingMode: .greedy)
        var answers: [LauncherCategory?] = []
        for query in queries {
            let session = LanguageModelSession(model: .default, instructions: Self.instructions)
            do {
                let answer = try await session.respond(to: Self.describe(query),
                                                       generating: LauncherModelAnswer.self, options: options)
                answers.append(answer.content.category.category)
            } catch where Self.answerless(error) {
                // What the app is makes no answer: it is not asked again for this version.
                answers.append(nil)
            }
        }
        return answers
    }

    /// Whether the model fails for what it was asked, not for now: it
    /// refuses it, cannot read its language, or cannot fit or shape the
    /// answer.
    private static func answerless(_ error: Error) -> Bool {
        if #available(iOS 27.0, *), let error = error as? LanguageModelError {
            switch error {
            case .guardrailViolation, .refusal, .unsupportedLanguageOrLocale, .contextSizeExceeded: return true
            default: return false
            }
        }
        guard let error = error as? LanguageModelSession.GenerationError else { return false }
        switch error {
        case .guardrailViolation, .refusal, .unsupportedLanguageOrLocale, .decodingFailure, .exceededContextWindowSize:
            return true
        default:
            return false
        }
    }

    private static let instructions = """
        You sort an Android app into a folder of a phone's app library. Pick the one category that fits \
        it best from what it is called, its package name and its own declared category:
        social: messaging, calls, contacts, social networks, dating.
        entertainment: video, streaming, music, podcasts, comics.
        games: games of any kind.
        creativity: camera, photos, editing, drawing, design.
        productivity: office documents, notes, mail, calendars, tasks, banking, finance.
        information: news, reading, books, weather, reference.
        utilities: browsers, settings, files, system tools, security, keyboards, calculators.
        travel: maps, navigation, transport, rides, hotels, flights.
        shopping: stores, food delivery, deals.
        health: fitness, health, sleep, meditation.
        education: learning, languages, courses, school.
        other: none of these.
        """

    /// One line about an app.
    private static func describe(_ query: LauncherCategoryQuery) -> String {
        var parts = ["\"\(query.label)\"", "package \(query.package)"]
        if let manifest = query.manifest { parts.append("declared category \(manifest)") }
        if !query.handles.isEmpty { parts.append("handles \(query.handles.joined(separator: ", "))") }
        return parts.joined(separator: "; ")
    }
}

/// The categories as the model chooses them.
@Generable
nonisolated enum LauncherModelCategory: String {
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

    var category: LauncherCategory {
        LauncherCategory(rawValue: rawValue) ?? .other
    }
}

/// An app's answer: what it is for, then its category, which the model
/// picks better once it has said what the app does.
@Generable
nonisolated struct LauncherModelAnswer {
    @Guide(description: "What the app is for, in a few words")
    var purpose: String
    var category: LauncherModelCategory
}

/// The model's answers, kept in the application's caches (the device's
/// own storage, never the guest's) and shared by every run.
nonisolated enum LauncherCategoryStore {
    static let categorizer = LauncherCategorizer(model: LauncherSystemCategoryModel(), cache: load())

    private static var url: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("launcher-categories.json")
    }

    static func load() -> LauncherCategoryCache {
        guard let url, let data = try? Data(contentsOf: url) else { return LauncherCategoryCache() }
        return LauncherCategoryCache.decode(data)
    }

    static func save(_ cache: LauncherCategoryCache) {
        guard let url else { return }
        try? cache.encoded().write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
