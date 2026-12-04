// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Slide Over (a guest whose `hello` names `launcher.slideover`): in tablet
/// mode iDroidLauncher is Android's bubble bar, and an app's bubble is a
/// panel at the left or right of the screen over the apps. The guest says
/// the bubbles, the one selected, whether its panel shows, its side and its
/// frame; the host draws a handle under the panel, and a tab at the edge of
/// the screen while the panel is put away.
public struct LauncherBubbles: Equatable, Sendable {
    /// The most bubbles read; Android keeps a handful.
    public static let maximumBubbles = 16
    /// The longest bubble key, in UTF-16 code units.
    public static let longestKey = 1024
    /// The largest coordinate of a panel's frame, in guest pixels.
    public static let largestCoordinate = 65_535

    public enum Side: String, Sendable {
        case left
        case right
    }

    /// One bubble: an app opened in Slide Over, or a conversation's.
    public struct Bubble: Equatable, Sendable, Identifiable {
        public let key: String
        /// Its app's package, for its icon.
        public let package: String
        public let user: Int
        public let label: String
        /// An app's own bubble, not a conversation's.
        public let app: Bool

        public var id: String { key }

        public init(key: String, package: String, user: Int, label: String, app: Bool) {
            self.key = key
            self.package = package
            self.user = user
            self.label = label
            self.app = app
        }
    }

    /// In the bar's order, the most recently used first.
    public var bubbles: [Bubble]
    /// The selected bubble's key: the one the panel shows.
    public var selected: String?
    /// Whether the panel shows.
    public var expanded: Bool
    public var side: Side
    /// The panel's frame while it shows, in guest pixels; nil while the
    /// guest does not know it.
    public var panel: CGRect?

    public init(bubbles: [Bubble] = [], selected: String? = nil, expanded: Bool = false, side: Side = .right,
                panel: CGRect? = nil) {
        self.bubbles = bubbles
        self.selected = selected
        self.expanded = expanded
        self.side = side
        self.panel = panel
    }

    public var selectedBubble: Bubble? {
        selected.flatMap { key in bubbles.first { $0.key == key } }
    }

    /// The bubble a sideways swipe on the handle shows: the one used before
    /// the selected one (`previous`, after it in the list) or after it
    /// (`next`); nil at either end, or without a selected one.
    public func target(of direction: LauncherSwitch) -> Bubble? {
        guard let selected, let current = bubbles.firstIndex(where: { $0.key == selected }) else { return nil }
        let index = direction == .previous ? current + 1 : current - 1
        return bubbles.indices.contains(index) ? bubbles[index] : nil
    }
}

/// What the host asks of the guest's bubbles.
public enum LauncherBubbleCommand: Equatable, Sendable {
    /// Shows the bubble's panel, or switches the panel to it.
    case show(key: String)
    /// Puts the panel away.
    case collapse
    /// Lifts the bubble's panel to move it: Android hides it until the drop.
    case drag(key: String)
    /// Puts the lifted panel down at a side and shows it there.
    case drop(LauncherBubbles.Side)
    /// Closes the bubble and its app's window.
    case dismiss(key: String)
    /// Its app leaves Slide Over for the full screen.
    case fullscreen(key: String)
    /// Opens a launcher activity in Slide Over, at a side or the panel's.
    case open(LauncherAppKey, side: LauncherBubbles.Side?)
}

/// What the host draws for Slide Over, and where.
public enum LauncherSlideOver {
    /// What shows: nothing, the handle under the panel, or the tab at the
    /// edge of the side the panel went to.
    public enum Chrome: Equatable, Sendable {
        case none
        /// The panel shows, at this frame in guest pixels.
        case handle(panel: CGRect)
        case tab(LauncherBubbles.Side)
    }

    /// The handle's pill, and its height, in points.
    public static let handleHeight: CGFloat = 5
    public static let longestHandle: CGFloat = 140
    /// The tab's pill at the edge, and the part of the edge that takes its touches, in points.
    public static let tabSize = CGSize(width: 5, height: 64)
    public static let tabTouch = CGSize(width: 22, height: 120)
    public static let tabInset: CGFloat = 4

    /// Whether the guest is asked for Slide Over: in tablet mode, by a
    /// guest that offers it. A phone's screen and PC mode have none.
    public static func enabled(mode: LauncherMode?, offered: Bool) -> Bool {
        offered && mode == .tablet
    }

