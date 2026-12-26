// Behaviour of HDMIControl.swift with a fake helper: no display, no private call. Built and run by test_hdmi_control.py.
import Foundation

let player = HDMIWaitApp(bundleID: "com.example.player", name: "Player"), recorder = HDMIWaitApp(bundleID: "com.example.recorder", name: "Recorder")

final class Rig {
    var calls: [[String]] = [], waiting: [(Int32, String) -> Void] = []
    var asked: [[String]] = [], errors: [String] = [], told: [String] = [], observing: [Bool] = []
    var live: [HDMIWaitApp] = [], answer = true, online = true, hint = false, auto = true
    var code: Int32 = 0, sentence = "", state = Rig.frl()
    var onSucceeds = true
    let store = MemoryStore()
    lazy var control: HDMIControl = {
        let c = HDMIControl(store: store)
        c.run = { [unowned self] args, done in
            calls.append(args)
            if auto { answerCall(args, done) } else { waiting.append { _, _ in self.answerCall(args, done) } }
        }
        c.displayOnline = { [unowned self] in online }
        c.hintExists = { [unowned self] in hint }
        c.isRunning = { [unowned self] id in live.contains { $0.bundleID == id } }
        c.confirm = { [unowned self] apps in asked.append(apps); return answer }
        c.showError = { [unowned self] _, text in errors.append(text) }
        c.tellOff = { [unowned self] in told.append("off") }
        c.observe = { [unowned self] on in observing.append(on) }
        return c
    }()
    func answerCall(_ args: [String], _ done: (Int32, String) -> Void) {
        if args[1] == "status" { done(0, state); return }
        if code != 0 { done(code, sentence); return }
        if onSucceeds, !state.contains("\"inForce\":true") || args[1] == "on" { state = Rig.inForce(args[2] == "1080p50" ? 50 : 60) }
        done(0, "{}")
    }
    func release() { let w = waiting; waiting = []; for f in w { f(0, "") } }
    var verbs: [String] { calls.map { $0[1] } }

