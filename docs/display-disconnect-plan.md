# Plan: software Disconnect / Reconnect Display (MonitorSwitch 1.5)

Status: PLAN ONLY, 2026-12-06. Nothing built, run or measured for this plan. Needs the owner's go before any code.
Anything not proven on the owner's hardware is marked **(unverified)**.

## Why

A PG42UQ that is switched off but cabled stays Online for macOS, so night screen tests put windows on a dark panel.
Measured 2026-12-06: `ddc-bridge set asus-pg42uq input 83` succeeded, yet `system_profiler SPDisplaysDataType` still
listed it Online at 3, 6 and 10 s. DDC cannot remove a display from macOS; a DDC power write would not either and is
forbidden by AGENTS.md. Goal: macOS treats the monitor as unplugged, the monitor loses signal and goes to standby,
from a menu item and from a command a script can call.

## 1. Mechanism

```c
CGBeginDisplayConfiguration(&cfg);
CGSConfigureDisplayEnabled(cfg, displayID, false);      // private; true = reconnect
CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
```

- **Symbol exists here:** static export list on this Mac (MacBook Pro M4 Max, macOS 26.6.2 / 25G83): CoreGraphics
  re-exports `CGSConfigureDisplayEnabled` -> SkyLight `SLSConfigureDisplayEnabled`; `CGSGetDisplayList` likewise.
  That it *works* for the PG42UQ on this Mac is **(unverified)** until step 1 below.
