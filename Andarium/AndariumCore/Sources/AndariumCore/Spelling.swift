// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Android's spell checker answered by the device's (`spell`): the guest sends
/// texts in a locale, and the device answers, for each text, the words it does
/// not know with its guesses. Offsets and lengths count UTF-16 code units, as
/// both Java's strings and the device's do.
public struct SpellRequest: Equatable, Sendable {
    /// A BCP 47 tag, `en-US`.
    public var locale: String
    public var texts: [String]
    /// At most this many guesses per word.
    public var limit: Int

    public init(locale: String, texts: [String], limit: Int) {
        self.locale = locale
        self.texts = texts
        self.limit = limit
    }

    /// The guest's host services offer the spell checker.
    public static let capability = "spell"
}

/// A word the device does not know.
public struct SpellTypo: Equatable, Sendable {
    public var start: Int
    public var length: Int
    public var guesses: [String]

    public init(start: Int, length: Int, guesses: [String]) {
        self.start = start
        self.length = length
        self.guesses = guesses
    }
}

/// The device's spell-checking language for an Android locale: the same
/// language and region, else the language alone, else the language with any
/// region; nil when the device checks no text in that language.
public enum SpellLanguage {
    /// `available` holds the device's language identifiers, `en_US` or `fr`.
    public static func match(_ tag: String, in available: [String]) -> String? {
        let parts = tag.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        guard let language = parts.first?.lowercased(), !language.isEmpty else { return nil }
        let region = parts.dropFirst().first { $0.count == 2 && $0.allSatisfy(\.isLetter) }?.uppercased()
        func parse(_ identifier: String) -> (language: String, region: String?) {
            let pieces = identifier.replacingOccurrences(of: "-", with: "_").split(separator: "_").map(String.init)
            return (pieces.first?.lowercased() ?? "", pieces.dropFirst().first?.uppercased())
        }
        let candidates = available.map { ($0, parse($0)) }.filter { $0.1.language == language }
        if let region, let exact = candidates.first(where: { $0.1.region == region }) { return exact.0 }
        if let bare = candidates.first(where: { $0.1.region == nil }) { return bare.0 }
        return candidates.first?.0
    }
}

extension SpellRequest {
    func header(request: Int) -> [String: Any] {
        ["t": "spell.check", "req": request, "locale": locale, "texts": texts, "limit": limit]
    }

    static func decode(_ fields: [String: Any]) -> SpellRequest? {
        guard let texts = fields["texts"] as? [String] else { return nil }
        return SpellRequest(locale: fields["locale"] as? String ?? "", texts: texts,
                            limit: max(0, fields["limit"] as? Int ?? 5))
    }
}

extension SpellTypo {
    static func header(request: Int, typos: [[SpellTypo]]) -> [String: Any] {
        ["t": "spell.reply", "req": request,
         "results": typos.map { $0.map { ["start": $0.start, "length": $0.length, "guesses": $0.guesses] } }]
    }

    static func decode(_ fields: [String: Any]) -> [[SpellTypo]]? {
        guard let results = fields["results"] as? [[[String: Any]]] else { return nil }
        var typos: [[SpellTypo]] = []
        for text in results {
            var words: [SpellTypo] = []
            for word in text {
                guard let start = word["start"] as? Int, let length = word["length"] as? Int, start >= 0, length > 0
                else { return nil }
                words.append(SpellTypo(start: start, length: length, guesses: word["guesses"] as? [String] ?? []))
            }
            typos.append(words)
        }
        return typos
    }
}
