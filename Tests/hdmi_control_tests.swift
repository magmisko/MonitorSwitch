// Behaviour of HDMIControl.swift with a fake helper: no display, no private call. Built and run by test_hdmi_control.py.
import Foundation

let player = HDMIWaitApp(bundleID: "com.example.player", name: "Player"), recorder = HDMIWaitApp(bundleID: "com.example.recorder", name: "Recorder")
let uhd = HDMIMode(width: 3840, height: 2160, pixelWidth: 3840, pixelHeight: 2160, refresh: 60), hd = HDMIMode(width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, refresh: 60)

struct Fake {
    var id: String, name: String, level = "2.1", native = "2.1", limit: String? = nil, mode: HDMIMode? = uhd, dark = false, ambiguous = false, pending = false
    var json: String {
        let m = mode.map { "{\"width\":\($0.width),\"height\":\($0.height),\"pixelWidth\":\($0.pixelWidth),\"pixelHeight\":\($0.pixelHeight),\"refresh\":\($0.refresh)}" } ?? "null"
        func text(_ s: String?) -> String { s.map { "\"\($0)\"" } ?? "null" }
        return "{\"id\":\"\(id)\",\"name\":\"\(name)\",\"level\":\(text(level.isEmpty ? nil : level)),\"native\":\(text(native.isEmpty ? nil : native)),\"limit\":\(text(limit)),\"mode\":\(dark ? "null" : m),\"dark\":\(dark),\"ambiguous\":\(ambiguous),\"pending\":\(pending)}"
    }
}
final class MemoryStore: HDMIStore { var choices: [String: HDMIChoice] = [:]; var waitApps = [player, recorder] }

