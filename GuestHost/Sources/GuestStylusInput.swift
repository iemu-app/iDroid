// SPDX-License-Identifier: GPL-2.0-or-later

import GuestHostCore
import UIKit

/// Where the Apple Pencil of a guest view ends up. The hosting application
/// implements it: it decides whether the guest has a stylus and passes the
/// reports to the runtime.
@MainActor
protocol GuestStylusSink: AnyObject {
    /// A pencil touched or hovered over the view while the guest is in front
    /// and the pencil is not yet its stylus: the person is using a pencil.
    func stylusUsed()
    func stylus(_ report: StylusReport)
}

/// What a guest view does with an Apple Pencil, between UIKit's events and a
/// `GuestStylusSink`: the touches of its tip, its hover over the view (on an
/// iPad that sees it), and its squeeze and double tap
/// (`GuestStylusTracker`).
///
/// The pencil is the guest's stylus while the guest is in front and has
/// registered it (`isActive`, `routes`). Otherwise its touches stay the
/// view's, as a finger's, and its use is reported to the sink. A touch is the
/// stylus's or a finger's from its beginning to its end, whatever the routing
/// does meanwhile, and losing either takes the pen out of range. The squeeze
/// holds the primary button and a double tap clicks the secondary one, unless
/// the person set the pencil's action to nothing.
@MainActor
final class GuestStylusInput: NSObject, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
    weak var sink: (any GuestStylusSink)?

    private var tracker = GuestStylusTracker()
    /// The pencil touch that is the stylus's.
    private var penTouch: ObjectIdentifier?
    private weak var view: UIView?
    private var mapping: (() -> GuestPointerMapping?)?
    private var hoverRecognizer: UIHoverGestureRecognizer?
    private var pencilInteraction: UIPencilInteraction?

    /// The guest runs and is in front.
    var isActive = false {
        didSet { if isActive != oldValue, !isActive { end() } }
    }

    /// The guest has registered its stylus.
    var routes = false {
        didSet { if routes != oldValue, !routes { end() } }
    }

    private var takesPencil: Bool { isActive && routes }

    // MARK: The view

    /// Takes the pencil of `view`, whose display `mapping` places; a view that
    /// had it before lets go.
    func attach(to view: UIView, mapping: @escaping () -> GuestPointerMapping?) {
        guard self.view !== view else { return }
        if let old = self.view { detach(from: old) }
        self.view = view
        self.mapping = mapping
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        // Only a pencil: a pointer's hover is the mouse's.
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        hover.cancelsTouchesInView = false
        hover.delegate = self
        view.addGestureRecognizer(hover)
        hoverRecognizer = hover
        let interaction = UIPencilInteraction()
        interaction.delegate = self
        view.addInteraction(interaction)
        pencilInteraction = interaction
    }

    /// `view` no longer has the pencil, if it had it: the pen goes out of
    /// range.
    func detach(from view: UIView) {
        guard self.view === view else { return }
        end()
        if let hoverRecognizer { view.removeGestureRecognizer(hoverRecognizer) }
        if let pencilInteraction { view.removeInteraction(pencilInteraction) }
        hoverRecognizer = nil
        pencilInteraction = nil
        self.view = nil
        mapping = nil
    }

    /// The touches of one phase of the view's; returns those that are not the
    /// stylus's.
    func take(
        _ touches: Set<UITouch>, _ phase: GuestStylusTracker.Phase, event: UIEvent?, in view: UIView
    ) -> Set<UITouch> {
        guard self.view === view else { return touches }
        var others = touches
        for touch in touches where touch.type == .pencil {
            let identity = ObjectIdentifier(touch)
            if phase == .began {
                if isActive, !routes { sink?.stylusUsed() }
                guard takesPencil, penTouch == nil else { continue }
                penTouch = identity
            } else {
                guard penTouch == identity else { continue }
                if phase == .ended || phase == .cancelled { penTouch = nil }
            }
            others.remove(touch)
            let samples = phase == .cancelled ? [] : self.samples(of: touch, phase, event: event, in: view)
            send(tracker.touch(phase, samples: samples))
        }
        return others
    }

    /// The view's touches were taken away from it (it left its window, the
    /// display changed): the pen goes out of range.
    func cancel(in view: UIView) {
        guard self.view === view else { return }
        end()
    }

    private func end() {
        penTouch = nil
        send(tracker.leave())
        tracker.reset()
    }

    private func samples(
        of touch: UITouch, _ phase: GuestStylusTracker.Phase, event: UIEvent?, in view: UIView
    ) -> [StylusSample] {
        guard let mapping = mapping?() else { return [] }
        let coalesced = phase == .moved ? event?.coalescedTouches(for: touch) ?? [] : []
        return (coalesced.isEmpty ? [touch] : coalesced).compactMap { sample in
            guard let position = mapping.position(of: sample.preciseLocation(in: view)) else { return nil }
            let maximum = sample.maximumPossibleForce
            return StylusSample(
                position: position, amount: maximum > 0 ? Double(sample.force / maximum) : 0,
                altitude: Double(sample.altitudeAngle), azimuth: Double(sample.azimuthAngle(in: view)))
        }
    }

    private func send(_ reports: [StylusReport]) {
        for report in reports { sink?.stylus(report) }
    }

    // MARK: Hover

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard let view else { return }
        switch recognizer.state {
        case .began, .changed:
            // A pointer hovers at no height.
            guard recognizer.zOffset > 0 else { return }
            if isActive, !routes { sink?.stylusUsed() }
            guard takesPencil else { return }
            let sample = mapping?()?.position(of: recognizer.location(in: view)).map {
                StylusSample(
                    position: $0, amount: Double(recognizer.zOffset), altitude: Double(recognizer.altitudeAngle),
                    azimuth: Double(recognizer.azimuthAngle(in: view)))
            }
            send(tracker.hover(sample))
        case .ended, .cancelled, .failed:
            guard takesPencil else { return }
            send(tracker.hover(nil))
        default:
            break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    // MARK: Squeeze and double tap

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard takesPencil, UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
        switch squeeze.phase {
        case .began, .changed:
            send(tracker.setButtons(StylusButtons.primary))
        default:
            send(tracker.setButtons(0))
        }
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard takesPencil, UIPencilInteraction.preferredTapAction != .ignore else { return }
        send(tracker.click(StylusButtons.secondary))
    }
}
