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

        public init(component: String, label: String, icon: String) {
            self.component = component
            self.label = label
            self.icon = icon
        }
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
