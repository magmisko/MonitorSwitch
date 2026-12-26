#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <unistd.h>
#include "DisplayConnection.h"
#include "HDMILink.h"

// Exit codes shared with the display verbs (2, 3, 6, 8, 9, 10, 11) plus 12, 13 and the strip codes 14, 15.
enum { kExitUsage = 2, kExitNone = 3, kExitAmbiguous = 6, kExitRefused = 8, kExitNoCall = 9, kExitTimeout = 10, kExitBusy = 11,
       kExitNotOffered = 12, kExitLooping = 13, kExitNothing = 14, kExitMalformed = 15 };

// The private call that sets the virtual EDID. Overridable at build time only so a test can misspell it (exit 9).
#ifndef MS_HDMI_SET_SYMBOL
#define MS_HDMI_SET_SYMBOL "IOAVServiceSetVirtualEDIDMode"
#endif

BOOL isHDMIVerb(const char *verb) { return !strcmp(verb, "hdmi"); }

#pragma mark - EDID parsing

// One HDMI Forum block (HF-VSDB or HF-SCDB) found in a CTA-861 extension.
typedef struct {
    BOOL scdb;
    int extensionBlock;   // 1-based block number in the EDID
    int header;           // absolute offset of the data block header byte
    int length;           // payload length from the header
    int version;
    int maxTmdsMHz;
    int frl;              // Max_FRL_Rate, high nibble of byte 7
    BOOL dscSet;          // any of bytes 11..13 is non-zero
} HFBlock;

typedef struct {
    char manufacturer[4];
    int major, minor;
    int extensions;
    HFBlock hf[16];
    int hfCount;
} ParsedEDID;

static BOOL validBlock(const uint8_t *b) {
    unsigned sum = 0;
    for (int i = 0; i < 128; i++) sum += b[i];
    return (sum & 0xFF) == 0;
}

// Strict parse. Returns 0 on success, kExitMalformed or kExitRefused with a one-sentence reason.
static int parseEDID(const uint8_t *e, size_t size, ParsedEDID *out, NSString **why) {
    static const uint8_t header[8] = {0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0};
    memset(out, 0, sizeof(*out));
    if (size < 128 || size % 128) { *why = @"The EDID is not a whole number of 128-byte blocks."; return kExitMalformed; }
    if (memcmp(e, header, 8)) { *why = @"The EDID header is wrong."; return kExitMalformed; }
    if (!validBlock(e)) { *why = @"The EDID base block checksum is wrong."; return kExitMalformed; }
    out->extensions = e[126];
    if ((size_t)(out->extensions + 1) * 128 != size) { *why = @"The EDID length does not match its extension count."; return kExitMalformed; }
    unsigned id = ((unsigned)e[8] << 8) | e[9];
    for (int i = 0; i < 3; i++) {
        unsigned letter = (id >> (10 - 5 * i)) & 0x1F;
        if (letter < 1 || letter > 26) { *why = @"The EDID manufacturer code is invalid."; return kExitMalformed; }
        out->manufacturer[i] = (char)('A' + letter - 1);
    }
    out->major = e[18]; out->minor = e[19];
    if (strcmp(out->manufacturer, "BMD")) { *why = @"This is not a Blackmagic EDID, so nothing was changed."; return kExitRefused; }
    for (int block = 1; block <= out->extensions; block++) {
        const uint8_t *x = e + block * 128;
        if (!validBlock(x)) { *why = @"An EDID extension block checksum is wrong."; return kExitMalformed; }
        if (x[0] != 0x02 || x[1] < 3) continue;   // only CTA-861 revision 3 and later carries data blocks
        int dtd = x[2];
        if (dtd < 4 || dtd > 127) { *why = @"A CTA extension block has an invalid detailed timing offset."; return kExitMalformed; }
        for (int i = 4; i < dtd;) {
            int tag = x[i] >> 5, len = x[i] & 0x1F;
            if (i + 1 + len > dtd) { *why = @"A CTA data block runs past the detailed timing offset."; return kExitMalformed; }
            BOOL vsdb = tag == 3 && len >= 3 && x[i + 1] == 0xD8 && x[i + 2] == 0x5D && x[i + 3] == 0xC4;
            BOOL scdb = tag == 7 && len >= 1 && x[i + 1] == 0x79;
            if (vsdb || scdb) {
                if (len < 7) { *why = @"An HDMI Forum data block is too short."; return kExitMalformed; }
                if (out->hfCount == 16) { *why = @"The EDID has too many HDMI Forum data blocks."; return kExitMalformed; }
                HFBlock *h = &out->hf[out->hfCount++];
                h->scdb = scdb; h->extensionBlock = block; h->header = block * 128 + i; h->length = len;
                h->version = x[i + 4]; h->maxTmdsMHz = x[i + 5] * 5; h->frl = x[i + 7] >> 4;
                for (int k = 11; k <= 13; k++) if (len >= k && x[i + k]) h->dscSet = YES;
            }
            i += 1 + len;
        }
    }
    return 0;
}

