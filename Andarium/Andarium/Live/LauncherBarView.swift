// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// The navigation bar of a large screen (`LauncherBar`), over the bottom of
/// the guest's display: SystemUI draws none there and iDroidLauncher's
/// window gives Android its insets and leaves it to the host. In three-button
/// navigation it is Back, Home and Recents, which take the bar's touches; in
/// gesture navigation it is the pill, and the gesture bar takes the touches
/// (`LauncherOverlayView`); in PC mode it is the taskbar
/// (`LauncherTaskbarView`).
final class LauncherBarView: UIView {
    private weak var launcher: NativeLauncher?
    private let back = UIButton(type: .system)
    private let home = UIButton(type: .system)
    private let recents = UIButton(type: .system)
    private let pill = UIView()
    private var taskbar: LauncherTaskbarView?

    var bar: LauncherBar? {
        didSet { if bar != oldValue { update() } }
    }

    /// The cards are under the bar: it is light on their dark backdrop.
    var overCards = false {
        didSet { if overCards != oldValue { update() } }
    }

    /// Whether the bar takes the touches on it: the buttons and the taskbar
    /// do, the pill leaves them to the gesture bar.
    var takesTouches: Bool { bar?.kind == .buttons || bar?.kind == .taskbar }

    init(launcher: NativeLauncher) {
        self.launcher = launcher
        super.init(frame: .zero)
        backgroundColor = .clear
        let symbols = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        for (button, title, action) in [
            (back, String(localized: "Back"), #selector(goBack)),
            (home, String(localized: "Home"), #selector(goHome)),
            (recents, String(localized: "Recent Apps"), #selector(showRecents)),
        ] {
            button.setPreferredSymbolConfiguration(symbols, forImageIn: .normal)
            button.accessibilityLabel = title
            button.addTarget(self, action: action, for: .primaryActionTriggered)
            addSubview(button)
        }
        home.setImage(UIImage(systemName: "circle"), for: .normal)
        recents.setImage(UIImage(systemName: "square"), for: .normal)
        pill.layer.cornerRadius = 2
        pill.isUserInteractionEnabled = false
        addSubview(pill)
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func update() {
        let buttons = bar?.kind == .buttons
        let light = bar?.dark != true || overCards
        let color: UIColor = light ? .white : UIColor(white: 0.24, alpha: 1)
        for button in [back, home, recents] {
            button.isHidden = !buttons
            button.tintColor = color
            // Light buttons stay legible over an application as light as they are.
            button.layer.shadowColor = UIColor.black.cgColor
            button.layer.shadowOffset = .zero
            button.layer.shadowRadius = 2
            button.layer.shadowOpacity = light ? 0.45 : 0
        }
        // Back puts the keyboard away while it is up.
        back.setImage(UIImage(systemName: bar?.keyboard == true ? "chevron.down" : "arrowtriangle.backward"),
                      for: .normal)
        pill.isHidden = bar?.kind != .gestures
        pill.backgroundColor = color
        if bar?.kind == .taskbar, let launcher {
            let made = taskbar ?? LauncherTaskbarView(launcher: launcher)
            if made.superview !== self {
                addSubview(made)
                made.tasksChanged()
            }
            taskbar = made
            made.keyboard = bar?.keyboard == true
        } else {
            taskbar?.removeFromSuperview()
            taskbar = nil
        }
        setNeedsLayout()
    }

    /// The tasks changed: the taskbar's windows follow.
    func tasksChanged() {
        taskbar?.tasksChanged()
    }

    /// The taskbar's app menu button, in this view's points.
    var appMenuAnchor: CGRect? {
        taskbar.map { convert($0.appsButtonFrame, from: $0) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // As SystemUI's bar: the three in the middle, Home at the centre.
        let spacing = min(bounds.width / 3, bounds.height * 2.5)
        for (index, button) in [back, home, recents].enumerated() {
            let centre = CGPoint(x: bounds.midX + CGFloat(index - 1) * spacing, y: bounds.midY)
            button.frame = CGRect(x: centre.x - spacing / 2, y: 0, width: spacing, height: bounds.height)
        }
        let width = min(108, bounds.width * 0.3)
        pill.frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - 2, width: width, height: 4)
        taskbar?.frame = bounds
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard takesTouches, bounds.contains(point) else { return nil }
        // Between the buttons the touch is the bar's, as on Android's.
        return super.hitTest(point, with: event) ?? self
    }

    @objc private func goBack() {
        launcher?.back()
    }

    @objc private func goHome() {
        launcher?.pressHome()
    }

    @objc private func showRecents() {
        launcher?.overview(.toggle)
    }
}
