// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Network
import UIKit

/// PC mode's taskbar, in the navigation bar's place (`LauncherBar.Kind.taskbar`):
/// Back, Home and Recents at the left, then the menu of every app, the open
/// windows (a click brings one to the front and restores it if it was
/// minimized, and minimizes the one in front), and at the right the device's
/// network, battery and clock and the buttons of SystemUI's notifications and
/// quick settings, which drop from the top of Android's screen. It is made
/// only in PC mode, and reads the device's state only while it is shown.
final class LauncherTaskbarView: UIView {
    private weak var launcher: NativeLauncher?
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let back = UIButton(type: .system)
    private let home = UIButton(type: .system)
    private let recents = UIButton(type: .system)
    private let apps = UIButton(type: .system)
    private let windows = UIScrollView()
    private var windowButtons: [LauncherTaskbarWindowButton] = []
    private let network = UIImageView()
    private let battery = UIImageView()
    private let clock = UILabel()
    private let notifications = UIButton(type: .system)
    private let settings = UIButton(type: .system)
    private var clockTimer: Timer?
    private var pathMonitor: NWPathMonitor?
    private var batteryObservers: [NSObjectProtocol] = []

    /// The keyboard is up: Back puts it away.
    var keyboard = false {
        didSet {
            guard keyboard != oldValue else { return }
            back.setImage(UIImage(systemName: keyboard ? "chevron.down" : "arrowtriangle.backward"), for: .normal)
        }
    }

    init(launcher: NativeLauncher) {
        self.launcher = launcher
        super.init(frame: .zero)
        addSubview(backdrop)
        let symbols = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        for (button, symbol, title, action) in [
            (back, "arrowtriangle.backward", String(localized: "Back"), #selector(goBack)),
            (home, "circle", String(localized: "Home"), #selector(goHome)),
            (recents, "square", String(localized: "Recent Apps"), #selector(showRecents)),
            (apps, "square.grid.3x3.fill", String(localized: "All Apps"), #selector(showApps)),
            (notifications, "bell", String(localized: "Notifications"), #selector(showNotifications)),
            (settings, "switch.2", String(localized: "Quick Settings"), #selector(showSettings)),
        ] {
            button.setImage(UIImage(systemName: symbol), for: .normal)
            button.setPreferredSymbolConfiguration(symbols, forImageIn: .normal)
            button.tintColor = .label
            button.accessibilityLabel = title
            button.addTarget(self, action: action, for: .primaryActionTriggered)
            addSubview(button)
        }
        windows.showsHorizontalScrollIndicator = false
        addSubview(windows)
        for view in [network, battery] {
            view.tintColor = .label
            view.contentMode = .scaleAspectFit
            view.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            addSubview(view)
        }
        clock.font = .monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        clock.textColor = .label
        addSubview(clock)
        accessibilityContainerType = .semanticGroup
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: The device's state, while shown

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { startReading() } else { stopReading() }
    }

    private func startReading() {
        guard clockTimer == nil else { return }
        updateClock()
        // The clock turns at each minute.
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateClock() }
        }
        let now = Date().timeIntervalSinceReferenceDate
        timer.fireDate = Date(timeIntervalSinceReferenceDate: (now / 60).rounded(.down) * 60 + 60)
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            batteryObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.updateBattery() }
            })
        }
        updateBattery()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let symbol = Self.networkSymbol(path)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.network.image = UIImage(systemName: symbol) } }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    private func stopReading() {
        clockTimer?.invalidate()
        clockTimer = nil
        for observer in batteryObservers { NotificationCenter.default.removeObserver(observer) }
        batteryObservers = []
        UIDevice.current.isBatteryMonitoringEnabled = false
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func updateClock() {
        clock.text = Date().formatted(date: .omitted, time: .shortened)
        setNeedsLayout()
    }

    private func updateBattery() {
        let device = UIDevice.current
        // The Simulator, and a device that cannot tell, show none.
        guard device.batteryLevel >= 0 else {
            battery.image = nil
            battery.accessibilityLabel = nil
            return
        }
        let level = device.batteryLevel
        let charging = device.batteryState == .charging || device.batteryState == .full
        let symbol = charging ? "battery.100.bolt"
            : level > 0.875 ? "battery.100" : level > 0.625 ? "battery.75" : level > 0.375 ? "battery.50"
            : level > 0.125 ? "battery.25" : "battery.0"
        battery.image = UIImage(systemName: symbol)
        battery.isAccessibilityElement = true
        battery.accessibilityLabel = level.formatted(.percent.precision(.fractionLength(0)))
    }

    private nonisolated static func networkSymbol(_ path: NWPath) -> String {
        guard path.status == .satisfied else { return "wifi.slash" }
        if path.usesInterfaceType(.wifi) { return "wifi" }
        if path.usesInterfaceType(.cellular) { return "antenna.radiowaves.left.and.right" }
        return "network"
    }

    // MARK: The open windows

    func tasksChanged() {
        guard let launcher else { return }
        let list = launcher.tasks
        let open = list.openWindows
        var kept: [Int: LauncherTaskbarWindowButton] = [:]
        for button in windowButtons { kept[button.task.id] = button }
        windowButtons = open.map { task in
            let button = kept.removeValue(forKey: task.id) ?? {
                let made = LauncherTaskbarWindowButton(task: task)
                // A plain UIControl sends touch events, not .primaryActionTriggered.
                made.addTarget(self, action: #selector(selectWindow(_:)), for: .touchUpInside)
                windows.addSubview(made)
                return made
            }()
            button.update(task: task, icon: launcher.icon(for: task.component), front: task.id == list.foreground)
            return button
        }
        for (_, button) in kept { button.removeFromSuperview() }
        setNeedsLayout()
    }

    @objc private func selectWindow(_ button: LauncherTaskbarWindowButton) {
        launcher?.taskbarSelect(button.task)
    }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        let side = bounds.height
        var x: CGFloat = 8
        for button in [back, home, recents] {
            button.frame = CGRect(x: x, y: 0, width: side, height: side)
            x += side
        }
        x += 8
        apps.frame = CGRect(x: x, y: 0, width: side, height: side)
        x += side + 8
        var right = bounds.width - 8
        for button in [settings, notifications] {
            right -= side
            button.frame = CGRect(x: right, y: 0, width: side, height: side)
        }
        right -= 8
        let clockWidth = clock.sizeThatFits(bounds.size).width
        right -= clockWidth
        clock.frame = CGRect(x: right, y: 0, width: clockWidth, height: side)
        for view in [battery, network] {
            right -= 34
            view.frame = CGRect(x: right, y: 0, width: 30, height: side)
        }
        right -= 8
        windows.frame = CGRect(x: x, y: 0, width: max(0, right - x), height: side)
        var item: CGFloat = 0
        for button in windowButtons {
            button.frame = CGRect(x: item, y: 0, width: side, height: side)
            item += side + 4
        }
        windows.contentSize = CGSize(width: item, height: side)
    }

    /// Where the app menu opens from, in this view's points.
    var appsButtonFrame: CGRect { apps.frame }

    // MARK: Actions

    @objc private func goBack() { launcher?.back() }
    @objc private func goHome() { launcher?.pressHome() }
    @objc private func showRecents() { launcher?.overview(.toggle) }
    @objc private func showApps() { launcher?.toggleAppMenu() }
    @objc private func showNotifications() { launcher?.panel(.notifications) }
    @objc private func showSettings() { launcher?.panel(.settings) }
}

