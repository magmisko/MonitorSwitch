# MonitorSwitch

A small native macOS menu bar app for switching monitor inputs. Every connected monitor has its name, its inputs and its **Controls ▸** (brightness, volume, HDMI version) in one menu, so switching an input is one click.

[**Download for Apple Silicon**](https://github.com/magmisko/MonitorSwitch/releases/latest/download/MonitorSwitch.zip) · [Releases](https://github.com/magmisko/MonitorSwitch/releases) · [Add your monitor](CONTRIBUTING.md)

The official release is signed with Developer ID and notarized by Apple. Requires an Apple Silicon Mac running macOS 14 or later and DDC/CI enabled on the monitor. Several supported monitors can be connected at once; two of the same model cannot be told apart.

## Supported models

| Monitor | Main-menu inputs | Connection tested | Verification |
| --- | --- | --- | --- |
| ASUS ProArt PA329CV | USB-C, DisplayPort, HDMI 1, HDMI 2 | USB-C | USB-C ↔ HDMI 2 switching and the physical picture confirmed. Brightness/volume need live write validation on this model. |
| ASUS ROG Swift OLED PG42UQ | DisplayPort, HDMI 1, HDMI 2, HDMI 3, HDMI 4 | USB-C to DisplayPort | All five input values confirmed in the capabilities reply; active DisplayPort read confirmed. Brightness/volume writes and readbacks verified, with original settings restored. Active HDMI signals have not been checked. |

PG42UQ HDMI 3/4 names follow the [firmware mapping](https://github.com/schlarpc/asus-pg42uq-firmware-re/blob/main/ddc_surface.md#22-vcp-60--input-source-c); the capabilities reply confirms values 83 and 84 but not the printed connector labels. Report any mismatch in an issue.

Other models can be added through a profile contribution. Intel Macs and monitors requiring another transport are not currently supported.

## Use

1. Download the ZIP, unzip it, and drag **MonitorSwitch.app** into **Applications**.
2. Open the app and click its small display icon in the menu bar.
3. Choose an input under the name of the monitor, or open its **Controls ▸** for brightness, volume and the HDMI version. A long menu scrolls.

Percentages update while you drag a slider. The hardware update is sent once when you release it, followed by a readback. Releasing at the original value sends no setting command. The helper repeats the one setting request twice for reliability on these displays; it does not send per-drag writes. Controls the monitor does not answer are disabled. HDR or picture modes may lock brightness; the app reports an unapplied setting instead of changing the picture mode itself.

Choose **Controls ▸ Port Names…** to add labels such as **HDMI 2 (Switch)**. Labels are saved separately for each monitor model. Existing PA329CV labels are preserved when upgrading.

Global shortcuts are **Control + Option + Command + 1–9**, in the order of the menu, across all monitors. They follow the monitors that are connected: PA329CV has 1–4 (USB-C, DisplayPort, HDMI 1, HDMI 2); PG42UQ has 1–5 on its own (DisplayPort, HDMI 1–4) and 5–9 when a PA329CV is connected too.

The checkmark shows the input reported by the monitor, rather than confirming an active video signal. A console must be awake and its dock powered. MonitorSwitch does not send HDMI-CEC wake commands. If switching back fails, use the monitor's physical input button.

## Disconnect Display

For monitors whose profile allows it (PG42UQ), **Controls ▸ Disconnect Display** makes macOS treat the monitor as unplugged. It disappears from Displays, windows move to your other screen, and the monitor loses its signal and goes to standby. **Reconnect Display** brings it back. The same is available to scripts:

```sh
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" disconnect asus-pg42uq
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" reconnect asus-pg42uq
```

- It uses the **private** macOS call `CGSConfigureDisplayEnabled`, looked up at run time and applied for the login session only. Apple may change it; if it is missing the app shows an error and input switching keeps working. The app is not suitable for the Mac App Store.
- Refused while two supported monitors are connected (exit 6), and (exit 8) when no other real, active display would stay lit. The built-in display is never disconnected.
- Verified once, by hand, on a MacBook Pro (M4 Max) with macOS 26.6.2 and a PG42UQ over DisplayPort. Sleep/wake was tested and does **not** bring the display back. Replug, logout and reboot behaviour, other Macs and other macOS versions are **not verified**.
- Sleeping and waking the Mac did not bring the display back in testing; use Reconnect Display. Other Macs or macOS versions may differ, and MonitorSwitch does not re-disconnect a display that returns by itself.

**If the screen stays dark, in this order:** 1. run `ddc-bridge reconnect-all` in Terminal (or choose **Reconnect Displays** in the menu); 2. replug the display cable once; 3. log out or restart.

## HDMI version

Some HDMI devices announce more than they can handle, and the Mac always takes the best version. A DeckLink 8K Pro G2 capture card, for example, gets no picture from a MacBook that uses HDMI 2.1. **Controls ▸** of every connected HDMI device offers **HDMI 2.1**, **HDMI 2.0** and **HDMI 1.4**, up to what the device can do. Choosing one works like using a cable of that version. A device that has no inputs to switch, such as a capture card, is in the menu with its name and Controls only.

- **It switches in both directions without touching the cable**, with an interruption of about 3 seconds, or 10 seconds on the way up to HDMI 2.1. HDMI 2.1 is an offer: when the device and the Mac cannot agree on it, macOS uses HDMI 2.0.
- **Resolution and refresh rate stay in System Settings ▸ Displays.** macOS offers what fits the version. MonitorSwitch remembers what you set there and puts it back if it has to restore the version.
- **The choice is kept for that device.** When it is lost after a replug, a wake or a restart, MonitorSwitch sets it again. It does nothing while the version is in use, so a recording is not interrupted. The app must be running; **Settings ▸ Start at Login** helps with that.
- **Settings ▸ Keep HDMI Unchanged While Running:** add the apps you present or record with (choose an app in the list to remove it). While one of them runs, MonitorSwitch changes nothing on its own and asks before a change you make. The list is empty at first and stays on your Mac.
- When something is wrong, the menu bar icon gets a warning mark and **HDMI Needs Attention…** appears under the device; it says why and offers another try. MonitorSwitch cannot see whether the device receives a picture.
- Another display must be on: MonitorSwitch does not change the only active display, because it could stay dark. Two devices of the same model cannot be told apart, so leave one connected.
- It uses **private** macOS calls (`IOAVServiceSetVirtualEDIDMode` and related), looked up at run time. Apple may change them; if they are missing, only this feature reports an error.
- **Tested** so far: a DeckLink 8K Pro G2 on a MacBook Pro (M4 Max), with development builds: all three versions, both directions, 2160p60 captured without a lost frame. With this card HDMI 2.1 fell back to HDMI 2.0. After one restart, on macOS 27.3.1, the chosen version and resolution were back. Restoring after a replug or sleep, other devices and adapters are **not verified** yet.
- **If the display stays dark, in this order:** 1. choose the version again; 2. replug the HDMI cable; 3. restart the Mac.

For scripts, the same through the helper (exit codes are in [CONTRIBUTING.md](CONTRIBUTING.md)):

```sh
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" hdmi status
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" hdmi limit BMD-0000 2.0   # the id comes from status
```

## Small by design

- Native Swift/AppKit controls; no web runtime or extra runtime dependencies.
- No network requests, telemetry or continuous polling.
- Reads the input and connection state at launch, when opening the main menu, after switching or reconnecting, and when macOS says that a display came or went.
- Reads brightness and volume only when opening Controls or verifying a requested change.
- No Accessibility or Screen Recording permission needed for the global shortcuts.
- Starts at login only if you turn on **Start at Login**.

The app uses Apple's private IOAVService transport, which may change in future macOS releases. Connections, adapters and inactive-input DDC availability affect compatibility.

## Help add monitors

Use **About MonitorSwitch… → Monitor Support…**, or [open a monitor support request](https://github.com/magmisko/MonitorSwitch/issues/new/choose). The issue form asks for the model, connection and verified behavior, without serial numbers.

Profiles live in [`monitors.json`](monitors.json). [CONTRIBUTING.md](CONTRIBUTING.md) explains privacy-safe discovery, adding a JSON profile and testing it. Pull requests run automatic profile validation. A model using ordinary MCCS input/brightness/volume codes usually needs only a profile entry, rather than a UI or transport code change.

## Build from source

Requires Xcode 26 or later (for the app icon) and Python 3 for build-time profile validation. Python is not used by the app.

```sh
python3 -m unittest discover -s Tests
bash build.sh
```

The app is created at `dist/MonitorSwitch.app`. Pass another output directory as the first argument. Local builds are ad hoc signed. Both binaries link against the actual installed SDK; the build verifies their `LC_BUILD_VERSION` values.

For your own signed and notarized distribution, use your own Developer ID identity and stored Keychain profile:

```sh
SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" bash build.sh
NOTARY_PROFILE="your-notary-profile" bash notarize.sh
```

No signing keys, Apple credentials or Keychain profiles are included.

## License and acknowledgements

[MIT License](LICENSE). DDC transport includes modified code from [waydabber/m1ddc](https://github.com/waydabber/m1ddc), also under the MIT License; its license is retained in `Vendor/m1ddc/LICENSE` and bundled in the app.

MonitorSwitch is independent and not affiliated with ASUS, Apple or Nintendo.