#pragma mark - Strip

static BOOL decodeHex(NSData *text, NSMutableData *bytes) {
    const uint8_t *p = text.bytes; int high = -1;
    for (NSUInteger i = 0; i < text.length; i++) {
        int c = p[i], v;
        if (c == ' ' || c == '\n' || c == '\r' || c == '\t') continue;
        if (c >= '0' && c <= '9') v = c - '0';
        else if (c >= 'a' && c <= 'f') v = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') v = c - 'A' + 10;
        else return NO;
        if (high < 0) high = v; else { uint8_t byte = (uint8_t)(high << 4 | v); [bytes appendBytes:&byte length:1]; high = -1; }
    }
    return high < 0;
}

static BOOL looksLikeHex(NSData *data) {
    const uint8_t *p = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        int c = p[i];
        BOOL ok = c == ' ' || c == '\n' || c == '\r' || c == '\t' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!ok) return NO;
    }
    return data.length > 0;
}

static int refuse(int code, NSString *message) { fprintf(stderr, "%s\n", message.UTF8String); return code; }

// Strict in-memory strip: parse, clear Max_FRL_Rate and DSC in the HDMI Forum blocks, fix the block checksums, parse the
// result again and prove that only those bytes changed. Returns 0 (changed), kExitNothing, kExitRefused or kExitMalformed.
static int stripEDID(NSData *edid, NSData **result, ParsedEDID *before, ParsedEDID *after, NSMutableArray *offsets, NSString **why) {
    int code = parseEDID(edid.bytes, edid.length, before, why);
    if (code) return code;
    NSString *selfCheck = @"The edited EDID failed its own check, so nothing was written.";
    NSMutableData *copy = [edid mutableCopy];
    uint8_t *c = copy.mutableBytes;
    BOOL changed = NO;
    NSMutableSet *touchedBlocks = [NSMutableSet set];
    for (int n = 0; n < before->hfCount; n++) {
        const HFBlock *h = &before->hf[n];
        if (!h->frl && !h->dscSet) continue;
        c[h->header + 7] &= 0x0F;
        for (int k = 11; k <= 13; k++) if (h->length >= k) c[h->header + k] = 0;
        [touchedBlocks addObject:@(h->extensionBlock)];
        changed = YES;
    }
    if (!changed) {
        *why = before->hfCount ? @"Max_FRL_Rate is already 0, so there is nothing to change." : @"The EDID has no HDMI Forum block, so there is nothing to change.";
        return kExitNothing;
    }
    for (NSNumber *block in touchedBlocks) {
        uint8_t *x = c + block.intValue * 128; unsigned sum = 0;
        for (int i = 0; i < 127; i++) sum += x[i];
        x[127] = (uint8_t)(0x100 - (sum & 0xFF));
    }
    // Re-parse the edit and check that it did exactly what was meant, and nothing else.
    if (parseEDID(c, copy.length, after, why)) { *why = selfCheck; return kExitMalformed; }
    if (after->hfCount != before->hfCount) { *why = selfCheck; return kExitMalformed; }
    for (int n = 0; n < after->hfCount; n++) if (after->hf[n].frl || after->hf[n].dscSet) { *why = selfCheck; return kExitMalformed; }
    const uint8_t *o = edid.bytes;
    for (NSUInteger i = 0; i < edid.length; i++) {
        if (o[i] == c[i]) continue;
        BOOL allowed = NO;
        for (NSNumber *block in touchedBlocks) if (i == (NSUInteger)block.intValue * 128 + 127) allowed = YES;
        for (int n = 0; n < before->hfCount; n++) {
            int h = before->hf[n].header;
            if ((int)i == h + 7 || ((int)i >= h + 11 && (int)i <= h + 13 && (int)i <= h + before->hf[n].length)) allowed = YES;
        }
        if (!allowed) { *why = selfCheck; return kExitMalformed; }
        [offsets addObject:@(i)];
    }
    *result = copy;
    return 0;
}

