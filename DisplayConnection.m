#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include "DisplayConnection.h"

DisplayOptions gDisplayOptions;

enum { ExitUsage = 2, ExitNone = 3, ExitAmbiguous = 6, ExitRefused = 8, ExitNoCall = 9, ExitTimeout = 10, ExitBusy = 11 };
#define kMaxDisplayID 32
static const unsigned kBlackmagicVendor = 2468; // EDID manufacturer BMD
static const int kDisconnectDeadline = 10, kReconnectDeadline = 20;

BOOL isDisplayVerb(const char *verb) {
    return !strcmp(verb, "status") || !strcmp(verb, "disconnect") || !strcmp(verb, "reconnect") || !strcmp(verb, "reconnect-all");
}

#pragma mark - Small helpers

static int fail(int code, NSString *message) { fprintf(stderr, "%s\n", message.UTF8String); return code; }

static void printLine(NSDictionary *object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:nil];
    fwrite(data.bytes, 1, data.length, stdout); putchar('\n'); fflush(stdout);
}

static BOOL flag(NSDictionary *d, NSString *key, BOOL fallback) {
    id v = d[key];
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : fallback;
}
static unsigned number(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v isKindOfClass:[NSNumber class]] ? [v unsignedIntValue] : 0;
}

// EDID manufacturer id ("AUS") -> the vendor number CoreGraphics reports (1715).
static unsigned vendorNumber(NSString *manufacturer) {
    if (![manufacturer isKindOfClass:[NSString class]] || manufacturer.length != 3) return 0;
    unsigned value = 0;
    for (int i = 0; i < 3; i++) {
        unichar c = [manufacturer characterAtIndex:i];
        if (c < 'A' || c > 'Z') return 0;
        value = (value << 5) | (c - '@');
    }
    return value;
}

static BOOL matches(NSDictionary *display, NSDictionary *profile) {
    unsigned vendor = vendorNumber(profile[@"manufacturer"]);
    return vendor && number(display, @"vendor") == vendor && number(display, @"model") == [profile[@"productID"] unsignedIntValue];
}

static NSDictionary *onlineDisplay(NSArray *displays, NSDictionary *profile) {
    for (NSDictionary *d in displays) if (matches(d, profile)) return d;
    return nil;
}

static NSDictionary *profileNamed(NSArray *profiles, const char *name) {
    for (NSDictionary *p in profiles) if ([p[@"id"] isEqual:@(name)]) return p;
    return nil;
}

#pragma mark - Display snapshot (live or fixture)

static NSString *currentBootID(void) {
    char buffer[64] = {0}; size_t size = sizeof(buffer);
    if (sysctlbyname("kern.bootsessionuuid", buffer, &size, NULL, 0) == 0) return @(buffer);
    return @"unknown";
}

static NSArray *liveDisplays(void) {
    CGDirectDisplayID ids[kMaxDisplayID]; uint32_t count = 0;
    if (CGGetOnlineDisplayList(kMaxDisplayID, ids, &count) != kCGErrorSuccess) count = 0;
    NSMutableArray *displays = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID id = ids[i];
        unsigned vendor = CGDisplayVendorNumber(id), model = CGDisplayModelNumber(id);
        BOOL builtin = CGDisplayIsBuiltin(id);
        // A virtual or stand-in display (AirPlay, Sidecar, dummy) has no real identity or size; never count it as a screen left lit.
        BOOL virtualDisplay = !builtin && (vendor == 0xFFFFFFFFu || model == 0xFFFFFFFFu || CGDisplayScreenSize(id).width <= 0);
        [displays addObject:@{@"id": @(id), @"vendor": @(vendor), @"model": @(model), @"builtin": @(builtin),
                              @"active": @((BOOL)CGDisplayIsActive(id)), @"main": @((BOOL)CGDisplayIsMain(id)),
                              @"mirrorOf": @(CGDisplayMirrorsDisplay(id)), @"virtual": @(virtualDisplay)}];
    }
    return displays;
}

static NSArray *snapshotDisplays(NSString **bootID) {
    *bootID = currentBootID();
    if (!gDisplayOptions.snapshotPath) return liveDisplays();
    NSData *data = [NSData dataWithContentsOfFile:@(gDisplayOptions.snapshotPath)];
    NSDictionary *root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![root isKindOfClass:[NSDictionary class]] || ![root[@"displays"] isKindOfClass:[NSArray class]]) return nil;
    if ([root[@"bootId"] isKindOfClass:[NSString class]]) *bootID = root[@"bootId"];
    return root[@"displays"];
}

