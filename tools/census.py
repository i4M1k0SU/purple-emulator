#!/usr/bin/env python3
"""What a guest imports that nothing here answers.

An unbridged import stops a guest run where it stands, so the useful question
before an app is ever launched is which of its imports have an answer. Grepping
the bridge sources for each name is the obvious way to ask and it is wrong in
both directions:

  * It misses everything answered generically. A data symbol that names an
    exported object -- NSCocoaErrorDomain, NSInvalidArgumentException, every
    NSNotificationName -- is resolved by dlsym and an isa check with its name
    written down nowhere, and an `OES`-suffixed GL entry point is answered by
    the core name after the suffix is stripped. A grep called fourteen of those
    missing in one run; every one of them already worked.

  * It over-counts a name that merely appears in a comment.

So each import is asked of the thing that will actually have to answer it. The
function side is still a text search -- the bridges are written as a chain of
string comparisons and that is what a match means -- but the data side is
probed for real, by a small programme compiled against the same frameworks the
launcher links, which resolves the symbol and asks the Objective-C runtime
whether what it found is an object. That is the same test bindDataSymbols
applies, run the same way.

    tools/census.py APP.app [APP.app ...]
    tools/census.py --simulator          # every app installed in the launcher
"""

from __future__ import annotations

import argparse
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from tools import fixtures  # noqa: E402
from tools.source_unit import read_unit, units  # noqa: E402

# Where a bridge could answer. Headers are included because a few families are
# answered from a table in one. A file cut into parts is listed once and read
# whole; see source_unit. And the imports the interpreter's loop answers
# itself, whose one table of names is the library's (imports.rs, NAMES).
SOURCES = sorted(
    units(ROOT / "core" / "src", "**/*.mm")
    + units(ROOT / "core" / "src", "**/*.cpp")
    + units(ROOT / "core" / "include" / "ios32", "**/*.h")
    + [ROOT / "rust" / "crates" / "ios32-interpreter" / "src" / "imports.rs"]
)

# Symbols that are never an import in the sense that matters: the Objective-C
# runtime's own metadata, which the class binder answers wholesale.
SKIP = re.compile(r"^_+(OBJC_|objc_empty_)")

# The frameworks the launcher links, so the probe resolves what it would.
FRAMEWORKS = [
    "Foundation", "UIKit", "CoreGraphics", "QuartzCore", "OpenGLES",
    "AudioToolbox", "AVFoundation", "CoreMedia", "CoreVideo", "CoreText",
    "Security", "OpenAL", "SystemConfiguration", "CoreLocation",
    "AddressBook", "MessageUI", "MediaPlayer", "GameKit", "StoreKit",
]

PROBE = r"""
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#include <stdio.h>

// The same question ObjCBridge::bindDataSymbols asks by inspection: does this
// symbol hold something the Objective-C runtime knows? Read through the kernel
// because a symbol that is not an object pointer at all may not be readable.
static int isObject(const void* obj) {
    uintptr_t addr = (uintptr_t)obj;
    if (!addr) return 0;
    // No shortcut for a tagged pointer, though bindDataSymbols has one. A
    // function symbol resolves here too, and what is read through it is the
    // first eight bytes of its instructions -- which set the top bit often
    // enough that "tagged, therefore an object" called every socket call and
    // the whole of AddressBook already answered. A framework constant is a
    // real allocation with a registered class, so requiring that costs
    // nothing and is the only test that separates the two.
    if (addr >> 63) return 0;
    uintptr_t isa = 0;
    vm_size_t got = 0;
    if (vm_read_overwrite(mach_task_self(), (vm_address_t)addr, sizeof isa,
                          (vm_address_t)&isa, &got) != KERN_SUCCESS ||
        got != sizeof isa) {
        return 0;
    }
    const void* cls = (const void*)(isa & 0x007ffffffffffff8ull);
    if (!cls) return 0;
    int n = objc_getClassList(NULL, 0);
    Class* all = (Class*)malloc(sizeof(Class) * n);
    objc_getClassList(all, n);
    int found = 0;
    for (int i = 0; i < n && !found; ++i) {
        found = (const void*)all[i] == cls ||
                (const void*)object_getClass(all[i]) == cls;
    }
    free(all);
    return found;
}

// A library the guest links, opened the way ObjCBridge::loadImportLibrary
// opens one when a bind cannot be found without it: by its leaf, as a plain
// dylib under /usr/lib/swift or /usr/lib, or as a public or private framework.
static void openLibrary(const char* leaf) {
    char path[1024];
    size_t n = strlen(leaf);
    if (n > 6 && strcmp(leaf + n - 6, ".dylib") == 0) {
        snprintf(path, sizeof path, "/usr/lib/swift/%s", leaf);
        if (dlopen(path, RTLD_LAZY)) return;
        snprintf(path, sizeof path, "/usr/lib/%s", leaf);
        if (dlopen(path, RTLD_LAZY)) return;
    }
    snprintf(path, sizeof path, "/System/Library/Frameworks/%s.framework/%s", leaf, leaf);
    if (dlopen(path, RTLD_LAZY)) return;
    snprintf(path, sizeof path, "/System/Library/PrivateFrameworks/%s.framework/%s", leaf, leaf);
    dlopen(path, RTLD_LAZY);
}

int main(int argc, char** argv) { @autoreleasepool {
    // "+Leaf" arguments name the libraries to open first.
    for (int i = 1; i < argc; ++i)
        if (argv[i][0] == '+') openLibrary(argv[i] + 1);
    for (int i = 1; i < argc; ++i) {
        if (argv[i][0] == '+') continue;
        void** slot = (void**)dlsym(RTLD_DEFAULT, argv[i]);
        const char* verdict = !slot ? "absent" : (isObject(*slot) ? "object" : "opaque");
        printf("%s %s\n", argv[i], verdict);
    }
    return 0;
} }
"""


