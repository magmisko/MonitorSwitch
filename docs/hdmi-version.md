# Design: HDMI version for every HDMI output (1.6)

Anything not proven on hardware is marked **(unverified)**.

## Why

Two HDMI devices agree on the best mode both announce, and the Mac has no setting to choose a lower one. A DeckLink 8K Pro G2 announces
HDMI 2.1 (Max_FRL_Rate 5), a MacBook Pro (M4 Max) connected straight to it trains an HDMI 2.1 link, and the card then delivers no frame
with signal, while macOS shows the display as online. With HDMI 2.1 hidden from the Mac the card captured 600 of 600 frames (2026-12-20).
The same choice can help any receiver, switcher or capture device that announces more than it handles.

The model is a cable of another version: the user picks **HDMI 2.1**, **2.0** or **1.4** for a device, up to what it can do, and macOS then offers
the resolutions that fit. The resolution itself stays in System Settings.

## How

- `ddc-bridge hdmi limit ID 2.1|2.0|1.4` takes the device's own EDID, hides what is above the version in the HDMI Forum block, fixes that block's
  checksum, checks the edit again and gives it to macOS as a virtual EDID (`IOAVServiceSetVirtualEDIDMode`, private, found with `dlsym`).
  HDMI 2.0 hides Max_FRL_Rate and DSC. HDMI 1.4 also hides the TMDS clock above 340 MHz with its SCDC and scrambling flags; it keeps the
  4:2:0 formats, so the Mac may still offer 2160p60 in 4:2:0, which fits the HDMI 1.4 clock.
- **Which devices:** external AV services that macOS itself reports as HDMI (`Transport` / `Downstream` of the framebuffer). The EDID cannot
  tell: a PG42UQ on DisplayPort has an HDMI block too. Never the built-in display. The id is manufacturer and product (`BMD-0000`); two devices of
  one model are shown and refused. No serial number is stored or printed.
- **Refused** when no other real display stays lit, because the limited one could stay dark.
- **Both directions.** The target is made from the device's own EDID; at the best version it is that EDID, byte for byte. It is given to macOS as a
  virtual EDID as well. Taking the virtual EDID away instead (mode 0) left the display dark until a replug (measured), so nothing does that.
- **2.1 is an offer, not a guarantee.** macOS then trains the link; when that fails it falls back to an HDMI 2.0 link on its own. The app cannot see which one it got.
- **The device's own EDID** cannot be read while a virtual one is in use, so `hdmi.json` keeps the few bytes that were changed (`undo`), never the whole EDID,
  which could hold a serial number. The live EDID counts as ours only when it is byte for byte the one injected during this start of the Mac (SHA-256).
  While a change is under way the record of the EDID before it is kept too (`previous`): macOS may not take the new one. A record that does not fit is not used: the device then seems to offer only the current version, until a replug shows its own EDID again.
- `limit` and `ensure` do nothing when macOS already uses the target: applying again cuts the picture for about 2.8 s (measured).
- **Resolution:** the app remembers the last one the user had with the limit. After an apply the helper puts it back (`--mode`) if macOS chose another one and the
  limited link offers it. Without a remembered one, or when it is not offered, the Mac's choice stays. The one exception is a Blackmagic input: its
  preferred mode is 1920x1200, which no card captures, so a mode that is not a video format becomes 1080p60. A resolution that could not be put back is
  said (`modeRestored: false`): after a click in an alert, after an automatic restore in the row under the device and the icon. The app keeps it and tries again after
  the next loss, until the user sets another resolution or reads the message.
- The public mode list leaves out 3840x2160 with one pixel per point (measured), so the helper falls back to the window server's own list
  (`CGSGetDisplayModeDescriptionOfLength`, `CGSConfigureDisplayMode`, through `dlsym`). Setting a mode that way is **(unverified on hardware)**.
- Four automatic applies for one device in 60 s are taken for a loop (exit 13). A click is never refused for that. An apply that stopped halfway (`modePending`) is finished by the next `ensure`.

## Menu and events (`HDMIControl.swift`)

- One flat menu. For every monitor: its name, its inputs, its **Controls ▸**; then the next one. A device without DDC (a capture input) has its name and Controls only.
  The versions are in Controls, with the one macOS was given checked, not the stored choice. A monitor that is connected over HDMI and has a profile is one section, not two (matched by manufacturer and product).
