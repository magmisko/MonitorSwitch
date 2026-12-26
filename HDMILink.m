#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#import <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <unistd.h>
#include "DisplayConnection.h"
#include "HDMILink.h"

// Exit codes shared with the display verbs (2, 3, 6, 8, 9, 10, 11) plus 13 and the strip codes 14, 15.
enum { kExitUsage = 2, kExitNone = 3, kExitAmbiguous = 6, kExitRefused = 8, kExitNoCall = 9, kExitTimeout = 10, kExitBusy = 11,
       kExitLooping = 13, kExitNothing = 14, kExitMalformed = 15 };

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
    int flags;            // byte 6: SCDC, scrambling
    int frl;              // Max_FRL_Rate, high nibble of byte 7
    BOOL dscSet;          // any of bytes 11..13 is non-zero
} HFBlock;

// What a device announces, and what the user can limit it to. The values order by capability; 0 is not an HDMI device.
typedef enum { kLevelNone = 0, kLevel14 = 14, kLevel20 = 20, kLevel21 = 21 } Level;
static NSString *levelName(Level level) { return level == kLevel21 ? @"2.1" : level == kLevel20 ? @"2.0" : level == kLevel14 ? @"1.4" : nil; }
static Level levelNamed(NSString *name) { return [name isEqual:@"2.1"] ? kLevel21 : [name isEqual:@"2.0"] ? kLevel20 : [name isEqual:@"1.4"] ? kLevel14 : kLevelNone; }

typedef struct {
    char manufacturer[4];
    unsigned vendor, product; // as CoreGraphics reports them
    char name[14];            // the display name descriptor, may be empty
    BOOL hdmi;                // an HDMI vendor block of any version
    Level level;
    int major, minor;
    int extensions;
    HFBlock hf[16];
    int hfCount;
} ParsedEDID;

// HDMI 2.1 is FRL or DSC; HDMI 2.0 is a TMDS clock above the 340 MHz of HDMI 1.4, which needs SCDC.
static Level hfLevel(const HFBlock *h) { return h->frl || h->dscSet ? kLevel21 : h->maxTmdsMHz > 340 || (h->flags & 0x80) ? kLevel20 : kLevel14; }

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
    // Who it is comes first, so that a device with broken data is listed as unreadable and not left out.
    unsigned id = ((unsigned)e[8] << 8) | e[9];
    for (int i = 0; i < 3; i++) {
        unsigned letter = (id >> (10 - 5 * i)) & 0x1F;
        if (letter < 1 || letter > 26) { *why = @"The EDID manufacturer code is invalid."; return kExitMalformed; }
        out->manufacturer[i] = (char)('A' + letter - 1);
    }
    out->vendor = id; out->product = e[10] | (unsigned)e[11] << 8;
    if (!validBlock(e)) { *why = @"The EDID base block checksum is wrong."; return kExitMalformed; }
    out->extensions = (int)(size / 128) - 1;
    // HDMI 2.1 devices with more than one extension may count them in the first CTA data block instead (HF-EEODB).
    BOOL counted = size > 128 && size >= 256 && e[128] == 0x02 && e[130] >= 7 && e[132] >> 5 == 7 && (e[132] & 0x1F) >= 2 && e[133] == 0x78 && e[134] == out->extensions;
    if (e[126] != out->extensions && !counted) { *why = @"The EDID length does not match its extension count."; return kExitMalformed; }
    out->major = e[18]; out->minor = e[19];
    for (int d = 54; d < 126; d += 18) {
        if (e[d] || e[d + 1] || e[d + 3] != 0xFC) continue;
        for (int i = 0; i < 13 && e[d + 5 + i] != '\n'; i++) out->name[i] = e[d + 5 + i] >= 32 && e[d + 5 + i] < 127 ? (char)e[d + 5 + i] : ' ';
    }
    for (int block = 1; block <= out->extensions; block++) {
        const uint8_t *x = e + block * 128;
        if (!validBlock(x)) { *why = @"An EDID extension block checksum is wrong."; return kExitMalformed; }
        if (x[0] != 0x02 || x[1] < 3) continue;   // only CTA-861 revision 3 and later carries data blocks
        int dtd = x[2];
        if (!dtd) continue;                       // no data blocks and no timings
        if (dtd < 4 || dtd > 127) { *why = @"A CTA extension block has an invalid detailed timing offset."; return kExitMalformed; }
        for (int i = 4; i < dtd;) {
            int tag = x[i] >> 5, len = x[i] & 0x1F;
            if (i + 1 + len > dtd) { *why = @"A CTA data block runs past the detailed timing offset."; return kExitMalformed; }
            BOOL vsdb = tag == 3 && len >= 3 && x[i + 1] == 0xD8 && x[i + 2] == 0x5D && x[i + 3] == 0xC4;
            BOOL scdb = tag == 7 && len >= 1 && x[i + 1] == 0x79;
            if (vsdb || scdb || (tag == 3 && len >= 3 && x[i + 1] == 0x03 && x[i + 2] == 0x0C && x[i + 3] == 0x00)) out->hdmi = YES;
            if (vsdb || scdb) {
                if (len < 7) { *why = @"An HDMI Forum data block is too short."; return kExitMalformed; }
                if (out->hfCount == 16) { *why = @"The EDID has too many HDMI Forum data blocks."; return kExitMalformed; }
                HFBlock *h = &out->hf[out->hfCount++];
                h->scdb = scdb; h->extensionBlock = block; h->header = block * 128 + i; h->length = len;
                h->version = x[i + 4]; h->maxTmdsMHz = x[i + 5] * 5; h->flags = x[i + 6]; h->frl = x[i + 7] >> 4;
                for (int k = 11; k <= 13; k++) if (len >= k && x[i + k]) h->dscSet = YES;
            }
            i += 1 + len;
        }
    }
    out->level = out->hdmi ? kLevel14 : kLevelNone;
    for (int n = 0; n < out->hfCount; n++) out->level = MAX(out->level, hfLevel(&out->hf[n]));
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

