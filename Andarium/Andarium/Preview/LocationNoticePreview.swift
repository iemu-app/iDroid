// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

extension AppModel {
    /// The Simulator preview plays the notice's states: Android asks for the
    /// location and the host does not answer it, as `cause` says.
    func previewLocationNotice(_ cause: LocationNoticeCause) {
        switch cause {
        case .off:
            guest?.location = .off
            locationAuthorization = .notDetermined
        case .notAllowed:
            guest?.location = .off
            locationAuthorization = .denied
        case .servicesOff:
            guest?.location = .off
            locationAuthorization = .servicesOff
        }
        beginLocationRun()
        locationReceiverChanged(true)
    }

    /// The preview plays the confirmation after Turn On, and holds it: its
    /// clock stands still, so the four seconds never pass.
    func previewLocationConfirmation() {
        let held = ContinuousClock.now
        locationNoticeClock = { held }
        locationNoticeSleep = { _ in try? await Task.sleep(for: .seconds(86_400)) }
        guest?.location = .off
        locationAuthorization = .precise
        beginLocationRun()
        locationReceiverChanged(true)
        turnOnLocationFromNotice()
    }
}
