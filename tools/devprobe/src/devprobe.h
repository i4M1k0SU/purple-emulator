// What a case of the measurement app is written with. See tools/devprobe/README.md.
//
// A case is a C function, registered where it is defined, with its kind:
//
//     DP_CASE(scanner_double, abi) {
//         DPFence f;
//         double *d = DPFenceArm(&f);
//         BOOL ok = [[NSScanner scannerWithString:@"150.5"] scanDouble:d];
//         DPReport(c, "NSScanner.scanDouble:150.5", ok, DPFenceHex(&f, 8),
//                  DPJObject(@"double", DPJDouble(*d), nil));
//     }
//
// The kind says whose answer the device's is:
// - abi: what the processor and the calling convention decide -- how wide a
//   value written through a pointer is, which registers a return is in, what
//   a defined instruction computes -- which is the same on every iOS a guest
//   ran on, so one device's answer is every device's.
// - behaviour: what a framework, libc or the kernel chose to do -- a frame,
//   when an object is freed, what a delegate is told -- which iOS changed
//   from version to version and by the SDK an app was linked against, so one
//   device's answer is that system's.
// - core: what this one processor, the iPhone 5's A6, does where the
//   architecture leaves it UNPREDICTABLE or IMPLEMENTATION DEFINED: no
//   version changes it, and the Cortex-A8 and A9 of the other phones of the
//   era may answer otherwise.
// - device: a fact of the model -- its memory, its audio hardware's rate, its
//   GPU's limits -- which Purple Emulator answers as the model it says it is rather
//   than as an iPhone 5; the device's answer is measured for its shape (how
//   wide, whether there is one) and for whether the answers agree with each
//   other, not to be copied.
// Every line a case says carries its kind, and compare.py fails a run on an
// abi difference alone unless asked for all.
//
// The macro puts {name, function, phase, kind} in the section
// __DATA,__devprobe, and the runner reads the section from its start to its
// end, so a file of cases is added by putting it in tools/devprobe/cases/
// and nothing else. The files are linked in the order of their names and a
// file's cases are run in the order they are written. DP_LAUNCH_CASE runs in
// -application:didFinishLaunchingWithOptions: before there is any window;
// DP_CASE once the window is up, one case at a time on the main thread.
// DP_TRAP_CASE is a case that may end the process -- it runs an instruction
// or an access that raises a signal -- and runs in the traps build alone
// (build.py --traps), after nothing else, and never in a build of cases.
// DP_ALONE_CASE is a case whose question is the state a process starts in
// and that it changes for good -- the audio session before anything has
// touched it -- so it runs as the one case of a launch of its own, asked
// for by name (`devprobe://?only=NAME`, or Documents/devprobe-only; see
// runner.m), and never in a run of every case.
//
// A case reports any number of lines, each named in full, and is over when
// its function returns -- or, if it called DPHold or DPAfter, when every hold
// has been given back. A case still held DP_CASE_TIMEOUT seconds after it
// last went on (began, or ran a part of DPChunks) is reported as timed out
// and the next one starts.
//
// A run that dies goes on where it died when it is launched again: the
// runner writes, before each case and each step of one (DPStep, DPTrapCall),
// what it has got to, and the next launch appends to the output, says what
// died ({"case": ..., "died": true}) and goes on after it. See runner.m.

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stddef.h>
#include <stdint.h>

#include "trap.h"

@class DPCase;
typedef void (*DPCaseFunction)(DPCase *c);

typedef struct {
    const char *name;
    DPCaseFunction function;
    int phase;
    const char *kind;
} DPCaseEntry;

// The phases, as runner_core.c numbers them.
enum { DPPhaseLaunch = 0, DPPhaseRunning = 1, DPPhaseTrap = 2, DPPhaseAlone = 3 };

// The four kinds, by name: DP_CASE(fn, abi), DP_CASE(fn, behaviour),
// DP_CASE(fn, core) or DP_CASE(fn, device). Any other word is an undeclared
// identifier.
#define DPKind_abi "abi"
#define DPKind_behaviour "behaviour"
#define DPKind_core "core"
#define DPKind_device "device"

// Long enough for a sweep of the processor's cases under Purple Emulator's
// interpreter, where a chunk of cpu_integer's or cpu_vfp's ran past 15 seconds and
// the case was cut short; on the device a case that has not gone on in 15 seconds has
// hung all the same.
#define DP_CASE_TIMEOUT 120.0