static int runStrip(const char *inPath, const char *outPath) {
    NSData *raw = [NSData dataWithContentsOfFile:@(inPath)];
    if (!raw) return refuse(kExitUsage, @"The input EDID file could not be read.");
    if (raw.length > 65536) return refuse(kExitMalformed, @"The input file is too large to be an EDID.");
    BOOL hex = looksLikeHex(raw);
    NSMutableData *edid = [NSMutableData data];
    if (hex) { if (!decodeHex(raw, edid)) return refuse(kExitMalformed, @"The hex text has an odd number of digits."); }
    else [edid appendData:raw];
    if ([[NSFileManager defaultManager] fileExistsAtPath:@(outPath)]) return refuse(kExitUsage, @"The output file already exists; it is never overwritten.");

    ParsedEDID before, after; NSString *why = nil; NSData *copy = nil;
    NSMutableArray *offsets = [NSMutableArray array];
    int code = stripEDID(edid, &copy, &before, &after, offsets, &why);
    if (code) return refuse(code, why);
    const uint8_t *c = copy.bytes;

    NSData *file;
    if (hex) {
        NSMutableString *text = [NSMutableString string];
        for (NSUInteger i = 0; i < copy.length; i++) {
            [text appendFormat:@"%02x", c[i]];
            if (i % 16 == 15) [text appendString:@"\n"];
        }
        file = [text dataUsingEncoding:NSASCIIStringEncoding];
    } else file = copy;
    if (![file writeToFile:@(outPath) options:NSDataWritingAtomic error:nil]) return refuse(kExitUsage, @"The output file could not be written.");

    NSMutableArray *blocks = [NSMutableArray array];
    for (int n = 0; n < before.hfCount; n++) {
        const HFBlock *h = &before.hf[n];
        [blocks addObject:@{@"kind": h->scdb ? @"HF-SCDB" : @"HF-VSDB", @"offset": @(h->header), @"version": @(h->version),
                            @"maxTmdsMHz": @(h->maxTmdsMHz), @"frlBefore": @(h->frl), @"frlAfter": @(after.hf[n].frl)}];
    }
    NSDictionary *result = @{@"changed": @YES, @"manufacturer": @(before.manufacturer),
                             @"edidVersion": [NSString stringWithFormat:@"%d.%d", before.major, before.minor],
                             @"extensions": @(before.extensions), @"hf": blocks, @"changedOffsets": offsets};
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:nil];
    fwrite(json.bytes, 1, json.length, stdout); putchar('\n');
    return 0;
}

#pragma mark - Device verbs: status, on, ensure, reset
// Every path is testable with --snapshot (no private call, no hint written).

static const unsigned kBMDVendor = 2468;            // EDID manufacturer BMD as CoreGraphics reports it
static const int kApplyDeadline = 20;               // the helper exits within 21 s even if a call hangs
static const int kGuardWindow = 60, kGuardLimit = 3; // loop guard: 3 applies in 60 s, the 4th is refused
static const double kRefreshTolerance = 0.02;       // 59.94 is never taken for 60

typedef struct { const char *name; int width, height; double refresh; } Format;
static const Format kFormats[] = {{"1080p50", 1920, 1080, 50.0}, {"1080p60", 1920, 1080, 60.0}};

static const Format *formatNamed(const char *name) {
    for (size_t i = 0; i < sizeof(kFormats) / sizeof(kFormats[0]); i++) if (!strcmp(kFormats[i].name, name)) return &kFormats[i];
    return NULL;
}

static void printJSONLine(NSDictionary *object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:nil];
    fwrite(data.bytes, 1, data.length, stdout); putchar('\n'); fflush(stdout);
}

static unsigned numberOf(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v isKindOfClass:[NSNumber class]] ? [v unsignedIntValue] : 0;
}
static BOOL flagOf(NSDictionary *d, NSString *key) {
    id v = d[key];
    return [v isKindOfClass:[NSNumber class]] && [v boolValue];
}

#pragma mark Private calls (dlsym only)

typedef CFTypeRef (*AVCreateFn)(CFAllocatorRef, io_service_t);
typedef IOReturn (*AVCopyEDIDFn)(CFTypeRef, CFDataRef *);
typedef IOReturn (*AVSetVirtualEDIDFn)(CFTypeRef, uint32_t, CFDataRef);
static AVCreateFn avCreate;
static AVCopyEDIDFn avCopyEDID;
static AVSetVirtualEDIDFn avSetVirtualEDID;

static BOOL loadPrivateCalls(void) {
    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!handle) handle = RTLD_DEFAULT;
    avCreate = (AVCreateFn)dlsym(handle, "IOAVServiceCreateWithService");
    avCopyEDID = (AVCopyEDIDFn)dlsym(handle, "IOAVServiceCopyEDID");
    avSetVirtualEDID = (AVSetVirtualEDIDFn)dlsym(handle, MS_HDMI_SET_SYMBOL);
    return avCreate && avCopyEDID && avSetVirtualEDID;
}
static NSString *const kNoCallSentence = @"This macOS does not provide the HDMI display call. Input switching is unaffected.";

#pragma mark Snapshot, services, displays

static BOOL isDryRun(void) { return gDisplayOptions.dryRun || gDisplayOptions.snapshotPath; }

