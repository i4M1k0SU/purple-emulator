// The runner: the cases from the section, their lines, and the files.
//
// Every line goes to NSLog with the prefix "devprobe: " -- on a device to the
// system log, under Purple Emulator to Documents/ios32.log -- and to
// <stem>.jsonl in NSTemporaryDirectory() and in the Documents directory, each
// line written and flushed as it is made, so a run that dies keeps what it
// said. The stem is "devprobe", and "devprobe-traps" for a build of traps
// (build.py --traps: Info.plist's DevprobeRuns is "traps"), whose run is the
// trap cases and nothing else.
//
// What the run has got to is in Documents/<stem>-progress, written and
// synced before each case and each step of one and when a case is over, and
// removed when the run reaches its end. A launch that finds it -- written by
// the same bundle and the same executable, its output still there -- appends
// to the output, says what died and goes on after it (runner_core.c decides
// where), and does not say the meta line again, which compare.py reads as
// the beginning of a run. A process that dies in a step loses that step; one
// that dies outside any, the rest of its case.
//
// A launch may ask for some cases alone (DPOpenOutput, runner.h): by
// `only=NAME` in the URL it was opened with -- `uiopen
// 'devprobe://?only=NAME'` on the device -- or by the first line of
// Documents/devprobe-only, which is how a launcher that opens no URL, as
// Purple Emulator's autolaunch, asks. Its files are <stem>-only-NAME.jsonl
// and <stem>-only-NAME-progress, so that neither a run of every case nor one
// of other cases is written over; a case of a launch of its own
// (DP_ALONE_CASE) is run only so, as the one case of its launch.
//
// The JSON is put together here by hand rather than by NSJSONSerialization:
// what is being measured is the bridge, and the lines that report it should
// go through as little of it as they can.

#import <UIKit/UIKit.h>
#include <fcntl.h>
#include <locale.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <dlfcn.h>
#include <mach-o/loader.h>
#include <sys/sysctl.h>

#import "devprobe.h"
#import "runner.h"
#include "runner_core.h"

_Static_assert(DPPhaseLaunch == 0 && DPPhaseRunning == 1 && DPPhaseTrap == 2 && DPPhaseAlone == 3,
               "runner_core.c's phases");

extern const DPCaseEntry dp_cases_start __asm("section$start$__DATA$__devprobe");
extern const DPCaseEntry dp_cases_end __asm("section$end$__DATA$__devprobe");

// The executable's own header, which the linker names. dyld's answer of the
// SDK the program was linked against (libdyld's since iOS 6, declared in no
// public header) is looked up by name rather than imported, so that a system
// or an emulator without it still runs every case: an import it cannot bind
// would end the launch there.
extern const struct mach_header _mh_execute_header;

@interface DPCase : NSObject {
  @public
    const DPCaseEntry *_entry;
    size_t _position;        // in the run order
    NSInteger _holds;
    BOOL _returned;
    BOOL _over;
    NSMutableArray *_events;
    void (^_whenOver)(void);
    CFAbsoluteTime _touched; // when it began, or last went on (DPChunks)
    long _step;              // the steps it has begun, those passed over among them
    long _skipThrough;       // a resumed case passes over its steps up to this one
}
@end

@implementation DPCase
@end

static FILE *gFiles[2];
static NSUInteger gLines;
// A build of traps, whose run is the trap cases.
static BOOL gTraps;
static NSString *gBundle;
static char gUUID[40];
static NSString *gProgressPath;
// The run order, and the position the next case is at.
static const DPCaseEntry **gOrder;
static size_t gOrderCount;
static size_t gNext;
static DPResume gResume;
// What the launch asked for, nil for every case; the file that asked, which
// the end of the run removes; how many cases it asked for and did not run.
static NSString *gOnly;
static NSString *gOnlyFile;
static size_t gPassedOver;

// ------------------------------------------------------------------ output

static NSString *machine(void) {
    char buf[64] = {0};
    size_t n = sizeof buf - 1;
    if (sysctlbyname("hw.machine", buf, &n, NULL, 0) != 0) return @"";
    return [NSString stringWithUTF8String:buf] ?: @"";
}

