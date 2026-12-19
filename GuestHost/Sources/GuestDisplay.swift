// SPDX-License-Identifier: GPL-2.0-or-later

import AVFoundation
import Combine
import CoreMedia
import Foundation
import GuestHostCore
import MetalKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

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

/// A layer of the guest's display that shows hardware-decoded video, which
/// the application shows under the guest's display with the decoder's own
/// picture: its frame in guest pixels, order (among the regions too) and
/// opacity, the picture (nil until one is known), the part of it shown in its
/// pixels, and the guest's transform (bit 0 flip horizontally, bit 1 flip
/// vertically, bit 2 rotate 90 degrees clockwise, in that order).
struct GuestVideoLayer: Equatable {
    let id: UInt32
    let rect: CGRect
    let z: UInt32
    let alpha: CGFloat
    let transform: UInt32
    let pixelBuffer: CVPixelBuffer?
    let source: CGRect

    static func == (lhs: GuestVideoLayer, rhs: GuestVideoLayer) -> Bool {
        lhs.id == rhs.id && lhs.rect == rhs.rect && lhs.z == rhs.z
            && lhs.alpha == rhs.alpha && lhs.transform == rhs.transform
            && lhs.pixelBuffer === rhs.pixelBuffer && lhs.source == rhs.source
    }
}

/// Shows a video layer's pictures, cropped and transformed as the guest asks,
/// each as it arrives.
final class GuestVideoView: UIView {
    private let holder = CALayer()
    /// What shows the pictures.
    let display = AVSampleBufferDisplayLayer()
    private var shown: CVPixelBuffer?
    private var format: CMVideoFormatDescription?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .black
        holder.masksToBounds = true
        display.videoGravity = .resize
        holder.addSublayer(display)
        layer.addSublayer(holder)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(_ video: GuestVideoLayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let rotated = video.transform & 4 != 0
        let size = rotated
            ? CGSize(width: bounds.height, height: bounds.width)
            : bounds.size
        holder.bounds = CGRect(origin: .zero, size: size)
        holder.position = CGPoint(x: bounds.midX, y: bounds.midY)
        var transform = CATransform3DIdentity
        if video.transform & 1 != 0 { transform = CATransform3DScale(transform, -1, 1, 1) }
        if video.transform & 2 != 0 { transform = CATransform3DScale(transform, 1, -1, 1) }
        if rotated {
            transform = CATransform3DConcat(transform, CATransform3DMakeRotation(.pi / 2, 0, 0, 1))
        }
        holder.transform = transform
        guard let buffer = video.pixelBuffer, video.source.width > 0, video.source.height > 0 else {
            return
        }
        // The display layer shows the buffer's clean aperture, which is the
        // whole buffer when the decoder attached none.
        let clean = CVImageBufferGetCleanRect(buffer)
        let scaleX = size.width / video.source.width
        let scaleY = size.height / video.source.height
        display.frame = CGRect(
            x: (clean.minX - video.source.minX) * scaleX,
            y: (clean.minY - video.source.minY) * scaleY,
            width: clean.width * scaleX, height: clean.height * scaleY
        )
        guard buffer !== shown else { return }
        shown = buffer
        enqueue(buffer)
    }

    private func enqueue(_ buffer: CVPixelBuffer) {
        if let current = format,
           !CMVideoFormatDescriptionMatchesImageBuffer(current, imageBuffer: buffer) {
            format = nil
        }
        if format == nil {
            var made: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: buffer,
                formatDescriptionOut: &made
            )
            format = made
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: format, sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        let renderer = display.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
    }
}

/// What VoiceOver makes of the guest's display, in the application's words.
/// Without `directTouch` the display is one element: VoiceOver's own gestures
/// work over it. With `directTouch` it is a container of one element that
/// covers it, a direct-touch area: its touches reach the guest, so a screen
/// reader in the guest takes them, and VoiceOver says nothing of them. The
/// element is a child of the display, not the display itself, because
/// VoiceOver passes touches on only to a child element. Activating the
/// element, a VoiceOver double-tap, sends the guest no touch.
struct GuestDisplayAccessibility: Equatable {
    var label: String
    /// What the display says of the guest, as its value.
    var value: String?
    var hint: String?
    var directTouch = false
    /// Whether VoiceOver's focus may go to the direct-touch element as it
    /// appears: false while another screen covers the display or an
    /// announcement is still being spoken.
    var takesFocus = false
    /// The guest's own elements, in place of the display's one: the
    /// display's container then holds them (`GuestAccessibilityContent`), and
    /// the words above go unused.
    var content: (any GuestAccessibilityContent)?

    static func == (lhs: GuestDisplayAccessibility, rhs: GuestDisplayAccessibility) -> Bool {
        lhs.label == rhs.label && lhs.value == rhs.value && lhs.hint == rhs.hint
            && lhs.directTouch == rhs.directTouch && lhs.takesFocus == rhs.takesFocus && lhs.content === rhs.content
    }
}

/// What an application makes of the guest's screen for VoiceOver and the
/// other assistive technologies, in place of the display's one element: the
/// view that holds the display and the views of its regions holds them, in
/// the order given, the regions' views among them.
@MainActor
protocol GuestAccessibilityContent: AnyObject {
    /// The elements in reading order: accessibility elements whose container
    /// is `container`, views of the regions shown, and the views over the
    /// display.
    func accessibilityElements(
        container: UIView, display: GuestMetalView, regions: [(layer: GuestDisplayLayer, view: UIView)]
    ) -> [Any]
    /// The regions shown, or their views, changed.
    func displayRegionsDidChange()
}

struct GuestDisplayView: UIViewControllerRepresentable {
    /// Opts the display into on-screen text input when it is created. Keep
    /// the binding in place and change its value to show or hide the system
    /// keyboard independently of hardware focus. Set it to false while a
    /// sheet or alert has the keys. A system dismissal writes false back.
    var keyboardVisible: Binding<Bool>?
    /// How many guest pixels the display draws to a point of the view, or the
    /// screen's own pixels (`GuestDisplayScale`). The density the guest is told
    /// follows it, so the guest's interface keeps its size.
    let scale: GuestDisplayScale
    /// What VoiceOver makes of the display; nil leaves it out of VoiceOver,
    /// as while another screen covers it.
    var accessibility: GuestDisplayAccessibility?
    /// The application's view for a region of the display the guest leaves to
    /// it, by the region's id; nil leaves the region empty. The view stays the
    /// application's: it is put under the guest's display while the region is
    /// shown and taken out when the region goes.
    var displayLayerView: (@MainActor (UInt32) -> UIView?)?
    /// Asked as a finger begins on a region's view, with the region's id and
    /// the point in the guest's pixels, whether the guest's touchscreen gets
    /// the touch as well, from its start to its end. The view keeps it all
    /// the same. Nil gives the guest none.
    var regionTouchCopy: (@MainActor (_ region: UInt32, _ point: CGPoint) -> Bool)?
    /// Told when the display comes to show a video layer, or no longer
    /// shows any.
    var videoShownDidChange: (@MainActor (Bool) -> Void)?
    /// The hardware keyboard and mouse. A display with one takes the keys the
    /// system delivers to it and the system pointer's hover, buttons and
    /// scroll; a display without leaves them to the system, as Kernarium's
    /// does.
    var hardwareInput: GuestHardwareInput?
    /// Whether the display holds the keyboard focus the hardware keys need:
    /// the application says no while a sheet or an alert has the keys.
    var hardwareFocus = false
    /// The guest's stylus, when it has one: a display with it sends an Apple
    /// Pencil's touches, hover, double tap and squeeze to it, and every other
    /// touch to the touchscreen as before. A display without one takes the
    /// Pencil for a finger.
    var stylus: GuestStylusState?
    /// Told of each contact sent to the guest's touchscreen: its slot, and
    /// whether it is down. A test uses it to see which touches the guest got.
    var contactDidChange: (@MainActor (_ slot: Int, _ pressed: Bool) -> Void)?
    let viewDidLayout: @MainActor (
        GuestMetalView,
        GuestDisplayGeometry
    ) -> Void