static NSDictionary *snapshotRoot(void) {
    if (!gDisplayOptions.snapshotPath) return nil;
    NSData *data = [NSData dataWithContentsOfFile:@(gDisplayOptions.snapshotPath)];
    id root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [root isKindOfClass:[NSDictionary class]] ? root : @{};
}

static time_t clockNow(NSDictionary *root) {
    id now = root[@"now"];
    return [now isKindOfClass:[NSNumber class]] ? (time_t)[now longLongValue] : time(NULL);
}

static BOOL isBlackmagicEDID(NSData *edid) {
    if (edid.length < 10) return NO;
    const uint8_t *b = edid.bytes;
    return (((unsigned)b[8] << 8) | b[9]) == ((2u << 10) | (13u << 5) | 4u); // B M D
}

// External AV services with their live EDID. Snapshot: the "avServices" list. Live: DCPAVServiceProxy entries.
static NSArray *loadServices(NSDictionary *root) {
    NSMutableArray *list = [NSMutableArray array];
    if (root) {
        for (NSDictionary *entry in [root[@"avServices"] isKindOfClass:[NSArray class]] ? root[@"avServices"] : @[]) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            NSMutableData *bytes = [NSMutableData data];
            NSString *text = [entry[@"edid"] isKindOfClass:[NSString class]] ? entry[@"edid"] : @"";
            if (!decodeHex([text dataUsingEncoding:NSASCIIStringEncoding], bytes)) bytes = [NSMutableData data];
            [list addObject:@{@"location": entry[@"location"] ?: @"", @"edid": bytes}];
        }
        return list;
    }
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) != KERN_SUCCESS) return list;
    io_service_t entry;
    while ((entry = IOIteratorNext(it))) {
        CFTypeRef location = IORegistryEntrySearchCFProperty(entry, kIOServicePlane, CFSTR("Location"), kCFAllocatorDefault, kIORegistryIterateRecursively);
        BOOL external = location && CFGetTypeID(location) == CFStringGetTypeID() && CFStringCompare(location, CFSTR("External"), 0) == kCFCompareEqualTo;
        if (location) CFRelease(location);
        if (external) {
            CFTypeRef av = avCreate(kCFAllocatorDefault, entry);
            CFDataRef edid = NULL;
            if (av && avCopyEDID(av, &edid) == kIOReturnSuccess && edid)
                [list addObject:@{@"location": @"External", @"edid": CFBridgingRelease(edid), @"av": CFBridgingRelease(av)}];
            else if (av) CFRelease(av);
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(it);
    return list;
}

static NSArray *bmdServices(NSArray *services) {
    NSMutableArray *found = [NSMutableArray array];
    for (NSDictionary *svc in services) if ([svc[@"location"] isEqual:@"External"] && isBlackmagicEDID(svc[@"edid"])) [found addObject:svc];
    return found;
}

static NSArray *bmdDisplays(NSArray *displays) {
    NSMutableArray *found = [NSMutableArray array];
    for (NSDictionary *d in displays) if (numberOf(d, @"vendor") == kBMDVendor && !flagOf(d, @"builtin")) [found addObject:d];
    return found;
}

#pragma mark Modes

static NSDictionary *modeDictionary(CGDisplayModeRef mode) {
    return @{@"width": @(CGDisplayModeGetWidth(mode)), @"height": @(CGDisplayModeGetHeight(mode)),
             @"pixelWidth": @(CGDisplayModeGetPixelWidth(mode)), @"pixelHeight": @(CGDisplayModeGetPixelHeight(mode)),
             @"refresh": @(CGDisplayModeGetRefreshRate(mode))};
}

static BOOL modeMatches(NSDictionary *m, const Format *f) {
    return [m[@"width"] intValue] == f->width && [m[@"height"] intValue] == f->height &&
           [m[@"pixelWidth"] intValue] == f->width && [m[@"pixelHeight"] intValue] == f->height &&
           fabs([m[@"refresh"] doubleValue] - f->refresh) <= kRefreshTolerance;
}

static NSInteger pickMode(NSArray *modes, const Format *f) {
    for (NSUInteger i = 0; i < modes.count; i++) if ([modes[i] isKindOfClass:[NSDictionary class]] && modeMatches(modes[i], f)) return (NSInteger)i;
    return -1;
}

static NSArray *liveModeList(CGDirectDisplayID display, CFArrayRef *cfModes) {
    *cfModes = CGDisplayCopyAllDisplayModes(display, NULL);
    NSMutableArray *list = [NSMutableArray array];
    for (CFIndex i = 0; *cfModes && i < CFArrayGetCount(*cfModes); i++)
        [list addObject:modeDictionary((CGDisplayModeRef)CFArrayGetValueAtIndex(*cfModes, i))];
    return list;
}

static NSDictionary *liveCurrentMode(CGDirectDisplayID display) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (!mode) return nil;
    NSDictionary *d = modeDictionary(mode);
    CGDisplayModeRelease(mode);
    return d;
}

