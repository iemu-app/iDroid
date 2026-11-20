// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import MetalKit
import SwiftUI
import UIKit

struct GuestDisplayGeometry {
    let pixelSize: CGSize
    let dotsPerInch: UInt32
}

/// A region of the guest's display that the guest left transparent for a view
/// of the application's own: the id the guest named it by, its frame in guest
/// pixels, its order among the regions (lowest first) and its opacity.
struct GuestDisplayLayer: Equatable {
    let id: UInt32
    let rect: CGRect
    let z: UInt32
    let alpha: CGFloat
}

struct GuestDisplayView: UIViewControllerRepresentable {
    @Binding var keyboardVisible: Bool
    let retinaMode: Bool
    /// Told each time touches begin on the display, after their contacts have
    /// gone to the guest. An application that draws controls over the display
    /// uses it to put them away when a touch lands on the guest instead.
    var touchDidBegin: (@MainActor () -> Void)?
    /// The application's view for a region of the display the guest leaves to
    /// it, by the region's id; nil leaves the region empty. The view stays the
    /// application's: it is put under the guest's display while the region is
    /// shown and taken out when the region goes.
    var displayLayerView: (@MainActor (UInt32) -> UIView?)?
    let viewDidLayout: @MainActor (
        GuestMetalView,
        GuestDisplayGeometry
    ) -> Void

    func makeUIViewController(context: Context) -> GuestDisplayViewController {
        let view = GuestMetalView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.viewDidLayout = viewDidLayout
        view.touchDidBegin = touchDidBegin
        view.retinaMode = retinaMode
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = false
        view.isMultipleTouchEnabled = true
        let controller = GuestDisplayViewController(metalView: view)
        controller.displayLayerView = displayLayerView
        return controller
    }

    func updateUIViewController(
        _ controller: GuestDisplayViewController,
        context: Context
    ) {
        let view = controller.metalView
        controller.displayLayerView = displayLayerView
        view.touchDidBegin = touchDidBegin
        view.retinaMode = retinaMode
        view.setKeyboardVisible(keyboardVisible)
        view.reportLayout()
    }

    static func dismantleUIViewController(
        _ controller: GuestDisplayViewController,
        coordinator: ()
    ) {
        controller.metalView.cancelTrackedTouches()
        controller.metalView.finishHostResize()
        controller.metalView.stopDisplayLayers()
        controller.metalView.resignFirstResponder()
    }
}



final class GuestDisplayViewController: UIViewController {
    let metalView: GuestMetalView
    var displayLayerView: (@MainActor (UInt32) -> UIView?)?
    /// The views of the display's regions, under the guest's display.
    private let layerHost = UIView()
    private var layerViews: [UInt32: UIView] = [:]
    private var resizeHold = GuestResizeHold()
    private var sceneGeometryObservation: NSKeyValueObservation?

    init(metalView: GuestMetalView) {
        self.metalView = metalView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = UIView()
        container.backgroundColor = .clear
        layerHost.backgroundColor = .clear
        layerHost.frame = container.bounds
        layerHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        metalView.frame = container.bounds
        metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(layerHost)
        container.addSubview(metalView)
        view = container
        metalView.displayLayersDidChange = { [weak self] view, layers in
            self?.place(layers, in: view)
        }
    }

