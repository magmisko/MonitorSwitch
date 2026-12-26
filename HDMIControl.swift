import Foundation

// The HDMI version of every HDMI device: what the user chose, when the helper runs, and what the menu and the icon say. No AppKit, so
// Tests/hdmi_control_tests.swift can drive it with a fake helper. Design: docs/hdmi-version.md.

enum HDMILevel: String, Codable, Comparable, CaseIterable {
    case v21 = "2.1", v20 = "2.0", v14 = "1.4"  // the order in the menu
    static func < (a: HDMILevel, b: HDMILevel) -> Bool { a.rawValue < b.rawValue }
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
// One connected HDMI device as the helper reports it. `level`: what it runs with now; `native`: the best it can do itself;
// `limit`: the limit in force; `dark`: connected, but the Mac has no display for it. An unreadable device has no level.
struct HDMIDevice: Decodable {
    let id: String, name: String, dark: Bool, ambiguous: Bool, pending: Bool, level: HDMILevel?, native: HDMILevel?, limit: HDMILevel?, mode: HDMIMode?
    // Does it run as asked? A device that cannot do the asked version runs with its own best.
    func runs(_ wanted: HDMILevel) -> Bool {
        guard let level, let native else { return false }
        return !dark && !ambiguous && !pending && level == min(wanted, native)
    }
}
private struct HDMIStatus: Decodable { let devices: [HDMIDevice] }
private struct HDMIResult: Decodable { let modeRestored: Bool?, mode: HDMIMode? }

// Kept for a device set below HDMI 2.1, even when it seems to offer no more: the version and the last resolution the user had with it, set in System Settings.
// `instead`: what the Mac shows when that resolution could not be put back.
struct HDMIChoice: Codable, Equatable { var name: String, limit: HDMILevel, mode: HDMIMode?; var instead: HDMIMode? = nil }
// An app the user chose under "Keep HDMI Unchanged While Running". The code names none; the list lives only in the user's settings.
struct HDMIWaitApp: Codable, Equatable { let bundleID: String, name: String }

// `selected`: the version with the check mark. `problem`: one plain sentence, or nil when there is nothing to say.
struct HDMIRow: Equatable {
    var id: String, name: String, options: [HDMILevel] = [], selected: HDMILevel? = nil, working = false, problem: String? = nil, canRetry = false, warns = false
}
struct HDMIView: Equatable {
    var rows: [HDMIRow] = [], waitApps: [HDMIWaitApp] = []
    var badge: Bool { rows.contains { $0.warns } }
}
protocol HDMIStore: AnyObject { var choices: [String: HDMIChoice] { get set }; var waitApps: [HDMIWaitApp] { get set } }

final class HDMIControl {
    var run: ([String], @escaping (Int32, String) -> Void) -> Void = { _, _ in }  // completion on the main thread
    var mayHaveDevice: () -> Bool = { false }         // cheap check: without it and without a choice the helper never runs
    var isRunning: (String) -> Bool = { _ in false }  // by bundle id
    var confirm: (String, [String]) -> Bool = { _, _ in false }
    var showError: (String, String) -> Void = { _, _ in }
    var observe: (Bool) -> Void = { _ in }
    var changed: () -> Void = {}
    var readOnly = false                              // never start a change, whatever the state is

    private let store: HDMIStore
    private var devices: [HDMIDevice] = []
    private var lastSeen: [HDMIDevice]?               // as last read; shown when the state cannot be read
    private var statusError: String?
    private struct Problem { let name: String, wanted: HDMILevel, text: String, vanished: Bool }
    private var problems: [String: Problem] = [:]     // device id -> why its last change failed; vanished: it did not come back
    private var waitingFor: [String: String] = [:]    // device id -> the chosen app that holds its change back
    private struct Click { let id: String, wanted: HDMILevel }
    private var clicks: [Click] = []
    private var current: Click?                       // the change being worked on, a click or an automatic one, until its result is read
    private var ensures: [String] = []
    private var busy = false                          // a helper runs
    private enum Read: Int, Comparable {
        case none, look, repair, apply
        static func < (a: Read, b: Read) -> Bool { a.rawValue < b.rawValue }
    }
    private var nextRead = Read.none                  // at most one read waits

    init(store: HDMIStore) { self.store = store }

    // MARK: Events

    func start() { observe(!store.choices.isEmpty); read(store.choices.isEmpty ? .look : .apply) }
    func displaysChanged() { if !store.choices.isEmpty { read(.apply) } }
    func appQuit(_ bundleID: String?) { if store.waitApps.contains(where: { $0.bundleID == bundleID }) { displaysChanged() } }
    func look() { read(.look) }
    // The menu was opened: a loss that sent no notification is repaired, a known failure is not repeated.
    func refresh() { read(.repair) }

