import Foundation

// "HDMI Mode": what the user chose for each HDMI device, when the helper runs, and what the menu and the icon say. No AppKit, so
// Tests/hdmi_control_tests.swift can drive it with a fake helper. Design: docs/hdmi-mode.md.

enum HDMILevel: String, Codable, Comparable {
    case v14 = "1.4", v20 = "2.0", v21 = "2.1"
    static func < (a: HDMILevel, b: HDMILevel) -> Bool { a.rawValue < b.rawValue }
    static let limits: [HDMILevel] = [.v20, .v14]  // what a user can choose; without a choice the device decides
    var name: String { "HDMI \(rawValue)" }
}
struct HDMIMode: Codable, Equatable {
    let width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refresh: Double
    var text: String {
        let rate = abs(refresh - refresh.rounded()) <= 0.02 ? String(Int(refresh.rounded())) : String(format: "%.2f", refresh)
        return "\(width) x \(height)\(pixelWidth == width ? "" : " scaled") at \(rate) Hz"
    }
    var argument: String { "\(width)x\(height)/\(pixelWidth)x\(pixelHeight)@\(refresh)" }
}
// One connected HDMI device as the helper reports it. `level`: what it offers now; `native`: what it offers without a limit;
// `limit`: the limit in force; `dark`: connected, but the Mac has no display for it. An unreadable device has no level.
struct HDMIDevice: Decodable {
    let id: String, name: String, dark: Bool, ambiguous: Bool, pending: Bool, level: HDMILevel?, native: HDMILevel?, limit: HDMILevel?, mode: HDMIMode?
}
private struct HDMIStatus: Decodable { let devices: [HDMIDevice] }

private struct HDMIResult: Decodable { let modeRestored: Bool?, mode: HDMIMode? }

// Kept per device: the chosen limit and the last resolution the user had with it, set in System Settings. `instead`: what the Mac
// shows when that resolution could not be put back.
struct HDMIChoice: Codable, Equatable { var name: String, limit: HDMILevel, mode: HDMIMode?; var instead: HDMIMode? = nil }
// An app the user chose under "Wait While These Apps Run". The code names none; the list lives only in the user's settings.
struct HDMIWaitApp: Codable, Equatable { let bundleID: String, name: String }

struct HDMIRow: Equatable {
    var id: String, name: String, line = "", options: [HDMILevel] = [], choice: HDMILevel?, canRetry = false, warns = false
}
struct HDMIView: Equatable {
    var rows: [HDMIRow] = [], error: String?, waitApps: [HDMIWaitApp] = []
    var visible: Bool { !rows.isEmpty || error != nil }
    var badge: Bool { error != nil || rows.contains { $0.warns } }
}
protocol HDMIStore: AnyObject { var choices: [String: HDMIChoice] { get set }; var waitApps: [HDMIWaitApp] { get set } }

final class HDMIControl {
    var run: ([String], @escaping (Int32, String) -> Void) -> Void = { _, _ in }  // completion on the main thread
    var mayHaveDevice: () -> Bool = { false }         // cheap check: without it and without a choice the helper never runs
    var isRunning: (String) -> Bool = { _ in false }  // by bundle id
    var confirm: (String, [String]) -> Bool = { _, _ in false }
    var showError: (String, String) -> Void = { _, _ in }
    var tellReplug: (String, HDMILevel) -> Void = { _, _ in }
    var observe: (Bool) -> Void = { _ in }
    var changed: () -> Void = {}
    var readOnly = false                              // never start a change, whatever the state is

    private let store: HDMIStore
    private var devices: [HDMIDevice] = []
    private var statusError: String?
    private var problems: [String: String] = [:]      // device id -> why its last change failed
    private var vanished: Set<String> = []            // of those, the devices that did not come back after a change
    private var waitingFor: [String: String] = [:]    // device id -> the chosen app that holds its change back
    private var working: String?                      // the device a click is changing
    private var busy = false                          // a helper runs
    private var clicks: [String] = []                 // devices whose new choice was not applied yet
    private var before: [String: HDMIChoice?] = [:]   // their choice before the click, for Cancel
    private var ensures: [String] = []
    private enum Read: Int, Comparable {
        case none, look, repair, apply
        static func < (a: Read, b: Read) -> Bool { a.rawValue < b.rawValue }
    }
    private var nextRead = Read.none                  // at most one read waits
    private var explain: Set<String> = []             // say that the old limit stays until a replug, once the real state is read

    init(store: HDMIStore) { self.store = store }

    // MARK: Events

