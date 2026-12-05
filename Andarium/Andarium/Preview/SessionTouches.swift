// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

/// What a touch does besides what the view that takes it does with it, the
/// same for every view of the window (`AndariumWindow`): as on the device,
/// the open side keys close unless it is on them.
@MainActor
enum SessionTouches {
    static func began(_ touch: UITouch, model: AppModel) {
        if !model.session.onSideKeys(touch.location(in: nil)) { model.session.closeSideKeys() }
    }
}
