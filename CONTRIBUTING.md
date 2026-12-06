# Add your monitor

Monitor support lives in [`monitors.json`](monitors.json). You can [request a profile](https://github.com/magmisko/MonitorSwitch/issues/new/choose) with hardware details, or submit a pull request that adds a tested profile. You do not need to change Swift or Objective-C code for an ordinary MCCS monitor.

## Discover the model without sharing a serial number

With MonitorSwitch installed, run:

```sh
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" list
```

This prints external display names, manufacturer IDs and product IDs, without serial numbers. Include your Mac architecture, macOS version, connection type and any adapters. Enable DDC/CI in the monitor's own menu first.

## Add a profile

Copy an entry in `monitors.json`. Use a stable unique `id`, the manufacturer and decimal product ID returned by discovery, a human-readable name, and the monitor's actual input codes. The order of `ports` determines the numbered keyboard shortcuts (up to nine).

Start with `"controls": []`. Add `brightness` and/or `volume` only when their standard MCCS features (0x10 and 0x62) work on the model. Do not invent arbitrary control names; the helper deliberately supports only input selection and those two bounded controls.

Record exactly what was tested in `verification`. Distinguish a capability advertisement, a readable register, a successful write/readback, and a confirmed physical picture. A register read alone does not prove that a port has a signal or that a write will work.

Input mappings vary. For example, PA329CV uses 19 for USB-C, while PG42UQ uses 83 and 84 for HDMI 3 and HDMI 4. Do not assume standard assignments fit a different model.

## Software disconnect (optional)

Add `"disconnect": true` (a real boolean) only for a model where disconnect and reconnect were tested on hardware, and describe the evidence in `verification`. It is not an ordinary MCCS feature: it uses a private macOS call. Never set it speculatively.

Helper commands (output is one JSON line; exit 0 is a verified state):

```sh
ddc-bridge status PROFILE [--is connected|disconnected|absent]   # exit 0 or 1 with --is
ddc-bridge disconnect PROFILE [--dry-run]
ddc-bridge reconnect PROFILE
ddc-bridge reconnect-all
```

| Exit | Meaning |
| --- | --- |
| 0 | State reached and verified |
| 2 | Usage, bad catalog, or profile without `disconnect` |
| 3 | That monitor is neither online nor known as disconnected |
| 6 | Several supported monitors |
| 8 | Refused for safety (no other real active display would remain, or built-in display) |
| 9 | Private call missing or returned an error |
| 10 | Call accepted but the state was not reached in time |
| 11 | Another display change is in progress |

`Tests/test_display_policy.py` runs the helper on JSON display snapshots in `Tests/fixtures/` (`--snapshot FILE --state-dir DIR`, test only, never calls the private API). Never run a real `disconnect` or `reconnect` in tests or CI.

## Validate and test

```sh
python3 scripts/validate_profiles.py
python3 -m unittest discover -s Tests
bash build.sh
```

The validator uses only Python's standard library. The app itself has no Python or third-party runtime dependency.

Use the built helper's `info` command for a read-only check. When testing an input change, plan a return path through the physical input button or a timed restore. Test one small brightness/volume change at a time and restore the original value. Do not test firmware, power-off, factory reset, EEPROM or unknown vendor commands.

The app currently supports one profiled external display at a time and Apple Silicon IOAVService transport. A model needing a different protocol or transport needs a code change and additional review, rather than just a JSON entry.

Please include the connection used, tested inputs, return-switch behavior, and any HDR or picture-mode restrictions in your pull request. Never include signing keys, account credentials or individual monitor serial numbers.

## Development checks

Install gitleaks and optionally enable the shared commit hook with `git config core.hooksPath .githooks`. The hook blocks staged secrets. Before pushing, run `gitleaks git --log-opts="origin/main..HEAD" --redact`.

See [PERFORMANCE.md](PERFORMANCE.md) for testing the real running app with visible, hidden and closed UI. Local build scripts use the MK build lock when installed and keep compiler work at background priority.
