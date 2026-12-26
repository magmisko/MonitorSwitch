# Vendored code

## m1ddc IOAVService transport

- Source: https://github.com/waydabber/m1ddc
- Pinned commit: `7339ceebb03f691b1eaeb8471dca301d215d19c8`
- License: MIT, retained in `Vendor/m1ddc/LICENSE` and app resources.
- Included files are the upstream registry transport and its headers. The app's bounded feature reads/writes are implemented separately in DDCBridge.m.
- No third-party runtime package is installed or fetched by the app.

| File | SHA-256 |
| --- | --- |
| `LICENSE` | `b01d3d1de4baa142bb3746588e70814d04eae071d104f8aff580f88e30bb4547` |
| `ioregistry.h` | `10a4833144b6168afa978f8ac63da30fe6dc67df24d881f22cb58f8a6e2b5ad2` |
| `ioregistry.m` | `39bbc789169aa1d7132bfc3da6005f8e5aeb41052195992181e7c61addcfe0a8` |
| `utils.h` | `fcd87a2495f5bb7ca1d86253e3bab7ee1758f939c079106bf81c8bcaf6599b64` |

## Reference only (nothing copied)

Read for the names and argument order of Apple's private IOAVService calls and for the idea of a virtual EDID. No code from them is in this repository. Read each LICENSE again before any line is ever copied.

- https://github.com/debakarr/edid-override (MIT)
- https://github.com/kdotc2/mac-edid-override (MIT)
- https://github.com/zmk5566/SafeDisplay (MIT)
- Linux `drivers/gpu/drm/drm_edid.c`, only for the field positions of the HDMI Forum VSDB / SCDB (`hf_scds[7] & 0xF0`, `hf_scds[11..13]`); facts, no code.
