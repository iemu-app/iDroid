// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// The native launcher (host services capability `launcher`): iDroidLauncher
/// tells the host about its Home, its files and Android's recent tasks, and
/// the host draws Home and the multitasking cards and sends back what the
/// person does there.
public enum LauncherMessage: Equatable, Sendable {
    // The guest's.
    /// Whether iDroidLauncher holds Android's Home role; the host releases
    /// the native launcher when it does not.
    case role(home: Bool)
    /// iDroidLauncher's Home was resumed or paused.
    case home(LauncherHomeState)
    /// The launcher rewrote these files (`apps`, `icons`, `layout`).
    case files(changed: [String], generation: Int)
    case tasks(LauncherTaskList)
    /// The navigation bar's Recents button; for a guest that takes `cards`,
    /// Android's Home or Back over the cards.
    case overview(LauncherOverviewAction)
    /// The guest's smallest width and the navigation bar the host draws on
    /// a large screen (a guest whose `hello` names `launcher.bar`).
    case bar(LauncherBar)
    /// Slide Over's bubbles, while the guest is Android's bubble bar (a
    /// guest whose `hello` names `launcher.slideover`); none once it is not.
    case bubbles(LauncherBubbles)
    /// A task asked to be one side of Android's split screen (its window
    /// handle's menu): the host's cards choose the task beside it.
    case splitSelect(task: Int, position: LauncherSplitPosition)
    // The host's. `animate` false on `open`, `task` and `goHome` (a guest
    // whose `hello` names `launcher.motion`) asks for no window animation of
    // Android's: the host draws the motion itself.
    case open(LauncherAppKey, animate: Bool = true)
    case task(id: Int, action: LauncherTaskAction, animate: Bool = true)
    /// Android's split screen shows two of the tasks, `first` on the left
    /// (or the top) (a guest whose `hello` names `launcher.split`).
    case split(first: Int, second: Int)
    /// Opens a launcher activity in Android's split screen at a side: beside
    /// the app in front, or in place of the split screen's app at that side
    /// (a guest whose `hello` names `launcher.split.open`).
    case splitOpen(LauncherAppKey, position: LauncherSplitPosition)
    /// Go to Android's Home; `cards` where the cards stay open over it (a
    /// removed card's app gives way to Home), which its HOME intent then
    /// does not close.
    case goHome(animate: Bool = true, cards: Bool = false)
    /// The mode the guest's screen is used in, which the host decides from
    /// its smallest width; the host draws a large screen's navigation bar
    /// once it said one.
    case mode(LauncherMode)
    /// Android's Back.
    case back
    /// Opens SystemUI's notifications or quick settings (a guest whose
    /// `hello` names `launcher.desktop`).
    case panel(LauncherPanel)
    /// The cards opened or closed (a guest whose `hello` names
    /// `launcher.cards`), or a panel over Home (the drawer, a folder, the
    /// widget picker; a guest that names `launcher.panels`): while they are
    /// open Android's Home is in front, as it is under Launcher3's overview,
    /// so Android's Home and Back act on them.
    case cards(shown: Bool)
    /// The whole new `layout.json`, which the launcher validates and writes.
    case layout(LauncherLayout)
    /// Whether the status bar's icons over the native Home are dark.
    case appearance(darkIcons: Bool)
    /// Opens Android's details of the app's package (a guest whose `hello`
    /// names `launcher.info`).
    case info(LauncherAppKey)
    /// A web search Android performs (a guest whose `hello` names
    /// `launcher.search`).
    case search(query: String)
    /// Whether the guest is Android's bubble bar, whose app bubbles are Slide
    /// Over: in tablet mode (a guest whose `hello` names `launcher.slideover`).
    case slideOver(enabled: Bool)
    /// A request of Slide Over's bubbles (a guest whose `hello` names
    /// `launcher.slideover`).
    case bubble(LauncherBubbleCommand)
}

extension LauncherMessage {
    /// The longest query of `search`, in UTF-16 code units.
    public static let longestQuery = 1024
    /// The guest's capability that it takes `animate` false.
    public static let motionCapability = "launcher.motion"
    /// The guest's capability that it takes `splitOpen` and says its split
    /// screen's axis in `bar`.
    public static let splitOpenCapability = "launcher.split.open"
}