    /// Puts each region's view under its region, in the regions' order, and
    /// takes out the views of the regions that went. It runs in the
    /// transaction that shows the frame, so the views move with it.
    private func place(_ layers: [GuestDisplayLayer], in metalView: GuestMetalView) {
        var shown = Set<UInt32>()
        for layer in layers.sorted(by: { $0.z < $1.z }) {
            guard let frame = metalView.viewRect(forGuestPixels: layer.rect) else { continue }
            let view: UIView
            if let existing = layerViews[layer.id] {
                view = existing
            } else if let made = displayLayerView?(layer.id) {
                view = made
                layerViews[layer.id] = made
            } else {
                continue
            }
            shown.insert(layer.id)
            if view.superview !== layerHost { layerHost.addSubview(view) }
            layerHost.bringSubviewToFront(view)
            view.frame = layerHost.convert(frame, from: metalView)
            view.alpha = layer.alpha
        }
        for (id, view) in layerViews where !shown.contains(id) {
            view.removeFromSuperview()
            layerViews[id] = nil
        }
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        let (token, action) = resizeHold.transitionWillBegin()
        perform(action)
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.perform(self.resizeHold.transitionDidComplete(token: token))
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard sceneGeometryObservation == nil,
              let scene = view.window?.windowScene else { return }
        // An interactive window resize reports no transition of its own to
        // hold across, so the scene's geometry says when the gesture runs.
        sceneGeometryObservation = scene.observe(
            \.effectiveGeometry, options: [.initial, .new]
        ) { [weak self] scene, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.perform(self.resizeHold.interactiveResizeChanged(
                    scene.effectiveGeometry.isInteractivelyResizing
                ))
            }
        }
    }

    private func perform(_ action: GuestResizeHold.Action) {
        switch action {
        case .none: break
        case .begin: metalView.beginHostResize()
        case .finish: metalView.finishHostResize()
        }
    }
}



private extension Notification.Name {
    static let guestDisplayResizeWillBegin = Notification.Name(
        "org.linux-um-darwin.guest-display-resize-will-begin"
    )
    static let guestDisplayResizeDidEnd = Notification.Name(
        "org.linux-um-darwin.guest-display-resize-did-end"
    )
}

final class GuestMetalView: MTKView, UIKeyInput {
    var viewDidLayout: (@MainActor (
        GuestMetalView,
        GuestDisplayGeometry
    ) -> Void)?
    var touchDidBegin: (@MainActor () -> Void)?
    var retinaMode = false
    @objc private(set) var umlGuestResizeInProgress = false
    private var touchContacts = GuestTouchContacts<ObjectIdentifier>()
    private var guestContentSize: CGSize?
    /// Told, in the transaction that shows each frame with regions, where the
    /// display's regions are.
    var displayLayersDidChange: (@MainActor (GuestMetalView, [GuestDisplayLayer]) -> Void)?
    /// The regions of the frame last shown.
    private(set) var displayLayers: [GuestDisplayLayer] = []
    private var receivesDisplayLayers = false

    override var canBecomeFirstResponder: Bool { true }
    // While the guest has the keyboard focus, three fingers are the guest's
    // touches, not UIKit's undo, redo, copy and paste gestures.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    var hasText: Bool { true }
    var keyboardType: UIKeyboardType = .asciiCapable
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartDashesType: UITextSmartDashesType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    override func layoutSubviews() {
        super.layoutSubviews()
        reportLayout()
    }

    func reportLayout() {
        guard let screen = window?.screen else { return }
        let scale = retinaMode ? screen.nativeScale : 1
        guard bounds.width > 0, bounds.height > 0,
              scale.isFinite, scale > 0 else { return }
        // SwiftUI supplies safe-area-excluded point bounds. Point-resolution
        // mode maps them directly to guest pixels; Retina mode converts them
        // to physical backing pixels, including fractional native scales.
        let pixelSize = CGSize(
            width: (bounds.width * scale).rounded(.down),
            height: (bounds.height * scale).rounded(.down)
        )
        guard pixelSize.width >= 1, pixelSize.height >= 1 else { return }
        drawableSize = pixelSize
        let dotsPerInch = UInt32(
            (CGFloat(160) * scale).rounded()
        )
        viewDidLayout?(
            self,
            GuestDisplayGeometry(
                pixelSize: pixelSize,
                dotsPerInch: dotsPerInch
            )
        )
    }

    func beginHostResize() {
        guard !umlGuestResizeInProgress else { return }
        umlGuestResizeInProgress = true
        NotificationCenter.default.post(
            name: .guestDisplayResizeWillBegin,
            object: self
        )
    }