final class Rig {
    var calls: [[String]] = [], waiting: [() -> Void] = []
    var asked: [[String]] = [], errors: [String] = [], observing: [Bool] = []
    var live: [HDMIWaitApp] = [], answer = true, external = true, auto = true
    var code: Int32 = 0, sentence = "", unreadable = false, lands: HDMIMode?  // `lands`: the helper cannot put the last resolution back
    var devices = [Fake(id: "CARD", name: "Card"), Fake(id: "TV", name: "TV")]
    let store = MemoryStore()
    lazy var control: HDMIControl = {
        let c = HDMIControl(store: store)
        c.run = { [unowned self] args, done in
            calls.append(args)
            if auto { answerCall(args, done) } else { waiting.append { self.answerCall(args, done) } }
        }
        c.mayHaveDevice = { [unowned self] in external }
        c.isRunning = { [unowned self] id in live.contains { $0.bundleID == id } }
        c.confirm = { [unowned self] device, apps in asked.append([device] + apps); return answer }
        c.showError = { [unowned self] title, text in errors.append(title + ": " + text) }
        c.observe = { [unowned self] on in observing.append(on) }
        return c
    }()
    func answerCall(_ args: [String], _ done: (Int32, String) -> Void) {
        if args[1] == "status" { done(0, unreadable ? "nonsense" : "{\"devices\":[\(devices.map(\.json).joined(separator: ","))]}"); return }
        if code != 0 { done(code, sentence); return }
        if let i = devices.firstIndex(where: { $0.id == args[2] }) {
            devices[i].level = min(args[3], devices[i].native); devices[i].limit = args[3] < devices[i].native ? args[3] : nil
            devices[i].dark = false; devices[i].pending = false
        }
        guard let lands, let i = devices.firstIndex(where: { $0.id == args[2] }) else { done(0, "{\"modeRestored\":true}"); return }
        devices[i].mode = lands
        done(0, "{\"modeRestored\":false,\"mode\":{\"width\":\(lands.width),\"height\":\(lands.height),\"pixelWidth\":\(lands.pixelWidth),\"pixelHeight\":\(lands.pixelHeight),\"refresh\":\(lands.refresh)}}")
    }
    func release() { let w = waiting; waiting = []; for f in w { f() } }
    func drain() { while !waiting.isEmpty { release() } }
    func chose(_ id: String, _ limit: HDMILevel, _ mode: HDMIMode? = nil) { store.choices[id] = HDMIChoice(name: id == "CARD" ? "Card" : "TV", limit: limit, mode: mode) }
    func replug(_ i: Int = 0) { devices[i].level = devices[i].native; devices[i].limit = nil }
    func row(_ id: String = "CARD") -> HDMIRow { control.view.rows.first { $0.id == id } ?? HDMIRow(id: "", name: "missing") }
    var verbs: [String] { calls.map { $0[1] } }
    var changes: [String] { calls.filter { $0[1] != "status" }.map { $0.dropFirst().joined(separator: " ") } }
}

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) { if !ok { failures += 1; print("FAIL line \(line): \(what)") } }
func equal<T: Equatable>(_ a: T, _ b: T, line: Int = #line) { check(a == b, "\(a) != \(b)", line: line) }
func test(_ name: String, _ body: () -> Void) { let before = failures; body(); print(failures == before ? "ok   \(name)" : "BAD  \(name)") }

test("C1 nothing at all without an external display") {
    let r = Rig(); r.external = false; r.control.start(); r.control.refresh(); r.control.displaysChanged()
    equal(r.calls, []); equal(r.observing, [false]); equal(r.control.view, HDMIView(waitApps: [player, recorder]))
}
test("C2 without a choice only reads; the version in use is checked and nothing is said") {
    let r = Rig(); r.devices[1].native = "2.0"; r.devices[1].level = "2.0"; r.control.start(); r.control.refresh(); r.control.displaysChanged(); equal(r.changes, []); equal(r.verbs.count, 2)
    equal(r.control.view.rows, [HDMIRow(id: "CARD", name: "Card", options: [.v21, .v20, .v14], selected: .v21), HDMIRow(id: "TV", name: "TV", options: [.v20, .v14], selected: .v20)])
}
test("C3 an external display that is not HDMI adds nothing") { let r = Rig(); r.devices = []; r.control.start(); equal(r.control.view.rows, []) }
test("C4 a choice changes that device only, and is stored and watched") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v20)
    equal(r.changes, ["limit CARD 2.0 --mode 3840x2160/3840x2160@60.0"]); equal(r.store.choices.keys.sorted(), ["CARD"]); equal(r.observing.last, true); equal(r.asked.count, 0)
    equal(r.row(), HDMIRow(id: "CARD", name: "Card", options: [.v21, .v20, .v14], selected: .v20)); equal(r.row("TV").selected, .v21); check(!r.control.view.badge, "no badge")
}
test("C5 the resolution from System Settings is remembered") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v20); equal(r.store.choices["CARD"]?.mode, uhd)
    r.devices[0].mode = hd; r.control.displaysChanged(); equal(r.store.choices["CARD"]?.mode, hd); equal(r.changes.count, 1); equal(r.row().problem, nil)
}
test("C6 after a replug the version comes back with the remembered resolution") {
    let r = Rig(); r.chose("CARD", .v20, uhd); r.devices[0].mode = hd; r.control.start(); equal(r.changes, ["ensure CARD 2.0 --mode 3840x2160/3840x2160@60.0"])
}
test("C7 the resolution of the link without the limit is never remembered") {
    let r = Rig(); r.chose("CARD", .v20, uhd); r.code = 10; r.sentence = "gone"; r.devices[0].mode = hd; r.control.start(); equal(r.store.choices["CARD"]?.mode, uhd)
}
test("C8 two devices are restored one after the other") {
    let r = Rig(); r.chose("CARD", .v20); r.chose("TV", .v14); r.auto = false; r.control.start(); r.release(); equal(r.verbs, ["status", "ensure"]); r.drain()
    equal(r.changes, ["ensure CARD 2.0", "ensure TV 1.4"]); check(!r.control.view.badge, "no badge")
}
test("C9 a burst of events is one running helper and at most one waiting read") {
    let r = Rig(); r.chose("CARD", .v20); r.auto = false; r.control.start(); for _ in 0..<8 { r.control.displaysChanged() }
    equal(r.verbs, ["status"]); r.drain(); equal(r.changes, ["ensure CARD 2.0"]); equal(r.verbs.filter { $0 == "status" }.count, 2)
}
test("C10 while the version is in force events change nothing") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v20); r.calls = []; for _ in 0..<3 { r.control.displaysChanged(); r.control.refresh() }; equal(r.changes, [])
}
test("C11 back up to HDMI 2.1 is a change like any other, and then nothing is watched") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v14); r.calls = []; r.control.choose("CARD", .v20); r.control.choose("CARD", .v21)
    equal(r.changes, ["limit CARD 2.0 --mode 3840x2160/3840x2160@60.0", "limit CARD 2.1 --mode 3840x2160/3840x2160@60.0"]); equal(r.store.choices, [:]); equal(r.observing.last, false)
    equal(r.row(), HDMIRow(id: "CARD", name: "Card", options: [.v21, .v20, .v14], selected: .v21)); r.calls = []; r.control.displaysChanged(); equal(r.calls, [])
}
test("C12 HDMI 2.1 for one device keeps watching the other") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v20); r.control.choose("TV", .v20); r.control.choose("CARD", .v21); equal(r.observing.last, true); equal(r.store.choices.keys.sorted(), ["TV"])
}
test("C13 a failed way up says why, offers another try and does not go back on its own") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v20); r.code = 10; r.sentence = "gone"; r.control.choose("CARD", .v21)
    equal(r.errors, ["Could not set Card to HDMI 2.1: gone"]); equal(r.row().problem, "gone"); check(r.control.view.badge, "badge"); r.calls = []; r.control.displaysChanged(); r.control.refresh(); equal(r.changes, [])
    r.code = 0; r.control.retry("CARD"); equal(r.changes, ["limit CARD 2.1 --mode 3840x2160/3840x2160@60.0"]); equal(r.row().problem, nil); equal(r.row().selected, .v21)
}
test("C14 a choice at the device's own version needs no change but is kept, in case the device can do more than it seems") {
    let r = Rig(); r.devices[0].level = "2.0"; r.devices[0].native = "2.0"; r.control.start(); r.control.choose("CARD", .v20)
    equal(r.changes, []); equal(r.store.choices["CARD"]?.limit, .v20); r.devices[0].native = "2.1"; r.replug(); r.control.displaysChanged(); equal(r.changes, ["ensure CARD 2.0 --mode 3840x2160/3840x2160@60.0"])
}
test("C15 versions above the device are not offered, and the one in use is checked, not the choice") {
    let r = Rig(); r.devices[0].level = "1.4"; r.devices[0].native = "1.4"; r.control.start(); equal(r.row().options, [.v14]); r.chose("CARD", .v20); equal(r.row().options, [.v14]); equal(r.row().selected, .v14)
    r.control.displaysChanged(); equal(r.changes, [])  // its best is in use: nothing to restore
}
test("C16 a chosen app: a manual change asks, Cancel leaves everything as it was") {
    let r = Rig(); r.live = [recorder]; r.answer = false; r.control.start(); r.control.choose("CARD", .v20)
    equal(r.asked, [["Card", "Recorder"]]); equal(r.changes, []); equal(r.store.choices, [:]); equal(r.observing.last, false); equal(r.row().selected, .v21)
    r.live = []; r.control.choose("CARD", .v20); r.live = [recorder]; r.control.choose("CARD", .v21); equal(r.row().selected, .v20); equal(r.observing.last, true); equal(r.changes.count, 1)
}
test("C17 a chosen app and a yes: the change goes through") {
    let r = Rig(); r.live = [player, recorder]; r.control.start(); r.control.choose("CARD", .v20); equal(r.asked, [["Card", "Player", "Recorder"]]); equal(r.changes.count, 1)
}
test("C18 no question when nothing would change") {
    let r = Rig(); r.control.start(); r.live = [recorder]; r.control.choose("CARD", .v21); equal(r.asked.count, 0); equal(r.changes, [])
}
test("C19 the question is decided on a state read for that click") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v20); r.replug(); r.live = [player]; r.answer = false; r.calls = []; r.control.choose("CARD", .v20); equal(r.asked.count, 1); equal(r.changes, [])
}
test("C20 the automatic change waits while a chosen app runs, says so, and happens when it quits") {
    let r = Rig(); r.chose("CARD", .v20); r.live = [player]; r.control.start(); equal(r.changes, []); equal(r.asked.count, 0); equal(r.row().problem, "HDMI 2.0 will be set when Player quits."); check(r.control.view.badge, "badge")
    r.live = []; r.control.appQuit("com.example.other"); r.control.appQuit(nil); equal(r.changes, []); r.control.appQuit(player.bundleID); equal(r.changes, ["ensure CARD 2.0"]); equal(r.row().problem, nil)
}
test("C21 an app that is not chosen holds nothing back") {
    let r = Rig(); r.store.waitApps = []; r.chose("CARD", .v20); r.live = [player]; r.control.start(); equal(r.changes, ["ensure CARD 2.0"]); r.control.choose("TV", .v20); equal(r.asked.count, 0)
}
test("C22 a manual failure shows the helper's sentence; the version still in use stays checked") {
    let r = Rig(); r.control.start(); r.code = 9; r.sentence = "Refused."; r.control.choose("CARD", .v20)
    equal(r.errors, ["Could not set Card to HDMI 2.0: Refused."]); equal(r.control.view.rows.map(\.id), ["CARD", "TV"]); equal(r.row().selected, .v21); equal(r.row().problem, r.sentence); check(r.control.view.badge, "badge"); check(r.row().canRetry, "retry")
    r.code = 0; r.control.retry("CARD"); equal(r.row().problem, nil); check(!r.control.view.badge, "badge gone")
}
test("C23 a device that did not come back stays in the menu with the reason and every version") {
    let r = Rig(); r.control.start(); r.code = 10; r.sentence = "gone"; r.auto = false; r.control.choose("CARD", .v20); r.release(); r.devices.removeFirst(); r.drain()
    equal(r.row(), HDMIRow(id: "CARD", name: "Card", options: [.v21, .v20, .v14], selected: .v20, problem: "gone", canRetry: true, warns: true)); r.control.refresh(); r.drain(); equal(r.row().problem, "gone")
    r.code = 3; r.sentence = "not connected"; r.control.choose("CARD", .v21); r.drain(); equal(r.control.view.rows.map(\.id), ["TV"]); check(!r.control.view.badge, "badge gone")
}
test("C24 an automatic failure never opens an alert and is not repeated by opening the menu") {
    let r = Rig(); r.chose("CARD", .v20); r.code = 13; r.sentence = "Replug the HDMI cable."; r.control.start(); equal(r.errors, []); equal(r.row().problem, r.sentence); check(r.control.view.badge, "badge")
    r.calls = []; r.control.refresh(); equal(r.verbs, ["status"]); r.control.displaysChanged(); equal(r.changes, ["ensure CARD 2.0"])
}
test("C25 opening the menu repairs a loss that sent no notification") {
    let r = Rig(); r.chose("CARD", .v20); r.control.start(); r.replug(); r.calls = []; r.control.refresh(); equal(r.verbs, ["status", "ensure", "status"]); equal(r.row().problem, nil)
}
test("C26 printing the menu changes nothing") {
    let r = Rig(); r.chose("CARD", .v20); r.control.readOnly = true; r.control.refresh(); r.control.displaysChanged(); equal(r.changes, []); equal(r.row().problem, "HDMI 2.0 is not active."); check(r.control.view.badge, "badge")
}
test("C27 a dark input: said, never touched on its own, brought back by a click without a question") {
    let dark = "It is connected, but the Mac shows no display for it."
    let r = Rig(); r.chose("CARD", .v20); r.devices[0].dark = true; r.live = [player]; r.control.start(); equal(r.changes, []); equal(r.row().problem, dark); check(r.control.view.badge, "badge")
    r.answer = false; r.control.retry("CARD"); equal(r.asked.count, 0); equal(r.changes, ["limit CARD 2.0"]); equal(r.row().problem, nil)
    let free = Rig(); free.chose("CARD", .v20); free.devices[0].dark = true; free.control.start(); free.control.displaysChanged(); free.control.refresh(); equal(free.changes, [])
    let other = Rig(); other.devices[0].dark = true; other.control.start(); equal(other.row().problem, dark); check(!other.control.view.badge, "not ours")
}
test("C28 a change that stopped halfway is finished") {
    let r = Rig(); r.chose("CARD", .v20, uhd); r.devices[0].level = "2.0"; r.devices[0].limit = "2.0"; r.devices[0].pending = true; r.devices[0].mode = hd; r.control.start()
    equal(r.changes, ["ensure CARD 2.0 --mode 3840x2160/3840x2160@60.0"])
}
test("C29 two devices of one model are said and never changed on their own") {
    let r = Rig(); r.chose("CARD", .v20); r.devices[0].ambiguous = true; r.control.start(); equal(r.changes, []); equal(r.row().problem, "Two devices of this model are connected. Leave one connected to change its HDMI version."); check(r.control.view.badge, "badge")
    r.devices[0].level = "2.0"; r.devices[0].mode = hd; r.control.displaysChanged(); equal(r.store.choices["CARD"]?.mode, nil)
}
test("C30 an unreadable device and an unreadable state are said, not hidden") {
    let r = Rig(); r.devices[0].level = ""; r.devices[0].native = ""; r.control.start(); equal(r.row().problem, "The HDMI data of this device cannot be read."); check(!r.control.view.badge, "nothing chosen")
    r.chose("CARD", .v20); r.control.displaysChanged(); equal(r.changes, []); check(r.control.view.badge, "badge")
    r.chose("GONE", .v20); r.unreadable = true; r.control.refresh(); equal(r.control.view.rows.map(\.id), ["CARD", "TV"]); equal(r.row().problem, "The HDMI state is not available."); check(r.row().warns, "chosen"); check(!r.row("TV").warns, "not chosen")
    let n = Rig(); n.chose("CARD", .v20); n.unreadable = true; n.control.start(); equal(n.control.view.rows.map(\.id), ["CARD"]); check(n.control.view.badge, "never read")
}
test("C31 an unplugged device leaves the menu and warns about nothing; its choice stays") {
    let r = Rig(); r.control.start(); r.control.choose("CARD", .v20); let card = r.devices.removeFirst(); r.control.displaysChanged(); equal(r.control.view.rows.map(\.id), ["TV"]); check(!r.control.view.badge, "no badge")
    r.devices = [card]; r.replug(); r.calls = []; r.control.displaysChanged(); equal(r.changes, ["ensure CARD 2.0 --mode 3840x2160/3840x2160@60.0"])
}
test("C32 a click during a running automatic change comes after it and wins") {
    let r = Rig(); r.chose("CARD", .v20, uhd); r.auto = false; r.control.start(); r.release(); equal(r.verbs, ["status", "ensure"]); r.control.choose("CARD", .v21); equal(r.row().selected, .v21); check(r.row().working, "working"); r.drain()
    equal(r.changes.map { $0.prefix(15) }, ["ensure CARD 2.0", "limit CARD 2.1 "]); equal(r.store.choices, [:]); equal(r.row().selected, .v21)
}
test("C33 a choice taken back before its change has begun changes nothing") {
    let r = Rig(); r.control.start(); r.auto = false; r.control.choose("CARD", .v20); r.control.choose("CARD", .v21); r.drain(); equal(r.changes, []); equal(r.store.choices, [:])
    r.control.choose("TV", .v14); r.control.choose("CARD", .v20); r.control.choose("CARD", .v21); r.drain(); equal(r.changes.count, 1); check(r.changes[0].hasPrefix("limit TV 1.4"), r.changes[0])
}
test("C34 of two quick choices only the last is applied, and asked about once") {
    let r = Rig(); r.control.start(); r.auto = false; r.control.choose("CARD", .v20); r.control.choose("CARD", .v14); r.drain(); equal(r.changes.count, 1); check(r.changes[0].hasPrefix("limit CARD 1.4"), r.changes[0])
    let c = Rig(); c.control.start(); c.auto = false; c.live = [player]; c.answer = false; c.control.choose("CARD", .v20); c.control.choose("CARD", .v14); c.drain(); equal(c.asked.count, 1); equal(c.store.choices, [:]); equal(c.changes, [])
}
test("C35 choices for two devices in a row are both applied") {
    let r = Rig(); r.control.start(); r.auto = false; r.control.choose("CARD", .v20); r.control.choose("TV", .v14); r.drain(); equal(r.changes.map { $0.prefix(12) }, ["limit CARD 2", "limit TV 1.4"])
}
test("C36 while a click works only that device says so, with the new version checked") {
    let r = Rig(); r.control.start(); r.auto = false; r.control.choose("CARD", .v20); check(r.row().working, "working"); equal(r.row().selected, .v20); check(!r.row("TV").working, "TV"); r.drain(); check(!r.row().working, "done")
}
test("C37 adding apps: sorted by name, each once, shown in the view, redrawn") {
    let r = Rig(); var redraws = 0; r.store.waitApps = []; r.control.changed = { redraws += 1 }
    r.control.addWaitApps([recorder, player, player]); r.control.addWaitApps([HDMIWaitApp(bundleID: player.bundleID, name: "Renamed")]); equal(r.control.view.waitApps, [player, recorder]); equal(r.calls, []); equal(redraws, 2)
}
test("C38 removing the app that held a change back applies it now; any other removal does nothing") {
    let r = Rig(); r.chose("CARD", .v20); r.live = [player]; r.control.start(); r.control.removeWaitApp(player.bundleID); equal(r.store.waitApps, [recorder]); equal(r.changes, ["ensure CARD 2.0"])
    r.calls = []; r.control.removeWaitApp(recorder.bundleID); equal(r.calls, [])
}
test("C39 a resolution is shown with its real rate") {
    equal(HDMIMode(width: 1920, height: 1080, pixelWidth: 3840, pixelHeight: 2160, refresh: 59.94).text, "1920 x 1080 scaled at 59.94 Hz"); equal(uhd.text, "3840 x 2160 at 60 Hz")
}
test("C40 a resolution that could not be put back is said, kept and tried again") {
    let r = Rig(); r.chose("CARD", .v20, uhd); r.lands = hd; r.control.start(); equal(r.store.choices["CARD"]?.mode, uhd); equal(r.errors, [])
    equal(r.row().problem, "It runs at 1920 x 1080 at 60 Hz. The last resolution, 3840 x 2160 at 60 Hz, could not be put back. You can choose another one in System Settings."); check(r.control.view.badge, "badge"); check(!r.row().canRetry, "nothing to retry")
    r.calls = []; r.control.refresh(); r.control.displaysChanged(); equal(r.changes, []); equal(r.store.choices["CARD"]?.mode, uhd)
    r.replug(); r.lands = nil; r.control.displaysChanged(); equal(r.changes, ["ensure CARD 2.0 --mode 3840x2160/3840x2160@60.0"])
    r.devices[0].mode = uhd; r.control.displaysChanged(); equal(r.row().problem, nil); equal(r.store.choices["CARD"]?.instead, nil)
}
test("C41 another resolution from System Settings, or reading the warning, ends it") {
    let other = HDMIMode(width: 1280, height: 720, pixelWidth: 1280, pixelHeight: 720, refresh: 50)
    let r = Rig(); r.chose("CARD", .v20, uhd); r.lands = hd; r.control.start(); r.devices[0].mode = other; r.control.displaysChanged(); equal(r.store.choices["CARD"]?.mode, other); equal(r.row().problem, nil)
    let c = Rig(); c.chose("CARD", .v20, uhd); c.lands = hd; c.control.start(); c.calls = []; c.control.acceptResolution("CARD"); equal(c.calls, []); equal(c.store.choices["CARD"]?.mode, hd); equal(c.row().problem, nil); check(!c.control.view.badge, "no badge")
    c.control.acceptResolution("TV"); equal(c.store.choices.count, 1)
}
test("C42 a click that loses the resolution says so once and keeps the new one") {
    let r = Rig(); r.control.start(); r.lands = hd; r.control.choose("CARD", .v14)
    equal(r.errors, ["Card now runs at 1920 x 1080 at 60 Hz: 3840 x 2160 at 60 Hz could not be put back. You can choose another resolution in System Settings."]); equal(r.store.choices["CARD"]?.mode, hd); equal(r.row().problem, nil)
}
test("C43 an open alert does not hold back the other device") {
    let r = Rig(); r.control.start(); r.chose("TV", .v20); r.control.showError = { _, _ in r.code = 0; r.control.displaysChanged(); equal(r.changes.last, "ensure TV 2.0") }
    r.code = 9; r.control.choose("CARD", .v20); equal(r.changes.count, 3)
}
test("C44 a failure of a device that was then unplugged leaves the menu") {
    let r = Rig(); r.chose("CARD", .v20); r.code = 8; r.sentence = "Refused"; r.control.start(); check(r.control.view.badge, "badge"); r.devices.removeFirst(); r.control.displaysChanged()
    equal(r.control.view.rows.map(\.id), ["TV"]); check(!r.control.view.badge, "no badge")
}
test("C45 a click after a resolution was lost asks for the user's own, not for the one the Mac put there") {
    let r = Rig(); r.chose("CARD", .v20, uhd); r.lands = hd; r.control.start(); r.lands = nil; r.calls = []; r.control.choose("CARD", .v14); equal(r.changes, ["limit CARD 1.4 --mode 3840x2160/3840x2160@60.0"])
}
test("C46 the version already in use, clicked again, keeps the resolution and its warning") {
    let r = Rig(); r.chose("CARD", .v20, uhd); r.lands = hd; r.control.start(); r.calls = []; r.control.choose("CARD", .v20); equal(r.changes, []); equal(r.store.choices["CARD"]?.mode, uhd); check(r.row().problem != nil, "warning stays")
}
test("C47 a device that cannot be read, or is there twice, offers no version") {
    let r = Rig(); r.devices[0].level = ""; r.devices[0].native = ""; r.devices[1].ambiguous = true; r.control.start(); equal(r.row().options, []); equal(r.row("TV").options, [])
}
test("C48 the order of the devices does not depend on the helper") {
    let r = Rig(); r.devices.reverse(); r.control.start(); equal(r.control.view.rows.map(\.id), ["CARD", "TV"]); r.calls = []; r.control.look(); equal(r.verbs, ["status"])
}
test("C49 after a change the row says switching until the new state is read, with no false warning") {
    let r = Rig(); r.control.start(); r.auto = false; r.control.choose("CARD", .v20); r.release(); r.release(); equal(r.verbs, ["status", "status", "limit", "status"])
    check(r.row().working, "working"); equal(r.row().selected, .v20); equal(r.row().problem, nil); check(!r.control.view.badge, "no badge"); r.drain(); equal(r.row().selected, .v20); check(!r.row().working, "done")
    let a = Rig(); a.chose("CARD", .v20); a.auto = false; a.control.start(); a.release(); equal(a.verbs, ["status", "ensure"]); check(a.row().working, "automatic"); check(!a.control.view.badge, "no badge while it works")
    a.release(); check(a.row().working, "until read"); check(!a.control.view.badge, "no badge"); a.drain(); check(!a.row().working, "done"); check(!a.control.view.badge, "no badge")
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
