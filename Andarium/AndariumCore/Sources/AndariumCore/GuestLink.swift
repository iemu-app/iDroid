// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A text message, call or email an Android application asked for, for the
/// device's own application: the URI as Android had it (sms:, smsto:, mms:,
/// mmsto:, tel: or mailto:) and what the intent's extras added (`sms_body` or
/// `EXTRA_TEXT`, `EXTRA_SUBJECT`, `EXTRA_EMAIL`, `EXTRA_CC`, `EXTRA_BCC`).
public struct GuestLink: Equatable, Sendable {
    public var url: String
    public var body: String?
    public var subject: String?
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]

    public init(url: String, body: String? = nil, subject: String? = nil, to: [String] = [], cc: [String] = [],
                bcc: [String] = []) {
        self.url = url
        self.body = body
        self.subject = subject
        self.to = to
        self.cc = cc
        self.bcc = bcc
    }

    /// The link as the device's Messages, Phone and Mail take it; nil for
    /// another scheme or a call with no number. A text message is
    /// `sms:NUMBER&body=TEXT` (`sms:/open?addresses=A,B&body=TEXT` for more
    /// than one recipient) and an email `mailto:TO?cc=&bcc=&subject=&body=`;
    /// the extras win over the URI's own fields, and recipients add up.
    public func deviceURL() -> URL? {
        guard let colon = url.firstIndex(of: ":") else { return nil }
        let scheme = url[..<colon].lowercased()
        var rest = String(url[url.index(after: colon)...])
        if rest.hasPrefix("//") { rest.removeFirst(2) }
        switch scheme {
        case "tel":
            return call(rest)
        case "sms", "smsto", "mms", "mmsto":
            return message(rest)
        case "mailto":
            return email(rest)
        default:
            return nil
        }
    }

    private func call(_ rest: String) -> URL? {
        // A number keeps its own characters: `#` (written %23 by Android
        // when encoded) belongs to it, and the device decides what it dials.
        let number = Self.decoded(rest).filter { !$0.isWhitespace }
        guard !number.isEmpty, let encoded = number.addingPercentEncoding(withAllowedCharacters: Self.dialable)
        else { return nil }
        return URL(string: "tel:" + encoded)
    }

    private func message(_ rest: String) -> URL? {
        let (path, query) = Self.split(rest)
        let recipients = Self.decoded(path).split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.filter { !$0.isWhitespace } }.filter { !$0.isEmpty }
        let text = body ?? query.first { $0.name == "body" }?.value
        let encoded = recipients.compactMap { $0.addingPercentEncoding(withAllowedCharacters: Self.address) }
        var link = encoded.count > 1 ? "sms:/open?addresses=" + encoded.joined(separator: ",") : "sms:" + (encoded.first ?? "")
        if let text, !text.isEmpty, let value = text.addingPercentEncoding(withAllowedCharacters: Self.value) {
            link += "&body=" + value
        }
        return URL(string: link)
    }

    private func email(_ rest: String) -> URL? {
        let (path, query) = Self.split(rest)
        func addresses(_ field: String, _ extra: [String]) -> [String] {
            let own = query.filter { $0.name == field }.map(\.value)
            return (own + extra).flatMap { $0.split(separator: ",") }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let recipients = (Self.decoded(path).split(separator: ",").map(String.init) + addresses("to", to))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func list(_ addresses: [String]) -> String {
            addresses.compactMap { $0.addingPercentEncoding(withAllowedCharacters: Self.address) }
                .joined(separator: ",")
        }
        var items: [String] = []
        for (name, values) in [("cc", addresses("cc", cc)), ("bcc", addresses("bcc", bcc))] where !values.isEmpty {
            items.append("\(name)=" + list(values))
        }
        for (name, extra) in [("subject", subject), ("body", body)] {
            if let value = extra ?? query.first(where: { $0.name == name })?.value, !value.isEmpty,
               let encoded = value.addingPercentEncoding(withAllowedCharacters: Self.value) {
                items.append("\(name)=" + encoded)
            }
        }
        var link = "mailto:" + list(recipients)
        if !items.isEmpty { link += "?" + items.joined(separator: "&") }
        return URL(string: link)
    }

    /// The part before `?` and the query's fields, decoded; `+` stays a plus.
    private static func split(_ rest: String) -> (String, [(name: String, value: String)]) {
        guard let mark = rest.firstIndex(of: "?") else { return (rest, []) }
        var query = rest[rest.index(after: mark)...]
        if let hash = query.firstIndex(of: "#") { query = query[..<hash] }
        let fields = query.split(separator: "&").map { field -> (name: String, value: String) in
            let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (decoded(String(parts[0])).lowercased(), parts.count > 1 ? decoded(String(parts[1])) : "")
        }
        return (String(rest[..<mark]), fields)
    }

    private static func decoded(_ text: String) -> String {
        text.removingPercentEncoding ?? text
    }

    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    /// What a number keeps unencoded in a tel: URL.
    private static let dialable = unreserved.union(CharacterSet(charactersIn: "+*,;()"))
    /// What a phone number or an email address keeps unencoded.
    private static let address = unreserved.union(CharacterSet(charactersIn: "+@!$'*"))
    /// What a field's value keeps unencoded: `&`, `=`, `+`, `#` and `,` are encoded.
    private static let value = unreserved.union(CharacterSet(charactersIn: "!$'()*;:@/?"))
}