    @MainActor
    final class Coordinator {
        var keyboardVisible: Binding<Bool>?
        private var dismissalPending = false

        var softwareKeyboardWanted: Bool {
            !dismissalPending && keyboardVisible?.wrappedValue == true
        }

        func softwareKeyboardDidResign(_ view: GuestMetalView) {
            dismissalPending = true
            // Let UIKit finish changing responders before asking for focus
            // again, and don't write SwiftUI state from a responder callback.
            Task { @MainActor [weak self, weak view] in
                guard let self, let view, dismissalPending else { return }
                keyboardVisible?.wrappedValue = false
                dismissalPending = false
                view.finishSoftwareKeyboardDismissal()
            }
        }

        func dismantle() {
            keyboardVisible = nil
            dismissalPending = false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> GuestDisplayViewController {
        let device = MTLCreateSystemDefaultDevice()
        let view: GuestMetalView = keyboardVisible == nil
            ? GuestMetalView(frame: .zero, device: device)
            : TextGuestMetalView(frame: .zero, device: device)
        view.viewDidLayout = viewDidLayout
        view.contactDidChange = contactDidChange
        view.scale = scale
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = false
        view.isMultipleTouchEnabled = true
        view.hardwareInput = hardwareInput
        view.stylus = stylus
        view.applyAccessibility(accessibility)
        let coordinator = context.coordinator
        coordinator.keyboardVisible = keyboardVisible
        view.softwareKeyboardDidResign = { [weak coordinator] in coordinator?.softwareKeyboardDidResign($0) }
        let controller = GuestDisplayViewController(metalView: view)
        controller.accessibilityContent = accessibility?.content
        controller.displayLayerView = displayLayerView
        controller.regionTouchCopy = regionTouchCopy
        controller.videoShownDidChange = videoShownDidChange
        return controller
    }

    func updateUIViewController(
        _ controller: GuestDisplayViewController,
        context: Context
    ) {
        let view = controller.metalView
        controller.displayLayerView = displayLayerView
        controller.regionTouchCopy = regionTouchCopy
        controller.videoShownDidChange = videoShownDidChange
        view.contactDidChange = contactDidChange
        view.scale = scale
        view.hardwareInput = hardwareInput
        view.stylus = stylus
        controller.accessibilityContent = accessibility?.content
        view.applyAccessibility(accessibility)
        context.coordinator.keyboardVisible = keyboardVisible
        view.setKeyboardFocus(softwareVisible: context.coordinator.softwareKeyboardWanted, hardwareFocus: hardwareFocus)
        view.reportLayout()
    }

    static func dismantleUIViewController(
        _ controller: GuestDisplayViewController,
        coordinator: Coordinator
    ) {
        coordinator.dismantle()
        controller.metalView.softwareKeyboardDidResign = nil
        controller.metalView.cancelTrackedTouches()
        controller.stopObservingSceneGeometry()
        controller.metalView.finishHostResize()
        controller.metalView.stopDisplayLayers()
        controller.metalView.hardwareInput = nil
        // The stylus is let go of last: a view that is replaced attached its
        // replacement first, so this reaches a state that is no longer its own.
        controller.metalView.stylus = nil
        controller.metalView.setKeyboardFocus(softwareVisible: false, hardwareFocus: false)
    }
}



/// A window scene supplies the resize-gesture state independently of the
/// view controller's size transitions.
protocol GuestDisplaySceneGeometry: AnyObject {
    func observeInteractiveResize(_ changed: @escaping @MainActor (Bool) -> Void) -> NSKeyValueObservation
}

extension UIWindowScene: GuestDisplaySceneGeometry {
    func observeInteractiveResize(_ changed: @escaping @MainActor (Bool) -> Void) -> NSKeyValueObservation {
        observe(\.effectiveGeometry, options: [.initial, .new]) { scene, _ in
            MainActor.assumeIsolated { changed(scene.effectiveGeometry.isInteractivelyResizing) }
        }
    }
}

final class GuestDisplayViewController: UIViewController {
    let metalView: GuestMetalView
    var displayLayerView: (@MainActor (UInt32) -> UIView?)?
    var regionTouchCopy: (@MainActor (UInt32, CGPoint) -> Bool)?
    var videoShownDidChange: (@MainActor (Bool) -> Void)?
    /// Whether a video layer was shown, last told.
    private var videoShown = false
    /// The views of the display's regions and video layers, under the guest's
    /// display.
    private let layerHost = UIView()
    private var layerViews: [UInt32: UIView] = [:]
    private var videoViews: [UInt32: GuestVideoView] = [:]
    private var regions: [GuestDisplayLayer] = []
    private var videos: [GuestVideoLayer] = []
    private var resizeHold = GuestResizeHold()
    private(set) weak var observedScene: (any GuestDisplaySceneGeometry)?
    private weak var disconnectedScene: UIWindowScene?
    private var sceneGeometryObservation: NSKeyValueObservation?
    /// The guest's own elements, which the container holds while there are any.
    var accessibilityContent: (any GuestAccessibilityContent)? {
        didSet {
            guard accessibilityContent !== oldValue else { return }
            accessibilityContent?.displayRegionsDidChange()
        }
    }
    /// The regions whose views were shown last, for `accessibilityContent`.
    private var shownRegionViews: [UInt32: ObjectIdentifier] = [:]
    private var followsScene = true

    init(metalView: GuestMetalView) {
        self.metalView = metalView
        super.init(nibName: nil, bundle: nil)
        metalView.windowDidChange = { [weak self] in self?.updateSceneGeometryObservation() }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sceneDidDisconnect(_:)), name: UIScene.didDisconnectNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneDidActivate(_:)), name: UIScene.didActivateNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = GuestDisplayContainerView()
        container.controller = self
        container.backgroundColor = .clear
        layerHost.backgroundColor = .clear
        layerHost.frame = container.bounds
        layerHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        metalView.frame = container.bounds
        metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(layerHost)
        container.addSubview(metalView)
        layerHost.addGestureRecognizer(RegionTouchCopier(controller: self))
        view = container
        metalView.displayLayersDidChange = { [weak self] view, layers in
            self?.regions = layers
            self?.place(in: view)
        }
        metalView.videoLayersDidChange = { [weak self] view, layers in
            self?.videos = layers
            self?.place(in: view)
        }
        metalView.shownRegionView = { [weak self] id in self?.layerViews[id] }
        metalView.displayLayerViewsDidReload = { [weak self] view in
            guard let self else { return }
            for (_, region) in self.layerViews { region.removeFromSuperview() }
            self.layerViews = [:]
            self.place(in: view)
        }
    }

    /// Puts each region's and video layer's view under it, in their order,
    /// and takes out the views of those that went. It runs in the
    /// transaction that shows the frame, so the views move with it.
    private func place(in metalView: GuestMetalView) {
        enum Item {
            case region(GuestDisplayLayer)
            case video(GuestVideoLayer)
            var z: UInt32 {
                switch self {
                case .region(let layer): return layer.z
                case .video(let layer): return layer.z
                }
            }
        }
        let items = (regions.map(Item.region) + videos.map(Item.video)).sorted { $0.z < $1.z }
        var shownRegions = Set<UInt32>()
        var shownVideos = Set<UInt32>()
        for item in items {
            switch item {
            case .region(let layer):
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
                shownRegions.insert(layer.id)
                if view.superview !== layerHost { layerHost.addSubview(view) }
                layerHost.bringSubviewToFront(view)
                view.frame = layerHost.convert(frame, from: metalView)
                view.alpha = layer.alpha
            case .video(let layer):
                guard let frame = metalView.viewRect(forGuestPixels: layer.rect) else { continue }
                let view = videoViews[layer.id] ?? GuestVideoView(frame: .zero)
                videoViews[layer.id] = view
                shownVideos.insert(layer.id)
                if view.superview !== layerHost { layerHost.addSubview(view) }
                layerHost.bringSubviewToFront(view)
                view.frame = layerHost.convert(frame, from: metalView)
                view.alpha = layer.alpha
                view.show(layer)
            }
        }
        for (id, view) in layerViews where !shownRegions.contains(id) {
            view.removeFromSuperview()
            layerViews[id] = nil
        }
        for (id, view) in videoViews where !shownVideos.contains(id) {
            view.removeFromSuperview()
            videoViews[id] = nil
        }
        let shown = layerViews.mapValues(ObjectIdentifier.init)
        if shown != shownRegionViews {
            shownRegionViews = shown
            accessibilityContent?.displayRegionsDidChange()
        }
        if videoViews.isEmpty == videoShown {
            videoShown = !videoViews.isEmpty
            videoShownDidChange?(videoShown)
        }
    }