def bridge_sources() -> dict:
    return {p: read_unit(p) for p in SOURCES}


def bridge_text(sources: dict | None = None) -> str:
    return "\n".join((sources or bridge_sources()).values())


# The slices this emulator can run, best first -- the same order and the same
# reasons as SLICE_ORDER in rust/crates/ios32-macho/src/lib.rs.
SLICES = ["armv7s", "armv7", "armv6"]


def undefined_symbols(binary: Path) -> list[str]:
    """What the slice this emulator would load leaves for somebody else to define.

    The slice has to be named. `nm` on a universal binary reads the one that
    matches the machine it is running on, which on an Apple Silicon Mac is the
    arm64 one -- and an app with an arm64 slice of its own has the census
    reading a program Purple Emulator will never execute. It reports
    __Unwind_Resume and __gxx_personality_v0 as gaps there: real imports of
    its 64-bit half, where exceptions are unwound by DWARF, and absent from
    the armv7 half that actually runs, which unwinds by setjmp; and the armv7
    half's own imports go uncounted.
    """
    archs = subprocess.run(["lipo", "-archs", str(binary)],
                           capture_output=True, text=True).stdout.split()
    pick = next((s for s in SLICES if s in archs), None)
    cmd = ["nm", "-mu"] + (["-arch", pick] if pick else []) + [str(binary)]
    out = subprocess.run(cmd, capture_output=True, text=True).stdout
    names = set()
    for line in out.splitlines():
        m = re.search(r"external (_[A-Za-z0-9_$]+)", line)
        if m:
            names.add(m.group(1))
    return sorted(names)


def bundled_libraries(app: Path) -> list[Path]:
    return sorted((app / "Frameworks").glob("*.dylib")) if (
        app / "Frameworks").is_dir() else []


def bundled_imports(app: Path) -> set[str]:
    """What the app's own dylibs leave for this bridge, which the app never names.

    The loader maps them beside the executable and binds every image the same
    way -- `libswiftCore's own binds reach back into Foundation through this
    side's traps`, in Loader::load -- so a symbol only the Swift runtime
    imports traps exactly like one the app imports, and a census that read the
    executable alone could not see it coming. An app's imports can be in this
    set and in no other, and one of them can end the process: libswiftCore
    takes a read lock around its protocol conformance cache, and an unbridged
    pthread_rwlock_rdlock traps inside -[UIClassSwapper initWithCoder:], which
    comes back nil, which NSKeyedUnarchiver raises over -- above this bridge's
    exception boundary, so the whole launcher goes with it. Nothing about the
    app's own import table says any of that.
    """
    out: set[str] = set()
    for lib in bundled_libraries(app):
        out |= set(undefined_symbols(lib))
    return out


def bundled_exports(app: Path) -> set[str]:
    """What the app's own dylibs define, which is not a gap for that app.

    An app of 2016 carries its Swift runtime beside its executable -- fifteen
    dylibs or more -- and every `_swift_*` and every mangled overlay
    entry it imports is resolved by one of them at load time. The loader does
    that already (see Loader::load); a census that did not know it reported
    hundreds of gaps for such an app, most of them symbols the app had
    brought with it. What is left after this subtraction is what would really
    trap.
    """
    out: set[str] = set()
    for lib in bundled_libraries(app):
        # Out of the export trie, not the symbol table. A Swift dylib of this
        # era keeps eleven names in its symtab and seventeen hundred in its
        # trie, so `nm` answers almost nothing about it -- which is how a
        # census that used nm still reported hundreds of symbols the app had
        # brought with it.
        r = subprocess.run(["xcrun", "dyld_info", "-exports", str(lib)],
                           capture_output=True, text=True).stdout
        for line in r.splitlines():
            parts = line.split()
            if len(parts) == 2 and parts[0].startswith("0x"):
                out.add(parts[1])
    return out


