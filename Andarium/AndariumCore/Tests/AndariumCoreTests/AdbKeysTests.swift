// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// The guest's adb_keys lines as the host reads and checks them, and the
// adb.keys messages as both sides write them.
struct AdbKeysTests {
    /// A structure adbd's parser takes: 64 words, then made-up words.
    private static let structure: Data = {
        var data = Data([64, 0, 0, 0])
        data.append(Data((0...255).map(UInt8.init)))
        data.append(Data((0...255).map(UInt8.init)))
        data.append(Data([1, 0, 1, 0, 0, 0, 0, 0]))
        return data
    }()

    private static let base64 = structure.base64EncodedString()

    private func decoded(_ json: String) throws -> [HostServicesMessage] {
        var frame = Data()
        let header = Data(json.utf8)
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(0).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(header)
        var decoder = HostServicesDecoder()
        return try decoder.feed(frame)
    }

    @Test func aLineIsAKeyAndItsComment() throws {
        let key = try #require(AdbKeyLine("  \(Self.base64) someone@laptop \n"))
        #expect(key.line == "\(Self.base64) someone@laptop")
        #expect(key.base64 == Self.base64)
        #expect(key.comment == "someone@laptop")
        #expect(key.structure == Self.structure)
        // What the prompt shows for the same key (MD5 of the structure).
        #expect(key.fingerprint == "49:49:08:E1:58:35:ED:34:F6:B6:6F:F8:E5:F2:97:B6")
        #expect(AdbKeyLine(Self.base64)?.comment == "")
    }

    @Test func onlyAnAdbKeyIsALine() {
        #expect(AdbKeyLine("") == nil)
        #expect(AdbKeyLine("   ") == nil)
        #expect(AdbKeyLine("not base64 at all") == nil)
        #expect(AdbKeyLine(Self.structure.prefix(520).base64EncodedString()) == nil)
        var other = Self.structure
        other[0] = 32
        #expect(AdbKeyLine(other.base64EncodedString()) == nil)
        // Two keys are two lines, never one.
        #expect(AdbKeyLine("\(Self.base64) a\n\(Self.base64) b") == nil)
    }

    @Test func aFileOfKeysIsEveryKeyOnce() throws {
        var other = Self.structure
        other[8] = 0xFF
        let text = "\(Self.base64) a@one\n\n  \n\(other.base64EncodedString()) b@two\r\n\(Self.base64) a@again\n"
        let keys = try #require(AdbKeyLine.lines(in: text))
        #expect(keys.map(\.comment) == ["a@one", "b@two"])
        #expect(AdbKeyLine.lines(in: "\(Self.base64) a\nssh-rsa AAAA b") == nil)
        #expect(AdbKeyLine.lines(in: "\n") == [])
    }

    @Test func everyAdbKeysMessageSurvivesItsFrame() throws {
        let reply = AdbKeysReply(
            keys: [
                .init(line: "\(Self.base64) a@one", lastConnected: Date(timeIntervalSince1970: 1_800_000_000.123),
                      expires: Date(timeIntervalSince1970: 1_800_604_800.123)),
                .init(line: Self.base64, lastConnected: Date(timeIntervalSince1970: 1_700_000_000), expires: nil),
            ],
            window: 604_800, debugging: true)
        let messages: [HostServicesMessage] = [
            .adbKeys(request: 1, .list),
            .adbKeys(request: 2, .add("\(Self.base64) a@one")),
            .adbKeys(request: 3, .remove(Self.base64)),
            .adbKeysReply(request: 1, reply),
            .adbKeysReply(request: 2, AdbKeysReply(keys: [], window: nil, debugging: false, failure: .invalid)),
            .adbKeysReply(request: 3, AdbKeysReply(keys: [], window: nil, debugging: false, failure: .unavailable)),
        ]
        var decoder = HostServicesDecoder()
        for message in messages {
            #expect(try decoder.feed(message.frame()) == [message])
        }
    }

    @Test func theGuestsReplyReadsAsItsKeysWithTheirEnds() throws {
        let json = #"{"t":"adb.keys.reply","req":5,"keys":[{"key":"K one@a","last":1800000000000,"#
            + #""expires":1800604800000},{"key":"L","last":1700000000000,"expires":0}],"#
            + #""window":604800000,"debugging":true}"#
        let reply = AdbKeysReply(
            keys: [
                .init(line: "K one@a", lastConnected: Date(timeIntervalSince1970: 1_800_000_000),
                      expires: Date(timeIntervalSince1970: 1_800_604_800)),
                .init(line: "L", lastConnected: Date(timeIntervalSince1970: 1_700_000_000), expires: nil),
            ],
            window: 604_800, debugging: true)
        #expect(try decoded(json) == [.adbKeysReply(request: 5, reply)])
        #expect(try decoded(#"{"t":"adb.keys.reply","req":6,"keys":[],"window":0,"debugging":false,"error":"invalid"}"#)
            == [.adbKeysReply(request: 6, AdbKeysReply(keys: [], window: nil, debugging: false, failure: .invalid))])
        #expect(throws: HostServicesMessage.Failure.self) {
            try decoded(#"{"t":"adb.keys.reply","req":7,"keys":[{"last":1}]}"#)
        }
    }

    @Test func theKeysShownAreTheTrustedOnesButTheHosts() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reply = AdbKeysReply(
            keys: [
                .init(line: "A a@one", lastConnected: now, expires: now.addingTimeInterval(60)),
                .init(line: "B b@two", lastConnected: now, expires: now.addingTimeInterval(-1)),
                .init(line: "HOST", lastConnected: now, expires: now.addingTimeInterval(30)),
                .init(line: "C", lastConnected: now, expires: nil),
            ],
            window: 604_800, debugging: true)
        #expect(reply.excluding("HOST").trusted(at: now).map(\.line) == ["A a@one", "C"])
        #expect(reply.trusted(at: now).map(\.line) == ["A a@one", "HOST", "C"])
        #expect(reply.excluding("A").keys.count == 3)
        #expect(reply.trusted(at: now.addingTimeInterval(61)).map(\.line) == ["C"])
        #expect(reply.nextExpiry(after: now) == now.addingTimeInterval(30))
        #expect(reply.nextExpiry(after: now.addingTimeInterval(60)) == nil)
    }
}