/// iDroidLauncher's Home: shown or not, the display-layer region its window
/// leaves for the native Home, the navigation mode, the height of the bottom
/// gesture inset in guest pixels, and how Android has turned its picture.
public struct LauncherHomeState: Equatable, Sendable {
    public enum Navigation: String, Sendable {
        case buttons
        case gestures
    }

    public static let largestInset = 4096
    /// The region iDroidLauncher's Home leaves (`NativeHome.REGION`).
    public static let homeRegion = 0xC000

    public var visible: Bool
    public var region: Int
    public var navigation: Navigation
    public var gestureInset: Int
    /// Android's display rotation (`Surface.ROTATION_*`), 0 to 3: the quarter
    /// turns, clockwise, of its picture on the display. A display that does
    /// not turn with the device (an iPhone's) has Android turn its picture
    /// inside it, and what the host draws over the picture turns with it.
    public var rotation: Int
    /// Whether SystemUI's shade (its notifications or quick settings) is
    /// open or opening over what shows: a frame copied then is not the app's.
    public var shade: Bool

    public init(visible: Bool, region: Int, navigation: Navigation, gestureInset: Int, rotation: Int = 0,
                shade: Bool = false) {
        self.visible = visible
        self.region = region
        self.navigation = navigation
        self.gestureInset = gestureInset
        self.rotation = rotation
        self.shade = shade
    }

    /// The height in guest pixels of the strip at the bottom of a Home that
    /// shows where three-button navigation's bar is (the inset is the bar's
    /// height then), which the host reserves for the guest: the frame between
    /// the buttons is transparent over Home, so a touch there would land on
    /// the native Home instead. Nil in gesture navigation, whose band the host
    /// takes itself, and while Home does not show.
    public var navigationBar: Int? {
        visible && navigation == .buttons && gestureInset > 0 ? gestureInset : nil
    }
}

/// The navigation bar of a large screen, where SystemUI draws none and the
/// host draws it over the guest's display: what to draw, whether it shows
/// now, and its height at the bottom of the screen in guest pixels.
public struct LauncherBar: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// A phone's screen, whose bar is SystemUI's.
        case none
        /// Back, Home and Recents.
        case buttons
        /// The gesture pill.
        case gestures
        /// PC mode's taskbar.
        case taskbar
    }

    /// The guest's smallest width, in dp (Android's 160 per inch, an iOS point).
    public var smallestWidth: Int
    public var kind: Kind
    public var shown: Bool
    public var height: Int
    /// Dark buttons, over a light application.
    public var dark: Bool
    /// The keyboard is up: Back puts it away.
    public var keyboard: Bool
    /// How Android's split screen places its apps on the screen as it stands
    /// (a guest whose `hello` names `launcher.split.open`); nil when the
    /// guest does not say.
    public var split: LauncherSplitAxis?

    public init(smallestWidth: Int, kind: Kind, shown: Bool, height: Int, dark: Bool = false, keyboard: Bool = false,
                split: LauncherSplitAxis? = nil) {
        self.smallestWidth = smallestWidth
        self.kind = kind
        self.shown = shown
        self.height = height
        self.dark = dark
        self.keyboard = keyboard
        self.split = split
    }

    /// Whether the host draws the bar now.
    public var drawn: Bool { shown && kind != .none && height > 0 }
}

/// What the guest's screen is used as: a phone (a smallest width under
/// 600 dp, Android's large-screen line), a tablet, or a tablet in PC mode,
/// whose apps are Android's desktop windows over a taskbar.
public enum LauncherMode: String, Sendable {
    case phone
    case tablet
    case pc

    /// Android's large screens begin here (`Utilities.isLargeScreen`).
    public static let largeScreenWidth = 600

    /// The defaults key of the person's choice of PC mode for a tablet.
    public static let desktopKey = "andarium.launcher.desktop"