    /// What shows for the guest's bubbles: none over the cards or without
    /// a bubble; the handle while the panel shows, once its frame is known;
    /// the tab while it is put away.
    public static func chrome(_ bubbles: LauncherBubbles?, overCards: Bool) -> Chrome {
        guard let bubbles, !overCards, !bubbles.bubbles.isEmpty else { return .none }
        guard bubbles.expanded else { return .tab(bubbles.side) }
        return bubbles.panel.map { .handle(panel: $0) } ?? .none
    }

    /// The handle under a panel (frames in the view's points): a pill
    /// centred in the room between the panel's foot and `floor` (the top
    /// of the navigation bar, or the screen's foot), and that room across
    /// the panel's width, which takes the handle's touches. Nil without room.
    public static func handle(under panel: CGRect, floor: CGFloat) -> (pill: CGRect, touch: CGRect)? {
        let room = floor - panel.maxY
        guard room >= handleHeight, panel.width > 0 else { return nil }
        let width = min(max(panel.width * 0.36, 48), longestHandle)
        let pill = CGRect(x: panel.midX - width / 2, y: panel.maxY + (room - handleHeight) / 2,
                          width: width, height: handleHeight)
        return (pill, CGRect(x: panel.minX, y: panel.maxY, width: panel.width, height: room))
    }

    /// The tab at the edge of `side` of the guest's screen (in the view's
    /// points), centred on its height: its pill, and the part of the edge
    /// that takes its touches.
    public static func tab(at side: LauncherBubbles.Side, of screen: CGRect) -> (pill: CGRect, touch: CGRect) {
        let y = screen.midY - tabSize.height / 2
        let pillX = side == .left ? screen.minX + tabInset : screen.maxX - tabInset - tabSize.width
        let touchX = side == .left ? screen.minX : screen.maxX - tabTouch.width
        return (CGRect(x: pillX, y: y, width: tabSize.width, height: tabSize.height),
                CGRect(x: touchX, y: screen.midY - tabTouch.height / 2,
                       width: tabTouch.width, height: tabTouch.height))
    }

    /// The side a lifted panel let go at `x` goes to: the half of the
    /// screen the finger is in.
    public static func side(forDropAt x: CGFloat, on screen: CGRect) -> LauncherBubbles.Side {
        x < screen.midX ? .left : .right
    }

    /// Whether a touch on the tab brings the panel back: a tap, or a swipe
    /// in from the edge; a swipe out toward the edge leaves it away.
    public static func tabReveals(translationX: CGFloat, side: LauncherBubbles.Side, slop: CGFloat = 10) -> Bool {
        abs(translationX) < slop || (side == .left ? translationX > 0 : translationX < 0)
    }
}

/// Slide Over comes back after Home, as on iPadOS: a panel that Android put
/// away without the host asking (Home or the cards took the screen) shows
/// its bubble again when an app is next in front. A panel the person put
/// away, lifted, closed or sent full screen stays as it is.
public struct LauncherSlideOverReturn: Sendable {
    private var previous = LauncherBubbles()
    private var hostAsked = false
    private var appWasInFront = true
    /// An app has just come to the front, and no bubbles came since.
    private var arrived = false
    /// The bubble to show again, while one waits.
    public private(set) var waiting: String?

    public init() {}

    /// The host asked Android to put the panel away or to move, close or
    /// widen its bubble: the collapse that follows is the person's.
    public mutating func hostAsks(_ command: LauncherBubbleCommand) {
        switch command {
        case .collapse, .drag, .dismiss, .fullscreen: hostAsked = true
        case .show, .drop, .open: hostAsked = false
        }
    }

    /// The guest's bubbles changed. The bubble to show again at once where
    /// Android put the panel away as an app came to the front.
    @discardableResult
    public mutating func bubblesChanged(_ bubbles: LauncherBubbles) -> String? {
        let arrivedNow = arrived
        defer {
            previous = bubbles
            arrived = false
        }
        if bubbles.expanded {
            waiting = nil
            hostAsked = false
            return nil
        }
        if let key = waiting, !bubbles.bubbles.contains(where: { $0.key == key }) { waiting = nil }
        guard previous.expanded, let key = previous.selected else { return nil }
        if hostAsked {
            hostAsked = false
            return nil
        }
        guard bubbles.bubbles.contains(where: { $0.key == key }) else { return nil }
        if arrivedNow { return key }
        waiting = key
        return nil
    }