- Nothing is explained in gray rows. When something is wrong, **HDMI Needs Attention…** appears under the device; it opens an alert with the reason and **Try Again**.
- State is read at launch, when the menu opens, after a change and when a display came or went (the system says so, nothing is polled), only while an external display is online or a limit was set before (`hdmi.json`). While a version below 2.1 is chosen the app also observes display
  changes, wakes and the end of a chosen app, reads the state then (also with no display online: an input may be dark), and runs `hdmi ensure` only for a device that lost its version. One helper at a time. No timer.
  Without a choice nothing is restored or changed.
- Under an open menu no row moves or disappears; a changed list is built when the menu closes.
- Opening the menu repairs a loss that sent no notification, but does not repeat a known failure. `--print-menu` never starts a change.
- The user chooses apps under "Keep HDMI Unchanged While Running" (no app is built in). While one runs, the automatic change is held back, shown, and made when that app quits.
  A manual change then asks first; the choice is stored only after the yes. It is decided on a state read for that click.
  A dark input has no picture to interrupt, so it does not ask. After a failure the new choice stays, with the reason and another try.
- A connected device without a display is "dark". It is never touched automatically; choosing a version or **Try Again** applies it again **(unverified on hardware)**.
- The icon warns only when a chosen version is not in use on a connected device, or a device did not come back after a change. An unplugged device warns about nothing, except one that went away during a change: it looks the same as one that did not come back, so it stays until the next try.

## Measured (MacBook Pro M4 Max, macOS 26.6 unless noted, DeckLink 8K Pro G2, Desktop Video 16.6)

Frames are counted by the card at 10-bit YUV, in the display mode the Mac reported.

| Step | Result |
| --- | --- |
| HDMI 2.1 trained after plugging the cable in (2026-12-20) | FRL rate 5, 0 of 358 frames with signal |
| HDMI 2.0 at 1080p60 / 1080p50 | 599 of 599 / 400 of 400 frames |
| The same request again during a capture | 0.05 s, nothing changed, 1200 of 1200 frames |
| 2160p60 with 2.0 / 1.4 chosen (2026-12-26) | 359 of 359 / 359 of 359 frames |
| 2160p50 with 2.0 chosen | 299 of 299 frames |
| Down (2.1 to 2.0 or 1.4, 2.0 to 1.4) or 1.4 to 2.0, without a replug | 2.2 to 3.5 s, every time |
| Up to 2.1 without a replug, helper | 9.4 to 10.3 s, 5 of 5, with the resolution put back |
| Link after the way up to 2.1 | FRL rate 0: the training of the 2.1 link failed (an explicit retrain ends with an error after 7 s) and macOS fell back; 359 of 359 frames at 2160p60 |
| Restart with 2.0 chosen, macOS 27.3.1 (2026-12-28), once | 2.0 and 2160p60 restored at app start in 4.1 s; read from the state, no frames counted |

One earlier attempt to go up with a test tool stayed dark for the 12 s it watched; choosing 2.0 brought the display back in 2 s. It was not seen again in 12 further attempts.

**(Unverified):** a real 2.1 link after the way up, on a device that can hold one; any device other than the DeckLink; adapters and hubs; replug, display sleep, system
sleep, mirroring, HDR, audio; whether the other displays blink; other Macs and macOS versions.

## Limits

- The limit is volatile and MonitorSwitch must run to restore it. It cannot see whether the device receives a picture.
- The id is the product, not the unit. Devices that share a product code share one choice; Blackmagic inputs may all be `BMD-0000` **(unverified)**.
- An unplugged device is not in the menu, so its choice can be changed only when it is connected again.
- Interlaced modes are not told apart from progressive ones. macOS offered none on the tested Mac.
- With an adapter or hub the limit applies to what the Mac sees; the adapter may train its own link to the device.
- The checked version is what macOS was given, not a measurement of the link.

## Tests

No hardware needed: `Tests/test_hdmi_edid.py` (the EDID edit on files), `Tests/test_hdmi_policy.py` (the policy on snapshots) and
`Tests/test_hdmi_control.py` (the menu logic with a fake helper). Tests and CI never run a real `hdmi limit` or `ensure`.