    /// The regions shown with their views, in their order.
    fileprivate func shownRegions() -> [(layer: GuestDisplayLayer, view: UIView)] {
        regions.sorted { $0.z < $1.z }.compactMap { layer in
            guard let view = layerViews[layer.id], view.superview === layerHost else { return nil }
            return (layer, view)
        }
    }

    /// Whether a finger that begins on a region's view goes to the guest's
    /// touchscreen as well, as the application says (`regionTouchCopy`).
    fileprivate func copies(_ touch: UITouch) -> Bool {
        guard touch.type == .direct, let regionTouchCopy,
              let point = metalView.guestPoint(forViewPoint: touch.location(in: metalView)) else { return false }
        var view = touch.view
        while let current = view, current.superview !== layerHost { view = current.superview }
        guard let view, let region = layerViews.first(where: { $0.value === view })?.key else { return false }
        return regionTouchCopy(region, point)
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        metalView.endStylusHover()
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
        updateSceneGeometryObservation()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // A retained window can change scenes without the view changing windows.
        updateSceneGeometryObservation()
    }

    private func updateSceneGeometryObservation() {
        guard followsScene else { return }
        let scene = metalView.window?.windowScene
        bindSceneGeometry(scene === disconnectedScene ? nil : scene)
    }

    @objc private func sceneDidDisconnect(_ notification: Notification) {
        guard followsScene, let scene = notification.object as? UIWindowScene, observedScene === scene else { return }
        // A hidden retained window may have no layout or window movement.
        // Do not follow the disconnected scene even if UIKit still reports it.
        disconnectedScene = scene
        bindSceneGeometry(nil)
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        if let scene = notification.object as? UIWindowScene, disconnectedScene === scene { disconnectedScene = nil }
        updateSceneGeometryObservation()
    }

    fileprivate func stopObservingSceneGeometry() {
        followsScene = false
        bindSceneGeometry(nil)
    }

    func bindSceneGeometry(_ scene: (any GuestDisplaySceneGeometry)?) {
        if let scene, observedScene === scene { return }
        guard scene != nil || sceneGeometryObservation != nil else { return }
        sceneGeometryObservation?.invalidate()
        sceneGeometryObservation = nil
        observedScene = scene
        // Let go of the old scene's gesture, not an ongoing view transition.
        sceneInteractiveResizeChanged(false)
        sceneGeometryObservation = scene?.observeInteractiveResize { [weak self, weak scene] resizing in
            guard let self, let scene, self.observedScene === scene else { return }
            self.sceneInteractiveResizeChanged(resizing)
        }
    }

    func sceneInteractiveResizeChanged(_ resizing: Bool) {
        perform(resizeHold.interactiveResizeChanged(resizing))
    }

    private func perform(_ action: GuestResizeHold.Action) {
        switch action {
        case .none: break
        case .begin: metalView.beginHostResize()
        case .finish: metalView.finishHostResize()
        }
    }
}

/// The view that holds the display and its regions' views; with the guest's
/// own elements (`GuestDisplayViewController.accessibilityContent`) it is
/// their container, and VoiceOver finds them in the order the application
/// gives.
private final class GuestDisplayContainerView: UIView {
    weak var controller: GuestDisplayViewController?

    override var accessibilityElements: [Any]? {
        get {
            guard let controller, let content = controller.accessibilityContent else {
                return super.accessibilityElements
            }
            return content.accessibilityElements(
                container: self, display: controller.metalView, regions: controller.shownRegions())
        }
        set { super.accessibilityElements = newValue }
    }
}

/// Follows the touches the views under the display's regions take, and gives
/// the guest's touchscreen those the application chooses as they begin
/// (`GuestDisplayView.regionTouchCopy`), each to its end. It never
/// recognizes, prevents, delays or cancels anything, so the views and their
/// own gestures get every touch as they would without it, and a touch it
/// does not choose leaves it at once.
private final class RegionTouchCopier: UIGestureRecognizer {
    private weak var controller: GuestDisplayViewController?
    private var copied = Set<ObjectIdentifier>()

    init(controller: GuestDisplayViewController) {
        self.controller = controller
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        var chosen: [UITouch] = []
        for touch in touches {
            if controller?.copies(touch) == true {
                chosen.append(touch)
                copied.insert(ObjectIdentifier(touch))
            } else {
                ignore(touch, for: event)
            }
        }
        controller?.metalView.beginContacts(chosen)
        finishIfDone()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        controller?.metalView.moveContacts(touches.filter { copied.contains(ObjectIdentifier($0)) }, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        let ending = touches.filter { copied.remove(ObjectIdentifier($0)) != nil }
        controller?.metalView.endContacts(ending)
        finishIfDone()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        let ending = touches.filter { copied.remove(ObjectIdentifier($0)) != nil }
        controller?.metalView.cancelContacts(ending.map(ObjectIdentifier.init))
        finishIfDone()
    }

    /// Once no copy is under way the recognizer fails, which leaves the rest
    /// of the sequence alone; while one is, it waits.
    private func finishIfDone() {
        if copied.isEmpty, state == .possible { state = .failed }
    }

    override func reset() {
        super.reset()
        // A copy whose touch UIKit stopped reporting ends in the guest as cancelled.
        controller?.metalView.cancelContacts(copied)
        copied.removeAll()
    }
}



/// The display's accessibility element while a screen reader in the guest is
/// on: it covers the display and takes no activation.
final class GuestDisplayElement: UIAccessibilityElement {
    override func accessibilityActivate() -> Bool { true }
}

private extension Notification.Name {
    static let guestDisplayResizeWillBegin = Notification.Name(
        "org.linux-um-darwin.guest-display-resize-will-begin"
    )
    static let guestDisplayResizeDidEnd = Notification.Name(
        "org.linux-um-darwin.guest-display-resize-did-end"
    )
}

/// What a touch that begins on a view lands on, of the guest's screen: the
/// display itself, the view of a region the guest leaves to the application
/// (under the display), or a view the application put over the display.
enum GuestDisplayTouchPlace: Equatable {
    case display, region, overlay
}

class GuestMetalView: MTKView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate, UIPencilInteractionDelegate {
    var viewDidLayout: (@MainActor (
        GuestMetalView,
        GuestDisplayGeometry
    ) -> Void)?
    var contactDidChange: (@MainActor (_ slot: Int, _ pressed: Bool) -> Void)?
    var scale = GuestDisplayScale.points
    @objc private(set) var umlGuestResizeInProgress = false
    /// A host resize has ended: the final layout was reported while it ran, and the flag is clear.
    var resizeDidEnd: (@MainActor () -> Void)?
    fileprivate var windowDidChange: (@MainActor () -> Void)?
    fileprivate var softwareKeyboardDidResign: (@MainActor (GuestMetalView) -> Void)?
    private var touchContacts = GuestTouchContacts<ObjectIdentifier>()
    private var guestContentSize: CGSize? {
        // The views over the display place themselves on the guest's screen.
        didSet { if guestContentSize != oldValue { subviews.forEach { $0.setNeedsLayout() } } }
    }
    /// Told, in the transaction that shows each frame with regions, where the
    /// display's regions are.
    var displayLayersDidChange: (@MainActor (GuestMetalView, [GuestDisplayLayer]) -> Void)?
    /// The regions of the frame last shown.
    private(set) var displayLayers: [GuestDisplayLayer] = []
    /// Told, in the same transaction, where the display's video layers are.
    /// They stay the guest's for touches.
    var videoLayersDidChange: (@MainActor (GuestMetalView, [GuestVideoLayer]) -> Void)?
    private var videoLayers: [GuestVideoLayer] = []
    private var receivesDisplayLayers = false
    fileprivate var displayLayerViewsDidReload:
        (@MainActor (GuestMetalView) -> Void)?
    fileprivate var shownRegionView: (@MainActor (UInt32) -> UIView?)?
    /// Parts of the view, in its points, where the application's own views
    /// over the display take touches even where a region shows through the
    /// frame: a gesture area along an edge, say.
    var reservedTouchRects: [CGRect] = []

