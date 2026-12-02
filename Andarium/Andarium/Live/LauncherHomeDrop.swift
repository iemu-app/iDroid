// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Every drop on the native Home, whose whole view it covers, so that a drag
/// of its items lands wherever it ends: the item is the one its token names
/// (`LauncherDragToken`), the place is where the drop's location is over
/// (`LauncherHomeModel.hit`).
struct LauncherHomeDrop: DropDelegate {
    let model: LauncherHomeModel

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.text])
    }

    func dropEntered(info: DropInfo) {
        model.dragMoved(to: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        model.dragMoved(to: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        model.dragExited()
    }

    func performDrop(info: DropInfo) -> Bool {
        let target = model.hit(at: info.location)
        model.endDrag()
        guard let provider = info.itemProviders(for: [.text]).first else {
            model.closeFolder()
            return false
        }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            let token = (object as? NSString).map { String($0) }
            Task { @MainActor in model.drop(token, at: target) }
        }
        return true
    }
}
