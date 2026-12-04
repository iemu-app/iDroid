// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import QuickLook
import Synchronization
import UIKit

/// The device's Quick Look for the files Android applications view
/// (`preview`). A file in shared storage is the Files app's own and opens in
/// place, where the person may mark it up and save it back; any other file
/// arrives in pieces first (`previewData`) and opens from a temporary copy,
/// read-only. The guest hears back when the person closes the preview, and
/// closes it itself with `previewDismiss`.
///
/// Quick Look calls its data source and delegate on threads of its own, and
/// saves an edit after the person taps Done, possibly after the preview has
/// gone: what it asks for is kept apart (`shown`), and the rest runs on the
/// main actor.
@MainActor
final class PreviewBridge: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
    /// The most a file sent in pieces may hold.
    private static let largest = 8 << 30

    private let send: (HostServicesMessage) -> Void
    private let changed: ([String]) -> Void
    private var sharedStorage: URL?
    /// Files arriving in pieces, by the guest's id.
    private var arriving: [Int: (url: URL, handle: FileHandle)] = [:]
    private var open: Open?
    /// The file shown and its path in shared storage, nil when it is a
    /// temporary copy, for Quick Look's own threads.
    private nonisolated let shown = Mutex<(url: URL, path: String?)?>(nil)

    private struct Open {
        var request: Int
        var url: URL
        /// The path in shared storage, or nil for a temporary copy.
        var path: String?
        weak var controller: QLPreviewController?
        var edited = false
    }

    init(send: @escaping (HostServicesMessage) -> Void, changed: @escaping ([String]) -> Void) {
        self.send = send
        self.changed = changed
    }

    func use(sharedStorage: URL?) {
        self.sharedStorage = sharedStorage
    }

    func receive(id: Int, offset: Int, data: Data) {
        do {
            var entry = arriving[id]
            if entry == nil {
                guard offset == 0 else { return }
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "preview-\(UUID().uuidString)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appending(path: "pending", directoryHint: .notDirectory)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                entry = (url, try FileHandle(forWritingTo: url))
                arriving[id] = entry
            }
            guard let entry, offset + data.count <= Self.largest else { throw CocoaError(.fileWriteOutOfSpace) }
            try entry.handle.seek(toOffset: UInt64(offset))
            try entry.handle.write(contentsOf: data)
        } catch {
            discard(id)
        }
    }

    func preview(_ request: Int, _ preview: HostServicesMessage.Preview) {
        var url: URL?
        if let path = preview.path {
            url = sharedStorage.flatMap { SharedStoragePath.file(path, in: $0) }
        } else if let id = preview.id, let entry = arriving.removeValue(forKey: id) {
            try? entry.handle.close()
            // Quick Look tells a file's kind by its name.
            let named = entry.url.deletingLastPathComponent().appending(
                path: Self.safeName(preview.name), directoryHint: .notDirectory)
            if (try? FileManager.default.moveItem(at: entry.url, to: named)) != nil { url = named }
        }
        guard let url, open == nil, QLPreviewController.canPreview(url as NSURL),
              let top = BugReportSharing.topViewController()
        else {
            if let url, preview.path == nil { Self.removeCopy(url) }
            send(.previewReply(request: request, error: "unsupported"))
            return
        }
        let controller = QLPreviewController()
        controller.dataSource = self
        controller.delegate = self
        open = Open(request: request, url: url, path: preview.path, controller: controller)
        shown.withLock { $0 = (url, preview.path) }
        top.present(controller, animated: true)
        HostScreens.opened(controller, as: .quickLook)
    }

    /// The guest left first: close the preview; its answer then goes unheard.
    func dismiss(_ request: Int) {
        guard let open, open.request == request else { return }
        open.controller?.dismiss(animated: true) { [weak self] in self?.finish() }
    }

    /// The guest went away: drop what was arriving.
    func reset() {
        for id in Array(arriving.keys) { discard(id) }
        if let controller = open?.controller { controller.dismiss(animated: false) }
        finish()
    }

    private func finish() {
        guard let done = open else { return }
        open = nil
        shown.withLock { $0 = nil }
        send(.previewReply(request: done.request, error: nil))
        if let path = done.path {
            if done.edited { changed([path]) }
        } else {
            Self.removeCopy(done.url)
        }
    }

    /// Quick Look saved the person's edit of the file at `path`: the guest
    /// hears of it when the preview closes, or now when it already has.
    private func saved(_ path: String) {
        if open?.path == path {
            open?.edited = true
        } else {
            changed([path])
        }
    }

    private func discard(_ id: Int) {
        guard let entry = arriving.removeValue(forKey: id) else { return }
        try? entry.handle.close()
        Self.removeCopy(entry.url)
    }

    private static func removeCopy(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private static func safeName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_")
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "file" + cleaned : cleaned
    }

    // MARK: Quick Look

    nonisolated func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    nonisolated func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        (shown.withLock { $0?.url } ?? URL(fileURLWithPath: "/")) as NSURL
    }

    nonisolated func previewController(
        _ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem
    ) -> QLPreviewItemEditingMode {
        shown.withLock { $0?.path } == nil ? .disabled : .updateContents
    }

    nonisolated func previewController(_ controller: QLPreviewController, didUpdateContentsOf previewItem: QLPreviewItem) {
        guard let path = shown.withLock({ $0?.path }) else { return }
        Task { @MainActor [weak self] in self?.saved(path) }
    }

    /// Quick Look could not write the edit over the file (another kind of
    /// file, or the write failed) and kept it at `modifiedContentsURL`, which
    /// it removes afterwards: it replaces the file now.
    nonisolated func previewController(
        _ controller: QLPreviewController, didSaveEditedCopyOf previewItem: QLPreviewItem,
        at modifiedContentsURL: URL
    ) {
        guard let item = shown.withLock({ $0 }), let path = item.path else { return }
        do {
            _ = try FileManager.default.replaceItemAt(item.url, withItemAt: modifiedContentsURL,
                                                       options: .usingNewMetadataOnly)
        } catch {
            print("Andarium: the edited \(path) was not saved: \(error)")
            return
        }
        Task { @MainActor [weak self] in self?.saved(path) }
    }

    nonisolated func previewControllerDidDismiss(_ controller: QLPreviewController) {
        Task { @MainActor [weak self] in self?.finish() }
    }
}
