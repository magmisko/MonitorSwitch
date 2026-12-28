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
    let manufacturer: String, productID: Int
    var hdmiID: String { String(format: "%@-%04X", manufacturer, productID) }  // as `hdmi status` names a device
}
struct Catalog: Decodable { let schemaVersion: Int; let monitors: [MonitorProfile] }
struct MonitorInfo: Decodable { let profile: String; var input: Int?; let connection: String; let ambiguous: Bool }
struct MonitorList: Decodable { let monitors: [MonitorInfo] }
struct ControlValue: Decodable {
    let available: Bool
    let value: Int?
    let maximum: Int?
}

struct Bridge {
    static let displayTimeout = 25.0
    static let hdmiTimeout = 35.0  // longer than the helper's own deadline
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

// The name of a monitor above its own rows. A view, because the system draws a menu title without an action in gray.
final class TitleRow: NSView {
    private let label = NSTextField(labelWithString: "")
    init(_ title: String) {
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        autoresizingMask = .width
        label.font = .boldSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize)
        label.lineBreakMode = .byTruncatingTail
        addSubview(label); show(title)
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }
    func show(_ title: String) {
        label.stringValue = title; label.sizeToFit()
        label.frame.origin = NSPoint(x: 14, y: 4)
        frame.size.width = max(frame.width, label.frame.width + 28)
    }
}

// One monitor or HDMI device in the menu: its name, its inputs, its Controls. `profile` is nil for a device without DDC control, such
// as a capture input; `hdmi` is nil for a monitor that is not connected over HDMI.
final class Section {
    let profile: MonitorProfile?, hdmiID: String?
    let title: TitleRow, titleItem = NSMenuItem()
    let fixItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let controls = NSMenu(title: "Controls")
    var ports: [NSMenuItem] = [], sliders: [String: ControlRow] = [:], versions: [NSMenuItem] = []
    var reading = false
    init(profile: MonitorProfile?, hdmiID: String?, name: String) {
        self.profile = profile; self.hdmiID = hdmiID; title = TitleRow(name)
        titleItem.title = name; titleItem.view = title; titleItem.isEnabled = false  // a name, not a choice: the arrow keys pass it
        controls.autoenablesItems = false
    }
    func show(_ name: String) { if titleItem.title != name { titleItem.title = name; title.show(name) } }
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
    private let settingsMenu = NSMenu(title: "Settings")
    private let hdmi = HDMIControl(store: HDMIDefaults())
    private var shownHDMI = HDMIView()
    private let waitMenu = NSMenu(title: "Keep HDMI Unchanged While Running")
    private var hdmiObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private let loginItem = NSMenuItem(title: "Start at Login", action: nil, keyEquivalent: "")
    private let printsMenu = CommandLine.arguments.contains("--print-menu")
    private var profiles: [MonitorProfile] = []
    private var monitors: [MonitorInfo] = []         // connected monitors with a profile, in the order of the catalog
    private var menuIsOpen = false, readAgain = false
    private var statusText = "Detecting monitors…"   // shown instead of monitors while there is none
    private var activity: [String: String] = [:]     // profile id -> "Switching…" and the like
    private var connectionBusy = false
    private var sections: [Section] = []
    private var shape: [[String]] = []
    private var hotkeys: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var shortcutsRegistered = true
    private var readingMonitor = false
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
    private func input(of profile: MonitorProfile) -> Int? { monitors.first { $0.profile == profile.id }?.input }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let url = Bundle.main.url(forResource: "monitors", withExtension: "json"),
           let data = try? Data(contentsOf: url), let catalog = try? JSONDecoder().decode(Catalog.self, from: data), catalog.schemaVersion == 1 {
            profiles = catalog.monitors
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        showIcon(badge: false)
        menu.delegate = self; menu.autoenablesItems = false
        settingsMenu.autoenablesItems = false; waitMenu.autoenablesItems = false
        loginItem.target = self; loginItem.action = #selector(toggleLogin)
        connectHDMI()
        shownHDMI = hdmi.view
        showMenu()
        statusItem.menu = menu
        refreshMonitors()
        if printsMenu { hdmi.readOnly = true; hdmi.refresh(); printMenuAndExit() } else { hdmi.start() }
    }
    private func showIcon(badge: Bool) {
        let label = badge ? "MonitorSwitch, check HDMI" : "MonitorSwitch"
        statusItem.button?.image = NSImage(systemSymbolName: badge ? "display.trianglebadge.exclamationmark" : "display", accessibilityDescription: label)
        statusItem.button?.toolTip = label
    }

