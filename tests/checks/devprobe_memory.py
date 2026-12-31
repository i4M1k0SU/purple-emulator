"""The heap, the compiler's helpers, a directory's listing, libc's time conversions and the network
interfaces, held to what an iPhone 5 on iOS 9.0.2 answered.

tools/devprobe's cases asked the device (libc_malloc.m, libc_helpers.m, os_directories.m,
libc_locale.m, net_ifname.m); each check here asks m32run the same question the way a guest asks it
and takes the device's answer, as the run recorded it, for what is wanted.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
from pathlib import Path

from tests.checks.objc_classes import _class_image
from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, asm_image, check, read_source
from tests.harness import tier  # noqa: E402

_DATA = ROOT / "tests" / "data"


def _m32run(*argv: str, **env: str) -> str:
    base = {k: v for k, v in os.environ.items() if not k.startswith("IOS32_")}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), *argv, "--classes", "0"], capture_output=True, text=True,
                       timeout=600, env={**base, **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run {' '.join(argv)} failed:\n{r.stdout[-4000:]}\n{r.stderr[-4000:]}")
    return re.sub(r"\033\[[0-9;]*m", "", r.stdout)


# What the device answered for libc.malloc.*, in m32run --strings's words for it. The sizes are
# libc.malloc.sizes' rows without their alignment column, a run being sizes that got one block and
# one good size; the realloc rows are block, kept at the block's size, kept at half, the block at
# half, kept at one byte, the block at one byte (1 for kept); posix_memalign's are the alignment and
# size asked, what it returned, malloc_size and whether the pointer is on the alignment.
_DEVICE_MALLOC = {
    "device malloc sizes": (
        "0-16:16,16 17-32:15,15 33-48:15,15 49-64:15,15 65-80:15,15 81-96:15,15 97-112:15,15 "
        "113-128:15,15 129-144:15,15 145-160:15,15 161-176:15,15 177-192:15,15 193-208:15,15 "
        "209-224:15,15 225-240:15,15 241-256:15,15 257-272:15,15 273-288:15,15 289-304:15,15 "
        "305-320:15,15 321-336:15,15 337-352:15,15 353-368:15,15 369-384:15,15 385-400:15,15 "
        "401-416:15,15 417-432:15,15 433-448:15,15 449-464:15,15 465-480:15,15 481-496:15,15 "
        "497-512:15,15 513-1024:511,511 1040-1536:496,496 1552-2048:496,496 2064-2560:496,496 "
        "2576-3072:496,496 3088-3584:496,496 3600-4096:496,496 4112-4608:496,496 4624-5120:496,496 "
        "5136-5632:496,496 5648-6144:496,496 6160-6656:496,496 6672-7168:496,496 7184-7680:496,496 "
        "7696-8192:496,496 8208-8704:496,496 8720-9216:496,496 9232-9728:496,496 9744-10240:496,496 "
        "10256-10752:496,496 10768-11264:496,496 11280-11776:496,496 11792-12288:496,496 "
        "12304-12800:496,496 12816-13312:496,496 13328-13824:496,496 13840-14336:496,496 "
        "14352-14848:496,496 14864-15360:496,496 15376-16384:1008,1008 16400-20480:4080,4080 "
        "20496-24576:4080,4080 24592-28672:4080,4080 28688-32768:4080,4080 32784-36864:4080,4080 "
        "36880-40960:4080,4080 40976-45056:4080,4080 45072-49152:4080,4080 49168-53248:4080,4080 "
        "53264-57344:4080,4080 57360-61440:4080,4080 61456-65536:4080,4080 65552-65552:4080,4080 "
        "81920-81920:0,0 98304-98304:0,0 131072-131072:0,0 131073-131073:4095,4095 196608-196608:0,0 "
        "262144-262144:0,0 262145-262145:4095,4095 393216-393216:0,0 524288-524288:0,0 "
        "524289-524289:4095,4095 786432-786432:0,0 1048575-1048576:1,1 1048577-1048577:4095,4095 "
        "1052688-1052688:4080,4080"),
    "device neighbours": ("496:496 497:512 512:512 1000:1024 1024:1024 4096:4096 15360:15360 "
                          "15361:16384 16384:16384 65536:65536"),
    "device realloc": ("1:16,1,1,16,1,16 17:32,1,1,16,1,16 100:112,1,1,112,1,16 500:512,1,0,256,1,16 "
                       "1000:1024,1,1,512,0,16 5000:5120,1,1,2560,0,16 20000:20480,1,0,10240,0,16 "
                       "100000:102400,1,1,102400,0,16"),
    "device posix_memalign": (
        "2,1:22,0,0 2,100:22,0,0 2,5000:22,0,0 3,1:22,0,0 3,100:22,0,0 3,5000:22,0,0 "
        "4,1:0,16,1 4,100:0,112,1 4,5000:0,5120,1 8,1:0,16,1 8,100:0,112,1 8,5000:0,5120,1 "
        "16,1:0,16,1 16,100:0,112,1 16,5000:0,5120,1 32,1:0,16,1 32,100:0,112,1 32,5000:0,5120,1 "
        "64,1:0,16,1 64,100:0,112,1 64,5000:0,5120,1 128,1:0,16,1 128,100:0,112,1 128,5000:0,5120,1 "
        "512,1:0,512,1 512,100:0,512,1 512,5000:0,5120,1 4096,1:0,512,1 4096,100:0,512,1 "
        "4096,5000:0,5120,1 16384,1:0,16384,1 16384,100:0,16384,1 16384,5000:0,16384,1 "
        "65536,1:0,16384,1 65536,100:0,16384,1 65536,5000:0,16384,1"),
    "device valloc": "1:512,1 100:512,1 4096:4096,1 5000:5120,1",
    "device malloc(0) size": "16",
    "device malloc_good_size(0)": "16",
    "device default zone's name": "DefaultMallocZone",
}


@tier("local")
def check_the_heap_answers_as_the_device_did() -> None:
    """malloc, as an iPhone 5 on iOS 9.0.2 answered it (libc.malloc.*).

    The sizes a request is rounded to were the device's already; what was not is where a block
    starts and what is around it. The device's tiny, small and large regions keep their books
    elsewhere and cut a small block on 512 bytes and a large one on a page, so sixteen blocks of 512
    asked one after another are 512 apart, of a page a page apart -- where GuestHeap kept a
    sixteen-byte header in front of each and put small ones on sixteen. And realloc cuts a block
    down where it is within its class when the new size is half or less, and moves it when that is
    another class; posix_memalign and valloc make a block of their own of the size szone_memalign
    chose, which malloc_size knows and free takes back, where a pointer stepped up inside a larger
    block was answered; malloc_good_size(0) is sixteen; the default zone is named.

    **m32run --strings** asks each as the guest does, and a heap of its own for the neighbours (the
    device's tiny blocks lay where its frameworks' frees had left room, and are not asked). Not
    asked: whether calloc after a free of the same size gets the same block, which is
    check_a_block_just_freed_is_handed_back's.
    """
    print("\nthe heap answers as the device's did")
    out = _m32run("--strings")
    got = dict(re.findall(r'^  (device \S.*?) {2,}"?(.*?)"?$', out, re.M))
    for what, want in _DEVICE_MALLOC.items():
        check(what, got.get(what), want)
    check("every block on its class's boundary: tiny 16, small 512, large a page",
          got.get("device blocks off boundary"), "0")


_MALLOC_STUB = """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ _CFAbsoluteTimeGetCurrent, _malloc, _calloc, _malloc_default_zone, _malloc_zone_malloc,
                   _malloc_zone_free, __Znwm, __ZdlPv ]