// Strict in-memory edit: parse, hide what is above `limit` in the HDMI Forum blocks, fix the block checksums, parse the
// result again and prove that only those bytes changed. For HDMI 2.0 that is Max_FRL_Rate and DSC; for HDMI 1.4 also the TMDS
// clock above 340 MHz with its SCDC and scrambling flags. Returns 0 (changed), kExitNothing or kExitMalformed.
static int limitEDID(NSData *edid, Level limit, NSData **result, ParsedEDID *before, ParsedEDID *after, NSMutableArray *offsets, NSString **why) {
    int code = parseEDID(edid.bytes, edid.length, before, why);
    if (code) return code;
    NSString *selfCheck = @"The edited EDID failed its own check, so nothing was written.";
    NSMutableData *copy = [edid mutableCopy];
    uint8_t *c = copy.mutableBytes;
    BOOL changed = NO;
    NSMutableSet *touchedBlocks = [NSMutableSet set];
    for (int n = 0; n < before->hfCount; n++) {
        const HFBlock *h = &before->hf[n];
        if (hfLevel(h) <= limit) continue;
        if (limit < kLevel20) { c[h->header + 5] = 0; c[h->header + 6] &= 0x17; }
        c[h->header + 7] &= 0x0F;
        for (int k = 11; k <= 13; k++) if (h->length >= k) c[h->header + k] = 0;
        [touchedBlocks addObject:@(h->extensionBlock)];
        changed = YES;
    }
    if (!changed) {
        *why = [NSString stringWithFormat:@"The EDID offers nothing above HDMI %@, so there is nothing to change.", levelName(limit)];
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
    if (after->level > limit) { *why = selfCheck; return kExitMalformed; }
    const uint8_t *o = edid.bytes;
    for (NSUInteger i = 0; i < edid.length; i++) {
        if (o[i] == c[i]) continue;
        BOOL allowed = NO;
        for (NSNumber *block in touchedBlocks) if (i == (NSUInteger)block.intValue * 128 + 127) allowed = YES;
        for (int n = 0; n < before->hfCount; n++) {
            int h = before->hf[n].header;
            if ((int)i == h + 7 || (limit < kLevel20 && ((int)i == h + 5 || (int)i == h + 6)) || ((int)i >= h + 11 && (int)i <= h + 13 && (int)i <= h + before->hf[n].length)) allowed = YES;
        }
        if (!allowed) { *why = selfCheck; return kExitMalformed; }
        [offsets addObject:@(i)];
    }
    *result = copy;
    return 0;
}

static int runStrip(const char *inPath, const char *outPath, Level limit) {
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
    int code = limitEDID(edid, limit, &copy, &before, &after, offsets, &why);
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
                            @"maxTmdsMHz": @(h->maxTmdsMHz), @"frlBefore": @(h->frl), @"frlAfter": @(after.hf[n].frl), @"maxTmdsAfter": @(after.hf[n].maxTmdsMHz)}];
    }
    NSDictionary *result = @{@"changed": @YES, @"levelBefore": levelName(before.level), @"levelAfter": levelName(after.level), @"manufacturer": @(before.manufacturer),
                             @"edidVersion": [NSString stringWithFormat:@"%d.%d", before.major, before.minor],
                             @"extensions": @(before.extensions), @"hf": blocks, @"changedOffsets": offsets};
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:nil];
    fwrite(json.bytes, 1, json.length, stdout); putchar('\n');
    return 0;
}

#pragma mark - Device verbs: status, limit, ensure
// Every path is testable with --snapshot (no private call, no hint written).