#define DP_CASE_IN(phase_, fn_, kind_)                                              \
    static void fn_(DPCase *c);                                                     \
    __attribute__((used, section("__DATA,__devprobe"))) static const DPCaseEntry    \
        fn_##_entry = {#fn_, fn_, phase_, DPKind_##kind_};                          \
    static void fn_(DPCase *c)

#define DP_CASE(fn_, kind_) DP_CASE_IN(DPPhaseRunning, fn_, kind_)
#define DP_LAUNCH_CASE(fn_, kind_) DP_CASE_IN(DPPhaseLaunch, fn_, kind_)
#define DP_TRAP_CASE(fn_, kind_) DP_CASE_IN(DPPhaseTrap, fn_, kind_)
// Run as a DP_CASE is, once the window is up, but only in a launch that
// asked for it by name, and as the only case of that launch.
#define DP_ALONE_CASE(fn_, kind_) DP_CASE_IN(DPPhaseAlone, fn_, kind_)

// ------------------------------------------------------------------ results

// One line: {"case": name, "kind": the case's, "value": valueJSON,
// "bytes": bytes, "ok": ok}. bytes may be nil (no "bytes" key); valueJSON
// nil is null.
void DPReport(DPCase *c, const char *name, BOOL ok, NSString *bytes, NSString *valueJSON);
// {"case": name, "kind": the case's, "skip": why}: the case cannot be asked here.
void DPSkip(DPCase *c, const char *name, const char *why);
// A line as DPReport's, of a value of kilobytes -- a sweep's every result.
// The file has all of it; the log has {"case": name, "kind": ..., "large":
// {"length": bytes, "fnv1a64": "0x..."}}, the line's length and FNV-1a of
// its bytes as the file has them, which compare.py checks a whole line
// against. A device's log may cut a long line, and ios32.log need not hold a
// sweep twice.
void DPReportLarge(DPCase *c, const char *name, BOOL ok, NSString *bytes, NSString *valueJSON);

// ------------------------------------------------------------------ time

// The case goes on after its function returns, until DPLetGo.
void DPHold(DPCase *c);
void DPLetGo(DPCase *c);
// The block on the main queue after the delay, under a hold of its own, in an
// autorelease pool of its own and inside @try: an exception is reported as
// the case's.
void DPAfter(DPCase *c, double seconds, dispatch_block_t block);

// body(i) for i from 0 to count - 1, perTurn of them a turn of the main
// queue, so that a sweep of thousands neither holds the main thread for long
// nor runs into the timeout: the case is held until the last part, and each
// part counts as the case going on. An exception ends the sweep, reported as
// the case's.
void DPChunks(DPCase *c, NSUInteger count, NSUInteger perTurn, void (^body)(NSUInteger i));

// A timeline: what happened, in order, from any thread.
void DPNote(DPCase *c, NSString *event);
NSArray *DPEvents(DPCase *c);
// The events as a JSON array.
NSString *DPJEvents(DPCase *c);

// ------------------------------------------------------------------ JSON

NSString *DPJInt(long long v);
NSString *DPJUInt(unsigned long long v);
NSString *DPJDouble(double v);  // %.17g; a NaN or an infinity as a string
NSString *DPJBool(BOOL v);
NSString *DPJStr(NSString *s);  // nil is null
NSString *DPJCStr(const char *s);
NSString *DPJHex32(uint32_t v); // "0x%08x"
NSString *DPJHex64(uint64_t v); // "0x%016llx"
// {"k1": v1, "k2": v2}: keys and JSON values alternating, nil-terminated.
NSString *DPJObject(NSString *key, ...) NS_REQUIRES_NIL_TERMINATION;
NSString *DPJArray(NSArray *jsonValues);
NSString *DPJRect(CGRect r);

// ------------------------------------------------------------------ bytes

// Memory to be written by the call being measured, with 0xA5 all round it:
// DPFenceArm fills the whole fence with 0xA5 and returns the value's slot,
// 16-aligned; DPFenceHex is the word before the slot, `width` bytes of it
// and the word after, in memory order: "a5a5a5a5 <width bytes> a5a5a5a5".
// A write wider than the value shows as a guard that is not a5a5a5a5.
typedef struct {
    uint8_t bytes[96];
} __attribute__((aligned(16))) DPFence;
enum { DPFenceSlot = 16, DPFenceMaxWidth = 64 };
void *DPFenceArm(DPFence *f);
NSString *DPFenceHex(const DPFence *f, size_t width);
// The same of a slot the call writes a pointer into, the pointer's own bytes
// masked: "pppppppp" where a pointer that is not null was written, the bytes
// themselves where it is null or was not written (00000000, a5a5a5a5). A
// pointer is an address of the system's, which is another on every run and
// every system, so what is compared is whether one was written and that
// nothing was written beside it, not where it points.
NSString *DPFencePointerHex(const DPFence *f, size_t width);
NSString *DPHex(const void *p, size_t n);

