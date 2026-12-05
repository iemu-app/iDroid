// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Observation
import UIKit

/// VoiceOver, Switch Control and the device's other assistive technologies on
/// Android's own accessibility tree (`a11y`, the guest's accessibility
/// service). It keeps the tree the guest sends (`AndroidAccessibilityTree`),
/// makes elements of it (`AndroidAccessibilityPlan`), gives them to the
/// display's container in reading order with the views of the regions the
/// device fills (a WebView's web view, the native launcher's Home) at their
/// place and the views over the display after them, and sends the guest what
/// the elements are asked to do. It tells the guest when to run
/// (`AndroidAccessibilityBridgeState`): while one of those technologies is on
/// and a guest that offers it is connected.
@MainActor
@Observable
final class GuestAccessibility: GuestAccessibilityContent {
    private(set) var state = AndroidAccessibilityBridgeState()
    /// Told when the guest's offer or whether the bridge is on changes: the
    /// offer is nil while no guest's host services are connected.
    @ObservationIgnored var changed: (@MainActor (_ offered: Bool?, _ on: Bool) -> Void)?
    /// What VoiceOver is told; a test watches it.
    @ObservationIgnored var posted: (@MainActor (UIAccessibility.Notification, Any?) -> Void)?

    @ObservationIgnored private var offered: Bool?
    @ObservationIgnored private var send: ((HostServicesMessage) -> Void)?
    @ObservationIgnored private var sentState: AndroidAccessibilityMessage?
    @ObservationIgnored private var tree = AndroidAccessibilityTree()
    @ObservationIgnored private var plan = AndroidAccessibilityPlan()
    @ObservationIgnored private var planRegions: [AndroidAccessibilityRegion] = []
    @ObservationIgnored private var planIsCurrent = false
    @ObservationIgnored private var cache: [AndroidAccessibilityElement.Key: AndroidElement] = [:]
    @ObservationIgnored private weak var container: UIView?
    @ObservationIgnored private weak var display: GuestMetalView?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var nextRequest = 1
    @ObservationIgnored private var replies: [Int: @MainActor (Bool) -> Void] = [:]
    /// The element VoiceOver was last on, and when it left it: VoiceOver
    /// moves on from one element to the next within a moment.
    @ObservationIgnored private var focused: AndroidAccessibilityElement.Key?
    @ObservationIgnored private var focusLeftAt: ContinuousClock.Instant?
    /// What the next notification says: a new screen, the node Android moved
    /// the focus to.
    @ObservationIgnored private var screenChangePending = false
    @ObservationIgnored private var focusPending: Int?
    @ObservationIgnored private var notifying: Task<Void, Never>?
    /// Seconds a notification waits for more changes to come with it.
    @ObservationIgnored var notificationDelay: Duration = .milliseconds(200)

