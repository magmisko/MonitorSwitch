import AppKit
import Carbon
import ServiceManagement
import UniformTypeIdentifiers

struct Port: Decodable { let name: String; let code: Int }
struct MonitorProfile: Decodable {
    let id: String
    let name: String
    let ports: [Port]
    let controls: [String]
    let disconnect: Bool?
}
struct Catalog: Decodable { let schemaVersion: Int; let monitors: [MonitorProfile] }
struct MonitorInfo: Decodable { let profile: String; let model: String; let input: Int?; let connection: String? }
struct ControlValue: Decodable {
    let available: Bool
    let value: Int?
    let maximum: Int?
}

struct Bridge {
    static let displayTimeout = 25.0
    static let displayTimeoutHelp = "The display change is taking too long. Try Reconnect Displays, then replug the cable once."
    static let hdmiStatusTimeoutHelp = "The HDMI state could not be read in time."
    static let hdmiTimeoutHelp = "The HDMI change is taking too long. Replug the HDMI cable once."
    static func run(_ arguments: [String], timeout: Double = 5, timeoutHelp: String = "The monitor is not responding. Try its physical input button.") -> (Int32, Data) {
        let task = Process()
        task.executableURL = Bundle.main.url(forResource: "ddc-bridge", withExtension: nil)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe; task.standardError = pipe
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }
        do { try task.run() } catch { return (-1, Data(error.localizedDescription.utf8)) }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            task.terminate()
            return (-1, Data(timeoutHelp.utf8))
        }
        return (task.terminationStatus, pipe.fileHandleForReading.readDataToEndOfFile())
    }
    static func message(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class CommitSlider: NSSlider {
    private(set) var isMouseTracking = false
    var onEndTracking: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        isMouseTracking = true
        super.mouseDown(with: event)
        isMouseTracking = false
        onEndTracking?()
    }
}

final class ControlRow: NSView {
    let kind: String
    private let valueLabel = NSTextField(labelWithString: "—")
    private let slider = CommitSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
    private var maximum = 0
    private var confirmedValue: Int?
    private var writePending = false
    var onChange: ((ControlRow, Int) -> Void)?
    init(kind: String) {
        self.kind = kind
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 66))
        let title = NSTextField(labelWithString: kind == "brightness" ? "Brightness" : "Volume")
        title.frame = NSRect(x: 16, y: 40, width: 130, height: 20)
        valueLabel.frame = NSRect(x: 155, y: 40, width: 88, height: 20)
        valueLabel.alignment = .right
        valueLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        slider.frame = NSRect(x: 14, y: 8, width: 232, height: 28)
        slider.target = self; slider.action = #selector(changed)
        slider.isContinuous = true
        slider.onEndTracking = { [weak self] in self?.commit() }
        slider.isEnabled = false
        slider.setAccessibilityLabel(title.stringValue)
        addSubview(title); addSubview(valueLabel); addSubview(slider)
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }
    func show(_ value: ControlValue?, completingWrite: Bool = false) {
        if completingWrite { writePending = false }
        guard !slider.isMouseTracking, !writePending else { return }
        guard let value, value.available, let current = value.value, let max = value.maximum, max > 0 else {
            maximum = 0; confirmedValue = nil; slider.isEnabled = false; valueLabel.stringValue = "Unavailable"; return
        }
        maximum = max
        confirmedValue = current
        slider.doubleValue = Double(current) * 100 / Double(max)
        slider.isEnabled = true
        valueLabel.stringValue = "\(Int(slider.doubleValue.rounded()))%"
    }
    @objc private func changed() {
        guard maximum > 0 else { return }
        valueLabel.stringValue = "\(Int(slider.doubleValue.rounded()))%"
        if !slider.isMouseTracking { commit() }
    }
    private func commit() {
        guard maximum > 0, slider.isEnabled else { return }
        let target = Int((slider.doubleValue * Double(maximum) / 100).rounded())
        guard target != confirmedValue else { return }
        writePending = true
        slider.isEnabled = false
        onChange?(self, target)
    }
}