// ------------------------------------------------------------------ steps and traps

// A step of a case, on the main thread: what a run that dies in it goes on
// after. The runner writes, and syncs, that the case has begun the step
// named `name`; if the process ends before the case begins its next step or
// is over, the next launch says {"case": name, "kind": ..., "died": true}
// and runs the case again, passing over every step up to this one, and
// every line said before the step after it (they are in the file already).
// Returns NO, and the case is to do nothing of the step, where it is one a
// run before this launch has been through. So the steps of a case are to be
// begun in the same order on every run.
BOOL DPStep(DPCase *c, const char *name);

// FPSCR's flags: NZCV, QC and the cumulative IDC, IXC, UFC, OFC, DZC and IOC.
// Cleared before an operation (DPGenFrame's fpscrClear), FPSCR after it holds
// what the operation raised.
#define DP_FPSCR_FLAGS 0xF800009Fu

// body(arg), a step named `name`, with SIGILL, SIGBUS, SIGSEGV, SIGTRAP,
// SIGFPE and SIGSYS caught in this process (trap.h): *r says whether it
// returned or what signal ended it, with the thread state the signal came
// with. FPSCR, the handlers and the alternate stack are as they were
// afterwards. For a DP_TRAP_CASE on the main thread alone: a line says so
// otherwise, and nothing runs. Returns NO, and the case says nothing of the
// step, where DPStep would (a resumed run has been through it).
//
// On the device the six signals are the system's answer; under Purple
// Emulator a signal it does not hand to a guest's handler (all but SIGSEGV,
// today) ends the session, and the next launch goes on after the step.
//
// The handler leaves the body by siglongjmp, past every frame of it. armv7's
// exceptions are SjLj: a frame with @try, @synchronized or an object ARC
// releases at its end registers itself on a list that a longjmp past it
// leaves pointing at a dead frame. So a body is plain C or a generated
// function -- what may trap is one instruction or one access -- and keeps no
// Objective-C object of its own.
BOOL DPTrapCall(DPCase *c, const char *name, DPTrapState *r, void (*body)(void *), void *arg);

// What *r says as JSON: {"returned": true}, or {"signal": "SIGILL", "code":
// si_code, "at": where the pc was, "thumb": the state it was in, "addr":
// si_addr, "exception": ..., "fsr": ..., "far": ...}. Addresses are another
// on every run, so they are said by where they are: "at" by its distance
// from `code` ("+0x14"; a Thumb function's bit is dropped) where it is
// within 64 KB after it, else by the symbol dladdr names with its distance,
// else "elsewhere"; "addr" and "far" by their distance from `data` within
// 1 MB of it ("+0x10", "-0x4"), else "pc" where they are the pc, else as
// they are below 64 KB ("0x00000010", the null page's), else "elsewhere".
NSString *DPJTrap(const DPTrapState *r, const void *code, const void *data);

// The two together: a step named `name`, and its line {"trap": DPJTrap(r,
// body, arg)}, ok whether body returned.
void DPTrap(DPCase *c, const char *name, void (*body)(void *), void *arg);

// ------------------------------------------------------------------ generated functions

// What a function made from a table (cases/tables/*.py, see asmgen.py) runs
// with when its frame is "regs" or "vfp": the registers it begins with and
// those it ends with. The offsets are asmgen.py's, which every generated
// header asserts again.
typedef struct {
    uint32_t r[13];        //   0  r0-r12 as the body begins
    uint32_t apsr;         //  52  APSR as it begins: NZCV, Q and GE
    uint32_t fpscrClear;   //  56  "vfp": FPSCR's bits cleared for the body...
    uint32_t fpscrSet;     //  60  ...and then set
    uint64_t d[16];        //  64  "vfp": d0-d15 as the body begins
    uint32_t outR[13];     // 192  r0-r12 as the body left them
    uint32_t outApsr;      // 244  APSR as it left it
    uint32_t outFpscr;     // 248  "vfp": FPSCR as it left it
    uint32_t fpscr;        // 252  "vfp": FPSCR as it ran
    uint64_t outD[16];     // 256  "vfp": d0-d15 as it left them
    uint32_t saved;        // 384  the function's own: FPSCR as it found it
    uint32_t unused[3];
} DPGenFrame;

