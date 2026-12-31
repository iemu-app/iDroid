// SPDX-License-Identifier: GPL-2.0-or-later

import os

/// The steps of a start in the unified log, so that a start can be timed on a
/// device from outside the application: `log show --predicate
/// 'category == "start"'`. They name steps, and no application or data.
enum StartTimes {
    private static let log = Logger(subsystem: "app.iemu.idroid", category: "start")

    static func note(_ step: String) {
        log.notice("\(step, privacy: .public)")
    }
}
