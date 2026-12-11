// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// Watches the shared storage folder for what the Files app and other
/// applications change in it, through file coordination, and reports the
/// changed paths relative to it, half a second's worth at a time. The guest's
/// own writes go through darwinfs without coordination and never come back
/// here.
nonisolated final class SharedStorageWatcher: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "andarium-shared-storage"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private let root: URL
    private let changed: @Sendable ([String]) -> Void
    private let lock = NSLock()
    private var pending: Set<String> = []
    private var scheduled = false

    init(root: URL, changed: @escaping @Sendable ([String]) -> Void) {
        self.root = root
        presentedItemURL = root
        self.changed = changed
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    func stop() {
        NSFileCoordinator.removeFilePresenter(self)
    }

    private func note(_ url: URL) {
        guard let path = SharedStoragePath.relative(url, to: root) else { return }
        let flush = lock.withLock { () -> Bool in
            pending.insert(path)
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        guard flush else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [self] in
            let paths = lock.withLock { () -> [String] in
                scheduled = false
                defer { pending.removeAll() }
                return pending.sorted()
            }
            if !paths.isEmpty { changed(paths) }
        }
    }

    func presentedSubitemDidChange(at url: URL) { note(url) }
    func presentedSubitemDidAppear(at url: URL) { note(url) }

    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) {
        note(oldURL)
        note(newURL)
    }

    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping @Sendable (Error?) -> Void) {
        note(url)
        completionHandler(nil)
    }
}

/// Tells the guest's mount of shared storage which paths the device's other
/// applications changed, so that it drops what it holds of them at once
/// (`shared_storage_changed`); Android is asked to index them only after.
nonisolated func reportSharedStorageChanges(_ paths: [String]) {
    guard !paths.isEmpty else { return }
    let copies = paths.map { strdup($0) }
    defer { copies.forEach { free($0) } }
    let arguments = copies.map { UnsafePointer<CChar>($0) }
    let result = arguments.withUnsafeBufferPointer {
        kernarium_runtime_loader_shared_storage_changed($0.baseAddress, UInt32(clamping: $0.count))
    }
    if result != 0, result != -ENODEV {
        print("Andarium: the guest did not take the shared storage changes (\(result))")
    }
}
