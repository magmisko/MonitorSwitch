# Design: Send HDMI 2.0 to a Blackmagic input (1.6)

Anything not proven on hardware is marked **(unverified)**.

## Why

A DeckLink 8K Pro G2 announces HDMI 2.1 in its EDID (HF-VSDB, Max_FRL_Rate 5). A MacBook Pro (M4 Max) connected straight to it trains
an FRL link, and the card then delivers no frame with signal, while macOS shows the display as online. With FRL hidden from the Mac
and the display set to 1920x1080 at 60 Hz, the card captured 600 of 600 frames (2026-12-20). An HDMI 2.0 device such as an ATEM or a
converter does not need this.

## How

- `ddc-bridge hdmi on 1080p50|1080p60` reads the live EDID, clears Max_FRL_Rate and the DSC bytes in the HDMI Forum block, fixes that
  block's checksum, checks the edit again and gives it to macOS as a virtual EDID (`IOAVServiceSetVirtualEDIDMode`, private, found with
  `dlsym`). Then it sets the exact mode for the session and reads it back. Exit 0 means that state was verified.
- **Target:** exactly one external AV service whose live EDID says BMD and exactly one online display with that vendor. Never the
  built-in display or a monitor. No serial number is read out, stored or printed. Refused when no other real display stays lit.
- **In force** means that the live EDID is byte for byte the one injected during this start of the Mac (SHA-256 in `hdmi.json`).
- `hdmi ensure` does nothing while the override is in force: applying it again cuts the picture for about 2.8 s (measured). It also
  leaves alone a display mode that was changed elsewhere. Four applies in 60 s are taken for a loop (exit 13).
- `hdmi reset` gives the Mac the real EDID back. The display may then stay away until the cable is replugged.

## Menu and events (`HDMIControl.swift`)

- The submenu shows when a Blackmagic input is online, the switch is on, or HDMI 2.0 was turned on since the Mac started. Without any of these the app makes no extra helper call.
- While the switch is on the app observes display changes, wakes and the end of a chosen app, and runs `hdmi ensure` then and at launch. Opening the menu reads the state and repairs a loss that sent no notification, but does not repeat a known failure. One helper at a time, at most one waiting. No timer. With the switch off nothing is observed.
- The user chooses apps under "Wait While These Apps Run" (bundle id and name, kept in UserDefaults; no app is built in, and a line in the submenu says so while the list is empty). While one runs, the automatic apply is held back, shown, and made when that app quits. A manual change then asks first, default Cancel, unless nothing would change; it is decided on a state read for that click.
- "Off" makes no private call and says that HDMI 2.0 is still on, once the real state is read.
- A connected input without a display is "dark": the state line says so and **Try Again** runs `hdmi on`, which applies the override again **(unverified on hardware)**.
- The hint keeps `modePending` until the mode is verified, so `ensure` finishes an apply that stopped halfway.
- The icon warns when the switch is on and HDMI 2.0 is not active, or the mode is not the chosen one. With no input connected it warns only when HDMI 2.0 was in use since the Mac started, because the input may then be stuck dark.

## Measured (2026-12-25, MacBook Pro M4 Max, macOS 26.6, DeckLink 8K Pro G2, Desktop Video 16.6)

| Step | Result, counted by the card |
| --- | --- |
| HDMI 2.1, before | 0 of 358 frames with signal |
| `hdmi on 1080p60` | exit 0 in 2.9 s, then 599 of 599 frames, detected 1080p60 |
| `hdmi ensure` and a second `hdmi on` during a capture | 0.05 s each, nothing changed, 1200 of 1200 frames |
| `hdmi on 1080p50` | exit 0 in 0.9 s, then 400 of 400 frames, detected 1080p50 |

macOS sent a screen change notification for every step. The other displays stayed online; whether they blink is **(unverified)**.
Replug, display sleep, system sleep, a restart, mirroring and the return to HDMI 2.1 after "Off" are **(unverified)**.

## Limits

- The override is volatile. MonitorSwitch cannot see whether the card receives a picture.
- 1080p50 and 1080p60 only.
- **Unverified:** other Macs and macOS versions, other Blackmagic HDMI 2.1 devices, hubs and adapters, HDR, audio over HDMI.

## Tests

No hardware needed: `Tests/test_hdmi_edid.py` (E1 to E11, the EDID edit on files) and `Tests/test_hdmi_policy.py` (P1 to P9, the policy on
snapshots). `Tests/test_hdmi_control.py` (C1 to C38) runs the menu logic with a fake helper. Tests and CI never run a real `hdmi on`, `ensure` or `reset`.