// A line to the files, and to the log as `logged` says it.
static void emitTo(NSString *line, NSString *logged) {
    NSLog(@"devprobe: %@", logged);
    const char *utf8 = line.UTF8String;
    for (int i = 0; i < 2; i++) {
        if (!gFiles[i]) continue;
        fputs(utf8, gFiles[i]);
        fputc('\n', gFiles[i]);
        fflush(gFiles[i]);
    }
}

static void emit(NSString *line) { emitTo(line, line); }

static NSString *versionString(uint32_t v) {
    return (v & 0xFF) ? [NSString stringWithFormat:@"%u.%u.%u", v >> 16, (v >> 8) & 0xFF, v & 0xFF]
                      : [NSString stringWithFormat:@"%u.%u", v >> 16, (v >> 8) & 0xFF];
}

// A load command of the running executable, read from the header in memory,
// so that it is this binary's and not what the bundle was meant to be.
static const struct load_command *ownCommand(uint32_t cmd) {
    const struct mach_header *h = &_mh_execute_header;
    const uint8_t *p = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == cmd) return lc;
        p += lc->cmdsize;
    }
    return NULL;
}

// LC_VERSION_MIN_IPHONEOS: the system the executable asks for and the SDK it
// says it was linked against, which is what a variant built with build.py
// --sdk changes and what UIKit of the device reads.
static BOOL ownVersionMin(uint32_t *version, uint32_t *sdk) {
    const struct version_min_command *vm =
        (const struct version_min_command *)ownCommand(LC_VERSION_MIN_IPHONEOS);
    if (!vm) return NO;
    *version = vm->version;
    *sdk = vm->sdk;
    return YES;
}

// LC_UUID as hex: which executable wrote a progress file. The variants of
// one build are the same executable but for their LC_VERSION_MIN_IPHONEOS.
static void ownUUID(char *out, size_t size) {
    out[0] = 0;
    const struct uuid_command *u = (const struct uuid_command *)ownCommand(LC_UUID);
    if (!u || size < 33) return;
    for (int i = 0; i < 16; i++) snprintf(out + 2 * i, 3, "%02x", u->uuid[i]);
}

static void makeOrder(void) {
    const size_t n = (size_t)(&dp_cases_end - &dp_cases_start);
    int *phases = calloc(n + 1, sizeof *phases);
    const char **names = calloc(n + 1, sizeof *names);
    size_t *order = calloc(n + 1, sizeof *order);
    for (size_t i = 0; i < n; i++) {
        phases[i] = (&dp_cases_start)[i].phase;
        names[i] = (&dp_cases_start)[i].name;
    }
    gOrderCount = dp_run_order_selected(phases, names, n, gTraps, gOnly.UTF8String, order, &gPassedOver);
    gOrder = calloc(gOrderCount + 1, sizeof *gOrder);
    for (size_t i = 0; i < gOrderCount; i++) gOrder[i] = &dp_cases_start + order[i];
    free(phases);
    free(names);
    free(order);
}

