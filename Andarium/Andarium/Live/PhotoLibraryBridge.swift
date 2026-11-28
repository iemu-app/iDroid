// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

/// The device's photo library for the guest's photo picker (`photos.*` on the
/// host services channel). The list and thumbnails come from PhotoKit as the
/// picker asks; a full file is written to a temporary file when the person
/// picks it, iCloud's included, and the guest reads it a piece at a time.
///
/// Access is asked for only while Andarium is active, so a sync Android runs
/// in the background never brings up the prompt; until it is granted the
/// library is "unavailable" and empty. Sync generations follow PhotoKit's
/// persistent changes (`PhotoSyncLog`, kept in Application Support).
@MainActor
final class PhotoLibraryBridge: NSObject, PHPhotoLibraryChangeObserver {
    private static let unavailable = "unavailable"
    private let send: (HostServicesMessage) -> Void
    private let isActive: () -> Bool
    private var log: PhotoSyncLog
    private let logFile: URL
    private var observing = false
    /// Files opened for the guest, by handle.
    private var open: [Int: FileHandle] = [:]
    private var openFiles: [Int: URL] = [:]

    init(send: @escaping (HostServicesMessage) -> Void, isActive: @escaping () -> Bool) {
        self.send = send
        self.isActive = isActive
        logFile = AppEntry.supportDirectory().appending(path: "photo-sync.json", directoryHint: .notDirectory)
        log = (try? JSONDecoder().decode(PhotoSyncLog.self, from: Data(contentsOf: logFile))) ?? PhotoSyncLog()
        super.init()
    }

    func stop() {
        if observing { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
        observing = false
        for handle in open.values { try? handle.close() }
        for url in openFiles.values { try? FileManager.default.removeItem(at: url) }
        open = [:]
        openFiles = [:]
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.send(.photosChanged) }
    }