#pragma mark - Hint file and lock

static NSString *stateDirectory(void) {
    if (gDisplayOptions.stateDir) return @(gDisplayOptions.stateDir);
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MonitorSwitch"];
}
static NSString *hintPath(void) { return [stateDirectory() stringByAppendingPathComponent:@"disconnected.json"]; }

static void removeHint(void) { unlink(hintPath().fileSystemRepresentation); }

static void writeHint(NSString *profile, unsigned displayID, NSString *bootID, BOOL wasMain) {
    NSDictionary *hint = @{@"profile": profile, @"displayID": @(displayID), @"bootId": bootID, @"wasMain": @(wasMain),
                           @"time": @((long long)time(NULL))};
    NSData *data = [NSJSONSerialization dataWithJSONObject:hint options:NSJSONWritingSortedKeys error:nil];
    [data writeToFile:hintPath() atomically:YES];
}

static BOOL hintIsFor(NSDictionary *hint, NSDictionary *profile) { return hint && [hint[@"profile"] isEqual:profile[@"id"]]; }

// A hint is valid only inside the boot session that wrote it. A stale one is removed when `cleanup` is set.
static NSDictionary *loadHint(NSString *bootID, BOOL cleanup) {
    NSData *data = [NSData dataWithContentsOfFile:hintPath()];
    if (!data) return nil;
    NSDictionary *hint = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    BOOL valid = [hint isKindOfClass:[NSDictionary class]] && [hint[@"profile"] isKindOfClass:[NSString class]] &&
        [hint[@"displayID"] isKindOfClass:[NSNumber class]] && [hint[@"bootId"] isEqual:bootID];
    if (!valid) { if (cleanup) removeHint(); return nil; }
    return hint;
}

static int lockDescriptor = -1;
static BOOL acquireLock(void) {
    NSString *dir = stateDirectory();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    lockDescriptor = open([dir stringByAppendingPathComponent:@"disconnected.lock"].fileSystemRepresentation, O_CREAT | O_RDWR, 0600);
    return lockDescriptor >= 0 && flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0;
}

#pragma mark - Private call, watchdog, waiting

typedef CGError (*ConfigureDisplayEnabled)(CGDisplayConfigRef, CGDirectDisplayID, bool);
enum { SymbolMissing = -1000 };

// dlsym, never a link-time reference: a macOS without the symbol costs only this feature.
static int setEnabled(CGDirectDisplayID display, BOOL enable) {
    ConfigureDisplayEnabled call = (ConfigureDisplayEnabled)dlsym(RTLD_DEFAULT, "CGSConfigureDisplayEnabled");
    if (!call) return SymbolMissing;
    CGDisplayConfigRef config = NULL;
    CGError error = CGBeginDisplayConfiguration(&config);
    if (error != kCGErrorSuccess) return error;
    error = call(config, display, enable);
    if (error != kCGErrorSuccess) { CGCancelDisplayConfiguration(config); return error; }
    return CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
}

static void *watchdog(void *argument) {
    sleep((unsigned)(intptr_t)argument);
    fprintf(stderr, "The display change did not finish in time.\n");
    _exit(ExitTimeout);
    return NULL;
}
// The helper always exits within deadline + 1 s, even when a CoreGraphics call hangs.
static void startWatchdog(int deadline) {
    pthread_t thread;
    if (pthread_create(&thread, NULL, watchdog, (void *)(intptr_t)(deadline + 1)) == 0) pthread_detach(thread);
}

static BOOL waitUntil(BOOL (^done)(NSArray *), double seconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    do {
        if (done(liveDisplays())) return YES;
        usleep(50000);
    } while ([end timeIntervalSinceNow] > 0);
    return done(liveDisplays());
}

static NSString *noCallMessage(int code) {
    return code == SymbolMissing ? @"This macOS does not provide the display connection call. Input switching is unaffected."
                                 : [NSString stringWithFormat:@"macOS refused the display change (error %d).", code];
}

#pragma mark - Policy

