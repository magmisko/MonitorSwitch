# MonitorSwitch

Small native macOS menu bar app. Swift/AppKit UI; a short-lived Objective-C helper performs DDC input reads and writes. No network use in the app, no continuous monitor polling, no additional runtime dependencies.

## Build and release

- `bash build.sh` writes `dist/MonitorSwitch.app`. An alternative output directory is the first argument.
- For distribution set `SIGNING_IDENTITY` to a Developer ID Application identity before building, then run `bash notarize.sh`. `NOTARY_PROFILE` selects an existing Keychain profile. Never put credentials in the repository.
- Both binaries must link against the current actual SDK. The build checks `LC_BUILD_VERSION`; do not remove this check.
- The app icon is `Resources/AppIcon.icon`; `scripts/make-icon.swift` draws its layers. `build.sh` compiles it and fails when it is missing.
- Keep the app native and small: standard menu items, standard AppKit controls, no web runtime.
- After changing settings UI verify the window actually opens. Add views to a common hierarchy before activating constraints. Set window position before showing it, and disable restoration when managing placement.

## Device and validation

- Profiles in monitors.json support ASUS PA329CV (AUS, 12846) and PG42UQ (AUS, 17120) on Apple Silicon. New ordinary MCCS models belong in that catalog, with verification evidence, rather than hardcoded UI or transport branches. Never hardcode an individual monitor serial number. A command names the profile and goes to that monitor only. Fail without sending a command when two monitors of that model are connected. Validate contributions with scripts/validate_profiles.py and the Tests suite.
- PA329CV inputs: USB-C 19, DisplayPort 15, HDMI 1 17, HDMI 2 18. PG42UQ inputs: DP 15, HDMI 1/2 17/18, HDMI 3/4 83/84 (confirmed in live capabilities). Never reuse a port mapping across models without evidence.
- A DDC write must be repeated twice with a delay on this unit. Validate read replies and checksums. Serialize requests. Preserve bounds on subprocess duration.
- USB-C ↔ HDMI 2 was tested in both directions and the user confirmed the Nintendo image. Do not claim the signal is present merely from the input register. DisplayPort and HDMI 1 have no active-source validation yet.
- Do not change brightness as part of an input-switch test. Dedicated brightness/volume tests may make one small bounded change, validate readback, and must restore the original value. PG42UQ brightness 50→49→50 and volume 19→18→19 passed. PA329CV brightness/volume still need live write validation. Never send power, firmware, factory-reset or unknown VCP writes. Restore the original input after any automated input test.
- Port aliases live in UserDefaults under sk.mk.InputSwitch. Port Names… stores them in portAliasesByModel keyed by stable profile id. Preserve legacy portAliases as the PA329CV fallback; never copy its labels onto another model.
- Under an open menu never move or rebuild rows: a click could land on another monitor. One flat menu: for every monitor its name in the normal label color, its inputs directly below, then its Controls ▸, then the next monitor. Never put a monitor into a submenu and never add gray explanation rows; a problem is one row that opens an alert. A device without DDC (a capture input) has its name and Controls only. Brightness, volume and HDMI versions stay in Controls ▸. Read brightness and volume only when opening that submenu. Percent labels update continuously while dragging; commit one DDC write transaction only after mouse tracking ends. Do not add polling, debounce timers, per-drag hardware writes or extra runtime dependencies.
- Vendored m1ddc transport remains under its MIT license. Keep the license in source and app resources.

## Display disconnect

- `disconnect`, `reconnect` and `reconnect-all` use the private `CGSConfigureDisplayEnabled` via `dlsym` (never a link-time reference), inside `CGBeginDisplayConfiguration`/`CGCompleteDisplayConfiguration` with `kCGConfigureForSession`. Exit 0 means the online list was verified. Do not replace the policy checks (other real active display remains, built-in never, one supported monitor) or the boot-session hint.
- Agents and CI never run a real disconnect or reconnect; the owner tests on hardware. Policy tests use `--snapshot` fixtures only. Keep the design and its measurements in `docs/display-disconnect-plan.md`.
- The app does not poll or re-disconnect. A display change makes it read the state again; it changes something on its own only while an HDMI version below 2.1 is chosen, and only to restore it (see below). Sleep/wake does not restore a disconnected display (measured 2026-12-06); rescue order: menu Reconnect Display / `reconnect-all`, replug the cable once, log out or restart. Menu state is read at launch, on menu open, after a command and when the screen parameters change (an event, not polling; read only). Helper display verbs get a 25 s timeout in `Bridge.run`, HDMI changes 35 s (longer than the helper's own deadline).

## HDMI version

- Design and limits: `docs/hdmi-version.md`. The helper part is `HDMILink.m`; when the helper runs and what the menu says is `HDMIControl.swift` (no AppKit, tested with a fake helper).
- Only external devices that macOS reports as HDMI, never by the EDID alone. All private calls through `dlsym`. Agents and CI never run a real `hdmi limit` or `ensure`; they use snapshots, `--dry-run` and `hdmi strip`.
- The app sets a limit, not a resolution. Resolutions belong to System Settings; the only one set is the user's last, after a loss (and 1080p60 on a Blackmagic input that would start at 1920x1200).
- `hdmi ensure` and `hdmi limit` must stay a no-op while the version is in use: applying it again cuts a running recording for about 3 s. An automatic failure never opens an alert; it shows in the row under the device and in the icon. `ensure` never touches a dark input.
- The "Keep HDMI Unchanged While Running" list comes only from the user: never name an app in the code, tests or docs.
- The way up gives macOS the device's own EDID as a virtual one. Never take the virtual EDID away (mode 0): the display stays dark until a replug (measured).
- `InputSwitch --print-menu` prints the current menu as text without the screen; it only reads state.

## Local release checks

- Use the shared MK Locks tool when available for builds, tests and measurements. Build with background priority and one local project build at a time. Never stop the owner's running app; ask them to quit it when the final tested update is ready to install.
- Resource tests use scripts/measure_usage.py on the actual process. See PERFORMANCE.md for UI states, physical-memory accounting, WindowServer context and budgets. UI tests stay on the built-in display with the owner's agreement. Keep raw measurements and state limitations in Tests/Results.
- Keep release-facing changes in CHANGELOG.md. Use Developer ID for releases; notarize substantial/public releases rather than each debug tweak.
- Keep the local .githooks/pre-commit secret scanner enabled. Before pushing run gitleaks git --log-opts="origin/main..HEAD" --redact and scan any staged additions. No credentials or serial numbers in public reports.