static NSString *modeText(NSDictionary *m) {
    return m ? [NSString stringWithFormat:@"%dx%d@%.2f", [m[@"width"] intValue], [m[@"height"] intValue], [m[@"refresh"] doubleValue]] : @"unknown";
}

static NSArray *dictionariesIn(id value) {
    NSMutableArray *list = [NSMutableArray array];
    if ([value isKindOfClass:[NSArray class]]) for (id m in value) if ([m isKindOfClass:[NSDictionary class]]) [list addObject:m];
    return list;
}

#pragma mark Hint (this boot session) and loop guard

static NSString *hdmiHintPath(void) { return [displayStateDirectory() stringByAppendingPathComponent:@"hdmi.json"]; }

// The hint is valid only inside the boot session that wrote it.
static NSDictionary *loadHDMIHint(NSString *bootID) {
    NSData *data = [NSData dataWithContentsOfFile:hdmiHintPath()];
    id hint = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![hint isKindOfClass:[NSDictionary class]] || ![hint[@"bootId"] isEqual:bootID] || ![hint[@"applies"] isKindOfClass:[NSArray class]]) return nil;
    return hint;
}

static NSString *edidDigest(NSData *edid) {
    uint8_t d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(edid.bytes, (CC_LONG)edid.length, d);
    NSMutableString *text = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [text appendFormat:@"%02x", d[i]];
    return text;
}

// macOS returns the injected EDID byte for byte (measured). A device with no FRL of its own is not our override.
static BOOL isOurOverride(NSDictionary *hint, NSData *liveEDID) { return hint && [hint[@"edidSHA256"] isEqual:edidDigest(liveEDID)]; }

// `pending`: the override was applied but its mode has not been verified yet, so `ensure` still has to finish it.
static BOOL writeHDMIHint(NSString *bootID, NSString *format, NSArray *applies, NSString *digest, BOOL pending) {
    NSDictionary *hint = @{@"bootId": bootID, @"format": format, @"edidSHA256": digest, @"applies": applies, @"modePending": @(pending),
                           @"time": @((long long)time(NULL))};
    NSData *data = [NSJSONSerialization dataWithJSONObject:hint options:NSJSONWritingSortedKeys error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:displayStateDirectory() withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    return [data writeToFile:hdmiHintPath() atomically:YES];
}

static NSArray *recentApplies(NSDictionary *hint, time_t now) {
    NSMutableArray *recent = [NSMutableArray array];
    for (id t in hint[@"applies"]) if ([t isKindOfClass:[NSNumber class]] && now - [t longLongValue] < kGuardWindow && now - [t longLongValue] >= 0) [recent addObject:t];
    return recent;
}

#pragma mark Context: the one target

typedef struct { NSString *bootID; NSArray *displays; NSDictionary *display; NSDictionary *service; NSDictionary *hint; NSDictionary *root; time_t now; } Context;

// Exactly one external service whose live EDID says BMD, exactly one online non-built-in display with
// vendor BMD. Nothing else is ever a target. Returns 0 or the exit code (with a sentence already printed).
// With `allowDark` the display may be missing (ctx->display is nil): the input is connected but went dark, and `on` is the rescue.
static int selectTarget(Context *ctx, BOOL allowDark) {
    ctx->root = snapshotRoot();
    if (gDisplayOptions.snapshotPath && !ctx->root.count) return refuse(kExitUsage, @"The display snapshot could not be read.");
    ctx->displays = displaysSnapshot(&ctx->bootID);
    if (!ctx->displays) return refuse(kExitUsage, @"The display snapshot could not be read.");
    ctx->now = clockNow(ctx->root);
    NSArray *services = bmdServices(loadServices(ctx->root)), *screens = bmdDisplays(ctx->displays);
    if (services.count > 1 || screens.count > 1) return refuse(kExitAmbiguous, @"More than one Blackmagic HDMI input is connected. This version supports one.");
    if (!services.count || (!screens.count && !allowDark)) return refuse(kExitNone, @"No Blackmagic HDMI input is online.");
    ctx->service = services[0]; ctx->display = screens.firstObject;
    ctx->hint = loadHDMIHint(ctx->bootID);
    return 0;
}

#pragma mark Wait for the display

static BOOL bmdOnline(NSArray *now) { return bmdDisplays(now).count == 1; }

// Waits until the BMD display has gone away or changed its id (it usually drops and returns after a new EDID), for at most
// `dropSeconds`; then until it is online again. Bounded, 50 ms sleeps. Returns whether it is online at the end.
static BOOL waitForDisplayBack(NSNumber *oldID, double dropSeconds, double totalSeconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:totalSeconds];
    displayWaitUntil(^BOOL(NSArray *now) {
        NSArray *b = bmdDisplays(now);
        return b.count != 1 || ![b[0][@"id"] isEqual:oldID];
    }, dropSeconds);
    return displayWaitUntil(^BOOL(NSArray *now) { return bmdOnline(now); }, MAX(0.5, [end timeIntervalSinceNow]));
}

