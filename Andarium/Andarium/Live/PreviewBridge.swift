// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import QuickLook
import UIKit

/// The device's Quick Look for the files Android applications view
/// (`preview`). A file in shared storage is the Files app's own and opens in
/// place, where the person may mark it up and save it back; any other file
/// arrives in pieces first (`previewData`) and opens from a temporary copy,
/// read-only. The guest hears back when the person closes the preview, and
/// closes it itself with `previewDismiss`.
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
        top.present(controller, animated: true)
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
        send(.previewReply(request: done.request, error: nil))
        if let path = done.path {
            if done.edited { changed([path]) }
        } else {
            Self.removeCopy(done.url)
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
        MainActor.assumeIsolated { (open?.url ?? URL(fileURLWithPath: "/")) as NSURL }
    }

    nonisolated func previewController(
        _ controller: QLPreviewController, editingModeFor previewItem: QLPreviewItem
    ) -> QLPreviewItemEditingMode {
        MainActor.assumeIsolated { open?.path == nil ? .disabled : .updateContents }
    }

    nonisolated func previewController(_ controller: QLPreviewController, didUpdateContentsOf previewItem: QLPreviewItem) {
        MainActor.assumeIsolated { open?.edited = true }
    }

    nonisolated func previewControllerDidDismiss(_ controller: QLPreviewController) {
        MainActor.assumeIsolated { finish() }
    }
}
