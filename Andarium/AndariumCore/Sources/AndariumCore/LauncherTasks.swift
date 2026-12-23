// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A recent task of Android's, as the multitasking cards show it.
public struct LauncherTask: Equatable, Sendable, Identifiable {
    public let id: Int
    /// The activity that started it; nil for a task without one.
    public let component: AndroidComponent?
    public let label: String
    public let user: Int
    /// The task Android's split screen shows beside this one; nil outside
    /// split screen (a guest whose `hello` names `launcher.split`).
    public let split: Int?
    /// Its window, from a guest in PC mode; nil from any other.
    public let window: Window?

    /// A task's window in PC mode.
    public struct Window: Equatable, Sendable {
        /// The task has an activity: it is open.
        public var running: Bool
        public var visible: Bool
        /// It is a desktop window (Android's freeform windowing mode).
        public var freeform: Bool

        public init(running: Bool, visible: Bool, freeform: Bool) {
            self.running = running
            self.visible = visible
            self.freeform = freeform
        }

        /// A desktop window the person minimized.
        public var minimized: Bool { running && freeform && !visible }
    }

    public init(id: Int, component: AndroidComponent?, label: String, user: Int, split: Int? = nil,
                window: Window? = nil) {
        self.id = id
        self.component = component
        self.label = label
        self.user = user
        self.split = split
        self.window = window
    }
}

/// Which way a sideways swipe on the gesture bar goes: to the task used
/// before the one in front, or back to the one used after it.
public enum LauncherSwitch: Equatable, Sendable {
    case previous
    case next
}

/// Android's recent tasks, most recent first, and the one in front.
public struct LauncherTaskList: Equatable, Sendable {
    public static let maximumTasks = 64

    public var tasks: [LauncherTask]
    /// The task in front; nil, or an id not in the list, while Home or
    /// nothing from the list is.
    public var foreground: Int?

    public init(tasks: [LauncherTask] = [], foreground: Int? = nil) {
        self.tasks = tasks
        self.foreground = foreground
    }

    public var foregroundTask: LauncherTask? {
        foreground.flatMap { id in tasks.first { $0.id == id } }
    }

    /// The task a sideways swipe brings to the front: from Home the most
    /// recent one; from a task, the one after it in the list (`previous`) or
    /// before it (`next`); nil at either end.
    public func target(of direction: LauncherSwitch) -> LauncherTask? {
        guard let current = foregroundTask.flatMap({ task in tasks.firstIndex { $0.id == task.id } }) else {
            return direction == .previous ? tasks.first : nil
        }
        let index = direction == .previous ? current + 1 : current - 1
        return tasks.indices.contains(index) ? tasks[index] : nil
    }

    /// The list without task `id`, as the cards show it until Android's own
    /// list follows.
    public func removing(_ id: Int) -> LauncherTaskList {
        LauncherTaskList(tasks: tasks.filter { $0.id != id }, foreground: foreground == id ? nil : foreground)
    }

    /// PC mode's taskbar: the open tasks, in the order they were opened
    /// (Android's task ids grow).
    public var openWindows: [LauncherTask] {
        tasks.filter { $0.window?.running == true }.sorted { $0.id < $1.id }
    }

    /// What a click on a task of the taskbar does: the window in front
    /// minimizes, any other comes to the front (restored if it was minimized).
    public func taskbarAction(for task: LauncherTask) -> LauncherTaskAction {
        guard let window = task.window, task.id == foreground, window.freeform, window.visible else { return .front }
        return .minimize
    }

    /// The cards, most recent first: one task each, but the two tasks split
    /// screen shows together share one, at the place of the more recent.
    public var cards: [[LauncherTask]] {
        var byID: [Int: LauncherTask] = [:]
        for task in tasks where byID[task.id] == nil { byID[task.id] = task }
        var placed = Set<Int>()
        var cards: [[LauncherTask]] = []
        for task in tasks where placed.insert(task.id).inserted {
            if let id = task.split, id != task.id, let partner = byID[id], partner.split == task.id,
               placed.insert(id).inserted {
                cards.append([task, partner])
            } else {
                cards.append([task])
            }
        }
        return cards
    }
}

/// The last frame shown while each task was in front, by task id. The most
/// recently recorded `capacity` are kept; a task without one shows its icon.
public struct LauncherThumbnails<Image> {
    public let capacity: Int
    private var images: [Int: Image] = [:]
    /// Ids, least recently recorded first.
    private var order: [Int] = []

    public init(capacity: Int = 12) {
        self.capacity = capacity
    }

    public subscript(id: Int) -> Image? { images[id] }

    public var count: Int { images.count }

    public mutating func record(_ image: Image, for id: Int) {
        images[id] = image
        order.removeAll { $0 == id }
        order.append(id)
        while order.count > capacity { images[order.removeFirst()] = nil }
    }

    /// Forgets the tasks that are no longer listed.
    public mutating func retain(_ ids: Set<Int>) {
        order.removeAll { !ids.contains($0) }
        images = images.filter { ids.contains($0.key) }
    }

    public mutating func removeAll() {
        images.removeAll()
        order.removeAll()
    }
}

/// When the host copies the frame shown for the task in front.
public enum LauncherCapture {
    /// The task whose frame is on screen now, if the frame is one of a task:
    /// a listed task in front, Home not shown, neither the cards nor
    /// SystemUI's shade over it, Andarium active and no gesture moving the
    /// frame.
    public static func task(
        _ list: LauncherTaskList, homeVisible: Bool, overviewShown: Bool, shade: Bool = false, active: Bool,
        gesture: Bool
    ) -> Int? {
        guard !homeVisible, !overviewShown, !shade, active, !gesture else { return nil }
        return list.foregroundTask?.id
    }

    /// How long after a task comes to the front its frame is first copied,
    /// so the copy is of the task's own drawing; and how often after that
    /// while it stays.
    public static let firstDelay: Duration = .seconds(1)
    public static let interval: Duration = .seconds(3)
    /// The width of a copy, in pixels.
    public static let pixelWidth = 360.0
}
