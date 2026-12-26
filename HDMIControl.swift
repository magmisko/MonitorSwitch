import Foundation

// The "Blackmagic HDMI" switch: when the helper runs, and what the menu and the icon say. No AppKit, so
// Tests/hdmi_control_tests.swift can drive it with a fake helper. Design: docs/blackmagic-hdmi.md.

enum HDMIFormat: String, CaseIterable {
    case p50 = "1080p50", p60 = "1080p60"
    var refresh: Double { self == .p50 ? 50 : 60 }
}
struct HDMIMode: Decodable {
    let width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refresh: Double
    func matches(_ format: HDMIFormat) -> Bool {
        width == 1920 && height == 1080 && pixelWidth == 1920 && pixelHeight == 1080 && abs(refresh - format.refresh) <= 0.02
    }
    var text: String {
        let rate = abs(refresh - refresh.rounded()) <= 0.02 ? String(Int(refresh.rounded())) : String(format: "%.2f", refresh)
        return "\(pixelWidth) x \(pixelHeight) at \(rate) Hz"
    }
}
// `input` without `present`: the input is connected but the Mac has no display for it, so it is dark.
struct HDMIStatus: Decodable { let present: Bool, input: Bool, applied: Bool, inForce: Bool, frl: Int?, mode: HDMIMode?, formats: [String] }

// An app the user chose under "Wait While These Apps Run". The code names none; the list lives only in the user's settings.
struct HDMIWaitApp: Codable, Equatable { let bundleID: String, name: String }

struct HDMIView: Equatable {
    var visible = false, line = "", badge = false, canRetry = false, wish = false
    var format = HDMIFormat.p60, formats = HDMIFormat.allCases, waitApps: [HDMIWaitApp] = []
}
protocol HDMIStore: AnyObject { var wish: Bool { get set }; var format: HDMIFormat { get set }; var waitApps: [HDMIWaitApp] { get set } }

final class HDMIControl {
    private enum Job { case on, ensure, status }

    var run: ([String], @escaping (Int32, String) -> Void) -> Void = { _, _ in }  // completion on the main thread
    var displayOnline: () -> Bool = { false }
    var hintExists: () -> Bool = { false }
    var isRunning: (String) -> Bool = { _ in false }  // by bundle id
    var confirm: ([String]) -> Bool = { _ in false }
    var showError: (String, String) -> Void = { _, _ in }
    var tellOff: () -> Void = {}
    var observe: (Bool) -> Void = { _ in }
    var changed: () -> Void = {}

    private let store: HDMIStore
    private var status: HDMIStatus?
    private var statusError: String?
    private var problem: String?      // why the last apply failed
    private var skippedFor: String?   // the chosen app that holds back the automatic apply
    private var running: Job?
    private var nextOn: HDMIFormat?, nextEnsure = false, nextStatus = false  // at most one of each waits
    private var explainOff = false    // after Off: say that HDMI 2.0 stays, once the real state is read
    private var repair = false        // the menu was opened: a loss that sent no notification is repaired after the read

    init(store: HDMIStore) { self.store = store }

    // MARK: Events

    func start() { observe(store.wish); if store.wish { displaysChanged() } }
    func displaysChanged() { guard store.wish else { return }; nextEnsure = true; pump() }
    func appQuit(_ bundleID: String?) { if store.waitApps.contains(where: { $0.bundleID == bundleID }) { displaysChanged() } }
    func refresh() {
        guard store.wish || displayOnline() || hintExists() else { status = nil; statusError = nil; changed(); return }
        nextStatus = true; repair = store.wish && problem == nil; pump()
    }

    // MARK: The menu

    func turnOn() { explainOff = false; nextOn = store.format; pump() }
    func choose(_ format: HDMIFormat) {
        guard store.wish else { store.format = format; changed(); return }
        nextOn = format; pump()
    }
    // Off makes no private call: taking the override away can leave the input dark until a replug.
    func turnOff() {
        store.wish = false; observe(false)
        nextOn = nil; nextEnsure = false; problem = nil; skippedFor = nil; clickCancelled = true
        explainOff = true; nextStatus = true; pump()
    }
    func addWaitApps(_ apps: [HDMIWaitApp]) {
        var list = store.waitApps
        for app in apps where !list.contains(where: { $0.bundleID == app.bundleID }) { list.append(app) }
        store.waitApps = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        changed()
    }
    func removeWaitApp(_ bundleID: String) {
        store.waitApps.removeAll { $0.bundleID == bundleID }
        if skippedFor != nil { displaysChanged() }  // it may have been the one that held the apply back
        changed()
    }
    private var runningWaitApps: [HDMIWaitApp] { store.waitApps.filter { isRunning($0.bundleID) } }
    private var clickCancelled = false
    private func allowed(_ format: HDMIFormat) -> Bool {
        if let status, status.present, status.frl == 0, status.mode?.matches(format) == true { return true }  // nothing would change
        let busy = runningWaitApps
        return busy.isEmpty || confirm(busy.map(\.name))
    }

