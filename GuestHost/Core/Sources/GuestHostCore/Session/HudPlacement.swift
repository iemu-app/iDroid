// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Where a session's statistics capsule and the notices below it hang: from
/// the top edge of the session's safe area.
public enum HudPlacement {
    /// The capsule's distance below the top edge of the frame it hangs from.
    public static let capsuleTop: CGFloat = 24
    /// The capsule's height.
    public static let capsuleHeight: CGFloat = 40
    /// A notice's distance below the capsule, and below another notice.
    public static let noticeGap: CGFloat = 8
    /// The first notice's distance below the frame's top edge while the
    /// capsule is hidden.
    public static let noticeTopAlone: CGFloat = 36

    /// The first notice's distance below the top edge of the frame.
    public static func noticeTop(statsShowing: Bool) -> CGFloat {
        statsShowing ? capsuleTop + capsuleHeight + noticeGap : noticeTopAlone
    }
}