    /// Lends a file of the host's to the guest under `handle`, to read with
    /// `photos.read` and close with `photos.close`, which removes it.
    func lend(_ url: URL, handle: Int) throws -> Int {
        let file = try FileHandle(forReadingFrom: url)
        open[handle] = file
        openFiles[handle] = url
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    func handle(_ request: Int, _ photo: PhotoRequest) {
        if case let .close(handle) = photo {
            try? open.removeValue(forKey: handle)?.close()
            if let url = openFiles.removeValue(forKey: handle) { try? FileManager.default.removeItem(at: url) }
            return
        }
        Task {
            let reply = await answer(request, photo)
            send(.photosReply(request: request, reply))
        }
    }

    private var authorized: Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: true
        default: false
        }
    }

    /// Asks for access the first time, while the person is looking.
    private func ensureAccess() async -> Bool {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined, isActive() {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard authorized else { return false }
        if !observing {
            PHPhotoLibrary.shared().register(self)
            observing = true
        }
        return true
    }

    private func answer(_ request: Int, _ photo: PhotoRequest) async -> PhotoReply {
        switch photo {
        case .info:
            guard await ensureAccess() else { return .info(collection: Self.unavailable, generation: 0) }
            catchUp()
            return .info(collection: log.collection, generation: log.generation)
        case let .media(since, page, size):
            guard await ensureAccess() else {
                return .media(collection: Self.unavailable, generation: 0, next: nil, items: [])
            }
            catchUp()
            return media(since: since, page: page, size: size)
        case let .deleted(since):
            guard authorized else { return .deleted(collection: Self.unavailable, ids: []) }
            catchUp()
            let ids = log.changes(since: since)?.deleted.keys.sorted() ?? []
            return .deleted(collection: log.collection, ids: ids)
        case let .preview(id, width, height, thumbnail):
            guard authorized, let asset = Self.asset(id) else { return .error("no such media") }
            if asset.mediaType == .video, !thumbnail { return .previewIsVideo }
            guard let jpeg = await Self.preview(asset, size: CGSize(width: width, height: height)) else {
                return .error("no preview")
            }
            return .preview(jpeg: jpeg)
        case let .open(id):
            guard authorized, let asset = Self.asset(id), let resource = Self.resource(of: asset) else {
                return .error("no such media")
            }
            let url = FileManager.default.temporaryDirectory
                .appending(path: "photo-\(UUID().uuidString)", directoryHint: .notDirectory)
            do {
                try await Self.write(resource, to: url)
                let file = try FileHandle(forReadingFrom: url)
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                open[request] = file
                openFiles[request] = url
                return .opened(handle: request, size: size, mime: Self.mime(resource))
            } catch {
                try? FileManager.default.removeItem(at: url)
                return .error(error.localizedDescription)
            }
        case let .read(handle, offset, length):
            guard let file = open[handle], offset >= 0, length > 0 else { return .error("not open") }
            do {
                try file.seek(toOffset: UInt64(offset))
                return .data(try file.read(upToCount: min(length, 4 << 20)) ?? Data())
            } catch {
                return .error(error.localizedDescription)
            }
        case .close:
            return .error("unexpected close")
        case .pick:
            // The device's picker answers it (PhotoPickerBridge).
            return .error("unexpected pick")
        }
    }

    /// Records what PhotoKit changed since the last token as a generation; a
    /// token it no longer honours starts a new collection.
    private func catchUp() {
        let library = PHPhotoLibrary.shared()
        guard let data = log.token,
              let token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data)
        else {
            log.restart(token: Self.archive(library.currentChangeToken))
            save()
            return
        }
        do {
            var changed: [String] = []
            var deleted: [String] = []
            var last = token
            for change in try library.fetchPersistentChanges(since: token) {
                let details = try change.changeDetails(for: .asset)
                changed += Array(details.insertedLocalIdentifiers) + Array(details.updatedLocalIdentifiers)
                deleted += Array(details.deletedLocalIdentifiers)
                last = change.changeToken
            }
            log.record(changed: changed, deleted: deleted, token: Self.archive(last))
        } catch {
            log.restart(token: Self.archive(library.currentChangeToken))
        }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(log) else { return }
        try? data.write(to: logFile, options: .atomic)
    }

    private static func archive(_ token: PHPersistentChangeToken) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    /// A page of the whole library newest first, or of what changed since a
    /// generation the log still reaches.
    private func media(since: Int, page: String?, size: Int) -> PhotoReply {
        let offset = Int(page ?? "") ?? 0
        let items: [PhotoItem]
        let total: Int
        if let changes = log.changes(since: since) {
            let ids = changes.changed.keys.sorted()
            total = ids.count
            let slice = Array(ids.dropFirst(offset).prefix(size))
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: slice, options: nil)
            var found: [PhotoItem] = []
            fetched.enumerateObjects { asset, _, _ in
                found.append(Self.item(asset, generation: changes.changed[asset.localIdentifier] ?? self.log.generation))
            }
            items = found
        } else {
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let all = PHAsset.fetchAssets(with: options)
            total = all.count
            var found: [PhotoItem] = []
            if offset < total {
                let range = IndexSet(integersIn: offset..<min(total, offset + size))
                for asset in all.objects(at: range) { found.append(Self.item(asset, generation: log.generation)) }
            }
            items = found
        }
        let next = offset + size < total ? String(offset + size) : nil
        return .media(collection: log.collection, generation: log.generation, next: next, items: items)
    }

    private static func item(_ asset: PHAsset, generation: Int) -> PhotoItem {
        let resource = resource(of: asset)
        return PhotoItem(
            id: asset.localIdentifier,
            takenMilliseconds: Int((asset.creationDate ?? .distantPast).timeIntervalSince1970 * 1000),
            generation: generation,
            mime: resource.map(mime) ?? (asset.mediaType == .video ? "video/quicktime" : "image/jpeg"),
            width: asset.pixelWidth, height: asset.pixelHeight,
            durationMilliseconds: asset.mediaType == .video ? Int(asset.duration * 1000) : 0,
            favorite: asset.isFavorite,
            bytes: resource.flatMap(fileSize) ?? estimatedSize(asset))
    }

    /// The resource's size as Photos records it, which PhotoKit does not
    /// publish; nil where it is not there.
    private static func fileSize(_ resource: PHAssetResource) -> Int? {
        guard resource.responds(to: Selector(("fileSize"))),
              let size = (resource.value(forKey: "fileSize") as? NSNumber)?.intValue, size > 0
        else { return nil }
        return size
    }

    /// A size for an asset whose resource gives none: a few bits a pixel for
    /// a photo, about 10 Mbit/s for a video.
    private static func estimatedSize(_ asset: PHAsset) -> Int {
        if asset.mediaType == .video { return max(1, Int(asset.duration * 1_250_000)) }
        return max(1, asset.pixelWidth * asset.pixelHeight / 3)
    }

    private static func asset(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    /// The asset's current version: the edited rendering when there is one,
    /// the original otherwise, and a Live Photo's still.
    private static func resource(of asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        let order: [PHAssetResourceType] = asset.mediaType == .video
            ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo]
        for type in order {
            if let resource = resources.first(where: { $0.type == type }) { return resource }
        }
        return resources.first
    }

    private static func mime(_ resource: PHAssetResource) -> String {
        UTType(resource.uniformTypeIdentifier)?.preferredMIMEType ?? "application/octet-stream"
    }

    private static func preview(_ asset: PHAsset, size: CGSize) async -> Data? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: size, contentMode: .aspectFill, options: options
            ) { image, _ in
                continuation.resume(returning: image?.jpegData(compressionQuality: 0.85))
            }
        }
    }

    private static func write(_ resource: PHAssetResource, to url: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}