    // MARK: One helper at a time

    private func pump() {
        guard running == nil else { return }
        if let format = nextOn { nextOn = nil; click(format) }
        else if nextEnsure { nextEnsure = false; ensure() }
        else if nextStatus { nextStatus = false; readStatus() }
        changed()
    }
    private func finish(_ next: () -> Void) { running = nil; next(); pump() }
    private func take(_ code: Int32, _ output: String) {
        status = code == 0 ? try? JSONDecoder().decode(HDMIStatus.self, from: Data(output.utf8)) : nil
        statusError = status != nil ? nil : code == 0 ? "HDMI state unavailable" : output
        if status?.inForce == true { problem = nil; skippedFor = nil }
    }

    // A click reads the state first: whether to ask must not rest on an old one.
    private func click(_ format: HDMIFormat) {
        running = .on; clickCancelled = false
        run(["hdmi", "status"]) { code, output in
            self.take(code, output)
            guard !self.clickCancelled, self.allowed(format) else { self.finish {}; return }
            let old = self.store.format
            self.store.format = format; self.store.wish = true; self.observe(true)
            self.run(["hdmi", "on", format.rawValue]) { code, message in
                self.finish {
                    self.skippedFor = nil
                    self.problem = code == 0 ? nil : message
                    if code == 12, self.store.format == format { self.store.format = old }
                    self.nextStatus = true
                    if code != 0 { self.showError("Could not send HDMI 2.0", message) }
                }
            }
        }
    }
    private func ensure() {
        if let app = runningWaitApps.first { readStatus(heldBackBy: app.name); return }
        skippedFor = nil; running = .ensure
        run(["hdmi", "ensure", store.format.rawValue]) { code, message in
            self.finish {
                self.problem = code == 0 || code == 3 ? nil : message  // 3: no input; the state line says so
                self.nextStatus = true
            }
        }
    }
    private func readStatus(heldBackBy app: String? = nil) {
        running = .status
        let mayRepair = repair && app == nil; repair = false
        run(["hdmi", "status"]) { code, output in
            self.finish {
                self.take(code, output)
                let lost = (self.status?.frl ?? 0) > 0
                if let app { self.skippedFor = lost ? app : nil }
                if mayRepair, lost, self.store.wish { self.nextEnsure = true }
                if self.explainOff { self.explainOff = false; if self.status?.inForce == true { self.tellOff() } }
            }
        }
    }

    // MARK: What the user sees

    var view: HDMIView {
        var v = HDMIView()
        v.wish = store.wish; v.format = store.format; v.waitApps = store.waitApps
        v.visible = store.wish || displayOnline() || hintExists() || status?.applied == true
        if let status, status.present { v.formats = HDMIFormat.allCases.filter { status.formats.contains($0.rawValue) } }
        if running == .on { v.line = "Working…"; return v }
        (v.line, v.badge) = describe()
        v.canRetry = v.badge && status?.input == true
        return v
    }
    private func describe() -> (String, Bool) {
        let on = store.wish, mode = status?.mode?.text ?? "unknown mode"
        if let statusError { return (statusError, on) }
        guard let status else { return ("Checking…", false) }
        if status.inForce {
            guard on else { return ("Off · HDMI 2.0 still on", false) }
            if status.mode?.matches(store.format) == true { return ("On · HDMI 2.0 · \(mode)", false) }
            return ("On · HDMI 2.0 · \(mode), not \(store.format.rawValue)", true)
        }
        if on, let skippedFor { return ("Not active · waiting while \(skippedFor) is running", true) }
        if on, let problem { return ("Not active · \(problem)", true) }
        let prefix = on ? "Not active" : "Off"
        if !status.present, status.input { return ("\(prefix) · the Blackmagic input is dark", on) }
        // Without an input there is nothing to warn about, unless it was in use since the Mac started: then it may be stuck dark.
        guard status.present else { return ("\(prefix) · Blackmagic input not detected", on && status.applied) }
        guard let frl = status.frl else { return ("HDMI state unavailable", on) }
        if frl > 0 { return ("\(prefix) · Mac uses HDMI 2.1", on) }
        let differs = on && status.mode?.matches(store.format) != true
        return ("Not needed, already HDMI 2.0 · \(mode)" + (differs ? ", not \(store.format.rawValue)" : ""), false)
    }
}
