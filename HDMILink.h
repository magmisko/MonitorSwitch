#import <Foundation/Foundation.h>

// HDMI mode of every HDMI output for the ddc-bridge helper. See docs/hdmi-mode.md.
// Verbs: `hdmi status | limit ID LEVEL | ensure ID LEVEL | reset ID | strip IN OUT [LEVEL]`; LEVEL is 2.0 or 1.4, ID comes from status.
// `strip` is file in, file out, no device, no private API. The others use IOAVService calls found with dlsym and take
// `--snapshot FILE --state-dir DIR` in tests (never a private call, never a hint written).
// Exit codes: 0 verified, 2 usage, 3 not connected or dark, 6 two devices of one model, 8 refused (no other lit display),
// 9 private call missing or refused, 10 display did not come back, 11 busy, 13 kept failing (4th apply in 60 s),
// 14 nothing to change, 15 malformed EDID.

BOOL isHDMIVerb(const char *verb);
int runHDMIVerb(int count, const char **args);