// What the launch asks for: the URL's `only=`, or the first line of
// Documents/devprobe-only.
static void readAsked(NSURL *url, NSString *docs) {
    char buf[256];
    if (url && dp_only_from_query(url.query.UTF8String, buf, sizeof buf)) {
        gOnly = [NSString stringWithUTF8String:buf];
        return;
    }
    NSString *file = [docs stringByAppendingPathComponent:@"devprobe-only"];
    NSString *text = file ? [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL] : nil;
    NSString *line = [[text componentsSeparatedByString:@"\n"].firstObject
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (line.length) {
        gOnly = line;
        gOnlyFile = file;
    }
}

NSString *DPAskedFor(void) { return gOnly; }

// What the run has got to, written to a file of its own and moved over the
// last, so that a death in the middle of writing it leaves the last whole.
static void writeProgress(size_t position, const char *entry, long step, const char *name, BOOL isOver) {
    if (!gProgressPath) return;
    DPProgress p;
    memset(&p, 0, sizeof p);
    snprintf(p.bundle, sizeof p.bundle, "%s", gBundle.UTF8String ?: "");
    snprintf(p.uuid, sizeof p.uuid, "%s", gUUID);
    p.position = (long)position;
    snprintf(p.entry, sizeof p.entry, "%s", entry ?: "");
    p.step = step;
    snprintf(p.name, sizeof p.name, "%s", name ?: "");
    p.over = isOver;
    char text[1024];
    size_t len = dp_progress_format(&p, text, sizeof text);
    if (len >= sizeof text) len = sizeof text - 1;
    NSString *next = [gProgressPath stringByAppendingString:@".new"];
    const int fd = open(next.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    for (size_t at = 0; at < len;) {
        const ssize_t n = write(fd, text + at, len - at);
        if (n <= 0) break;
        at += (size_t)n;
    }
    fsync(fd);
    close(fd);
    rename(next.fileSystemRepresentation, gProgressPath.fileSystemRepresentation);
}

// A file appended to that ends in the middle of a line, cut by a death while
// it was written, gets the end of that line first.
static void endLine(FILE *f, NSString *path) {
    FILE *r = fopen(path.fileSystemRepresentation, "r");
    if (!r) return;
    if (fseek(r, -1, SEEK_END) == 0 && fgetc(r) != '\n') {
        fputc('\n', f);
        fflush(f);
    }
    fclose(r);
}

void DPOpenOutput(NSURL *launchURL) {
    NSBundle *main = [NSBundle mainBundle];
    gTraps = [[main objectForInfoDictionaryKey:@"DevprobeRuns"] isEqual:@"traps"];
    gBundle = main.bundleIdentifier ?: @"";
    ownUUID(gUUID, sizeof gUUID);
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                         NSUserDomainMask, YES).firstObject;
    readAsked(launchURL, docs);
    makeOrder();

    NSString *stem = gTraps ? @"devprobe-traps" : @"devprobe";
    if (gOnly) {
        char tail[256];
        dp_only_stem(gOnly.UTF8String, tail, sizeof tail);
        stem = [stem stringByAppendingFormat:@"-only-%s", tail];
    }
    NSString *file = [stem stringByAppendingPathExtension:@"jsonl"];
    NSMutableArray *paths = [NSMutableArray arrayWithObject:[NSTemporaryDirectory() stringByAppendingPathComponent:file]];
    NSString *inDocs = [docs stringByAppendingPathComponent:file];
    if (inDocs && ![inDocs isEqualToString:paths[0]]) [paths addObject:inDocs];
    gProgressPath = docs ? [docs stringByAppendingPathComponent:[stem stringByAppendingString:@"-progress"]] : nil;

    // Whether to go on: the progress file, and the output beside it, which a
    // run that goes on appends to and counts its lines in.
    NSString *kept = paths.lastObject;
    NSData *said = gProgressPath ? [NSData dataWithContentsOfFile:gProgressPath] : nil;
    DPProgress progress;
    int parsed = 0;
    if (said) {
        NSMutableData *text = [said mutableCopy];
        [text appendBytes:"" length:1];
        parsed = dp_progress_parse(text.bytes, &progress);
    }
    const char **names = calloc(gOrderCount + 1, sizeof *names);
    for (size_t i = 0; i < gOrderCount; i++) names[i] = gOrder[i]->name;
    dp_resume_decide(said ? &progress : NULL, parsed, gBundle.UTF8String, gUUID,
                     [[NSFileManager defaultManager] fileExistsAtPath:kept], names, gOrderCount, &gResume);
    free(names);
    if (!gResume.fresh) {
        NSData *text = [NSData dataWithContentsOfFile:kept];
        gLines = dp_count_case_lines(text.bytes, text.length);
    }
    gNext = gResume.position;

    NSMutableArray *opened = [NSMutableArray array];
    for (NSUInteger i = 0; i < paths.count; i++) {
        NSString *p = paths[i];
        [[NSFileManager defaultManager] createDirectoryAtPath:p.stringByDeletingLastPathComponent
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:NULL];
        gFiles[i] = fopen(p.fileSystemRepresentation, gResume.fresh ? "w" : "a");
        if (gFiles[i]) {
            [opened addObject:DPJStr(p)];
            if (!gResume.fresh) endLine(gFiles[i], p);
        } else {
            NSLog(@"devprobe: cannot write %@", p);
        }
    }

    if (!gResume.fresh) {
        if (gResume.died) {
            const DPCaseEntry *e = gOrder[gResume.diedAt];
            emit([NSString stringWithFormat:@"{\"case\":%@,\"kind\":%@,\"died\":true}", DPJCStr(gResume.diedName),
                                            DPJCStr(e->kind)]);
            gLines++;
        }
        emit(DPJObject(@"resume", DPJUInt(gResume.position),
                       @"entry", gResume.position < gOrderCount ? DPJCStr(gOrder[gResume.position]->name) : @"null",
                       @"step", DPJInt(gResume.skipThrough + 1), nil));
        return;
    }
    if (gResume.why[0]) NSLog(@"devprobe: a run begins afresh: %s", gResume.why);
    UIDevice *d = [UIDevice currentDevice];
    uint32_t minOS = 0, sdk = 0;
    BOOL versions = ownVersionMin(&minOS, &sdk);
    uint32_t (*programSdk)(void) = (uint32_t (*)(void))DPSym("dyld_get_program_sdk_version");
    NSString *dyldSdk = programSdk ? DPJStr(versionString(programSdk())) : @"null";
    NSString *meta = DPJObject(@"meta", DPJStr(@"devprobe"), @"format", DPJInt(3),
                               @"bundle", DPJStr(gBundle), @"runs", DPJStr(gTraps ? @"traps" : @"cases"),
                               @"sdk", versions ? DPJStr(versionString(sdk)) : @"null",
                               @"minOS", versions ? DPJStr(versionString(minOS)) : @"null",
                               @"dyldSdk", dyldSdk,
                               @"system", DPJStr([NSString stringWithFormat:@"%@ %@", d.systemName, d.systemVersion]),
                               @"machine", DPJStr(machine()), @"model", DPJStr(d.model), @"uuid", DPJCStr(gUUID),
                               @"files", DPJArray(opened), nil);
    if (gOnly) {
        // What was asked for, and what that is: the cases it runs and how
        // many others it named that a case of its own launch passed over.
        NSMutableArray *entries = [NSMutableArray array];
        for (size_t i = 0; i < gOrderCount; i++) [entries addObject:DPJCStr(gOrder[i]->name)];
        meta = [[meta substringToIndex:meta.length - 1]
            stringByAppendingFormat:@",%@:%@,%@:%@,%@:%@}", DPJStr(@"only"), DPJStr(gOnly), DPJStr(@"entries"),
                                    DPJArray(entries), DPJStr(@"passedOver"), DPJUInt(gPassedOver)];
        if (!gOrderCount) NSLog(@"devprobe: no case is named %@", gOnly);
    }
    emit(meta);
}

static NSString *jsonString(NSString *s) {
    // Byte by byte in C: UTF-8 past ASCII goes through as it is, which JSON
    // allows, and only the quote, the backslash and control characters are
    // escaped.
    const char *u = s.UTF8String ?: "";
    size_t n = strlen(u);
    char *out = malloc(n * 6 + 3), *o = out;
    *o++ = '"';
    for (const unsigned char *p = (const unsigned char *)u; *p; p++) {
        if (*p == '"' || *p == '\\') {
            *o++ = '\\';
            *o++ = (char)*p;
        } else if (*p < 0x20) {
            o += sprintf(o, "\\u%04x", *p);
        } else {
            *o++ = (char)*p;
        }
    }
    *o++ = '"';
    *o = 0;
    NSString *r = [NSString stringWithUTF8String:out];
    free(out);
    return r;
}

// Whether a line is said: not in the part of a resumed case its first run
// said already, which is everything before the step after the one it died in.
static BOOL says(DPCase *c) { return dp_line_said(c->_step, c->_skipThrough) != 0; }

static NSString *caseLine(DPCase *c, const char *name, BOOL ok, NSString *bytes, NSString *valueJSON) {
    NSMutableString *line = [NSMutableString stringWithFormat:@"{\"case\":%@,\"kind\":%@,\"value\":%@",
                                                              DPJCStr(name), DPJCStr(c->_entry->kind),
                                                              valueJSON ?: @"null"];
    if (bytes) [line appendFormat:@",\"bytes\":%@", DPJStr(bytes)];
    [line appendFormat:@",\"ok\":%@", DPJBool(ok)];
    // After the runner gave up on the case and went on: still said, and said
    // to be late, since what ran in between may have changed the answer.
    if (c->_over) [line appendString:@",\"late\":true"];
    [line appendString:@"}"];
    return line;
}

void DPReport(DPCase *c, const char *name, BOOL ok, NSString *bytes, NSString *valueJSON) {
    if (!says(c)) return;
    gLines++;
    emit(caseLine(c, name, ok, bytes, valueJSON));
}

void DPReportLarge(DPCase *c, const char *name, BOOL ok, NSString *bytes, NSString *valueJSON) {
    if (!says(c)) return;
    NSString *line = caseLine(c, name, ok, bytes, valueJSON);
    const char *utf8 = line.UTF8String;
    const size_t n = strlen(utf8);
    NSString *summary = [NSString
        stringWithFormat:@"{\"case\":%@,\"kind\":%@,\"large\":{\"length\":%lu,\"fnv1a64\":\"0x%016llx\"}}",
                         DPJCStr(name), DPJCStr(c->_entry->kind), (unsigned long)n,
                         (unsigned long long)dp_fnv1a64(utf8, n)];
    gLines++;
    emitTo(line, summary);
}

void DPSkip(DPCase *c, const char *name, const char *why) {
    if (!says(c)) return;
    gLines++;
    emit([NSString stringWithFormat:@"{\"case\":%@,\"kind\":%@,\"skip\":%@}", DPJCStr(name),
                                    DPJCStr(c->_entry->kind), DPJCStr(why)]);
}

// ------------------------------------------------------------------ JSON

NSString *DPJInt(long long v) { return [NSString stringWithFormat:@"%lld", v]; }
NSString *DPJUInt(unsigned long long v) { return [NSString stringWithFormat:@"%llu", v]; }
NSString *DPJBool(BOOL v) { return v ? @"true" : @"false"; }
NSString *DPJStr(NSString *s) { return s ? jsonString(s) : @"null"; }
NSString *DPJCStr(const char *s) { return s ? jsonString([NSString stringWithUTF8String:s]) : @"null"; }
NSString *DPJHex32(uint32_t v) { return [NSString stringWithFormat:@"\"0x%08x\"", v]; }
NSString *DPJHex64(uint64_t v) { return [NSString stringWithFormat:@"\"0x%016llx\"", v]; }

NSString *DPJDouble(double v) {
    if (isnan(v)) return @"\"nan\"";
    if (isinf(v)) return v > 0 ? @"\"inf\"" : @"\"-inf\"";
    char buf[40];
    snprintf(buf, sizeof buf, "%.17g", v);
    return [NSString stringWithUTF8String:buf];
}

NSString *DPJObject(NSString *key, ...) {
    NSMutableString *out = [NSMutableString stringWithString:@"{"];
    va_list ap;
    va_start(ap, key);
    BOOL first = YES;
    for (NSString *k = key; k; k = va_arg(ap, NSString *)) {
        NSString *v = va_arg(ap, NSString *);
        [out appendFormat:@"%@%@:%@", first ? @"" : @",", jsonString(k), v ?: @"null"];
        first = NO;
    }
    va_end(ap);
    [out appendString:@"}"];
    return out;
}

NSString *DPJArray(NSArray *values) {
    return [NSString stringWithFormat:@"[%@]", [values componentsJoinedByString:@","]];
}

NSString *DPJRect(CGRect r) {
    return DPJArray(@[ DPJDouble(r.origin.x), DPJDouble(r.origin.y), DPJDouble(r.size.width),
                       DPJDouble(r.size.height) ]);
}

// ------------------------------------------------------------------ bytes

NSString *DPHex(const void *p, size_t n) {
    NSMutableString *out = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [out appendFormat:@"%02x", ((const uint8_t *)p)[i]];
    return out;
}

void *DPFenceArm(DPFence *f) {
    memset(f->bytes, 0xA5, sizeof f->bytes);
    return f->bytes + DPFenceSlot;
}

NSString *DPFenceHex(const DPFence *f, size_t width) {
    if (width > DPFenceMaxWidth) width = DPFenceMaxWidth;
    return [NSString stringWithFormat:@"%@ %@ %@", DPHex(f->bytes + DPFenceSlot - 4, 4),
                                      DPHex(f->bytes + DPFenceSlot, width),
                                      DPHex(f->bytes + DPFenceSlot + width, 4)];
}

NSString *DPFencePointerHex(const DPFence *f, size_t width) {
    if (width > DPFenceMaxWidth) width = DPFenceMaxWidth;
    if (width < sizeof(void *)) width = sizeof(void *);
    const uint8_t *slot = f->bytes + DPFenceSlot;
    BOOL untouched = YES, null = YES;
    for (size_t i = 0; i < sizeof(void *); i++) {
        untouched = untouched && slot[i] == 0xA5;
        null = null && slot[i] == 0;
    }
    NSString *pointer = untouched || null ? DPHex(slot, sizeof(void *)) : @"pppppppp";
    return [NSString stringWithFormat:@"%@ %@%@ %@", DPHex(slot - 4, 4), pointer,
                                      DPHex(slot + sizeof(void *), width - sizeof(void *)),
                                      DPHex(slot + width, 4)];
}

// ------------------------------------------------------------------ time

void DPNote(DPCase *c, NSString *event) {
    @synchronized(c) {
        [c->_events addObject:event];
    }
}

NSArray *DPEvents(DPCase *c) {
    @synchronized(c) {
        return [c->_events copy];
    }
}

NSString *DPJEvents(DPCase *c) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *e in DPEvents(c)) [out addObject:DPJStr(e)];
    return DPJArray(out);
}

