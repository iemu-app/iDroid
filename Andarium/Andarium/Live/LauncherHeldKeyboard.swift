// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

/// The device's keyboard while a swipe that began on it goes
/// (`KeyboardSwipes`). UIKit tells a touch nothing more once the keyboard it
/// is on goes away, so the keyboard stays until the finger lifts, unseen, and
/// a picture of it moves in its place: over the app at first, then in the
/// app's card, as iOS's app switcher shows it. Then it is there again, or it
/// is put away.
@MainActor
final class LauncherHeldKeyboard {
    private weak var window: UIWindow?
    /// As large as the keyboard's window, clear above the keyboard.
    private let picture: UIView

    /// Holds the keyboard in `window`, which `touch` is on, its picture under
    /// everything in `overlay`; nil where there is no picture of it. The
    /// touch says where the window is: it is in a scene of UIKit's, and
    /// converts to no other's coordinates.
    init?(_ window: UIWindow, of touch: UITouch, under overlay: UIView) {
        guard let picture = window.snapshotView(afterScreenUpdates: false) else { return nil }
        self.window = window
        self.picture = picture
        let there = touch.location(in: window), here = touch.location(in: overlay)
        picture.frame = CGRect(origin: CGPoint(x: here.x - there.x, y: here.y - there.y), size: window.bounds.size)
        picture.isUserInteractionEnabled = false
        overlay.insertSubview(picture, at: 0)
        window.alpha = 0
    }

    /// The picture goes into `content`, which has the overlay's coordinates.
    func join(_ content: UIView) {
        content.addSubview(picture)
    }

    /// The app is back as it was, and the keyboard over it.
    func giveBack() {
        window?.alpha = 1
        picture.removeFromSuperview()
    }

    /// How its picture goes once the keyboard is put away.
    enum Leaving {
        /// With the card it is in.
        case withCard
        /// Out of a card that stays.
        case fading
        /// Off the foot of the screen.
        case sliding
    }

    /// Whoever types in `view`'s window stops, and the keyboard is gone at
    /// once, its picture `leaving` as the app does. One in no card slides.
    func putAway(from view: UIView, leaving: Leaving) {
        UIView.performWithoutAnimation { _ = view.window?.endEditing(true) }
        window?.alpha = 1
        let picture = picture
        let leaving = picture.superview === view ? .sliding : leaving
        guard leaving != .withCard else { return }
        UIView.animate(withDuration: 0.25, delay: 0, options: .curveEaseIn) {
            if leaving == .fading {
                picture.alpha = 0
            } else {
                picture.transform = CGAffineTransform(translationX: 0, y: picture.bounds.height / 2)
            }
        } completion: { _ in picture.removeFromSuperview() }
    }
}
