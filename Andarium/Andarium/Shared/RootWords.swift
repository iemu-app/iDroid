// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// Every word of the root switch, in one place. The UI says "Android" or
/// "virtual machine", and names Magisk, or the KernelSU manager, because the
/// person grants root there. The words that differ by the release's root are
/// the functions of `RootKind`.
enum RootWords {
    // MARK: Home

    static let sectionTitle: LocalizedStringKey = "Root"
    static let rowTitle = String(localized: "Root access")
    static let note = String(
        localized:
            "Applies at the next start. Turn it off here, not with Magisk’s Uninstall."
    )
    /// The line under the switch while a failed start has paused root.
    static let paused = String(localized: "Paused after a failed start")

    // MARK: The warning before root is turned on

    static let warningTitle = String(localized: "Turn on root access?")
    static let warningBody = String(
        localized:
            "Apps you allow in Magisk can read and change everything in the virtual machine, including other apps’ data. Some apps don’t run on a rooted device. You can turn root off whenever the virtual machine is stopped."
    )

    // MARK: The boot screen's Magisk app step

    static let stepTitle = String(localized: "Magisk app")
    static let stepDetail = String(localized: "Installs the official Magisk app")
    static let appFailedTitle = String(localized: "Magisk app not installed")
    static let appFailedMessage = String(
        localized:
            "No app can get root until the Magisk app is installed. \(AppName.display) tries again at the next start."
    )

    // MARK: Home's cards after a start with root that did not finish

    static let pausedTitle = String(localized: "Root is paused")
    static let pausedText = String(
        localized:
            "Starting with root didn’t finish. Until you choose, Android starts without root."
    )
    static let tryAgain = String(localized: "Try with root again")
    static let turnOff = String(localized: "Turn off root")
    static let turnedOffTitle = String(localized: "Root turned off")
    static let turnedOffText = String(
        localized:
            "Starting with root didn’t finish. Turn it on again under Root."
    )
    static let stoppedTitle = String(localized: "Start was stopped")
    static let stoppedText = String(
        localized:
            "If root is the problem, start once without it."
    )
    static let startWithoutRoot = String(localized: "Start without root")

    // MARK: KernelSU

    static let kernelSUNote = String(
        localized: "Apps you allow in the KernelSU manager can run as root. Takes effect at the next start.")
    static let kernelSUWarningBody = String(
        localized:
            "Apps you allow in the KernelSU manager can read and change everything in the virtual machine, including other apps’ data. Some apps don’t run on a rooted device. You can turn root off whenever the virtual machine is stopped."
    )
    static let kernelSUPausedText = String(
        localized:
            "Android did not finish starting with root, so it starts without root until you choose. Try root again, start once in safe mode, with KernelSU’s modules off, to remove a module in the KernelSU manager, or turn root off."
    )
    static let kernelSUUpdateText = String(
        localized:
            "KernelSU modules can break this update. Take a snapshot first so you can go back."
    )

    // MARK: Start in safe mode

    static let safeStart = String(localized: "Start in safe mode")
    static let safeStartTitle = String(localized: "Start in safe mode?")
    static let safeStartMessage = String(
        localized:
            "Magisk modules and Zygisk stay off until you turn them on in the Magisk app. Apps you installed don’t open until Android restarts."
    )
    /// The paused and stopped cards' words where the release can start in safe mode.
    static let pausedTextSafe = String(
        localized:
            "Starting with root didn’t finish. Until you choose, Android starts without root. Safe mode turns off Magisk modules."
    )
    static let stoppedTextSafe = String(
        localized:
            "If a Magisk module is the problem, start in safe mode; if root is, start once without it."
    )
    /// A line under the unfinished-update card's text where the start is offered.
    static let unfinishedSafe = String(localized: "Start in safe mode tries it again with Magisk modules turned off.")

    // MARK: Home's card before an update of a rooted guest

    static let updateTitle = String(localized: "Root is on")
    static let updateText = String(
        localized:
            "Magisk modules can break this update. Take a snapshot first so you can go back."
    )
    static let takeSnapshot = String(localized: "Take snapshot…")

    // MARK: By the release's root

    static func note(_ kind: RootKind) -> String { kind == .kernelSU ? kernelSUNote : note }
    static func warningBody(_ kind: RootKind) -> String { kind == .kernelSU ? kernelSUWarningBody : warningBody }
    /// The paused card's words; `safe` where the card offers a safe start.
    /// KernelSU's name its safe mode whatever the card offers.
    static func pausedText(_ kind: RootKind, safe: Bool = false) -> String {
        kind == .kernelSU ? kernelSUPausedText : safe ? pausedTextSafe : pausedText
    }
    /// The stopped card's words; `safe` where the card offers a safe start.
    static func stoppedText(_ kind: RootKind, safe: Bool) -> String {
        kind == .magisk && safe ? stoppedTextSafe : stoppedText
    }
    /// The unfinished-update card's line about a safe start, which names
    /// Magisk's modules; none under KernelSU, whose button says it.
    static func unfinishedSafe(_ kind: RootKind) -> String? { kind == .magisk ? unfinishedSafe : nil }
    static func updateText(_ kind: RootKind) -> String { kind == .kernelSU ? kernelSUUpdateText : updateText }
}