...
"""

# One function for each question, SIZE and OTHER put in: each answers 1 where a block was handed
# back as asked, and says what else it saw otherwise. r4 and r5 hold the blocks.
_AGAIN = """
    .macro entry name
    .globl _\\name
    .align 2
_\\name:
    push {r4, r5, r6, r7, r8, lr}
    .endm
    .macro size reg, bytes
    movw \\reg, #:lower16:(\\bytes)
    movt \\reg, #:upper16:(\\bytes)
    .endm
    .macro make reg, bytes
    size r0, \\bytes
    bl _malloc
    mov \\reg, r0
    .endm
    .macro drop reg
    mov r0, \\reg
    bl _free
    .endm
    @ 1 where the two are one block, 0 where they are not.
    .macro same one, other
    cmp \\one, \\other
    moveq r0, #1
    movne r0, #0
    pop {r4, r5, r6, r7, r8, pc}
    .endm

    entry next_SIZE
    make r4, SIZE
    drop r4
    make r5, SIZE
    same r4, r5

    entry calloc_SIZE
    make r4, SIZE
    mvn r1, #0
    str r1, [r4]
    drop r4
    mov r0, #1
    size r1, SIZE
    bl _calloc
    ldr r1, [r0]
    cmp r1, #0
    movne r0, #0
    same r4, r0

    @ Another size asked for, and another freed, before it.
    entry between_SIZE
    make r6, OTHER
    make r4, SIZE
    drop r4
    drop r6
    make r7, OTHER+2000
    make r5, SIZE
    same r4, r5

    @ 1 for the one freed last handed out first, 2 for the one freed first.
    entry two_SIZE
    make r4, SIZE
    make r5, SIZE
    drop r4
    drop r5
    make r6, SIZE
    make r7, SIZE
    mov r0, #0
    cmp r6, r5
    cmpeq r7, r4
    moveq r0, #1
    cmp r6, r4
    cmpeq r7, r5
    moveq r0, #2
    pop {r4, r5, r6, r7, r8, pc}

    @ A call out of the C library in between.
    entry called_SIZE
    make r4, SIZE
    drop r4
    bl _CFAbsoluteTimeGetCurrent
    make r5, SIZE
    same r4, r5
"""
_AGAIN_ONCE = """
    entry cxx
    mov r0, #84
    bl __Znwm
    mov r4, r0
    bl __ZdlPv
    mov r0, #84
    bl __Znwm
    same r4, r0

    entry zone
    bl _malloc_default_zone
    mov r6, r0
    mov r1, #84
    bl _malloc_zone_malloc
    mov r4, r0
    mov r0, r6
    mov r1, r4
    bl _malloc_zone_free
    mov r0, r6
    mov r1, #84
    bl _malloc_zone_malloc
    same r4, r0

    @ Pushed out of the hold-back by seven blocks of 8 MB and more, no two of a size, and somebody's
    @ -- blocks of 48 bytes are asked for until one is there -- by the time 84 bytes are asked for
    @ again: 1 where that is other memory, 0 where it is not, 2 where nobody came to have it.
    entry pushed_out
    make r4, 84
    drop r4
    mov r6, #7
1:  size r0, 0x800000
    add r0, r0, r6, lsl #12
    bl _malloc
    bl _free
    subs r6, r6, #1
    bne 1b
    size r6, 20000
2:  make r5, 48
    cmp r5, r4
    beq 3f
    subs r6, r6, #1
    bne 2b
    mov r0, #2
    pop {r4, r5, r6, r7, r8, pc}
3:  make r6, 84
    cmp r6, r4
    movne r0, #1
    moveq r0, #0
    pop {r4, r5, r6, r7, r8, pc}
"""


@tier("mac")
def check_a_block_just_freed_is_handed_back() -> None:
    """A guest that frees a block and asks for its size at once is given that block, as on a device.

    An iPhone 5 on iOS 9.0.2 did it 32 times of 32 at every size from 12 bytes to 300,000
    (libc.malloc.again): for malloc and calloc, with a request or a free of another size in between
    or not. Of two blocks of one size the last freed came first, and the first freed at 496 bytes and
    past 15 KB. Every freed block was held back here (IOS32_QUARANTINE), so a game that frees a shape of
    its physics engine, makes another in its place and goes on using the first one's address -- there
    the new shape's -- died of the engine's assertion at the first button.

    Past any call out of the C library a device's frameworks might have had the block, and so a guest
    cannot have leaned on it: there the hold-back stands. A block that has left the hold-back, and may
    be somebody's, is not handed out of turn. IOS32_FREED_AGAIN=0 is the hold-back alone."""
    print("\na block just freed is handed back")
    sizes = {12: 1, 84: 1, 200: 1, 496: 2, 600: 1, 4000: 1, 15000: 1, 16384: 2, 300000: 2}
    source = _AGAIN[:_AGAIN.index("    entry next_SIZE")] + _AGAIN_ONCE + "".join(
        _AGAIN[_AGAIN.index("    entry next_SIZE"):].replace("SIZE", str(n)).replace("OTHER", str(40 if n == 84 else 84))
        for n in sizes)
    kinds = ("next", "calloc", "between", "two", "called")
    entries = [f"{kind}_{n}" for n in sizes for kind in kinds] + ["cxx", "zone", "pushed_out"]
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), source, _MALLOC_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}

        def answers(**env: str) -> dict[str, int]:
            asked = [word for name in entries for word in ("--guestcall", hex(at[name]))]
            base = {k: v for k, v in os.environ.items() if not k.startswith("IOS32_")}
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", *asked], capture_output=True, text=True,
                               timeout=120, env={**base, **env})
            said = [int(m or "0", 16) for m in
                    re.findall(r"^  call 0x[0-9a-f]+  returned (?:zero|.*0x([0-9a-f]+)).*$", r.stdout, re.M)]
            if len(said) != len(entries):
                raise SystemExit(f"m32run --guestcall failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}")
            return dict(zip(entries, said))

        now, before = answers(), answers(IOS32_FREED_AGAIN="0")
    for kind, title in (("next", "malloc straight after a free is the same block"), ("calloc", "...and calloc, cleared"),
                        ("between", "...with another size freed and asked for in between")):
        check(title, {n: now[f"{kind}_{n}"] for n in sizes}, {n: 1 for n in sizes})
    check("of two, the last freed is first (1), and the first freed (2) at 496 bytes and past 15 KB",
          {n: now[f"two_{n}"] for n in sizes}, sizes)
    check("...and a call out of the C library ends it", {n: now[f"called_{n}"] for n in sizes}, {n: 0 for n in sizes})
    check("operator new after delete, and the zone's own", (now["cxx"], now["zone"]), (1, 1))
    check("a block that has left the hold-back is not handed out twice", now["pushed_out"], 1)
    check("IOS32_FREED_AGAIN=0 holds every one back",
          sorted({v for name, v in before.items() if name != "pushed_out"}), [0])


