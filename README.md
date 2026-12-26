# MonitorSwitch

A small native macOS menu bar app for switching monitor inputs. Inputs stay one click away in the main menu. **Controls ▸** keeps brightness and volume out of the way until you need them.

[**Download for Apple Silicon**](https://github.com/magmisko/MonitorSwitch/releases/latest/download/MonitorSwitch.zip) · [Releases](https://github.com/magmisko/MonitorSwitch/releases) · [Add your monitor](CONTRIBUTING.md)

The official release is signed with Developer ID and notarized by Apple. Requires an Apple Silicon Mac running macOS 14 or later and DDC/CI enabled on the monitor. One supported external monitor at a time.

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
3. Choose an input directly, or open **Controls ▸** for brightness and volume.

Percentages update while you drag a slider. The hardware update is sent once when you release it, followed by a readback. Releasing at the original value sends no setting command. The helper repeats the one setting request twice for reliability on these displays; it does not send per-drag writes. Controls the monitor does not answer are disabled. HDR or picture modes may lock brightness; the app reports an unapplied setting instead of changing the picture mode itself.

Choose **Port Names…** to add labels such as **HDMI 2 (Switch)**. Labels are saved separately for each monitor model. Existing PA329CV labels are preserved when upgrading.

Global shortcuts are **Control + Option + Command + 1–9**, in the displayed port order. PA329CV keeps its original four assignments: USB-C, DisplayPort, HDMI 1, HDMI 2. PG42UQ uses DisplayPort followed by HDMI 1–4.

The checkmark shows the input reported by the monitor, rather than confirming an active video signal. A console must be awake and its dock powered. MonitorSwitch does not send HDMI-CEC wake commands. If switching back fails, use the monitor's physical input button.

## Disconnect Display

For monitors whose profile allows it (PG42UQ), **Disconnect Display** makes macOS treat the monitor as unplugged. It disappears from Displays, windows move to your other screen, and the monitor loses its signal and goes to standby. **Reconnect Display** brings it back. The same is available to scripts:

```sh
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" disconnect asus-pg42uq
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" reconnect asus-pg42uq
```

- It uses the **private** macOS call `CGSConfigureDisplayEnabled`, looked up at run time and applied for the login session only. Apple may change it; if it is missing the app shows an error and input switching keeps working. The app is not suitable for the Mac App Store.
- Refused (exit 8) when no other real, active display would stay lit. The built-in display is never disconnected.
- Verified once, by hand, on a MacBook Pro (M4 Max) with macOS 26.6.2 and a PG42UQ over DisplayPort. Sleep/wake was tested and does **not** bring the display back. Replug, logout and reboot behaviour, other Macs and other macOS versions are **not verified**.
- Sleeping and waking the Mac did not bring the display back in testing; use Reconnect Display. Other Macs or macOS versions may differ, and MonitorSwitch does not re-disconnect a display that returns by itself.

**If the screen stays dark, in this order:** 1. run `ddc-bridge reconnect-all` in Terminal (or choose **Reconnect Displays** in the menu); 2. replug the display cable once; 3. log out or restart.

## Blackmagic HDMI input

A MacBook that feeds a Blackmagic DeckLink 8K Pro G2 over HDMI may agree on an HDMI 2.1 link that the card cannot capture: the Mac shows the display, the card gets no picture. **Blackmagic HDMI ▸ Send HDMI 2.0 to Blackmagic** hides HDMI 2.1 from the Mac for that one input and sets 1080p50 or 1080p60. The submenu appears only when a Blackmagic input is connected, the switch is on, or HDMI 2.0 was turned on since the Mac started. One Blackmagic input at a time is supported.

- **While the switch is on**, MonitorSwitch checks the input after a display change, after a wake, when the app starts and when you open the menu, and turns HDMI 2.0 on again if it was lost. It does nothing while HDMI 2.0 works, so a recording is not interrupted. The app must be running; **Start at Login** is in the menu.
- **The state line shows what the Mac reports.** When the switch is on but HDMI 2.0 is not, the menu bar icon gets a warning mark and **Try Again** appears. MonitorSwitch cannot see whether the card receives a picture.
- **A change interrupts a recording** from that input for about 3 seconds. Under **Wait While These Apps Run**, add the apps you present or record with (choose an app in the list to remove it). While one of them runs, the automatic check waits and MonitorSwitch asks before a change you make. The list is empty at first and stays on your Mac.
- **Turning it off** changes nothing on the link: HDMI 2.0 stays on for now. Replugging the cable or restarting the Mac should end it.
- It uses **private** macOS calls (`IOAVServiceSetVirtualEDIDMode` and related), looked up at run time. Apple may change them; if they are missing, only this feature reports an error. Only the display whose own EDID says Blackmagic is touched, never the built-in display or a monitor.
- **If the input stays dark, in this order:** 1. **Try Again** in the submenu; 2. replug the HDMI cable once; 3. restart the Mac.

For scripts, the same through the helper (exit codes are in [CONTRIBUTING.md](CONTRIBUTING.md)):

```sh
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" hdmi status
"/Applications/MonitorSwitch.app/Contents/Resources/ddc-bridge" hdmi on 1080p60
```

## Small by design

- Native Swift/AppKit controls; no web runtime or extra runtime dependencies.
- No network requests, telemetry or continuous polling.
- Reads the input and connection state at launch, when opening the main menu and after switching or reconnecting.
- Reads brightness and volume only when opening Controls or verifying a requested change.
- No Accessibility or Screen Recording permission needed for the global shortcuts.
- Starts at login only if you turn on **Start at Login**.

The app uses Apple's private IOAVService transport, which may change in future macOS releases. Connections, adapters and inactive-input DDC availability affect compatibility.

## Help add monitors

Use **About MonitorSwitch… → Monitor Support…**, or [open a monitor support request](https://github.com/magmisko/MonitorSwitch/issues/new/choose). The issue form asks for the model, connection and verified behavior, without serial numbers.

Profiles live in [`monitors.json`](monitors.json). [CONTRIBUTING.md](CONTRIBUTING.md) explains privacy-safe discovery, adding a JSON profile and testing it. Pull requests run automatic profile validation. A model using ordinary MCCS input/brightness/volume codes usually needs only a profile entry, rather than a UI or transport code change.

## Build from source

Requires Xcode or its Command Line Tools and Python 3 for build-time profile validation. Python is not used by the app.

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
