// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
import UIKit
@testable import Andarium

/// What a swipe on the device's keyboard needs: UIKit gives those touches to
/// no window of the application's, only to the application.
@MainActor
struct KeyboardSwipesTests {
    @Test func theApplicationIsTheOneThatPassesTheKeyboardsTouches() {
        #expect(UIApplication.shared is AndariumApplication)
        #expect(UIApplication.shared.delegate is AndariumApp)
    }
}