# The system libraries the launcher ships as guest code, by the last component
# of the install name an app links them under -- which is what an image
# records and what the launcher matches. See kShippedLibraries in
# core/host/guest_runtime.mm, which loads one for an app that links it.
SHIPPED_LIBRARIES = {
    "libxml2.2.dylib": ROOT / "ios32/GuestLibraries/libxml2.2.guestlib",
}


def linked_libraries(binary: Path) -> set[str]:
    """The last component of every library the loaded slice links."""
    archs = subprocess.run(["lipo", "-archs", str(binary)],
                           capture_output=True, text=True).stdout.split()
    pick = next((s for s in SLICES if s in archs), None)
    cmd = ["otool"] + (["-arch", pick] if pick else []) + ["-L", str(binary)]
    out = subprocess.run(cmd, capture_output=True, text=True).stdout
    return {m.group(1) for m in re.finditer(r"^\s+\S*?([^/\s]+) \(compat", out, re.M)}


_shipped_cache: dict[str, tuple[set[str], set[str]]] = {}


def shipped_library(name: str) -> tuple[set[str], set[str]]:
    """What a shipped library defines, and what it leaves for the bridges.

    A .guestlib is the dylib gzipped (see tools/guestlibs), so it is let out
    into a scratch file for nm and gone again.
    """
    if name not in _shipped_cache:
        import gzip
        with tempfile.TemporaryDirectory() as tmp:
            lib = Path(tmp) / name
            lib.write_bytes(gzip.decompress(SHIPPED_LIBRARIES[name].read_bytes()))
            out = subprocess.run(["nm", "-gU", str(lib)], capture_output=True,
                                 text=True).stdout
            exports = {ln.split()[-1] for ln in out.splitlines() if ln.strip()}
            _shipped_cache[name] = (exports, set(undefined_symbols(lib)))
    return _shipped_cache[name]


def shipped_for(binary: Path, app: Path) -> tuple[set[str], set[str]]:
    """The exports and imports of the shipped libraries this app is given.

    The launcher gives one to an app whose executable or own libraries link it
    and which did not bring a copy of its own -- whose copy, being among the
    app's libraries, is already in bundled_exports.
    """
    linked = linked_libraries(binary)
    for lib in bundled_libraries(app):
        linked |= linked_libraries(lib)
    brought = {lib.name for lib in bundled_libraries(app)}
    exports: set[str] = set()
    imports: set[str] = set()
    for name in SHIPPED_LIBRARIES:
        if name in linked and name not in brought:
            e, i = shipped_library(name)
            exports |= e
            imports |= i
    return exports, imports


def claim_tables():
    """The generator's own reading of what the hand-written bridges answer.

    Reused rather than repeated. Several families are claimed by a prefix
    rather than one name at a time -- `sym.compare(0, 8, "_SecItem") == 0`
    answers all four keychain calls -- and a search for the full name finds
    nothing, so a census that only searched for names reported SecItemDelete
    and SecItemUpdate as gaps while the bridge was answering them.

    Only the *exact* half is taken from the generator. Its prefix list is
    deliberately generous -- it exists to stop a generated bridge shadowing a
    hand-written one, where over-claiming costs nothing and under-claiming is
    a silent regression -- and a census wants the opposite. See
    prefixes_that_answer_everything.
    """
    sys.path.insert(0, str(ROOT / "tools"))
    argv, sys.argv = sys.argv, ["generate_bridges.py"]
    try:
        import generate_bridges as gb
        return gb.claimed(ROOT)[0]
    except Exception:
        return set()
    finally:
        sys.argv = argv


# `sym.compare(0, N, "_prefix") == 0`, and the block it guards.
_PREFIX_GUARD = re.compile(r'sym\.compare\(\s*0\s*,\s*\d+\s*,\s*'
                           r'"(_[A-Za-z0-9_]*)"\s*\)\s*==\s*0')


def _guarded_block(text: str, start: int) -> str | None:
    """The braces the guard at `start` opens, or None if it opens none.

    A statement ending before the next brace means the compare was never a
    guard on a block: `if (sym.compare(0, 3, "___") == 0) a.next();` asks
    whether the printf already being handled is the _chk form, and taking the
    next unrelated `{` for its body read the whole `___` family -- __cxa_throw
    among them -- as answered.
    """
    i = text.find("{", start)
    semi = text.find(";", start)
    if i < 0 or (semi >= 0 and semi < i):
        return None
    depth, j = 0, i
    while j < len(text):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[i + 1:j]
        j += 1
    return None


