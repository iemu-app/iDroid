// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// How Android's split screen places its two apps on the guest's screen as
/// it stands now: side by side, or one above the other (WM Shell's
/// `SplitScreenUtils.isLeftRightSplit`, which a guest that offers
/// `launcher.split.open` says in `launcher.bar`).
public enum LauncherSplitAxis: String, Sendable {
    case leftRight = "leftright"
    case topBottom = "topbottom"

    /// What the guest said; for a guest that says nothing, Android's default
    /// on a large screen: side by side while the screen is wider than tall.
    public static func of(_ said: LauncherSplitAxis?, screen: CGSize) -> LauncherSplitAxis {
        said ?? (screen.width >= screen.height ? .leftRight : .topBottom)
    }
}

/// A side of Android's split screen: `first` is the left (or the top),
/// `second` the right (or the bottom).
public enum LauncherSplitPosition: String, Sendable {
    case first
    case second
}

/// An app dragged out of a tablet's dock over the app in front, as iPadOS
/// lets one go (frames in the view's points): near the edge of a side of
/// Android's split screen it opens on that side, beside the app in front or
/// in place of the split screen's app there; over the rest of the screen it
/// opens in Slide Over at the side the finger is in; back on the dock, or
/// where the guest offers neither, nothing comes of it.
public struct LauncherDockDrop: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        case none
        case split(LauncherSplitPosition)
        /// At a side, or (nil) at the side Slide Over's panel is at.
        case slideOver(LauncherBubbles.Side?)
    }

    /// The share of the screen's length along the split's axis, at each end,
    /// where a drop splits, and its least, in points; at most half the length.
    public static let edgeShare: CGFloat = 0.18
    public static let leastEdge: CGFloat = 64
    /// How far around the dock a drop goes back to it.
    public static let dockMargin: CGFloat = 12
    /// Where the drop's feedback stands in from the side it shows.
    public static let inset: CGFloat = 8
    /// Slide Over's panel: its share of the screen's width, bounded, and how
    /// far below the screen's top it begins (under Android's status bar).
    public static let panelShare: CGFloat = 0.32
    public static let narrowestPanel: CGFloat = 280
    public static let widestPanel: CGFloat = 420
    public static let panelTop: CGFloat = 32

    /// The guest's screen.
    public var screen: CGRect
    /// Where the apps end above the navigation bar the device draws: the
    /// screen's foot without one.
    public var floor: CGFloat
    public var axis: LauncherSplitAxis
    /// Whether the guest opens an app in its split screen
    /// (`launcher.split.open`), and in Slide Over (`launcher.slideover`).
    public var splits: Bool
    public var slideOver: Bool
    /// The dock's frame, which takes the drop back.
    public var dock: CGRect?

    public init(screen: CGRect, floor: CGFloat, axis: LauncherSplitAxis, splits: Bool, slideOver: Bool,
                dock: CGRect? = nil) {
        self.screen = screen
        self.floor = floor
        self.axis = axis
        self.splits = splits
        self.slideOver = slideOver
        self.dock = dock
    }

    /// Whether a drag can come to anything: the guest takes the app somewhere.
    public var offered: Bool { splits || slideOver }

    /// The screen's foot for the apps: the floor, within the screen.
    private var foot: CGFloat { min(max(floor, screen.minY), screen.maxY) }

    /// The width of the band at each end of `length` where a drop splits.
    static func edge(_ length: CGFloat) -> CGFloat {
        min(max(length * edgeShare, leastEdge), length / 2)
    }

    /// What a drop with the finger at `point` does. A finger beside the
    /// guest's screen counts as at its nearest edge; the bottom band of a
    /// screen split top and bottom counts from the dock's top, so the dock
    /// does not cover it.
    public func target(at point: CGPoint) -> Target {
        guard offered, screen.width > 0, foot > screen.minY else { return .none }
        if let dock, dock.insetBy(dx: -Self.dockMargin, dy: -Self.dockMargin).contains(point) { return .none }
        let x = min(max(point.x, screen.minX), screen.maxX)
        let y = min(max(point.y, screen.minY), foot)
        if splits {
            switch axis {
            case .leftRight:
                let edge = Self.edge(screen.width)
                if x < screen.minX + edge { return .split(.first) }
                if x > screen.maxX - edge { return .split(.second) }
            case .topBottom:
                let edge = Self.edge(foot - screen.minY)
                let bottom = dock.map { min(foot, $0.minY - Self.dockMargin) } ?? foot
                if y < screen.minY + edge { return .split(.first) }
                if y > bottom - edge { return .split(.second) }
            }
        }
        return slideOver ? .slideOver(x < screen.midX ? .left : .right) : .none
    }

    /// Where the app shows for `target`, for the drop's feedback: the half of
    /// the screen above the floor that the split gives it, or Slide Over's
    /// panel at the side (the right for the panel's own); nil for none.
    public func preview(of target: Target) -> CGRect? {
        let area = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: foot - screen.minY)
        guard area.width > Self.inset * 2, area.height > Self.inset * 2 else { return nil }
        switch target {
        case .none:
            return nil
        case let .split(position):
            let halves = axis == .leftRight ? area.divided(atDistance: area.width / 2, from: .minXEdge)
                : area.divided(atDistance: area.height / 2, from: .minYEdge)
            return (position == .first ? halves.slice : halves.remainder).insetBy(dx: Self.inset, dy: Self.inset)
        case let .slideOver(side):
            let width = min(max(area.width * Self.panelShare, Self.narrowestPanel), Self.widestPanel,
                            area.width - Self.inset * 2)
            let top = min(Self.panelTop, area.height / 4)
            let x = side == .left ? area.minX + Self.inset : area.maxX - Self.inset - width
            return CGRect(x: x, y: area.minY + top, width: width, height: area.height - top - Self.inset)
        }
    }
}