static const unsigned kBlackmagic = 2468;            // EDID manufacturer BMD: its first choice is a mode no card captures
static const int kApplyDeadline = 32;                // the helper exits within 33 s even if a call hangs
static const int kGuardWindow = 60, kGuardLimit = 3; // loop guard: 3 applies in 60 s, the 4th is refused
static const double kRefreshTolerance = 0.02;        // 59.94 is never taken for 60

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
static NSDictionary *dictionaryIn(id value) { return [value isKindOfClass:[NSDictionary class]] ? value : nil; }
static NSArray *dictionariesIn(id value) {
    NSMutableArray *list = [NSMutableArray array];
    if ([value isKindOfClass:[NSArray class]]) for (id m in value) if (dictionaryIn(m)) [list addObject:m];
    return list;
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

#pragma mark Snapshot and services

static BOOL isDryRun(void) { return gDisplayOptions.dryRun || gDisplayOptions.snapshotPath; }

static NSDictionary *snapshotRoot(void) {
    if (!gDisplayOptions.snapshotPath) return nil;
    NSData *data = [NSData dataWithContentsOfFile:@(gDisplayOptions.snapshotPath)];
    return dictionaryIn(data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil) ?: @{};
}

static time_t clockNow(NSDictionary *root) {
    id now = root[@"now"];
    return [now isKindOfClass:[NSNumber class]] ? (time_t)[now longLongValue] : time(NULL);
}

// How macOS says each external display is connected: "HDMI", "DP"... by vendor and product. A monitor on DisplayPort often has
// an HDMI block in its EDID too, so the EDID alone cannot tell.
static NSDictionary *liveTransports(void) {
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    for (NSString *name in @[@"IOMobileFramebufferShim", @"AppleCLCD2"]) {
        io_iterator_t it = 0;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(name.UTF8String), &it) != KERN_SUCCESS) continue;
        io_service_t entry;
        while ((entry = IOIteratorNext(it))) {
            NSDictionary *transport = dictionaryIn(CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, CFSTR("Transport"), kCFAllocatorDefault, 0)));
            NSDictionary *attributes = dictionaryIn(CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, CFSTR("DisplayAttributes"), kCFAllocatorDefault, 0)));
            NSDictionary *product = dictionaryIn(attributes[@"ProductAttributes"]);
            if ([transport[@"Downstream"] isKindOfClass:[NSString class]] && product) {
                NSString *key = [NSString stringWithFormat:@"%u-%u", numberOf(product, @"LegacyManufacturerID"), numberOf(product, @"ProductID")];
                if (![found[key] isEqual:@"HDMI"]) found[key] = transport[@"Downstream"]; // two of one model: HDMI wins, the pair is ambiguous anyway
            }
            IOObjectRelease(entry);
        }
        IOObjectRelease(it);
    }
    return found;
}

// External AV services with their live EDID. Snapshot: the "avServices" list. Live: DCPAVServiceProxy entries.
static NSArray *loadServices(NSDictionary *root) {
    NSMutableArray *list = [NSMutableArray array];
    if (root) {
        for (NSDictionary *entry in dictionariesIn(root[@"avServices"])) {
            NSMutableData *bytes = [NSMutableData data];
            NSString *text = [entry[@"edid"] isKindOfClass:[NSString class]] ? entry[@"edid"] : @"";
            if (!decodeHex([text dataUsingEncoding:NSASCIIStringEncoding], bytes)) bytes = [NSMutableData data];
            [list addObject:@{@"location": entry[@"location"] ?: @"", @"transport": entry[@"transport"] ?: @"", @"edid": bytes}];
        }
        return list;
    }
    NSDictionary *transports = liveTransports();
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) != KERN_SUCCESS) return list;
    io_service_t entry;
    while ((entry = IOIteratorNext(it))) {
        CFTypeRef location = IORegistryEntrySearchCFProperty(entry, kIOServicePlane, CFSTR("Location"), kCFAllocatorDefault, kIORegistryIterateRecursively);
        BOOL external = location && CFGetTypeID(location) == CFStringGetTypeID() && CFStringCompare(location, CFSTR("External"), 0) == kCFCompareEqualTo;
        if (location) CFRelease(location);
        if (external) {
            CFTypeRef av = avCreate(kCFAllocatorDefault, entry);
            CFDataRef raw = NULL;
            if (av && avCopyEDID(av, &raw) == kIOReturnSuccess && raw) {
                NSData *edid = CFBridgingRelease(raw); const uint8_t *b = edid.bytes;
                NSString *key = edid.length < 128 ? @"" : [NSString stringWithFormat:@"%u-%u", (unsigned)b[8] << 8 | b[9], b[10] | (unsigned)b[11] << 8];
                [list addObject:@{@"location": @"External", @"transport": transports[key] ?: @"", @"edid": edid, @"av": CFBridgingRelease(av)}];
            } else if (av) CFRelease(av);
        }
        IOObjectRelease(entry);
    }
    IOObjectRelease(it);
    return list;
}

#pragma mark Modes

