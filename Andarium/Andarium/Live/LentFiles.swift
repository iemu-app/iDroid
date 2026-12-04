// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// Temporary files the device lends the guest under a handle: what the person
/// picked in the device's picker and what its camera recorded. The guest
/// reads one a piece at a time (`photos.read`) and closes it
/// (`photos.close`), which removes it, as the connection's end does.
@MainActor
final class LentFiles {
    private let send: (HostServicesMessage) -> Void
    private var open: [Int: FileHandle] = [:]
    private var files: [Int: URL] = [:]

    init(send: @escaping (HostServicesMessage) -> Void) {
        self.send = send
    }

    func stop() {
        for handle in open.values { try? handle.close() }
        for url in files.values { try? FileManager.default.removeItem(at: url) }
        open = [:]
        files = [:]
    }

    /// Lends `url` under `handle` and returns its size.
    func lend(_ url: URL, handle: Int) throws -> Int {
        let file = try FileHandle(forReadingFrom: url)
        open[handle] = file
        files[handle] = url
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    func handle(_ request: Int, _ photo: PhotoRequest) {
        switch photo {
        case let .close(handle):
            try? open.removeValue(forKey: handle)?.close()
            if let url = files.removeValue(forKey: handle) { try? FileManager.default.removeItem(at: url) }
        case let .read(handle, offset, length):
            send(.photosReply(request: request, read(handle, offset: offset, length: length)))
        case .pick:
            // The device's picker answers it (PhotoPickerBridge).
            send(.photosReply(request: request, .error("unexpected pick")))
        }
    }

    private func read(_ handle: Int, offset: Int, length: Int) -> PhotoReply {
        guard let file = open[handle], offset >= 0, length > 0 else { return .error("not open") }
        do {
            try file.seek(toOffset: UInt64(offset))
            return .data(try file.read(upToCount: min(length, 4 << 20)) ?? Data())
        } catch {
            return .error(error.localizedDescription)
        }
    }
}
