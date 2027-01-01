// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
@testable import AndariumCore

struct LauncherSearchPullTests {
    @Test func aPullIsReadyPastItsTravelAndStaysSoALittleOnTheWayBack() {
        var pull = LauncherSearchPull()
        pull.move(to: LauncherSearchPull.travel - 1)
        #expect(!pull.ready)
        #expect(!pull.opens(projected: pull.distance))
        pull.move(to: LauncherSearchPull.travel)
        #expect(pull.ready)
        pull.move(to: LauncherSearchPull.back)
        #expect(pull.ready)
        #expect(pull.opens(projected: 0))
        pull.move(to: LauncherSearchPull.back - 1)
        #expect(!pull.ready)
        // The way down again takes all of it.
        pull.move(to: LauncherSearchPull.travel - 1)
        #expect(!pull.ready)
    }

    @Test func aFlickOpensTheSearchAndNoPullDoesNot() {
        var pull = LauncherSearchPull()
        #expect(!pull.opens(projected: 1000))
        pull.move(to: 30)
        #expect(pull.opens(projected: LauncherSearchPull.travel * 2))
        #expect(!pull.opens(projected: LauncherSearchPull.travel))
        pull.move(to: -20)
        #expect(pull.distance == 0)
        #expect(pull == LauncherSearchPull())
    }

    @Test func everythingComesAlongEverLess() {
        var pull = LauncherSearchPull()
        #expect(pull.home == 0 && pull.suggestions == 0 && pull.blur == 0)
        var last = pull
        for distance in stride(from: 10.0, through: 400, by: 10) {
            pull.move(to: distance)
            #expect(pull.home > last.home && pull.home < distance)
            #expect(pull.suggestions > last.suggestions && pull.suggestions < distance)
            #expect(pull.blur >= last.blur && pull.blur <= 1)
            last = pull
        }
        // What iOS 27 shows at the end of its own pull.
        pull.move(to: 134)
        #expect(abs(pull.home - 33) < 1)
        #expect(abs(pull.suggestions - 42) < 1)
    }

    @Test func aFingerHoldsAtASideWithin30PointsOfIt() {
        #expect(LauncherPageTurn.side(29, from: 0, to: 402) == -1)
        #expect(LauncherPageTurn.side(30, from: 0, to: 402) == 0)
        #expect(LauncherPageTurn.side(372, from: 0, to: 402) == 0)
        #expect(LauncherPageTurn.side(373, from: 0, to: 402) == 1)
    }
}