static NSDictionary *modeDictionary(CGDisplayModeRef mode) {
    return @{@"width": @(CGDisplayModeGetWidth(mode)), @"height": @(CGDisplayModeGetHeight(mode)),
             @"pixelWidth": @(CGDisplayModeGetPixelWidth(mode)), @"pixelHeight": @(CGDisplayModeGetPixelHeight(mode)),
             @"refresh": @(CGDisplayModeGetRefreshRate(mode))};
}
static NSDictionary *plainMode(int width, int height, double refresh) {
    return @{@"width": @(width), @"height": @(height), @"pixelWidth": @(width), @"pixelHeight": @(height), @"refresh": @(refresh)};
}

static BOOL sameMode(NSDictionary *a, NSDictionary *b) {
    if (!a || !b) return NO;
    for (NSString *key in @[@"width", @"height", @"pixelWidth", @"pixelHeight"]) if (numberOf(a, key) != numberOf(b, key)) return NO;
    return fabs([a[@"refresh"] doubleValue] - [b[@"refresh"] doubleValue]) <= kRefreshTolerance;
}

static NSInteger pickMode(NSArray *modes, NSDictionary *wanted) {
    for (NSUInteger i = 0; i < modes.count; i++) if (sameMode(modes[i], wanted)) return (NSInteger)i;
    return -1;
}

// "3840x2160/3840x2160@60": points, pixels, refresh.
static NSDictionary *parseMode(const char *text) {
    int w, h, pw, ph, end = 0; double hz;
    if (sscanf(text, "%5dx%5d/%5dx%5d@%lf%n", &w, &h, &pw, &ph, &hz, &end) != 5 || text[end] || w <= 0 || h <= 0 || pw <= 0 || ph <= 0 || !(hz >= 0 && hz < 1000)) return nil;
    return @{@"width": @(w), @"height": @(h), @"pixelWidth": @(pw), @"pixelHeight": @(ph), @"refresh": @(hz)};
}

// The public mode for `wanted`, retained, or NULL.
static CGDisplayModeRef copyPublicMode(CGDirectDisplayID display, NSDictionary *wanted) {
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, NULL);
    CGDisplayModeRef found = NULL;
    for (CFIndex i = 0; modes && !found && i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if (sameMode(modeDictionary(mode), wanted)) found = CGDisplayModeRetain(mode);
    }
    if (modes) CFRelease(modes);
    return found;
}

// The public list leaves out modes that System Settings offers, 3840x2160 with one pixel per point among them (measured). The window
// server's own list has them. Returns its number for the mode, or -1. The refresh rate there is a whole number, 59.94 is 59.
typedef struct { uint32_t mode, flags, width, height, depth, a[42]; uint16_t b, refresh; uint32_t c[4]; float density; } WindowServerMode;
static int windowServerMode(CGDirectDisplayID display, NSDictionary *wanted) {
    CGError (*countModes)(CGDirectDisplayID, int *) = dlsym(RTLD_DEFAULT, "CGSGetNumberOfDisplayModes");
    CGError (*describe)(CGDirectDisplayID, int, void *, int) = dlsym(RTLD_DEFAULT, "CGSGetDisplayModeDescriptionOfLength");
    int count = 0;
    if (!countModes || !describe || countModes(display, &count) != kCGErrorSuccess) return -1;
    for (int i = 0; i < count; i++) {
        WindowServerMode m = {0};
        if (describe(display, i, &m, sizeof(m)) != kCGErrorSuccess || m.width != numberOf(wanted, @"width") || m.height != numberOf(wanted, @"height")) continue;
        if (lround(m.width * m.density) == (long)numberOf(wanted, @"pixelWidth") && m.refresh == (int)([wanted[@"refresh"] doubleValue] + kRefreshTolerance)) return (int)m.mode;
    }
    return -1;
}

static NSDictionary *liveCurrentMode(CGDirectDisplayID display) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (!mode) return nil;
    NSDictionary *d = modeDictionary(mode);
    CGDisplayModeRelease(mode);
    return d;
}

// A picture a capture card can take: a video size, one pixel per point.
static BOOL isVideoMode(NSDictionary *m) {
    unsigned w = numberOf(m, @"width"), h = numberOf(m, @"height");
    if (w != numberOf(m, @"pixelWidth") || h != numberOf(m, @"pixelHeight")) return NO;
    return (w == 1280 && h == 720) || (w == 1920 && h == 1080) || (w == 2048 && h == 1080) || (w == 3840 && h == 2160) || (w == 4096 && h == 2160);
}

// The resolution belongs to System Settings: after an apply the one the user had is put back. Without one, or when the limited link
// does not offer it, the Mac's own choice stays, except on a Blackmagic input, where it is 1920x1200 and no card takes it.
static NSDictionary *captureMode(NSDictionary *current, unsigned vendor) {
    return vendor == kBlackmagic && !isVideoMode(current) ? plainMode(1920, 1080, 60) : nil;
}

#pragma mark Hint (this boot session) and loop guard

static NSString *hdmiHintPath(void) { return [displayStateDirectory() stringByAppendingPathComponent:@"hdmi.json"]; }