/// An open window on the taskbar: its app's icon, a mark under it while it
/// is in front, dimmed while it is minimized.
final class LauncherTaskbarWindowButton: UIControl {
    private(set) var task: LauncherTask
    private let icon = UIImageView()
    private let mark = UIView()

    init(task: LauncherTask) {
        self.task = task
        super.init(frame: .zero)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 8
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isUserInteractionEnabled = false
        addSubview(icon)
        mark.backgroundColor = .label
        mark.layer.cornerRadius = 1.5
        mark.isUserInteractionEnabled = false
        addSubview(mark)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(task: LauncherTask, icon image: UIImage?, front: Bool) {
        self.task = task
        icon.image = image ?? UIImage(systemName: "app.dashed")
        icon.alpha = task.window?.minimized == true ? 0.45 : 1
        mark.isHidden = !front
        accessibilityLabel = task.label
        accessibilityTraits = front ? [.button, .selected] : .button
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height) * 0.62
        icon.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2 - 2, width: side, height: side)
        mark.frame = CGRect(x: bounds.midX - 7, y: bounds.maxY - 6, width: 14, height: 3)
    }

    override var isHighlighted: Bool {
        didSet { icon.alpha = isHighlighted ? 0.6 : (task.window?.minimized == true ? 0.45 : 1) }
    }

    override func accessibilityActivate() -> Bool {
        sendActions(for: .touchUpInside)
        return true
    }
}

/// The menu of every app the taskbar's button opens, above it: a tap opens
/// the app in a desktop window. A field at its top finds an app by its name.
final class LauncherAppMenuView: UIView, UITableViewDataSource, UITableViewDelegate, UISearchTextFieldDelegate {
    private weak var launcher: NativeLauncher?
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
    private let search = UISearchTextField()
    private let table = UITableView(frame: .zero, style: .plain)
    private var shown: [LauncherApp] = []

    init(launcher: NativeLauncher) {
        self.launcher = launcher
        super.init(frame: .zero)
        layer.cornerRadius = 18
        layer.cornerCurve = .continuous
        clipsToBounds = true
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(backdrop)
        search.placeholder = String(localized: "Search")
        search.delegate = self
        search.addTarget(self, action: #selector(searchChanged), for: .editingChanged)
        addSubview(search)
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 52
        table.register(UITableViewCell.self, forCellReuseIdentifier: "app")
        addSubview(table)
        accessibilityViewIsModal = true
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func reload() {
        guard let launcher else { return }
        let words = search.text?.trimmingCharacters(in: .whitespaces) ?? ""
        let apps = launcher.allApps.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        shown = words.isEmpty ? apps : apps.filter { $0.label.localizedStandardContains(words) }
        table.reloadData()
    }

    @objc private func searchChanged() {
        reload()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let first = shown.first { launcher?.openFromAppMenu(first) }
        return true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        search.frame = CGRect(x: 12, y: 12, width: bounds.width - 24, height: 36)
        table.frame = CGRect(x: 0, y: 56, width: bounds.width, height: bounds.height - 56)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        shown.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "app", for: indexPath)
        let app = shown[indexPath.row]
        var content = cell.defaultContentConfiguration()
        content.text = app.label
        content.image = launcher?.icon(for: app.component) ?? UIImage(systemName: "app.dashed")
        content.imageProperties.maximumSize = CGSize(width: 34, height: 34)
        content.imageProperties.cornerRadius = 8
        // The menu is a panel, whose table has no margins of its own: the
        // icons line up with the field.
        content.axesPreservingSuperviewLayoutMargins = []
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        cell.contentConfiguration = content
        cell.backgroundColor = .clear
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        launcher?.openFromAppMenu(shown[indexPath.row])
    }
}