#pragma mark Verbs

static NSString *const kDidNotComeBack = @"The Blackmagic input did not come back. Try again, or replug the HDMI cable.";

// Without a target display every real lit screen remains.
static NSArray *remainingWithout(Context *ctx) { return displaysRemaining(ctx->displays, ctx->display ?: @{@"id": @(UINT32_MAX)}); }

static int statusVerb(void) {
    if (!gDisplayOptions.snapshotPath && !loadPrivateCalls()) return refuse(kExitNoCall, kNoCallSentence);
    Context ctx = {0};
    ctx.root = snapshotRoot();
    if (gDisplayOptions.snapshotPath && !ctx.root.count) return refuse(kExitUsage, @"The display snapshot could not be read.");
    ctx.displays = displaysSnapshot(&ctx.bootID);
    if (!ctx.displays) return refuse(kExitUsage, @"The display snapshot could not be read.");
    NSArray *services = bmdServices(loadServices(ctx.root)), *screens = bmdDisplays(ctx.displays);
    if (services.count > 1 || screens.count > 1) return refuse(kExitAmbiguous, @"More than one Blackmagic HDMI input is connected. This version supports one.");
    NSDictionary *hint = loadHDMIHint(ctx.bootID);
    BOOL present = services.count == 1 && screens.count == 1;
    NSMutableDictionary *out = [@{@"present": @(present), @"input": @((BOOL)(services.count == 1)), @"applied": @((BOOL)(hint != nil)), @"frl": [NSNull null], @"inForce": @NO,
                                  @"mode": [NSNull null], @"displayID": [NSNull null], @"formats": @[]} mutableCopy];
    if (present) {
        CFArrayRef cfModes = NULL;
        NSArray *modes = gDisplayOptions.snapshotPath ? dictionariesIn(screens[0][@"modes"]) : liveModeList(numberOf(screens[0], @"id"), &cfModes);
        if (cfModes) CFRelease(cfModes);
        NSMutableArray *offered = [NSMutableArray array];
        for (size_t i = 0; i < sizeof(kFormats) / sizeof(kFormats[0]); i++) if (pickMode(modes, &kFormats[i]) >= 0) [offered addObject:@(kFormats[i].name)];
        out[@"formats"] = offered;
        ParsedEDID parsed; NSString *why = nil;
        if (!parseEDID([services[0][@"edid"] bytes], [services[0][@"edid"] length], &parsed, &why)) {
            int frl = 0; for (int n = 0; n < parsed.hfCount; n++) frl = MAX(frl, parsed.hf[n].frl);
            out[@"frl"] = @(frl);
            out[@"inForce"] = @((BOOL)(frl == 0 && isOurOverride(hint, services[0][@"edid"])));
        }
        out[@"displayID"] = screens[0][@"id"];
        NSDictionary *mode = gDisplayOptions.snapshotPath ? ([screens[0][@"currentMode"] isKindOfClass:[NSDictionary class]] ? screens[0][@"currentMode"] : nil)
                                                           : liveCurrentMode(numberOf(screens[0], @"id"));
        if (mode) out[@"mode"] = mode;
    }
    printJSONLine(out);
    return 0;
}