// Device id -> what was applied to it. Valid only inside the boot session that wrote it.
static NSDictionary *loadHints(NSString *bootID) {
    NSData *data = [NSData dataWithContentsOfFile:hdmiHintPath()];
    NSDictionary *file = dictionaryIn(data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil);
    return [file[@"bootId"] isEqual:bootID] ? dictionaryIn(file[@"devices"]) ?: @{} : @{};
}

static BOOL writeHint(NSString *bootID, NSString *device, NSDictionary *hint) {
    NSMutableDictionary *devices = [loadHints(bootID) mutableCopy];
    devices[device] = hint; // nil removes it
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"bootId": bootID, @"devices": devices} options:NSJSONWritingSortedKeys error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:displayStateDirectory() withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    return [data writeToFile:hdmiHintPath() atomically:YES];
}

static NSString *edidDigest(NSData *edid) {
    uint8_t d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(edid.bytes, (CC_LONG)edid.length, d);
    NSMutableString *text = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [text appendFormat:@"%02x", d[i]];
    return text;
}

static NSArray *recentApplies(NSDictionary *hint, time_t now) {
    NSMutableArray *recent = [NSMutableArray array];
    if (![hint[@"applies"] isKindOfClass:[NSArray class]]) return recent;
    for (id t in hint[@"applies"]) if ([t isKindOfClass:[NSNumber class]] && now - [t longLongValue] < kGuardWindow && now - [t longLongValue] >= 0) [recent addObject:t];
    return recent;
}

// The bytes a limit replaced, by offset. Only those are kept: the whole EDID could hold a serial number.
static NSDictionary *undoFor(NSData *original, NSData *limited) {
    NSMutableDictionary *undo = [NSMutableDictionary dictionary];
    const uint8_t *o = original.bytes, *l = limited.bytes;
    for (NSUInteger i = 0; i < original.length && i < limited.length; i++) if (o[i] != l[i]) undo[[NSString stringWithFormat:@"%lu", (unsigned long)i]] = @(o[i]);
    return undo;
}
// The device's own EDID, or nil when the record does not fit.
static NSData *undoneEDID(NSData *live, NSDictionary *undo) {
    if (!undo) return nil;
    NSMutableData *copy = [[live mutableCopy] autorelease];
    uint8_t *c = copy.mutableBytes;
    for (id key in undo) {
        if (![key isKindOfClass:[NSString class]] || ![undo[key] isKindOfClass:[NSNumber class]]) return nil;
        NSInteger at = [key integerValue], value = [undo[key] integerValue];
        if (at < 128 || (NSUInteger)at >= copy.length || value < 0 || value > 255) return nil;
        c[at] = (uint8_t)value;
    }
    ParsedEDID parsed; NSString *why = nil;
    return parseEDID(c, copy.length, &parsed, &why) ? nil : copy;
}

#pragma mark Devices

// One connected HDMI device: its AV service, its display (nil while the input is dark) and what this app did to it.
@interface HDMIDevice : NSObject
@property (retain) NSString *identifier, *name, *problem;
@property (retain) NSData *edid, *original; // what macOS uses now, and what the device itself sent
@property unsigned vendor, product;
@property Level level, native;   // what the live EDID offers, and what the device offers without our limit
@property Level limit;           // the limit in force, or none
@property BOOL pending, ambiguous;
@property (retain) NSDictionary *service, *display, *hint;
@end
@implementation HDMIDevice
@end

static NSArray *displaysOf(NSArray *displays, HDMIDevice *device) {
    NSMutableArray *found = [NSMutableArray array];
    for (NSDictionary *d in displays)
        if (!flagOf(d, @"builtin") && numberOf(d, @"vendor") == device.vendor && numberOf(d, @"model") == device.product) [found addObject:d];
    return found;
}

