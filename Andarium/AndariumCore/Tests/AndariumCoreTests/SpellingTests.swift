// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The spell checker's frames as both sides write them, and the device language
// a guest locale is checked in.
struct SpellingTests {
    private func decoded(_ json: String) throws -> [HostServicesMessage] {
        var frame = Data()
        let header = Data(json.utf8)
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(0).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(header)
        var decoder = HostServicesDecoder()
        return try decoder.feed(frame)
    }

    @Test func everySpellMessageSurvivesItsFrame() throws {
        let messages: [HostServicesMessage] = [
            .spellCheck(request: 4, SpellRequest(locale: "en-US", texts: ["Helo wrld", ""], limit: 3)),
            .spellReply(request: 4, typos: [
                [SpellTypo(start: 0, length: 4, guesses: ["Hello", "Help"]),
                 SpellTypo(start: 5, length: 4, guesses: ["world"])],
                [],
            ]),
            .spellReply(request: 5, typos: []),
        ]
        var decoder = HostServicesDecoder()
        for message in messages {
            #expect(try decoder.feed(message.frame()) == [message])
        }
    }

    @Test func theGuestsCheckReadsAsItWritesIt() throws {
        #expect(try decoded(#"{"t":"spell.check","req":2,"locale":"fr-FR","texts":["bonjur"],"limit":5}"#)
            == [.spellCheck(request: 2, SpellRequest(locale: "fr-FR", texts: ["bonjur"], limit: 5))])
        #expect(try decoded(#"{"t":"spell.check","req":3,"texts":["x"]}"#)
            == [.spellCheck(request: 3, SpellRequest(locale: "", texts: ["x"], limit: 5))])
        #expect(throws: HostServicesMessage.Failure.self) { try decoded(#"{"t":"spell.check","req":1}"#) }
        #expect(throws: HostServicesMessage.Failure.self) {
            try decoded(#"{"t":"spell.reply","req":1,"results":[[{"start":-1,"length":2}]]}"#)
        }
    }

    @Test func theHostOffersTheSpellChecker() {
        #expect(HostServicesStream.capabilities.contains(SpellRequest.capability))
    }

    @Test func aLocaleIsCheckedInTheClosestDeviceLanguage() {
        let available = ["en_US", "en_GB", "fr", "de", "pt_BR", "pt_PT", "es"]
        #expect(SpellLanguage.match("en-GB", in: available) == "en_GB")
        #expect(SpellLanguage.match("en_US", in: available) == "en_US")
        #expect(SpellLanguage.match("en-AU", in: available) == "en_US")
        #expect(SpellLanguage.match("fr-CA", in: available) == "fr")
        #expect(SpellLanguage.match("pt", in: available) == "pt_BR")
        #expect(SpellLanguage.match("zh-Hant-TW", in: available) == nil)
        #expect(SpellLanguage.match("", in: available) == nil)
        #expect(SpellLanguage.match("de-Latn-DE", in: available) == "de")
    }
}
