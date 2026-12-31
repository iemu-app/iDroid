// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// An app as the launcher's motion moves it: a card that clips what it
/// shows (a copy of the display, a task's last frame, or a plain screen with
/// the app's icon), the guest's screen in it filling the card from its top,
/// and over it the app's icon, a square as wide as the card at its top (it
/// keeps its shape, as iOS's does), which takes the card's place as the card
/// becomes the icon on Home.
final class LauncherMotionCard: UIView {
    private let content: UIView
    private let contentSize: CGSize
    /// The guest's screen in the content's own points.
    private let screen: CGRect
    private let icon = UIImageView()

    /// How much the icon covers the card, 0 to 1.
    var iconShown: CGFloat {
        get { icon.alpha }
        set { icon.alpha = newValue }
    }

    /// How much of the app shows, 0 to 1.
    var appShown: CGFloat {
        get { content.alpha }
        set { content.alpha = newValue }
    }

    /// Whether the card has the app's icon to become.
    var hasIcon: Bool { icon.image != nil }

    /// Whether `view` is what the card shows.
    func shows(_ view: UIView) -> Bool { content === view }

    init(content: UIView, size: CGSize, screen: CGRect, icon image: UIImage?) {
        self.content = content
        contentSize = size
        self.screen = screen
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.cornerCurve = .continuous
        content.bounds = CGRect(origin: .zero, size: size)
        addSubview(content)
        icon.image = image
        icon.contentMode = .scaleAspectFit
        icon.alpha = 0
        addSubview(icon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The content keeps its size and is scaled, so a copy of the display
    /// scales as an image would.
    override func layoutSubviews() {
        super.layoutSubviews()
        let fill = LauncherZoom.fill(bounds.size, shape: screen.size)
        let scale = screen.width > 0 ? fill.width / screen.width : 1
        content.transform = CGAffineTransform(scaleX: scale, y: scale)
        content.center = CGPoint(x: fill.minX + (contentSize.width / 2 - screen.minX) * scale,
                                 y: fill.minY + (contentSize.height / 2 - screen.minY) * scale)
        icon.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.width)
    }

    /// A card of a task or an app with no frame to show: its icon in the
    /// middle of a plain screen, as Android's splash screen shows it.
    static func splash(size: CGSize, icon: UIImage?, dark: Bool) -> UIView {
        let view = UIView(frame: CGRect(origin: .zero, size: size))
        view.backgroundColor = dark ? UIColor(white: 0.07, alpha: 1) : UIColor(white: 0.98, alpha: 1)
        let side = min(size.width, size.height) * 0.3
        let image = UIImageView(image: icon)
        image.contentMode = .scaleAspectFit
        image.frame = CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
        image.layer.cornerRadius = side * LauncherZoom.iconCornerShare
        image.layer.cornerCurve = .continuous
        image.clipsToBounds = true
        view.addSubview(image)
        return view
    }
}

/// The launcher's motion over the guest's display: an app's card moving over
/// what shows behind it (Home, lent by the launcher while its region is not
/// shown, or a copy of what the display showed), which dims as the card
/// shrinks; for a sideways swipe, the card of the task it goes to beside it.
/// It takes no touch. Its springs are UIKit's, interruptible: one that takes
/// the app back to full size can be stopped where it is for a finger that
/// catches the card. When the guest is to show what was asked, the motion's
/// last frame covers it until it does, and then fades.
final class LauncherMotionView: UIView {
    let card: LauncherMotionCard
    /// The guest's screen in this view's points: the card at full size.
    let screen: CGRect
    private let backdrop = UIView()
    private let dim = UIView()
    private var neighbor: LauncherMotionCard?
    private var animator: UIViewPropertyAnimator?
    private weak var lent: UIView?
    private var wait: LauncherMotionWait?
    /// Whether the running spring takes the app back to full size, which a
    /// finger may stop.
    private(set) var catchable = false

    /// The card's corner at a card progress, and how dark what is behind it is.
    static let corner: CGFloat = 28
    static let darkest: CGFloat = 0.3