// Every external service that macOS says is HDMI. An input that went dark may have lost that word; then our own hint vouches for it.
static NSArray<HDMIDevice *> *findDevices(NSArray *services, NSArray *displays, NSDictionary *hints) {
    NSMutableArray<HDMIDevice *> *found = [NSMutableArray array];
    for (NSDictionary *service in services) {
        if (![service[@"location"] isEqual:@"External"]) continue;
        ParsedEDID parsed; NSString *why = nil;
        int code = parseEDID([service[@"edid"] bytes], [service[@"edid"] length], &parsed, &why);
        if (!parsed.vendor) continue; // not even a base block
        HDMIDevice *device = [HDMIDevice new];
        device.identifier = [NSString stringWithFormat:@"%s-%04X", parsed.manufacturer, parsed.product];
        device.vendor = parsed.vendor; device.product = parsed.product; device.edid = device.original = service[@"edid"]; device.service = service;
        NSArray *screens = displaysOf(displays, device);
        NSDictionary *hint = dictionaryIn(hints[device.identifier]);
        NSString *transport = service[@"transport"];
        if (![transport isEqual:@"HDMI"] && !([transport isEqual:@""] && !screens.count && hint)) continue;
        if (!code && !parsed.level) continue; // DVI: there is no HDMI mode to choose
        NSString *name = [@(parsed.name) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        device.name = name.length ? name : [NSString stringWithFormat:@"%s display", parsed.manufacturer];
        device.problem = code ? why : nil; device.hint = hint;
        device.level = device.native = code ? kLevelNone : parsed.level;
        // macOS returns the injected EDID byte for byte (measured), so another device of the same model is never taken for ours.
        // After a change that macOS did not take, the EDID before it is still in use: `previous` describes that one.
        NSDictionary *record = nil, *previous = dictionaryIn(hint[@"previous"]);
        if (!code && [hint[@"edidSHA256"] isEqual:edidDigest(device.edid)]) { record = hint; device.pending = flagOf(hint, @"modePending"); }
        else if (!code && [previous[@"edidSHA256"] isEqual:edidDigest(device.edid)]) record = previous;
        if (record) {
            device.limit = levelNamed(record[@"limit"]);
            NSData *original = undoneEDID(device.edid, dictionaryIn(record[@"undo"]));
            if (original) { device.original = original; parseEDID(original.bytes, original.length, &parsed, &why); device.native = parsed.level; }
        }
        device.display = screens.firstObject; device.ambiguous = screens.count > 1;
        HDMIDevice *twin = nil;
        for (HDMIDevice *other in found) if ([other.identifier isEqual:device.identifier]) twin = other;
        if (twin) twin.ambiguous = YES; else [found addObject:device];
    }
    return found;
}

typedef struct { NSString *bootID; NSArray *displays; NSArray<HDMIDevice *> *devices; NSDictionary *root; time_t now; } Context;

static int loadContext(Context *ctx) {
    ctx->root = snapshotRoot();
    if (gDisplayOptions.snapshotPath && !ctx->root.count) return refuse(kExitUsage, @"The display snapshot could not be read.");
    NSString *bootID = nil;
    ctx->displays = displaysSnapshot(&bootID); ctx->bootID = bootID;
    if (!ctx->displays) return refuse(kExitUsage, @"The display snapshot could not be read.");
    ctx->now = clockNow(ctx->root);
    ctx->devices = findDevices(loadServices(ctx->root), ctx->displays, loadHints(ctx->bootID));
    return 0;
}

// The one connected HDMI device with this id. Returns 0 or the exit code (with a sentence already printed).
static int selectDevice(Context *ctx, NSString *identifier, HDMIDevice **device) {
    int code = loadContext(ctx);
    if (code) return code;
    for (HDMIDevice *d in ctx->devices) if ([d.identifier isEqual:identifier]) *device = d;
    if (!*device) return refuse(kExitNone, @"This HDMI device is not connected.");
    if ((*device).ambiguous) return refuse(kExitAmbiguous, @"Two devices of this model are connected. Leave one connected to change its HDMI version.");
    if ((*device).problem) return refuse(kExitMalformed, (*device).problem);
    return 0;
}

static NSArray *remainingWithout(Context *ctx, HDMIDevice *device) { return displaysRemaining(ctx->displays, device.display ?: @{@"id": @(UINT32_MAX)}); }
static NSString *const kNothingRemains = @"Refused: this is the only active display, and it could stay dark. Connect or open another display first.";

// Waits until the display has gone away or changed its id (it usually drops and returns after a new EDID), for at most
// `dropSeconds`; then until it is online again. Bounded, 50 ms sleeps. Returns the display, or nil.
static NSDictionary *waitForDisplayBack(HDMIDevice *device, double dropSeconds, double totalSeconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:totalSeconds];
    displayWaitUntil(^BOOL(NSArray *now) {
        NSArray *d = displaysOf(now, device);
        return d.count != 1 || ![d[0][@"id"] isEqual:device.display[@"id"]];
    }, dropSeconds);
    __block NSDictionary *back = nil;
    displayWaitUntil(^BOOL(NSArray *now) { NSArray *d = displaysOf(now, device); back = d.count == 1 ? d[0] : nil; return back != nil; }, MAX(0.5, [end timeIntervalSinceNow]));
    return back;
}

#pragma mark Verbs

static NSString *const kDidNotComeBack = @"The display did not come back. Choose the HDMI version again, or replug the HDMI cable once.";

static int statusVerb(void) {
    if (!gDisplayOptions.snapshotPath && !loadPrivateCalls()) return refuse(kExitNoCall, kNoCallSentence);
    Context ctx = {0};
    int code = loadContext(&ctx);
    if (code) return code;
    NSMutableArray *list = [NSMutableArray array];
    for (HDMIDevice *d in ctx.devices) {
        NSDictionary *mode = !d.display ? nil : gDisplayOptions.snapshotPath ? dictionaryIn(d.display[@"currentMode"]) : liveCurrentMode(numberOf(d.display, @"id"));
        [list addObject:@{@"id": d.identifier, @"name": d.name, @"dark": @((BOOL)(d.display == nil)), @"ambiguous": @(d.ambiguous), @"pending": @(d.pending),
                          @"level": levelName(d.level) ?: [NSNull null], @"native": levelName(d.native) ?: [NSNull null],
                          @"limit": levelName(d.limit) ?: [NSNull null], @"mode": mode ?: [NSNull null]}];
    }
    printJSONLine(@{@"devices": list});
    return 0;
}

