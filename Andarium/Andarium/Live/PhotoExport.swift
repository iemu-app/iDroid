// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Photos
import UIKit

/// Moves the photos and videos Android saves in shared storage's media
/// folders (`SharedMedia`) to the device's photo library: each is added to
/// the library, then removed from shared storage, and the guest's media index
/// is told. The guest's writes reach the folder through darwinfs, which file
/// coordination does not see, so the folders are looked at every few seconds
/// while the guest runs. A file the library refuses stays where it is.
@MainActor
final class PhotoExport {
    private static let interval: TimeInterval = 5

    private let root: URL
    private let removed: @MainActor ([String]) -> Void
    private var timer: Timer?
    private var busy = false
    /// Files the library refused, with the modification it refused.
    private var refused: [String: Date] = [:]

    init(root: URL, removed: @escaping @MainActor ([String]) -> Void) {
        self.root = root
        self.removed = removed
    }

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.look() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func look() {
        guard !busy, timer != nil else { return }
        let root = self.root
        let refused = self.refused
        busy = true
        Task {
            defer { busy = false }
            let files = await Task.detached(priority: .utility) {
                SharedMedia.resting(in: root, now: Date()).filter { refused[$0.path] != $0.modified }
            }.value
            guard !files.isEmpty, await Self.mayAdd() else { return }
            var moved: [String] = []
            for file in files {
                do {
                    try await Self.add(file)
                    try FileManager.default.removeItem(at: file.url)
                    moved.append(file.path)
                } catch {
                    self.refused[file.path] = file.modified
                    print("Andarium: \(file.path) stays in shared storage: \(error.localizedDescription)")
                }
            }
            if !moved.isEmpty { removed(moved) }
        }
    }

    /// Whether the library takes new items; the person is asked the first
    /// time, while Andarium is in front.
    private static func mayAdd() async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            return true
        case .notDetermined:
            guard UIApplication.shared.applicationState == .active else { return false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return status == .authorized || status == .limited
        default:
            return false
        }
    }

    private static func add(_ file: SharedMedia.File) async throws {
        let url = file.url
        let video = file.video
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = url.lastPathComponent
            PHAssetCreationRequest.forAsset().addResource(with: video ? .video : .photo, fileURL: url, options: options)
        }
    }
}
