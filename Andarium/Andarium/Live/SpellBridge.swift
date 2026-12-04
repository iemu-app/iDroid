// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// Android's spell checker (`spell`), answered by the device's
/// `UITextChecker`: each text's words that the device's dictionary for the
/// locale does not know, with its guesses. A locale the device checks no text
/// in has no typos.
@MainActor
final class SpellBridge {
    private let send: (HostServicesMessage) -> Void
    private let checker = UITextChecker()

    init(send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
    }

    func check(_ request: Int, _ spell: SpellRequest) {
        let language = SpellLanguage.match(spell.locale, in: UITextChecker.availableLanguages)
        let typos = spell.texts.map { text in language.map { typos(in: text, language: $0, limit: spell.limit) } ?? [] }
        send(.spellReply(request: request, typos: typos))
    }

    private func typos(in text: String, language: String, limit: Int) -> [SpellTypo] {
        let string = text as NSString
        var typos: [SpellTypo] = []
        var start = 0
        while start < string.length {
            let range = checker.rangeOfMisspelledWord(
                in: text, range: NSRange(location: 0, length: string.length), startingAt: start, wrap: false,
                language: language)
            guard range.location != NSNotFound, range.length > 0 else { break }
            let guesses = limit > 0
                ? Array((checker.guesses(forWordRange: range, in: text, language: language) ?? []).prefix(limit)) : []
            typos.append(SpellTypo(start: range.location, length: range.length, guesses: guesses))
            start = range.location + range.length
        }
        return typos
    }
}