    static func json(_ present: Bool, _ applied: Bool, _ frl: String, _ inForce: Bool, _ mode: String, _ formats: String = "\"1080p50\",\"1080p60\"", input: Bool = true) -> String {
        "{\"applied\":\(applied),\"displayID\":2,\"formats\":[\(formats)],\"input\":\(input),\"frl\":\(frl),\"inForce\":\(inForce),\"mode\":\(mode),\"present\":\(present)}"
    }
    static func mode(_ w: Int, _ h: Int, _ hz: Double, _ pw: Int? = nil, _ ph: Int? = nil) -> String {
        "{\"width\":\(w),\"height\":\(h),\"pixelWidth\":\(pw ?? w),\"pixelHeight\":\(ph ?? h),\"refresh\":\(hz)}"
    }
    static func frl(applied: Bool = false) -> String { json(true, applied, "5", false, mode(3840, 2160, 60, 7680, 4320)) }
    static func inForce(_ hz: Double, _ h: Int = 1080) -> String { json(true, true, "0", true, mode(1920, h, hz)) }
    static func hdmi20() -> String { json(true, false, "0", false, mode(1920, 1080, 50)) }
    static func absent(applied: Bool, input: Bool = false) -> String { json(false, applied, "null", false, "null", "", input: input) }
}
final class MemoryStore: HDMIStore { var wish = false; var format = HDMIFormat.p60; var waitApps = [player, recorder] }

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) { if !ok { failures += 1; print("FAIL line \(line): \(what)") } }
func equal<T: Equatable>(_ a: T, _ b: T, line: Int = #line) { check(a == b, "\(a) != \(b)", line: line) }
func test(_ name: String, _ body: () -> Void) { let before = failures; body(); print(failures == before ? "ok   \(name)" : "BAD  \(name)") }

test("C1 nothing at all without a Blackmagic display") {
    let r = Rig(); r.online = false
    r.control.start(); r.control.refresh(); r.control.displaysChanged()
    equal(r.calls, []); equal(r.observing, [false]); check(!r.control.view.visible, "hidden"); check(!r.control.view.badge, "no badge")
}
test("C2 off with a Blackmagic display: status only, never a change") {
    let r = Rig(); r.control.start(); r.control.refresh(); r.control.displaysChanged()
    equal(r.verbs, ["status"]); equal(r.control.view.line, "Off · Mac uses HDMI 2.1"); check(r.control.view.visible, "visible"); check(!r.control.view.badge, "no badge")
}
test("C3 turning on applies, stores the wish, observes, reads the state back") {
    let r = Rig(); r.control.refresh(); r.control.turnOn()
    equal(r.calls.map { $0.joined(separator: " ") }, ["hdmi status", "hdmi status", "hdmi on 1080p60", "hdmi status"])
    check(r.store.wish, "wish"); equal(r.observing.last, true)
    equal(r.control.view.line, "On · HDMI 2.0 · 1920 x 1080 at 60 Hz"); check(!r.control.view.badge, "no badge"); equal(r.asked.count, 0)
}
test("C4 launch with the switch on runs ensure once") {
    let r = Rig(); r.store.wish = true; r.control.start()
    equal(r.verbs, ["ensure", "status"]); equal(r.observing, [true])
}
test("C5 a burst of events is one running helper and at most one queued") {
    let r = Rig(); r.store.wish = true; r.auto = false; r.control.start()
    for _ in 0..<8 { r.control.displaysChanged() }
    equal(r.verbs, ["ensure"])
    while !r.waiting.isEmpty { r.release() }
    equal(r.verbs.filter { $0 == "ensure" }.count, 2)
}
test("C6 a chosen app: a manual change asks, Cancel changes nothing") {
    let r = Rig(); r.live = [recorder]; r.answer = false; r.control.refresh(); r.control.turnOn()
    equal(r.asked, [["Recorder"]]); check(!r.verbs.contains("on"), "no change"); check(!r.store.wish, "wish stays off")
    r.store.wish = true; r.control.choose(.p50); equal(r.store.format, .p60); check(!r.verbs.contains("on"), "no change")
}
test("C7 a chosen app: no question when nothing would change") {
    let r = Rig(); r.live = [recorder]; r.state = Rig.inForce(60); r.control.refresh(); r.control.turnOn()
    equal(r.asked.count, 0); check(r.store.wish, "wish")
}
test("C8 the automatic apply is skipped while Player runs, and it shows") {
    let r = Rig(); r.store.wish = true; r.live = [player]; r.control.start()
    equal(r.verbs, ["status"]); equal(r.control.view.line, "Not active · waiting while Player is running"); check(r.control.view.badge, "badge")
    r.live = []; r.control.appQuit(player.bundleID); check(r.verbs.contains("ensure"), "applied after it quit"); check(!r.control.view.badge, "badge gone")
}
test("C9 Player running with the override in force: no skip, no badge") {
    let r = Rig(); r.store.wish = true; r.live = [player]; r.state = Rig.inForce(60); r.control.start()
    equal(r.verbs, ["status"]); check(!r.control.view.badge, "no badge"); check(r.control.view.line.hasPrefix("On"), r.control.view.line)
}
test("C10 every chosen app holds back the automatic apply, an app that is not chosen never does") {
    let r = Rig(); r.store.wish = true; r.live = [recorder]; r.control.start(); equal(r.verbs, ["status"]); equal(r.asked.count, 0)
    let other = Rig(); other.store.waitApps = []; other.store.wish = true; other.live = [player, recorder]; other.control.start()
    equal(other.verbs, ["ensure", "status"]); other.state = Rig.frl(); other.control.turnOn(); equal(other.asked.count, 0)
}
test("C11 off makes no change call, stops observing and says what stays") {
    let r = Rig(); r.control.refresh(); r.control.turnOn(); r.calls = []; r.control.turnOff()
    equal(r.verbs, ["status"]); check(!r.store.wish, "wish off"); equal(r.observing.last, false); equal(r.told, ["off"])
    equal(r.control.view.line, "Off · HDMI 2.0 still on"); check(!r.control.view.badge, "no badge")
    r.calls = []; r.control.displaysChanged(); equal(r.calls, [])
}
test("C12 off while an event waits cancels it") {
    let r = Rig(); r.store.wish = true; r.auto = false; r.control.start(); r.control.displaysChanged(); r.control.turnOff()
    while !r.waiting.isEmpty { r.release() }
    equal(r.verbs.filter { $0 != "status" }, ["ensure"])
}
test("C13 a manual failure shows the helper's sentence and keeps the wish visible") {
    let r = Rig(); r.control.refresh(); r.code = 10; r.sentence = "The Blackmagic input did not come back."; r.state = Rig.absent(applied: true); r.control.turnOn()
    equal(r.errors, [r.sentence]); check(r.store.wish, "wish"); check(r.control.view.badge, "badge"); equal(r.control.view.line, "Not active · The Blackmagic input did not come back.")
}
test("C14 an automatic failure never opens an alert, it shows in the menu and the icon") {
    let r = Rig(); r.store.wish = true; r.code = 13; r.sentence = "HDMI 2.0 could not be kept on. Replug the HDMI cable."; r.control.start()
    equal(r.errors, []); check(r.control.view.badge, "badge"); equal(r.control.view.line, "Not active · " + r.sentence); check(r.control.view.canRetry, "retry offered")
}
test("C15 a format the Mac does not offer goes back to the old one") {
    let r = Rig(); r.control.refresh(); r.control.turnOn(); r.code = 12; r.sentence = "The Mac does not offer 1080p50 for this input."; r.control.choose(.p50)
    equal(r.store.format, .p60); equal(r.errors.count, 1); check(r.control.view.line.hasPrefix("On"), r.control.view.line)
}
test("C16 a format chosen while off is only stored") {
    let r = Rig(); r.control.refresh(); r.calls = []; r.control.choose(.p50); equal(r.store.format, .p50); equal(r.calls, []); equal(r.asked.count, 0)
}
test("C17 a mode changed elsewhere is shown, not fought") {
    let r = Rig(); r.store.wish = true; r.state = Rig.inForce(60, 1200); r.onSucceeds = false; r.control.start()
    equal(r.control.view.line, "On · HDMI 2.0 · 1920 x 1200 at 60 Hz, not 1080p60"); check(r.control.view.badge, "badge"); check(r.control.view.canRetry, "retry offered")
}
test("C18 a device without HDMI 2.1 needs nothing") {
    let r = Rig(); r.store.wish = true; r.state = Rig.hdmi20(); r.onSucceeds = false; r.control.start()
    equal(r.control.view.line, "Not needed, already HDMI 2.0 · 1920 x 1080 at 50 Hz, not 1080p60"); check(!r.control.view.badge, "no badge")
}
test("C19 switch on, no Blackmagic input: no badge until it was used since the Mac started") {
    let r = Rig(); r.store.wish = true; r.online = false; r.code = 3; r.sentence = "No Blackmagic HDMI input is online."; r.state = Rig.absent(applied: false); r.control.start()
    equal(r.control.view.line, "Not active · Blackmagic input not detected"); check(!r.control.view.badge, "no badge"); check(r.control.view.visible, "visible")
    r.state = Rig.absent(applied: true); r.control.displaysChanged(); check(r.control.view.badge, "badge")
}
test("C20 an unreadable state is said, not hidden") {
    let r = Rig(); r.state = "nonsense"; r.control.refresh(); equal(r.control.view.line, "HDMI state unavailable")
    r.store.wish = true; r.control.refresh(); check(r.control.view.badge, "badge")
}
test("C21 a manual change during a running helper is not lost") {
    let r = Rig(); r.auto = false; r.control.refresh(); r.control.turnOn()
    while !r.waiting.isEmpty { r.release() }
    equal(r.verbs, ["status", "status", "on", "status"])
}
test("C22 a hint of this start keeps the menu when the input is gone") {
    let r = Rig(); r.online = false; r.hint = true; r.state = Rig.absent(applied: true); r.control.refresh()
    check(r.control.view.visible, "visible"); equal(r.control.view.line, "Off · Blackmagic input not detected")
}
test("C23 only offered formats are listed while HDMI 2.0 is on") {
    let r = Rig(); r.state = Rig.json(true, true, "0", true, Rig.mode(1920, 1080, 60), "\"1080p60\""); r.control.refresh()
    equal(r.control.view.formats, [.p60])
}
test("C24 a format change with a chosen app and a yes goes through") {
    let r = Rig(); r.control.refresh(); r.control.turnOn(); r.live = [player, recorder]; r.control.choose(.p50)
    equal(r.asked, [["Player", "Recorder"]]); equal(r.calls.filter { $0[1] == "on" }.last ?? [], ["hdmi", "on", "1080p50"]); equal(r.control.view.line, "On · HDMI 2.0 · 1920 x 1080 at 50 Hz")
}
test("C25 the question is decided on a state read for that click, not on an old one") {
    let r = Rig(); r.state = Rig.inForce(60); r.control.refresh()
    r.state = Rig.frl(applied: true); r.live = [player]; r.answer = false; r.control.turnOn()  // the cable was replugged since
    equal(r.asked, [["Player"]]); check(!r.verbs.contains("on"), "no change")
}
test("C26 a dark input offers Try Again, and it is applied") {
    let r = Rig(); r.store.wish = true; r.state = Rig.absent(applied: true, input: true); r.code = 3; r.sentence = "x"; r.control.start()
    equal(r.control.view.line, "Not active · the Blackmagic input is dark"); check(r.control.view.badge, "badge"); check(r.control.view.canRetry, "retry")
    r.code = 0; r.control.turnOn(); check(r.verbs.contains("on"), "applied"); check(!r.control.view.badge, "no badge")
}
test("C27 a chosen app quitting always checks again, also after an unreadable state") {
    let r = Rig(); r.store.wish = true; r.live = [player]; r.state = "nonsense"; r.control.start()
    r.live = []; r.state = Rig.frl(); r.control.appQuit(player.bundleID); check(r.verbs.contains("ensure"), "ensure")
}
test("C28 off during an automatic apply: said after it, from the real state") {
    let r = Rig(); r.store.wish = true; r.auto = false; r.control.start(); r.control.turnOff(); equal(r.told, [])
    while !r.waiting.isEmpty { r.release() }
    equal(r.told, ["off"]); check(!r.store.wish, "stays off")
}
test("C29 off during a manual on that fails: the error only") {
    let r = Rig(); r.auto = false; r.control.turnOn(); r.release(); equal(r.verbs, ["status", "on"]); r.control.turnOff()
    r.code = 10; r.sentence = "gone"; r.state = Rig.absent(applied: true); while !r.waiting.isEmpty { r.release() }
    equal(r.errors, ["gone"]); equal(r.told, []); check(!r.store.wish, "stays off")
}
test("C30 off before the change of a click has begun cancels it") {
    let r = Rig(); r.auto = false; r.control.turnOn(); r.control.turnOff(); while !r.waiting.isEmpty { r.release() }
    check(!r.verbs.contains("on"), "no change"); check(!r.store.wish, "off")
}
test("C31 opening the menu repairs a loss that sent no notification") {
    let r = Rig(); r.store.wish = true; r.control.start(); r.state = Rig.frl(applied: true); r.calls = []; r.control.refresh()
    equal(r.verbs, ["status", "ensure", "status"]); check(!r.control.view.badge, "no badge")
    r.code = 13; r.sentence = "Replug"; r.state = Rig.frl(applied: true); r.control.refresh(); r.calls = []; r.control.refresh()
    equal(r.verbs, ["status"])  // a known failure is not repeated by opening the menu
}
test("C32 a format picked for a device that is already HDMI 2.0 asks when it changes the mode") {
    let r = Rig(); r.state = Rig.hdmi20(); r.live = [recorder]; r.answer = false; r.control.turnOn(); equal(r.asked.count, 1)
    r.store.format = .p50; r.control.turnOn(); equal(r.asked.count, 1)
}
test("C33 a hint of this start shows the menu before the state is read") {
    let r = Rig(); r.online = false; r.hint = true; check(r.control.view.visible, "visible")
}
test("C34 adding apps: sorted by name, each once, shown in the view") {
    let r = Rig(); r.store.waitApps = []; check(r.control.view.waitApps.isEmpty, "empty at first")
    r.control.addWaitApps([recorder, player, player]); r.control.addWaitApps([HDMIWaitApp(bundleID: player.bundleID, name: "Renamed")])
    equal(r.store.waitApps, [player, recorder]); equal(r.control.view.waitApps, [player, recorder]); equal(r.calls, [])
}
test("C35 removing the app that held the apply back applies now") {
    let r = Rig(); r.store.wish = true; r.live = [player]; r.control.start(); equal(r.verbs, ["status"])
    r.control.removeWaitApp(player.bundleID); equal(r.store.waitApps, [recorder]); check(r.verbs.contains("ensure"), "applied"); check(!r.control.view.badge, "no badge")
}
test("C36 changing the list makes no helper call when nothing waits") {
    let r = Rig(); r.control.removeWaitApp(player.bundleID); equal(r.calls, [])
    r.store.wish = true; r.control.start(); r.calls = []; r.control.removeWaitApp(recorder.bundleID); equal(r.calls, [])
}
test("C37 only a chosen app that quits starts a check") {
    let r = Rig(); r.store.wish = true; r.control.start(); r.calls = []
    r.control.appQuit("com.example.other"); r.control.appQuit(nil); equal(r.calls, [])
    r.control.appQuit(recorder.bundleID); equal(r.verbs, ["ensure", "status"])
}
test("C38 changing the list redraws the menu") {
    let r = Rig(); var redraws = 0; r.control.changed = { redraws += 1 }
    r.control.removeWaitApp(player.bundleID); equal(redraws, 1); r.control.addWaitApps([player]); equal(redraws, 2)
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