// Supported displays that count for the one-at-a-time rule: online ones plus the one the hint says is soft-disconnected.
static NSUInteger supportedCount(NSArray *profiles, NSArray *displays, NSDictionary *hint) {
    NSUInteger count = 0;
    for (NSDictionary *d in displays) for (NSDictionary *p in profiles) if (matches(d, p)) { count++; break; }
    NSDictionary *hinted = hint ? profileNamed(profiles, [hint[@"profile"] UTF8String]) : nil;
    if (hinted && !onlineDisplay(displays, hinted)) count++;
    return count;
}

// Screens that would stay lit: real, active, and not just a mirror of the target.
static NSArray *remainingDisplays(NSArray *displays, NSDictionary *target) {
    NSMutableArray *remaining = [NSMutableArray array];
    for (NSDictionary *d in displays) {
        if ([d[@"id"] isEqual:target[@"id"]]) continue;
        if (!flag(d, @"active", YES) || flag(d, @"virtual", NO)) continue;
        if (number(d, @"mirrorOf") == number(target, @"id")) continue;
        if (number(d, @"vendor") == kBlackmagicVendor && !flag(d, @"builtin", NO)) continue; // a capture input is not a screen left lit
        [remaining addObject:d[@"id"]];
    }
    return remaining;
}

static NSArray *candidates(NSArray *displays, NSDictionary *hint) {
    NSMutableSet *online = [NSMutableSet set];
    for (NSDictionary *d in displays) [online addObject:d[@"id"]];
    NSMutableArray *list = [NSMutableArray array];
    NSNumber *first = hint[@"displayID"];
    if (first && ![online containsObject:first]) [list addObject:first];
    for (int i = 1; i <= kMaxDisplayID; i++) if (![online containsObject:@(i)] && ![first isEqual:@(i)]) [list addObject:@(i)];
    return list;
}

#pragma mark - Shared with HDMILink.m

NSArray *displaysLive(void) { return liveDisplays(); }
NSArray *displaysSnapshot(NSString **bootID) { return snapshotDisplays(bootID); }
NSArray *displaysRemaining(NSArray *displays, NSDictionary *target) { return remainingDisplays(displays, target); }
NSString *displayStateDirectory(void) { return stateDirectory(); }
BOOL displayAcquireLock(void) { return acquireLock(); }
void displayStartWatchdog(int deadline) { startWatchdog(deadline); }
BOOL displayWaitUntil(BOOL (^done)(NSArray *), double seconds) { return waitUntil(done, seconds); }

#pragma mark - Verbs

static NSDictionary *resultFor(NSDictionary *profile, NSString *state, NSNumber *displayID, BOOL changed) {
    NSMutableDictionary *r = [NSMutableDictionary dictionaryWithDictionary:@{@"profile": profile[@"id"], @"state": state, @"changed": @(changed)}];
    if (displayID) r[@"displayID"] = displayID;
    return r;
}

static int disconnectVerb(NSDictionary *profile, NSArray *displays, NSString *bootID, NSArray *profiles) {
    NSDictionary *hint = loadHint(bootID, YES);
    NSDictionary *target = onlineDisplay(displays, profile);
    if (!target) {
        if (hint && [hint[@"profile"] isEqual:profile[@"id"]]) { printLine(resultFor(profile, @"disconnected", hint[@"displayID"], NO)); return 0; }
        return fail(ExitNone, @"No supported monitor is available.");
    }
    if (hint) removeHint(); // online again: the old hint is stale
    if (flag(target, @"builtin", NO)) return fail(ExitRefused, @"Refused: the built-in display is never disconnected.");
    NSArray *remaining = remainingDisplays(displays, target);
    if (!remaining.count) return fail(ExitRefused, @"Refused: no other active display would remain, so the screen would go dark. Connect another display first.");
    BOOL wasMain = flag(target, @"main", NO);
    NSMutableDictionary *out = [resultFor(profile, @"disconnected", target[@"id"], YES) mutableCopy];
    out[@"wasMain"] = @(wasMain);
    if (gDisplayOptions.dryRun || gDisplayOptions.snapshotPath) {
        out[@"dryRun"] = @YES; out[@"vendor"] = @(vendorNumber(profile[@"manufacturer"])); out[@"model"] = profile[@"productID"];
        out[@"remaining"] = remaining; out[@"changed"] = @NO;
        printLine(out); return 0;
    }
    unsigned displayID = number(target, @"id");
    writeHint(profile[@"id"], displayID, bootID, wasMain);
    startWatchdog(kDisconnectDeadline);
    int error = setEnabled(displayID, NO);
    if (error) { removeHint(); return fail(ExitNoCall, noCallMessage(error)); }
    BOOL gone = waitUntil(^BOOL(NSArray *now) { return !onlineDisplay(now, profile); }, kDisconnectDeadline);
    if (!gone) return fail(ExitTimeout, @"macOS accepted the change but the display is still online. Try Reconnect Display or reconnect-all.");
    printLine(out);
    return 0;
}