static void over(DPCase *c) {
    if (c->_over) return;
    c->_over = YES;
    writeProgress(c->_position, c->_entry->name, c->_step - 1, "", YES);
    void (^then)(void) = c->_whenOver;
    c->_whenOver = nil;
    if (then) dispatch_async(dispatch_get_main_queue(), then);
}

void DPHold(DPCase *c) { c->_holds++; }

void DPLetGo(DPCase *c) {
    if (--c->_holds <= 0 && c->_returned) over(c);
}

static void reportException(DPCase *c, NSException *e) {
    DPReport(c, c->_entry->name, NO, nil,
             DPJObject(@"exception", DPJStr(e.name), @"reason", DPJStr(e.reason), nil));
}

void DPAfter(DPCase *c, double seconds, dispatch_block_t block) {
    DPHold(c);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if (!c->_over) {
                           @autoreleasepool {
                               @try {
                                   block();
                               } @catch (NSException *e) {
                                   reportException(c, e);
                               }
                           }
                       }
                       DPLetGo(c);
                   });
}

static void chunk(DPCase *c, NSUInteger from, NSUInteger count, NSUInteger perTurn, void (^body)(NSUInteger)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSUInteger next = count;
        if (!c->_over) {
            c->_touched = CFAbsoluteTimeGetCurrent();
            next = MIN(count, from + perTurn);
            @autoreleasepool {
                @try {
                    for (NSUInteger i = from; i < next; i++) body(i);
                } @catch (NSException *e) {
                    reportException(c, e);
                    next = count;
                }
            }
        }
        if (next < count) chunk(c, next, count, perTurn, body);
        else DPLetGo(c);
    });
}