_SENDS_STUB = """--- !tapi-tbd
tbd-version: 4
targets:         [ armv7-ios ]
install-name:    '/System/Library/Frameworks/Foundation.framework/Foundation'
exports:
  - targets:     [ armv7-ios ]
    symbols:     [ __objc_empty_cache, __objc_empty_vtable, dyld_stub_binder, _malloc, _free, _objc_msgSend,
                   _objc_msgSend_stret, _objc_msgSendSuper2, _objc_retain, _objc_release ]
    objc-classes: [ NSObject, NSString, NSDate ]
...
"""

# Each entry point answers 1 where the block freed before the call is the one asked for after it,
# and `walk` how many of a list's three members it goes over. `Block` keeps the compiler from
# taking a malloc and its free out.
_SENDS = """
typedef struct { int a, b, c, d, e; } Five;
typedef struct { int *from, *to; } List;
extern void *malloc(unsigned long);
extern void free(void *);
extern id objc_retain(id);
extern void objc_release(id);
@interface NSObject { Class isa; }
+ (id)new;
- (unsigned long)hash;
@end
@interface NSString : NSObject
+ (id)stringWithUTF8String:(const char *)text;
@end
@interface NSDate : NSObject
+ (double)timeIntervalSinceReferenceDate;
@end
@interface Mine : NSObject
- (int)number;
- (Five)numbers;
- (List)list;
@end
@interface Below : Mine
@end
@implementation Mine
- (int)number { return 7; }
- (Five)numbers { return (Five){1, 2, 3, 4, 5}; }
- (List)list {
    int *const at = malloc(3 * sizeof(int));
    for (int i = 0; i < 3; i++) ((volatile int *)at)[i] = i;
    return (List){at, at + 3};
}
@end
@implementation Below
- (int)number { return [super number] + 1; }
@end
static volatile int sum;
static id mine, below;
#define AROUND(name, call)                              \\
    int name(void) {                                    \\
        if (!mine) mine = [Mine new], below = [Below new]; \\
        call;                                           \\
        void *volatile first = malloc(SIZE);            \\
        free(first);                                    \\
        call;                                           \\
        void *volatile second = malloc(SIZE);           \\
        const int same = first == second;               \\
        free(second);                                   \\
        return same;                                    \\
    }
AROUND(own, sum += [mine number])
AROUND(own_struct, sum += [mine numbers].e)
AROUND(own_super, sum += [below number])
AROUND(number, sum += (int)[mine hash])
AROUND(date, sum += (int)[NSDate timeIntervalSinceReferenceDate])
AROUND(retain, objc_release(objc_retain(mine)))
AROUND(object, sum += [Mine new] != 0)
AROUND(string, sum += [NSString stringWithUTF8String:"a string of a length that is not kept in the pointer"] != 0)
int *begun(void) {
    const List a = [mine list];
    free(a.from);
    return a.from;
}
int *ended(void) {
    const List a = [mine list];
    free(a.from);
    return a.to;
}
int walk(void) {
    if (!mine) mine = [Mine new];
    int n = 0;
    for (int *i = begun(); i != ended() && n < 100; i++) n += [mine number] == 7;
    return n;
}
"""


@tier("mac")
def check_a_block_just_freed_is_handed_back_past_a_call_that_makes_nothing() -> None:
    """The block freed last is the next of its size past a guest's own method too, and past what makes nothing.

    An iPhone 5 on iOS 9.0.2 gave it back 30 to 32 times of 32 past each of twenty such calls
    (libc.malloc.sends). A game whose method answers a list by value compares the beginning of one
    copy with the end of the next; here the method ended the rule, the copies lay in two places, and
    a finger on a block walked off the end of the list."""
    print("\na block just freed is handed back past a call that makes nothing")
    kept = ["own", "own_struct", "own_super", "number", "date", "retain"]
    made = ["object", "string"]
    with tempfile.TemporaryDirectory() as tmp:
        image = _class_image(Path(tmp), "#define SIZE 12\n" + _SENDS, _SENDS_STUB)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: int(addr, 16) | 1 for addr, name in re.findall(r"^([0-9a-f]+) T _(\w+)$", names, re.M)}
        asked = [word for name in [*kept, *made, "walk"] for word in ("--guestcall", hex(at[name]))]
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", *asked], capture_output=True, text=True, timeout=120)
    said = [int(m or "0", 16) for m in re.findall(r"^  call 0x[0-9a-f]+  returned (?:zero|.*0x([0-9a-f]+)).*$", r.stdout, re.M)]
    now = dict(zip([*kept, *made, "walk"], said))
    check("past a method of the guest's own, an answer that is no object and a retain",
          {k: now.get(k) for k in kept}, {k: 1 for k in kept})
    check("...and not where an object or a string was made", {k: now.get(k) for k in made}, {k: 0 for k in made})
    check("a list a method answers by value is gone over from the one copy's beginning to the next one's end",
          now.get("walk"), 3)
    # The functions, which are told by their names.
    rule = read_source("core/src/bridge/objc_bridge.mm")
    rule = rule[rule.index("static bool makesNothing(const std::string& symbol) {"):]
    rule = rule[:rule.index("\n}\n") + 3]
    asked = {"_glColor4f": 1, "_glBindTexture": 1, "_glDrawArrays": 1, "_objc_retain": 1, "_objc_release": 1,
             "_objc_retainAutoreleasedReturnValue": 1, "_CFRelease": 1,
             "_glGenTextures": 0, "_glTexImage2D": 0, "_glBufferData": 0, "_glCreateShader": 0,
             "_glRenderbufferStorageOES": 0, "_glob": 0, "_gl": 0, "_objc_msgSend": 0, "_CFStringCreateCopy": 0}
    with tempfile.TemporaryDirectory() as tmp:
        (Path(tmp) / "a.cpp").write_text(
            "#include <cctype>\n#include <cstdio>\n#include <string>\n" + rule
            + "int main(int n, char** names) { while (*++names) printf(\"%d \", makesNothing(*names)); }\n")
        subprocess.run(["xcrun", "clang++", "-std=c++17", str(Path(tmp) / "a.cpp"), "-o", str(Path(tmp) / "a")],
                       check=True, capture_output=True, timeout=120)
        r = subprocess.run([str(Path(tmp) / "a"), *asked], capture_output=True, text=True, timeout=60)
    check("OpenGL's functions but for those that make a name, a picture or a buffer, and the counting of references",
          dict(zip(asked, map(int, r.stdout.split()))), asked)


def _helper_lines(out: str) -> dict[tuple[str, str, str], tuple[str, str]]:
    got: dict[tuple[str, str, str], tuple[str, str]] = {}
    for name, ops, mode, result, flags in re.findall(
            r"^  (__[\w.]+) (\S+) ([0-9a-f]{8}) -> ([0-9a-f]+) ([0-9a-f]{8})$", out, re.M):
        got[(name, ops, mode)] = (result, flags)
    return got


