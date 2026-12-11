// SPDX-License-Identifier: GPL-2.0-or-later

import AVFoundation
import AndariumCore
import CallKit
import Foundation

/// The Picture in Picture window of Android's whole display, as Andarium keeps
/// it: armed (`GuestPictureInPicture`, which iOS starts on its own as the
/// application leaves where the person allows it) while the guest plays media
/// or shows video (`PictureInPictureOffer`), and for as long as the guest is
/// kept running for it (`PauseController`), which it tells what the window
/// does. Its playback session does not mix with other audio, so that Andarium
/// is the Now Playing application while it shows.
@MainActor
final class LivePictureInPicture: PictureInPictureEvents, BackgroundWindow {
    let window: GuestPictureInPicture
    /// The policy told what the window does, and asked for the run's state.
    weak var pause: PauseController?
    /// What offers the window.
    private(set) var offer = PictureInPictureOffer()
    private let session = AudioSessionObserver()
    private let calls = CallProbe()

    /// A test gives it a window with a runtime and a system of its own.
    init(window: GuestPictureInPicture? = nil) {
        let window = window ?? GuestPictureInPicture(
            configuration: GuestPictureInPicture.Configuration(logPrefix: "Andarium: ", mixesWithOthers: false))
        self.window = window
        window.events = self
        window.wanted = { [weak self] in self?.wanted ?? false }
    }

    /// The policy that keeps the guest for the window: it asks the window's
    /// state at the edge, and hears the audio session and the calls.
    func attach(_ pause: PauseController) {
        self.pause = pause
        pause.window = self
        pause.callConnected = { [calls] in calls.isCallConnected }
        pause.onPhaseChange = { [weak self] in self?.window.refresh() }
        session.onEvent = { [weak pause] event in
            switch event {
            case .interruptionBegan: pause?.audioInterruptionBegan()
            case .interruptionEnded: pause?.audioInterruptionEnded()
            case .routeLost: pause?.audioRouteLost()
            }
        }
        session.start()
    }

    /// The window is armed while it is offered, and stays while the guest is
    /// kept running for it or iOS shows it.
    private var wanted: Bool {
        offer.offers || window.isActive || (pause?.keepsGuestRunning ?? false)
    }

    /// Changes what Android does that offers the window, and tells the policy
    /// whether sound plays.
    func update(_ change: (inout PictureInPictureOffer) -> Void) {
        var next = offer
        change(&next)
        guard next != offer else { return }
        let soundChanged = next.soundOrMedia != offer.soundOrMedia
        offer = next
        if soundChanged { pause?.soundChanged(playing: next.soundOrMedia) }
        window.refresh()
    }

    // MARK: The run

    func guestStarted() {
        offer.guestRunning = true
        window.guestRunningChanged(true)
    }

    /// The run is over: a window of it has nothing left to show.
    func guestEnded() {
        offer = PictureInPictureOffer()
        pause?.soundChanged(playing: false)
        window.guestRunningChanged(false)
    }

    // MARK: BackgroundWindow

    var state: BackgroundWindowState {
        if window.isActive { return .active }
        return window.canStart ? .possible : .none
    }

    func close() {
        window.stop()
    }

    // MARK: PictureInPictureEvents

    /// A window iOS shows after the policy paused the guest behind the edge
    /// (it did not show in time) is not taken, and the window closes.
    @discardableResult
    func pictureInPictureDidStart() -> Bool {
        pause?.windowDidStart() ?? false
    }

    func pictureInPictureDidFailToStart() {
        pause?.windowDidFailToStart()
    }

    func pictureInPictureDidStop() {
        pause?.windowDidStop()
        window.refresh()
    }
}

/// What iOS says about the audio session that the window's policy needs: an
/// interruption beginning and ending (a call), and the route's old device
/// going away. The runtime's output does not relay them.
@MainActor
final class AudioSessionObserver {
    enum Event {
        case interruptionBegan, interruptionEnded, routeLost
    }

    var onEvent: ((Event) -> Void)?
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor (Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: session, queue: .main) { notification in
                MainActor.assumeIsolated { body(notification) }
            })
        }
        if #available(iOS 27.0, *) {
            // An interruption is the session becoming inactive with an
            // interruption context; its end is the advice that follows.
            observe(AVAudioSession.didBecomeInactiveNotification) { [weak self] notification in
                let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                    as? AVAudioSession.DeactivationContext
                if context?.interruptionContext != nil { self?.onEvent?(.interruptionBegan) }
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { [weak self] _ in
                self?.onEvent?(.interruptionEnded)
            }
        } else {
            Self.observeLegacyInterruption(observe: observe) { [weak self] in self?.onEvent?($0) }
        }
        observe(AVAudioSession.routeChangeNotification) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)
                .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0.uintValue) }
            if reason == .oldDeviceUnavailable { self?.onEvent?(.routeLost) }
        }
    }

    /// Before iOS 27 one notification says both, by its type.
    @available(iOS, deprecated: 27.0)
    private static func observeLegacyInterruption(
        observe: (Notification.Name, @escaping @MainActor (Notification) -> Void) -> Void,
        tell: @escaping @MainActor (Event) -> Void
    ) {
        observe(AVAudioSession.interruptionNotification) { notification in
            guard let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)
                .flatMap({ AVAudioSession.InterruptionType(rawValue: $0.uintValue) })
            else { return }
            switch type {
            case .began: tell(.interruptionBegan)
            case .ended: tell(.interruptionEnded)
            @unknown default: break
            }
        }
    }
}

/// Whether a call is connected now, as the system says it: an application
/// suspended through a call hears its beginning from the audio session and
/// never its end, and a call that takes no audio session is not heard at all.
@MainActor
final class CallProbe {
    private let observer = CXCallObserver()

    /// Nil where the system has no calls to ask about (an iPad application on
    /// a Mac).
    var isCallConnected: Bool? {
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return nil }
        return observer.calls.contains { !$0.hasEnded }
    }
}