    func finishHostResize() {
        guard umlGuestResizeInProgress else { return }
        reportLayout()
        umlGuestResizeInProgress = false
        NotificationCenter.default.post(
            name: .guestDisplayResizeDidEnd,
            object: self
        )
    }

    @objc(umlSetGuestDisplayWidth:height:)
    func setGuestDisplay(width: UInt32, height: UInt32) {
        cancelTrackedTouches()
        startDisplayLayers()
        guard width > 0, height > 0 else {
            guestContentSize = nil
            return
        }
        guestContentSize = CGSize(
            width: CGFloat(width),
            height: CGFloat(height)
        )
    }

    /// The guest's screen inside the drawable, in drawable pixels, and the
    /// drawable pixels per guest pixel.
    private var guestViewport: (rect: CGRect, scale: CGFloat)? {
        let content = guestContentSize ?? drawableSize
        guard let rect = GuestDisplayViewport.aspectFit(contentSize: content, in: drawableSize),
              content.width > 0 else { return nil }
        return (rect, rect.width / content.width)
    }

    /// Asks the runtime, which is loaded once the guest has a display, for
    /// the regions of each frame. The view stays registered until
    /// stopDisplayLayers(), so the runtime's context outlives no view.
    private func startDisplayLayers() {
        guard !receivesDisplayLayers else { return }
        receivesDisplayLayers = true
        kernarium_runtime_loader_set_display_layers_callback(
            guestDisplayLayersCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    func stopDisplayLayers() {
        guard receivesDisplayLayers else { return }
        receivesDisplayLayers = false
        kernarium_runtime_loader_set_display_layers_callback(nil, nil)
        receiveDisplayLayers([])
    }

    fileprivate func receiveDisplayLayers(_ layers: [GuestDisplayLayer]) {
        guard layers != displayLayers else { return }
        displayLayers = layers
        displayLayersDidChange?(self, layers)
    }

    /// A point of this view in the guest's pixels, or nil outside the guest's
    /// screen.
    private func guestPoint(forViewPoint point: CGPoint) -> CGPoint? {
        guard let (viewport, scale) = guestViewport, scale > 0,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let drawable = CGPoint(
            x: point.x * drawableSize.width / bounds.width,
            y: point.y * drawableSize.height / bounds.height
        )
        guard viewport.contains(drawable) else { return nil }
        return CGPoint(
            x: (drawable.x - viewport.minX) / scale,
            y: (drawable.y - viewport.minY) / scale
        )
    }

    /// A touch inside a region where the guest's frame is transparent belongs
    /// to the application's view under it; anywhere else, to the guest.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        guard !displayLayers.isEmpty, let guest = guestPoint(forViewPoint: point),
              displayLayers.contains(where: { $0.rect.contains(guest) }) else { return true }
        let alpha = kernarium_runtime_loader_display_alpha_at(
            Int32(guest.x.rounded(.down)), Int32(guest.y.rounded(.down))
        )
        return alpha < 0 || alpha >= 128
    }

    /// A rectangle of the guest's screen, in guest pixels, in this view's
    /// points.
    func viewRect(forGuestPixels rect: CGRect) -> CGRect? {
        guard let (viewport, scale) = guestViewport,
              bounds.width > 0, bounds.height > 0,
              drawableSize.width > 0, drawableSize.height > 0 else { return nil }
        let x = bounds.width / drawableSize.width
        let y = bounds.height / drawableSize.height
        return CGRect(
            x: (viewport.minX + rect.minX * scale) * x,
            y: (viewport.minY + rect.minY * scale) * y,
            width: rect.width * scale * x,
            height: rect.height * scale * y
        )
    }

    /// The rows of the guest's screen, in guest pixels, that lie below `y`
    /// in this view's points.
    func guestRowsCovered(below y: CGFloat) -> Int {
        guard let (viewport, scale) = guestViewport, bounds.height > 0, scale > 0, y.isFinite else { return 0 }
        let drawableY = y * drawableSize.height / bounds.height
        let covered = (viewport.maxY - max(drawableY, viewport.minY)) / scale
        return covered > 0 ? Int(covered.rounded(.up)) : 0
    }

    func setKeyboardVisible(_ visible: Bool) {
        if visible {
            becomeFirstResponder()
        } else {
            resignFirstResponder()
        }
    }

    func insertText(_ text: String) {
        for character in text {
            guard let stroke = LinuxKeyboard.stroke(for: character) else {
                print("Kernarium: unsupported keyboard character \(character)")
                continue
            }
            if stroke.shifted {
                sendKey(code: LinuxKeyboard.leftShift, pressed: true)
            }
            sendKey(code: stroke.code, pressed: true)
            sendKey(code: stroke.code, pressed: false)
            if stroke.shifted {
                sendKey(code: LinuxKeyboard.leftShift, pressed: false)
            }
        }
    }

    func deleteBackward() {
        sendKey(code: LinuxKeyboard.backspace, pressed: true)
        sendKey(code: LinuxKeyboard.backspace, pressed: false)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        for touch in touches {
            sendTouchEvents(touchContacts.begin(
                ObjectIdentifier(touch),
                at: touch.location(in: self),
                geometry: touchGeometry()
            ))
        }
        touchDidBegin?()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        for touch in touches {
            let coalesced = (event?.coalescedTouches(for: touch) ?? []).map {
                $0.location(in: self)
            }
            sendTouchEvents(touchContacts.move(
                ObjectIdentifier(touch),
                through: GuestTouchSamples.ordered(
                    coalesced: coalesced,
                    current: touch.location(in: self)
                ),
                geometry: touchGeometry()
            ))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        for touch in touches {
            sendTouchEvents(touchContacts.end(
                ObjectIdentifier(touch),
                at: touch.location(in: self),
                geometry: touchGeometry()
            ))
        }
    }

    override func touchesCancelled(
        _ touches: Set<UITouch>,
        with event: UIEvent?
    ) {
        super.touchesCancelled(touches, with: event)
        for touch in touches {
            sendTouchEvents(touchContacts.cancel(ObjectIdentifier(touch)))
        }
    }

    private func touchGeometry() -> GuestTouchGeometry? {
        GuestTouchGeometry(
            coordinateSpace: .touchscreen,
            boundsSize: bounds.size,
            drawableSize: drawableSize,
            contentSize: guestContentSize ?? drawableSize
        )
    }

    private func sendTouchEvents(_ events: [GuestTouchContactEvent]) {
        for contact in events {
            if contact.event.cancelled {
                kernarium_runtime_loader_cancel_touch(contact.slot)
                continue
            }
            kernarium_runtime_loader_send_touch(
                contact.slot,
                contact.event.x,
                contact.event.y,
                contact.event.pressed ? 1 : 0
            )
        }
    }

    func cancelTrackedTouches() {
        sendTouchEvents(touchContacts.cancelAll())
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelTrackedTouches() }
    }

    private func sendKey(code: UInt16, pressed: Bool) {
        kernarium_runtime_loader_send_key(code, pressed ? 1 : 0)
    }
}


/// The runtime's display-layers callback: on the main thread, with the view
/// that registered it.
private let guestDisplayLayersCallback: kernarium_runtime_display_layers_callback = {
    context, layers, count in
    guard let context else { return }
    var list: [GuestDisplayLayer] = []
    if let layers {
        list.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let layer = layers[index]
            list.append(GuestDisplayLayer(
                id: layer.id,
                rect: CGRect(
                    x: CGFloat(layer.x), y: CGFloat(layer.y),
                    width: CGFloat(layer.width), height: CGFloat(layer.height)
                ),
                z: layer.z,
                alpha: CGFloat(layer.alpha)
            ))
        }
    }
    MainActor.assumeIsolated {
        Unmanaged<GuestMetalView>.fromOpaque(context).takeUnretainedValue()
            .receiveDisplayLayers(list)
    }
}
