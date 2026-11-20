// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import UniformTypeIdentifiers

/// The photos and videos Android saved in shared storage's media folders,
/// which go to the device's photo library: Android's own gallery is the
/// device's.
public enum SharedMedia {
    /// The folders of Android's standard media collections, relative to
    /// shared storage. Others (Download, Documents, an application's own) are
    /// files the person keeps where they are.
    public static let folders = ["DCIM", "Pictures", "Movies"]

    /// How long a file stays unchanged before it moves: the application that
    /// saved it may still show it or offer to share it.
    public static let rest: TimeInterval = 15

    public struct File: Equatable, Sendable {
        /// Relative to shared storage, as `mediaScan` names it.
        public var path: String
        public var url: URL
        public var video: Bool
        public var modified: Date
    }

    /// The image and video files beneath `folders` that have not changed for
    /// `rest` by `now`. Hidden entries are left out (MediaStore's pending and
    /// trashed files start with a dot, as do thumbnail folders), and so is a
    /// folder holding `.nomedia`, which Android's media index leaves out too.
    public static func resting(in root: URL, now: Date, rest: TimeInterval = rest) -> [File] {
        var files: [File] = []
        for folder in folders {
            collect(root.appendingPathComponent(folder, isDirectory: true), root: root,
                    before: now.addingTimeInterval(-rest), into: &files)
        }
        return files.sorted { $0.path < $1.path }
    }

    private static func collect(_ directory: URL, root: URL, before: Date, into files: inout [File]) {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let entries = try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return }
        if manager.fileExists(atPath: directory.appendingPathComponent(".nomedia").path) { return }
        for entry in entries {
            guard let values = try? entry.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isDirectory == true {
                collect(entry, root: root, before: before, into: &files)
                continue
            }
            guard values.isRegularFile == true, (values.fileSize ?? 0) > 0,
                  let modified = values.contentModificationDate, modified <= before,
                  let type = UTType(filenameExtension: entry.pathExtension),
                  let path = SharedStoragePath.relative(entry, to: root)
            else { continue }
            if type.conforms(to: .image) {
                files.append(File(path: path, url: entry, video: false, modified: modified))
            } else if type.conforms(to: .movie) {
                files.append(File(path: path, url: entry, video: true, modified: modified))
            }
        }
    }
}
