// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Darwin
import Foundation

/// An app on the native launcher's Home: a launcher activity of one Android
/// user.
public struct LauncherAppKey: Hashable, Sendable {
    public let component: AndroidComponent
    public let user: Int

    public init(component: AndroidComponent, user: Int) {
        self.component = component
        self.user = user
    }
}

/// An app as iDroidLauncher lists it in `apps.json`.
public struct LauncherApp: Equatable, Sendable, Identifiable {
    public let key: LauncherAppKey
    /// Its name in Android's language, on one line.
    public let label: String
    /// The count on its icon; 0 for none.
    public let badge: Int
    /// What a launcher that names `launcher.library` says of it.
    public let details: LauncherAppDetails?

    public var id: LauncherAppKey { key }
    public var component: AndroidComponent { key.component }

    public init(key: LauncherAppKey, label: String, badge: Int = 0, details: LauncherAppDetails? = nil) {
        self.key = key
        self.label = label
        self.badge = badge
        self.details = details
    }
}

/// What the App Library sorts an app by, from Android: its package's
/// manifest category, version code and install time, what its activities
/// handle (`handles`, a tag each, such as `browser` or `maps`), and how it was
/// used lately.
public struct LauncherAppDetails: Equatable, Sendable {
    /// The most tags of what an app handles.
    public static let mostTags = 32

    /// `ApplicationInfo.category` by name (`game`, `audio`, `video`, `image`,
    /// `social`, `news`, `maps`, `productivity`, `accessibility`); nil for none.
    public var category: String?
    public var version: Int
    /// The first install, in milliseconds since 1970; 0 unknown.
    public var installed: Int
    public var handles: [String]
    /// The last use, in milliseconds since 1970; 0 unknown.
    public var used: Int
    /// The minutes in the foreground over the last two weeks.
    public var usage: Int

    public init(category: String? = nil, version: Int = 0, installed: Int = 0, handles: [String] = [], used: Int = 0,
                usage: Int = 0) {
        self.category = category
        self.version = version
        self.installed = installed
        self.handles = handles
        self.used = used
        self.usage = usage
    }

    /// The details of an entry of `apps.json`; nil when it has none (no
    /// `version`). A detail out of shape refuses the file.
    static func decode(_ entry: [String: Any]) throws -> LauncherAppDetails? {
        guard let value = entry["version"] else { return nil }
        func count(_ value: Any?) throws -> Int {
            guard let value else { return 0 }
            guard let number = LauncherJSON.int(value), number >= 0 else { throw LauncherFileError.malformed }
            return number
        }
        let version = try count(value)
        var category: String?
        if let value = entry["category"] {
            guard let name = value as? String, LauncherWidgetKind.valid(name) else { throw LauncherFileError.malformed }
            category = name
        }
        var handles: [String] = []
        if let value = entry["handles"] {
            guard let tags = value as? [Any], tags.count <= mostTags else { throw LauncherFileError.malformed }
            handles = try tags.map {
                guard let tag = $0 as? String, LauncherWidgetKind.valid(tag) else { throw LauncherFileError.malformed }
                return tag
            }
        }
        return LauncherAppDetails(category: category, version: version, installed: try count(entry["installed"]),
                                  handles: handles, used: try count(entry["used"]), usage: try count(entry["usage"]))
    }
}

/// Why a launcher file was not taken. The host keeps what it read last.
public enum LauncherFileError: Error, Equatable, Sendable {
    case missing
    /// Not a regular file, or reached through a symbolic link.
    case refused
    case tooLarge
    case malformed
    case unsupportedVersion
}

/// The launcher's `apps.json`: its launcher activities, in its order.
public struct LauncherApps: Equatable, Sendable {
    public static let version = 1
    public static let maximumBytes = 1 << 20
    public static let maximumApps = 2000
    /// The longest label kept, in characters.
    public static let longestLabel = 256

    /// Changes with every rewrite of the launcher's files.
    public var generation: Int
    public var apps: [LauncherApp]

    public init(generation: Int, apps: [LauncherApp]) {
        self.generation = generation
        self.apps = apps
    }

    /// The file's apps. The file is the guest's, so anything that does not
    /// follow the format refuses the whole file; a later duplicate of an app
    /// is left out.
    public static func decode(_ data: Data) throws -> LauncherApps {
        guard data.count <= maximumBytes else { throw LauncherFileError.tooLarge }
        let fields = try LauncherJSON.object(data)
        try LauncherJSON.checkVersion(fields)
        guard let generation = LauncherJSON.int(fields["generation"]),
              let entries = fields["apps"] as? [Any], entries.count <= maximumApps
        else { throw LauncherFileError.malformed }
        var seen = Set<LauncherAppKey>()
        var apps: [LauncherApp] = []
        for entry in entries {
            guard let entry = entry as? [String: Any], let key = LauncherJSON.key(entry),
                  let label = entry["label"] as? String
            else { throw LauncherFileError.malformed }
            var badge = 0
            if let value = entry["badge"] {
                guard let count = LauncherJSON.int(value), count >= 0 else { throw LauncherFileError.malformed }
                badge = count
            }
            let details = try LauncherAppDetails.decode(entry)
            guard seen.insert(key).inserted else { continue }
            apps.append(LauncherApp(key: key, label: LauncherJSON.line(label), badge: badge, details: details))
        }
        return LauncherApps(generation: generation, apps: apps)
    }
}