final class HDMIDefaults: HDMIStore {
    private let defaults = UserDefaults.standard
    private func read<T: Decodable>(_ key: String) -> T? { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
    var choices: [String: HDMIChoice] {
        get { read("hdmiChoices") ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "hdmiChoices") }
    }
    var waitApps: [HDMIWaitApp] {
        get { read("hdmiWaitApps") ?? [] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "hdmiWaitApps") }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let controlsMenu = NSMenu(title: "Controls")
    private let hdmiMenu = NSMenu(title: "HDMI Mode")
    private let hdmi = HDMIControl(store: HDMIDefaults())
    private var shownHDMI = HDMIView()
    private var hdmiRows: [String: (line: NSMenuItem, options: [NSMenuItem], retry: NSMenuItem)] = [:]
    private var hdmiShape: [[String]] = []
    private let waitMenu = NSMenu(title: "Wait While These Apps Run")
    private let waitItem = NSMenuItem(title: "Wait While These Apps Run", action: nil, keyEquivalent: "")
    private let waitReminder = NSMenuItem(title: "No apps chosen, so a change will not wait or ask.", action: nil, keyEquivalent: "")
    private var hdmiObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private let loginItem = NSMenuItem(title: "Start at Login", action: nil, keyEquivalent: "")
    private let printsMenu = CommandLine.arguments.contains("--print-menu")
    private let currentItem = NSMenuItem(title: "Detecting monitor…", action: nil, keyEquivalent: "")
    private var profiles: [MonitorProfile] = []
    private var profile: MonitorProfile?
    private var currentInput: Int?
    private var isDisconnected = false
    private var connectionBusy = false
    private var shownDisconnected = false
    private var portItems: [NSMenuItem] = []
    private var rows: [String: ControlRow] = [:]
    private var hotkeys: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var shortcutsRegistered = true
    private var readingMonitor = false
    private var readingControls = false
    private let worker = DispatchQueue(label: "sk.mk.InputSwitch.ddc")
    private let defaults = UserDefaults.standard
    private var namesWindow: NSWindow?
    private var editingProfile: MonitorProfile?
    private var nameFields: [Int: NSTextField] = [:]