@tier("local")
def check_the_compilers_helpers_answer_as_the_device_did() -> None:
    """The compiler's helpers, as an iPhone 5 on iOS 9.0.2 answered them (libc.helper.*).

    The `...vfp` helpers are one VFP instruction each on the device, under the caller's FPSCR: its
    FZ, DN and rounding mode, and the cumulative flags that one instruction raises. The loop answered
    them in the language's arithmetic, where one expression chose among four and the compiler made
    all four, so a sum of 1 and 0 raised DZC from the 1/0 nobody asked; a conversion to an integer
    was a compare and a cast, and raised no IOC for a NaN or a value past the range; and the bridge,
    where a call goes the long way, answered under the host's FPCR. ___fixdfdi and ___fixsfdi are
    the magnitude converted unsigned and the sign put back: +inf is -1, 2^63 is 0x8000000000000000,
    where they saturated at the signed range; ___divmodsi4 of INT_MIN by -1 is INT_MIN remainder 0.

    The fourteen comparisons are VCMP: a quiet compare, and its NZCV left in FPSCR, where the guest
    read it back after the call (0x80000000 for 1 against 2), which nothing here set. A divide by
    nought is a quotient of nought, as it was; ___moddi3 and ___umoddi3 answer the dividend where its
    high word is nought, and nought where it is not, and ___divmodsi4 and ___udivmodsi4 write no
    remainder at all, where nought was written. Those are the device's run of traps' answers.

    **m32run --device-helpers** calls each from a routine of the guest's that sets FPSCR and reads
    it back, the first call of a helper the bridge's and the rest the loop's; and again with
    IOS32_ARITH_FAST=0, every call the bridge's. tests/data/device_helpers_iphone5_ios9.txt is the
    device's answers, the result and, where the case asked, the flags.
    """
    print("\nthe compiler's helpers answer as the device's did")
    want: dict[tuple[str, str, str], tuple[str, str]] = {}
    for line in (_DATA / "device_helpers_iphone5_ios9.txt").read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        name, ops, mode, result, flags = line.split()
        want[(name, ops, mode)] = (result, flags)
    for how, env in (("in the loop", {}), ("by the bridge", {"IOS32_ARITH_FAST": "0"})):
        out = _m32run("--device-helpers", **env)
        got = _helper_lines(out)
        wrong = []
        for key, (result, flags) in want.items():
            have = got.get(key)
            if not have or have[0] != result or (flags != "-" and have[1] != flags):
                wrong.append(f"{' '.join(key)}: {have} for {result} {flags}")
        check(f"{len(want)} answers {how} are the device's: what is not", wrong[:12], [])
        check(f"...and __divmodsi4 of INT_MIN by -1 {how}",
              re.search(r"^  __divmodsi4 80000000,ffffffff -> (.*)$", out, re.M) and
              re.search(r"^  __divmodsi4 80000000,ffffffff -> (.*)$", out, re.M).group(1),
              "80000000 remainder 00000000")


@tier("local")
def check_a_directory_lists_as_the_devices_did() -> None:
    """A directory, listed every way a guest lists one, as an iPhone 5 on iOS 9.0.2 listed it (os.dir.*).

    The device's volume was HFSX: a catalog keyed by each name's UTF-16 code units, every name kept
    decomposed. readdir answered "." and "..", then the names in that order -- capitals before small
    letters, "10" before "9", é decomposed and after every ASCII name -- with a d_reclen of 24 for
    the two it made up and (length + 32) rounded down to eight for the rest; scandir without a
    comparison kept that order, glob under GLOB_NOSORT and fts too, and NSFileManager's listings
    were in it, decomposed. The host's volume lists in an order of its own and keeps a name as it
    was made.

    **m32run --device-dirs** makes the device's case's names under $TMPDIR and lists them through the
    guest's entry points and NSFileManager's listings as the bridge retells them. On a host whose
    volume does not tell names apart by case "a.PNG" cannot be made beside "a.png", and is left out
    of what is wanted: that is the host's, and the listing is the device's for what there is.
    tests/data/device_directory_iphone5_ios9.txt is the device's listings.
    """
    print("\na directory lists as the device's did")
    out = _m32run("--device-dirs")
    got = {k: v for k, v in re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)}
    made = json.loads(got.get("made", "[]"))
    case_blind = ["a.PNG", -1] in made
    want: dict[str, object] = {}
    for line in (_DATA / "device_directory_iphone5_ios9.txt").read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        what, value = line.split("\t")
        want[what] = json.loads(value)

    def drop_case(v):
        if not case_blind:
            return v
        return [x for x in v if (x[0] if isinstance(x, list) else x) != "a.PNG"]

    for what, value in want.items():
        have = got.get(what)
        check(f"{what}{' (a.PNG left out: the host does not tell case apart)' if case_blind else ''}",
              json.loads(have) if have else None, drop_case(value))
    check("rewinddir reads the listing again from the start", got.get("rewinddir starts again"), "true")
    check("getdirentries in the same order, . and .. first, at the old layout",
          json.loads(got.get("getdirentries", "null") or "null"),
          [x[0] for x in drop_case(want["readdir"])])
    check("an enumerator's entries each have their attributes, and skipDescendants skips",
          (got.get("...each with its attributes"), got.get("...and skipDescendants leaves sub/inner out")),
          ("true", "true"))
    check("é made composed is listed decomposed",
          json.loads(got.get("name:composed listed", "null") or "null"), [".", "..", "eÌ\u0081"])
    check("statfs of the temporary directory: I/O size, flags and subtype",
          got.get("statfs iosize flags fssubtype"), "2097152 0x00809010 3")
    check("pathconf: a file's size and an extended attribute's in bits",
          got.get("pathconf FILESIZEBITS XATTR_SIZE_BITS"), "64 31")


