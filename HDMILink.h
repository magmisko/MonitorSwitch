#import <Foundation/Foundation.h>

// Blackmagic HDMI 2.0 support for the ddc-bridge helper. See docs/blackmagic-hdmi.md.
// Verbs: `hdmi status | on FORMAT [--dry-run] | ensure FORMAT | reset | strip IN OUT`; FORMAT is 1080p50 or 1080p60.
// `strip` is file in, file out, no device, no private API. The others use IOAVService calls found with dlsym and take
// `--snapshot FILE --state-dir DIR` in tests (never a private call, never a hint written).
// Exit codes: 0 verified, 2 usage, 3 no target, 6 several targets, 8 refused (not BMD, or no other lit display),
// 9 private call missing or refused, 10 display did not come back, 11 busy, 12 format not offered,
// 13 kept failing (4th apply in 60 s), 14 strip: nothing to change, 15 malformed EDID.

BOOL isHDMIVerb(const char *verb);
int runHDMIVerb(int count, const char **args);