void DPChunks(DPCase *c, NSUInteger count, NSUInteger perTurn, void (^body)(NSUInteger i)) {
    DPHold(c);
    chunk(c, 0, count, perTurn ? perTurn : 1, body);
}

// ------------------------------------------------------------------ steps and traps

BOOL DPStep(DPCase *c, const char *name) {
    const long step = c->_step++;
    if (!dp_step_runs(step, c->_skipThrough)) return NO;
    writeProgress(c->_position, c->_entry->name, step, name, NO);
    return YES;
}

BOOL DPTrapCall(DPCase *c, const char *name, DPTrapState *r, void (*body)(void *), void *arg) {
    memset(r, 0, sizeof *r);
    if (c->_entry->phase != DPPhaseTrap) {
        DPReport(c, name, NO, nil, DPJStr(@"DPTrapCall is for a DP_TRAP_CASE"));
        return NO;
    }
    if (![NSThread isMainThread]) {
        DPReport(c, name, NO, nil, DPJStr(@"DPTrapCall is for the main thread"));
        return NO;
    }
    if (!DPStep(c, name)) return NO;
    if (dp_trap_call(r, body, arg) != 0) {
        DPReport(c, name, NO, nil, DPJStr(@"the handlers could not be set, or a body is running"));
        return NO;
    }
    return YES;
}