    private var hardwareFocusWanted = false
    fileprivate private(set) var softwareKeyboardWanted = false
    private var hoverRecognizer: UIHoverGestureRecognizer?
    private var scrollRecognizers: [UIPanGestureRecognizer] = []
    private var pointerInteraction: UIPointerInteraction?
    /// The touches of the system pointer's buttons that began as the guest's
    /// mouse: the rest of such a touch is the mouse's whatever the routing
    /// became meanwhile, and a touch that began as a finger stays one.
    private var pointerTouchIDs = Set<ObjectIdentifier>()
    private var windowObserver: NSObjectProtocol?
    /// Which touches are the stylus's; see `stylus`.
    private var stylusRouting = GuestStylusRouting<ObjectIdentifier>()
    private var stylusOwner: GuestStylusState.Owner?
    /// The mapping the Pencil's samples were last read through (`checkStylusMapping`).
    private var stylusMapping: GuestPointerMapping?
    private var stylusHoverRecognizer: UIHoverGestureRecognizer?
    private var pencilInteraction: UIPencilInteraction?
    private var stylusObservers: [NSObjectProtocol] = []
    /// What the mouse's hover recogniser takes while the guest has no stylus.
    private var mouseHoverTouchTypes: [NSNumber]?
    /// The direct-touch element while the display describes itself that way,
    /// and whether the focus was last allowed to go to it.
    private var directTouchElement: GuestDisplayElement?
    private var focusWasAllowed = false
    /// What the display last described itself as, for `didMoveToWindow`.
    private var appliedAccessibility: GuestDisplayAccessibility?

    /// The hardware keyboard and mouse this view hands the system's events
    /// to. Without one the view leaves presses, hover and scroll to UIKit, and
    /// every touch is the touchscreen's. Setting another, or none, lifts
    /// whatever the old one holds down.
    var hardwareInput: GuestHardwareInput? {
        didSet {
            guard hardwareInput !== oldValue else { return }
            // A view that has handed the input to another (SwiftUI makes the
            // new view before it lets go of the old) leaves it as it is.
            if let oldValue, oldValue.pointerStyleOwner == nil || oldValue.pointerStyleOwner === self {
                oldValue.releaseAll()
                oldValue.hidesSystemPointerDidChange = nil
                oldValue.pointerStyleOwner = nil
            }
            pointerTouchIDs.removeAll()
            releaseStylus()
            if let hardwareInput {
                hardwareInput.pointerStyleOwner = self
                hardwareInput.hidesSystemPointerDidChange = { [weak self] in self?.pointerStyleDidChange() }
                installPointerRecognizers()
            } else {
                removePointerRecognizers()
            }
        }
    }

    /// The guest's stylus, when it has one. A view becomes the stylus's owner
    /// when it takes it and stops being it when it lets it go; the state sends
    /// nothing a view that is no longer its owner does, so a replaced view
    /// cannot end its replacement's stroke. With a stylus the view takes the
    /// Pencil's touches at their beginning (before anything decides whether the
    /// touch is a finger's or the mouse's), its hover, double tap and squeeze.
    var stylus: GuestStylusState? {
        didSet {
            guard stylus !== oldValue else { return }
            if let oldValue, let stylusOwner { oldValue.retire(stylusOwner) }
            stylusOwner = stylus?.attach()
            if stylus != nil {
                installStylusRecognizers()
            } else {
                removeStylusRecognizers()
            }
            restrictMouseHover()
            #if DEBUG
            GuestStylusScriptSource.shared.view(self, hasStylus: stylus != nil)
            #endif
        }
    }

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        keepAspectWhileResizing()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        keepAspectWhileResizing()
    }

    /// The layer shows the last presented frame until the guest draws again,
    /// and its default `.resize` stretches that frame to whatever bounds the
    /// layer has meanwhile, which a rotation or a window resize makes another
    /// shape for a moment. Aspect-fit keeps the frame's proportions, and the
    /// bars it leaves beside the frame are black, as the guest's own bars are,
    /// whatever lies behind the view. Where the frame and the view have the
    /// same shape (the drawable is cleared to opaque black) nothing shows of
    /// either, bar the sliver that rounding the drawable down can leave.
    private func keepAspectWhileResizing() {
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    override var canBecomeFirstResponder: Bool { true }
    // While the guest has the keyboard focus, three fingers are the guest's
    // touches, not UIKit's undo, redo, copy and paste gestures.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func layoutSubviews() {
        super.layoutSubviews()
        directTouchElement?.accessibilityFrameInContainerSpace = bounds
        reportLayout()
        checkStylusMapping()
        pointerStyleDidChange()
    }

