// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

// MARK: Root

/// Root access (Magisk, or KernelSU) for the guest: one row with a switch and a
/// note under it, in a section of its own after Capabilities. It is shown only
/// while the release this copy carries has root (`AppModel.rootAvailable`), so
/// a copy without it has no trace of the feature; the words follow the root it
/// has (`AppModel.rootKind`). The switch applies at the next start; Home is
/// only shown while Android is stopped. Before a guest exists it is the
/// choice Start sets the guest up with, so its first boot already has root.
struct RootSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.rootAvailable {
            HomeSection(title: RootWords.sectionTitle) {
                RootRow()
            } footer: {
                SectionNote(RootWords.note(model.rootKind))
            }
            .id("root")
        }
    }
}

struct RootRow: View {
    @Environment(AppModel.self) private var model

    /// A key, which is what the person holds to Android as root.
    static let symbol = "key.fill"

    var body: some View {
        OptionRow(
            title: RootWords.rowTitle, symbol: Self.symbol,
            detail: model.rootAttention == .failedStart ? RootWords.paused : nil
        ) {
            Toggle(RootWords.rowTitle, isOn: Binding(
                get: { model.rootOn },
                set: { model.setRoot($0) }
            ))
            .labelsHidden()
            .accessibilityIdentifier("home-root-switch")
        }
    }
}

/// The alert that asks before root is turned on: what a granted app can do.
struct RootWarningAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(
            RootWords.warningTitle,
            isPresented: Binding(
                get: { model.rootWarningShowing },
                set: { if !$0 { model.cancelRootWarning() } }
            )
        ) {
            Button("Turn On") { model.confirmRoot() }
                .accessibilityIdentifier("home-root-warning-turn-on")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RootWords.warningBody(model.rootKind).keepingTogether)
        }
    }
}

extension View {
    func rootWarningAlert() -> some View { modifier(RootWarningAlert()) }
}

/// What Home owes the person after a start with root that did not finish
/// (`RootFallbackRule`): paused with its ways out (with KernelSU also a start
/// in its safe mode and one without root), turned off, or a start the person
/// stopped. Only where the release carries root.
struct RootNoticeCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.rootAvailable, let attention = model.rootAttention {
            switch attention {
            case .failedStart:
                NoticeCard(
                    symbol: "exclamationmark.triangle.fill", color: .orange,
                    title: RootWords.pausedTitle, text: RootWords.pausedText(model.rootKind),
                    action: NoticeAction(
                        label: RootWords.tryAgain, identifier: "root-notice-try-again",
                        perform: { withAnimation { model.tryRootAgain() } }),
                    secondAction: NoticeAction(
                        label: RootWords.turnOff, identifier: "root-notice-turn-off",
                        perform: { withAnimation { model.setRoot(false) } }),
                    moreActions: model.rootKind == .kernelSU ? kernelSUWaysOut : []
                )
                .accessibilityIdentifier("home-root-notice")
            case .turnedOffAfterFailure:
                NoticeCard(
                    symbol: "key.fill", color: .orange,
                    title: RootWords.turnedOffTitle, text: RootWords.turnedOffText,
                    onClose: { withAnimation { model.dismissRootNotice() } }
                )
                .accessibilityIdentifier("home-root-notice")
            case .stoppedStart:
                NoticeCard(
                    symbol: "stop.circle.fill", color: .orange,
                    title: RootWords.stoppedTitle, text: RootWords.stoppedText,
                    action: NoticeAction(
                        label: RootWords.startWithoutRoot, identifier: "root-notice-start-without",
                        perform: { model.start(.normal, withoutRoot: true) }),
                    onClose: { withAnimation { model.dismissRootNotice() } }
                )
                .accessibilityIdentifier("home-root-notice")
            }
        }
    }

    /// KernelSU's further ways out of a pause: one start in its safe mode, to
    /// remove a module in the manager, and one start without root.
    private var kernelSUWaysOut: [NoticeAction] {
        [
            NoticeAction(
                label: RootWords.startInSafeMode, identifier: "root-notice-safe-mode",
                perform: { model.startRootSafeMode() }),
            NoticeAction(
                label: RootWords.startWithoutRoot, identifier: "root-notice-start-without",
                perform: { model.start(.normal, withoutRoot: true) }),
        ]
    }
}