    // MARK: HDMI (logic in HDMIControl.swift)

    private func connectHDMI() {
        hdmi.run = { [weak self] arguments, done in
            self?.worker.async {
                let reads = arguments.last == "status"
                let result = Bridge.run(arguments, timeout: reads ? 5 : Bridge.hdmiTimeout, timeoutHelp: reads ? Bridge.hdmiStatusTimeoutHelp : Bridge.hdmiTimeoutHelp)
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
            alert.informativeText = "Changing the HDMI version reconfigures the Mac’s displays and interrupts the picture on \(device) for about 3 seconds."
            alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Change Anyway")
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertSecondButtonReturn
        }
        hdmi.showError = { [weak self] title, text in self?.showError(title, data: Data(text.utf8)) }
        hdmi.observe = { [weak self] on in self?.observeDisplays(on) }
        hdmi.changed = { [weak self] in self?.showHDMI() }
    }
    // Only while a version is chosen: a display change or a wake may have ended the limit. No timer, no polling.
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
        showMenu()
    }
    private func fillWaitMenu() {
        waitMenu.removeAllItems()
        for app in shownHDMI.waitApps {
            let entry = item(app.name, #selector(removeWaitApp)); entry.state = .on
            entry.representedObject = app.bundleID; entry.toolTip = "Choose to remove \(app.name) from the list"; waitMenu.addItem(entry)
        }
        if !shownHDMI.waitApps.isEmpty { waitMenu.addItem(.separator()) }
        waitMenu.addItem(item("Add Apps…", #selector(addWaitApps)))
    }
    @objc private func removeWaitApp(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { hdmi.removeWaitApp(id) } }
    @objc private func addWaitApps() {
        let panel = NSOpenPanel()
        panel.message = "MonitorSwitch does not change HDMI on its own while these apps run, and asks before a change you make."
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
    @objc private func chooseHDMI(_ sender: NSMenuItem) {
        if let choice = sender.representedObject as? [String], let level = HDMILevel(rawValue: choice[1]) { hdmi.choose(choice[0], level) }
    }
    @objc private func explainHDMI(_ sender: NSMenuItem) {
        guard let row = shownHDMI.rows.first(where: { $0.id == sender.representedObject as? String }), let problem = row.problem else { return }
        let alert = NSAlert(); alert.messageText = row.name; alert.informativeText = problem
        if row.canRetry { alert.addButton(withTitle: "Try Again"); alert.addButton(withTitle: "Cancel") }
        NSApp.activate(ignoringOtherApps: true)
        let answer = alert.runModal()
        if row.canRetry { if answer == .alertFirstButtonReturn { hdmi.retry(row.id) } } else { hdmi.acceptResolution(row.id) }
    }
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
                    print("\(indent)\(entry.state == .on ? "✓ " : "")\(entry.view is ControlRow ? "(control)" : entry.view is TitleRow ? "# " + entry.title : entry.title)\(entry.isEnabled ? "" : "  [disabled]")")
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

    // MARK: The menu

    // Every monitor with its name, its inputs and its Controls, one below the other; then the devices that are only on HDMI. Built anew
    // only when a monitor or its choices come or go, otherwise updated in place, so nothing moves under the pointer.
    private func showMenu() {
        let hdmiOnly = shownHDMI.rows.filter { row in !monitors.contains { info in profiles.first { $0.id == info.profile }?.hdmiID == row.id } }
        func versions(_ id: String?) -> [String] { shownHDMI.rows.first { $0.id == id }.map { [$0.id] + $0.options.map(\.rawValue) } ?? [] }
        let wanted = monitors.map { info in [info.profile, info.connection, String(info.ambiguous)] + versions(profiles.first { $0.id == info.profile }?.hdmiID) }
            + hdmiOnly.map { ["", $0.name] + versions($0.id) } + [[monitors.isEmpty ? statusText : "", String(offersWaitApps)]]
        // Under an open menu nothing moves: a click must not land on another monitor. The new list is there at the next opening.
        if menu.items.isEmpty || (wanted != shape && (!menuIsOpen || sections.isEmpty)) { shape = wanted; buildMenu(hdmiOnly) }
        updateMenu()
    }
    private var offersWaitApps: Bool { !shownHDMI.rows.isEmpty || !shownHDMI.waitApps.isEmpty }
    private func buildMenu(_ hdmiOnly: [HDMIRow]) {
        for entry in settingsMenu.items + menu.items { entry.submenu = nil }
        menu.removeAllItems(); settingsMenu.removeAllItems(); sections = []
        if monitors.isEmpty {
            let none = NSMenuItem(title: statusText, action: nil, keyEquivalent: ""); none.view = TitleRow(statusText); none.isEnabled = false; menu.addItem(none)
            menu.addItem(item("Reconnect Displays", #selector(reconnectAllDisplays))); menu.addItem(.separator())
        }
        var shortcut = 0
        for info in monitors {
            guard let profile = profiles.first(where: { $0.id == info.profile }) else { continue }
            let hdmiRow = shownHDMI.rows.first { $0.id == profile.hdmiID }
            let section = Section(profile: profile, hdmiID: hdmiRow?.id, name: profile.name)
            sections.append(section); menu.addItem(section.titleItem)
            if info.connection == "disconnected" { menu.addItem(tagged("Reconnect Display", #selector(reconnectDisplay), profile.id)); menu.addItem(.separator()); continue }
            for port in info.ambiguous ? [] : profile.ports {
                shortcut += 1
                let entry = item(displayName(port, in: profile), #selector(selectPort), key: shortcut <= 9 ? String(shortcut) : "")
                entry.tag = port.code; entry.representedObject = profile.id; section.ports.append(entry); menu.addItem(entry)
            }
            for kind in profile.controls where !info.ambiguous && (kind == "brightness" || kind == "volume") {
                let row = ControlRow(kind: kind)
                row.onChange = { [weak self] row, value in self?.setControl(row, profile: profile.id, value: value) }
                let entry = NSMenuItem(); entry.view = row; section.controls.addItem(entry); section.sliders[kind] = row
            }
            if let hdmiRow { addVersions(hdmiRow, to: section) }
            if !section.controls.items.isEmpty { section.controls.addItem(.separator()) }
            if profile.disconnect == true { section.controls.addItem(tagged("Disconnect Display", #selector(disconnectDisplay), profile.id)) }
            section.controls.addItem(tagged("Port Names…", #selector(editNames), profile.id))
            finish(section)
        }
        for row in hdmiOnly {
            let section = Section(profile: nil, hdmiID: row.id, name: row.name)
            sections.append(section); menu.addItem(section.titleItem)
            addVersions(row, to: section); finish(section)
        }
        settingsMenu.addItem(loginItem)
        if offersWaitApps {
            let wait = NSMenuItem(title: waitMenu.title, action: nil, keyEquivalent: ""); wait.submenu = waitMenu; settingsMenu.addItem(wait)
        }
        settingsMenu.addItem(item("About MonitorSwitch…", #selector(about)))
        let settings = NSMenuItem(title: "Settings", action: nil, keyEquivalent: ""); settings.submenu = settingsMenu; menu.addItem(settings)
        menu.addItem(item("Quit MonitorSwitch", #selector(quit)))
        registerShortcuts()
    }
    private func tagged(_ title: String, _ action: Selector, _ id: String) -> NSMenuItem { let entry = item(title, action); entry.representedObject = id; return entry }
    private func addVersions(_ row: HDMIRow, to section: Section) {
        if !section.controls.items.isEmpty { section.controls.addItem(.separator()) }
        for level in row.options {
            let entry = item(level.name, #selector(chooseHDMI)); entry.representedObject = [row.id, level.rawValue]
            section.versions.append(entry); section.controls.addItem(entry)
        }
    }
    // Controls, and above it one row that is there only when something about HDMI needs the user.
    private func finish(_ section: Section) {
        section.fixItem.target = self; section.fixItem.action = #selector(explainHDMI); section.fixItem.representedObject = section.hdmiID
        section.fixItem.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Warning")
        section.fixItem.isHidden = true; menu.addItem(section.fixItem)
        if !section.controls.items.isEmpty {
            section.controls.delegate = self
            let controls = NSMenuItem(title: "Controls", action: nil, keyEquivalent: ""); controls.submenu = section.controls; menu.addItem(controls)
        }
        menu.addItem(.separator())
    }
    private func monitorState(_ info: MonitorInfo?, _ profile: MonitorProfile) -> String? {
        guard let info else { return "not connected" }
        if info.connection == "disconnected" { return "disconnected" }
        if info.ambiguous { return "two of this model, leave one connected" }
        guard let input = info.input else { return "input unknown" }
        return profile.ports.contains { $0.code == input } ? nil : "input \(input)"
    }
    private func updateMenu() {
        for section in sections {
            let row = shownHDMI.rows.first { $0.id == section.hdmiID }
            if let profile = section.profile {
                let info = monitors.first { $0.profile == profile.id }
                let state = activity[profile.id] ?? (row?.working == true ? "switching…" : monitorState(info, profile))
                section.show(profile.name + (state.map { " · \($0)" } ?? ""))
                for (port, entry) in zip(profile.ports, section.ports) { entry.title = displayName(port, in: profile); entry.state = info?.input == port.code ? .on : .off }
            }
            if let row {
                if section.profile == nil { section.show(row.name + (row.working ? " · switching…" : "")) }
                for (level, entry) in zip(row.options, section.versions) { entry.state = row.selected == level ? .on : .off }
                section.fixItem.title = "HDMI Needs Attention…"
            }
            section.fixItem.isHidden = row?.problem == nil
        }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        fillWaitMenu()
    }

    func menuWillOpen(_ opening: NSMenu) {
        if opening === menu { menuIsOpen = true; loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off; refreshMonitors(); hdmi.refresh() }
        else if let section = sections.first(where: { $0.controls === opening }) { refreshControls(section) }
    }
    func menuDidClose(_ closing: NSMenu) {
        guard closing === menu else { return }
        menuIsOpen = false
        DispatchQueue.main.async { if !self.menuIsOpen { self.showMenu() } }  // after the action of the clicked row
    }
    // A monitor came or went: the list and the shortcuts must be right before the next click.
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard !printsMenu else { return }
        refreshMonitors(); hdmi.look()
    }
    private func refreshMonitors() {
        guard !readingMonitor else { readAgain = true; return }
        readingMonitor = true
        worker.async {
            let result = Bridge.run(["info"], timeout: 12)  // several monitors are read one after the other
            let list = result.0 == 0 ? try? JSONDecoder().decode(MonitorList.self, from: result.1) : nil
            DispatchQueue.main.async {
                self.readingMonitor = false
                if let list { self.monitors = self.profiles.compactMap { profile in list.monitors.first { $0.profile == profile.id } } }
                else if result.0 == 3 { self.monitors = [] }
                else { for i in self.monitors.indices { self.monitors[i].input = nil } }  // not read: "input unknown", the list stays
                self.statusText = list != nil || result.0 == 3 ? "No supported monitor available" : "The monitors could not be read"
                if self.readAgain { self.readAgain = false; self.refreshMonitors() }
                self.showMenu()
                if CommandLine.arguments.contains("--settings"), self.namesWindow == nil, let first = self.monitors.first { self.openNames(first.profile) }
            }
        }
    }
    private func refreshControls(_ section: Section) {
        guard let id = section.profile?.id, !section.sliders.isEmpty, !section.reading else { return }
        section.reading = true
        worker.async {
            let result = Bridge.run(["controls", id])
            let values = result.0 == 0 ? try? JSONDecoder().decode([String: ControlValue].self, from: result.1) : nil
            DispatchQueue.main.async {
                section.reading = false
                for (kind, row) in section.sliders { row.show(values?[kind]) }
            }
        }
    }
    private func setControl(_ row: ControlRow, profile id: String, value: Int) {
        let kind = row.kind
        worker.async {
            let result = Bridge.run(["set", id, kind, String(value)])
            let readback = result.0 == 0 ? try? JSONDecoder().decode(ControlValue.self, from: result.1) : nil
            DispatchQueue.main.async {
                row.show(readback, completingWrite: true)
                if result.0 != 0 { self.showError("Could not change \(kind)", data: result.1) }
            }
        }
    }
    private func changeConnection(_ arguments: [String], of id: String? = nil, failure: String) {
        guard !connectionBusy else { return }
        connectionBusy = true
        if let id { activity[id] = "working…" } else { statusText = "Working…" }
        showMenu()
        worker.async {
            let result = Bridge.run(arguments, timeout: Bridge.displayTimeout, timeoutHelp: Bridge.displayTimeoutHelp)
            DispatchQueue.main.async {
                self.connectionBusy = false
                if let id { self.activity[id] = nil }
                if result.0 != 0 { self.showError(failure, data: result.1) }
                self.refreshMonitors()
            }
        }
    }
    @objc private func disconnectDisplay(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        changeConnection(["disconnect", id], of: id, failure: "Could not disconnect the display")
    }
    @objc private func reconnectDisplay(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        changeConnection(["reconnect", id], of: id, failure: "Could not reconnect the display")
    }
    @objc private func reconnectAllDisplays() {
        changeConnection(["reconnect-all"], failure: "Could not reconnect displays")
    }
    private func showError(_ title: String, data: Data) {
        let alert = NSAlert(); alert.messageText = title; alert.informativeText = Bridge.message(data)
        NSApp.activate(ignoringOtherApps: true); alert.runModal()
    }
    @objc private func selectPort(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { select(sender.tag, on: id) } }
    private func select(_ code: Int, on id: String) {
        guard profiles.first(where: { $0.id == id })?.ports.contains(where: { $0.code == code }) == true else { return }
        activity[id] = "switching…"; showMenu()
        worker.async {
            let result = Bridge.run(["set", id, "input", String(code)])
            DispatchQueue.main.async {
                if result.0 != 0 { self.activity[id] = nil; self.showError("Could not change the monitor input", data: result.1) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.activity[id] = nil; self.refreshMonitors() }
            }
        }
    }
    // The shortcuts count through the inputs of all monitors in the order of the menu.
    private var shortcutPorts: [(profile: MonitorProfile, port: Port)] {
        sections.flatMap { section in section.ports.isEmpty ? [] : (section.profile.map { profile in profile.ports.map { (profile, $0) } } ?? []) }
    }
    func selectShortcut(_ index: Int) {
        let ports = shortcutPorts
        if ports.indices.contains(index) { select(ports[index].port.code, on: ports[index].profile.id) }
    }

    @objc private func editNames(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { openNames(id) } }
    private func openNames(_ id: String) {
        if let namesWindow, namesWindow.isVisible {
            if editingProfile?.id == id { NSApp.activate(ignoringOtherApps: true); namesWindow.makeKeyAndOrderFront(nil); return }
            namesWindow.close()
        }
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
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
        showMenu(); namesWindow?.close()
    }
    @objc private func about() {
        let alert = NSAlert(); alert.messageText = "MonitorSwitch"
        let ports = shortcutPorts, names = Set(ports.map(\.profile.id)).count
        let shortcuts = ports.prefix(9).enumerated().map { "⌃⌥⌘\($0.offset + 1) — \(names > 1 ? $0.element.profile.name + ": " : "")\(displayName($0.element.port, in: $0.element.profile))" }.joined(separator: "\n")
        let model = ports.isEmpty ? "No supported monitor connected" : names > 1 ? "\(names) monitors" : ports[0].profile.name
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
        for index in 0..<shortcutPorts.count where index < keys.count {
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