    init(forced: Bool) {
        state.forced = forced
        state.alwaysOn = UserDefaults.standard.bool(forKey: GuestAccessibilityChoice.alwaysOnKey)
        readStatus()
        let center = NotificationCenter.default
        for name in [UIAccessibility.voiceOverStatusDidChangeNotification,
                     UIAccessibility.switchControlStatusDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.readStatus() }
            })
        }
    }

    // MARK: State

    private func readStatus() {
        state.voiceOver = UIAccessibility.isVoiceOverRunning
        state.switchControl = UIAccessibility.isSwitchControlRunning
        stateChanged()
    }

    /// The person's choices: on without VoiceOver, and direct touch.
    func update(alwaysOn: Bool, directTouch: Bool) {
        let wasDirect = state.directTouch
        state.alwaysOn = alwaysOn
        state.directTouch = directTouch
        stateChanged()
        if wasDirect != directTouch, state.isOn {
            // The display became one element, or the elements again.
            screenChangePending = true
            scheduleNotification()
        }
    }

    /// A test answers for the system's assistive technologies.
    func setForTesting(voiceOver: Bool, switchControl: Bool = false) {
        state.voiceOver = voiceOver
        state.switchControl = switchControl
        stateChanged()
    }

    private func stateChanged() {
        if !state.isOn { forgetTree() }
        let message = state.message
        if let send, message != sentState {
            // A guest told to run sends a full tree.
            sentState = message
            send(.accessibility(message))
            print("Andarium: Android's accessibility service is told \(state.isOn ? "to run" : "to stop")"
                + (state.explores ? ", exploring by touch" : ""))
        }
        changed?(offered, state.isOn)
    }

    // MARK: The guest

    /// A guest's host services answered; `send` reaches them.
    func connect(offered: Bool, send: @escaping (HostServicesMessage) -> Void) {
        self.offered = offered
        self.send = offered ? send : nil
        sentState = nil
        state.guestOffers = offered
        forgetTree()
        stateChanged()
    }

    /// The guest's host services went away, or the run ended.
    func disconnect() {
        offered = nil
        send = nil
        sentState = nil
        state.guestOffers = false
        state.directTouch = false
        for reply in replies.values { reply(false) }
        replies = [:]
        forgetTree()
        stateChanged()
        post(.layoutChanged, nil)
    }

    private func forgetTree() {
        tree.reset()
        plan = AndroidAccessibilityPlan()
        planIsCurrent = false
        cache = [:]
        focused = nil
    }

    func handle(_ message: AndroidAccessibilityMessage) {
        switch message {
        case let .tree(update):
            // Kept current in direct touch too, so the elements are there when it ends.
            guard state.isOn else { return }
            guard tree.apply(update) == .applied else {
                send?(.accessibility(.refresh))
                return
            }
            planIsCurrent = false
            if update.full {
                print("Andarium: Android's accessibility tree: \(update.nodes.count) nodes in \(update.windows.count) windows")
            }
            guard state.showsElements else { return }
            if update.screenChanged { screenChangePending = true }
            if let focus = update.focus { focusPending = focus }
            scheduleNotification()
        case let .announce(text, assertive):
            guard state.isOn else { return }
            let words = NSAttributedString(string: text, attributes: [.accessibilitySpeechQueueAnnouncement: !assertive])
            post(.announcement, words)
        case let .reply(request, ok):
            replies.removeValue(forKey: request)?(ok)
        default:
            break
        }
    }

    private func request(_ node: Int, _ action: AndroidAccessibilityRequest, reply: (@MainActor (Bool) -> Void)? = nil) {
        guard let send else {
            reply?(false)
            return
        }
        var number: Int?
        if let reply {
            number = nextRequest
            nextRequest += 1
            replies[nextRequest - 1] = reply
        }
        send(.accessibility(.action(request: number, node: node, action)))
    }

    private func global(_ action: AndroidGlobalAction) {
        send?(.accessibility(.global(request: nil, action)))
    }

    // MARK: Notifications

    private func post(_ notification: UIAccessibility.Notification, _ argument: Any?) {
        posted?(notification, argument)
        UIAccessibility.post(notification: notification, argument: argument)
    }

    /// Tells VoiceOver of the changes once they settle: a new screen moves it
    /// to the screen's first element, a node Android focused moves it there,
    /// and anything else keeps its place.
    private func scheduleNotification() {
        guard notifying == nil else { return }
        let delay = notificationDelay
        notifying = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            notifying = nil
            notify()
        }
    }

    private func notify() {
        let screen = screenChangePending
        let focus = focusPending
        screenChangePending = false
        focusPending = nil
        guard let container else {
            post(screen ? .screenChanged : .layoutChanged, nil)
            return
        }
        let current = currentPlan(regions: planRegions)
        if screen {
            post(.screenChanged, current.screenFocus.map { element($0, in: container) })
        } else if let focus, let target = current.element(standingFor: focus, in: tree) {
            post(.layoutChanged, element(target.key, in: container))
        } else {
            post(.layoutChanged, nil)
        }
    }

    // MARK: Elements

    private func currentPlan(regions: [AndroidAccessibilityRegion]) -> AndroidAccessibilityPlan {
        if !planIsCurrent || regions != planRegions {
            plan = AndroidAccessibilityPlan(tree: tree, regions: regions)
            planRegions = regions
            planIsCurrent = true
            let keys = Set(plan.elements.map(\.key))
            cache = cache.filter { keys.contains($0.key) }
        }
        return plan
    }

    private func element(_ key: AndroidAccessibilityElement.Key, in container: UIView) -> AndroidElement {
        if let cached = cache[key], cached.accessibilityContainer as? UIView === container { return cached }
        let made = AndroidElement(container: container, bridge: self, key: key)
        cache[key] = made
        return made
    }

    func accessibilityElements(
        container: UIView, display: GuestMetalView, regions: [(layer: GuestDisplayLayer, view: UIView)]
    ) -> [Any] {
        self.container = container
        self.display = display
        guard state.showsElements else { return [] }
        let shown = regions.map { region in
            AndroidAccessibilityRegion(id: region.layer.id, rect: AndroidRect(
                left: Int(region.layer.rect.minX.rounded()), top: Int(region.layer.rect.minY.rounded()),
                right: Int(region.layer.rect.maxX.rounded()), bottom: Int(region.layer.rect.maxY.rounded())))
        }
        let views = Dictionary(regions.map { ($0.layer.id, $0.view) }, uniquingKeysWith: { first, _ in first })
        var result: [Any] = []
        for item in currentPlan(regions: shown).items {
            switch item {
            case let .element(element): result.append(self.element(element.key, in: container))
            case let .region(id): if let view = views[id] { result.append(view) }
            }
        }
        // The device's own views over the display: the native launcher's bar,
        // cards and menus.
        result.append(contentsOf: display.subviews.filter { !$0.isHidden && $0.alpha > 0.01 })
        return result
    }

    func displayRegionsDidChange() {
        guard state.showsElements else { return }
        scheduleNotification()
    }

    /// What the element of `key` is now; nil once the guest no longer shows it.
    func model(_ key: AndroidAccessibilityElement.Key) -> AndroidAccessibilityElement? {
        plan.element(key)
    }

    /// Android's view id of the element's node, for a test to find it by.
    func viewId(_ key: AndroidAccessibilityElement.Key) -> String? {
        guard case let .node(id) = key else { return nil }
        return tree[id]?.viewId
    }

    /// The element's frame on the screen.
    func screenFrame(_ element: AndroidAccessibilityElement) -> CGRect {
        guard let display, let container,
              let mapping = GuestPixelMapping(unitPixel: display.viewRect(forGuestPixels: CGRect(x: 0, y: 0, width: 1, height: 1)))
        else { return .zero }
        let local = container.convert(mapping.viewRect(element.frame), from: display)
        return UIAccessibility.convertToScreenCoordinates(local, in: container)
    }

    // MARK: What the elements do

    func activate(_ key: AndroidAccessibilityElement.Key) -> Bool {
        switch key {
        case let .node(node):
            request(node, .standard(.click))
        case .window:
            // An app that gives nothing: touches straight to it.
            directTouchWanted?(true)
        }
        return true
    }

    /// Asks the model for direct touch, which tells this object back
    /// (`update`).
    @ObservationIgnored var directTouchWanted: (@MainActor (Bool) -> Void)?

    func adjust(_ key: AndroidAccessibilityElement.Key, increment: Bool) {
        guard case let .node(node) = key, let action = tree.adjustment(of: node, increment: increment) else { return }
        request(node, action)
    }

    func scroll(_ key: AndroidAccessibilityElement.Key, _ direction: AndroidScrollDirection) -> Bool {
        guard case let .node(node) = key, let target = tree.scroll(from: node, direction) else { return false }
        request(target.node, .standard(target.action)) { [weak self] ok in
            guard ok, let self else { return }
            // The rows that show once the tree has the scroll, as VoiceOver says them.
            let delay = notificationDelay * 2
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard let self else { return }
                let status = tree.shownRows(of: target.node).map {
                    AccessibilityBridgeWords.rows(first: $0.first + 1, last: $0.last + 1, of: $0.count)
                }
                post(.pageScrolled, status)
            }
        }
        return true
    }

    func escape() -> Bool {
        guard send != nil else { return false }
        global(.back)
        return true
    }

    func perform(_ action: AndroidAccessibilityElement.Action, on key: AndroidAccessibilityElement.Key) {
        guard let node = model(key)?.node else {
            if action == .directTouch { directTouchWanted?(true) }
            return
        }
        switch action {
        case .longPress: request(node, .standard(.longClick))
        case let .custom(id, _): request(node, .custom(id: id))
        case .expand: request(node, .standard(.expand))
        case .collapse: request(node, .standard(.collapse))
        case .dismiss: request(node, .standard(.dismiss))
        case .notifications: global(.notifications)
        case .quickSettings: global(.quickSettings)
        case .directTouch: directTouchWanted?(true)
        }
    }

    /// VoiceOver came to the element: Android's accessibility focus follows,
    /// so the application sees it and brings it into view, and a list whose
    /// edge VoiceOver moved on to scrolls on, as under TalkBack.
    func focusMoved(to key: AndroidAccessibilityElement.Key) {
        let movedOn = focusLeftAt.map { ContinuousClock.now - $0 < .seconds(1) } ?? true
        let previous = movedOn ? focused : nil
        focused = key
        focusLeftAt = nil
        guard case let .node(node) = key else { return }
        request(node, .accessibilityFocus)
        if let edge = plan.edgeScroll(from: previous, to: key, in: tree) {
            request(edge.node, .standard(edge.action))
        }
    }

    func focusLeft(_ key: AndroidAccessibilityElement.Key) {
        if focused == key { focusLeftAt = .now }
    }
}