@tier("local")
def check_the_time_conversions_answer_as_the_device_did() -> None:
    """libc's time conversions in the guest's zone, as an iPhone 5 on iOS 9.0.2 answered them.

    The device's cases (libc_locale.m) set TZ with setenv and called tzset. libc_locale_time asked
    localtime_r of 2010-06-07 12:34:56 UTC and strftime of it by each conversion: New York's 08:34
    EDT, tm_gmtoff -14400 and tm_zone "EDT"; GMT's 12:34; "bogus/zone" UTC. Purple Emulator kept TZ in
    the guest's environment and converted in the Mac's zone whatever it said -- 21:34 JST in every
    zone, tm_zone NULL -- and strftime's %z and %s answered in the Mac's zone whatever the tm said.
    And with TZ back at GMT, strptime of "...+0900" with %z is converted to local time, GMT's (tm_hour
    3, timegm 1275881696), and a format that names no day of the week or of the year leaves tm_wday
    and tm_yday as they were; Purple Emulator had 12 and the host's own day numbers. Out of room,
    strftime answers 0 and leaves what fitted in the buffer. libc_locale_mktime asked, in GMT,
    America/New_York and JST-9, tzset's tzname, timezone and daylight; localtime by pointer, with
    tm_gmtoff and tm_zone, the cell and the name the same each call; mktime of eighteen questions --
    fields out of range, a tm_isdst the zone disagrees with, the wall times New York's clocks skipped
    and read twice, years a 32-bit time_t does or does not reach -- and the tm as it wrote it back;
    gmtime ("UTC") and timegm of the same.

    **m32run --device-time** asks the same through the bridge -- the guest's setenv and tzset, which
    never set the process's TZ -- in the case's own shapes, and every line is held to the device's
    answer as tests/data/device_time_iphone5_ios9.txt records it (92 lines). The device agreed with
    the engine, which answers at the edges as the Mac's libc does
    (check_the_guest_time_zone_is_read_as_this_hosts_libc_reads_it), in all but one name: tzname[1]
    of a zone with no summer time, tzcode's WILDABBR, is "WILDABBR" in iOS 9's libc where today's
    tzcode, the Mac's, says "   ".

    And two questions the case does not ask, of the same names: strftime's %Z of a tm with no tm_zone
    is tzname[tm_isdst != 0], and nothing for a tm_isdst below 0, as the guest's libc (FreeBSD's
    strftime) has it -- held to the device's tzname of each zone; and once the guest unsets TZ and
    calls tzset, the names are the process's zone's, which the host's libc says -- m32run is started
    with TZ=JST-9 in its environment, so they are to be what the device said of JST-9, "WILDABBR"
    though the host's libc says "   ".
    """
    print("\nthe time conversions answer as the device's did")
    out = _m32run("--device-time", TZ="JST-9")
    got: dict[str, object] = {}
    for line in out.splitlines():
        m = re.match(r"^  ([^\t]+)\t(.*)$", line)
        if m:
            try:
                got[m.group(1)] = json.loads(m.group(2))
            except ValueError:
                got[m.group(1)] = m.group(2)
    check("...nothing it asked was declined", [k for k, v in got.items() if str(v).startswith("declined")], [])
    device: dict[str, object] = {}
    for line in (_DATA / "device_time_iphone5_ios9.txt").read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        what, value = line.split("\t")
        device[what] = json.loads(value)
        check(what, got.get(what), device[what])

    for zone in ("GMT", "America/New_York", "JST-9"):
        check(f"strftime's %Z of a tm with no tm_zone, in {zone}, is the device's tzname[tm_isdst != 0]",
              got.get(f"strftime:%Z,{zone}"), [*device[f"tzname:{zone}"]["tzname"], ""])
    check("a guest that names no zone, in a process whose zone is JST-9, has the names the device gave JST-9",
          got.get("tzname:(unset)"), device["tzname:JST-9"])
    check("...and strftime's %Z of a tm with no tm_zone says them",
          got.get("strftime:%Z,(unset)"), [*device["tzname:JST-9"]["tzname"], ""])