    func reportLayout() {
        guard let screen = window?.screen,
              // SwiftUI supplies safe-area-excluded point bounds, which the
              // scale turns into guest pixels, fractional native scales
              // included.
              let layout = GuestDisplayLayout(
                  scale: scale, points: bounds.size, nativeScale: Double(screen.nativeScale)
              ) else { return }
        drawableSize = layout.pixelSize
        viewDidLayout?(
            self,
            GuestDisplayGeometry(
                pixelSize: layout.pixelSize,
                dotsPerInch: UInt32(layout.dotsPerInch)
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
        resizeDidEnd?()
    }

    @objc(umlSetGuestDisplayWidth:height:)
    func setGuestDisplay(width: UInt32, height: UInt32) {
        cancelTrackedTouches()
        startDisplayLayers()
        releaseStylus()
        defer { pointerStyleDidChange() }
        guard width > 0, height > 0 else {
            guestContentSize = nil
            return
        }
        guestContentSize = CGSize(
            width: CGFloat(width),
            height: CGFloat(height)
        )
        // The release above is the change's: the new mapping is the baseline.
        stylusMapping = pointerMapping()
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
        kernarium_runtime_loader_set_video_layers_callback(
            guestVideoLayersCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
    }

    /// The view under region `id` while the display shows it there.
    func shownView(forRegion id: UInt32) -> UIView? {
        shownRegionView?(id)
    }

    /// Asks the application again for the view of each region shown, as
    /// after it made one for a region it had none for.
    func reloadDisplayLayerViews() {
        displayLayerViewsDidReload?(self)
    }

    func stopDisplayLayers() {
        guard receivesDisplayLayers else { return }
        receivesDisplayLayers = false
        kernarium_runtime_loader_set_display_layers_callback(nil, nil)
        kernarium_runtime_loader_set_video_layers_callback(nil, nil)
        receiveDisplayLayers([])
        receiveVideoLayers([])
    }

    fileprivate func receiveDisplayLayers(_ layers: [GuestDisplayLayer]) {
        guard layers != displayLayers else { return }
        displayLayers = layers
        updateBackdrop()
        displayLayersDidChange?(self, layers)
    }

    fileprivate func receiveVideoLayers(_ layers: [GuestVideoLayer]) {
        guard layers != videoLayers else { return }
        videoLayers = layers
        updateBackdrop()
        videoLayersDidChange?(self, layers)
    }

    /// The black behind the frame (`keepAspectWhileResizing`) would fill the
    /// parts a frame with regions or video layers leaves transparent for the
    /// views under it, so the layer has none while a frame has any.
    private func updateBackdrop() {
        layer.backgroundColor = displayLayers.isEmpty && videoLayers.isEmpty ? UIColor.black.cgColor : nil
    }

    /// A point of this view in the guest's pixels, or nil outside the guest's
    /// screen.
    fileprivate func guestPoint(forViewPoint point: CGPoint) -> CGPoint? {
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

    /// Where a touch that begins on `view` (the view UIKit gave it) lands on
    /// a guest's screen; nil for a view of no display. An application that
    /// watches every touch of its window reads it there, whichever view
    /// takes the touch.
    static func place(of view: UIView) -> GuestDisplayTouchPlace? {
        var current: UIView? = view
        while let candidate = current {
            if candidate is GuestMetalView { return candidate === view ? .display : .overlay }
            if candidate is GuestDisplayContainerView { return .region }
            current = candidate.superview
        }
        return nil
    }

    /// A touch inside a region where the guest's frame is transparent belongs
    /// to the application's view under it; anywhere else, to the guest.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        if reservedTouchRects.contains(where: { $0.contains(point) }) {
            return true
        }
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

    /// The guest's screen in this view's points; nil before it has one.
    var guestScreenRect: CGRect? {
        guard let content = guestContentSize else { return nil }
        return viewRect(forGuestPixels: CGRect(origin: .zero, size: content))
    }

    /// What the display shows now, the views under its regions and its video
    /// layers included, as a view for an animation; nil while it is in no
    /// window. It covers the display's container, whose bounds this view's
    /// match.
    func snapshotShownFrame() -> UIView? {
        guard window != nil else { return nil }
        return (superview ?? self).snapshotView(afterScreenUpdates: false)
    }

    /// What the display shows now of the guest's screen, as an image
    /// `pixelWidth` pixels wide; nil while it shows none. It is drawn from
    /// what is on screen (the display's own drawable is not readable), so the
    /// application's views over the display are in it too, and it takes the
    /// main thread a moment.
    func copyShownFrame(pixelWidth: CGFloat) -> UIImage? {
        let container = superview ?? self
        guard window != nil, pixelWidth > 0, let screen = guestScreenRect,
              screen.width > 0, screen.height > 0 else { return nil }
        let rect = container.convert(screen, from: self)
        let format = UIGraphicsImageRendererFormat()
        format.scale = pixelWidth / rect.width
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: rect.size, format: format)
        return renderer.image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: rect.size))
            container.drawHierarchy(
                in: CGRect(
                    origin: CGPoint(x: -rect.minX, y: -rect.minY),
                    size: container.bounds.size
                ),
                afterScreenUpdates: false
            )
        }
    }

    /// The rows of the guest's screen, in guest pixels, that lie below `y`
    /// in this view's points.
    func guestRowsCovered(below y: CGFloat) -> Int {
        guard let (viewport, scale) = guestViewport, bounds.height > 0, scale > 0, y.isFinite else { return 0 }
        let drawableY = y * drawableSize.height / bounds.height
        let covered = (viewport.maxY - max(drawableY, viewport.minY)) / scale
        return covered > 0 ? Int(covered.rounded(.up)) : 0
    }

    func applyAccessibility(_ accessibility: GuestDisplayAccessibility?) {
        appliedAccessibility = accessibility
        if accessibility?.content != nil {
            // The container holds the guest's own elements; the display is none.
            directTouchElement = nil
            focusWasAllowed = false
            isAccessibilityElement = false
            accessibilityElements = []
            accessibilityLabel = nil
            accessibilityValue = nil
            accessibilityHint = nil
            accessibilityTraits = .none
            return
        }
        guard let accessibility, accessibility.directTouch else {
            directTouchElement = nil
            focusWasAllowed = false
            accessibilityElements = nil
            isAccessibilityElement = accessibility != nil
            accessibilityLabel = accessibility?.label
            accessibilityValue = accessibility?.value
            accessibilityHint = accessibility?.hint
            accessibilityTraits = .none
            return
        }
        isAccessibilityElement = false
        accessibilityLabel = nil
        accessibilityValue = nil
        accessibilityHint = nil
        accessibilityTraits = .none
        let appeared = directTouchElement == nil
        let element = directTouchElement ?? GuestDisplayElement(accessibilityContainer: self)
        element.accessibilityLabel = accessibility.label
        element.accessibilityValue = accessibility.value
        element.accessibilityHint = accessibility.hint
        // The trait first: the options apply to a direct-touch element.
        element.accessibilityTraits = .allowsDirectInteraction
        element.accessibilityDirectTouchOptions = .silentOnTouch
        element.accessibilityFrameInContainerSpace = bounds
        directTouchElement = element
        accessibilityElements = [element]
        // VoiceOver's focus is on the element before the first touch, as the
        // element appears or as nothing covers it any more, so that touch is
        // not spent moving the focus there. A post before the view is in a
        // window is lost: it waits for `didMoveToWindow`.
        let mayPost = accessibility.takesFocus && window != nil
        if mayPost, appeared || !focusWasAllowed, UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .screenChanged, argument: element)
        }
        focusWasAllowed = mayPost
    }

    /// A VoiceOver activation of the display is no touch: the default would tap
    /// the guest at the element's activation point.
    override func accessibilityActivate() -> Bool {
        isAccessibilityElement ? true : super.accessibilityActivate()
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        reclaimHardwareFocus()
        // A Pencil's touch is the stylus's before it can be a finger's or the
        // mouse's, whatever the application gives the display.
        let (stylusTouches, others) = splitStylus(touches, beginning: true)
        for touch in stylusTouches { stylusTouchBegan(touch) }
        let (pointerTouches, fingers) = split(others, beginning: true)
        for touch in fingers where touch.type == .indirectPointer {
            hardwareInput?.pointerTouchBeganUnrouted()
        }
        beginContacts(fingers)
        forward(pointerTouches, .began, event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        let (stylusTouches, others) = splitStylus(touches, beginning: false)
        for touch in stylusTouches { stylusTouchMoved(touch, event) }
        let (pointerTouches, fingers) = split(others, beginning: false)
        moveContacts(fingers, with: event)
        forward(pointerTouches, .moved, event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        let (stylusTouches, others) = splitStylus(touches, beginning: false)
        for touch in stylusTouches {
            stylusTouchEnded(touch)
            stylusRouting.finish(ObjectIdentifier(touch))
        }
        let (pointerTouches, fingers) = split(others, beginning: false)
        endContacts(fingers)
        forward(pointerTouches, .ended, event)
        for touch in touches { pointerTouchIDs.remove(ObjectIdentifier(touch)) }
    }

    override func touchesCancelled(
        _ touches: Set<UITouch>,
        with event: UIEvent?
    ) {
        super.touchesCancelled(touches, with: event)
        let (stylusTouches, others) = splitStylus(touches, beginning: false)
        for touch in stylusTouches {
            stylusTouchCancelled(touch)
            stylusRouting.finish(ObjectIdentifier(touch))
        }
        let (pointerTouches, fingers) = split(others, beginning: false)
        cancelContacts(fingers.map(ObjectIdentifier.init))
        forward(pointerTouches, .cancelled, event)
        for touch in touches { pointerTouchIDs.remove(ObjectIdentifier(touch)) }
    }

    // Fingers on the guest's touchscreen, each a contact of its own: the
    // display's, and the copies of those a region's view takes
    // (`RegionTouchCopier`), which the display never sees.

    fileprivate func beginContacts(_ fingers: some Sequence<UITouch>) {
        for touch in fingers {
            sendTouchEvents(touchContacts.begin(
                ObjectIdentifier(touch),
                at: touch.location(in: self),
                geometry: touchGeometry()
            ))
        }
    }

    fileprivate func moveContacts(_ fingers: some Sequence<UITouch>, with event: UIEvent?) {
        for touch in fingers {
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

    fileprivate func endContacts(_ fingers: some Sequence<UITouch>) {
        for touch in fingers {
            sendTouchEvents(touchContacts.end(
                ObjectIdentifier(touch),
                at: touch.location(in: self),
                geometry: touchGeometry()
            ))
        }
    }

    fileprivate func cancelContacts(_ fingers: some Sequence<ObjectIdentifier>) {
        for finger in fingers {
            sendTouchEvents(touchContacts.cancel(finger))
        }
    }

    /// The touches of the system pointer's buttons go to the guest's mouse
    /// when the application gives it one; every other touch is a finger of
    /// the touchscreen, as is a pointer's when there is no mouse. A touch is
    /// the mouse's from the moment it begins to its end, whatever the routing
    /// does meanwhile, and a finger's likewise.
    private func split(_ touches: Set<UITouch>, beginning: Bool) -> (pointer: [UITouch], fingers: [UITouch]) {
        guard let hardwareInput else { return ([], Array(touches)) }
        var pointer: [UITouch] = []
        var fingers: [UITouch] = []
        for touch in touches {
            let identity = ObjectIdentifier(touch)
            guard touch.type == .indirectPointer else {
                fingers.append(touch)
                continue
            }
            if beginning {
                if hardwareInput.isActive, hardwareInput.routesPointer {
                    pointerTouchIDs.insert(identity)
                    pointer.append(touch)
                } else {
                    fingers.append(touch)
                }
            } else if pointerTouchIDs.contains(identity) {
                pointer.append(touch)
            } else {
                fingers.append(touch)
            }
        }
        return (pointer, fingers)
    }

    private func forward(_ touches: [UITouch], _ phase: GuestPointerTracker.Phase, _ event: UIEvent?) {
        guard let hardwareInput else { return }
        let mapping = pointerMapping()
        for touch in touches {
            let buttons = HardwareButtons.normalized(uiKitMask: event?.buttonMask.rawValue ?? 0)
            hardwareInput.pointerTouch(
                phase, at: mapping?.position(of: touch.location(in: self)), buttons: buttons)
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

    private func pointerMapping() -> GuestPointerMapping? {
        GuestPointerMapping(
            boundsSize: bounds.size,
            drawableSize: drawableSize,
            contentSize: guestContentSize ?? drawableSize
        )
    }

    private func sendTouchEvents(_ events: [GuestTouchContactEvent]) {
        for contact in events {
            if contact.event.cancelled {
                kernarium_runtime_loader_cancel_touch(contact.slot)
                contactDidChange?(Int(contact.slot), false)
                continue
            }
            kernarium_runtime_loader_send_touch(
                contact.slot,
                contact.event.x,
                contact.event.y,
                contact.event.pressed ? 1 : 0
            )
            contactDidChange?(Int(contact.slot), contact.event.pressed)
        }
        touchContacts.didSend(events)
    }

    func cancelTrackedTouches() {
        sendTouchEvents(touchContacts.cancelAll())
        pointerTouchIDs.removeAll()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
            self.windowObserver = nil
        }
        if let window {
            // Keys held when the window stops being the key one (another
            // window or app took the focus) are not released by UIKit.
            windowObserver = NotificationCenter.default.addObserver(
                forName: UIWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.hardwareInput?.releaseKeys() }
            }
        }
        if window == nil {
            cancelTrackedTouches()
            hardwareInput?.releaseAll()
            releaseStylus()
        } else if hardwareFocusWanted || softwareKeyboardWanted {
            claimKeyboardFocus()
        }
        if window != nil, appliedAccessibility?.takesFocus == true, !focusWasAllowed {
            applyAccessibility(appliedAccessibility)
        }
        windowDidChange?()
    }

    // MARK: Keyboard focus

    func setKeyboardFocus(softwareVisible: Bool, hardwareFocus: Bool) {
        let softwareWanted = softwareVisible && self is TextGuestMetalView
        let reload = isFirstResponder && softwareKeyboardWanted != softwareWanted
        updateSoftwareKeyboardWanted(softwareWanted)
        setHardwareFocus(hardwareFocus)
        if reload, isFirstResponder { reloadInputViews() }
    }

    private func updateSoftwareKeyboardWanted(_ wanted: Bool) {
        guard wanted != softwareKeyboardWanted else { return }
        softwareKeyboardWanted = wanted
        (self as? TextGuestMetalView)?.updateAssistantBar()
    }

    func setHardwareFocus(_ wanted: Bool) {
        hardwareFocusWanted = wanted && hardwareInput != nil
        if hardwareFocusWanted || softwareKeyboardWanted {
            claimKeyboardFocus()
        } else if isFirstResponder {
            resignFirstResponder()
        }
    }

    private func claimKeyboardFocus() {
        guard window != nil, !isFirstResponder else { return }
        becomeFirstResponder()
    }

    /// A touch on the display is the person turning to the guest: it takes
    /// the keys back from anything that had them.
    private func reclaimHardwareFocus() {
        if hardwareFocusWanted { claimKeyboardFocus() }
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { hardwareInput?.gate?.gateResponderChanged(true) }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        // When the display asks to resign, it has already cleared software intent.
        if isFirstResponder, softwareKeyboardWanted, let softwareKeyboardDidResign {
            guard super.resignFirstResponder() else { return false }
            updateSoftwareKeyboardWanted(false)
            softwareKeyboardDidResign(self)
            return true
        }
        // Keys held when the keys go elsewhere are not released by anyone else.
        hardwareInput?.releaseKeys()
        let resigned = super.resignFirstResponder()
        if resigned { hardwareInput?.gate?.gateResponderChanged(false) }
        return resigned
    }

    fileprivate func finishSoftwareKeyboardDismissal() {
        if hardwareFocusWanted, window?.isKeyWindow == true { claimKeyboardFocus() }
        if !isFirstResponder {
            hardwareInput?.releaseKeys()
            hardwareInput?.gate?.gateResponderChanged(false)
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let hardwareInput else {
            super.pressesBegan(presses, with: event)
            return
        }
        // A press the guest does not take (a remote's button) is the system's.
        var others = Set<UIPress>()
        var keys: [UInt32: Bool] = [:]
        for press in presses {
            guard let key = press.key else {
                others.insert(press)
                continue
            }
            keys[UInt32(truncatingIfNeeded: key.keyCode.rawValue)] = key.modifierFlags.contains(.alphaShift)
        }
        var passedUp = Set<UIPress>()
        for usage in HardwareKeyboardState.ordered(Array(keys.keys), pressing: true)
        where hardwareInput.keyDown(usage: usage, alphaShift: keys[usage] ?? false) {
            // The bridge's Cmd-V: the V goes on up the responder chain, to the key command.
            passedUp.formUnion(presses.filter { Self.usage(of: $0) == usage })
        }
        if !passedUp.isEmpty { super.pressesBegan(passedUp, with: event) }
        if !others.isEmpty { super.pressesBegan(others, with: event) }
    }

    private static func usage(of press: UIPress) -> UInt32? {
        press.key.map { UInt32(truncatingIfNeeded: $0.keyCode.rawValue) }
    }

    // MARK: Cmd-V for the clipboard bridge

    /// Cmd-V exists only while the bridge claims it: the V that goes up the
    /// responder chain (`GuestKeyGate`) then runs it, and `paste(_:)` is the
    /// one place the pasteboard is read for a key. Nothing else of the view
    /// answers a paste.
    override var keyCommands: [UIKeyCommand]? {
        guard hardwareInput?.gate?.gateClaimsPaste == true else { return super.keyCommands }
        let command = UIKeyCommand(action: #selector(paste(_:)), input: "v", modifierFlags: .command)
        command.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [command]
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return hardwareInput?.gate?.gateClaimsPaste == true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        hardwareInput?.gate?.gatePaste()
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard hardwareInput != nil else {
            super.pressesChanged(presses, with: event)
            return
        }
        let others = presses.filter { $0.key == nil }
        if !others.isEmpty { super.pressesChanged(others, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let hardwareInput else {
            super.pressesEnded(presses, with: event)
            return
        }
        let usages = presses.compactMap { $0.key.map { UInt32(truncatingIfNeeded: $0.keyCode.rawValue) } }
        var passedUp = Set<UIPress>()
        for usage in HardwareKeyboardState.ordered(usages, pressing: false) where hardwareInput.keyUp(usage: usage) {
            passedUp.formUnion(presses.filter { Self.usage(of: $0) == usage })
        }
        if !passedUp.isEmpty { super.pressesEnded(passedUp, with: event) }
        let others = presses.filter { $0.key == nil }
        if !others.isEmpty { super.pressesEnded(others, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let hardwareInput else {
            super.pressesCancelled(presses, with: event)
            return
        }
        // The system took the keys (Command-H, an alert): none of the ones
        // held will come up on its own.
        hardwareInput.releaseKeys()
        let others = presses.filter { $0.key == nil }
        if !others.isEmpty { super.pressesCancelled(others, with: event) }
    }

    // MARK: System pointer

    private func installPointerRecognizers() {
        guard hoverRecognizer == nil else { return }
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)
        hoverRecognizer = hover
        restrictMouseHover()
        // A trackpad's two-finger scroll is continuous and a wheel's step is
        // discrete; the two differ in how far a step of the guest's wheel is.
        for mask in [UIScrollTypeMask.continuous, .discrete] {
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
            scroll.allowedScrollTypesMask = mask
            // Only a scroll event: a finger's drag is a touch of the guest's.
            scroll.maximumNumberOfTouches = 0
            scroll.cancelsTouchesInView = false
            scroll.delaysTouchesBegan = false
            scroll.delaysTouchesEnded = false
            scroll.delegate = self
            addGestureRecognizer(scroll)
            scrollRecognizers.append(scroll)
        }
        let interaction = UIPointerInteraction(delegate: self)
        addInteraction(interaction)
        pointerInteraction = interaction
    }

    private func removePointerRecognizers() {
        if let hoverRecognizer { removeGestureRecognizer(hoverRecognizer) }
        hoverRecognizer = nil
        mouseHoverTouchTypes = nil
        for recognizer in scrollRecognizers { removeGestureRecognizer(recognizer) }
        scrollRecognizers = []
        if let pointerInteraction { removeInteraction(pointerInteraction) }
        pointerInteraction = nil
    }

    /// Asks UIKit to ask again whether the system pointer is hidden over the
    /// display, after `GuestHardwareInput.routesPointer` changed.
    func pointerStyleDidChange() {
        pointerInteraction?.invalidate()
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard let hardwareInput else { return }
        switch recognizer.state {
        case .began, .changed:
            // A hovering Apple Pencil is not a mouse.
            guard recognizer.zOffset == 0 else { return }
            let point = recognizer.location(in: self)
            hardwareInput.hover(pointerMapping()?.position(of: point), at: point, beginning: recognizer.state == .began)
        case .ended, .cancelled, .failed:
            hardwareInput.hover(nil, at: nil, beginning: false)
        default:
            break
        }
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        guard let hardwareInput else { return }
        switch recognizer.state {
        case .began, .changed:
            let translation = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            hardwareInput.scroll(
                translation: translation, continuous: recognizer.allowedScrollTypesMask == .continuous,
                beginning: recognizer.state == .began)
        default:
            break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    /// The pointer is hidden over the guest's display only, not over the bars
    /// beside it: that is where the system's pointer is still the person's.
    func pointerInteraction(
        _ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
        defaultRegion: UIPointerRegion
    ) -> UIPointerRegion? {
        hiddenPointerRegion(at: request.location).map { UIPointerRegion(rect: $0) }
    }

    /// The part of the view where the system pointer is hidden, if `location`
    /// is in it: the guest's display while the mouse is the guest's.
    func hiddenPointerRegion(at location: CGPoint) -> CGRect? {
        guard hardwareInput?.hidesSystemPointer == true,
              let frame = pointerMapping()?.displayFrame, frame.contains(location) else { return nil }
        return frame
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        hardwareInput?.hidesSystemPointer == true ? .hidden() : nil
    }
}

/// Kernarium's guest view, which also takes the characters of the system
/// keyboard: the on-screen keyboard types into the guest through the Linux
/// keyboard map, by character. Andarium's view takes no text, and its keys
/// are positions (`GuestHardwareInput`).
final class TextGuestMetalView: GuestMetalView, UIKeyInput {
    private lazy var emptyInputView = UIView(frame: .zero)
    private let sendKey: @MainActor (UInt16, Bool) -> Void
    private var savedAssistantGroups: (leading: [UIBarButtonItemGroup], trailing: [UIBarButtonItemGroup])?

    init(
        frame: CGRect, device: MTLDevice?,
        sendKey: @escaping @MainActor (UInt16, Bool) -> Void = { code, pressed in
            kernarium_runtime_loader_send_key(code, pressed ? 1 : 0)
        }
    ) {
        self.sendKey = sendKey
        super.init(frame: frame, device: device)
        updateAssistantBar()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    fileprivate func updateAssistantBar() {
        let item = inputAssistantItem
        if softwareKeyboardWanted {
            guard let savedAssistantGroups else { return }
            item.leadingBarButtonGroups = savedAssistantGroups.leading
            item.trailingBarButtonGroups = savedAssistantGroups.trailing
            self.savedAssistantGroups = nil
        } else {
            savedAssistantGroups = (item.leadingBarButtonGroups, item.trailingBarButtonGroups)
            item.leadingBarButtonGroups = []
            item.trailingBarButtonGroups = []
        }
    }

    // Replace the system keyboard, not the first responder, while only
    // hardware keys are wanted.
    override var inputView: UIView? { softwareKeyboardWanted ? nil : emptyInputView }
    var hasText: Bool { softwareKeyboardWanted }
    var keyboardType: UIKeyboardType = .asciiCapable
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartDashesType: UITextSmartDashesType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    func insertText(_ text: String) {
        guard softwareKeyboardWanted else { return }
        for character in text {
            guard let stroke = LinuxKeyboard.stroke(for: character) else {
                print("Kernarium: unsupported keyboard character \(character)")
                continue
            }
            if stroke.shifted {
                sendKey(LinuxKeyboard.leftShift, true)
            }
            sendKey(stroke.code, true)
            sendKey(stroke.code, false)
            if stroke.shifted {
                sendKey(LinuxKeyboard.leftShift, false)
            }
        }
    }

    func deleteBackward() {
        guard softwareKeyboardWanted else { return }
        sendKey(LinuxKeyboard.backspace, true)
        sendKey(LinuxKeyboard.backspace, false)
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

/// The runtime's video-layers callback: on the main thread, with the view
/// that registered it. The pictures are borrowed for the call, so each is
/// retained here.
private let guestVideoLayersCallback: kernarium_runtime_video_layers_callback = {
    context, layers, count in
    guard let context else { return }
    var list: [GuestVideoLayer] = []
    if let layers {
        list.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let layer = layers[index]
            let buffer = layer.pixel_buffer.map {
                Unmanaged<CVPixelBuffer>.fromOpaque($0).takeUnretainedValue()
            }
            list.append(GuestVideoLayer(
                id: layer.id,
                rect: CGRect(
                    x: CGFloat(layer.x), y: CGFloat(layer.y),
                    width: CGFloat(layer.width), height: CGFloat(layer.height)
                ),
                z: layer.z,
                alpha: CGFloat(layer.alpha),
                transform: layer.transform,
                pixelBuffer: buffer,
                source: CGRect(
                    x: CGFloat(layer.source_x), y: CGFloat(layer.source_y),
                    width: CGFloat(layer.source_width), height: CGFloat(layer.source_height)
                )
            ))
        }
    }
    MainActor.assumeIsolated {
        Unmanaged<GuestMetalView>.fromOpaque(context).takeUnretainedValue()
            .receiveVideoLayers(list)
    }
}

// MARK: Apple Pencil

/// The guest's stylus (`GuestMetalView.stylus`): what UIKit says of an Apple
/// Pencil, as the plain values `GuestStylusState` decides on. The view only
/// reads UIKit; nothing here decides what the guest is told.
extension GuestMetalView {
    /// A Pencil touch is the stylus's from the moment it begins, when the guest
    /// has a stylus, whatever the application gives the display (the mouse's
    /// routing, the finger path's early return); every other touch is as it was
    /// before the stylus existed, a Pencil touch on a guest without one
    /// included. A touch keeps its destination to its end.
    fileprivate func splitStylus(
        _ touches: Set<UITouch>, beginning: Bool
    ) -> (stylus: [UITouch], others: Set<UITouch>) {
        var taken: [UITouch] = []
        var others = touches
        for touch in touches {
            let identity = ObjectIdentifier(touch)
            let destination = beginning
                ? stylusRouting.begin(identity, isPencil: touch.type == .pencil, hasStylus: stylus != nil)
                : stylusRouting.follow(identity)
            if destination == .stylus {
                taken.append(touch)
                others.remove(touch)
            }
        }
        return (taken, others)
    }

    /// Where the Pencil is at `touch`'s sample, in the touchscreen's range;
    /// nil while the view has no display to map to.
    private func pencilPose(_ touch: UITouch) -> GuestStylusPose? {
        guard let position = pointerMapping()?.position(of: touch.preciseLocation(in: self)) else { return nil }
        let azimuth = touch.azimuthUnitVector(in: self)
        return GuestStylusPose(
            x: Double(position.x), y: Double(position.y), inside: position.inside,
            force: Double(touch.force), maximumForce: Double(touch.maximumPossibleForce),
            altitude: Double(touch.altitudeAngle), azimuthX: Double(azimuth.dx), azimuthY: Double(azimuth.dy))
    }

    /// A host-only change of the view (a resize with the guest's display as it
    /// was, a window that is widened) changes where a point of the view lies on
    /// the display without a guest-size notice, which a display change is the
    /// only other cause of. What the Pencil held was drawn through the old
    /// mapping, so it ends here, and the touch it belonged to is retired through
    /// its end like any forced release's.
    fileprivate func checkStylusMapping() {
        guard stylus != nil else { return }
        let mapping = pointerMapping()
        if let before = stylusMapping, before != mapping { releaseStylus() }
        stylusMapping = mapping
    }

    fileprivate func stylusTouchBegan(_ touch: UITouch) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        // A touch with no position is the state's as well: it ends a hover
        // the guest still shows, and the touch's later samples are its own.
        stylus.touchBegan(stylusOwner, touch: ObjectIdentifier(touch), pose: pencilPose(touch))
    }

    /// One pose for each of UIKit's coalesced samples, and the touch's own when
    /// it is not the last of them.
    fileprivate func stylusTouchMoved(_ touch: UITouch, _ event: UIEvent?) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        var poses = (event?.coalescedTouches(for: touch) ?? []).compactMap { pencilPose($0) }
        if let current = pencilPose(touch) {
            let last = poses.last
            if last == nil || last?.x != current.x || last?.y != current.y || last?.force != current.force {
                poses.append(current)
            }
        }
        stylus.touchMoved(stylusOwner, touch: ObjectIdentifier(touch), poses: poses)
    }

    fileprivate func stylusTouchEnded(_ touch: UITouch) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        stylus.touchEnded(stylusOwner, touch: ObjectIdentifier(touch), pose: pencilPose(touch))
    }

    fileprivate func stylusTouchCancelled(_ touch: UITouch) {
        guard let stylus, let stylusOwner else { return }
        stylus.touchCancelled(stylusOwner, touch: ObjectIdentifier(touch))
    }

    /// The view stops being in a state to hold the Pencil: it leaves its
    /// window, its display changes, the application leaves the front.
    fileprivate func releaseStylus() {
        guard let stylus, let stylusOwner else { return }
        stylus.release(stylusOwner)
    }

    fileprivate func endStylusHover() {
        guard let stylus, let stylusOwner else { return }
        stylus.hoverEnded(stylusOwner)
    }

    fileprivate func installStylusRecognizers() {
        if stylusHoverRecognizer == nil {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHovered(_:)))
            hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            hover.delegate = self
            addGestureRecognizer(hover)
            stylusHoverRecognizer = hover
        }
        if pencilInteraction == nil {
            let interaction = UIPencilInteraction(delegate: self)
            addInteraction(interaction)
            pencilInteraction = interaction
        }
        if stylusObservers.isEmpty {
            stylusObservers = [
                UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                UIScene.willDeactivateNotification,
            ].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notice in
                    let scene = notice.object as? UIScene
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if let scene, scene !== self.window?.windowScene { return }
                        self.releaseStylus()
                    }
                }
            }
        }
    }

    fileprivate func removeStylusRecognizers() {
        if let stylusHoverRecognizer { removeGestureRecognizer(stylusHoverRecognizer) }
        stylusHoverRecognizer = nil
        if let pencilInteraction { removeInteraction(pencilInteraction) }
        pencilInteraction = nil
        for observer in stylusObservers { NotificationCenter.default.removeObserver(observer) }
        stylusObservers = []
    }

    /// The mouse's hover recogniser takes the system pointer alone while the
    /// guest has a stylus, so that a hovering Pencil reaches the stylus's
    /// recogniser only; it takes what it did before, with none.
    fileprivate func restrictMouseHover() {
        guard let hover = hoverRecognizer else { return }
        if stylus != nil {
            if mouseHoverTouchTypes == nil { mouseHoverTouchTypes = hover.allowedTouchTypes }
            hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        } else if let saved = mouseHoverTouchTypes {
            hover.allowedTouchTypes = saved
            mouseHoverTouchTypes = nil
        }
    }

    @objc fileprivate func pencilHovered(_ recognizer: UIHoverGestureRecognizer) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        switch recognizer.state {
        case .began, .changed:
            if let scene = window?.windowScene, scene.activationState != .foregroundActive { return }
            guard let position = pointerMapping()?.position(of: recognizer.location(in: self)) else { return }
            let azimuth = recognizer.azimuthUnitVector(in: self)
            let height = Double(recognizer.zOffset)
            stylus.hoverChanged(stylusOwner, pose: GuestStylusPose(
                x: Double(position.x), y: Double(position.y), inside: position.inside,
                altitude: Double(recognizer.altitudeAngle), azimuthX: Double(azimuth.dx), azimuthY: Double(azimuth.dy),
                distance: height.isFinite ? min(max(height, 0), 1) : 0))
        case .ended, .cancelled, .failed:
            stylus.hoverEnded(stylusOwner)
        default:
            break
        }
    }

    /// What the iPad's Pencil setting says an interaction does, in the terms of
    /// the state: a setting that leaves it to the application, the system's
    /// shortcut, or off.
    private static func pencilAction(_ preferred: UIPencilPreferredAction) -> GuestPencilAction {
        switch preferred {
        case .ignore: .ignore
        case .runSystemShortcut: .systemShortcut
        default: .application
        }
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard let stylus, let stylusOwner else { return }
        stylus.doubleTap(stylusOwner, action: Self.pencilAction(UIPencilInteraction.preferredTapAction))
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard let stylus, let stylusOwner else { return }
        let phase: GuestPencilPhase
        switch squeeze.phase {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        @unknown default: phase = .cancelled
        }
        stylus.squeeze(
            stylusOwner, phase: phase, action: Self.pencilAction(UIPencilInteraction.preferredSqueezeAction))
    }

    #if DEBUG
    /// A scripted run drives the state as this view's owner: the view that
    /// replaced this one retires the token, and the run's calls are refused as
    /// a dismantled view's late callbacks are.
    func scriptedStylusRun() -> GuestStylusScriptRun? {
        guard let stylus, let stylusOwner else { return nil }
        return GuestStylusScriptRun(state: stylus, owner: stylusOwner)
    }
    #endif
}