/// One element of Android's screen. It reads what it says from the bridge
/// each time it is asked, so the same object follows its node while Android
/// changes it, and VoiceOver keeps its place.
final class AndroidElement: UIAccessibilityElement {
    let key: AndroidAccessibilityElement.Key
    private weak var bridge: GuestAccessibility?

    /// The traits of a text field: VoiceOver speaks a field and its editing
    /// for them, and the system's text field carries the one that says so.
    private static let textEntryTraits = UITextField().accessibilityTraits

    init(container: UIView, bridge: GuestAccessibility, key: AndroidAccessibilityElement.Key) {
        self.key = key
        self.bridge = bridge
        super.init(accessibilityContainer: container)
    }

    private var model: AndroidAccessibilityElement? { bridge?.model(key) }

    override var accessibilityIdentifier: String? {
        get { bridge?.viewId(key) }
        set {}
    }

    override var accessibilityLabel: String? {
        get {
            guard let model else { return nil }
            if case .window = model.key, model.label.isEmpty { return AccessibilityBridgeWords.untitledApp }
            return model.label.isEmpty ? nil : model.label
        }
        set {}
    }

    override var accessibilityValue: String? {
        get { model?.value?.spoken() }
        set {}
    }

    override var accessibilityHint: String? {
        get {
            guard let model else { return nil }
            if case .window = model.key { return AccessibilityBridgeWords.noInformation }
            let parts = [model.error.map(AccessibilityBridgeWords.error)].compactMap { $0 } + model.hints
            return parts.isEmpty ? nil : parts.joined(separator: ". ")
        }
        set {}
    }

