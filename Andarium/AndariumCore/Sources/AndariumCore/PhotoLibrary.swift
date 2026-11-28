// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// What the guest's photo provider asks of the device's photo library
/// (`photos.*` with a `req` number).
public enum PhotoRequest: Equatable, Sendable {
    case info
    /// Media changed after generation `since` (0: all), a page at a time.
    case media(since: Int, page: String?, size: Int)
    case deleted(since: Int)
    case preview(id: String, width: Int, height: Int, thumbnail: Bool)
    case open(id: String)
    case read(handle: Int, offset: Int, length: Int)
    case close(handle: Int)
    /// The person picks photos or videos in the device's own picker, at most
    /// `maximum` (0: any number); answered with `picked`.
    case pick(maximum: Int, filter: PhotoPickFilter)
}

/// What the device's picker offers.
public enum PhotoPickFilter: String, Equatable, Sendable {
    case images, videos, any
}

/// A file the person picked, lent to the guest under `handle` like an opened
/// item.
public struct PickedPhoto: Equatable, Sendable {
    public var handle: Int
    public var size: Int
    public var mime: String
    public var name: String

    public init(handle: Int, size: Int, mime: String, name: String) {
        self.handle = handle
        self.size = size
        self.mime = mime
        self.name = name
    }
}

/// One photo or video as the guest's picker lists it.
public struct PhotoItem: Equatable, Sendable {
    public var id: String
    public var takenMilliseconds: Int
    public var generation: Int
    public var mime: String
    public var width: Int
    public var height: Int
    public var durationMilliseconds: Int
    public var favorite: Bool
    /// The size of the file the guest gets when it opens the item; Android's
    /// picker drops an item without one.
    public var bytes: Int

    public init(id: String, takenMilliseconds: Int, generation: Int, mime: String, width: Int, height: Int,
                durationMilliseconds: Int = 0, favorite: Bool = false, bytes: Int = 0) {
        self.id = id
        self.takenMilliseconds = takenMilliseconds
        self.generation = generation
        self.mime = mime
        self.width = width
        self.height = height
        self.durationMilliseconds = durationMilliseconds
        self.favorite = favorite
        self.bytes = bytes
    }
}

/// The device's answer to a `PhotoRequest`, sent as `photos.reply`.
public enum PhotoReply: Equatable, Sendable {
    case info(collection: String, generation: Int)
    case media(collection: String, generation: Int, next: String?, items: [PhotoItem])
    case deleted(collection: String, ids: [String])
    case preview(jpeg: Data)
    /// The preview of a video, without a thumbnail asked for, is the video.
    case previewIsVideo
    case opened(handle: Int, size: Int, mime: String)
    /// What the person picked, in order; none when they cancelled.
    case picked([PickedPhoto])
    case data(Data)
    case error(String)
}

/// The library's sync generations, from PhotoKit's persistent change tokens:
/// each batch of changes the host sees is a generation, and what changed in
/// each recent one is kept so the guest can catch up from where it was. A
/// generation older than the log, or a token PhotoKit no longer honours,
/// starts a new collection, which the guest then syncs in full.
public struct PhotoSyncLog: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var generation: Int
        public var changed: [String]
        public var deleted: [String]
    }

    public private(set) var collection: String
    public private(set) var generation: Int
    /// PhotoKit's change token after the last generation, archived.
    public var token: Data?
    public private(set) var entries: [Entry]

    public static let maximumEntries = 64
    public static let maximumIdentifiers = 20_000

    public init(collection: String = UUID().uuidString, generation: Int = 1, token: Data? = nil) {
        self.collection = collection
        self.generation = generation
        self.token = token
        entries = []
    }

    /// A new collection: the guest forgets what it had and syncs it all.
    public mutating func restart(token: Data?) {
        self = PhotoSyncLog(token: token)
    }

    /// Records one batch of changes as the next generation.
    public mutating func record(changed: [String], deleted: [String], token: Data?) {
        self.token = token
        guard !changed.isEmpty || !deleted.isEmpty else { return }
        generation += 1
        entries.append(Entry(generation: generation, changed: changed, deleted: deleted))
        if entries.count > Self.maximumEntries { entries.removeFirst(entries.count - Self.maximumEntries) }
        while entries.count > 1, entries.reduce(0, { $0 + $1.changed.count + $1.deleted.count }) > Self.maximumIdentifiers {
            entries.removeFirst()
        }
    }

    /// What changed and what was deleted after `since`, each identifier
    /// with the last generation that touched it; nil when the log no longer
    /// reaches back that far, or for a full sync (0).
    public func changes(since: Int) -> (changed: [String: Int], deleted: [String: Int])? {
        guard since > 0 else { return nil }
        if since >= generation { return ([:], [:]) }
        guard let first = entries.first, since >= first.generation - 1 else { return nil }
        var changed: [String: Int] = [:]
        var deleted: [String: Int] = [:]
        for entry in entries where entry.generation > since {
            for id in entry.changed {
                changed[id] = entry.generation
                deleted[id] = nil
            }
            for id in entry.deleted {
                deleted[id] = entry.generation
                changed[id] = nil
            }
        }
        return (changed, deleted)
    }
}