    private func alias(for port: Port, profileID: String) -> String {
        let models = defaults.dictionary(forKey: "portAliasesByModel") as? [String: [String: String]] ?? [:]
        if let names = models[profileID] { return names[String(port.code)] ?? "" }
        if profileID == "asus-pa329cv" {
            return (defaults.dictionary(forKey: "portAliases") as? [String: String])?[String(port.code)] ?? ""
        }
        return ""
    }
    private func displayName(_ port: Port, in model: MonitorProfile) -> String {
        let label = alias(for: port, profileID: model.id)
        return label.isEmpty ? port.name : "\(port.name) (\(label))"
    }
    private func updateLabels() {
        guard let profile else { return }
        if isDisconnected { currentItem.title = "\(profile.name) · disconnected"; return }
        for (port, entry) in zip(profile.ports, portItems) {
            entry.title = displayName(port, in: profile)
            entry.state = currentInput == port.code ? .on : .off
        }
        let input = currentInput.map { code in profile.ports.first { $0.code == code }.map { displayName($0, in: profile) } ?? "Input \(code)" }
        currentItem.title = input.map { "\(profile.name) · \($0)" } ?? "\(profile.name) · status unavailable"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let url = Bundle.main.url(forResource: "monitors", withExtension: "json"),
           let data = try? Data(contentsOf: url), let catalog = try? JSONDecoder().decode(Catalog.self, from: data), catalog.schemaVersion == 1 {
            profiles = catalog.monitors
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        showIcon(badge: false)
        menu.delegate = self; controlsMenu.delegate = self
        menu.autoenablesItems = false; controlsMenu.autoenablesItems = false
        loginItem.target = self; loginItem.action = #selector(toggleLogin)
        connectHDMI()
        shownHDMI = hdmi.view
        rebuildMenu()
        statusItem.menu = menu
        refreshMonitor()
        if printsMenu { hdmi.readOnly = true; hdmi.refresh(); printMenuAndExit() } else { hdmi.start() }
    }
    private func showIcon(badge: Bool) {
        let label = badge ? "MonitorSwitch, check HDMI Mode" : "MonitorSwitch"
        statusItem.button?.image = NSImage(systemSymbolName: badge ? "display.trianglebadge.exclamationmark" : "display", accessibilityDescription: label)
        statusItem.button?.toolTip = label
    }

    // MARK: HDMI mode (logic in HDMIControl.swift)

    private func connectHDMI() {
        hdmi.run = { [weak self] arguments, done in
            self?.worker.async {
                let reads = arguments.last == "status"
                let result = Bridge.run(arguments, timeout: reads ? 5 : Bridge.displayTimeout, timeoutHelp: reads ? Bridge.hdmiStatusTimeoutHelp : Bridge.hdmiTimeoutHelp)
                DispatchQueue.main.async { done(result.0, Bridge.message(result.1)) }
            }
        }
        // Any external display, or a limit set since the Mac started: its input may be connected and dark.
        hdmi.mayHaveDevice = {
            var ids = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
            if CGGetOnlineDisplayList(32, &ids, &count) == .success, ids.prefix(Int(count)).contains(where: { CGDisplayIsBuiltin($0) == 0 }) { return true }
            return FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MonitorSwitch/hdmi.json").path)
        }
        hdmi.isRunning = { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).allSatisfy(\.isTerminated) }
        hdmi.confirm = { device, apps in
            let alert = NSAlert(); alert.alertStyle = .warning
            alert.messageText = "\(ListFormatter.localizedString(byJoining: apps)) \(apps.count == 1 ? "is" : "are") running"
            alert.informativeText = "Changing the HDMI mode reconfigures the Mac’s displays and interrupts the picture on \(device) for about 3 seconds."
            alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Change Anyway")
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertSecondButtonReturn
        }
        hdmi.showError = { [weak self] title, text in self?.showError(title, data: Data(text.utf8)) }
        hdmi.tellReplug = { device, limit in
            let alert = NSAlert(); alert.messageText = "\(device) stays at \(limit.name) for now"
            alert.informativeText = "Replug the HDMI cable or restart the Mac to use the new setting."
            NSApp.activate(ignoringOtherApps: true); alert.runModal()
        }
        hdmi.observe = { [weak self] on in self?.observeDisplays(on) }
        hdmi.changed = { [weak self] in self?.showHDMI() }
    }
    // Only while a mode is chosen: a display change or a wake may have ended the limit. No timer, no polling.
    private func observeDisplays(_ on: Bool) {
        guard on == hdmiObservers.isEmpty else { return }
        for (center, token) in hdmiObservers { center.removeObserver(token) }
        hdmiObservers = []
        guard on else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
                               (workspace, NSWorkspace.didWakeNotification), (workspace, NSWorkspace.screensDidWakeNotification)] {
            hdmiObservers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.hdmi.displaysChanged() }))
        }
        hdmiObservers.append((workspace, workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.hdmi.appQuit(app?.bundleIdentifier)
        }))
    }
    private func showHDMI() {
        let view = hdmi.view, old = shownHDMI
        guard view != old else { return }
        shownHDMI = view
        if view.badge != old.badge { showIcon(badge: view.badge) }
        if view.visible != old.visible { rebuildMenu() } else { fillHDMIMenu() }
    }
    // One section per HDMI device. Rebuilt only when a device or its choices come or go; otherwise the rows are updated in place, so
    // nothing moves under the pointer while the menu is open.
    private func buildHDMIMenu(_ view: HDMIView) {
        hdmiMenu.removeAllItems(); hdmiRows = [:]
        hdmiMenu.autoenablesItems = false; waitMenu.autoenablesItems = false
        func note(_ text: String) -> NSMenuItem { let entry = NSMenuItem(title: text, action: nil, keyEquivalent: ""); entry.isEnabled = false; return entry }
        if let error = view.error { hdmiMenu.addItem(note(error)); hdmiMenu.addItem(.separator()) }
        for row in view.rows {
            let line = note(row.line), retry = item("Try Again", #selector(retryHDMI)); retry.representedObject = row.id
            let options = ([nil] + row.options).map { (level: HDMILevel?) in
                let entry = item(level?.name ?? "Automatic", #selector(chooseHDMI)); entry.representedObject = [row.id, level?.rawValue ?? ""]; return entry
            }
            hdmiRows[row.id] = (line, options, retry)
            for entry in [.sectionHeader(title: row.name), line] + options + [retry, .separator()] { hdmiMenu.addItem(entry) }
        }
        waitItem.submenu = waitMenu; waitReminder.isEnabled = false
        for entry in [waitItem, waitReminder, .separator(), note("Resolution and refresh rate are in System Settings."), note("MonitorSwitch cannot see whether the device receives a picture.")] { hdmiMenu.addItem(entry) }
    }
    private func fillHDMIMenu() {
        let view = shownHDMI, shape = view.rows.map { [$0.id, $0.name] + $0.options.map(\.rawValue) } + [[view.error ?? ""]]
        if shape != hdmiShape { hdmiShape = shape; buildHDMIMenu(view) }
        for row in view.rows {
            guard let items = hdmiRows[row.id] else { continue }
            items.line.title = row.line; items.retry.isEnabled = row.canRetry
            for (entry, level) in zip(items.options, [nil] + row.options) { entry.state = row.choice == level ? .on : .off }
        }
        waitReminder.isHidden = !view.waitApps.isEmpty
        let listed = waitMenu.items.compactMap { $0.representedObject as? String }
        guard waitMenu.items.isEmpty || listed != view.waitApps.map(\.bundleID) else { return }
        waitMenu.removeAllItems()
        for app in view.waitApps {
            let entry = item(app.name, #selector(removeWaitApp)); entry.state = .on
            entry.representedObject = app.bundleID; entry.toolTip = "Choose to remove \(app.name) from the list"; waitMenu.addItem(entry)
        }
        if !view.waitApps.isEmpty { waitMenu.addItem(.separator()) }
        waitMenu.addItem(item("Add Apps…", #selector(addWaitApps)))
    }
    @objc private func removeWaitApp(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { hdmi.removeWaitApp(id) } }
    @objc private func addWaitApps() {
        let panel = NSOpenPanel()
        panel.message = "MonitorSwitch does not change an HDMI mode on its own while these apps run, and asks before a change you make."
        panel.prompt = "Add"; panel.allowedContentTypes = [.application]; panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        var apps: [HDMIWaitApp] = [], refused: [String] = []
        for url in panel.urls {
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            if let id = Bundle(url: url)?.bundleIdentifier, id != Bundle.main.bundleIdentifier { apps.append(HDMIWaitApp(bundleID: id, name: name)) } else { refused.append(name) }
        }
        hdmi.addWaitApps(apps)
        if !refused.isEmpty { showError("Could not add \(ListFormatter.localizedString(byJoining: refused))", data: Data("MonitorSwitch cannot recognise when it is running.".utf8)) }
    }
    @objc private func chooseHDMI(_ sender: NSMenuItem) { if let choice = sender.representedObject as? [String] { hdmi.choose(choice[0], HDMILevel(rawValue: choice[1])) } }
    @objc private func retryHDMI(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { hdmi.retry(id) } }
    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch { if service.status != .requiresApproval { showError("Could not change Start at Login", data: Data(error.localizedDescription.utf8)) } }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    // `--print-menu`: the real menu as text, for checks without the screen. Reads state only.
    private func printMenuAndExit() {
        worker.async { DispatchQueue.main.async {
            func dump(_ menu: NSMenu, _ indent: String) {
                for entry in menu.items where !entry.isHidden {
                    if entry.isSeparatorItem { print("\(indent)-----"); continue }
                    print("\(indent)\(entry.state == .on ? "✓ " : "")\(entry.view != nil ? "(control)" : entry.title)\(entry.isEnabled ? "" : "  [disabled]")")
                    if let submenu = entry.submenu { dump(submenu, indent + "    ") }
                }
            }
            print("icon: \(self.statusItem.button?.toolTip ?? "")"); dump(self.menu, ""); exit(0)
        } }
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        if !key.isEmpty { entry.keyEquivalentModifierMask = [.control, .option, .command] }
        return entry
    }
    private func rebuildMenu() {
        menu.removeAllItems(); controlsMenu.removeAllItems(); portItems.removeAll(); rows.removeAll()
        currentItem.isEnabled = false; menu.addItem(currentItem); menu.addItem(.separator())
        shownDisconnected = isDisconnected
        if profile != nil, isDisconnected {
            menu.addItem(item("Reconnect Display", #selector(reconnectDisplay)))
            menu.addItem(.separator())
        } else if profile == nil {
            menu.addItem(item("Reconnect Displays", #selector(reconnectAllDisplays)))
            menu.addItem(.separator())
        } else if let profile {
            for (index, port) in profile.ports.enumerated() {
                let entry = item(displayName(port, in: profile), #selector(selectPort), key: String(index + 1))
                entry.tag = port.code; portItems.append(entry); menu.addItem(entry)
            }
            menu.addItem(.separator())
            for kind in profile.controls where kind == "brightness" || kind == "volume" {
                let row = ControlRow(kind: kind)
                row.onChange = { [weak self] row, value in self?.setControl(row, value: value) }
                let entry = NSMenuItem(); entry.view = row; controlsMenu.addItem(entry); rows[kind] = row
            }
            if !rows.isEmpty {
                let controls = NSMenuItem(title: "Controls", action: nil, keyEquivalent: "")
                controls.submenu = controlsMenu; menu.addItem(controls); menu.addItem(.separator())
            }
            if profile.disconnect == true {
                menu.addItem(item("Disconnect Display", #selector(disconnectDisplay)))
                menu.addItem(.separator())
            }
        }
        if shownHDMI.visible {
            fillHDMIMenu()
            let entry = NSMenuItem(title: "HDMI Mode", action: nil, keyEquivalent: "")
            hdmiMenu.supermenu?.items.first { $0.submenu === hdmiMenu }?.submenu = nil
            entry.submenu = hdmiMenu; menu.addItem(entry); menu.addItem(.separator())
        }
        let names = item("Port Names…", #selector(editNames))
        names.keyEquivalent = ","; names.keyEquivalentModifierMask = [.command]; names.isEnabled = profile != nil && !isDisconnected
        menu.addItem(names)
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(loginItem)
        menu.addItem(item("About MonitorSwitch…", #selector(about)))
        menu.addItem(item("Quit MonitorSwitch", #selector(quit)))
        updateLabels(); registerShortcuts()
    }

    func menuWillOpen(_ opening: NSMenu) {
        if opening === controlsMenu { refreshControls() } else if opening === menu {
            loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
            refreshMonitor(); hdmi.refresh()
        }
    }
    private func refreshMonitor() {
        guard !readingMonitor else { return }
        readingMonitor = true
        worker.async {
            let result = Bridge.run(["info"])
            let info = result.0 == 0 ? try? JSONDecoder().decode(MonitorInfo.self, from: result.1) : nil
            DispatchQueue.main.async {
                self.readingMonitor = false
                let previous = self.profile?.id
                self.profile = info.flatMap { data in self.profiles.first { $0.id == data.profile } }
                self.currentInput = info?.input
                self.isDisconnected = info?.connection == "disconnected"
                if self.profile == nil { self.currentItem.title = "No supported monitor available" }
                if previous != self.profile?.id || self.shownDisconnected != self.isDisconnected || (self.portItems.isEmpty && self.profile != nil && !self.isDisconnected) { self.rebuildMenu() }
                else { self.updateLabels() }
                if CommandLine.arguments.contains("--settings"), self.namesWindow == nil, self.profile != nil { self.editNames() }
            }
        }
    }
    private func refreshControls() {
        guard let profile, !isDisconnected, !readingControls else { return }
        readingControls = true
        let id = profile.id
        worker.async {
            let result = Bridge.run(["controls", id])
            let values = result.0 == 0 ? try? JSONDecoder().decode([String: ControlValue].self, from: result.1) : nil
            DispatchQueue.main.async {
                self.readingControls = false
                guard self.profile?.id == id else { return }
                for (kind, row) in self.rows { row.show(values?[kind]) }
            }
        }
    }
    private func setControl(_ row: ControlRow, value: Int) {
        guard let profile else { return }
        let id = profile.id, kind = row.kind
        worker.async {
            let result = Bridge.run(["set", id, kind, String(value)])
            let readback = result.0 == 0 ? try? JSONDecoder().decode(ControlValue.self, from: result.1) : nil
            DispatchQueue.main.async {
                guard self.profile?.id == id else { return }
                self.rows[kind]?.show(readback, completingWrite: true)
                if result.0 != 0 { self.showError("Could not change \(kind)", data: result.1) }
            }
        }
    }
    private func changeConnection(_ arguments: [String], failure: String) {
        guard !connectionBusy else { return }
        connectionBusy = true
        currentItem.title = "Working…"
        worker.async {
            let result = Bridge.run(arguments, timeout: Bridge.displayTimeout, timeoutHelp: Bridge.displayTimeoutHelp)
            DispatchQueue.main.async {
                self.connectionBusy = false
                if result.0 != 0 { self.showError(failure, data: result.1) }
                self.refreshMonitor()
            }
        }
    }
    @objc private func disconnectDisplay() {
        guard let profile, profile.disconnect == true else { return }
        changeConnection(["disconnect", profile.id], failure: "Could not disconnect the display")
    }
    @objc private func reconnectDisplay() {
        guard let profile else { return }
        changeConnection(["reconnect", profile.id], failure: "Could not reconnect the display")
    }
    @objc private func reconnectAllDisplays() {
        changeConnection(["reconnect-all"], failure: "Could not reconnect displays")
    }
    private func showError(_ title: String, data: Data) {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = Bridge.message(data)
        NSApp.activate(ignoringOtherApps: true); alert.runModal()
    }
    @objc private func selectPort(_ sender: NSMenuItem) { select(sender.tag) }
    private func select(_ code: Int) {
        guard !isDisconnected, let profile, profile.ports.contains(where: { $0.code == code }) else { return }
        let id = profile.id
        currentItem.title = "Switching…"
        worker.async {
            let result = Bridge.run(["set", id, "input", String(code)])
            DispatchQueue.main.async {
                guard self.profile?.id == id else { return }
                if result.0 != 0 { self.showError("Could not change the monitor input", data: result.1) }
                else { self.currentItem.title = "Command sent" }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.refreshMonitor() }
            }
        }
    }
    func selectShortcut(_ index: Int) {
        guard !isDisconnected, let ports = profile?.ports, ports.indices.contains(index) else { return }
        select(ports[index].code)
    }

    @objc private func editNames() {
        if let namesWindow, namesWindow.isVisible { NSApp.activate(ignoringOtherApps: true); namesWindow.makeKeyAndOrderFront(nil); return }
        guard let profile else { return }
        editingProfile = profile
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 155 + profile.ports.count * 34), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Port Names"; window.isReleasedWhenClosed = false; window.isRestorable = false
        let intro = NSTextField(wrappingLabelWithString: "\(profile.name)\nAdd a label in parentheses, such as HDMI 2 (Switch). Leave a field empty to show only the port name.")
        nameFields.removeAll()
        let grid = NSGridView(views: profile.ports.map { port -> [NSView] in
            let field = NSTextField(string: alias(for: port, profileID: profile.id))
            field.placeholderString = "Optional label"; field.setAccessibilityLabel("Label for \(port.name)")
            nameFields[port.code] = field
            return [NSTextField(labelWithString: port.name), field]
        })
        grid.rowSpacing = 10; grid.columnSpacing = 16; grid.column(at: 0).width = 86
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelNames)); cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "Save", target: self, action: #selector(saveNames)); save.keyEquivalent = "\r"
        let buttons = NSStackView(views: [cancel, save]); buttons.spacing = 8
        let stack = NSStackView(views: [intro, grid, buttons]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { return }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            intro.widthAnchor.constraint(equalTo: stack.widthAnchor), grid.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.trailingAnchor.constraint(equalTo: stack.trailingAnchor)
        ])
        let fields = profile.ports.compactMap { nameFields[$0.code] }
        for (field, next) in zip(fields, fields.dropFirst()) { field.nextKeyView = next }
        fields.last?.nextKeyView = save; window.initialFirstResponder = fields.first
        namesWindow = window; window.center(); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }
    @objc private func cancelNames() { namesWindow?.close() }
    @objc private func saveNames() {
        guard let model = editingProfile else { return }
        var names: [String: String] = [:]
        for port in model.ports {
            let clean = (nameFields[port.code]?.stringValue ?? "").components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            names[String(port.code)] = String(clean.prefix(60))
        }
        var models = defaults.dictionary(forKey: "portAliasesByModel") as? [String: [String: String]] ?? [:]
        models[model.id] = names; defaults.set(models, forKey: "portAliasesByModel")
        updateLabels(); namesWindow?.close()
    }
    @objc private func about() {
        let alert = NSAlert(); alert.messageText = "MonitorSwitch"
        let model = profile?.name ?? "No supported monitor connected"
        let shortcuts = profile.map { model in model.ports.enumerated().map { "⌃⌥⌘\($0.offset + 1) — \(displayName($0.element, in: model))" }.joined(separator: "\n") } ?? ""
        let collision = shortcutsRegistered ? "" : "\n\nA shortcut is in use by another app. You can still use the menu."
        alert.informativeText = "\(model)\n\n\(shortcuts)\n\nBrightness and volume are under Controls. If switching back fails, use the monitor’s input button.\(collision)\n\nDDC transport includes m1ddc, © 2021 waydabber, MIT License."
        alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Monitor Support…")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn, let url = URL(string: "https://github.com/magmisko/MonitorSwitch/issues/new/choose") { NSWorkspace.shared.open(url) }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func registerShortcuts() {
        for key in hotkeys { UnregisterEventHotKey(key) }; hotkeys.removeAll(); shortcutsRegistered = true
        if printsMenu { return }
        if eventHandler == nil {
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == 0x4d4b4953 else { return OSStatus(eventNotHandledErr) }
                Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue().selectShortcut(Int(id.id) - 1)
                return noErr
            }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
            if result != noErr { shortcutsRegistered = false; return }
        }
        let keys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for index in 0..<(isDisconnected ? 0 : (profile?.ports.count ?? 0)) where index < keys.count {
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(UInt32(keys[index]), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: 0x4d4b4953, id: UInt32(index + 1)), GetApplicationEventTarget(), 0, &ref)
            if result == noErr, let ref { hotkeys.append(ref) } else { shortcutsRegistered = false }
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        observeDisplays(false)
        for key in hotkeys { UnregisterEventHotKey(key) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
}

if CommandLine.arguments.contains("--diagnose") {
    let result = Bridge.run(["info"]); print(Bridge.message(result.1)); exit(result.0)
}
let app = NSApplication.shared
let delegate = AppDelegate(); app.delegate = delegate; app.run()
