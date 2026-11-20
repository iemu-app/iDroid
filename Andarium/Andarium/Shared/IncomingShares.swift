// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// Shares the device's share extension hands Andarium by URL
/// (`ShareInbox.scheme`), waiting until a guest can take them.
@MainActor
final class IncomingShares {
    static let shared = IncomingShares()

    private var folders: [String] = []
    /// Called when a share arrives.
    var arrived: (() -> Void)?

    func received(_ url: URL) {
        guard let folder = ShareInbox.folder(of: url) else { return }
        folders.append(folder)
        arrived?()
    }

    /// The shares waiting, oldest first; they are the caller's now.
    func take() -> [String] {
        defer { folders.removeAll() }
        return folders
    }
}
