// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// The application, which passes every touch: those on the device's keyboard
/// too, which is in a window of UIKit's above all of the application's, so no
/// view here ever has one (`KeyboardSwipes`).
final class AndariumApplication: UIApplication {
    override func sendEvent(_ event: UIEvent) {
        guard event.type == .touches, let touches = event.allTouches, let swipes = window?.keyboardSwipes else {
            return super.sendEvent(event)
        }
        swipes.willPass(touches)
        super.sendEvent(event)
        for touch in touches where !(touch.window is AndariumWindow) { swipes.passed(touch, event) }
    }

    private var window: AndariumWindow? {
        for case let scene as UIWindowScene in connectedScenes {
            for case let window as AndariumWindow in scene.windows { return window }
        }
        return nil
    }
}

/// A view that takes the swipes from the bottom edge, where the device's
/// keyboard lies over it as well: once it takes one, it has the rest of the
/// touch as the touches of its own.
@MainActor
protocol KeyboardSwipeTaking: UIView {
    /// `touch` began at `start`, in this view's points, on the keyboard, whose
    /// window is `keyboard`, and is a swipe now. False where the view leaves
    /// it to the keyboard.
    func takeKeyboardSwipe(_ touch: UITouch, from start: CGPoint, at time: TimeInterval, on keyboard: UIWindow) -> Bool
}

/// The swipes from the bottom edge that begin on an iPhone's keyboard. A run
/// defers the system's gestures (`SessionGestureDeferral`), so iOS leaves the
/// first such swipe to the application, but the keyboard has its touch: iOS
/// does nothing with it, and neither would Android. A swipe
/// (`KeyboardEdgeSwipe`) goes to the view that would have it with the keyboard
/// away (`KeyboardSwipeTaking`); any other touch stays the keyboard's alone.
///
/// iPadOS defers nothing while its keyboard is up: the first swipe leaves for
/// its Home Screen, and none is taken here.
@MainActor
final class KeyboardSwipes {
    private unowned let window: AndariumWindow
    private var swipe = KeyboardEdgeSwipe()
    /// The swipe that goes, and the view that took it.
    private var going: (touch: UITouch, view: UIView & KeyboardSwipeTaking)?
    /// Where the keyboard is, in the screen's points; nil while there is none.
    private var frame: CGRect?
    private var observers: [NSObjectProtocol] = []

    init(window: AndariumWindow) {
        self.window = window
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] note in
                let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                let hides = note.name == UIResponder.keyboardWillHideNotification
                MainActor.assumeIsolated { self?.keyboardMoves(to: hides ? nil : end) }
            })
        }
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private func keyboardMoves(to frame: CGRect?) {
        self.frame = frame
        if frame == nil { lose() }
    }

    /// UIKit is about to pass `touches`, every one there is.
    func willPass(_ touches: Set<UITouch>) {
        if let going, !touches.contains(going.touch) { lose() }
    }

    /// The touch of the swipe that goes is told nothing more, not even its
    /// end: the keyboard it is on went away.
    private func lose() {
        guard let (touch, view) = going else { return }
        going = nil
        view.touchesCancelled([touch], with: nil)
    }

    /// A touch on a window that is not the application's own.
    func passed(_ touch: UITouch, _ event: UIEvent) {
        let id = ObjectIdentifier(touch).hashValue
        if let going, going.touch === touch { return follow(touch, event) }
        switch touch.phase {
        case .began:
            guard inFoot(touch) else { return }
            swipe.began(id, at: touch.location(in: window), time: touch.timestamp,
                        alone: going == nil && event.allTouches?.count == 1)
        case .moved:
            guard let start = swipe.moved(id, to: touch.location(in: window), time: touch.timestamp),
                  let keyboard = touch.window,
                  let view = window.hitTest(start.point, with: nil) as? UIView & KeyboardSwipeTaking,
                  view.takeKeyboardSwipe(touch, from: view.convert(start.point, from: window), at: start.time,
                                         on: keyboard)
            else { return }
            going = (touch, view)
            window.edgeSwipeBegan(touch, y: Double(start.point.y))
            follow(touch, event)
        case .ended, .cancelled:
            swipe.ended(id)
        default:
            break
        }
    }

    private func follow(_ touch: UITouch, _ event: UIEvent) {
        guard let view = going?.view else { return }
        window.trackEdgeSwipe(touch)
        switch touch.phase {
        case .moved: view.touchesMoved([touch], with: event)
        case .ended, .cancelled:
            // The view may put the keyboard away as it ends.
            going = nil
            if touch.phase == .ended {
                view.touchesEnded([touch], with: event)
            } else {
                view.touchesCancelled([touch], with: event)
            }
        default: break
        }
    }

    /// Whether a touch is at the foot of a keyboard that stands on the
    /// screen's bottom edge. One that floats has its handle at its foot.
    private func inFoot(_ touch: UITouch) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let frame, let screen = window.windowScene?.screen else { return false }
        let bounds = screen.coordinateSpace.bounds
        guard frame.width >= bounds.width * 0.9, frame.maxY >= bounds.maxY - 1 else { return false }
        let point = window.convert(touch.location(in: window), to: screen.coordinateSpace)
        return KeyboardEdgeSwipe.inFoot(y: Double(point.y - bounds.minY), height: Double(bounds.height),
                                        inset: Double(window.safeAreaInsets.bottom))
    }
}