static int reconnectVerb(NSDictionary *profile, NSArray *displays, NSString *bootID) {
    NSDictionary *hint = loadHint(bootID, YES);
    if (!hintIsFor(hint, profile)) hint = nil; // it may name another monitor: leave its file alone
    if (onlineDisplay(displays, profile)) {
        if (hint) removeHint();
        printLine(resultFor(profile, @"connected", onlineDisplay(displays, profile)[@"id"], NO)); return 0;
    }
    NSArray *list = candidates(displays, hint);
    if (gDisplayOptions.dryRun || gDisplayOptions.snapshotPath) {
        NSMutableDictionary *out = [resultFor(profile, @"connected", nil, NO) mutableCopy];
        out[@"dryRun"] = @YES; out[@"candidates"] = list; out[@"hint"] = @(hint != nil);
        printLine(out); return 0;
    }
    startWatchdog(kReconnectDeadline);
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:kReconnectDeadline];
    for (NSNumber *candidate in list) {
        if ([end timeIntervalSinceNow] <= 0) break;
        int error = setEnabled(candidate.unsignedIntValue, YES);
        if (error == SymbolMissing) return fail(ExitNoCall, noCallMessage(error));
        if (error) continue; // not a disabled display id
        if (waitUntil(^BOOL(NSArray *now) { return onlineDisplay(now, profile) != nil; }, MIN(5.0, MAX(0.5, [end timeIntervalSinceNow])))) {
            NSDictionary *back = onlineDisplay(liveDisplays(), profile);
            NSMutableDictionary *out = [resultFor(profile, @"connected", back[@"id"], YES) mutableCopy];
            BOOL wasMain = flag(hint, @"wasMain", NO);
            if (hint) {
                out[@"wasMain"] = @(wasMain); out[@"isMain"] = @(flag(back, @"main", NO));
                if (wasMain && !flag(back, @"main", NO)) out[@"warning"] = @"The display was the main display before; macOS did not restore that. Check System Settings > Displays.";
            }
            if (hint) removeHint();
            printLine(out); return 0;
        }
    }
    if (hint) return fail(ExitTimeout, @"The display did not come back. If it is not connected to this Mac right now, there is nothing to reconnect. Otherwise replug its cable once, then log out or restart.");
    return fail(ExitNone, @"That monitor is not online and no disconnected display was found.");
}

static int reconnectAllVerb(NSArray *displays, NSString *bootID) {
    NSDictionary *hint = loadHint(bootID, YES);
    NSArray *list = candidates(displays, hint);
    if (gDisplayOptions.dryRun || gDisplayOptions.snapshotPath) {
        printLine(@{@"dryRun": @YES, @"candidates": list, @"hint": @(hint != nil), @"changed": @NO}); return 0;
    }
    startWatchdog(kReconnectDeadline);
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:kReconnectDeadline];
    NSMutableArray *back = [NSMutableArray array];
    for (NSNumber *candidate in list) {
        if ([end timeIntervalSinceNow] <= 0) break;
        int error = setEnabled(candidate.unsignedIntValue, YES);
        if (error == SymbolMissing) return fail(ExitNoCall, noCallMessage(error));
        if (error) continue;
        unsigned id = candidate.unsignedIntValue;
        BOOL online = waitUntil(^BOOL(NSArray *now) { for (NSDictionary *d in now) if (number(d, @"id") == id) return YES; return NO; },
                                MIN(3.0, MAX(0.5, [end timeIntervalSinceNow])));
        if (online) [back addObject:candidate];
    }
    if (back.count) removeHint();
    else if (hint) return fail(ExitTimeout, @"The display did not come back. If it is not connected to this Mac right now, there is nothing to reconnect. Otherwise replug its cable once, then log out or restart.");
    printLine(@{@"changed": @(back.count > 0), @"reconnected": back});
    return 0;
}

