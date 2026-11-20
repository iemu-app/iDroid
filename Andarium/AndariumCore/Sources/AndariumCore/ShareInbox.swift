// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the device's share extension leaves for Andarium in the App Group
/// container: a folder per share under `Incoming`, holding the shared files
/// and `manifest.json`, and the Android activities to offer under `Targets`
/// (`targets.json` and an icon per activity), which Andarium keeps current.
public enum ShareInbox {
    public static let incoming = "Incoming"
    public static let targets = "Targets"
    public static let manifestName = "manifest.json"
    public static let targetsName = "targets.json"
    /// The URL that hands a share to Andarium: `<scheme>://share/<folder>`.
    public static let scheme = "andarium-share"

    public struct Manifest: Codable, Equatable, Sendable {
        public struct File: Codable, Equatable, Sendable {
            /// The file's name in the share's folder.
            public var name: String
            public var mime: String

            public init(name: String, mime: String) {
                self.name = name
                self.mime = mime
            }
        }

        /// "package/class", or nil for Android's own choice.
        public var target: String?
        public var text: String?
        public var subject: String?
        public var files: [File]

        public init(target: String?, text: String?, subject: String?, files: [File]) {
            self.target = target
            self.text = text
            self.subject = subject
            self.files = files
        }
    }

    public struct Target: Codable, Equatable, Sendable {
        public var component: String
        public var label: String
        /// The icon's file name under `Targets`.
        public var icon: String
        /// The MIME patterns the activity takes for one item and for
        /// several; nil when the guest did not say, which offers it everything.
        public var types: [String]?
        public var multipleTypes: [String]?

        public init(component: String, label: String, icon: String, types: [String]? = nil,
                    multipleTypes: [String]? = nil) {
            self.component = component
            self.label = label
            self.icon = icon
            self.types = types
            self.multipleTypes = multipleTypes
        }

        /// Whether the activity takes a share of files of `fileTypes`, or of
        /// text alone when there are none, as Android would send it.
        public func takes(fileTypes: [String]) -> Bool {
            guard let types else { return true }
            let patterns = fileTypes.count > 1 ? multipleTypes ?? [] : types
            let type = fileTypes.isEmpty ? "text/plain" : ShareInbox.commonType(fileTypes)
            return patterns.contains { ShareInbox.matches(type, $0) }
        }
    }

    /// The type Android's intent carries for files of `types`: theirs when
    /// they agree, their family's ("image/*"), or any ("*/*").
    public static func commonType(_ types: [String]) -> String {
        let lowered = types.map { $0.lowercased() }
        guard let first = lowered.first else { return "*/*" }
        if lowered.allSatisfy({ $0 == first }) { return first }
        guard let slash = first.firstIndex(of: "/") else { return "*/*" }
        let family = String(first[..<slash]) + "/"
        return lowered.allSatisfy { $0.hasPrefix(family) } ? family + "*" : "*/*"
    }

    /// Whether an intent of `type` matches a filter's MIME `pattern`, by
    /// Android's rules: "*/*" on either side matches, a family on either side
    /// matches its members.
    public static func matches(_ type: String, _ pattern: String) -> Bool {
        let type = type.lowercased()
        let pattern = pattern.lowercased()
        if type == pattern || type == "*/*" || pattern == "*/*" { return true }
        guard let slash = type.firstIndex(of: "/") else { return false }
        let family = String(type[...slash])
        if pattern == family + "*" { return true }
        return type.hasSuffix("/*") && pattern.hasPrefix(family)
    }

    /// The folder name a share's URL names, when it is one this inbox made: a
    /// UUID, so a URL cannot reach outside `Incoming`.
    public static func folder(of url: URL) -> String? {
        guard url.scheme == scheme, url.host() == "share" else { return nil }
        let name = url.lastPathComponent
        return UUID(uuidString: name) == nil ? nil : name
    }

    /// The file name a shared item keeps in its folder: its own, without
    /// path separators or a leading dot, and unique among `taken`.
    public static func fileName(_ suggested: String, taken: Set<String>) -> String {
        var base = suggested.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty || base == manifestName { base = "file" }
        var name = base
        var index = 2
        let stem = (base as NSString).deletingPathExtension
        let suffix = (base as NSString).pathExtension
        while taken.contains(name) {
            name = suffix.isEmpty ? "\(stem) \(index)" : "\(stem) \(index).\(suffix)"
            index += 1
        }
        return name
    }
}