static NSString *codeWhere(uintptr_t pc, const void *code) {
    const uintptr_t base = (uintptr_t)code & ~(uintptr_t)1;
    if (code && pc >= base && pc - base < 0x10000)
        return [NSString stringWithFormat:@"\"+0x%lx\"", (unsigned long)(pc - base)];
    Dl_info info;
    if (pc && dladdr((const void *)pc, &info) && info.dli_sname && info.dli_saddr) {
        const uintptr_t at = (uintptr_t)info.dli_saddr & ~(uintptr_t)1;
        return DPJStr([NSString stringWithFormat:@"%s+0x%lx", info.dli_sname, (unsigned long)(pc - at)]);
    }
    return @"\"elsewhere\"";
}

static NSString *dataWhere(uintptr_t a, const void *data, uintptr_t pc) {
    if (data) {
        const intptr_t d = (intptr_t)(a - (uintptr_t)data);
        if (d > -0x100000 && d < 0x100000)
            return [NSString stringWithFormat:@"\"%s0x%lx\"", d < 0 ? "-" : "+", (unsigned long)(d < 0 ? -d : d)];
    }
    if (a == pc) return @"\"pc\"";
    if (a < 0x10000) return DPJHex32((uint32_t)a);
    return @"\"elsewhere\"";
}

