// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What a bundle's payload boots. One runtime framework serves one flavour,
/// because its kernel is fixed in a signed carrier, so the flavour also selects
/// which framework the loader may open.
enum GuestFlavor: UInt32 {
    case linux = 0
    case android = 1
}

/// A guest bundle is a directory in Documents holding everything one guest
/// needs, including the folders its data accumulates in. The extension is
/// neutral about the operating system inside; the payload names the flavour.
struct GuestBundle: Equatable {
    static let pathExtension = "kern"

    /// Android rootfs payload layout: the release's files, which the runtime
    /// reads in place, and the instance's data and metadata folders and its
    /// identity, which the runtime makes at the first launch. The signed
    /// runtime carries its kernel independently, so a kernel-only app update
    /// does not rewrite the bundle.
    enum Android {
        static let commandLine = "boot/kernel-command-line.txt"
        static let systemDisk = "guest/system.img"
        static let layout = "guest/partition-layout.json"
        static let dataFolder = "guest/data"
        static let metadataFolder = "guest/metadata"
        static let identity = "guest/identity.json"
    }

    let url: URL
    let flavor: GuestFlavor

    var name: String { url.lastPathComponent }
    var commandLine: URL { url.appendingPathComponent(Android.commandLine) }
    var systemDisk: URL { url.appendingPathComponent(Android.systemDisk) }
    var layout: URL { url.appendingPathComponent(Android.layout) }
    /// The guest's /data and /metadata. Every launch reopens them, so guest
    /// state survives the app being closed and reopened; the runtime makes
    /// each when it is absent. Only the guest changes them while it runs.
    var dataFolder: URL {
        url.appendingPathComponent(Android.dataFolder, isDirectory: true)
    }
    var metadataFolder: URL {
        url.appendingPathComponent(Android.metadataFolder, isDirectory: true)
    }
    /// The installation's serial number and eth0 address, which the runtime
    /// makes with the folders and keeps beside them.
    var identity: URL { url.appendingPathComponent(Android.identity) }

    /// Recognises a bundle from the inputs needed to launch it. The release
    /// manifest is provenance for people and tools, not a runtime identity.
    static func load(
        at url: URL,
        fileManager: FileManager = .default
    ) -> GuestBundle? {
        guard url.pathExtension.lowercased() == pathExtension,
            isDirectory(url, fileManager: fileManager)
        else {
            return nil
        }
        let bundle = GuestBundle(url: url, flavor: .android)
        guard isRegularFile(bundle.systemDisk, fileManager: fileManager),
            isRegularFile(bundle.layout, fileManager: fileManager),
            isRegularFile(bundle.commandLine, fileManager: fileManager)
        else {
            return nil
        }
        return bundle
    }

    private static func isDirectory(
        _ url: URL,
        fileManager: FileManager
    ) -> Bool {
        var directory: ObjCBool = false
        let exists = fileManager.fileExists(
            atPath: url.path,
            isDirectory: &directory
        )
        return exists && directory.boolValue
    }

    private static func isRegularFile(
        _ url: URL,
        fileManager: FileManager
    ) -> Bool {
        var directory: ObjCBool = false
        let exists = fileManager.fileExists(
            atPath: url.path,
            isDirectory: &directory
        )
        return exists && !directory.boolValue
    }

    static func availableNames(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> [String] {
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return []
        }
        return entries.compactMap { entry in
            load(at: entry, fileManager: fileManager)?.name
        }.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }
}
