// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation

/// One line of the guest's adb_keys, as a computer's `adbkey.pub` holds it:
/// an adb public key (`AdbPublicKey`, base64) and the comment adb writes
/// after it, by default `user@host` of the computer that made the key.
public struct AdbKeyLine: Hashable, Sendable {
    /// The whole line, as adbd and Android's key store keep it.
    public let line: String
    /// The key's base64 text.
    public let base64: String
    /// What follows the key, empty without a comment.
    public let comment: String
    /// The key's 524-byte structure.
    public let structure: Data

    /// The line when it is one adb public key (base64 of an RSA-2048 key in
    /// adbd's form, then any comment); surrounding white space is dropped.
    public init?(_ text: String) {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.contains(where: \.isNewline) else { return nil }
        let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let base64 = String(parts[0])
        guard let structure = Data(base64Encoded: base64), structure.count == AdbPublicKey.structureSize,
              structure.prefix(4).elementsEqual([UInt8(AdbPublicKey.wordCount), 0, 0, 0])
        else { return nil }
        self.line = line
        self.base64 = base64
        comment = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        self.structure = structure
    }

    /// Every key in a text of one key per line, such as an `adbkey.pub` or
    /// an adb_keys file; nil when a line that is not blank is not a key.
    public static func lines(in text: String) -> [AdbKeyLine]? {
        var keys: [AdbKeyLine] = []
        for line in text.split(whereSeparator: \.isNewline)
        where !line.allSatisfy(\.isWhitespace) {
            guard let key = AdbKeyLine(String(line)) else { return nil }
            if !keys.contains(where: { $0.base64 == key.base64 }) { keys.append(key) }
        }
        return keys
    }

    /// The fingerprint Android's "Allow USB debugging?" prompt shows: the MD5
    /// of the key's structure, as colon-separated upper-case hex pairs.
    public var fingerprint: String {
        Insecure.MD5.hash(data: structure).map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

/// What the host asks of the guest's adb keys (`adb.keys`). Each request is
/// answered with the keys as they are afterwards (`AdbKeysReply`).
public enum AdbKeysRequest: Equatable, Sendable {
    /// The guest's keys.
    case list
    /// Trusts a key line from now on, as if its computer had just connected.
    case add(String)
    /// Stops trusting a key line and ends the sessions that authenticated with it.
    case remove(String)

    /// The guest's host services offer its adb keys.
    public static let capability = "adb.keys"
}

/// The guest's adb keys after a request: the lines of its adb_keys, which
/// is their authority, with when Android stops trusting each.
public struct AdbKeysReply: Equatable, Sendable {
    public struct Key: Equatable, Sendable {
        public var line: String
        public var lastConnected: Date
        /// When Android stops trusting the key; nil when keys never expire.
        public var expires: Date?

        public init(line: String, lastConnected: Date, expires: Date?) {
            self.line = line
            self.lastConnected = lastConnected
            self.expires = expires
        }
    }

    public enum Failure: Equatable, Sendable {
        /// The line added is not one adb public key; nothing was added.
        case invalid
        /// The guest's adb service did not answer.
        case unavailable
        case other(String)
    }

    public var keys: [Key]
    /// How long a key stays trusted after its computer last connected; nil
    /// when keys never expire.
    public var window: TimeInterval?
    /// USB debugging is on; adbd trusts none of the keys while it is off.
    public var debugging: Bool
    public var failure: Failure?

    public init(keys: [Key], window: TimeInterval?, debugging: Bool, failure: Failure? = nil) {
        self.keys = keys
        self.window = window
        self.debugging = debugging
        self.failure = failure
    }

    /// The reply without the key whose base64 is `base64`: the host's own
    /// key, which adbd trusts anyway, is in adb_keys once its connections
    /// were reported to Android while USB debugging was on.
    public func excluding(_ base64: String) -> AdbKeysReply {
        var reply = self
        reply.keys.removeAll { key in
            key.line.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init) == base64
        }
        return reply
    }

    /// The keys still trusted at `date`.
    public func trusted(at date: Date) -> [Key] {
        keys.filter { key in key.expires.map { $0 > date } ?? true }
    }

    /// When the first of the keys stops being trusted after `date`.
    public func nextExpiry(after date: Date) -> Date? {
        keys.compactMap(\.expires).filter { $0 > date }.min()
    }
}

extension AdbKeysRequest {
    func header(request: Int) -> [String: Any] {
        switch self {
        case .list: ["t": "adb.keys", "req": request]
        case let .add(line): ["t": "adb.keys.add", "req": request, "key": line]
        case let .remove(line): ["t": "adb.keys.remove", "req": request, "key": line]
        }
    }

    static func decode(_ type: String, _ fields: [String: Any]) -> AdbKeysRequest? {
        switch type {
        case "adb.keys": .list
        case "adb.keys.add": (fields["key"] as? String).map(AdbKeysRequest.add)
        case "adb.keys.remove": (fields["key"] as? String).map(AdbKeysRequest.remove)
        default: nil
        }
    }
}

extension AdbKeysReply {
    func header(request: Int) -> [String: Any] {
        var header: [String: Any] = [
            "t": "adb.keys.reply", "req": request, "debugging": debugging,
            "window": Self.milliseconds(window ?? 0),
            "keys": keys.map {
                ["key": $0.line, "last": Self.milliseconds($0.lastConnected.timeIntervalSince1970),
                 "expires": Self.milliseconds($0.expires?.timeIntervalSince1970 ?? 0)]
            },
        ]
        switch failure {
        case .invalid: header["error"] = "invalid"
        case .unavailable: header["error"] = "unavailable"
        case let .other(error): header["error"] = error
        case nil: break
        }
        return header
    }

    static func decode(_ fields: [String: Any]) -> AdbKeysReply? {
        guard let entries = fields["keys"] as? [[String: Any]] else { return nil }
        var keys: [Key] = []
        for entry in entries {
            guard let line = entry["key"] as? String, let last = number(entry["last"]) else { return nil }
            let expires = number(entry["expires"]) ?? 0
            keys.append(Key(line: line, lastConnected: date(last), expires: expires > 0 ? date(expires) : nil))
        }
        let window = number(fields["window"]) ?? 0
        let failure: Failure? = switch fields["error"] as? String {
        case nil: nil
        case "invalid": .invalid
        case "unavailable": .unavailable
        case let error?: .other(error)
        }
        return AdbKeysReply(keys: keys, window: window > 0 ? window / 1000 : nil,
                            debugging: fields["debugging"] as? Bool ?? false, failure: failure)
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber).map(\.doubleValue)
    }

    private static func date(_ milliseconds: Double) -> Date {
        Date(timeIntervalSince1970: milliseconds / 1000)
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int64 {
        Int64((seconds * 1000).rounded())
    }
}