NSString *DPJTrap(const DPTrapState *r, const void *code, const void *data) {
    if (r->returned) return @"{\"returned\":true}";
    return DPJObject(@"signal", DPJCStr(dp_signal_name(r->signo)), @"code", DPJInt(r->code),
                     @"at", codeWhere(r->pc, code), @"thumb", DPJBool((r->cpsr >> 5) & 1),
                     @"addr", dataWhere(r->addr, data, r->pc), @"exception", DPJHex32(r->exception),
                     @"fsr", DPJHex32(r->fsr), @"far", dataWhere(r->far, data, r->pc), nil);
}

void DPTrap(DPCase *c, const char *name, void (*body)(void *), void *arg) {
    DPTrapState r;
    if (!DPTrapCall(c, name, &r, body, arg)) return;
    DPReport(c, name, r.returned != 0, nil, DPJObject(@"trap", DPJTrap(&r, (const void *)body, arg), nil));
}

const DPGenEntry *DPGenFind(const DPGenEntry *table, uint32_t count, const char *name) {
    for (uint32_t i = 0; i < count; i++)
        if (strcmp(table[i].name, name) == 0) return &table[i];
    return NULL;
}

// ------------------------------------------------------------------ what the system may lack

void *DPSym(const char *name) { return dlsym(RTLD_DEFAULT, name); }

BOOL DPLoad(const char *path) { return dlopen(path, RTLD_LAZY | RTLD_GLOBAL) != NULL; }

// ------------------------------------------------------------------ private values and fixed conditions

NSString *DPJMasked(NSString *s) {
    if (!s) return @"null";
    BOOL capital = NO, small = NO, digit = NO, space = NO, hyphen = NO, other = NO, beyond = NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        const unichar ch = [s characterAtIndex:i];
        if (ch >= 'A' && ch <= 'Z') capital = YES;
        else if (ch >= 'a' && ch <= 'z') small = YES;
        else if (ch >= '0' && ch <= '9') digit = YES;
        else if (ch == ' ') space = YES;
        else if (ch == '-') hyphen = YES;
        else if (ch < 0x80) other = YES;
        else beyond = YES;
    }
    NSString *classes = [NSString stringWithFormat:@"%@%@%@%@%@%@%@", capital ? @"A" : @"", small ? @"a" : @"",
                                                   digit ? @"9" : @"", space ? @" " : @"", hyphen ? @"-" : @"",
                                                   other ? @"." : @"", beyond ? @"u" : @""];
    return DPJObject(@"length", DPJUInt(s.length), @"classes", DPJStr(classes), nil);
}

NSString *DPJShape(NSString *s) {
    if (!s) return @"null";
    unichar *shape = calloc(s.length + 1, sizeof *shape);
    BOOL capital = NO, small = NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        const unichar ch = [s characterAtIndex:i];
        unichar out;
        if (ch >= '0' && ch <= '9') out = 'x';
        else if (ch >= 'A' && ch <= 'F') { out = 'x'; capital = YES; }
        else if (ch >= 'a' && ch <= 'f') { out = 'x'; small = YES; }
        else if (ch >= 'A' && ch <= 'Z') out = 'A';
        else if (ch >= 'a' && ch <= 'z') out = 'a';
        else if (ch >= 0x20 && ch < 0x7F) out = ch;
        else if (ch < 0x80) out = '.';
        else out = 'u';
        shape[i] = out;
    }
    NSString *said = [NSString stringWithCharacters:shape length:s.length];
    free(shape);
    NSString *letters = capital && small ? @"both" : capital ? @"capital" : small ? @"small" : @"none";
    return DPJObject(@"shape", DPJStr(said), @"hexLetters", DPJStr(letters), nil);
}

