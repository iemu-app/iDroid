// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CryptoKit
import Foundation
import LocalAuthentication

private nonisolated struct FingerprintConnector: GuestStreamOpener {
    func openStream() throws -> Int32 {
        let descriptor = kernarium_runtime_loader_connect_vsock(AuthenticationStream.port, 250)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: -descriptor) ?? .EIO) }
        return descriptor
    }
}

/// The device owner's biometrics as the guest's fingerprint sensor
/// (`AuthenticationStream`). While the guest runs it knows whether the device
/// can authenticate its owner (Face ID, Touch ID or Optic ID) and a digest of
/// the enrolled set, and an Android app's authentication asks the owner. Only
/// biometrics count, never the passcode. The state is taken again whenever
/// the application becomes active, since the owner can change the enrolled
/// set in Settings meanwhile, and after an evaluation that locked out or
/// found the biometrics unavailable.
@MainActor
final class GuestAuthentication {
    private var stream: AuthenticationStream?
    private var active = false
    /// The evaluations that run, by the guest's request number.
    private var evaluations: [UInt32: LAContext] = [:]

    /// The owner's biometrics answer only while the guest runs. The system's
    /// prompt itself makes the application inactive, so an evaluation that
    /// runs never ends because of it.
    func update(running: Bool, active: Bool) {
        let becameActive = active && !self.active
        self.active = active
        if running, stream == nil {
            let stream = AuthenticationStream(opener: FingerprintConnector()) { [weak self] request in
                guard let self else { return }
                Task { @MainActor in self.handle(request) }
            }
            self.stream = stream
            stream.start(state: Self.currentState())
        } else if !running, let stream {
            stream.stop()
            self.stream = nil
            for context in evaluations.values { context.invalidate() }
            evaluations.removeAll()
        } else if becameActive {
            stream?.update(Self.currentState())
        }
    }

    private func handle(_ request: AuthenticationRequest) {
        switch request {
        case let .authenticate(number):
            let context = LAContext()
            // Biometrics only: the prompt offers no passcode.
            context.localizedFallbackTitle = ""
            evaluations[number] = context
            context.evaluatePolicy(
                .deviceOwnerAuthenticationWithBiometrics,
                localizedReason: String(localized: "An app in Android asks you to confirm it’s you.")
            ) { [weak self] accepted, error in
                guard let self else { return }
                let outcome = accepted ? AuthenticationOutcome.accepted : Self.outcome(error)
                Task { @MainActor in self.finish(number, outcome) }
            }
        case let .cancel(number):
            evaluations.removeValue(forKey: number)?.invalidate()
        }
    }

    private func finish(_ number: UInt32, _ outcome: AuthenticationOutcome) {
        // A canceled request's answer goes nowhere.
        guard evaluations.removeValue(forKey: number) != nil, let stream else { return }
        stream.answer(number, outcome)
        if outcome == .lockedOut || outcome == .unavailable {
            stream.update(Self.currentState())
        }
    }

    private nonisolated static func outcome(_ error: (any Error)?) -> AuthenticationOutcome {
        guard let code = (error as? LAError)?.code else { return .unavailable }
        switch code {
        case .authenticationFailed: return .rejected
        // An application in the background can show no prompt, which cancels the
        // request rather than finding no biometrics.
        case .userCancel, .systemCancel, .appCancel, .userFallback, .notInteractive: return .canceled
        case .biometryLockout: return .lockedOut
        default: return .unavailable
        }
    }

    /// Whether the device can authenticate its owner with biometrics now, or
    /// could once the owner enters the passcode, and the digest of the
    /// enrolled set either way.
    private static func currentState() -> AuthenticationState {
        let context = LAContext()
        var error: NSError?
        let usable = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let lockedOut = !usable && error?.domain == LAErrorDomain
            && error?.code == LAError.Code.biometryLockout.rawValue
        guard usable || lockedOut, let hash = context.domainState.biometry.stateHash else { return .none }
        return AuthenticationState(lockedOut: lockedOut, digest: Data(SHA256.hash(data: hash))) ?? .none
    }
}