    /// A phone's screen is a phone's; a tablet's is in PC mode where the
    /// person chose it and the guest has Android's desktop windows.
    public static func of(smallestWidth: Int, desktopChosen: Bool = false, desktopOffered: Bool = false) -> LauncherMode {
        guard smallestWidth >= largeScreenWidth else { return .phone }
        return desktopChosen && desktopOffered ? .pc : .tablet
    }

    /// Whether the person may switch between tablet and PC mode: a tablet's
    /// screen (its smallest width, from its resolution and density) and a
    /// guest with desktop windows. A phone's screen has the phone's mode alone.
    public static func offersChoice(smallestWidth: Int, desktopOffered: Bool) -> Bool {
        smallestWidth >= largeScreenWidth && desktopOffered
    }
}

/// SystemUI's panels, which PC mode's taskbar opens.
public enum LauncherPanel: String, Sendable {
    case notifications
    case settings
}

public enum LauncherOverviewAction: String, Sendable {
    case toggle, show, hide
    /// Back over the cards: they close and the task they opened over returns.
    case back
}

public enum LauncherTaskAction: String, Sendable {
    /// Bring the task to the front: in PC mode a desktop window, restored
    /// if it was minimized.
    case front
    /// Remove it from the recent tasks.
    case remove
    /// Minimize its desktop window (a guest whose `hello` names
    /// `launcher.desktop`).
    case minimize
}

extension LauncherMessage {
    /// The header fields and body of the message's frame.
    func encoded() -> ([String: Any], Data) {
        func app(_ type: String, _ key: LauncherAppKey) -> [String: Any] {
            ["t": type, "component": key.component.identifier, "user": key.user]
        }
        /// `animate` is said only when it is false.
        func animated(_ fields: [String: Any], _ animate: Bool) -> [String: Any] {
            animate ? fields : fields.merging(["animate": false]) { $1 }
        }
        switch self {
        case let .role(home):
            return (["t": "launcher.role", "home": home], Data())
        case let .home(state):
            var header: [String: Any] = ["t": "launcher.home", "visible": state.visible, "region": state.region,
                                         "nav": state.navigation.rawValue, "gestureInset": state.gestureInset]
            if state.rotation != 0 { header["rotation"] = state.rotation }
            if state.shade { header["shade"] = true }
            return (header, Data())
        case let .files(changed, generation):
            return (["t": "launcher.files", "changed": changed, "generation": generation], Data())
        case let .tasks(list):
            let tasks = list.tasks.map { task -> [String: Any] in
                var entry: [String: Any] = ["id": task.id, "label": task.label, "user": task.user]
                if let component = task.component { entry["component"] = component.identifier }
                if let split = task.split { entry["split"] = split }
                if let window = task.window {
                    entry["running"] = window.running
                    entry["visible"] = window.visible
                    entry["freeform"] = window.freeform
                }
                return entry
            }
            return (["t": "launcher.tasks", "tasks": tasks, "foreground": list.foreground ?? NSNull()], Data())
        case let .overview(action):
            return (["t": "launcher.overview", "action": action.rawValue], Data())
        case let .bar(bar):
            var header: [String: Any] = ["t": "launcher.bar", "sw": bar.smallestWidth, "kind": bar.kind.rawValue,
                                         "shown": bar.shown, "height": bar.height, "dark": bar.dark,
                                         "ime": bar.keyboard]
            if let split = bar.split { header["split"] = split.rawValue }
            return (header, Data())
        case let .open(key, animate):
            return (animated(app("launcher.open", key), animate), Data())
        case let .task(id, action, animate):
            return (animated(["t": "launcher.task", "id": id, "action": action.rawValue], animate), Data())
        case let .split(first, second):
            return (["t": "launcher.split", "first": first, "second": second], Data())
        case let .splitOpen(key, position):
            return (app("launcher.split.open", key).merging(["position": position.rawValue]) { $1 }, Data())
        case let .splitSelect(task, position):
            return (["t": "launcher.split.select", "task": task, "position": position.rawValue], Data())
        case let .goHome(animate, cards):
            var header = animated(["t": "launcher.home.go"], animate)
            if cards { header["cards"] = true }
            return (header, Data())
        case let .mode(mode):
            return (["t": "launcher.mode", "mode": mode.rawValue], Data())
        case .back:
            return (["t": "launcher.back"], Data())
        case let .panel(panel):
            return (["t": "launcher.panel", "panel": panel.rawValue], Data())
        case let .cards(shown):
            return (["t": "launcher.cards", "shown": shown], Data())
        case let .layout(layout):
            return (["t": "launcher.layout"], layout.encoded())
        case let .appearance(darkIcons):
            return (["t": "launcher.appearance", "darkIcons": darkIcons], Data())
        case let .info(key):
            return (app("launcher.info", key), Data())
        case let .search(query):
            return (["t": "launcher.search", "query": query], Data())
        case let .bubbles(state):
            let bubbles = state.bubbles.map { bubble -> [String: Any] in
                ["key": bubble.key, "package": bubble.package, "user": bubble.user, "label": bubble.label,
                 "app": bubble.app]
            }
            var header: [String: Any] = ["t": "launcher.bubbles", "bubbles": bubbles,
                                         "selected": state.selected ?? NSNull(), "expanded": state.expanded,
                                         "side": state.side.rawValue]
            if let panel = state.panel {
                header["panel"] = [Int(panel.minX), Int(panel.minY), Int(panel.maxX), Int(panel.maxY)]
            }
            return (header, Data())
        case let .slideOver(enabled):
            return (["t": "launcher.slideover", "enabled": enabled], Data())
        case let .bubble(command):
            var header: [String: Any] = ["t": "launcher.bubble"]
            switch command {
            case let .show(key): header.merge(["action": "show", "key": key]) { $1 }
            case .collapse: header["action"] = "collapse"
            case let .drag(key): header.merge(["action": "drag", "key": key]) { $1 }
            case let .drop(side): header.merge(["action": "drop", "side": side.rawValue]) { $1 }
            case let .dismiss(key): header.merge(["action": "dismiss", "key": key]) { $1 }
            case let .fullscreen(key): header.merge(["action": "fullscreen", "key": key]) { $1 }
            case let .open(app, side):
                header.merge(["action": "open", "component": app.component.identifier, "user": app.user]) { $1 }
                if let side { header["side"] = side.rawValue }
            }
            return (header, Data())
        }
    }

