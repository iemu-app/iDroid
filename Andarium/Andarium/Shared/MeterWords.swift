// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// How a part of a whole is written. English says "of" in all of them; the
/// languages differ, so each readout has its own key and its own comment.
enum MeterWords {
    /// A meter or a progress readout: 1.4 GiB of 2.5 GiB, written
    /// "1.4 GiB / 2.5 GiB" in Chinese and Japanese.
    static func of(_ part: String, _ whole: String) -> String {
        String(
            localized: "\(part) of \(whole)",
            comment: "A meter or progress readout, the part first: the memory or graphics memory in use of its limit, the bytes moved of a file's size. Written 1.4 GiB / 2.5 GiB. The storage rows use another key.")
    }

    /// The storage rows of Home and the boot screen: the space Android's data
    /// takes, which has no capacity of its own, in the form iOS uses for
    /// storage in use.
    static func used(_ size: String) -> String {
        String(
            localized: "\(size) used",
            comment: "The storage row of Home and of the boot screen: the space Android's data takes on the device, which has no capacity of its own, as in 5.4 GiB used.")
    }

    /// What VoiceOver says for a part of a whole.
    static func spoken(_ part: String, of whole: String) -> String {
        String(
            localized: "spoken.of", defaultValue: "\(part) of \(whole)",
            comment: "What VoiceOver says for a part of a whole, as memory 1.4 GiB of 2.5 GiB; the meters on screen use another key.")
    }
}