    private func read(_ kind: Read) {
        guard mayHaveDevice() || !store.choices.isEmpty else { devices = []; lastSeen = nil; statusError = nil; changed(); return }
        nextRead = max(nextRead, kind)
        pump()
    }

    // MARK: The menu

    func choose(_ id: String, _ wanted: HDMILevel) {
        guard devices.contains(where: { $0.id == id }) || store.choices[id] != nil || problems[id] != nil else { return }
        clicks.removeAll { $0.id == id }; ensures.removeAll { $0 == id }
        clicks.append(Click(id: id, wanted: wanted)); pump()
    }
    func retry(_ id: String) { if let wanted = problems[id]?.wanted ?? store.choices[id]?.limit { choose(id, wanted) } }
    // The user read that the last resolution could not be put back: the one shown now counts from here on.
    func acceptResolution(_ id: String) {
        guard let instead = store.choices[id]?.instead else { return }
        store.choices[id]?.mode = instead; store.choices[id]?.instead = nil; changed()
    }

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
    private func finish() { busy = false; current = nil; pump() }
    private func status(_ done: @escaping () -> Void) {
        run(["hdmi", "status"]) { code, output in
            let read = code == 0 ? try? JSONDecoder().decode(HDMIStatus.self, from: Data(output.utf8)) : nil
            self.devices = read?.devices.sorted { $0.id < $1.id } ?? []
            if read != nil { self.lastSeen = self.devices }
            self.statusError = read != nil ? nil : code == 0 ? "The HDMI state is not available." : output
            for device in self.devices {
                if let problem = self.problems[device.id], device.runs(problem.wanted) { self.problems[device.id] = nil }
                if let choice = self.store.choices[device.id], device.runs(choice.limit) { self.waitingFor[device.id] = nil }
            }
            // A failure of a device that is not connected any more warns about nothing, unless the change itself lost it.
            if read != nil { for (id, problem) in self.problems where !problem.vanished && !self.devices.contains(where: { $0.id == id }) { self.problems[id] = nil } }
            done()
        }
    }
    private func act(_ kind: Read) {
        for device in devices {
            guard let choice = store.choices[device.id] else { continue }
            if device.runs(choice.limit) {
                // The resolution belongs to System Settings; the last one is kept so that it can be put back after a loss.
                // One that could not be put back does not count as the user's: it is tried again after the next loss.
                if let mode = device.mode, mode != choice.instead, mode != choice.mode || choice.instead != nil {
                    store.choices[device.id]?.mode = mode; store.choices[device.id]?.instead = nil
                }
            } else if !readOnly, kind == .apply || (kind == .repair && problems[device.id] == nil), !device.dark, !device.ambiguous, device.level != nil {
                if let app = runningWaitApps.first { waitingFor[device.id] = app.name } else if !ensures.contains(device.id) { ensures.append(device.id) }
            }
        }
        finish()
    }
    // `lost`: the resolution the Mac shows, when the last one could not be put back.
    private func change(_ verb: String, _ id: String, _ name: String, _ wanted: HDMILevel, _ mode: HDMIMode?, _ done: @escaping (_ code: Int32, _ message: String, _ lost: HDMIMode?) -> Void) {
        run(["hdmi", verb, id, wanted.rawValue] + (mode.map { ["--mode", $0.argument] } ?? [])) { code, output in
            self.problems[id] = code == 0 || (code == 3 && verb == "ensure") ? nil : Problem(name: name, wanted: wanted, text: output, vanished: code == 10)  // 3: gone meanwhile
            let result = code == 0 ? try? JSONDecoder().decode(HDMIResult.self, from: Data(output.utf8)) : nil
            done(code, output, result?.modeRestored == false ? result?.mode : nil)
        }
    }
    // The state after a change, before anything else is shown or done. It also answers the events that the change itself caused.
    private func readBack(_ then: @escaping () -> Void) {
        let kind = max(nextRead, .look); nextRead = .none
        status { self.act(kind); then() }  // an alert comes last: it may stay open for long
    }
    private func ensure(_ id: String) {
        guard let choice = store.choices[id], !readOnly else { pump(); return }
        busy = true; waitingFor[id] = nil; current = Click(id: id, wanted: choice.limit)
        change("ensure", id, choice.name, choice.limit, choice.mode) { _, _, lost in
            if let lost { self.store.choices[id]?.instead = lost }
            self.readBack {}
        }
    }
    // A click reads the state first: whether anything changes, and whether to ask, must not rest on an old one. The choice is stored
    // only when the change goes ahead, so Cancel has nothing to undo.
    private func click(_ click: Click) {
        busy = true; current = click
        status {
            let id = click.id, wanted = click.wanted
            guard !self.clicks.contains(where: { $0.id == id }) else { self.finish(); return }  // chosen again meanwhile
            let device = self.devices.first { $0.id == id }, old = self.store.choices[id]
            let name = device?.name ?? old?.name ?? self.problems[id]?.name ?? id, apps = self.runningWaitApps
            let runs = device?.runs(wanted) == true
            guard runs || apps.isEmpty || device?.dark == true || self.confirm(name, apps.map(\.name)) else { self.act(.look); return }
            if runs, wanted == old?.limit { self.act(.look); return }  // the same again: also a warning about the resolution stays
            // The resolution on the screen now is the one to keep, except the one the Mac put there itself.
            let mode = device?.mode.flatMap { $0 == old?.instead ? nil : $0 } ?? old?.mode
            self.problems[id] = nil; self.waitingFor[id] = nil
            self.store.choices[id] = wanted == .v21 ? nil : HDMIChoice(name: name, limit: wanted, mode: mode)
            self.observe(!self.store.choices.isEmpty)
            if runs { self.act(.look); return }
            self.change("limit", id, name, wanted, mode) { code, message, lost in
                self.readBack {
                    if code != 0 { self.showError("Could not set \(name) to \(wanted.name)", message) }
                    else if let lost, let mode {
                        self.showError("\(name) now runs at \(lost.text)", "\(mode.text) could not be put back. You can choose another resolution in System Settings.")
                    }
                }
            }
        }
    }

