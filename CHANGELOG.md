# Changelog

## 1.6.2

- Redraw the app icon on a calmer slate background. Nothing else changed.

## 1.6.1

- Add an app icon. The menu bar symbol is unchanged.

## 1.6

- New menu: every connected monitor has its name, its inputs and its **Controls ▸**, one below the other. Port Names and Disconnect Display moved into Controls; Start at Login and About into **Settings ▸**.
- Several supported monitors can be connected at once. The shortcuts count through the inputs of all of them. `info` now returns a list (`monitors`).
- Add the **HDMI version** to Controls: HDMI 2.1, 2.0 or 1.4 for each connected HDMI device, as if you used a cable of that version, in both directions and without touching the cable. It helps devices that announce HDMI 2.1 but cannot use it, such as a DeckLink 8K Pro G2 connected straight to a MacBook. Resolutions stay in System Settings. The choice is restored after a display change, a wake and at app start, only when it was lost.
- Add **Keep HDMI Unchanged While Running**: choose the apps that must not be interrupted by an HDMI change.
- Add **Start at Login**.
- Add the helper verbs `hdmi status`, `hdmi limit`, `hdmi ensure` and the file-only `hdmi strip`. `limit` and `ensure` do nothing while the version is in use; a fourth automatic apply within 60 s is refused (exit 13).
- Fix: Disconnect Display no longer counts a Blackmagic capture input as a screen that stays lit (it was possible to leave only the capture card).

## 1.5.1

- Fix: after Disconnect Display, a different supported monitor connected later was reported as "No supported monitor available" until a restart. The monitor that is online is now used; the disconnected one can still be reconnected later.
- Fix: `status` for one monitor no longer deletes the record that another monitor is disconnected.
- Clearer message when a display does not come back because it is not connected to this Mac.

## 1.5

- Add **Disconnect Display** / **Reconnect Display** for profiles with `"disconnect": true` (currently the PG42UQ). macOS then treats the monitor as unplugged and the monitor goes to standby, without unplugging the cable. The change lasts for the login session.
- Add helper commands `status`, `disconnect`, `reconnect` and `reconnect-all` for scripts. Exit 0 means the state was verified; other exit codes are documented in `CONTRIBUTING.md`.
- Refuse to disconnect when no other real, active display would stay lit, and when several supported monitors are present.
- Uses a private macOS call, looked up at run time; if it is missing, only this feature reports an error and input switching is unaffected.
- `info` reports a `connection` field. Fixture tests cover the safety policy without touching a display.

## 1.4

- Keep input selection directly in the main menu; put brightness and volume inside Controls ▸.
- Show slider percentages continuously while dragging and send the hardware update only on release. Do not write unchanged values or overwrite a drag with a delayed read.
- Detect ASUS PA329CV and PG42UQ using a shared monitor catalog; show the appropriate ports and numbered shortcuts.
- Keep custom port labels separate for each model, preserving older PA329CV labels.
- Add privacy-safe model discovery, a monitor request form, contribution instructions, profile validation and CI tests.
- Add a resource-usage test for the real running app, including short-lived helpers and WindowServer observations. Apply the shared MK build/measurement lock when available.
- Add a local secret-scanning commit hook and document the pinned third-party transport.

## 1.3

- Publish the PA329CV app under the MIT License, without a device serial-number restriction.
- Provide a Developer ID signed and Apple-notarized download.

## 1.2

- Translate the complete interface to English and use the name MonitorSwitch.

## 1.1

- Add editable, persistent port labels.

## 1.0

- Add direct PA329CV input switching and global keyboard shortcuts in a native menu bar app.
