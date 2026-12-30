// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation

/// An Android application as its pages' data goes: its Linux user, and the
/// name of its data store, which it keeps in its own data folder (DataStore
/// in the guest's WebView provider). An application that can keep no files
/// names none, and its pages keep nothing.
public struct WebViewApplication: Hashable, Sendable {
    public var uid: Int
    public var store: String?

    public init(uid: Int, store: String? = nil) {
        self.uid = uid
        self.store = store
    }

    init(fields: [String: Any]) throws {
        guard let uid = fields["uid"] as? Int else { throw HostServicesMessage.Failure.malformed }
        self.init(uid: uid, store: (fields["store"] as? String).flatMap { WebViewStores.isName($0) ? $0 : nil })
    }

    /// The header fields that name the application.
    var fields: [String: Any] {
        var fields: [String: Any] = ["uid": uid]
        if let store { fields["store"] = store }
        return fields
    }
}

/// The device's data stores for the pages of Android's applications. WebKit
/// keeps them outside of the guest's folder, under an identifier alone, so
/// the identifier comes from the guest's folder and the name the application
/// keeps in its data: each profile's applications have their own, and one
/// whose data is cleared, or that is installed anew, starts with an empty
/// one. A store whose name no guest's data and no snapshot holds any more
/// belongs to nobody (`identifiers`).
public enum WebViewStores {
    /// The file with the name, in the folder Android gives WebView's data.
    static let file = "idroid_store"
    static let folderPrefix = "app_webview"

    static func isName(_ text: String) -> Bool {
        text.utf8.count == 36 && UUID(uuidString: text)?.uuidString.lowercased() == text
    }

    /// The identifier of the store `name` of the guest in `folder`.
    public static func identifier(name: String, guest folder: URL) -> UUID {
        let guest = folder.standardizedFileURL.pathComponents.suffix(2).joined(separator: "/")
        var bytes = Array(SHA256.hash(data: Data("\(guest)\n\(name)".utf8)).prefix(16))
        // A UUID of the application's own making (RFC 9562, version 8).
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return NSUUID(uuidBytes: bytes) as UUID
    }

    /// The identifiers of the stores that the data of the guests in
    /// `folders`, their snapshots and the copies an update keeps name. It
    /// throws when a folder cannot be read, since what is not found is
    /// deleted; a folder that is not there names none. It looks into every
    /// application's folder: call it off the main actor.
    public static func identifiers(guests folders: [URL]) throws -> Set<UUID> {
        var found: Set<UUID> = []
        for guest in folders {
            for data in try dataFolders(of: guest) {
                for name in try names(in: data) { found.insert(identifier(name: name, guest: guest)) }
            }
        }
        return found
    }

    /// The folders of every guest in the application's library folder: the
    /// ordinary one's, the profiles' and the harness's.
    public static func guests(library: URL) throws -> [URL] {
        try [library.appendingPathComponent("Guest", isDirectory: true)]
            + ["Guests", "TestGuests"].flatMap { try folders(in: library.appendingPathComponent($0, isDirectory: true)) }
    }

    /// Android's /data of the guest in `folder`, as it is now, in an update's
    /// copies and in its snapshots, one that is being made or restored included.
    private static func dataFolders(of guest: URL) throws -> [URL] {
        try ([guest] + folders(in: guest.appendingPathComponent("Snapshots", isDirectory: true))).flatMap { folder in
            try folders(in: folder).filter {
                $0.lastPathComponent == InstanceFiles.dataFolder
                    || $0.lastPathComponent.hasPrefix(InstanceFiles.dataFolder + ".")
            }
        }
    }

    /// The names the applications of one /data keep: those of the first
    /// Android user in `data`, the others' in `user`, and each user's data
    /// from before the first unlock in `user_de`.
    private static func names(in data: URL) throws -> [String] {
        let users = try ["user", "user_de"].flatMap { try folders(in: data.appendingPathComponent($0, isDirectory: true)) }
        return try ([data.appendingPathComponent("data", isDirectory: true)] + users).flatMap { user in
            try folders(in: user).flatMap { application in
                try folders(in: application).filter { $0.lastPathComponent.hasPrefix(folderPrefix) }
                    .compactMap { try name(in: $0.appendingPathComponent(file)) }
            }
        }
    }

    /// The name in an application's file; nil for a file that holds none or is not there.
    private static func name(in file: URL) throws -> String? {
        guard let facts = try existing({ try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) }),
              facts.isRegularFile == true, facts.fileSize == 36,
              let data = try existing({ try Data(contentsOf: file) })
        else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return isName(text) ? text : nil
    }

    /// The folders in `folder`; none where it is not there. A link is no
    /// folder, and an entry the running guest removes meanwhile is none.
    private static func folders(in folder: URL) throws -> [URL] {
        try (existing { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) } ?? [])
            .filter { entry in
                try existing { try entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true } ?? false
            }
    }

    /// What `read` gives; nil where what it reads is not there.
    private static func existing<Value>(_ read: () throws -> Value) throws -> Value? {
        do { return try read() } catch where InstanceFiles.isNoSuchFile(error) { return nil }
    }
}
