// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreHaptics
import Foundation

private nonisolated struct VibratorConnector: GuestStreamOpener {
    func openStream() throws -> Int32 {
        let descriptor = kernarium_runtime_loader_connect_vsock(VibrationStream.port, 250)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: -descriptor) ?? .EIO) }
        return descriptor
    }
}

/// The guest's vibrator, played on the device's haptics while the guest runs
/// and the application is active. A device without haptics (an iPad) takes no
/// connection, so the guest's vibrations go nowhere.
@MainActor
final class GuestHaptics {
    private var stream: VibrationStream?
    private var engine: CHHapticEngine?
    private var player: CHHapticAdvancedPatternPlayer?
    /// The amplitude Android last set, 0...1; one-shots without their own use it.
    private var amplitude: Float = 1

    private static let supported = CHHapticEngine.capabilitiesForHardware().supportsHaptics

    func update(running: Bool, active: Bool) {
        let wanted = running && active && Self.supported
        if wanted, stream == nil {
            let stream = VibrationStream(opener: VibratorConnector()) { [weak self] command in
                guard let self else { return }
                Task { @MainActor in self.play(command) }
            }
            self.stream = stream
            stream.start()
        } else if !wanted, let stream {
            stream.stop()
            self.stream = nil
            stopPlayer()
            engine?.stop()
            engine = nil
        }
    }

    private func readyEngine() -> CHHapticEngine? {
        if let engine { return engine }
        guard let made = try? CHHapticEngine() else { return nil }
        made.isAutoShutdownEnabled = true
        made.resetHandler = { [weak self] in
            Task { @MainActor in
                self?.player = nil
                try? self?.engine?.start()
            }
        }
        made.stoppedHandler = { [weak self] _ in
            Task { @MainActor in self?.player = nil }
        }
        engine = made
        return made
    }

    private func play(_ command: VibrationCommand) {
        switch command {
        case let .on(milliseconds, level):
            let intensity = level.map { Float($0) / 255 } ?? amplitude
            playContinuous(seconds: TimeInterval(milliseconds) / 1000, intensity: intensity)
        case .off:
            stopPlayer()
        case let .amplitude(level):
            amplitude = Float(level) / 255
            try? player?.sendParameters(
                [CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: amplitude, relativeTime: 0)],
                atTime: CHHapticTimeImmediate)
        case let .effect(effect, strength):
            playEffect(effect, strength: strength)
        }
    }

    private func playContinuous(seconds: TimeInterval, intensity: Float) {
        let event = CHHapticEvent(
            eventType: .hapticContinuous,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.5),
            ],
            relativeTime: 0, duration: seconds)
        start([event], advanced: true)
    }

    /// Android's predefined effects as transients: how hard and how sharp
    /// each one is, scaled by its strength.
    private func playEffect(_ effect: VibrationEffect, strength: VibrationStrength) {
        let scale: Float = switch strength {
        case .light: 0.5
        case .medium: 0.75
        case .strong: 1
        }
        let (intensity, sharpness, times): (Float, Float, [TimeInterval]) = switch effect {
        case .tick: (0.5, 0.9, [0])
        case .click: (0.8, 0.8, [0])
        case .pop: (0.6, 1, [0])
        case .heavyClick: (1, 0.6, [0])
        case .thud: (1, 0.2, [0])
        case .doubleClick: (0.8, 0.8, [0, 0.1])
        }
        let events = times.map {
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity * scale),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                ],
                relativeTime: $0)
        }
        start(events, advanced: false)
    }

    private func start(_ events: [CHHapticEvent], advanced: Bool) {
        guard let engine = readyEngine() else { return }
        do {
            try engine.start()
            let pattern = try CHHapticPattern(events: events, parameters: [])
            if advanced {
                stopPlayer()
                let made = try engine.makeAdvancedPlayer(with: pattern)
                player = made
                try made.start(atTime: CHHapticTimeImmediate)
            } else {
                try engine.makePlayer(with: pattern).start(atTime: CHHapticTimeImmediate)
            }
        } catch {
            print("Andarium: a vibration did not play: \(error)")
        }
    }

    private func stopPlayer() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
    }
}