// `on` also sets the mode when no override is needed, and works on a dark input; `ensure` leaves a mode that was changed
// elsewhere alone, except one that an earlier apply left unfinished.
static int changeVerb(const char *formatName, BOOL ensure) {
    const Format *format = formatNamed(formatName);
    if (!format) return refuse(kExitUsage, @"Usage: ddc-bridge hdmi on|ensure 1080p50|1080p60 [--dry-run]");
    BOOL snapshot = gDisplayOptions.snapshotPath != NULL, dry = isDryRun();
    if (!snapshot && !loadPrivateCalls()) return refuse(kExitNoCall, kNoCallSentence);
    if (snapshot) loadPrivateCalls();
    if (!avCreate || !avCopyEDID || !avSetVirtualEDID) return refuse(kExitNoCall, kNoCallSentence);

    if (!dry) displayStartWatchdog(kApplyDeadline); // before the first private call
    Context ctx = {0};
    int code = selectTarget(&ctx, !ensure);
    if (code) return code;
    if (!displayAcquireLock()) return refuse(kExitBusy, @"Another display change is in progress.");
    NSArray *remaining = remainingWithout(&ctx);
    if (!remaining.count) return refuse(kExitRefused, @"Refused: no other real, active display would remain, so the screen would go dark. Connect another display first.");

    NSData *liveEDID = ctx.service[@"edid"];
    ParsedEDID parsed; NSString *why = nil;
    code = parseEDID(liveEDID.bytes, liveEDID.length, &parsed, &why);
    if (code) return refuse(code, why);
    BOOL needsOverride = NO;
    for (int n = 0; n < parsed.hfCount; n++) if (parsed.hf[n].frl || parsed.hf[n].dscSet) needsOverride = YES;
    BOOL inForce = !needsOverride && isOurOverride(ctx.hint, liveEDID);
    NSString *state = needsOverride ? @"needs-override" : inForce ? @"in-force" : @"not-needed";
    BOOL dark = ctx.display == nil, pending = inForce && flagOf(ctx.hint, @"modePending");
    BOOL willApply = needsOverride || (dark && inForce); // a dark input has no picture to cut, and applying again brings it back
    if (dark && !willApply) return refuse(kExitNone, @"The Blackmagic input is connected but has no display. Replug the HDMI cable.");

    // The mode list the Mac offers: after an apply it is the list of the new link.
    NSArray *modes = nil; CFArrayRef cfModes = NULL; NSDictionary *current = nil;
    if (snapshot) {
        modes = dictionariesIn(willApply && ctx.display[@"modesAfterApply"] ? ctx.display[@"modesAfterApply"] : ctx.display[@"modes"]);
        current = [ctx.display[@"currentMode"] isKindOfClass:[NSDictionary class]] ? ctx.display[@"currentMode"] : nil;
    } else if (!dark) {
        modes = liveModeList(numberOf(ctx.display, @"id"), &cfModes);
        current = liveCurrentMode(numberOf(ctx.display, @"id"));
    }
    NSInteger pick = pickMode(modes, format);
    BOOL modeWork = willApply || !ensure || pending;
    if (modeWork && !dark && pick < 0 && (snapshot || !willApply))
        return refuse(kExitNotOffered, [NSString stringWithFormat:@"The Mac does not offer %s for this input. It is using %@.", format->name, modeText(current)]);
    BOOL setMode = willApply || (modeWork && !(current && modeMatches(current, format)));
    NSDictionary *modeToSet = (setMode && pick >= 0) ? modes[pick] : nil;

    NSArray *recent = recentApplies(ctx.hint, ctx.now);
    if (willApply && recent.count >= kGuardLimit)
        return refuse(kExitLooping, @"HDMI 2.0 could not be kept on. Replug the HDMI cable.");

    NSMutableDictionary *out = [@{@"state": state, @"format": @(format->name), @"willApply": @(willApply), @"setMode": @(setMode),
                                  @"modeToSet": modeToSet ?: [NSNull null], @"displayID": ctx.display[@"id"] ?: [NSNull null], @"remaining": remaining,
                                  @"changed": @NO} mutableCopy];
    if (dry) { out[@"dryRun"] = @YES; printJSONLine(out); return 0; }

    // Live. Nothing below runs in a test.
    NSNumber *oldID = ctx.display[@"id"];
    NSString *digest = ctx.hint[@"edidSHA256"]; NSArray *applies = ctx.hint[@"applies"];
    BOOL changed = NO;
    if (willApply) {
        NSData *stripped = liveEDID; ParsedEDID before, after; NSMutableArray *offsets = [NSMutableArray array];
        if (needsOverride) code = stripEDID(liveEDID, &stripped, &before, &after, offsets, &why);
        if (code) return refuse(code, why);
        if (!isBlackmagicEDID(stripped)) return refuse(kExitRefused, @"This is not a Blackmagic EDID, so nothing was changed.");
        // The hint comes first: without it the override could not be recognised later and the loop guard would have no memory.
        digest = edidDigest(stripped); applies = [recent arrayByAddingObject:@((long long)ctx.now)];
        if (!writeHDMIHint(ctx.bootID, @(format->name), applies, digest, YES)) return refuse(kExitNoCall, @"MonitorSwitch could not save its state, so nothing was changed. Check the free disk space.");
        IOReturn result = avSetVirtualEDID((__bridge CFTypeRef)ctx.service[@"av"], 1, (__bridge CFDataRef)stripped);
        if (result != kIOReturnSuccess) return refuse(kExitNoCall, [NSString stringWithFormat:@"macOS refused the HDMI change (error 0x%x).", result]);
        changed = YES;
        // The rest of the deadline belongs to the mode list (4 s) and the readback (2 s).
        if (!waitForDisplayBack(oldID, 3.0, kApplyDeadline - 7)) return refuse(kExitTimeout, kDidNotComeBack);
    }
    if (modeWork) {
        NSArray *now = displaysLive(), *screens = bmdDisplays(now);
        if (screens.count != 1) return refuse(kExitTimeout, kDidNotComeBack);
        CGDirectDisplayID display = numberOf(screens[0], @"id");
        // The list of a new link can fill in a moment after the display is online.
        __block CFArrayRef cf = NULL; __block NSInteger index = -1;
        BOOL offered = displayWaitUntil(^BOOL(NSArray *unused) {
            if (cf) CFRelease(cf);
            NSArray *list = liveModeList(display, &cf);
            index = pickMode(list, format);
            return index >= 0;
        }, 4.0);
        if (!offered) return refuse(kExitNotOffered, [NSString stringWithFormat:@"The Mac does not offer %s for this input. It is using %@.", format->name, modeText(liveCurrentMode(display))]);
        NSDictionary *now0 = liveCurrentMode(display);
        if (!(now0 && modeMatches(now0, format))) {
            CGDisplayConfigRef config = NULL;
            CGError error = CGBeginDisplayConfiguration(&config);
            if (error == kCGErrorSuccess) {
                error = CGConfigureDisplayWithDisplayMode(config, display, (CGDisplayModeRef)CFArrayGetValueAtIndex(cf, index), NULL);
                if (error == kCGErrorSuccess) error = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
                else CGCancelDisplayConfiguration(config);
            }
            if (error != kCGErrorSuccess) return refuse(kExitNoCall, [NSString stringWithFormat:@"macOS refused the display mode (error %d).", error]);
            changed = YES;
        }
        // The new mode can read back a moment late.
        __block NSDictionary *read = nil;
        displayWaitUntil(^BOOL(NSArray *unused) { read = liveCurrentMode(display); return read && modeMatches(read, format); }, 2.0);
        if (!(read && modeMatches(read, format))) return refuse(kExitTimeout, [NSString stringWithFormat:@"The display mode did not change to %s; it is %@.", format->name, modeText(read)]);
        if (willApply || pending) writeHDMIHint(ctx.bootID, @(format->name), applies, digest, NO);
        out[@"mode"] = read; out[@"displayID"] = @(display); out[@"modeToSet"] = [NSNull null];
    }
    out[@"changed"] = @(changed);
    if (willApply) out[@"state"] = @"in-force";
    printJSONLine(out);
    return 0;
}