_NETWORK_PROGRAM = r"""
#include "ios32/guest_network.h"

#include <arpa/inet.h>

#include <cstdio>
#include <deque>
#include <initializer_list>

using namespace ios32::net;

namespace {

// One entry of a host's list: a name, its flags, and an IPv4 address with
// its mask and far end -- or no address, which is a link entry.
struct E {
    const char* name;
    unsigned flags;
    const char* addr;
    const char* mask;
    const char* dst;
};

std::deque<struct sockaddr_in> ins;
std::deque<struct sockaddr> links;
std::deque<struct ifaddrs> nodes;

struct sockaddr* in4(const char* text) {
    if (!text) return nullptr;
    struct sockaddr_in s = {};
    s.sin_len = sizeof s;
    s.sin_family = AF_INET;
    inet_pton(AF_INET, text, &s.sin_addr);
    ins.push_back(s);
    return reinterpret_cast<struct sockaddr*>(&ins.back());
}

struct ifaddrs* chain(std::initializer_list<E> es) {
    struct ifaddrs* head = nullptr;
    struct ifaddrs* tail = nullptr;
    for (const E& e : es) {
        struct ifaddrs n = {};
        n.ifa_name = const_cast<char*>(e.name);
        n.ifa_flags = e.flags;
        if (e.addr) {
            n.ifa_addr = in4(e.addr);
            n.ifa_netmask = in4(e.mask);
            n.ifa_dstaddr = in4(e.dst);
        } else {
            struct sockaddr l = {};
            l.sa_len = 16;
            l.sa_family = 18;
            links.push_back(l);
            n.ifa_addr = &links.back();
        }
        nodes.push_back(n);
        if (tail) tail->ifa_next = &nodes.back();
        else head = &nodes.back();
        tail = &nodes.back();
    }
    return head;
}

// The hosts' own numbers for their interfaces.
unsigned numbers(const char* name) {
    static const struct {
        const char* name;
        unsigned index;
    } table[] = {{"lo0", 1},       {"lo", 1},     {"eth0", 2},  {"gif0", 2},    {"docker0", 3},
                 {"pdp_ip0", 3},   {"pdp_ip1", 4}, {"en1", 8},   {"ap1", 10},    {"en0", 11},
                 {"awdl0", 13},    {"utun0", 17},  {"en7", 20},  {"utun3", 25},  {"bridge100", 30}};
    for (const auto& e : table)
        if (!strcmp(e.name, name)) return e.index;
    return 0;
}

std::string ip(uint32_t a) {
    char b[16];
    inet_ntop(AF_INET, &a, b, sizeof b);
    return b;
}

void hex(const uint8_t* p, size_t n) {
    for (size_t i = 0; i < n; ++i) printf("%02x", p[i]);
}

void say(const char* label, std::initializer_list<E> es) {
    const std::vector<HostInterface> host = hostInterfaces(es.size() ? chain(es) : nullptr, numbers);
    const std::vector<uint16_t> by = carriers(host);
    printf("%s carriers", label);
    for (size_t k = 0; k < host.size(); ++k) printf(" %s:%u", host[k].name.c_str(), by[k]);
    printf("\n%s shown", label);
    const std::vector<Shown> s = shown(host);
    for (uint32_t g = 0; g < kInterfaceCount; ++g) {
        printf(" %s:%#x", kInterfaces[g].name, s[g].flags);
        for (const Address& a : s[g].inet)
            printf(",%s/%s>%s", ip(a.addr).c_str(), a.hasMask ? ip(a.mask).c_str() : "-",
                   a.hasDst ? ip(a.dst).c_str() : "-");
    }
    printf("\n%s host", label);
    for (uint32_t g = 0; g <= 10; ++g) printf(" %u", hostIndexOf(g, host));
    printf("\n%s guest", label);
    for (uint32_t h : {0u, 1u, 2u, 3u, 4u, 8u, 10u, 11u, 13u, 20u, 25u, 30u, 99u}) printf(" %u:%u", h, guestIndexOf(h, host));
    printf("\n");
}

}  // namespace

int main() {
    for (const Interface& i : kInterfaces) {
        const Interface* n = named(i.name);
        const Interface* m = numbered(i.index);
        printf("table %s %u %u %u %u %u %#x %d\n", i.name, i.index, i.type, i.addrlen, i.hdrlen, i.mtu, i.flags,
               n == &i && m == &i);
        printf("link %s ", i.name);
        const std::vector<uint8_t> dl = linkAddress(i);
        hex(dl.data(), dl.size());
        printf("\ndata %s ", i.name);
        const std::array<uint8_t, kIfData> d = linkData(i);
        hex(d.data(), d.size());
        printf("\nifinfo %s ", i.name);
        const std::vector<uint8_t> m2 = ifInfoMessage(i, i.flags | kIffUp | kIffRunning);
        hex(m2.data(), m2.size());
        printf("\n");
    }
    printf("none %d %d %d %d %d %d %d\n", named("bridge0") == nullptr, named("") == nullptr,
           named("en2") == nullptr, named("pdp_ip4") == nullptr, named(nullptr) == nullptr,
           numbered(0) == nullptr, numbered(10) == nullptr);
    const Interface seven = {"bridge0", 10, 209, 6, 14, 1500, 0x8863};
    const std::vector<uint8_t> dl = linkAddress(seven);
    printf("seven ");
    hex(dl.data(), dl.size());
    const std::vector<uint8_t> m = ifInfoMessage(seven, seven.flags);
    printf(" %zu\n", m.size());
    printf("offsets");
    for (const auto& lo : {std::pair<int, int>{0, 25}, {0, 66}, {41, 9}, {41, 125}, {41, 12}, {41, 13}, {0, 9},
                           {41, 25}, {0, 12}, {0xffff, 25}, {6, 25}})
        printf(" %d,%d:%d", lo.first, lo.second, indexOffsetOf(lo.first, lo.second));
    printf("\n");

    // A Mac: a virtual machine's bridge listed before en0, a VPN's tunnel.
    say("mac", {{"lo0", 0x8049, nullptr, nullptr, nullptr},
                {"lo0", 0x8049, "127.0.0.1", "255.0.0.0", "127.0.0.1"},
                {"gif0", 0x8010, nullptr, nullptr, nullptr},
                {"bridge100", 0x8863, nullptr, nullptr, nullptr},
                {"bridge100", 0x8863, "192.168.64.1", "255.255.255.0", "192.168.64.255"},
                {"en0", 0x8863, nullptr, nullptr, nullptr},
                {"en0", 0x8863, "192.168.1.10", "255.255.255.0", "192.168.1.255"},
                {"en0", 0x8863, "192.168.1.11", "255.255.255.0", nullptr},
                {"en1", 0x8963, nullptr, nullptr, nullptr},
                {"awdl0", 0x8943, nullptr, nullptr, nullptr},
                {"utun3", 0x8051, nullptr, nullptr, nullptr},
                {"utun3", 0x8051, "10.8.0.2", "255.255.255.255", "10.8.0.1"}});
    // A Mac whose en0 is not joined, on a USB Ethernet adapter, with a VPN
    // listed first.
    say("away", {{"lo0", 0x8049, "127.0.0.1", "255.0.0.0", nullptr},
                 {"en0", 0x8823, nullptr, nullptr, nullptr},
                 {"utun0", 0x8051, "10.8.0.2", "255.255.255.255", "10.8.0.1"},
                 {"en7", 0x8863, nullptr, nullptr, nullptr},
                 {"en7", 0x8863, "10.0.0.5", "255.0.0.0", nullptr}});
    // x86Sim's Linux: lo and eth0, and a container bridge that is not
    // running; Linux's own IFF_MULTICAST (0x1000).
    say("linux", {{"lo", 0x49, nullptr, nullptr, nullptr},
                  {"eth0", 0x1043, nullptr, nullptr, nullptr},
                  {"docker0", 0x1003, nullptr, nullptr, nullptr},
                  {"lo", 0x49, "127.0.0.1", "255.0.0.0", nullptr},
                  {"docker0", 0x1003, "172.18.0.1", "255.255.0.0", "172.18.255.255"},
                  {"eth0", 0x1043, "172.17.0.2", "255.255.0.0", "172.17.255.255"}});
    // An iOS device on cellular data, its Wi-Fi off, a VPN up.
    say("cellular", {{"lo0", 0x8049, nullptr, nullptr, nullptr},
                     {"lo0", 0x8049, "127.0.0.1", "255.0.0.0", "127.0.0.1"},
                     {"pdp_ip0", 0x8051, nullptr, nullptr, nullptr},
                     {"pdp_ip0", 0x8051, "10.20.30.40", "255.255.255.255", "10.20.30.40"},
                     {"pdp_ip1", 0x8010, nullptr, nullptr, nullptr},
                     {"ap1", 0x8802, nullptr, nullptr, nullptr},
                     {"en0", 0x8822, nullptr, nullptr, nullptr},
                     {"en1", 0x8822, nullptr, nullptr, nullptr},
                     {"awdl0", 0x8802, nullptr, nullptr, nullptr},
                     {"utun0", 0x8051, "10.8.0.2", "255.255.255.255", "10.8.0.1"}});
    // ...on Wi-Fi and cellular both.
    say("both", {{"lo0", 0x8049, "127.0.0.1", "255.0.0.0", "127.0.0.1"},
                 {"pdp_ip0", 0x8051, "10.20.30.40", "255.255.255.255", "10.20.30.40"},
                 {"en0", 0x8863, "192.168.0.7", "255.255.255.0", "192.168.0.255"}});
    // A host with nothing but its loopback, and one that could not say.
    say("offline", {{"lo0", 0x8049, "127.0.0.1", "255.0.0.0", nullptr}});
    say("none", {});
    return 0;
}
"""


def _device_net() -> dict[str, tuple[object, str | None]]:
    """tests/data/device_net_iphone5_ios9.txt: each question's value, and its bytes where it has them."""
    device: dict[str, tuple[object, str | None]] = {}
    for line in (_DATA / "device_net_iphone5_ios9.txt").read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        what, value, *rest = line.split("\t")
        device[what] = (json.loads(value), rest[0] if rest else None)
    return device


def _as_the_guest_has_it(o: object) -> object:
    """A device's answer with its own hardware address ("other") as the one a guest is given, 02:00:00:00:00:00."""
    if isinstance(o, dict):
        return {k: ("02:00:00:00:00:00" if k == "address" and v == "other" else _as_the_guest_has_it(v))
                for k, v in o.items()}
    if isinstance(o, list):
        return [_as_the_guest_has_it(v) for v in o]
    return o


