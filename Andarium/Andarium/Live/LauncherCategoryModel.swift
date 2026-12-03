// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import FoundationModels

/// The App Library's categories from Apple's on-device model (Foundation
/// Models' `SystemLanguageModel`, Apple Intelligence): guided generation into
/// the categories, from an app's name, package, manifest category and what
/// its activities handle. Nothing leaves the device.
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

    func categories(for queries: [LauncherCategoryQuery]) async throws -> [LauncherCategory?] {
        let session = LanguageModelSession(model: SystemLanguageModel(useCase: .contentTagging),
                                           instructions: Self.instructions)
        let options = GenerationOptions(samplingMode: .greedy)
        if queries.count == 1 {
            do {
                let answer = try await session.respond(to: Self.describe(queries[0]),
                                                       generating: LauncherModelCategory.self, options: options)
                return [answer.content.category]
            } catch where Self.answerless(error) {
                // What the app is makes no answer: it is not asked again for this version.
                return [nil]
            }
        }
        let list = queries.enumerated().map { "\($0.offset + 1). \(Self.describe($0.element))" }.joined(separator: "\n")
        let prompt = "Give the category of each of these \(queries.count) apps, in this order:\n\(list)"
        let answer = try await session.respond(to: prompt, generating: LauncherModelAnswer.self, options: options)
        return answer.content.categories.map(\.category)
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
        You sort Android apps into the folders of a phone's app library. Pick the one category that fits \
        each app best from what it is called, its package name, its own declared category and what it \
        handles. Use other only when no category fits.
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

/// A batch's answer: a category for each app, in order.
@Generable
nonisolated struct LauncherModelAnswer {
    @Guide(description: "One category for each app, in the order the apps are listed")
    var categories: [LauncherModelCategory]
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