- **Who uses it** (all inside Begin/Complete):
  [displayplacer](https://github.com/jakehilborn/displayplacer/blob/master/src/DisplayPlacer.c) (`.permanently`),
  [MacDisplayTool](https://github.com/laosb/MacDisplayTool) (`.permanently`),
  [clamOpen](https://github.com/Attiv/clamOpen) (`dlsym`, `.forSession`; tested by its author on macOS 26.5.1 Intel only).
  Closed source, same feature: BetterDisplay (Apple Silicon, macOS 13+; its
  [guide](https://betterdisplay.pro/guide/interface-reference/settings/displays/overview/connections/) says compatible
  displays enter standby) and [Lunar](https://github.com/alin23/Lunar) (arm64, macOS 13+; the call itself is not in
  its public source). Whether BetterDisplay uses this exact call on Apple Silicon is **(unverified)**.
- **Reports on Apple Silicon:** disable works and the display vanishes from the online list and System Information
  (M2, [displayplacer #109](https://github.com/jakehilborn/displayplacer/issues/109)). Re-enable through the *online
  list* is impossible (it is no longer there), but re-enable with the **raw remembered ID** works: M1 on 14.8.7,
  M4 mini, M4 Air; mixed on M3 Air ([#137](https://github.com/jakehilborn/displayplacer/issues/137),
  [PR #155](https://github.com/jakehilborn/displayplacer/pull/155)). No public report for macOS 26 on Apple Silicon found.
- **Finding it again:** keep the `CGDirectDisplayID` from before the disconnect. It is a small per-session integer;
  community tools sweep 1-10, displayplacer documents that it changes with the port, BetterDisplay
  ([#5685](https://github.com/waydabber/BetterDisplay/issues/5685)) had to handle an uncertain ID after restart.
  So: a hint valid for one boot session, never an identity. Reconnect order: (1) hinted ID, (2) IDs from
  `CGSGetDisplayList` that are not online (clamOpen says it lists disabled displays; **(unverified)** on Apple
  Silicon), (3) bounded sweep 1-32 minus online IDs. The display UUID is not stored (may derive from the serial).
- **Online vs active:** on Intel a disabled display stays online but inactive; on Apple Silicon it leaves
  `CGGetOnlineDisplayList` as well. Success criterion here is the stronger one: absent from the **online** list.
- **Option:** `kCGConfigureForSession`, so logout/reboot restores it
  ([Apple](https://developer.apple.com/documentation/coregraphics/cgconfigureoption)); that this holds for the
  private flag on Apple Silicon is **(unverified)**. Not `.permanently`: one displayplacer user was still dark after a reboot.
- **Lookup:** `dlsym(RTLD_DEFAULT, ...)`, never a link-time `extern`. A macOS without the symbol must cost only
  this feature, not the launch of `ddc-bridge` and with it input switching.

## 2. Failure and rescue

| Event while disconnected | Expected | Proof |
| --- | --- | --- |
| App or helper crashes / is quit | Nothing changes: the state lives in WindowServer, the helper is short-lived. Any later `reconnect` works without stored state. | L6 |
| Mac sleeps and wakes | **Measured (L7a, 2026-12-06): full sleep and wake does NOT bring the display back**; `reconnect` was needed. MonitorSwitch does not re-disconnect (no observers, no polling); the caller holds `caffeinate` and re-checks. Display-only sleep: **(unverified)** | L4 |
| Logout / reboot | Display returns (ForSession). **(unverified)** | L7c/d, owner's choice |
| Cable unplug / replug | Usually returns, possibly with a new ID; some reports needed another port. **(unverified)** | L7b |
| PG42UQ is the main display | Menu bar and windows move to another display as on a real unplug; on reconnect macOS restores its saved arrangement **(unverified)**. Output reports `wasMain`; main/origin are compared after reconnect and a mismatch is printed, not silently accepted. | L5 |
| It is the only external display | Allowed only if another real display stays active (built-in with lid open). See open question 2. | F2 |
| No other real active display would remain (clamshell, desktop Mac, only a mirror of it, only AirPlay/Sidecar/stand-in) | **Refused**, exit 8, no call made. | F3, F4, F11 |
| Target is the built-in display | Refused (never in the catalog; guarded anyway). | F12 |

Rescue without the menu app, in the order the owner uses them (built-in and A6PLUS stay lit, so a screen is always there):
1. Terminal: `/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge reconnect-all`
2. Replug the DisplayPort cable once (a rescue, not a nightly habit).
3. Log out or restart.
(Sleep and wake was step 2 in the plan; measured L7a: it does not restore the display, so it is removed.)
Last resort seen in reports: `sudo killall -HUP WindowServer` (ends the session). Each of 1-3 is tried in L7.

## 3. Impact on the app

- **`DDCBridge.m` (helper) gets all of it**; `main.swift` stays UI only. New verbs beside `list | info | controls | set`.
  Matching stays manufacturer + productID from `monitors.json`: the profile maps to a `CGDirectDisplayID` by
  `CGDisplayVendorNumber` (EDID id of `AUS` = 1715) and `CGDisplayModelNumber` (17120). Never the serial.
- **Ambiguous rule:** two supported displays online -> exit 6, no command. `disconnect` also counts a soft-disconnected one.
  `info` does not since 1.5.1: the hinted monitor may no longer be connected, so the one that is online wins (F15 to F18).
  Only `reconnect` / `reconnect-all` stay allowed then: they are the way out and touch only displays that are not online.
- **`monitors.json`:** optional `"disconnect": true` per profile, schema stays 1. Set for PG42UQ only after L1-L7,
  with the evidence in `verification`. PA329CV (USB-C) stays without it. `validate_profiles.py` accepts only a real boolean.
- **State hint:** `~/Library/Application Support/MonitorSwitch/disconnected.json` (profile id, display ID, boot
  session id, time). Written before the call, deleted on reconnect or when stale. A hint, not the truth: every command
  reads the live display list first. A `flock` beside it serializes menu and script (busy -> exit 11).
- **`info`:** when the hint says disconnected and the profile is not online, returns
  `{"profile":..,"model":..,"input":null,"connection":"disconnected"}` without touching DDC.
- **`main.swift`:** `MonitorProfile.disconnect: Bool?`, `MonitorInfo.connection: String?`. `rebuildMenu()` must also
  rebuild when the connection state changes, not only when the profile id does (line 210 today). `Bridge.run`
  gets a timeout parameter (5 s today kills a reconnect; display verbs get 25 s) and a matching message.
- **Menu:** connected: ports | Controls > | **Disconnect Display** | Port Names... Disconnected: title
  "PG42UQ · disconnected", one item **Reconnect Display**, ports and Controls hidden, the 1-9 hotkeys unregistered.
  "No supported monitor available": one item **Reconnect Displays** (`reconnect-all`), which covers a lost hint.
  No new shortcut, no setting, no confirmation dialog, no auto-reconnect on quit.
- **Flags:** `--diagnose` prints the extended `info`, exit codes unchanged. `--settings` unchanged.
- **Performance:** no timer, no polling, no reconfiguration observer in the app. State is read at launch, on menu
  open and after a command, as today. The helper waits for the change on a reconfiguration callback with a deadline.

## 4. CLI (the helper; path as in CONTRIBUTING.md)

```
ddc-bridge status PROFILE [--is connected|disconnected|absent]
ddc-bridge disconnect PROFILE [--dry-run]
ddc-bridge reconnect PROFILE
ddc-bridge reconnect-all
```

- stdout: one JSON line, e.g. `{"changed":true,"displayID":3,"profile":"asus-pg42uq","state":"disconnected","wasMain":true}`.
  Errors: one sentence on stderr. `status` makes no DDC traffic and no private call; with `--is` it exits 0 or 1.
- **Idempotent:** `disconnect` on an already disconnected display and `reconnect` on an online one exit 0 with `"changed":false`.
- **Exit 0 is a verified state**, not "command sent": the helper returns only after the display left (or joined)
  the online list. Deadlines: disconnect 10 s, reconnect 20 s (monitor wakes from standby; **(unverified)** numbers,
  set from L2/L5). The helper always exits within deadline + 1 s.

| Exit | Meaning |
| --- | --- |
| 0 | State reached and verified |
| 2 | Usage, bad catalog, or profile without `disconnect` |
| 3 | That monitor is neither online nor known as disconnected (same code as today) |
| 6 | Several supported monitors (same as today) |
| 8 | Refused for safety (section 2) |
| 9 | Private call missing or returned an error |
| 10 | Call accepted but the state was not reached in time |
| 11 | Another display change is in progress |

Caller contract (MK Studio night script, its own change in its own repo): inside its `mklock measure`, never while an
app is live; `disconnect` (0 or 3 = go on, anything else = stop before the probes); set the `trap` that runs
`reconnect PROFILE || reconnect-all`; then check independently that `system_profiler SPDisplaysDataType` no longer
names the monitor; check again at the end, and grade the screen probes UNGRADED if it came back mid-run. A `trap`
does not run on SIGKILL: the morning fix is then the menu's Reconnect Display.

## 5. Proof

**Fail first, no hardware** (`Tests/test_display_policy.py` runs the built helper with `--dry-run` on JSON display
snapshots in `Tests/fixtures/`; the private call is never reached): F1 built-in + PG42UQ main + A6PLUS -> allow,
`wasMain`; F2 built-in + PG42UQ -> allow; F3 PG42UQ alone -> 8; F4 only its mirror remains -> 8; F5 two supported
-> 6; F6 none -> 3; F7 hint + not online -> `disconnect` no-op, `reconnect` candidates in order; F8 hint from another
boot -> ignored and removed; F9 online + stale hint -> no-op, hint removed; F10 wrong profile id -> 3; F11 only a
virtual display remains -> 8; F12 built-in as target -> 8; F13 `AUS` -> 1715. Mutants that must turn them red: drop
the remaining-display check (F3, F4, F11), ignore the boot id (F8), drop the ambiguity check (F5).
`Tests/test_profiles.py`: `"disconnect": "yes"` and `1` rejected. CI gains a macOS job that builds ad hoc and runs these.

**Live, owner present, on his word, under `mklock measure`, no app live, `caffeinate -d`, on the Developer ID
candidate in `dist/` (not installed):** L1 `status`, `disconnect --dry-run`. L2 `disconnect`: exit 0, time, gone from
`system_profiler` at 3/6/10 s, owner confirms standby. L3 repeat -> `changed:false`. L4 10 min idle and one
`pmset displaysleepnow` + wake: still gone? L5 `reconnect`: time, main display, windows, arrangement, DDC `info`
reads input 15. L6 disconnect, delete the hint, `reconnect` from a fresh process. L7 rescue a) sleep/wake b) one
replug c) logout d) reboot (c/d on the owner's choice). L8 menu path by hand; a mutant build with a misspelled symbol
must show the alert (exit 9), proving no silent failure. L9 the five PERFORMANCE.md states, still pending from 1.4.

**Evidence:** `Tests/Results/1.5-disconnect.md`: exact build (version, commit, cdhash), Mac, macOS build, cable,
per step the command, exit code, JSON, seconds, online IDs with vendor/model, the owner's observation. No serials:
`system_profiler` output is reduced to name + Online. Raw logs in `$TMPDIR`, deleted after.

**Stays unverified after this:** PA329CV and any USB-C or HDMI link, M1-M3 Macs, macOS 14/15/27, a full 8 h night
(the first real one is the test), coexistence with BetterDisplay/Lunar, and any of L7 that was skipped.

## 6. Order of work

1. Owner's go on this plan and the open questions.
2. **Spike first:** a throwaway script in `$TMPDIR` runs L2, L5, L6 and L7a with the owner present. If disconnect
   or reconnect fails on this Mac, stop: no feature (fallbacks: BetterDisplay's CLI in the night script, or the
   probes pin their windows to the A6PLUS).
3. Fixtures and tests, red first. 4. Helper verbs. 5. Menu and `Bridge.run`. 6. README (new private API, verified
   models and macOS versions, rescue list), AGENTS.md, CONTRIBUTING.md, CHANGELOG 1.5.
7. `bash build.sh` (MK Locks, background priority), tests, live L1-L9 on the signed candidate.
8. **1.4 first:** `build/release/MonitorSwitch.app` is the 1.4 Developer ID build, stapled (checked 2026-12-06,
   same signing time as the installed one). Zip it with `ditto`, publish GitHub release `v1.4` at `f15cffb`.
   That zip is also the rollback: confirm it opens before touching `/Applications`.
9. 1.5: version 1.5 / build 6 in `build.sh`, `SIGNING_IDENTITY` build, `notarize.sh`, staple, `spctl`.
   Owner quits the running app himself; install; `--diagnose`; one disconnect/reconnect on the installed build.
10. `gitleaks git --log-opts="origin/main..HEAD" --redact`, push, tag `v1.5`, GitHub release with zip and SHA-256.

## 7. Risks

- **Private API in a public app:** fine outside the App Store. Notarization does not review API use, the app already
  ships private IOAVService, BetterDisplay and Lunar ship this feature notarized. No entitlement or permission
  prompt is expected **(unverified)**. Never Mac App Store.
- **Future macOS:** symbol gone -> exit 9 and an alert, input switching unaffected. Symbol present but inert ->
  exit 10 from the verified wait. L1-L5 are rerun on each major macOS before the README claims it.
- **No silent failure:** every non-zero exit reaches `showError` with the helper's sentence; a refusal says why;
  a failed reconnect names the next rescue step.
- **A public user ends up dark:** the remaining-display refusal, ForSession, `reconnect-all`, replug.
- **Display returns by itself mid-night:** not fought by the app; the caller's end check catches it.
- **Sweep in `reconnect`** may also enable a display another tool disabled; only reached when the hint fails.

## Open questions for the owner

1. Go for the spike (screen goes dark for minutes), and when?
2. May the only external display be disconnected when the built-in stays lit, or must one external always remain?
3. L7: also test logout and reboot, or accept them as unverified?
4. Publish 1.4 on GitHub first (recommended), or go straight from 1.3 to 1.5?
5. `"disconnect": true` per verified profile (recommended), or offer it for every profiled monitor?
6. Ship in public 1.5, or keep CLI-only / unlisted until a few real nights have passed?

## Spike result (2026-12-06, owner present, under `mklock measure`, `caffeinate -d -i`)

Mac: MacBook Pro M4 Max, macOS 26.6.2 (25G83). Displays: PG42UQ (CG id 5, vendor 1715, model 17120, main),
built-in (id 1), A6PLUS (id 3). Throwaway C tool in `$TMPDIR`: `dlsym` of `CGSConfigureDisplayEnabled`, inside
`CGBeginDisplayConfiguration` / `CGCompleteDisplayConfiguration(.., kCGConfigureForSession)`; refuses when no other
active non-mirror display remains. Two disconnect cycles in total, no more (owner's wish: spare the monitor).

| Step | Result |
| --- | --- |
| L2 disconnect id 5 | call 0, complete 0; gone from `CGGetOnlineDisplayList` after **0.4 s**; `system_profiler` without PG42UQ at 3, 6, 10 s; built-in became main |
| L5 reconnect by remembered id 5 | back after **0.65 s**, main again, DDC `info` reads input 15 |
| L6 reconnect from a fresh process, no id | sweep 1-32 minus online ids: `enable` accepted **only for id 5** (all others returned an error), back after **1.49 s**, main again |

Confirmed: the call works for the PG42UQ on this Mac; the vendor number of `AUS` is 1715; the sweep touches only the
disabled display. Answers open question "does `CGSGetDisplayList` matter": not needed, the sweep is enough.
Still unverified: monitor standby (owner's eye), replug, logout, reboot.
