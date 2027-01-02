// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Testing
import UIKit
@testable import Andarium

/// The menu of the application's icon: its one item, and what choosing it does
/// at a launch, on Home and over a session.
@Suite(.serialized)
@MainActor
final class IconMenuTests {
    private let manage = UIApplicationShortcutItem(type: IconMenu.manageType, localizedTitle: "")

    @Test func theMenuHasOneItem() {
        #expect(IconMenu.items.map(\.type) == [IconMenu.manageType])
        #expect(IconMenu.items.first?.localizedTitle == IconMenu.title)
    }

    @Test func aLaunchLeavesAndroidOff() throws {
        let home = try ProfilesTestHome()
        defer { home.remove() }
        home.model.launchApplied = false
        #expect(home.model.opened(with: manage))
        #expect(home.model.staysOnHome && home.model.phase == .home)
    }

    @Test func homeThatIsThereAlreadyStaysAsItIs() throws {
        let home = try ProfilesTestHome()
        defer { home.remove() }
        #expect(home.model.opened(with: manage))
        // A later start of this process is not held back.
        #expect(!home.model.staysOnHome && home.model.phase == .home)
    }

    @Test(arguments: [Phase.running(.normal), .booting(.normal)])
    func androidGoesOnUnderTheSettings(_ phase: Phase) throws {
        let home = try ProfilesTestHome()
        defer { home.remove() }
        home.model.phase = phase
        #expect(home.model.opened(with: manage))
        #expect(home.model.sessionSettingsOpen && home.model.phase == phase)
    }

    @Test func anItemOfAnotherVersionDoesNothing() throws {
        let home = try ProfilesTestHome()
        defer { home.remove() }
        home.model.phase = .running(.normal)
        #expect(!home.model.opened(with: UIApplicationShortcutItem(type: "profile", localizedTitle: "")))
        #expect(!home.model.sessionSettingsOpen)
    }
}