/// Where iDroidLauncher keeps the files the host reads, and how the host
/// reads them from the instance's data folder (the guest's /data, which
/// darwinfs keeps as a host folder and the guest alone writes while it runs).
public enum LauncherFiles {
    /// The launcher's folder below /data, by component.
    public static let folder = ["data", "app.iemu.idroid.launcher", "files", "launcher"]
    public static let apps = "apps.json"
    public static let layout = "layout.json"
    public static let icons = "icons"
    public static let maximumIconBytes = 512 << 10

    /// An app's icon file in `icons`: the hex SHA-256 of its `package/class`.
    public static func iconName(for component: AndroidComponent) -> String {
        SHA256.hash(data: Data(component.identifier.utf8)).map { String(format: "%02x", $0) }.joined() + ".png"
    }

    /// A guest file name as darwinfs keeps it on the host. A name of
    /// lowercase ASCII letters, digits, dots, dashes and underscores is the
    /// same in every name form (darwinfs escapes capitals on a volume that
    /// ignores case, and bytes from 0x80), and every name of the launcher's
    /// files is one; nil for any other.
    public static func hostName(_ guest: String) -> String? {
        let bytes = Array(guest.utf8)
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-_".utf8)
        guard !bytes.isEmpty, bytes.count <= 255, guest != ".", guest != "..", bytes.allSatisfy(allowed.contains)
        else { return nil }
        return guest
    }

    /// The regular file at `path` (below `folder`) in the data folder `root`,
    /// at most `limit` bytes. A symbolic link anywhere below `root` refuses
    /// it, as does anything but a regular file.
    public static func read(_ path: [String], in root: URL, limit: Int) throws -> Data {
        let names = try (folder + path).map { name -> String in
            guard let host = hostName(name) else { throw LauncherFileError.refused }
            return host
        }
        var directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw LauncherFileError.missing }
        for name in names.dropLast() {
            let next = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = errno
            close(directory)
            guard next >= 0 else { throw failure == ENOENT ? LauncherFileError.missing : LauncherFileError.refused }
            directory = next
        }
        let file = openat(directory, names[names.count - 1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let failure = errno
        close(directory)
        guard file >= 0 else { throw failure == ENOENT ? LauncherFileError.missing : LauncherFileError.refused }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { throw LauncherFileError.refused }
        guard status.st_size <= limit else { throw LauncherFileError.tooLarge }
        // One byte more than the file had, to see one that grew meanwhile.
        let capacity = Int(status.st_size) + 1
        var data = Data(count: capacity)
        var total = 0
        while total < capacity {
            let offset = total
            let count = data.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress! + offset, capacity - offset) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw LauncherFileError.refused }
            if count == 0 { break }
            total += count
        }
        guard total < capacity else { throw LauncherFileError.refused }
        return data.prefix(total)
    }
}

/// The strict reading of the launcher's JSON: a number that is a boolean, or
/// a boolean that is a number, is neither.
enum LauncherJSON {
    static func object(_ data: Data) throws -> [String: Any] {
        guard let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw LauncherFileError.malformed
        }
        return fields
    }

    static func checkVersion(_ fields: [String: Any]) throws {
        guard let version = int(fields["version"]) else { throw LauncherFileError.malformed }
        guard version == LauncherApps.version else { throw LauncherFileError.unsupportedVersion }
    }

    static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.rounded() == double, abs(double) < 9.0e15 else { return nil }
        return number.intValue
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    /// An entry's app: its component and its user, a Linux user number of
    /// Android's (0 up).
    static func key(_ entry: [String: Any]) -> LauncherAppKey? {
        guard let identifier = entry["component"] as? String,
              let component = AndroidComponent(identifier: identifier),
              let user = int(entry["user"]), (0...Int(Int32.max)).contains(user)
        else { return nil }
        return LauncherAppKey(component: component, user: user)
    }

    /// A label on one line, at most `LauncherApps.longestLabel` characters.
    static func line(_ text: String) -> String {
        let flat = String(text.map { character -> Character in
            character.isNewline || character.unicodeScalars.contains { $0.properties.generalCategory == .control }
                ? " " : character
        })
        return String(flat.trimmingCharacters(in: .whitespaces).prefix(LauncherApps.longestLabel))
    }
}
