// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// What the dock floating over the app in front asks of the launcher for an
/// app dragged out of it (`NativeLauncher`).
@MainActor
protocol LauncherDockDropping: AnyObject {
    /// Where a dragged app can go, in `view`'s points; nil where nothing
    /// comes of a drag.
    func dockDrop(in view: UIView) -> LauncherDockDrop?
    /// The app was let go at `target`, or VoiceOver sent it there.
    func dockDrop(_ app: LauncherApp, at target: LauncherDockDrop.Target)
}

extension NativeLauncher: LauncherDockDropping {}

/// What the floating dock keeps of its apps' icons: their frames in the
/// bar's own space (`LauncherFloatingDock.space`), for the app a long press
/// lifts, and where VoiceOver's actions send an app.
final class LauncherFloatingIcons {
    var frames: [LauncherAppKey: CGRect] = [:]
    var drop: (LauncherApp, LauncherDockDrop.Target) -> Void = { _, _ in }
}

/// What VoiceOver offers on an app of the dock floating over the app in
/// front, as a drag does: the two sides of Android's split screen, and Slide
/// Over at its panel's side.
struct LauncherDockActions: Equatable {
    /// The split screen's axis, while the guest opens an app in it.
    var split: LauncherSplitAxis?
    var slideOver = false

    init(_ drop: LauncherDockDrop? = nil) {
        split = drop?.splits == true ? drop?.axis : nil
        slideOver = drop?.slideOver ?? false
    }

    static func name(_ position: LauncherSplitPosition, on axis: LauncherSplitAxis) -> String {
        switch (axis, position) {
        case (.leftRight, .first): String(localized: "Split Screen on the Left")
        case (.leftRight, .second): String(localized: "Split Screen on the Right")
        case (.topBottom, .first): String(localized: "Split Screen at the Top")
        case (.topBottom, .second): String(localized: "Split Screen at the Bottom")
        }
    }
}

/// An app lifted out of the dock floating over the app in front: its icon,
/// a little larger, follows the finger above the dock, and below the dock
/// the place it would go if let go shows (`LauncherDockDrop`): the side of
/// Android's split screen it takes, or Slide Over's panel. Neither takes a
/// touch. Let go there, the icon goes into the place, which fades as Android
/// shows the app; anywhere else it goes back into the dock.
final class LauncherDockDragView: UIView {
    /// How long a finger holds an icon of the dock before it lifts.
    static let liftDelay: TimeInterval = 0.4
    private static let liftScale: CGFloat = 1.2
    private static let platterCorner: CGFloat = 24
    private static let platterIcon: CGFloat = 72

    let app: LauncherApp
    private let drop: LauncherDockDrop
    /// The icon's frame in the dock, in this view's points.
    private let origin: CGRect
    private let lifted = UIImageView()
    /// The place shown, behind the dock.
    private let platter = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let platterIcon = UIImageView()
    private(set) var target = LauncherDockDrop.Target.none

    /// Over all of `host`, the dock's view; the place shown goes under `dock`.
    init(app: LauncherApp, icon: UIImage?, from origin: CGRect, drop: LauncherDockDrop, host: UIView, dock: UIView) {
        self.app = app
        self.drop = drop
        self.origin = origin
        super.init(frame: host.bounds)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        let scale = host.traitCollection.displayScale
        lifted.image = Self.render(app, icon: icon, size: origin.width, scale: scale)
        lifted.bounds = CGRect(origin: .zero, size: origin.size)
        lifted.center = CGPoint(x: origin.midX, y: origin.midY)
        lifted.layer.shadowColor = UIColor.black.cgColor
        lifted.layer.shadowOpacity = 0.3
        lifted.layer.shadowRadius = 12
        lifted.layer.shadowOffset = CGSize(width: 0, height: 6)
        addSubview(lifted)
        platter.isUserInteractionEnabled = false
        platter.accessibilityElementsHidden = true
        platter.layer.cornerRadius = Self.platterCorner
        platter.layer.cornerCurve = .continuous
        platter.layer.borderWidth = 1
        platter.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        platter.clipsToBounds = true
        platter.alpha = 0
        platterIcon.image = Self.render(app, icon: icon, size: Self.platterIcon, scale: scale)
        platterIcon.bounds = CGRect(x: 0, y: 0, width: Self.platterIcon, height: Self.platterIcon)
        platter.contentView.addSubview(platterIcon)
        host.insertSubview(platter, belowSubview: dock)
        host.addSubview(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The app's icon as the dock draws it.
    private static func render(_ app: LauncherApp, icon: UIImage?, size: CGFloat, scale: CGFloat) -> UIImage? {
        let renderer = ImageRenderer(content: LauncherIconImage(image: icon, app: app, size: size))
        renderer.scale = max(scale, 1)
        return renderer.uiImage
    }

    /// The icon comes up out of the dock under the finger.
    func lift(to point: CGPoint) {
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.75, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState]) {
            self.lifted.center = point
            self.lifted.transform = CGAffineTransform(scaleX: Self.liftScale, y: Self.liftScale)
        }
        show(drop.target(at: point))
    }

    /// The icon follows the finger; what a drop there does shows. The target
    /// a drop there has.
    @discardableResult
    func move(to point: CGPoint) -> LauncherDockDrop.Target {
        lifted.center = point
        show(drop.target(at: point))
        return target
    }

    private func show(_ next: LauncherDockDrop.Target) {
        guard next != target else { return }
        let shown = target != .none
        target = next
        guard let frame = drop.preview(of: next) else {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState]) {
                self.platter.alpha = 0
                self.platter.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
            }
            return
        }
        let place = {
            self.platter.bounds = CGRect(origin: .zero, size: frame.size)
            self.platter.center = CGPoint(x: frame.midX, y: frame.midY)
            self.platterIcon.center = CGPoint(x: frame.width / 2, y: frame.height / 2)
        }
        if !shown {
            // From nothing it grows in where it is.
            platter.transform = .identity
            place()
            platter.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
        }
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState]) {
            if shown { place() }
            self.platter.alpha = 1
            self.platter.transform = .identity
        }
    }

    /// The finger let go with `target`: the icon goes into the place shown,
    /// which fades as Android shows the app there, or with none back into
    /// the dock; then both go.
    func land(_ target: LauncherDockDrop.Target) {
        if target != .none, let frame = drop.preview(of: target) {
            let small = Self.platterIcon / max(origin.width, 1)
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState]) {
                self.lifted.center = CGPoint(x: frame.midX, y: frame.midY)
                self.lifted.transform = CGAffineTransform(scaleX: small, y: small)
                self.lifted.alpha = 0
            }
            UIView.animate(withDuration: 0.35, delay: 0.3, options: [.beginFromCurrentState, .curveEaseIn]) {
                self.platter.alpha = 0
            } completion: { _ in self.remove() }
            return
        }
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState]) {
            self.lifted.transform = .identity
            self.lifted.center = CGPoint(x: self.origin.midX, y: self.origin.midY)
            self.platter.alpha = 0
        } completion: { _ in
            UIView.animate(withDuration: 0.12) { self.lifted.alpha = 0 } completion: { _ in self.remove() }
        }
    }

    private func remove() {
        platter.removeFromSuperview()
        removeFromSuperview()
    }
}