def prefixes_that_answer_everything(text_by_file: dict) -> list[str]:
    """Prefixes whose block answers whatever arrives, not just what it names.

    A prefix guard is two different things in these sources. `_SecItem` opens
    a block that ends in `r.handled = true; return r;` at its own level: every
    name under that prefix is answered, whatever it is. `_sqlite3` opens a
    chain of `sym == "..."` tests and then *falls out of the bottom* -- so it
    answers the forty it names and nothing else, and the twenty-eight it does
    not name have no answer at all.

    Reading both as a claim on the whole family is how the census came to
    report `basic_string::resize` as answered while the running app was
    printing `unimplemented import` for it, along with twenty-seven sqlite3
    entry points and nine of libdispatch. So the test is whether the block
    ends by answering unconditionally, which is the difference itself and not
    a proxy for it.

    Two guards are not claims at all and fail this for the right reason: the
    `_gl` one is inside `if (trace() && ...)` and only logs, and OpenAL's is
    `!= 0` -- an early decline, which is why the pattern requires `== 0`.
    """
    out = []
    for text in text_by_file.values():
        for m in _PREFIX_GUARD.finditer(text):
            body = _guarded_block(text, m.end())
            if body is None:
                continue
            depth, answers = 0, False
            for line in body.split("\n"):
                if depth == 0 and re.match(r"^(return\b|r\.handled\s*=\s*true)",
                                           line.strip()):
                    answers = True
                depth += line.count("{") - line.count("}")
            if answers:
                out.append(m.group(1))
    return sorted(set(out))


_PREFIX_STRIP = re.compile(r'sym\.compare\(\s*0\s*,\s*(\d+)\s*,\s*'
                           r'"(_[A-Za-z0-9_]*)"\s*\)\s*==\s*0')
_SUFFIX_TEST = re.compile(r'==\s*"([A-Za-z0-9_]+)"')
# `auto op_is = [&](const char* what) { ... strcmp(tail, what) ... };` -- a
# lambda that tests the stripped tail, so that the names are its *arguments*
# rather than the right-hand side of a comparison.
_TAIL_PREDICATE = re.compile(
    r'auto\s+(\w+)\s*=\s*\[[^\]]*\]\s*\(\s*const\s+char\s*\*\s*(\w+)\s*\)'
    r'\s*(?:->[^{]*)?\{(.*?)\};', re.S)
# What a prefix was stripped *into*: the assignment the strip is the
# right-hand side of. `const char* const pthread_tail =` before the compare.
_STRIPPED_INTO = re.compile(r'(\w+)\s*=\s*\Z')


def names_spelled_as_prefix_and_suffix(text_by_file: dict) -> set[str]:
    """Names a bridge answers by taking the prefix off and testing the rest.

    A third spelling, alongside the `sym == "_glClear"` chains
    answered_by_text reads and the whole-family blocks
    prefixes_that_answer_everything reads. The rwlock family is written this
    way -- the prefix is compared, `sym.c_str() + 16` is the operation, and the
    operation is tested against nine literals -- because answering nine names
    that differ in one word by writing nine branches is how the branches drift
    apart.

    It is the same mistake as the sqlite3 one in the other direction: the
    census reported _pthread_rwlock_rdlock, _wrlock and _unlock as gaps for
    an app while the bridge was answering all three, so the work queue
    listed three entry points somebody had already written.

    Only counted when the source demonstrably strips *that* prefix -- the same
    character count, into a variable -- and then tests that variable. A prefix
    compared and never taken off says nothing about what follows it.

    The tail is tested two ways and both are read here. Inline, against a
    literal, which is what this function was first written for; and through a
    one-line predicate that holds the strcmp, which is what the pthread family
    became when it was lifted out of dispatch's chain for speed. Nothing about
    what that block answers changed in the move -- its own comment says so --
    but the `== "rdlock"` this looked for went with it, and all three rwlock
    entry points came back onto the work queue in the same run, while the
    bridge was answering all three.
    """
    out: set[str] = set()
    for text in text_by_file.values():
        for m in _PREFIX_STRIP.finditer(text):
            n, prefix = int(m.group(1)), m.group(2)
            if len(prefix) != n:
                continue
            # The window is the rest of the enclosing statement's neighbourhood:
            # the strip and the tests are written together, and a whole file
            # would let any two unrelated blocks lend each other suffixes.
            window = text[m.end():m.end() + 2000]
            if f"sym.c_str() + {n}" not in window and f"sym.substr({n})" not in window:
                continue
            for s in _SUFFIX_TEST.finditer(window):
                out.add(prefix + s.group(1))
            # The name the strip was assigned to, which is what a predicate has
            # to mention for its arguments to be names of this family. Without
            # it any `foo("bar")` in the next two thousand characters would
            # read as a claim, and over-claiming here is silent: it takes a
            # real gap off the list.
            into = _STRIPPED_INTO.search(text[max(0, m.start() - 200):m.start()])
            if not into:
                continue
            for p in _TAIL_PREDICATE.finditer(window):
                called, arg, body = p.group(1), p.group(2), p.group(3)
                if "strcmp(" not in body or arg not in body:
                    continue
                if into.group(1) not in body:
                    continue
                for c in re.finditer(rf'\b{re.escape(called)}\(\s*"([A-Za-z0-9_]+)"\s*\)',
                                     window):
                    out.add(prefix + c.group(1))
    return out


