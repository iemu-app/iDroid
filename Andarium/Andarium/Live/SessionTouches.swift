// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

/// What a touch does besides what the view that takes it does with it, the
/// same for every view of the window (`AndariumWindow` hands each one over as
/// it begins): the open side keys close unless it is on them; one on
/// Android's screen (the guest's display, or a view iOS draws there: a web
/// page, Home) puts away the dock left out over an app and wakes a screen
/// that is off. The launcher's own views over the display (the dock, the
/// cards, its bar, Slide Over's handle, the gesture area) keep the dock, and
/// Andarium's own controls touch nothing of the guest's.
///
/// What reaches Android is the display's to send: its own touches, and a copy
/// of each one on a view iOS draws on Android's screen (`GuestLayer`'s
/// `regionTouchCopy`), which Android's owner of that region drops.
@MainActor
enum SessionTouches {
    enum Place: Equatable {
        /// The open side keys.
        case sideKeys
        /// Android's screen: the display, or the view of one of its regions.
        case screen
        /// The launcher's views over the display.
        case launcher
        /// Andarium's own controls and screens.
        case andarium
    }

    /// Where a touch that begins on `view` (the view UIKit gave it) at
    /// `point`, in the window, lands.
    static func place(of view: UIView?, at point: CGPoint, session: SessionState) -> Place {
        if session.onSideKeys(point) { return .sideKeys }
        switch view.flatMap(GuestMetalView.place(of:)) {
        case .display, .region: return .screen
        case .overlay: return .launcher
        case nil: return .andarium
        }
    }

    static func began(_ touch: UITouch, model: AppModel) {
        let place = place(of: touch.view, at: touch.location(in: nil), session: model.session)
        if place != .sideKeys { model.session.closeSideKeys() }
        guard place == .screen else { return }
        NativeLauncher.current?.screenTouched()
        (model.driver as? LiveRuntime)?.touchBegan()
    }
}
