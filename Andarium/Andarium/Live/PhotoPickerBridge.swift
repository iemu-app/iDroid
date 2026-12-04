// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// The device's photo picker for an Android application that asks for photos
/// or videos (`photos.pick`). The picker needs no access to the library: what
/// the person picks is copied out in the most compatible form (JPEG and H.264
/// rather than HEIC and HEVC) and lent to the guest (`LentFiles`), which
/// reads it with `photos.read` and closes it with `photos.close`. Cancelling
/// picks nothing.
@MainActor
final class PhotoPickerBridge: NSObject, PHPickerViewControllerDelegate {
    private let send: (HostServicesMessage) -> Void
    private let lend: (URL, Int) throws -> Int
    private var request: Int?
    private weak var picker: PHPickerViewController?
    /// Handles of picked files, apart from the request numbers the photo
    /// bridge lends opened items under.
    private var nextHandle = 1 << 40

    init(send: @escaping (HostServicesMessage) -> Void, lend: @escaping (URL, Int) throws -> Int) {
        self.send = send
        self.lend = lend
    }

    func pick(_ request: Int, maximum: Int, filter: PhotoPickFilter) {
        guard self.request == nil, let top = BugReportSharing.topViewController() else {
            send(.photosReply(request: request, .error("busy")))
            return
        }
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = max(0, maximum)
        configuration.preferredAssetRepresentationMode = .compatible
        configuration.selection = .ordered
        switch filter {
        case .images: configuration.filter = .images
        case .videos: configuration.filter = .videos
        case .any: configuration.filter = .any(of: [.images, .videos])
        }
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        self.request = request
        self.picker = picker
        top.present(picker, animated: true)
        HostScreens.opened(picker, as: .photos)
    }

    /// The guest left before the person picked (`request`, or nil when the
    /// whole guest went away): close the picker, unanswered.
    func dismiss(_ request: Int? = nil) {
        guard self.request != nil, request == nil || request == self.request else { return }
        self.request = nil
        picker?.dismiss(animated: true)
        picker = nil
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let providers = results.map(\.itemProvider)
        Task { @MainActor in
            picker.dismiss(animated: true)
            guard let request = self.request else { return }
            self.request = nil
            self.picker = nil
            var files: [PickedPhoto] = []
            for provider in providers {
                guard let copied = await Self.copy(provider) else { continue }
                let handle = nextHandle
                nextHandle += 1
                do {
                    let size = try lend(copied.url, handle)
                    files.append(PickedPhoto(handle: handle, size: size, mime: copied.mime, name: copied.name))
                } catch {
                    try? FileManager.default.removeItem(at: copied.url)
                }
            }
            send(.photosReply(request: request, .picked(files)))
        }
    }

    private struct Copied: Sendable {
        var url: URL
        var mime: String
        var name: String
    }

    /// The item's file, copied out of the provider's temporary one before the
    /// provider removes it (closing the lent file removes the copy), with the
    /// type it was copied as and the name the guest shows.
    private nonisolated static func copy(_ provider: NSItemProvider) async -> Copied? {
        guard let identifier = provider.registeredTypeIdentifiers.first(where: { identifier in
            UTType(identifier).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false
        }), let type = UTType(identifier) else { return nil }
        let stem = provider.suggestedName.map { $0.replacingOccurrences(of: "/", with: "_") } ?? "IMG"
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: identifier) { source, _ in
                guard let source else { return continuation.resume(returning: nil) }
                let suffix = type.preferredFilenameExtension ?? source.pathExtension
                let url = FileManager.default.temporaryDirectory
                    .appending(path: "pick-\(UUID().uuidString).\(suffix)", directoryHint: .notDirectory)
                do {
                    try FileManager.default.copyItem(at: source, to: url)
                    continuation.resume(returning: Copied(
                        url: url, mime: type.preferredMIMEType ?? "application/octet-stream",
                        name: stem + "." + suffix))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