# `imp.symbol.compare(0, 4, "_kAB") == 0 && imp.symbol.find("Property") != npos`
# -- a data symbol claimed by the shape of its name rather than by the name.
_DATA_PATTERN = re.compile(
    r'imp\.symbol\.compare\(\s*0\s*,\s*(\d+)\s*,\s*"([^"]*)"\s*\)\s*==\s*0'
    r'\s*&&\s*imp\.symbol\.find\(\s*"([^"]*)"\s*\)\s*!=\s*std::string::npos')
# The boolean such a test is written into, which is what `size` is set from.
_DATA_BOOL = re.compile(r'bool\s+(\w+)\s*=(?P<rhs>[^;]*);', re.S)


def data_symbols_claimed_by_pattern(text_by_file: dict) -> list[tuple[str, str]]:
    """Data symbols bindDataSymbols answers by the shape of the name.

    A data symbol is answered by being *sized*: bindDataSymbols works out how
    many bytes the guest's variable needs, allocates that many, zeroes them and
    writes the address into every site that imports it. Almost all of those
    decisions name the symbol -- `imp.symbol == "_kCFAllocatorDefault"` -- and
    answered_by_text finds them. One does not. The AddressBook property
    identifiers are claimed by their shape, `_kAB` at the front and `Property`
    somewhere after it, because there are twenty-four of them and they are all
    the same decision: the book itself is refused (see the _AB family in
    cg_bridge.mm) and a property number handed to a refused ABRecordCopyValue
    is a number nothing will read.

    So all twenty-four sat on the work queue with nobody able to see that they
    had been decided. Measured on 2026-08-28: `census.py apps/*.app` reported
    an AddressBook family of 24, of which 24 were bound -- two apps
    wanted twenty-two each and none of them would have trapped.

    Returned as (prefix, substring) pairs rather than as names, because the set
    of names is the guests' and not this side's: an app that imports a
    twenty-fifth property is answered by the same line.

    Only read out of bindDataSymbols, and only when the boolean the test is
    written into is the one that sets `size`. A test whose result goes nowhere
    is not an answer, and this is the same distinction
    prefixes_that_answer_everything draws for the call chains.
    """
    out: list[tuple[str, str]] = []
    for text in text_by_file.values():
        at = text.find("int ObjCBridge::bindDataSymbols()")
        if at < 0:
            continue
        body = _guarded_block(text, at)
        if body is None:
            continue
        for m in _DATA_BOOL.finditer(body):
            var = m.group(1)
            pattern = _DATA_PATTERN.search(m.group("rhs"))
            if not pattern:
                continue
            if not re.search(rf'if\s*\(\s*{re.escape(var)}\s*\)\s*size\s*=\s*\d+',
                             body):
                continue
            n, prefix, contains = (int(pattern.group(1)), pattern.group(2),
                                   pattern.group(3))
            # The same guard the prefix-strip reader uses: a compare whose
            # length is not the literal's length is comparing something else.
            if len(prefix) != n:
                continue
            out.append((prefix, contains))
    return sorted(set(out))


def answered_by_text(symbol: str, text: str) -> bool:
    """Whether some bridge compares a name against this one.

    Only inside a string literal. The bridges are written as chains of
    `sym == "_glClear"`, so a quoted name is what an answer looks like -- and a
    bare word is what ordinary English looks like. This function used to accept
    both, and the sources are full of prose: `select`, `send`, `connect`,
    `bind` and `accept` all read as answered out of comments that happened to
    use the word, which is how a census meant to find gaps reported six when
    there were eleven, and an app that imports `_select` had nothing
    answering it.

    The name is tried with and without the linker's leading underscore because
    the chains are written both ways, and with an `OES` suffix stripped because
    gles_bridge strips it before it looks. Families answered by a prefix rather
    than a name are not this function's business: see
    prefixes_that_answer_everything.
    """
    bare = symbol.lstrip("_")
    names = {symbol, bare}
    # gles_bridge strips an `OES` suffix before it looks, so the answer to
    # glBindFramebufferOES is written as `sym == "_glBindFramebuffer"`. The
    # stripped name has to be tried the way the bridges spell it -- with the
    # linker's underscore -- and not only bare: searching for `"glBind..."`
    # cannot match `"_glBind..."`, because the quote and the underscore are
    # both in the way. Thirteen framebuffer entry points read as unanswered
    # for that reason, and were then swallowed by the `_gl` prefix instead.
    if bare.endswith("OES"):
        names |= {bare[:-3], "_" + bare[:-3]}
    for candidate in names:
        if f'"{candidate}"' in text:
            return True
    return False