    // MARK: What the user sees

    var view: HDMIView {
        var view = HDMIView(waitApps: store.waitApps)
        view.rows = devices.map(row)
        // A device that did not come back after a change, or that cannot be read, must not vanish from the menu together with the reason.
        func addMissing(_ id: String, _ name: String, _ selected: HDMILevel, _ text: String) {
            guard !view.rows.contains(where: { $0.id == id }) else { return }
            view.rows.append(HDMIRow(id: id, name: name, options: HDMILevel.allCases, selected: selected, working: current?.id == id, problem: text, canRetry: true, warns: true))
        }
        for (id, problem) in problems.sorted(by: { $0.key < $1.key }) { addMissing(id, problem.name, problem.wanted, problem.text) }
        guard let statusError else { return view }
        if let lastSeen {
            for device in lastSeen where !view.rows.contains(where: { $0.id == device.id }) {
                view.rows.append(HDMIRow(id: device.id, name: device.name, problem: statusError, warns: store.choices[device.id] != nil))
            }
        } else { for (id, choice) in store.choices.sorted(by: { $0.key < $1.key }) { addMissing(id, choice.name, choice.limit, statusError) } }
        return view
    }
    private func row(_ device: HDMIDevice) -> HDMIRow {
        let stored = store.choices[device.id], choice = stored?.limit
        var row = HDMIRow(id: device.id, name: device.name)
        if let native = device.native, !device.ambiguous { row.options = HDMILevel.allCases.filter { $0 <= native }; row.selected = device.level }
        if let click = clicks.last(where: { $0.id == device.id }) ?? (current?.id == device.id ? current : nil) { row.selected = click.wanted; row.working = true; return row }
        if device.ambiguous { row.problem = "Two devices of this model are connected. Leave one connected to change its HDMI version."; row.warns = choice != nil; return row }
        if device.level == nil { row.problem = "The HDMI data of this device cannot be read."; row.warns = choice != nil; return row }
        if let problem = problems[device.id] { row.problem = problem.text; row.canRetry = true; row.warns = true; return row }
        if device.dark { row.problem = "It is connected, but the Mac shows no display for it."; row.canRetry = choice != nil; row.warns = choice != nil; return row }
        guard let choice else { return row }
        if !device.runs(choice) {
            row.canRetry = true; row.warns = true
            row.problem = waitingFor[device.id].map { "\(choice.name) will be set when \($0) quits." } ?? "\(choice.name) is not active."
        } else if let last = stored?.mode, let instead = stored?.instead, instead == device.mode {
            row.warns = true; row.problem = "It runs at \(instead.text). The last resolution, \(last.text), could not be put back. You can choose another one in System Settings."
        }
        return row
    }
}