    func start() { observe(!store.choices.isEmpty); read(store.choices.isEmpty ? .look : .apply) }
    func displaysChanged() { if !store.choices.isEmpty { read(.apply) } }
    func appQuit(_ bundleID: String?) { if store.waitApps.contains(where: { $0.bundleID == bundleID }) { displaysChanged() } }
    // The menu was opened: a loss that sent no notification is repaired, a known failure is not repeated.
    func refresh() { read(.repair) }

    private func read(_ kind: Read) {
        guard mayHaveDevice() || !store.choices.isEmpty else { devices = []; statusError = nil; changed(); return }
        nextRead = max(nextRead, kind)
        pump()
    }

    // MARK: The menu

    // nil is Automatic. A lower mode is applied now. A higher one needs a replug: macOS does not bring the display back without it.
    func choose(_ id: String, _ limit: HDMILevel?) {
        guard let name = devices.first(where: { $0.id == id })?.name ?? store.choices[id]?.name else { return }
        problems[id] = nil; waitingFor[id] = nil; clicks.removeAll { $0 == id }; ensures.removeAll { $0 == id }; explain.insert(id)
        guard let limit else { before[id] = nil; store.choices[id] = nil; observe(!store.choices.isEmpty); read(.look); return }
        if before[id] == nil { before[id] = .some(store.choices[id]) }
        store.choices[id] = HDMIChoice(name: name, limit: limit, mode: store.choices[id]?.mode)
        observe(true); clicks.append(id); pump()
    }
    func retry(_ id: String) { if let choice = store.choices[id] { choose(id, choice.limit) } }

    func addWaitApps(_ apps: [HDMIWaitApp]) {
        var list = store.waitApps
        for app in apps where !list.contains(where: { $0.bundleID == app.bundleID }) { list.append(app) }
        store.waitApps = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        changed()
    }
    func removeWaitApp(_ bundleID: String) {
        store.waitApps.removeAll { $0.bundleID == bundleID }
        if !waitingFor.isEmpty { displaysChanged() }  // it may have been the one that held a change back
        changed()
    }
    private var runningWaitApps: [HDMIWaitApp] { store.waitApps.filter { isRunning($0.bundleID) } }

    // MARK: One helper at a time

    private func pump() {
        if !busy {
            if !clicks.isEmpty { click(clicks.removeFirst()) }
            else if !ensures.isEmpty { ensure(ensures.removeFirst()) }
            else if nextRead != .none { let kind = nextRead; nextRead = .none; busy = true; status { self.act(kind) } }
        }
        changed()
    }
    private func finish() { busy = false; working = nil; pump() }
    private func status(_ done: @escaping () -> Void) {
        run(["hdmi", "status"]) { code, output in
            let read = code == 0 ? try? JSONDecoder().decode(HDMIStatus.self, from: Data(output.utf8)) : nil
            self.devices = read?.devices ?? []
            self.statusError = read != nil ? nil : code == 0 ? "HDMI state unavailable" : output
            for device in self.devices where self.store.choices[device.id].map({ self.reached(device, $0.limit) }) == true {
                self.problems[device.id] = nil; self.waitingFor[device.id] = nil
            }
            // A failure of a device that is not connected any more warns about nothing, unless the change itself lost it.
            if read != nil { for id in self.problems.keys where !self.vanished.contains(id) && !self.devices.contains(where: { $0.id == id }) { self.problems[id] = nil } }
            done()
        }
    }
    private func reached(_ device: HDMIDevice, _ limit: HDMILevel) -> Bool {
        guard let level = device.level else { return false }
        return !device.dark && !device.ambiguous && !device.pending && level <= limit
    }
    private func act(_ kind: Read) {
        for device in devices {
            guard let choice = store.choices[device.id] else { continue }
            if reached(device, choice.limit) {
                // The resolution belongs to System Settings; the last one is kept so that it can be put back after a loss.
                // One that could not be put back does not count as the user's: it is tried again after the next loss.
                if let mode = device.mode, mode != choice.instead, mode != choice.mode || choice.instead != nil {
                    store.choices[device.id]?.mode = mode; store.choices[device.id]?.instead = nil
                }
            } else if !readOnly, kind == .apply || (kind == .repair && problems[device.id] == nil), !device.dark, !device.ambiguous, device.level != nil {
                if let app = runningWaitApps.first { waitingFor[device.id] = app.name } else if !ensures.contains(device.id) { ensures.append(device.id) }
            }
        }
        var stays: [(String, HDMILevel)] = []
        for id in explain {
            guard let device = devices.first(where: { $0.id == id }), let limit = device.limit, !clicks.contains(id) else { continue }
            if limit < store.choices[id]?.limit ?? .v21 { stays.append((device.name, limit)) }
        }
        explain = []
        finish()  // before an alert: it may stay open for long, and other devices must not wait for it
        for (name, limit) in stays { tellReplug(name, limit) }
    }
    // `lost`: the resolution the Mac shows, when the last one could not be put back.
    private func change(_ verb: String, _ id: String, _ choice: HDMIChoice, _ done: @escaping (_ code: Int32, _ message: String, _ lost: HDMIMode?) -> Void) {
        run(["hdmi", verb, id, choice.limit.rawValue] + (choice.mode.map { ["--mode", $0.argument] } ?? [])) { code, output in
            if self.store.choices[id] != nil { self.problems[id] = code == 0 || code == 3 ? nil : output }  // 3: gone meanwhile
            if code == 10 { self.vanished.insert(id) } else { self.vanished.remove(id) }
            let result = code == 0 ? try? JSONDecoder().decode(HDMIResult.self, from: Data(output.utf8)) : nil
            done(code, output, result?.modeRestored == false ? result?.mode : nil)
        }
    }
    private func ensure(_ id: String) {
        guard let choice = store.choices[id], !readOnly else { pump(); return }
        busy = true; waitingFor[id] = nil
        change("ensure", id, choice) { _, _, lost in
            if let lost { self.store.choices[id]?.instead = lost }
            self.nextRead = max(self.nextRead, .look); self.finish()
        }
    }
    // A click reads the state first: whether anything changes, and whether to ask, must not rest on an old one.
    private func click(_ id: String) {
        busy = true; working = id
        status {
            guard let choice = self.store.choices[id], !self.clicks.contains(id) else { self.finish(); return }  // chosen again meanwhile
            let old = self.before.removeValue(forKey: id) ?? nil, device = self.devices.first { $0.id == id }
            if let device, self.reached(device, choice.limit) { self.act(.look); return }
            let apps = self.runningWaitApps
            guard apps.isEmpty || device?.dark == true || self.confirm(choice.name, apps.map(\.name)) else {
                self.store.choices[id] = old; self.explain.remove(id); self.observe(!self.store.choices.isEmpty); self.finish(); return
            }
            self.change("limit", id, choice) { code, message, lost in
                self.nextRead = max(self.nextRead, .look); self.finish()
                if code != 0 { self.showError("Could not set \(choice.name) to \(choice.limit.name)", message) }
                else if let lost, let last = choice.mode {
                    self.showError("\(choice.name) now runs at \(lost.text)", "The last resolution, \(last.text), could not be put back. You can choose another one in System Settings.")
                }
            }
        }
    }