    init(frame: CGRect, screen: CGRect, card: LauncherMotionCard, dark: Bool) {
        self.card = card
        self.screen = screen
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backdrop.frame = bounds
        backdrop.backgroundColor = dark ? UIColor(white: 0.04, alpha: 1) : UIColor(white: 0.2, alpha: 1)
        addSubview(backdrop)
        dim.frame = bounds
        dim.backgroundColor = .black
        dim.alpha = 0
        addSubview(dim)
        card.frame = screen
        addSubview(card)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Behind the card

    /// Puts Home's view behind the card, at the guest's screen; it goes back
    /// to its region by itself once the region shows.
    func lend(_ home: UIView) {
        home.transform = .identity
        home.frame = screen
        backdrop.addSubview(home)
        home.layoutIfNeeded()
        lent = home
    }

    /// Puts a copy of what the display showed behind the card.
    func showBehind(_ copy: UIView) {
        copy.frame = bounds
        backdrop.addSubview(copy)
    }

    /// What is behind the card stays as it is now while the guest changes
    /// under the motion: a lent Home is copied and given back. `render`
    /// draws a Home lent this moment first.
    func freezeBehind(render: Bool = false) {
        guard let home = lent, home.superview === backdrop else { return }
        if let copy = home.snapshotView(afterScreenUpdates: render) {
            copy.frame = home.frame
            backdrop.insertSubview(copy, aboveSubview: home)
        }
        giveBack()
    }

    /// Keeps `view` where it shows, under the card and over what is behind
    /// it, for as long as the motion lasts.
    func keep(_ view: UIView) {
        let center = view.superview?.convert(view.center, to: self) ?? view.center
        insertSubview(view, belowSubview: card)
        view.center = center
    }

    /// A lent Home goes back to the launcher.
    func giveBack() {
        if let home = lent, home.superview === backdrop { home.removeFromSuperview() }
        lent = nil
    }

    /// Nothing behind the card: what is under the motion shows round it.
    func clearBehind() {
        giveBack()
        backdrop.isHidden = true
        dim.isHidden = true
    }

    /// What is behind the card grows a little and darkens, as Home does
    /// while an app opens over it.
    func recede(_ amount: CGFloat) {
        let scale = 1 + 0.08 * amount
        backdrop.transform = CGAffineTransform(scaleX: scale, y: scale)
        dim.alpha = Self.darkest * amount
    }

    // MARK: The card

    /// The card where the finger has it.
    func show(card frame: CGRect, progress: Double) {
        animator?.stopAnimation(true)
        animator = nil
        catchable = false
        place(frame, progress: progress)
    }

    private func place(_ frame: CGRect, progress: Double) {
        card.frame = frame
        card.layer.cornerRadius = Self.corner * CGFloat(min(1, progress * 4))
        card.layoutIfNeeded()
        dim.alpha = Self.darkest * CGFloat(min(1, max(0, progress)))
    }

    /// The card and the task it goes to as a sideways swipe has them:
    /// `offset` across, the other card beside it on the side it comes from.
    func slide(by offset: CGFloat, neighbor make: (Bool) -> LauncherMotionCard?) {
        animator?.stopAnimation(true)
        animator = nil
        catchable = false
        let fromLeft = offset > 0
        if let neighbor, neighbor.tag != (fromLeft ? 1 : 2) {
            neighbor.removeFromSuperview()
            self.neighbor = nil
        }
        if neighbor == nil, offset != 0, let made = make(fromLeft) {
            made.tag = fromLeft ? 1 : 2
            made.layer.cornerRadius = Self.corner
            insertSubview(made, belowSubview: card)
            neighbor = made
        }
        let share = min(1, abs(offset) / max(screen.width, 1))
        let scale = 1 - 0.08 * share
        let frame = Self.scaled(screen, by: scale).offsetBy(dx: offset, dy: 0)
        card.frame = frame
        card.layer.cornerRadius = Self.corner * min(1, share * 6)
        card.layoutIfNeeded()
        neighbor?.frame = Self.beside(frame, fromLeft: fromLeft)
        neighbor?.layoutIfNeeded()
        dim.alpha = Self.darkest * share
    }

    /// The other task's card takes the screen as the card goes off the other
    /// side; false where there is no other card.
    @discardableResult
    func slideAway(spring: LauncherSpring, velocity: CGFloat, completion: @escaping () -> Void) -> Bool {
        guard let neighbor else { return false }
        let fromLeft = neighbor.tag == 1
        let away = Self.beside(screen, fromLeft: !fromLeft)
        let relative = LauncherSpring.relativeVelocity(Double(velocity), from: Double(neighbor.frame.midX),
                                                       to: Double(screen.midX))
        run(spring, velocity: relative, catchable: false, {
            neighbor.frame = self.screen
            neighbor.layer.cornerRadius = 0
            neighbor.layoutIfNeeded()
            self.card.frame = away
            self.card.layoutIfNeeded()
            self.dim.alpha = 0
        }, completion: completion)
        return true
    }

    /// The card to `frame` on `spring`, with `velocity` (UIKit's relative
    /// one); `progress` is the card progress there, for its corner and the
    /// dimming, and `alpha` the card's opacity there.
    func settle(to frame: CGRect, progress: Double, corner: CGFloat? = nil,
                alpha: CGFloat = 1, spring: LauncherSpring, velocity: Double, catchable: Bool,
                completion: @escaping () -> Void) {
        run(spring, velocity: velocity, catchable: catchable, {
            self.place(frame, progress: progress)
            if let corner { self.card.layer.cornerRadius = corner }
            self.card.alpha = alpha
            self.neighbor?.frame = Self.beside(frame, fromLeft: self.neighbor?.tag == 1)
            self.neighbor?.layoutIfNeeded()
            self.card.iconShown = 0
            self.card.appShown = 1
        }, completion: completion)
    }

    /// The card onto an app's icon `small` from where it is (`closing`), or
    /// out of the icon, where it is, to the screen, on `spring` from
    /// `velocity`, as iOS's: its shape changes on the way
    /// (`LauncherZoom.morph`), its corner goes to `corner` (opening, by
    /// `LauncherZoom.openingCorner`, to a square), the app and its
    /// icon cross-fade by the card's width (`LauncherZoom.iconShown`), and
    /// what is behind it comes back from the dimming or recedes. UIKit's
    /// spring cannot change the card's shape on the way, so each frame of
    /// the way is worked out here and given to UIKit as a keyframe.
    func zoom(onto small: CGRect, closing: Bool, corner: CGFloat, spring: LauncherSpring, velocity: Double,
              completion: @escaping () -> Void) {
        let large = closing ? card.frame : screen
        let fromCorner = card.layer.cornerRadius
        let fromDim = dim.alpha
        let duration = spring.duration(velocity: velocity)
        runFrames(duration: duration, { time in
            let progress = time >= duration ? 1 : spring.progress(at: time, velocity: velocity)
            let frame = LauncherZoom.morph(from: large, to: small, way: closing ? progress : 1 - progress,
                                           opening: !closing)
            self.card.frame = frame
            let distance = LauncherZoom.distance(width: Double(frame.width), icon: Double(small.width),
                                                 screen: Double(self.screen.width))
            self.card.layer.cornerRadius = closing
                ? max(0, fromCorner + (corner - fromCorner) * CGFloat(progress))
                : CGFloat(LauncherZoom.openingCorner(width: Double(frame.width), distance: distance,
                                                     largest: Double(Self.corner)))
            self.card.layoutIfNeeded()
            self.card.iconShown = CGFloat(LauncherZoom.iconShown(at: distance, opening: !closing))
            self.card.appShown = CGFloat(LauncherZoom.appShown(at: distance, opening: !closing))
            if closing {
                self.dim.alpha = max(0, fromDim * CGFloat(1 - progress))
                self.neighbor?.frame = Self.beside(frame, fromLeft: self.neighbor?.tag == 1)
                self.neighbor?.layoutIfNeeded()
            } else {
                self.recede(CGFloat(progress))
            }
        }, completion: completion)
    }

    /// The motion's own animation, on `spring`; `changes` may set anything.
    func run(_ spring: LauncherSpring, velocity: Double, catchable: Bool, _ changes: @escaping () -> Void,
             completion: @escaping () -> Void) {
        let timing = UISpringTimingParameters(
            mass: 1, stiffness: spring.stiffness, damping: spring.damping,
            initialVelocity: CGVector(dx: velocity, dy: velocity))
        let made = UIViewPropertyAnimator(duration: spring.settlingTime, timingParameters: timing)
        made.addAnimations(changes)
        start(made, catchable: catchable, completion: completion)
    }

    /// The keyframes per second of a motion worked out here.
    static let framesPerSecond = 120.0

    /// The motion's own animation over `duration`, `state` setting anything
    /// as it is that many seconds in, at each of its keyframes.
    private func runFrames(duration: TimeInterval, _ state: @escaping (TimeInterval) -> Void,
                           completion: @escaping () -> Void) {
        let count = max(1, Int((duration * Self.framesPerSecond).rounded(.up)))
        let made = UIViewPropertyAnimator(duration: duration, curve: .linear)
        made.addAnimations {
            UIView.animateKeyframes(withDuration: duration, delay: 0, options: [.calculationModeLinear]) {
                for index in 1...count {
                    UIView.addKeyframe(withRelativeStartTime: Double(index - 1) / Double(count),
                                       relativeDuration: 1 / Double(count)) {
                        state(duration * Double(index) / Double(count))
                    }
                }
            }
        }
        start(made, catchable: false, completion: completion)
    }

    private func start(_ made: UIViewPropertyAnimator, catchable: Bool, completion: @escaping () -> Void) {
        animator?.stopAnimation(true)
        made.isUserInteractionEnabled = false
        made.addCompletion { [weak self, weak made] position in
            guard let self, self.animator === made else { return }
            self.animator = nil
            self.catchable = false
            if position == .end { completion() }
        }
        animator = made
        self.catchable = catchable
        made.startAnimation()
    }

    /// Stops a running spring where it is; the card's frame then.
    func stop() -> CGRect {
        animator?.stopAnimation(true)
        animator = nil
        catchable = false
        return card.frame
    }

    // MARK: Ending

    /// Covers the guest until `ready` says it shows what was asked, and
    /// `allowance` after, or at most `longest`; then fades and goes.
    func cover(until ready: @escaping () -> Bool, allowance: TimeInterval, longest: TimeInterval,
               fade: TimeInterval, earliest: TimeInterval = 0, completion: @escaping () -> Void) {
        let made = LauncherMotionWait(ready: ready, allowance: allowance, longest: longest,
                                      earliest: earliest) { [weak self] in
            self?.wait = nil
            self?.fadeOut(fade, completion: completion)
        }
        wait = made
        made.start()
    }

    func fadeOut(_ duration: TimeInterval, completion: @escaping () -> Void) {
        UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState]) {
            self.alpha = 0
        } completion: { _ in
            self.end()
            completion()
        }
    }