    /// The screen changed: `appInFront` is an app, not Home or the cards.
    /// The bubble to show again where an app has just come to the front.
    public mutating func screenChanged(appInFront: Bool) -> String? {
        defer { appWasInFront = appInFront }
        arrived = appInFront && !appWasInFront
        guard arrived, let key = waiting else { return nil }
        waiting = nil
        arrived = false
        return key
    }
}

/// A touch on Slide Over's handle: a quick swipe sideways switches bubbles,
/// a swipe up puts the panel away, and a finger held still, or pulled
/// sideways slowly and far, lifts the panel to move it, which goes to the
/// side the finger lets go over. Points are the view's, y growing down;
/// times are seconds.
public struct LauncherSlideOverGesture: Sendable {
    public struct Thresholds: Sendable {
        /// How far the finger moves before the gesture takes a direction.
        public var slop = 8.0
        /// A finger held still this long lifts the panel.
        public var holdTime = 0.3
        /// A sideways swipe still going this long after the touch, and this
        /// far, is a pull: the panel lifts.
        public var quickTime = 0.25
        public var liftDistance = 72.0
        /// How far, or how fast (points a second), a sideways release switches.
        public var switchDistance = 30.0
        public var switchVelocity = 400.0
        /// How far up, or how fast, a release puts the panel away.
        public var putAwayDistance = 40.0
        public var putAwayVelocity = 500.0

        public init() {}
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Down, not yet past the slop nor held.
        case pending
        case sideways
        case up
        /// Down: nothing comes of it.
        case down
        /// The panel is lifted and follows the finger.
        case moving
    }

    public enum Outcome: Equatable, Sendable {
        case switchBubble(LauncherSwitch)
        case putAway
        /// The lifted panel is let go with the finger at this x.
        case drop(x: Double)
        case cancel
    }

    public let thresholds: Thresholds
    public private(set) var phase = Phase.idle
    private var start = CGPoint.zero
    private var startTime = 0.0
    private var samples: [(point: CGPoint, time: Double)] = []
    private static let velocityWindow = 0.1

    public init(thresholds: Thresholds = Thresholds()) {
        self.thresholds = thresholds
    }

    /// How far the finger has moved since it went down.
    public var translation: CGPoint {
        guard let last = samples.last else { return .zero }
        return CGPoint(x: last.point.x - start.x, y: last.point.y - start.y)
    }

    public mutating func begin(at point: CGPoint, time: Double) {
        phase = .pending
        start = point
        startTime = time
        samples = [(point, time)]
    }

    /// The finger moved; true when the panel lifts now, for the host to
    /// ask the guest to lift it.
    public mutating func move(to point: CGPoint, time: Double) -> Bool {
        guard phase != .idle else { return false }
        samples.append((point, time))
        samples.removeAll { time - $0.time > Self.velocityWindow * 2 }
        let moved = translation
        switch phase {
        case .pending:
            if max(abs(moved.x), abs(moved.y)) >= thresholds.slop {
                phase = abs(moved.x) > abs(moved.y) ? .sideways : (moved.y < 0 ? .up : .down)
            } else if time - startTime >= thresholds.holdTime {
                phase = .moving
                return true
            }
        case .sideways:
            if time - startTime >= thresholds.quickTime, abs(moved.x) >= thresholds.liftDistance {
                phase = .moving
                return true
            }
        case .idle, .up, .down, .moving:
            break
        }
        return false
    }

    /// Time passing with the finger still, which UIKit reports no move
    /// for: a hold lifts the panel without one. True when it lifts now.
    public mutating func tick(at time: Double) -> Bool {
        guard phase == .pending || phase == .sideways, let last = samples.last, time > last.time else { return false }
        return move(to: last.point, time: time)
    }