def probe(symbols: list[str], device: str = "booted",
          libraries: list[str] | tuple = ()) -> dict[str, str]:
    """Ask the frameworks themselves what each data symbol holds.

    `libraries` are the leaves of what the apps link, opened in the probe
    before it asks: the bridge opens the library a data symbol comes from when
    the symbol cannot be found without it (loadImportLibrary), so a framework
    the launcher does not link -- AssetsLibrary, CoreTelephony -- still answers
    its constants on a device, and the probe has to ask the same way or report
    every one of them as a gap.

    Built for the simulator and run there rather than on this Mac, because
    half the frameworks in question -- UIKit, OpenGLES, AddressBook -- do not
    exist on macOS at all. Compiled for the host it will run on, every symbol
    that is absent is absent for a reason worth reporting; compiled for macOS,
    every UIKit constant reads as missing and the answer is noise.
    """
    if not symbols or not shutil.which("xcrun"):
        return {}
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "probe.m"
        src.write_text(PROBE)
        exe = Path(tmp) / "probe"
        sdk = subprocess.run(["xcrun", "--sdk", "iphonesimulator",
                              "--show-sdk-path"],
                             capture_output=True, text=True).stdout.strip()
        cmd = ["xcrun", "--sdk", "iphonesimulator", "clang",
               "-target", "arm64-apple-ios16.0-simulator",
               "-isysroot", sdk, "-o", str(exe), str(src)]
        for f in FRAMEWORKS:
            cmd += ["-framework", f]
        built = subprocess.run(cmd, capture_output=True, text=True)
        if built.returncode != 0:
            print("the probe would not build, so no data symbol was checked:",
                  built.stderr.strip().splitlines()[0] if built.stderr else "?",
                  file=sys.stderr)
            return {}
        # dlsym wants the name without the linker's leading underscore.
        args = ["+" + lib for lib in sorted(set(libraries))] + [s.lstrip("_") for s in symbols]
        run = subprocess.run(["xcrun", "simctl", "spawn", device, str(exe)]
                             + args, capture_output=True, text=True)
        if run.returncode != 0:
            print("the probe would not run on the booted simulator, so no data "
                  "symbol was checked:", run.stderr.strip(), file=sys.stderr)
            return {}
        out = run.stdout
    verdicts = {}
    for line in out.splitlines():
        name, _, verdict = line.partition(" ")
        verdicts["_" + name] = verdict
    return verdicts


FAMILIES = [
    (re.compile(r"^__?Unwind_|^___cxa_|^___gxx_personality|^___objc_personality"
                r"|^__ZTVN10__cxxabiv"), "C++ exceptions"),
    (re.compile(r"^_(socket|connect|bind|listen|accept|send|sendto|recv|recvfrom"
                r"|setsockopt|getsockopt|getsockname|getpeername|shutdown|select"
                r"|poll|inet_|gethostby|getaddrinfo|freeaddrinfo)$"), "BSD sockets"),
    (re.compile(r"^_AB[A-Z]|^_kAB"), "AddressBook"),
    (re.compile(r"^___(stdinp|stdoutp|stderrp)$"), "stdio streams"),
    (re.compile(r"^__Z"), "C++ library"),
    (re.compile(r"^_gl"), "OpenGL ES"),
    (re.compile(r"^_(NS|UI|CF|CG|CA|CT|AV|AU|Audio|Sec|SC)[A-Z]"), "frameworks"),
]


def family(symbol: str) -> str:
    for pattern, name in FAMILIES:
        if pattern.search(symbol):
            return name
    return "libc and other"


def frameworks_report(apps: list[Path]) -> None:
    """Frameworks the guests link that nobody has an opinion about.

    tools/generate_bridges.py parses some frameworks and names the rest in
    WHOLESALE with a reason -- OpenGLES goes to Metal, AddressBook is refused
    on purpose, StoreKit declares no C to generate. Between those two lists is
    a third set nobody has written anything about, and that is the set worth
    seeing: a framework in it is not a decision, it is an oversight waiting to
    be found by an app.
    """
    linked: set[str] = set()
    for app in apps:
        info = app / "Info.plist"
        if not info.exists():
            continue
        exe = plistlib.loads(info.read_bytes()).get("CFBundleExecutable")
        binary = app / exe if exe else None
        if not binary or not binary.exists():
            continue
        out = subprocess.run(["otool", "-L", str(binary)],
                             capture_output=True, text=True).stdout
        linked |= set(re.findall(r"/System/Library/Frameworks/([A-Za-z]+)\.framework",
                                 out))
    sys.path.insert(0, str(ROOT / "tools"))
    argv, sys.argv = sys.argv, ["generate_bridges.py"]
    try:
        import generate_bridges as gb
    except Exception as e:                      # the generator needs a full SDK
        print(f"could not read the generator's framework lists: {e}\n",
              file=sys.stderr)
        return
    finally:
        sys.argv = argv
    parsed = {f.name for f in gb.FRAMEWORKS}
    named = set(gb.WHOLESALE)
    silent = sorted(linked - parsed - named)
    if silent:
        print("linked by a guest, and in neither the generator's parse nor its "
              "list of deliberate omissions:")
        print("    " + ", ".join(silent))
        print("(Objective-C frameworks belong in WHOLESALE with that as the "
              "reason; anything with a C surface belongs in FRAMEWORKS.)\n")