static int resetVerb(void) {
    BOOL snapshot = gDisplayOptions.snapshotPath != NULL, dry = isDryRun();
    if (!snapshot && !loadPrivateCalls()) return refuse(kExitNoCall, kNoCallSentence);
    if (snapshot) loadPrivateCalls();
    if (!avCreate || !avCopyEDID || !avSetVirtualEDID) return refuse(kExitNoCall, kNoCallSentence);
    if (!dry) displayStartWatchdog(kApplyDeadline);
    Context ctx = {0};
    int code = selectTarget(&ctx, NO);
    if (code) return code;
    if (!displayAcquireLock()) return refuse(kExitBusy, @"Another display change is in progress.");
    NSArray *remaining = displaysRemaining(ctx.displays, ctx.display);
    if (!remaining.count) return refuse(kExitRefused, @"Refused: no other real, active display would remain, so the screen would go dark. Connect another display first.");
    if (dry) {
        printJSONLine(@{@"dryRun": @YES, @"willReset": @YES, @"changed": @NO, @"displayID": ctx.display[@"id"], @"remaining": remaining});
        return 0;
    }
    IOReturn result = avSetVirtualEDID((__bridge CFTypeRef)ctx.service[@"av"], 0, NULL);
    if (result != kIOReturnSuccess) return refuse(kExitNoCall, [NSString stringWithFormat:@"macOS refused the HDMI change (error 0x%x).", result]);
    unlink(hdmiHintPath().fileSystemRepresentation);
    if (!waitForDisplayBack(ctx.display[@"id"], 3.0, kApplyDeadline - 2)) return refuse(kExitTimeout, kDidNotComeBack);
    printJSONLine(@{@"changed": @YES, @"state": @"reset"});
    return 0;
}

int runHDMIVerb(int count, const char **args) {
    if (count == 3 && !strcmp(args[0], "strip")) return runStrip(args[1], args[2]);
    if (count == 1 && !strcmp(args[0], "status")) return statusVerb();
    if (count == 1 && !strcmp(args[0], "reset")) return resetVerb();
    if (count == 2 && (!strcmp(args[0], "on") || !strcmp(args[0], "ensure"))) return changeVerb(args[1], !strcmp(args[0], "ensure"));
    fprintf(stderr, "Usage: ddc-bridge hdmi status | on FORMAT [--dry-run] | ensure FORMAT | reset | strip IN OUT (FORMAT: 1080p50 or 1080p60)\n");
    return kExitUsage;
}