_Static_assert(offsetof(DPGenFrame, apsr) == 52 && offsetof(DPGenFrame, d) == 64 &&
                   offsetof(DPGenFrame, outR) == 192 && offsetof(DPGenFrame, outD) == 256 &&
                   offsetof(DPGenFrame, saved) == 384 && sizeof(DPGenFrame) == 400,
               "the offsets asmgen.py writes");

enum { DPGenThumb = 1, DPGenFrameShift = 8, DPGenFrameRaw = 0, DPGenFrameRegs = 1, DPGenFrameVFP = 2 };

// An entry of a generated table, dpgen_<stem>_table[dpgen_<stem>_count].
typedef struct {
    const char *name;  // the function's name in its table
    const void *code;  // where its code begins: the linker of today drops
                       // the Thumb bit the assembler gives a pointer to a
                       // Thumb function in data, so call it through
                       // DPGenFunction, which sets it from the flags
    uint32_t flags;    // DPGenThumb, and the frame << DPGenFrameShift
    uint32_t size;     // its bytes
} DPGenEntry;

// The entry named `name`, or NULL.
const DPGenEntry *DPGenFind(const DPGenEntry *table, uint32_t count, const char *name);

// Where its code begins: the address the pc is measured from (DPJTrap).
static inline const void *DPGenCode(const DPGenEntry *e) {
    return (const void *)((uintptr_t)e->code & ~(uintptr_t)1);
}

// The function as one calls it: its code, with the Thumb bit for a Thumb
// function, so that a call enters the state it is written in.
static inline void *DPGenFunction(const DPGenEntry *e) {
    return (void *)((uintptr_t)DPGenCode(e) | (e->flags & DPGenThumb));
}

// A "regs" or "vfp" function called with its frame.
static inline void DPGenCall(const DPGenEntry *e, DPGenFrame *f) {
    ((void (*)(DPGenFrame *))DPGenFunction(e))(f);
}

// ------------------------------------------------------------------ what the system may lack

// A function iOS 9 may not have (clock_gettime is iOS 10's) looked up by name
// rather than imported: an import dyld cannot bind ends the launch on the
// device, and -Werror=unguarded-availability refuses the call. NULL where the
// system has none.
void *DPSym(const char *name);
// A library or framework the app does not link, loaded by its path (for its
// classes, which NSClassFromString finds afterwards, or for DPSym). NO where
// it is not there.
BOOL DPLoad(const char *path);

// ------------------------------------------------------------------ private values and fixed conditions

// A value of the owner's -- UIDevice's name, identifierForVendor, the host
// name, a MAC address, the user's locale or time zone -- said by its shape
// alone: {"length": UTF-16 units, "classes": "Aa9 -."}, the classes of
// character in it, in that order -- A an ASCII capital, a a small letter, 9 a
// digit, " " a space, - a hyphen, . other ASCII, u anything past ASCII.
// null for nil.
NSString *DPJMasked(NSString *s);
// A value whose form is the question -- a UUID, a MAC -- character by
// character with the value taken out: {"shape": "xxxxxxxx-xxxx-...",
// "hexLetters": "capital"}. In the shape x is a hex digit, A and a another
// letter, u anything past ASCII, and other ASCII is itself; "hexLetters" is
// "capital", "small", "both" or "none", the case of the hex digits that are
// letters. null for nil.
NSString *DPJShape(NSString *s);

// The conditions a case that formats or reads times, dates or numbers fixes
// rather than takes from the owner's settings: en_US_POSIX, GMT, and an
// instant of the era (2010-06-07 12:34:56 UTC; DP_FIXED_TIME seconds since
// 1970).
#define DP_FIXED_TIME 1275914096
NSLocale *DPLocalePOSIX(void);
NSTimeZone *DPTimeZoneGMT(void);
NSDate *DPFixedDate(void);
// body() with libc's locale "C" (setlocale(LC_ALL)), TZ GMT (tzset) and
// NSTimeZone's default GMT, each put back as it was afterwards.
void DPWithFixedConditions(void (^body)(void));