    /// Everything stops and the view goes, giving back what was lent.
    func end() {
        wait?.cancel()
        wait = nil
        animator?.stopAnimation(true)
        animator = nil
        catchable = false
        giveBack()
        removeFromSuperview()
    }

    // MARK: Geometry

    private static func scaled(_ rect: CGRect, by scale: CGFloat) -> CGRect {
        let width = rect.width * scale
        let height = rect.height * scale
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    /// Where the card beside `frame` is, a small gap from it.
    private static func beside(_ frame: CGRect, fromLeft: Bool) -> CGRect {
        let gap = frame.width * 0.04
        return frame.offsetBy(dx: (fromLeft ? -1 : 1) * (frame.width + gap), dy: 0)
    }
}

/// Waits, a frame at a time, for the guest to show what was asked.
private final class LauncherMotionWait: NSObject {
    private let ready: () -> Bool
    private let allowance: TimeInterval
    private let deadline: CFTimeInterval
    private let opening: CFTimeInterval
    private var readyAt: CFTimeInterval?
    private var done: (() -> Void)?
    private var link: CADisplayLink?

    init(ready: @escaping () -> Bool, allowance: TimeInterval, longest: TimeInterval, earliest: TimeInterval,
         done: @escaping () -> Void) {
        self.ready = ready
        self.allowance = allowance
        let now = CACurrentMediaTime()
        deadline = now + longest
        opening = now + earliest
        self.done = done
    }

    func start() {
        let made = CADisplayLink(target: self, selector: #selector(tick(_:)))
        made.add(to: .main, forMode: .common)
        link = made
        tick(made)
    }

    func cancel() {
        link?.invalidate()
        link = nil
        done = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if readyAt == nil, ready() { readyAt = now }
        let finished = readyAt.map { now - $0 >= allowance } ?? false
        guard (finished && now >= opening) || now >= deadline else { return }
        let done = self.done
        cancel()
        done?()
    }
}
