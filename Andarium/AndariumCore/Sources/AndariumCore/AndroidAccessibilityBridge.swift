// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// When the device's assistive technologies read Android through its own
/// accessibility tree (`a11y`), and how. The bridge is on while a guest that
/// offers it runs and VoiceOver or Switch Control is on, while the person
/// keeps it on for the others (Voice Control, Full Keyboard Access), which
/// the system does not report, or while a test forces it. Android explores
/// by touch only under VoiceOver, which then takes every touch itself;
/// elsewhere, and in direct touch, touches reach Android as they are.
public struct AndroidAccessibilityBridgeState: Equatable, Sendable {
    /// The connected guest's host services offer `a11y`.
    public var guestOffers = false
    public var voiceOver = false
    public var switchControl = false
    /// The person's choice: on without VoiceOver or Switch Control.
    public var alwaysOn = false
    /// A test's launch turns it on (`ANDARIUM_ACCESSIBILITY_BRIDGE=1`).
    public var forced = false
    /// The person asked for touches straight to Android, for an
    /// application that gives no elements (a game).
    public var directTouch = false

    public init(
        guestOffers: Bool = false, voiceOver: Bool = false, switchControl: Bool = false, alwaysOn: Bool = false,
        forced: Bool = false, directTouch: Bool = false
    ) {
        self.guestOffers = guestOffers
        self.voiceOver = voiceOver
        self.switchControl = switchControl
        self.alwaysOn = alwaysOn
        self.forced = forced
        self.directTouch = directTouch
    }

    public var isOn: Bool { guestOffers && (voiceOver || switchControl || alwaysOn || forced) }

    /// Android's display shows the elements of its tree.
    public var showsElements: Bool { isOn && !directTouch }

    /// Android's display is one element whose touches go straight to Android.
    public var showsDirectTouch: Bool { isOn && directTouch }

    /// Android explores by touch: VoiceOver drives it through the elements.
    public var explores: Bool { showsElements && voiceOver }

    /// What the guest is told.
    public var message: AndroidAccessibilityMessage { .state(on: isOn, explore: explores) }
}

/// Where the guest's screen lies in a view: the view's rectangle of one guest
/// pixel at the screen's corner gives the origin and the scale.
public struct GuestPixelMapping: Equatable, Sendable {
    public var origin: CGPoint
    /// View points per guest pixel.
    public var scale: CGSize

    public init(origin: CGPoint, scale: CGSize) {
        self.origin = origin
        self.scale = scale
    }

    /// From the view's rectangle for the guest pixel at (0, 0); nil while the
    /// display shows nothing.
    public init?(unitPixel rect: CGRect?) {
        guard let rect, rect.width > 0, rect.height > 0, rect.origin.x.isFinite, rect.origin.y.isFinite else {
            return nil
        }
        self.init(origin: rect.origin, scale: rect.size)
    }

    public func viewRect(_ rect: AndroidRect) -> CGRect {
        CGRect(
            x: origin.x + CGFloat(rect.left) * scale.width, y: origin.y + CGFloat(rect.top) * scale.height,
            width: CGFloat(rect.width) * scale.width, height: CGFloat(rect.height) * scale.height)
    }
}

extension AndroidAccessibilityElement.Value {
    /// The element's value as VoiceOver reads it: "1" or "0" for a toggle,
    /// which it speaks as on or off, and a percentage in `locale`'s form.
    public func spoken(locale: Locale = .current) -> String {
        switch self {
        case let .text(text): text
        case let .toggle(on): on ? "1" : "0"
        case let .fraction(fraction): fraction.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        }
    }
}