# Where the report is kept, one file per family plus the per-app counts. The
# files under it are this program's output and nothing else's. A report names
# the apps it was run over, which are a person's and not the tree's, so it is
# kept in the private overlay (tools/fixtures.py), as docs/gaps under it.
GAPS = fixtures.private_root() / "docs" / "gaps"

# The families this program produces, and the file each is written to. A name
# not here gets a slug of itself; the table exists so that the files already in
# the tree keep the names they have.
GAP_FILES = {
    "AddressBook": "addressbook.txt",
    "BSD sockets": "bsd-sockets.txt",
    "C++ exceptions": "cxx-exceptions.txt",
    "C++ library": "cxx-library.txt",
    "OpenGL ES": "opengl-es.txt",
    "frameworks": "frameworks.txt",
    "libc and other": "libc-and-other.txt",
    "stdio streams": "stdio-streams.txt",
}


def gap_file(family_name: str) -> Path:
    slug = GAP_FILES.get(family_name)
    if not slug:
        slug = re.sub(r"[^a-z0-9]+", "-", family_name.lower()).strip("-") + ".txt"
    return GAPS / slug


def write_report(apps: list[Path], summary: list[str],
                 by_family: dict[str, list[str]],
                 wanted_by: dict[str, set[str]]) -> None:
    """Put the report where the tree keeps it.

    These files are the work queue, and a work queue that is written by hand
    goes stale in the one direction that costs: it keeps naming work that is
    already done. The OpenGL ES family's file listed thirty-two OpenGL ES 3.0 entry
    points for two days after all thirty-two were implemented, because nothing
    rewrote it -- this program printed its answer to a terminal and somebody
    had pasted an earlier answer into the tree.

    Each file names the apps it was produced from, because that is the one
    thing a reader cannot recover and the one thing that silently truncates it:
    a run over the five apps staged in a simulator produces a real report about
    five apps and looks exactly like a shrunken report about twenty-seven.
    """
    GAPS.mkdir(parents=True, exist_ok=True)
    scanned = ", ".join(sorted(a.stem for a in apps))
    header = (f"Generated by tools/census.py from {len(apps)} apps. Do not edit.\n"
              f"    {scanned}\n\n")
    (GAPS / "summary.txt").write_text(header + "\n".join(summary) + "\n")
    written = {"summary.txt"}
    for name, symbols in sorted(by_family.items()):
        path = gap_file(name)
        written.add(path.name)
        lines = [f"--- {name} ({len(symbols)})"]
        for symbol in symbols:
            lines.append(f"    {symbol:<44} {', '.join(sorted(wanted_by[symbol]))}")
        path.write_text(header + "\n".join(lines) + "\n")
    # A family that has gone is a file that would otherwise keep its last
    # answer for ever, which is the failure this whole function is about. It is
    # emptied rather than deleted, so a reader who has the path bookmarked is
    # told the answer is zero instead of finding nothing at all.
    #
    # Only files this program wrote, and that is not a list of exceptions --
    # it is the header this program puts at the top of everything it writes.
    # The rule used to be a list, `gl-*` and simd-lowering.txt, and it was
    # already wrong: a file there was sixty-seven lines of
    # hand-written record about where an engine deadlocked, it matched
    # neither exception, and the next `--write` would have replaced all of it
    # with "--- unity-mono-deadlock (0)". A file with no generated header was
    # written by a person and is not this program's to empty.
    for path in sorted(GAPS.glob("*.txt")):
        if path.name in written:
            continue
        first = path.read_text(errors="replace").split("\n", 1)[0]
        if not first.startswith("Generated by tools/census.py"):
            continue
        name = next((k for k, v in GAP_FILES.items() if v == path.name), path.stem)
        path.write_text(header + f"--- {name} (0)\n")
    print(f"\nwrote {len(written)} files under {GAPS}")


class NotAnApp(Exception):
    """A bundle with nothing in it to take a census of."""