static int statusVerb(NSDictionary *profile, NSArray *displays, NSString *bootID, const char *expected) {
    NSDictionary *hint = loadHint(bootID, YES);
    NSDictionary *online = onlineDisplay(displays, profile);
    NSString *state = @"absent";
    NSNumber *displayID = nil;
    if (online) { state = @"connected"; displayID = online[@"id"]; if (hintIsFor(hint, profile)) removeHint(); }
    else if (hint && [hint[@"profile"] isEqual:profile[@"id"]]) { state = @"disconnected"; displayID = hint[@"displayID"]; }
    printLine(resultFor(profile, state, displayID, NO));
    return expected ? ([state isEqual:@(expected)] ? 0 : 1) : 0;
}

int runDisplayVerb(const char *verb, int count, const char **args, NSArray *profiles) {
    BOOL isStatus = !strcmp(verb, "status"), isAll = !strcmp(verb, "reconnect-all"), isDisconnect = !strcmp(verb, "disconnect");
    const char *expected = NULL;
    BOOL shapeOK = isAll ? count == 0 : isStatus ? (count == 1 || (count == 3 && !strcmp(args[1], "--is"))) : count == 1;
    if (isStatus && count == 3) {
        expected = args[2];
        if (strcmp(expected, "connected") && strcmp(expected, "disconnected") && strcmp(expected, "absent")) shapeOK = NO;
    }
    if (!shapeOK) return fail(ExitUsage, @"Usage: ddc-bridge status PROFILE [--is connected|disconnected|absent] | disconnect PROFILE [--dry-run] | reconnect PROFILE | reconnect-all");

    NSDictionary *profile = nil;
    if (!isAll) {
        profile = profileNamed(profiles, args[0]);
        if (!profile) return fail(ExitNone, @"The connected monitor changed. Reopen the app menu before trying again.");
        if (!isStatus && !flag(profile, @"disconnect", NO)) return fail(ExitUsage, @"This monitor profile does not allow software disconnect.");
    }
    NSString *bootID = nil;
    NSArray *displays = snapshotDisplays(&bootID);
    if (!displays) return fail(ExitUsage, @"The display snapshot could not be read.");

    if (!isStatus && !acquireLock())
        return fail(ExitBusy, @"Another display change is in progress.");

    if (isStatus) return statusVerb(profile, displays, bootID, expected);
    if (isAll) return reconnectAllVerb(displays, bootID);
    if (isDisconnect) {
        NSDictionary *hint = loadHint(bootID, NO);
        if (supportedCount(profiles, displays, hint) > 1) return fail(ExitAmbiguous, @"Multiple supported monitors are connected. This version supports one at a time.");
        return disconnectVerb(profile, displays, bootID, profiles);
    }
    return reconnectVerb(profile, displays, bootID);
}

BOOL disconnectedInfo(NSArray *profiles, NSDictionary **output, int *exitCode) {
    *exitCode = 0;
    NSString *bootID = nil;
    NSArray *displays = snapshotDisplays(&bootID);
    NSDictionary *hint = loadHint(bootID, NO);
    // The hint can name a monitor that is no longer connected. A supported monitor that is online now is the one to control; the hint
    // stays on disk so the disconnected one can still be reconnected when it is the only one again.
    NSUInteger online = displays ? supportedCount(profiles, displays, nil) : 0;
    if (online && gDisplayOptions.snapshotPath) { // tests: answer from the snapshot, never from the real monitor
        if (online > 1) { *exitCode = fail(ExitAmbiguous, @"Multiple supported monitors are connected. This version supports one at a time."); return NO; }
        for (NSDictionary *p in profiles) if (onlineDisplay(displays, p))
            *output = @{@"profile": p[@"id"], @"model": p[@"name"], @"input": [NSNull null], @"connection": @"connected"};
        return YES;
    }
    NSDictionary *profile = hint ? profileNamed(profiles, [hint[@"profile"] UTF8String]) : nil;
    if (!profile || !displays || online) return NO; // several online monitors: the DDC lookup refuses them (exit 6)
    *output = @{@"profile": profile[@"id"], @"model": profile[@"name"], @"input": [NSNull null], @"connection": @"disconnected"};
    return YES;
}
