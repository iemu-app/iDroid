// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

/// What Home offers the launcher's motion: where an app's icon is on the
/// page or dock in front, and the dock that a gesture from the bottom edge
/// shows over an app (a large screen in gesture navigation).
@MainActor
protocol LauncherHomeAnchoring: AnyObject {
    /// The frame of `package`'s icon in `view`'s coordinates when it is on
    /// the page or the dock in front; nil otherwise.
    func iconFrame(forPackage package: String, in view: UIView) -> CGRect?
    /// Leaves `package`'s icon (the one `iconFrame` gives, where it is the
    /// app's own and not a folder's) out of Home while the app's card is out
    /// over Home, as iOS's Home does; nil puts it back.
    func leaveOutIcon(forPackage package: String?)
    /// Shows the dock over the app in front by `progress`, 0 hidden and 1
    /// shown, following a finger.
    func revealDock(_ progress: CGFloat)
    /// Ends a reveal: the dock stays shown or goes, animated.
    func settleDock(shown: Bool)
    /// Ends a reveal as the app goes Home: the dock, which is in the place of
    /// Home's own, stays there, under the app's card in `motion`, and goes
    /// with the motion once Home shows.
    func leaveDock(to motion: LauncherMotionView)
}