    /// The gesture's result; the recogniser is idle again.
    public mutating func end(at point: CGPoint, time: Double) -> Outcome {
        guard phase != .idle else { return .cancel }
        if phase != .moving { _ = move(to: point, time: time) }
        let moved = CGPoint(x: point.x - start.x, y: point.y - start.y)
        let velocity = self.velocity(at: time)
        let phase = self.phase
        cancelTracking()
        switch phase {
        case .idle, .pending, .down:
            return .cancel
        case .moving:
            return .drop(x: point.x)
        case .sideways:
            let fast = abs(velocity.x) >= thresholds.switchVelocity && velocity.x * moved.x > 0
            guard abs(moved.x) >= thresholds.switchDistance || fast else { return .cancel }
            // As on the gesture bar: right goes to the one used before.
            return .switchBubble(moved.x > 0 ? .previous : .next)
        case .up:
            if -velocity.y >= thresholds.putAwayVelocity || -moved.y >= thresholds.putAwayDistance { return .putAway }
            return .cancel
        }
    }

    /// The touch went away: a lifted panel is let go where it was picked up.
    public mutating func cancel() -> Outcome {
        let lifted = phase == .moving
        cancelTracking()
        return lifted ? .drop(x: start.x) : .cancel
    }

    private mutating func cancelTracking() {
        phase = .idle
        samples = []
    }

    /// The finger's velocity over the last tenth of a second, points a second.
    private func velocity(at time: Double) -> CGPoint {
        guard let last = samples.last,
              let first = samples.first(where: { time - $0.time <= Self.velocityWindow }),
              last.time > first.time
        else { return .zero }
        let span = last.time - first.time
        return CGPoint(x: (last.point.x - first.point.x) / span, y: (last.point.y - first.point.y) / span)
    }
}

extension LauncherBubbles {
    /// The guest's `launcher.bubbles`: a bubble without a key of at most
    /// `longestKey`, or a side or state this side does not know, refuses
    /// the message; past `maximumBubbles` bubbles are left out, a selected
    /// key not listed is none, and a frame out of shape is unknown.
    static func decode(_ fields: [String: Any]) throws -> LauncherBubbles {
        let malformed = HostServicesMessage.Failure.malformed
        guard let entries = fields["bubbles"] as? [Any], let expanded = LauncherJSON.bool(fields["expanded"]),
              let side = (fields["side"] as? String).flatMap(Side.init)
        else { throw malformed }
        var bubbles: [Bubble] = []
        for entry in entries.prefix(maximumBubbles) {
            guard let entry = entry as? [String: Any], let key = entry["key"] as? String, !key.isEmpty,
                  key.utf16.count <= longestKey
            else { throw malformed }
            bubbles.append(Bubble(
                key: key, package: entry["package"] as? String ?? "", user: LauncherJSON.int(entry["user"]) ?? 0,
                label: LauncherJSON.line(entry["label"] as? String ?? ""), app: LauncherJSON.bool(entry["app"]) ?? false))
        }
        let selected = (fields["selected"] as? String).flatMap { key in bubbles.contains { $0.key == key } ? key : nil }
        var panel: CGRect?
        if let edges = fields["panel"] as? [Any], edges.count == 4 {
            let values = edges.compactMap { LauncherJSON.int($0) }.filter { (0...largestCoordinate).contains($0) }
            if values.count == 4, values[2] > values[0], values[3] > values[1] {
                panel = CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
            }
        }
        return LauncherBubbles(bubbles: bubbles, selected: selected, expanded: expanded, side: side, panel: panel)
    }
}

extension LauncherBubbleCommand {
    /// The host's `launcher.bubble`, as the guest reads it.
    static func decode(_ fields: [String: Any]) throws -> LauncherBubbleCommand {
        let malformed = HostServicesMessage.Failure.malformed
        func key() throws -> String {
            guard let key = fields["key"] as? String, !key.isEmpty, key.utf16.count <= LauncherBubbles.longestKey else {
                throw malformed
            }
            return key
        }
        let side = (fields["side"] as? String).flatMap(LauncherBubbles.Side.init)
        switch fields["action"] as? String {
        case "show": return .show(key: try key())
        case "collapse": return .collapse
        case "drag": return .drag(key: try key())
        case "drop":
            guard let side else { throw malformed }
            return .drop(side)
        case "dismiss": return .dismiss(key: try key())
        case "fullscreen": return .fullscreen(key: try key())
        case "open":
            guard let app = LauncherJSON.key(fields) else { throw malformed }
            return .open(app, side: side)
        default: throw malformed
        }
    }
}