@tier("local")
def check_the_network_interfaces_answer_as_the_device_did() -> None:
    """The network interfaces by name and by number, as an iPhone 5 on iOS 9.0.2 answered them (net.ifname.*).

    The device has nine, numbered in this order: lo0 1, the cellular pdp_ip0 to pdp_ip3 2 to 5, ap1 6,
    en0 7, en1 8, awdl0 9. A name it has not, the empty one among them, is if_nametoindex's 0 with errno
    ENXIO; a number it has not -- 0, and 10 onwards -- is if_indextoname's NULL with ENXIO and the
    buffer untouched; a name is written with zeros to IF_NAMESIZE. getifaddrs lists them in that order,
    each with a link entry first: a sockaddr_dl of twenty bytes with the interface's own number and
    type (IFT_LOOP 24 for lo0, IFT_CELLULAR 255 for pdp_ip, IFT_ETHER 6 for the rest), a six-byte
    address for the last four only, and an if_data saying the same, with lo0's header of four and MTU of
    16384 and awdl0's MTU of 1484. The route table's interface list (NET_RT_IFLIST) is one RTM_IFINFO of
    132 bytes for the number asked, nine for 0; SIOCGIFCONF is each interface's link record and then its
    addresses. Purple Emulator answered the host's: if_nametoindex("en0") 11 on this Mac and 0 on
    x86Sim's Linux, which has no en0 -- where the advertising and analytics components that make an
    identifier of the Wi-Fi address give up with nil, and three games died -- a Mac's twenty-two
    interfaces, every link entry numbered 1 and typed IFT_ETHER with a hardware address, `bridge0` cut
    to `bridge`, and a route table of one message whatever was asked.

    **m32run --netnames** asks as the device's case does, through the traps and the bridge, and every
    line is held to tests/data/device_net_iphone5_ios9.txt, but for what is the host's: what an
    address is, and so how many each interface has. Each interface's IPv4 addresses are the host's
    that ios32/guest_network.h's carriers() puts under it, held apart by
    check_which_guest_interface_carries_a_host_address; here they are only counted, and held to be
    lo0's, en0's and pdp_ip's alone. From that count, and the record, the rest is wanted: getifaddrs's
    entries (nine, and the addresses), each interface's flags (the device's, with IFF_UP and IFF_RUNNING
    where it carries an address -- the device's own were with its Wi-Fi joined and no cellular data, so
    en0 and lo0 have them already), SIOCGIFCONF's records (each link record, then [name, AF_INET, 16]
    for each address it carries) and its length. No IPv6 address is listed, so inet6 is 0 where the
    device had three on en0, two on lo0 and one on awdl0: an IPv6 address can be made of the hardware
    address, and a link-local one carries the host's interface number. The device answered its own
    hardware address ("other") to itself; a guest is given 02:00:00:00:00:00, which is what every iOS
    since 7 gives an app.

    And one thing the case does not ask: a guest's number going back to the host. A datagram socket
    bound with IP_BOUND_IF to en0's and to lo0's numbers is bound, on the host, to the host interface
    that carries each (hostIndexOf), and getsockopt reads the guest's numbers back; 0 unbinds; 12,
    which the device has not, is ENXIO.
    """
    print("\nthe network interfaces answer as the device's did")
    out = _m32run("--netnames")
    lines = [json.loads(raw[len("NETNAME "):]) for raw in out.splitlines() if raw.startswith("NETNAME ")]
    got = {x["case"][len("net.ifname."):]: x for x in lines if "case" in x}
    device = _device_net()
    check("m32run --netnames asks the 53 questions the device answered, and no other",
          (sorted(got), len(device)), (sorted(device), 53))
    names = [n for _, n in device["if_nameindex"][0]["list"]]
    inet = {n: (got.get(f"getifaddrs.{n}") or {}).get("value", {}).get("inet", 0) for n in names}
    check("the host's IPv4 addresses are lo0's, en0's and the pdp_ip interfaces' alone, and lo0 carries one",
          (sorted(n for n in names if inet[n]
                  and n not in ("lo0", "en0", "pdp_ip0", "pdp_ip1", "pdp_ip2", "pdp_ip3")), inet["lo0"] >= 1),
          ([], True))

    def flags(text: str, name: str) -> str:
        return f"0x{int(text, 16) | (0x41 if inet.get(name) else 0):08x}"

    for what, (value, raw) in device.items():
        want = _as_the_guest_has_it(value)
        if what == "getifaddrs":
            want = {**want, "entries": len(names) + sum(inet.values())}
        elif what.startswith("getifaddrs."):
            n = what.split(".", 1)[1]
            want = {**want, "inet": inet[n], "inet6": 0, "flags": flags(want["flags"], n),
                    "linkEntry": {**want["linkEntry"], "flags": flags(want["linkEntry"]["flags"], n)}}
        elif what.startswith("sysctl.NET_RT_IFLIST."):
            want = {**want, "interfaces": [{**i, "flags": flags(i["flags"], i["sockaddr"]["name"])}
                                           for i in want["interfaces"]]}
        elif what == "ioctl.SIOCGIFCONF":
            records = []
            for e in want["entries"]:
                if e[1] == 18:
                    records += [e] + [[e[0], 2, 16]] * inet[e[0]]
            want = {**want, "entries": records, "length": sum(16 + max(16, e[2]) for e in records)}
        line = got.get(what) or {}
        check(f"net.ifname.{what}", (line.get("value"), line.get("bytes")), (want, raw))

    bound = [json.loads(raw[len("NETBOUND "):]) for raw in out.splitlines() if raw.startswith("NETBOUND ")]
    check("a socket bound with IP_BOUND_IF to en0's number and to lo0's is bound to the host's interfaces "
          "that carry them and reads the guest's numbers back; 0 unbinds; 12 is ENXIO",
          [(b["asked"], b["set"], b["errno"], b["host"] == b["want"], b["want"] > 0, b["got"], b["read"])
           for b in bound],
          [(7, 0, 0, True, True, 0, 7), (1, 0, 0, True, True, 0, 1), (0, 0, 0, True, False, 0, 0),
           (12, -1, 6, True, False, 0, 0)])