    /// The message of a `launcher.` frame; nil for one this side does not know.
    static func decode(_ type: String, _ fields: [String: Any], _ body: Data) throws -> LauncherMessage? {
        let malformed = HostServicesMessage.Failure.malformed
        func int(_ key: String) throws -> Int {
            guard let value = LauncherJSON.int(fields[key]) else { throw malformed }
            return value
        }
        func bool(_ key: String) throws -> Bool {
            guard let value = LauncherJSON.bool(fields[key]) else { throw malformed }
            return value
        }
        func app() throws -> LauncherAppKey {
            guard let key = LauncherJSON.key(fields) else { throw malformed }
            return key
        }
        var animate: Bool { LauncherJSON.bool(fields["animate"]) ?? true }
        switch type {
        case "launcher.role":
            return .role(home: try bool("home"))
        case "launcher.home":
            let inset = LauncherJSON.int(fields["gestureInset"]) ?? 0
            // A mode this side does not know leaves the guest its own touches.
            let navigation = (fields["nav"] as? String).flatMap(LauncherHomeState.Navigation.init) ?? .buttons
            // A rotation that is none of the four is the picture upright.
            let rotation = LauncherJSON.int(fields["rotation"]).flatMap { (0...3).contains($0) ? $0 : nil } ?? 0
            return .home(LauncherHomeState(
                visible: try bool("visible"), region: try int("region"), navigation: navigation,
                gestureInset: min(max(inset, 0), LauncherHomeState.largestInset), rotation: rotation,
                shade: fields["shade"] as? Bool ?? false))
        case "launcher.files":
            return .files(changed: fields["changed"] as? [String] ?? [],
                          generation: LauncherJSON.int(fields["generation"]) ?? 0)
        case "launcher.tasks":
            guard let entries = fields["tasks"] as? [Any] else { throw malformed }
            var tasks: [LauncherTask] = []
            for entry in entries.prefix(LauncherTaskList.maximumTasks) {
                guard let entry = entry as? [String: Any], let id = LauncherJSON.int(entry["id"]) else {
                    throw malformed
                }
                let component = (entry["component"] as? String).flatMap(AndroidComponent.init(identifier:))
                // A task's window state comes from a guest in PC mode, all of it or none.
                var window: LauncherTask.Window?
                if let running = LauncherJSON.bool(entry["running"]), let visible = LauncherJSON.bool(entry["visible"]),
                   let freeform = LauncherJSON.bool(entry["freeform"]) {
                    window = LauncherTask.Window(running: running, visible: visible, freeform: freeform)
                }
                tasks.append(LauncherTask(
                    id: id, component: component, label: LauncherJSON.line(entry["label"] as? String ?? ""),
                    user: LauncherJSON.int(entry["user"]) ?? 0, split: LauncherJSON.int(entry["split"]),
                    window: window))
            }
            return .tasks(LauncherTaskList(tasks: tasks, foreground: LauncherJSON.int(fields["foreground"])))
        case "launcher.overview":
            guard let action = (fields["action"] as? String).flatMap(LauncherOverviewAction.init) else {
                throw malformed
            }
            return .overview(action)
        case "launcher.bar":
            // A bar this side does not know is one it does not draw.
            let kind = (fields["kind"] as? String).flatMap(LauncherBar.Kind.init) ?? .none
            let height = LauncherJSON.int(fields["height"]) ?? 0
            return .bar(LauncherBar(
                smallestWidth: try int("sw"), kind: kind, shown: try bool("shown"),
                height: min(max(height, 0), LauncherHomeState.largestInset),
                dark: LauncherJSON.bool(fields["dark"]) ?? false, keyboard: LauncherJSON.bool(fields["ime"]) ?? false,
                // An axis this side does not know is one the guest did not say.
                split: (fields["split"] as? String).flatMap(LauncherSplitAxis.init)))
        case "launcher.open":
            return .open(try app(), animate: animate)
        case "launcher.task":
            guard let action = (fields["action"] as? String).flatMap(LauncherTaskAction.init) else { throw malformed }
            return .task(id: try int("id"), action: action, animate: animate)
        case "launcher.split":
            return .split(first: try int("first"), second: try int("second"))
        case "launcher.split.open":
            guard let position = (fields["position"] as? String).flatMap(LauncherSplitPosition.init) else {
                throw malformed
            }
            return .splitOpen(try app(), position: position)
        case "launcher.split.select":
            guard let position = (fields["position"] as? String).flatMap(LauncherSplitPosition.init) else {
                throw malformed
            }
            return .splitSelect(task: try int("task"), position: position)
        case "launcher.home.go":
            return .goHome(animate: animate, cards: fields["cards"] as? Bool ?? false)
        case "launcher.mode":
            guard let mode = (fields["mode"] as? String).flatMap(LauncherMode.init) else { throw malformed }
            return .mode(mode)
        case "launcher.back":
            return .back
        case "launcher.panel":
            guard let panel = (fields["panel"] as? String).flatMap(LauncherPanel.init) else { throw malformed }
            return .panel(panel)
        case "launcher.cards":
            return .cards(shown: try bool("shown"))
        case "launcher.layout":
            guard let layout = try? LauncherLayout.decode(body) else { throw malformed }
            return .layout(layout)
        case "launcher.appearance":
            return .appearance(darkIcons: try bool("darkIcons"))
        case "launcher.info":
            return .info(try app())
        case "launcher.search":
            guard let query = fields["query"] as? String else { throw malformed }
            return .search(query: query)
        case "launcher.bubbles":
            return .bubbles(try LauncherBubbles.decode(fields))
        case "launcher.slideover":
            return .slideOver(enabled: try bool("enabled"))
        case "launcher.bubble":
            return .bubble(try LauncherBubbleCommand.decode(fields))
        default:
            return nil
        }
    }
}
