// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import GuestHostCore

struct HudPlacementRuleTests {
    @Test func theCapsuleAndTheNoticesKeepTheirDistances() {
        #expect(HudPlacement.capsuleTop == 24 && HudPlacement.capsuleHeight == 40 && HudPlacement.noticeTopAlone == 36)
        #expect(HudPlacement.noticeGap == 8)
    }

    @Test func theNoticesHangBelowTheCapsuleOrAloneFromTheTop() {
        #expect(HudPlacement.noticeTop(statsShowing: true) == 72)
        #expect(HudPlacement.noticeTop(statsShowing: false) == 36)
        // Below the capsule by its height and the gap.
        #expect(
            HudPlacement.noticeTop(statsShowing: true)
                == HudPlacement.capsuleTop + HudPlacement.capsuleHeight + HudPlacement.noticeGap)
    }
}