    override var accessibilityTraits: UIAccessibilityTraits {
        get {
            guard let traits = model?.traits else { return .none }
            var result: UIAccessibilityTraits = []
            if traits.contains(.button) { result.insert(.button) }
            if traits.contains(.toggle) { result.insert(.toggleButton) }
            if traits.contains(.header) { result.insert(.header) }
            if traits.contains(.adjustable) { result.insert(.adjustable) }
            if traits.contains(.image) { result.insert(.image) }
            if traits.contains(.staticText) { result.insert(.staticText) }
            if traits.contains(.selected) { result.insert(.selected) }
            if traits.contains(.notEnabled) { result.insert(.notEnabled) }
            if traits.contains(.searchField) { result.insert(.searchField) }
            if traits.contains(.textEntry) { result.formUnion(Self.textEntryTraits) }
            return result
        }
        set {}
    }

    override var accessibilityFrame: CGRect {
        get {
            guard let bridge, let model else { return .zero }
            return bridge.screenFrame(model)
        }
        set {}
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard let model, !model.actions.isEmpty else { return nil }
            return model.actions.map { action in
                UIAccessibilityCustomAction(name: Self.name(action)) { [weak self] _ in
                    guard let self, let bridge = self.bridge else { return false }
                    bridge.perform(action, on: self.key)
                    return true
                }
            }
        }
        set {}
    }

    private static func name(_ action: AndroidAccessibilityElement.Action) -> String {
        switch action {
        case let .longPress(label): label ?? AccessibilityBridgeWords.longPress
        case let .custom(_, label): label
        case .expand: AccessibilityBridgeWords.expand
        case .collapse: AccessibilityBridgeWords.collapse
        case .dismiss: AccessibilityBridgeWords.dismiss
        case .notifications: AccessibilityBridgeWords.notifications
        case .quickSettings: AccessibilityBridgeWords.quickSettings
        case .directTouch: AccessibilityBridgeWords.directTouch
        }
    }

    override func accessibilityActivate() -> Bool {
        // Never false: VoiceOver would then tap the display, which is no
        // touch Android takes while it explores by touch.
        guard let bridge else { return true }
        return bridge.activate(key)
    }

    override func accessibilityIncrement() {
        guard let bridge else { return }
        bridge.adjust(key, increment: true)
    }

    override func accessibilityDecrement() {
        guard let bridge else { return }
        bridge.adjust(key, increment: false)
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard let bridge else { return false }
        let mapped: AndroidScrollDirection = switch direction {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        case .next: .next
        case .previous: .previous
        @unknown default: .next
        }
        return bridge.scroll(key, mapped)
    }

    override func accessibilityPerformEscape() -> Bool {
        guard let bridge else { return false }
        return bridge.escape()
    }

    override func accessibilityElementDidBecomeFocused() {
        guard let bridge else { return }
        bridge.focusMoved(to: key)
    }

    override func accessibilityElementDidLoseFocus() {
        guard let bridge else { return }
        bridge.focusLeft(key)
    }
}