NSLocale *DPLocalePOSIX(void) { return [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"]; }

NSTimeZone *DPTimeZoneGMT(void) { return [NSTimeZone timeZoneForSecondsFromGMT:0]; }

NSDate *DPFixedDate(void) { return [NSDate dateWithTimeIntervalSince1970:DP_FIXED_TIME]; }

void DPWithFixedConditions(void (^body)(void)) {
    const char *locale = setlocale(LC_ALL, NULL);
    char *oldLocale = strdup(locale ? locale : "C");
    const char *tz = getenv("TZ");
    char *oldTZ = tz ? strdup(tz) : NULL;
    NSTimeZone *oldDefault = [NSTimeZone defaultTimeZone];
    setlocale(LC_ALL, "C");
    setenv("TZ", "GMT", 1);
    tzset();
    [NSTimeZone setDefaultTimeZone:DPTimeZoneGMT()];
    @try {
        body();
    } @finally {
        [NSTimeZone setDefaultTimeZone:oldDefault];
        if (oldTZ) setenv("TZ", oldTZ, 1);
        else unsetenv("TZ");
        tzset();
        setlocale(LC_ALL, oldLocale);
        free(oldTZ);
        free(oldLocale);
    }
}

// ------------------------------------------------------------------ running

// The case at a position of the run order: its function, in a pool of its
// own and inside @try; then the case is over unless something holds it.
static DPCase *call(size_t position, void (^whenOver)(void)) {
    const DPCaseEntry *e = gOrder[position];
    DPCase *c = [DPCase new];
    c->_entry = e;
    c->_position = position;
    c->_events = [NSMutableArray array];
    c->_whenOver = whenOver;
    c->_touched = CFAbsoluteTimeGetCurrent();
    c->_skipThrough = !gResume.fresh && position == gResume.position ? gResume.skipThrough : -1;
    writeProgress(position, e->name, -1, "", NO);
    @autoreleasepool {
        @try {
            e->function(c);
        } @catch (NSException *x) {
            reportException(c, x);
        }
    }
    c->_returned = YES;
    if (c->_holds <= 0) over(c);
    return c;
}

void DPRunLaunchCases(void) {
    while (gNext < gOrderCount && gOrder[gNext]->phase == DPPhaseLaunch) {
        DPCase *c = call(gNext++, nil);
        if (!c->_over) {
            // Nothing waits before the window is up.
            DPReport(c, c->_entry->name, NO, nil, DPJStr(@"a launch case cannot wait"));
            over(c);
        }
    }
}

// Timed out when it has not gone on for DP_CASE_TIMEOUT seconds.
static void watch(DPCase *c) {
    const double left = DP_CASE_TIMEOUT - (CFAbsoluteTimeGetCurrent() - c->_touched);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(left, 0.05) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       if (c->_over) return;
                       if (CFAbsoluteTimeGetCurrent() - c->_touched < DP_CASE_TIMEOUT) {
                           watch(c);
                           return;
                       }
                       DPReport(c, c->_entry->name, NO, nil,
                                DPJObject(@"timeout", DPJDouble(DP_CASE_TIMEOUT),
                                          @"events", DPJEvents(c), nil));
                       over(c);
                   });
}

static void runFrom(size_t position, void (^done)(NSUInteger)) {
    if (position >= gOrderCount) {
        emit([NSString stringWithFormat:@"{\"done\":%lu}", (unsigned long)gLines]);
        NSLog(@"devprobe: done %lu", (unsigned long)gLines);
        for (int i = 0; i < 2; i++) {
            if (gFiles[i]) fclose(gFiles[i]);
            gFiles[i] = NULL;
        }
        if (gProgressPath) unlink(gProgressPath.fileSystemRepresentation);
        // What asked for this run has been answered; the next launch runs
        // every case unless something asks again.
        if (gOnlyFile) unlink(gOnlyFile.fileSystemRepresentation);
        done(gLines);
        return;
    }
    DPCase *c = call(position, ^{
        runFrom(position + 1, done);
    });
    if (!c->_over) watch(c);
}

void DPRunCases(void (^done)(NSUInteger lines)) {
    runFrom(gNext, done);
}