    // MARK: What the user sees

    var view: HDMIView {
        var view = HDMIView(error: store.choices.isEmpty ? nil : statusError, waitApps: store.waitApps)
        view.rows = devices.map(row)
        // A device that did not come back after a change must not vanish from the menu together with the reason.
        for (id, choice) in store.choices.sorted(by: { $0.key < $1.key }) where !devices.contains(where: { $0.id == id }) {
            if let problem = problems[id] { view.rows.append(HDMIRow(id: id, name: choice.name, line: problem, options: HDMILevel.limits, choice: choice.limit, canRetry: true, warns: true)) }
        }
        return view
    }
    private func row(_ device: HDMIDevice) -> HDMIRow {
        let stored = store.choices[device.id], choice = stored?.limit
        var row = HDMIRow(id: device.id, name: device.name, choice: choice)
        row.options = HDMILevel.limits.filter { $0 <= device.native ?? .v21 || $0 == choice }
        let mode = device.mode.map { " · " + $0.text } ?? ""
        if working == device.id { row.line = "Working…"; return row }
        if device.ambiguous { row.line = "Two devices of this model are connected"; row.warns = choice != nil; return row }
        guard let level = device.level else { row.line = "This device’s HDMI data cannot be read"; row.warns = choice != nil; return row }
        if let choice, !reached(device, choice) {
            row.warns = true; row.canRetry = true
            if let problem = problems[device.id] { row.line = problem }
            else if device.dark { row.line = "Connected, but the Mac shows no display for it" }
            else if let app = waitingFor[device.id] { row.line = "Waiting while \(app) is running · up to \(level.name)" }
            else if device.pending, let limit = device.limit { row.line = "Limited to \(limit.name), resolution not set yet\(mode)" }
            else { row.line = "Not limited · up to \(level.name)\(mode)" }
        }
        else if device.dark { row.line = "Connected, but the Mac shows no display for it" }
        else if let limit = device.limit, limit < choice ?? .v21 { row.line = "\(limit.name) until you replug the cable\(mode)" }
        else if let limit = device.limit { row.line = "Limited to \(limit.name)\(mode)" }
        else { row.line = "Up to \(level.name)\(mode)" }
        if choice != nil, row.warns == false, let last = stored?.mode, let instead = stored?.instead, instead == device.mode { row.warns = true; row.line += " instead of \(last.text)" }
        return row
    }
}