@tier("mac")
def check_which_guest_interface_carries_a_host_address() -> None:
    """ios32/guest_network.h: the device's table, and which of its interfaces each host address is listed under.

    The table is the device's (tests/data/device_net_iphone5_ios9.txt): each interface's number, type,
    address length, header length, MTU and flags, found by its name and by its number, and nothing
    else -- not bridge0, the empty name, en2, pdp_ip4, 0 or 10. Its sockaddr_dl is the kernel's: never
    shorter than twenty bytes, and a name of seven letters is all seven (where getifaddrs cut every
    name to six); its RTM_IFINFO is the 112-byte if_msghdr with the flags given and the if_data, then the
    sockaddr_dl rounded to four.

    The host's addresses are listed under the guest's interfaces by carriers(), driven here with
    hosts made by hand: a Mac with a virtual machine's bridge listed before en0 and a VPN (en0's, two
    addresses, the second's broadcast made from its mask); a Mac whose en0 is not joined, on a USB
    Ethernet adapter, with a VPN listed first (en7's, not the tunnel's); x86Sim's Linux (lo is lo0,
    eth0 is en0, a container bridge that is not running is nothing); an iOS device on cellular data
    with its Wi-Fi off and a VPN up (pdp_ip0 carries, en0 carries nothing and is at rest); on Wi-Fi
    and cellular both; a host with its loopback alone; and one that could not say. Each is listed with
    the device's flags, IFF_UP and IFF_RUNNING added where it carries an address -- never the host's,
    Linux's IFF_MULTICAST among them. A guest's number goes back to the host as the host's interface
    that carries it, or the host's of its name, and 0 where the host has neither; and the host's comes
    back as the guest's it would have crossed as. And, read out of the bridge's source: it asks the host
    no interface's name or number for a guest, cuts no name to six bytes, and getifaddrs, SIOCGIFCONF,
    the route table and the socket options go by the header.
    """
    print("\nwhich guest interface carries a host's address")
    bridge = "\n".join(p.read_text() for p in sorted((ROOT / "core/src/bridge").rglob("*.mm")))
    sockets = read_source("core/src/bridge/libc_bridge/call_sysctl_sockets.mm")
    check("the bridge asks the host no interface's name or number for a guest, and cuts no name, and "
          "getifaddrs, SIOCGIFCONF, the route table and the socket options go by the header",
          (re.findall(r"::if_(?:nametoindex|indextoname|nameindex)\s*\(", bridge), "strnlen(name, 6)" in bridge,
           bridge.count("net::shown(net::askHost())"), "net::indexOffsetOf(level, option)" in sockets,
           "net::hostIndexOf(guest_index" in sockets, "net::guestIndexOf(host_index" in sockets),
          ([], False, 4, True, True, True))

    with tempfile.TemporaryDirectory() as d:
        tmp = Path(d)
        (tmp / "network.cpp").write_text(_NETWORK_PROGRAM)
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-O1", "-Wall", "-Wextra", "-Werror",
                                "-I", str(ROOT / "core/include"), str(tmp / "network.cpp"), "-o",
                                str(tmp / "network")], capture_output=True, text=True, timeout=900)
        check("ios32/guest_network.h builds beside a driver, with nothing said",
              (built.returncode, built.stderr.strip()[-2000:]), (0, ""))
        if built.returncode != 0:
            return
        out = subprocess.run([str(tmp / "network")], capture_output=True, text=True, timeout=60).stdout
    said = {}
    for line in out.splitlines():
        head, _, rest = line.partition(" ")
        sub, _, rest2 = rest.partition(" ")
        said[f"{head} {sub}"] = rest2

    device = _device_net()
    names = [n for _, n in device["if_nameindex"][0]["list"]]
    link = {n: device[f"getifaddrs.{n}"][0]["linkEntry"] for n in names}
    at_rest = {n: int(link[n]["flags"], 16) for n in names}

    def dl(name: str, index: int, kind: int, alen: int) -> bytes:
        body = bytes([0, 18]) + index.to_bytes(2, "little") + bytes([kind, len(name), alen, 0]) + name.encode()
        body += (b"\x02" + bytes(alen - 1)) if alen else b""
        size = max(20, len(body))
        return bytes([size]) + body[1:] + bytes(size - len(body))

    def data(kind: int, alen: int, hdrlen: int, mtu: int) -> bytes:
        return bytes([kind, 0, 0, alen, hdrlen, 0, 0, 0]) + mtu.to_bytes(4, "little") + bytes(84)

    for n in names:
        e, s = link[n]["data"], link[n]["sockaddr"]
        check(f"the table's {n} is the device's, found by its name and its number",
              said.get(f"table {n}"),
              f"{s['index']} {s['type']} {s['alen']} {e['hdrlen']} {e['mtu']} {hex(at_rest[n])} 1")
        want_dl = dl(n, s["index"], s["type"], s["alen"])
        msg_flags = at_rest[n] | 0x41
        msg = (bytes([132, 0, 5, 0xe]) + (0x10).to_bytes(4, "little") + msg_flags.to_bytes(4, "little")
               + s["index"].to_bytes(2, "little") + bytes(2) + data(e["type"], e["addrlen"], e["hdrlen"], e["mtu"])
               + want_dl)
        check("...its sockaddr_dl, if_data and RTM_IFINFO",
              (said.get(f"link {n}"), said.get(f"data {n}"), said.get(f"ifinfo {n}")),
              (want_dl.hex(), data(e["type"], e["addrlen"], e["hdrlen"], e["mtu"]).hex(), msg.hex()))
    check("bridge0, the empty name, en2, pdp_ip4 and a null name are none of its; nor are 0 and 10",
          said.get("none 1"), "1 1 1 1 1 1")
    check("a name of seven letters with an address is all seven, in a sockaddr_dl of 21 bytes, its message 136",
          said.get("seven " + dl("bridge0", 10, 209, 6).hex()), "136")
    check("the socket options that hold an interface's number, and where",
          said.get("offsets 0,25:0"),
          "0,66:0 41,9:0 41,125:0 41,12:16 41,13:16 0,9:-1 41,25:-1 0,12:-1 65535,25:-1 6,25:-1")

    def shown(carried: dict[str, list[str]]) -> str:
        return " ".join(f"{n}:{hex(at_rest[n] | (0x41 if carried.get(n) else 0))}"
                        + "".join("," + a for a in carried.get(n, [])) for n in names)

    def guest(pairs: dict[int, int]) -> str:
        return " ".join(f"{h}:{pairs.get(h, 0)}" for h in (0, 1, 2, 3, 4, 8, 10, 11, 13, 20, 25, 30, 99))

    wanted = {
        "mac": ("lo0:1 gif0:0 bridge100:0 en0:7 en1:0 awdl0:0 utun3:0",
                {"lo0": ["127.0.0.1/255.0.0.0>127.0.0.1"],
                 "en0": ["192.168.1.10/255.255.255.0>192.168.1.255", "192.168.1.11/255.255.255.0>192.168.1.255"]},
                "0 1 0 0 0 0 0 11 8 13 0", {1: 1, 8: 8, 11: 7, 13: 9}),
        "away": ("lo0:1 en0:0 utun0:0 en7:7",
                 {"lo0": ["127.0.0.1/255.0.0.0>-"], "en0": ["10.0.0.5/255.0.0.0>10.255.255.255"]},
                 "0 1 0 0 0 0 0 20 0 0 0", {1: 1, 20: 7}),
        "linux": ("lo:1 eth0:7 docker0:0",
                  {"lo0": ["127.0.0.1/255.0.0.0>-"], "en0": ["172.17.0.2/255.255.0.0>172.17.255.255"]},
                  "0 1 0 0 0 0 0 2 0 0 0", {1: 1, 2: 7}),
        "cellular": ("lo0:1 pdp_ip0:2 pdp_ip1:3 ap1:0 en0:0 en1:0 awdl0:0 utun0:0",
                     {"lo0": ["127.0.0.1/255.0.0.0>127.0.0.1"],
                      "pdp_ip0": ["10.20.30.40/255.255.255.255>10.20.30.40"]},
                     "0 1 3 4 0 0 10 11 8 13 0", {1: 1, 3: 2, 4: 3, 8: 8, 10: 6, 11: 7, 13: 9}),
        "both": ("lo0:1 pdp_ip0:2 en0:7",
                 {"lo0": ["127.0.0.1/255.0.0.0>127.0.0.1"],
                  "pdp_ip0": ["10.20.30.40/255.255.255.255>10.20.30.40"],
                  "en0": ["192.168.0.7/255.255.255.0>192.168.0.255"]},
                 "0 1 3 0 0 0 0 11 0 0 0", {1: 1, 3: 2, 11: 7}),
        "offline": ("lo0:1", {"lo0": ["127.0.0.1/255.0.0.0>-"]}, "0 1 0 0 0 0 0 0 0 0 0", {1: 1}),
        "none": ("", {}, "0 0 0 0 0 0 0 0 0 0 0", {}),
    }
    for host, (carriers, carried, to_host, to_guest) in wanted.items():
        check(f"{host}: which guest interface each host interface's IPv4 addresses are listed under, the "
              "guest's nine with their flags and addresses, the host's number for each guest's 0 to 10, and "
              "the guest's for the host's",
              (said.get(f"{host} carriers", "").strip(), said.get(f"{host} shown"), said.get(f"{host} host"),
               said.get(f"{host} guest")),
              (carriers, shown(carried), to_host, guest(to_guest)))
