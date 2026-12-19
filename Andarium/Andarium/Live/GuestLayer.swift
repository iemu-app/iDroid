// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit

/// The guest's display, kept under the boot and the run so it is one view
/// from the first frame to the last. The runtime draws into it; the boot
/// screen covers it until the guest has something to show. A normal start in
/// a scene that fills its screen draws it over the whole screen, under the
/// sensor housing and the home indicator, which Android keeps clear of itself
/// (`GuestDisplayCutout`); a window keeps it inside the safe area.
struct GuestLayer: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let area = model.guestArea
        // Until the view is in a scene, the scene is taken to be a window,
        // which is the system's own default.
        let coversScreen = model.sceneCoversScreen
        // A normal run in a scene that covers its screen draws the guest over
        // the whole screen (`AppModel.sessionCoversScreen`), and so does any
        // area that places it in window coordinates.
        let fills = area != nil || model.sessionCoversScreen
        ZStack {
            // Home states the resolution the guest will get, which is this
            // display's size at the choice, so the display's size is read
            // whether or not the guest is shown.
            DisplayAreaProbe(cornerEdges: SceneCoverage.cornerOffsetEdges(coversScreen: coversScreen))
            if showsGuest {
                // On a display that folds the plan places the guest in window
                // coordinates: the whole screen, the safe area of a window, or
                // the upper half while the device stands; on any other display
                // the screen area's rectangle does, once the rule gives the
                // guest more than the safe area (`AppModel.guestArea`). The
                // view keeps its place in the tree whatever the display, so a
                // reading that arrives late never replaces it; while neither
                // places the guest the frame and the offset are none.
                GeometryReader { geo in
                    let centre = CGPoint(x: geo.frame(in: .global).midX, y: geo.frame(in: .global).midY)
                    ZStack {
                        Color.black.ignoresSafeArea()
                        display
                            .frame(width: area?.width, height: area?.height)
                            .background { pictureInPictureAnchor }
                            .offset(x: area.map { $0.midX - centre.x } ?? 0, y: area.map { $0.midY - centre.y } ?? 0)
                            // In a window, iPadOS draws its window controls over the
                            // top-left corner of the content, which would cover the
                            // guest's status bar; the system knows where they are. A
                            // scene that covers the screen has none.
                            .containerCornerOffset(SceneCoverage.cornerOffsetEdges(coversScreen: coversScreen), sizeToFit: true)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .ignoresSafeArea(fills ? .all : [])
            }
        }
        .background {
            SceneCoverageReader { model.sceneCoversScreen = $0 }
        }
    }

    /// The view for a region the guest leaves to the device: the web view of
    /// an Android WebView, the native launcher's Home, or, for a region
    /// nothing here fills, a plain block with its id.
    @MainActor
    private static func regionView(_ id: UInt32) -> UIView? {
        if let web = GuestWebViews.shared.view(for: Int(id)) { return web }
        if let home = NativeLauncher.regionView(Int(id)) { return home }
        let view = UIView()
        view.backgroundColor = .systemTeal
        let label = UILabel()
        label.text = "\(id)"
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .largeTitle)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        return view
    }

    /// Holds the layer of the Picture in Picture window in the view hierarchy,
    /// behind the guest's display: iOS starts the window on its own only for a
    /// layer that is on screen.
    @ViewBuilder
    private var pictureInPictureAnchor: some View {
        if let runtime = model.driver as? LiveRuntime {
            GuestPictureInPictureAnchor(window: runtime.background.window)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var display: GuestDisplayView {
        var display = GuestDisplayView(
            scale: model.resolution,
            accessibility: accessibility,
            // The application's views under the regions the guest leaves to
            // it.
            displayLayerView: Self.regionView,
            // Android gets a copy of every touch on a view of its screen
            // that iOS draws, which its owner of the region drops: a web
            // page's (where the guest's WebViews take copies) and Home's.
            // What reacts to touches on the iOS side is `SessionTouches`.
            regionTouchCopy: { id, _ in
                GuestWebViews.shared.copiesTouch(region: Int(id)) ?? (NativeLauncher.regionView(Int(id)) != nil)
            },
            // The hardware keyboard and mouse: the display takes the
            // keys and the system pointer, except while a sheet or an
            // alert needs them.
            hardwareInput: (model.driver as? LiveRuntime)?.keyboardMouse.input,
            hardwareFocus: model.guestHasKeys
        ) { view, geometry in
            (model.driver as? LiveRuntime)?.viewDidLayout(view, geometry)
        }
        // A UI test's launch sees which touches reach the guest's
        // touchscreen.
        display.contactDidChange = { [model] slot, pressed in
            model.inputProbe?.record("touch \(slot) \(pressed ? "down" : "up")")
        }
        // An Apple Pencil is the guest's stylus where the guest has one.
        display.stylus = (model.driver as? LiveRuntime)?.stylus
        return display
    }

    /// Android's screen for VoiceOver while the session shows it; the boot
    /// screen covers it before. Touches go straight through while Android's
    /// screen reader is on, which then speaks instead of VoiceOver.
    private var accessibility: GuestDisplayAccessibility? { Self.accessibility(of: model) }

    /// How the display reads for VoiceOver, from the model: Android's own
    /// elements while the bridge to its accessibility tree is on
    /// (`GuestAccessibility`), one direct-touch element in its direct touch;
    /// otherwise the state of the screen reader as its value, a hint that
    /// says what touching does and how to come back, and direct touch
    /// exactly while the screen reader is on.
    static func accessibility(of model: AppModel) -> GuestDisplayAccessibility? {
        guard case .running = model.phase else { return nil }
        if let bridge = (model.driver as? LiveRuntime)?.hostServices.accessibility, bridge.state.isOn {
            if bridge.state.showsElements {
                return GuestDisplayAccessibility(label: ScreenReaderWords.displayLabel, content: bridge)
            }
            return GuestDisplayAccessibility(
                label: ScreenReaderWords.displayLabel, value: AccessibilityBridgeWords.directTouchValue,
                hint: AccessibilityBridgeWords.directTouchHint(model.session.keysEdge),
                directTouch: true, takesFocus: model.displayMayTakeFocus)
        }
        let reader = model.session.reader
        return GuestDisplayAccessibility(
            label: ScreenReaderWords.displayLabel,
            value: model.offersScreenReader && !reader.displayWaitsForRead ? ScreenReaderWords.displayValue(reader) : nil,
            hint: model.offersScreenReader ? ScreenReaderWords.displayHint(reader, edge: model.session.keysEdge) : nil,
            directTouch: reader.isOn,
            takesFocus: reader.isOn && model.displayMayTakeFocus)
    }

    private var showsGuest: Bool { model.phase.showsGuestDisplay }
}