class Answers:
    """What the bridges answer, read once and then asked of one app at a time.

    The reading is the slow half -- every bridge source, the generator's claim
    tables, the prefix guards -- and it is the same for every app, so it is
    done here once. tools/compat/static_survey.py asks the same question of a
    few hundred apps and must get exactly the answer this file prints for one:
    two copies of this filter would disagree the first time one of them was
    fixed, which is how the census came to report seventy-five answered
    imports as gaps (see prefixes_that_answer_everything).
    """

    def __init__(self) -> None:
        self.sources = bridge_sources()
        self.text = bridge_text(self.sources)
        self.exact = claim_tables()
        self.prefixes = prefixes_that_answer_everything(self.sources)
        self.spelled = names_spelled_as_prefix_and_suffix(self.sources)
        self.shaped = data_symbols_claimed_by_pattern(self.sources)
        self.shaped_names: set[str] = set()

    def shaped_claim(self, s: str) -> bool:
        """Answered by bindDataSymbols on the shape of the name, not the name.

        Remembered as well as answered, because a family that leaves the report
        without a word is the same problem in the other direction: nobody can
        tell a decision from an oversight, and the AddressBook constants are a
        decision.
        """
        if any(s.startswith(p) and c in s[len(p):] for p, c in self.shaped):
            self.shaped_names.add(s)
            return True
        return False

    def missing(self, app: Path) -> list[str]:
        """The imports of `app` and of its own dylibs with no written answer."""
        info = app / "Info.plist"
        if not info.exists():
            raise NotAnApp("no Info.plist")
        exe = plistlib.loads(info.read_bytes()).get("CFBundleExecutable")
        binary = app / exe if exe else None
        if not binary or not binary.exists():
            raise NotAnApp("no executable")
        given, given_imports = shipped_for(binary, app)
        shipped = bundled_exports(app) | given
        wanted = set(undefined_symbols(binary)) | bundled_imports(app) | given_imports
        return [s for s in sorted(wanted)
                if not SKIP.match(s) and s not in shipped
                and not answered_by_text(s, self.text)
                and s not in self.exact
                and s not in self.spelled
                and not self.shaped_claim(s)
                and not any(s.startswith(p) for p in self.prefixes)]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("apps", nargs="*", type=Path)
    ap.add_argument("--simulator", action="store_true",
                    help="every app installed in the launcher on the booted simulator")
    ap.add_argument("--write", action="store_true",
                    help="rewrite docs/gaps/ in the private overlay from this run")
    args = ap.parse_args()

    apps = list(args.apps)
    if args.simulator:
        container = subprocess.run(
            ["xcrun", "simctl", "get_app_container", "booted",
             "jp.i4m1k0su.ios32", "data"],
            capture_output=True, text=True).stdout.strip()
        if container:
            apps += sorted(Path(container, "Documents", "apps").glob("*.app"))
    if not apps:
        ap.error("no apps given")

    answers = Answers()
    shaped = answers.shaped
    shaped_names = answers.shaped_names

    wanted_by: dict[str, set[str]] = defaultdict(set)
    summary: list[str] = []
    linked: set[str] = set()
    for app in apps:
        try:
            missing = answers.missing(app)
        except NotAnApp as why:
            print(f"{app}: {why}", file=sys.stderr)
            continue
        exe = plistlib.loads((app / "Info.plist").read_bytes()).get("CFBundleExecutable")
        if exe and (app / exe).exists():
            linked |= linked_libraries(app / exe)
        for s in missing:
            wanted_by[s].add(app.stem)
        line = f"{app.stem:<26} {len(missing):3d} imports with no written answer"
        summary.append(line)
        print(line)

    if shaped_names:
        print()
        for prefix, contains in shaped:
            named = sorted(s for s in shaped_names
                           if s.startswith(prefix) and contains in s[len(prefix):])
            if not named:
                continue
            print(f"{len(named)} imports matching {prefix}...{contains} are "
                  f"answered by their shape in bindDataSymbols, not by name, "
                  f"and so are not listed below:")
            print("    " + ", ".join(named))
        print()

    frameworks_report(apps)

    verdicts = probe(sorted(wanted_by), libraries=sorted(linked))
    print()
    by_family: dict[str, list[str]] = defaultdict(list)
    resolved = 0
    for symbol in sorted(wanted_by):
        if verdicts.get(symbol) == "object":
            resolved += 1
            continue
        by_family[family(symbol)].append(symbol)

    if verdicts:
        note = (f"{resolved} of them are data symbols the generic path already "
                f"resolves, and are not gaps.")
        summary.append("")
        summary.append(note)
        print(note + "\n")
    else:
        print("no data symbol could be checked -- everything below is listed "
              "on the text search alone, which over-reports.\n")
    for name in sorted(by_family, key=lambda n: -len(by_family[n])):
        print(f"--- {name} ({len(by_family[name])})")
        for symbol in by_family[name]:
            print(f"    {symbol:<44} {', '.join(sorted(wanted_by[symbol]))}")
    if args.write:
        write_report(apps, summary, by_family, wanted_by)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