// Sets the mode for this session if the Mac offers it.
static BOOL setLiveMode(CGDirectDisplayID display, NSDictionary *wanted) {
    CGError (*configure)(CGDisplayConfigRef, CGDirectDisplayID, int) = dlsym(RTLD_DEFAULT, "CGSConfigureDisplayMode");
    CGDisplayModeRef mode = copyPublicMode(display, wanted);
    int number = mode || !configure ? -1 : windowServerMode(display, wanted);
    CGDisplayConfigRef config = NULL;
    CGError error = kCGErrorFailure;
    if ((mode || number >= 0) && CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
        error = mode ? CGConfigureDisplayWithDisplayMode(config, display, mode, NULL) : configure(config, display, number);
        if (error == kCGErrorSuccess) error = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
        else CGCancelDisplayConfiguration(config);
    }
    if (mode) CGDisplayModeRelease(mode);
    return error == kCGErrorSuccess;
}

// `limit` is the user's click and also works on a dark input; `ensure` is automatic and never touches one. Both work in both
// directions: the wanted EDID is always made from the device's own one, and at 2.1 it is that one, byte for byte. It is given to macOS as
// a virtual EDID too: taking the virtual one away instead leaves the display dark until a replug (measured).
// Both do nothing when macOS already uses the wanted EDID: applying again cuts the picture for about 3 s.
static int changeVerb(NSString *identifier, Level limit, NSDictionary *wanted, BOOL ensure) {
    BOOL snapshot = gDisplayOptions.snapshotPath != NULL, dry = isDryRun();
    loadPrivateCalls();
    if (!avCreate || !avCopyEDID || !avSetVirtualEDID) return refuse(kExitNoCall, kNoCallSentence);
    if (!dry) displayStartWatchdog(kApplyDeadline); // before the first private call
    Context ctx = {0}; HDMIDevice *device = nil;
    int code = selectDevice(&ctx, identifier, &device);
    if (code) return code;
    if (!displayAcquireLock()) return refuse(kExitBusy, @"Another display change is in progress.");

    NSData *target = device.original; ParsedEDID before, after; NSString *why = nil;
    code = limitEDID(device.original, limit, &target, &before, &after, [NSMutableArray array], &why);
    if (code && code != kExitNothing) return refuse(code, why);
    BOOL limited = !code, dark = device.display == nil, needsChange = ![target isEqual:device.edid];
    NSString *state = needsChange ? @"needs-change" : device.limit ? @"in-force" : @"not-needed";
    if (dark && ensure) return refuse(kExitNone, @"The HDMI device is connected but has no display.");
    BOOL willApply = needsChange || (dark && device.hint); // a dark input has no picture to cut, and applying again brings it back
    if (dark && !willApply) return refuse(kExitNone, @"The HDMI device is connected but has no display. Replug the HDMI cable.");
    BOOL modeWork = willApply || device.pending;
    NSArray *remaining = remainingWithout(&ctx, device), *recent = recentApplies(device.hint, ctx.now);
    if (willApply && !remaining.count) return refuse(kExitRefused, kNothingRemains);
    if (ensure && willApply && recent.count >= kGuardLimit) return refuse(kExitLooping, @"The HDMI version could not be kept. Replug the HDMI cable.");

    NSMutableDictionary *out = [@{@"state": state, @"limit": levelName(limit), @"willApply": @(willApply), @"modeToSet": [NSNull null],
                                  @"displayID": device.display[@"id"] ?: [NSNull null], @"remaining": remaining, @"changed": @NO, @"edidSHA256": edidDigest(target)} mutableCopy];
    if (dry) {
        if (snapshot && modeWork && !dark) { // what the Mac shows after the apply, when the snapshot says so
            NSDictionary *d = device.display, *after = dictionaryIn(willApply ? d[@"modeAfterApply"] : nil) ?: dictionaryIn(d[@"currentMode"]);
            NSArray *modes = dictionariesIn(willApply && d[@"modesAfterApply"] ? d[@"modesAfterApply"] : d[@"modes"]);
            BOOL lost = wanted && !sameMode(wanted, after) && pickMode(modes, wanted) < 0;
            NSDictionary *target = !wanted || lost ? captureMode(after, device.vendor) : sameMode(wanted, after) ? nil : wanted;
            if (target && pickMode(modes, target) >= 0) out[@"modeToSet"] = target;
            out[@"modeRestored"] = lost ? @NO : @YES; // not @(!lost): that is a number, not a JSON boolean
        }
        out[@"dryRun"] = @YES; printJSONLine(out);
        return 0;
    }

    // Live. Nothing below runs in a test.
    NSMutableDictionary *hint = [device.hint ?: @{} mutableCopy];
    NSDictionary *screen = device.display;
    if (willApply) {
        // The hint comes first: without it the limit could not be recognised later and the loop guard would have no memory.
        NSMutableDictionary *previous = [@{@"edidSHA256": edidDigest(device.edid), @"undo": undoFor(device.original, device.edid)} mutableCopy];
        if (device.limit) previous[@"limit"] = levelName(device.limit);
        hint[@"previous"] = previous;
        hint[@"limit"] = limited ? levelName(limit) : nil; hint[@"undo"] = undoFor(device.original, target);
        hint[@"edidSHA256"] = edidDigest(target); hint[@"modePending"] = @YES;
        hint[@"applies"] = ensure ? [recent arrayByAddingObject:@((long long)ctx.now)] : recent; // a click is no loop
        if (!writeHint(ctx.bootID, identifier, hint)) return refuse(kExitNoCall, @"MonitorSwitch could not save its state, so nothing was changed. Check the free disk space.");
        IOReturn result = avSetVirtualEDID((__bridge CFTypeRef)device.service[@"av"], 1, (__bridge CFDataRef)target);
        if (result != kIOReturnSuccess) {
            writeHint(ctx.bootID, identifier, device.hint); // an earlier limit is still in force
            return refuse(kExitNoCall, [NSString stringWithFormat:@"macOS refused the HDMI change (error 0x%x).", result]);
        }
        // The way up held the call itself for 7 s (measured). The rest of the deadline belongs to the check of the EDID (2 s), the last
        // mode (4 + 2 s) and the capture mode (1 s).
        if (!(screen = waitForDisplayBack(device, 3.0, kApplyDeadline - 18))) return refuse(kExitTimeout, kDidNotComeBack);
        if (!displayWaitUntil(^BOOL(NSArray *now) {
            for (HDMIDevice *d in findDevices(loadServices(nil), now, loadHints(ctx.bootID))) if ([d.identifier isEqual:identifier]) return [d.edid isEqual:target];
            return NO;
        }, 2.0)) return refuse(kExitTimeout, @"macOS did not keep the HDMI version. Try again, or replug the HDMI cable.");
        out[@"state"] = @"in-force"; out[@"changed"] = @YES;
    }
    if (modeWork) {
        CGDirectDisplayID display = numberOf(screen, @"id");
        // The list of a new link can fill in a moment after the display is online, so a mode is tried for a while.
        BOOL (^put)(NSDictionary *, double, double) = ^BOOL(NSDictionary *mode, double tries, double settles) {
            if (sameMode(liveCurrentMode(display), mode)) return YES;
            if (!displayWaitUntil(^BOOL(NSArray *unused) { return setLiveMode(display, mode); }, tries)) return NO;
            out[@"changed"] = @YES;
            return displayWaitUntil(^BOOL(NSArray *unused) { return sameMode(liveCurrentMode(display), mode); }, settles);
        };
        BOOL restored = !wanted || put(wanted, 4.0, 2.0);
        NSDictionary *capture = !wanted || !restored ? captureMode(liveCurrentMode(display), device.vendor) : nil;
        if (capture) put(capture, wanted ? 0.2 : 4.0, 0.8);
        out[@"modeRestored"] = @(restored);
        hint[@"modePending"] = @NO; writeHint(ctx.bootID, identifier, hint);
        out[@"mode"] = liveCurrentMode(display) ?: [NSNull null]; out[@"displayID"] = @(display);
    }
    printJSONLine(out);
    return 0;
}

int runHDMIVerb(int count, const char **args) {
    const char *verb = count ? args[0] : "";
    if (count == 1 && !strcmp(verb, "status")) return statusVerb();
    if ((count == 3 || count == 4) && !strcmp(verb, "strip")) {
        Level limit = count == 4 ? levelNamed(@(args[3])) : kLevel20;
        if (limit) return runStrip(args[1], args[2], limit);
    }
    BOOL ensure = !strcmp(verb, "ensure");
    if ((ensure || !strcmp(verb, "limit")) && (count == 3 || (count == 5 && !strcmp(args[3], "--mode")))) {
        Level limit = levelNamed(@(args[2]));
        NSDictionary *wanted = count == 5 ? parseMode(args[4]) : nil;
        if (limit && (count == 3 || wanted)) return changeVerb(@(args[1]), limit, wanted, ensure);
    }
    fprintf(stderr, "Usage: ddc-bridge hdmi status | limit ID 2.1|2.0|1.4 [--mode WxH/PWxPH@HZ] [--dry-run] | ensure ID 2.1|2.0|1.4 [--mode ...] | strip IN OUT [2.0|1.4]\n");
    return kExitUsage;
}
