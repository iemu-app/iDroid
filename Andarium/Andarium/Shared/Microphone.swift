// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation

/// What the system says about Andarium's use of the microphone, and the one
/// call that can ask. The device application reads iOS; a test gives its own.
protocol MicrophoneAccessSource {
    /// The access now. Reading it never shows a prompt.
    var state: MicrophoneState { get }
    /// Asks the person, which iOS does only while they have not answered
    /// before; otherwise it answers with what they said. `answered` runs on
    /// the main actor.
    func request(_ answered: @escaping @MainActor @Sendable (MicrophoneState) -> Void)
}

/// What the guest's recording gets, as the runtime reports it.
enum MicrophoneCapture: Equatable {
    /// Android does not record.
    case idle
    /// Android records and hears the microphone.
    case recording
    /// Android records and gets silence: the choice is off, or iOS has not
    /// allowed Andarium to record.
    case silenced
}

/// The Microphone setting's conversation with the system, for the device
/// application and the Simulator preview alike: choosing on asks iOS at once,
/// the first time, and Android's first use under ask does (`AppModel.guestUses`);
/// an answer, or access the person gave or took away in Settings, goes to the
/// model, which keeps the choice; and the guest hears the microphone only while
/// the model says it is open (`AppModel.microphoneOpen`).
@MainActor
final class MicrophoneController {
    private weak var model: AppModel?
    private let source: any MicrophoneAccessSource
    private let handOver: @MainActor (Bool) -> Void
    /// The guest runs unseen and its microphone is closed whatever the switch
    /// says: iOS would keep recording for a background audio session.
    private var closedInBackground = false

    /// `tell` hands the guest its microphone.
    init(model: AppModel, source: any MicrophoneAccessSource, tell: @escaping @MainActor (Bool) -> Void) {
        self.model = model
        self.source = source
        handOver = tell
        model.microphoneState = source.state
    }

    /// `tell` hands the guest its microphone: on only while the model says it
    /// is open, never while access is out of reach, and never while the guest
    /// runs unseen.
    private func tell(_ on: Bool) {
        handOver(on && !closedInBackground)
    }

    /// The guest runs unseen (`true`: the guest records silence) or is back
    /// (`false`: the microphone is as the model says).
    func setClosedInBackground(_ closed: Bool) {
        closedInBackground = closed
        tell(model?.microphoneOpen ?? false)
    }

    /// The choice changed, or Android uses the microphone under ask, and the
    /// model has stored the choice: the guest follows it. `asking` asks iOS
    /// where it has not asked the person yet, and the guest hears nothing
    /// until they have answered.
    func update(asking: Bool) {
        let access = source.state
        model?.microphoneState = access
        if asking, access == .notAsked {
            tell(false)
            source.request { [weak self] answer in self?.answered(answer) }
        } else {
            tell(model?.microphoneOpen ?? false)
        }
    }

    /// Looks at the permission again: at launch and whenever Andarium becomes
    /// active, since the person may have changed it in Settings.
    func refresh() {
        answered(source.state)
    }

    /// A run starts: the guest follows the choice as it is now.
    func guestStarting() {
        tell(model?.microphoneOpen ?? false)
    }

    /// iOS's answer, or Andarium's access as the person left it in Settings:
    /// the model keeps the choice, and the guest follows it.
    private func answered(_ state: MicrophoneState) {
        guard let model else { return }
        model.microphoneAccessChanged(state)
        tell(model.microphoneOpen)
    }
}
