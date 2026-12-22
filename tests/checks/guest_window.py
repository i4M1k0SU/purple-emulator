"""The guest's window: what is mapped in it, what it answers, and the record of both."""

from __future__ import annotations

from pathlib import Path
import os
import re
import subprocess
import tempfile

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, field, frozen_record_holds, read_source
from tests.harness import mix_args, tier  # noqa: E402


class WindowModel:
    """A window as the definitions read: every answer by a walk of every region.

    Written from what GuestMemory's header says each question means and from
    nothing else, so that a trace can be held to something that is neither of
    the two implementations.
    """

    def __init__(self, page: int) -> None:
        self.page = page
        self.reserved = False
        self.regions: list[tuple[int, int, int]] = []
        self.closed: set[int] = set()

    def copy(self) -> "WindowModel":
        other = WindowModel(self.page)
        other.reserved = self.reserved
        other.regions = list(self.regions)
        other.closed = set(self.closed)
        return other

    def change(self, what: str, args: list[int], ok: bool) -> None:
        if not ok:
            return
        if what == "reserve":
            self.reserved = True
        elif what == "map":
            if args[1]:
                self.regions.append((args[0], args[1], args[2]))
        elif what == "close":
            self.closed.update(range(args[0] // self.page, (args[0] + args[1]) // self.page))
        elif what == "open":
            self.closed.difference_update(range(args[0] // self.page, (args[0] + args[1]) // self.page))
        elif what == "reset":
            self.regions = [(args[0], args[1], 3)] if args[1] else []
            self.closed = set()
        elif what == "release":
            self.reserved = False
            self.regions = []
            self.closed = set()

    def _run(self, a: int, bit: int) -> tuple[int, int] | None:
        """The run of regions asking for `bit` (or any, for 0) that starts last at or before a."""
        kept = sorted((lo, lo + size) for lo, size, prot in self.regions if not bit or prot & bit)
        runs: list[list[int]] = []
        for lo, hi in kept:
            if runs and lo <= runs[-1][1]:
                runs[-1][1] = max(runs[-1][1], hi)
            else:
                runs.append([lo, hi])
        before = [r for r in runs if r[0] <= a]
        return (before[-1][0], before[-1][1]) if before else None

    def _first_closed(self, lo: int, hi: int) -> int:
        pages = [p for p in self.closed if p * self.page < hi and (p + 1) * self.page > lo]
        return max(lo, min(pages) * self.page) if pages and lo < hi else hi

    def answer(self, what: str, a: int, n: int = 0) -> int:
        closed = a // self.page in self.closed
        if what == "m":
            return int(any(lo <= a < lo + size for lo, size, _ in self.regions) and not closed)
        if what == "w":
            return int(any(lo <= a < lo + size and prot & 2 for lo, size, prot in self.regions)
                       and not closed)
        if what == "e":
            run = self._run(a, 0)
            if not run or a >= run[1]:
                return a
            stop = self._first_closed(a, run[1])
            return stop if stop < run[1] else min(run[1], 0xFFFFFFFF)
        run = self._run(a, 1)
        if not run or a >= 1 << 32 or a + n > run[1]:
            return 0
        return int(self._first_closed(a, a + n) >= a + n)


def read_guest_memory_trace(text: str) -> tuple[int, dict[str, list[tuple[str, list[int], bool]]],
                                      list[tuple[str, int, str, list[int], int]]]:
    """An IOS32_GUEST_MEMORY_TRACE file: the page, each window's changes, and the answers."""
    lines = text.splitlines()
    head = re.fullmatch(r"ios32-guest-memory-trace 1 page ([0-9a-f]+)", lines[0] if lines else "")
    if not head:
        raise SystemExit(f"not a memory trace: {lines[:1]}")
    changes: dict[str, list[tuple[str, list[int], bool]]] = {}
    answers = []
    for line in lines[1:]:
        f = line.split()
        if f[1] == "?":
            answers.append((f[0], int(f[2]), f[3], [int(x, 16) for x in f[4:-1]], int(f[-1], 16)))
        else:
            changes.setdefault(f[0], []).append((f[1], [int(x, 16) for x in f[2:-1]], f[-1] == "1"))
    return int(head[1], 16), changes, answers


def guest_memory_trace_against_the_model(text: str) -> tuple[int, list[str]]:
    """How many answers a trace holds, and those a model of the window does not give."""
    page, changes, answers = read_guest_memory_trace(text)
    states: dict[str, list[WindowModel]] = {}
    for window, done in changes.items():
        model = WindowModel(page)
        states[window] = [model.copy()]
        for what, args, ok in done:
            model.change(what, args, ok)
            states[window].append(model.copy())
    wrong = []
    for window, count, what, args, said in answers:
        want = states[window][count].answer(what, *args)
        if want != said:
            wrong.append(f"{window} after {count}: {what} {[hex(a) for a in args]} said {said:#x}, "
                         f"the model {want:#x}")
    return len(answers), wrong


def _traced(args: list[str], **env: str) -> tuple[subprocess.CompletedProcess, str]:
    """A run of m32run with IOS32_GUEST_MEMORY_TRACE naming a file, and what the file held."""
    base = {k: v for k, v in os.environ.items() if not k.startswith("IOS32_GUEST_MEMORY_TRACE")}
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "window.trace"
        r = subprocess.run([str(M32RUN), *args], capture_output=True, text=True, timeout=600,
                           env={**base, "IOS32_GUEST_MEMORY_TRACE": str(path), **env})
        return r, path.read_text() if path.exists() else ""


@tier("mac")
def check_the_window_says_what_was_done_to_it() -> None:
    """IOS32_GUEST_MEMORY_TRACE records every change of the guest's window and a sample of its answers.

    The window's bookkeeping moved to Rust, and what said the move changed
    nothing was the two ledgers doing the same things and answering the
    same. For that the things done have to be on record, and still are:
    every reserve, mapRange, commit, openUnlisted, closePages, openPages,
    sharePages, freshPages, reset and release, with its arguments and whether
    it succeeded, in the order it happened; and a sample of what was asked
    with what was answered, each placed by the number of changes before it.
    `m32run --guest-memory-bench` is a window laid out as a session lays one out and
    asked sixteen thousand questions, which is the trace read here -- against
    a model of the window that walks every region for every answer. It made
    its windows twice while there were two ledgers, and the record of the
    second had to be the record of the first; there is one now, the model is
    what its record is held to, and the sum of its answers is the number
    both ledgers gave.
    """
    print("\nthe window says what was done to it")
    r, text = _traced(["--guest-memory-bench", "1", "1"], IOS32_GUEST_MEMORY_TRACE_SAMPLE="1")
    said = [l.split() for l in r.stdout.splitlines()]
    check("the bench times four questions twice over, and the two changes",
          (r.returncode, [" ".join(l[:-6]) for l in said if "best" in l]),
          (0, ["isMapped open", "regionEnd open", "readable(a,4) open", "isWritable open",
               "isMapped closed", "regionEnd closed", "readable(a,4) closed", "isWritable closed",
               "mapRange x 20", "commit"]))
    check("...of one ledger, whose answers come to the sum the two ledgers both gave",
          ([l[0] for l in said if l and l[-1] == "runs"],
           re.findall(r"^answers summed: (\d+)$", r.stdout, re.M), "c++" in r.stdout, "rust" in r.stdout),
          (["window:"], ["11656786257182"], False, False))
    page, changes, answers = read_guest_memory_trace(text)
    regions = [(what, args) for what, args, ok in changes.get("w1", []) if ok]
    check("a window's changes are written in the order they were made",
          ([w for w, _ in regions[:2]] + [w for w, _ in regions[-3:]], len(regions),
           regions[1][1], regions[2][1]),
          (["reserve", "map", "map", "commit", "release"], 23, [0, 0x1000, 0], [0x1000, 0xA3C000, 5]))
    closes = [(what, args) for what, args, ok in changes.get("w2", []) if what == "close"]
    check("...and a second window's under its own number, with what it closed",
          closes, [("close", [0x90000000 + at, page]) for at in (0x100000, 0x180000, 0x4000000)])
    asked = [(w, what) for w, _, what, _, _ in answers]
    check("with IOS32_GUEST_MEMORY_TRACE_SAMPLE=1 every question is there, placed after the last change",
          ([asked.count(("w1", q)) for q in "mwer"], [asked.count(("w2", q)) for q in "mwer"],
           {count for w, count, *_ in answers if w == "w1"},
           {count for w, count, *_ in answers if w == "w2"}),
          ([4096] * 4, [4096] * 4, {22}, {25}))
    count, wrong = guest_memory_trace_against_the_model(text)
    check("every answer is the one a walk of the regions gives", (count, wrong[:3]), (32768, []))

    # Two windows are asked, and a third is mapped and committed for the time
    # that takes: a window to each, and no second set for a second ledger.
    def record(window: str) -> list[str]:
        return [l.split(" ", 1)[1] for l in text.splitlines() if l.startswith(window + " ")]
    check("the windows are the bench's three, each with its own lines and no more",
          (sorted({l.split(" ", 1)[0] for l in text.splitlines()[1:]}), len(record("w1")), len(record("w2")),
           len(record("w3"))),
          (["w1", "w2", "w3"], 22 + 4 * 4096 + 1, 25 + 4 * 4096 + 1, 23))
    check("...and some of each kind are yes and some no, closed pages among them",
          [sorted({said for w, _, what, _, said in answers if what == q and w == "w2"} & {0, 1})
           for q in "mwr"], [[0, 1]] * 3)
    r, text = _traced(["--guest-memory-bench", "1", "1"])
    _, _, sampled = read_guest_memory_trace(text)
    check("by default the first 256 questions after a change are written and one in 1024 after",
          (r.returncode, len([1 for w, *_ in sampled if w == "w1"])), (0, 256 + 15))
    r, text = _traced(["--guest-memory-bench", "1", "1"], IOS32_GUEST_MEMORY_TRACE_SAMPLE="0")
    _, quiet, none = read_guest_memory_trace(text)
    check("IOS32_GUEST_MEMORY_TRACE_SAMPLE=0 writes the changes alone",
          (len(none), sorted(quiet), len(quiet.get("w3", []))),
          (0, ["w1", "w2", "w3"], 23))
    r = subprocess.run([str(M32RUN), "--guest-memory-bench", "1", "1"], capture_output=True, text=True,
                       timeout=600, env={k: v for k, v in os.environ.items()
                                         if not k.startswith("IOS32_GUEST_MEMORY_TRACE")}
                       | {"IOS32_GUEST_MEMORY_TRACE": "/nonexistent-directory/window.trace"})
    check("a file that cannot be opened is said and the run goes on untraced",
          (r.returncode, "IOS32_GUEST_MEMORY_TRACE: /nonexistent-directory/window.trace: " in r.stderr),
          (0, True))

    memory = read_source("core/src/guest_memory.cpp")
    header = read_source("core/include/ios32/guest_memory.h")
    check("the variable is read once, by the first window reserved",
          (memory.count('getenv("IOS32_GUEST_MEMORY_TRACE")'), memory.count("openGuestMemoryTrace();"),
           "bool GuestMemory::reserve(std::string* err) {\n    openGuestMemoryTrace();" in memory),
          (1, 1, True))
    check("off, a question pays one load on a branch it is told not to expect",
          ("inline bool tracing() { return __builtin_expect(detail::g_guest_memory_trace, 0) && !t_tracing; }"
           in memory, memory.count("if (tracing()) return traceAsked(") + memory.count(
               "if (tracing()) return static_cast<uint32_t>(traceAsked(")),
          (True, 4))
    check("an answer given across a change is left out",
          "if (before != after || (before & 1) || !trace.every) return answer;" in memory, True)
    check("the base stays the first word of the object",
          (header.index("private:\n    // The window:") < header.index("    Ios32GuestWindow win_{};")
           < header.index("    Ios32GuestMemoryBook* book_ = nullptr;") < header.index("    uint32_t trace_id_ = 0;"),
           "    uint8_t* base;\n    uint64_t page_size;\n" in
           read_source("core/include/ios32/rust/guest_memory.h").split("typedef struct Ios32GuestWindow {\n")[1][:60]),
          (True, True))
    check("the notes say how to ask for it",
          "`IOS32_GUEST_MEMORY_TRACE=<file>`" in (ROOT / "docs/debugging.md").read_text(), True)


@tier("anywhere")
def check_the_window_ledger_in_rust_keeps_addresses_and_pointers_apart() -> None:
    """rust/crates/ios32-guest-memory: the window's ledger, with nothing that could take the process down.

    The crate answers for memory a guest names by number, from code that runs
    with the guest's fault handler disarmed, so what it may not do is said by
    the compiler and not by care: outside its tests nothing indexes, unwraps
    or panics; it depends on nothing; a guest address is a type of its own
    with no way to a pointer but the window's `host`, which moves the
    reservation's base and turns no integer into a pointer; and the unsafe
    blocks are the seven that read a published table or free one. Its tests
    hold it to a model that walks every region, which `make rust-check` runs.
    """
    print("\nthe window's ledger in Rust keeps addresses and pointers apart")
    crate = ROOT / "rust/crates/ios32-guest-memory"
    manifest = (crate / "Cargo.toml").read_text()
    check("the crate depends on nothing and is no library of its own to link",
          (manifest.rstrip().endswith("[dependencies]"), "crate-type" in manifest), (True, False))
    lib = (crate / "src/lib.rs").read_text()
    check("outside its tests nothing indexes, unwraps or panics",
          "#![cfg_attr(\n    not(test),\n    deny(clippy::indexing_slicing, clippy::unwrap_used, "
          "clippy::expect_used, clippy::panic, clippy::unreachable)\n)]" in lib, True)
    code = {f.name: re.sub(r"//[^\n]*", "", f.read_text())
            for f in sorted((crate / "src").glob("*.rs")) if f.name != "tests.rs"}
    check("a guest address is a number with no pointer in it",
          ("#[repr(transparent)]\n#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug, "
           "Default)]\npub struct GuestAddr(u32);" in lib), True)
    window = (crate / "src/window.rs").read_text()
    check("...and the one way to a host pointer is the base moved, with the base's provenance",
          ("self.base.with_addr(self.base.addr().wrapping_add(addr.get() as usize))" in window,
           sum(c.count("with_addr") for c in code.values())), (True, 1))
    check("no integer becomes a pointer and no pointer's provenance is exposed",
          [name for name, c in code.items()
           if re.search(r"expose_provenance|with_exposed_provenance|from_exposed|transmute|"
                        r"\bas \*(const|mut)\b|without_provenance|dangling", c)], [])
    check("the unsafe blocks are the two that read a published table or bitmap, the three that "
          "use the book's own bitmap, and the two that free",
          {name: len(re.findall(r"\bunsafe\b", c)) for name, c in code.items()},
          {"book.rs": 5, "lib.rs": 0, "window.rs": 2})
    check("the window is laid out for the C++ to embed, base first",
          "#[repr(C)]\npub struct GuestWindow {\n    pub(crate) base: *mut u8,\n"
          "    pub(crate) page_size: u64,\n" in window, True)
    tests = (crate / "src/tests.rs").read_text()
    check("its tests hold it to a model, at random and at every edge that was listed",
          sorted(re.findall(r"#\[test\]\nfn (\w+)\(", tests)),
          sorted(["a_window_nothing_was_mapped_in_answers_no",
                  "a_ledger_is_refused_for_a_page_no_host_has",
                  "a_range_of_no_size_or_past_the_top_is_not_listed",
                  "a_run_to_the_top_of_the_space_ends_at_the_last_address",
                  "regions_that_overlap_touch_or_nest_are_one_run",
                  "a_page_two_regions_share_is_committed_with_what_either_asked_for",
                  "a_closed_page_is_not_there_and_ends_the_run_before_it",
                  "a_page_is_closed_at_the_edges_of_the_space_and_outside_every_region",
                  "a_bitmap_that_was_never_made_closes_nothing",
                  "a_reset_leaves_the_kept_range_and_nothing_else",
                  "a_kept_range_that_runs_past_the_top_is_kept_as_asked",
                  "a_length_that_wraps_the_sum_is_answered_as_the_cxx_answers_it",
                  "a_released_window_answers_no_and_is_opened_again",
                  "a_long_table_is_searched_as_a_short_one_is_counted",
                  "layouts_made_at_random_agree_with_the_model",
                  "a_reader_beside_a_writer_sees_one_table_or_the_next",
                  "a_host_pointer_is_the_base_moved_and_keeps_its_provenance",
                  "the_window_is_laid_out_as_the_header_says",
                  "a_protection_keeps_every_bit_it_was_asked_for"]))
    core = (ROOT / "rust/crates/ios32-core/Cargo.toml").read_text()
    check("the one static library pulls it in", "ios32-guest-memory.workspace = true\n" in core, True)


def _window_functions(src: str) -> dict[str, str]:
    """GuestMemory's member functions in guest_memory.cpp, by name, each with its body."""
    return {m[1]: m[0] for m in re.finditer(
        r"^[^\n ][^\n]*\bGuestMemory::(~?\w+)\([^{;]*\{\n.*?^\}\n", src, re.M | re.S)}


@tier("local")
def check_a_window_keeps_its_ledger_in_rust_behind_the_same_calls() -> None:
    """GuestMemory asks a ledger in Rust what is mapped, and goes on calling the system itself.

    The window's bookkeeping is rust/crates/ios32-guest-memory, reached through
    core/include/ios32/rust/guest_memory.h. GuestMemory is what it was to every caller:
    it reserves the 4 GiB, protects pages, blanks and remaps, and each of
    those calls is written once. The C++ ledger the Rust one was written from
    stood beside it as mem_cxx::Ledger while the part moved and is deleted:
    there is one ledger, made when a window reserves its space, and nothing
    chooses. The window the two languages share is the object's first member
    with the base first in it, so a guest load is the add it was. Every call
    that takes the ledger is made with the object's lock held; the questions
    take no lock, and GuestMemory's own leave by the Rust function's answer
    with nothing done after it.
    """
    print("\na window keeps its ledger in Rust behind the same calls")
    src = read_source("core/src/guest_memory.cpp")
    header = read_source("core/include/ios32/guest_memory.h")
    abi = read_source("core/include/ios32/rust/guest_memory.h")
    fns = _window_functions(src)
    check("the ledger is made once, where a window reserves its space",
          ("    if (!book_) {\n"
           "        std::lock_guard<std::mutex> lk(book_mu_);\n"
           "        book_ = ios32_guest_memory_book_new(&win_);\n" in fns["reserve"],
           src.count("ios32_guest_memory_book_new("),
           "    ios32_guest_memory_book_free(book_, &win_);\n    book_ = nullptr;\n" in fns["release"]),
          (True, 1, True))
    check("...and a window the library makes no book for is not reserved: there is no other ledger",
          "        if (!book_) {\n            munmap(p, kAddressSpace + skew);\n"
          "            win_.base = nullptr;\n            skew_ = 0;\n"
          "            if (err) *err = \"the guest window's ledger could not be made\";\n"
          "            return false;\n" in fns["reserve"], True)
    # Without the comments and the sentences an error is reported with.
    code = re.sub(r'"(?:[^"\\\n]|\\.)*"', '""', re.sub(r"//[^\n]*", "", src))
    system = r"\b(mmap|munmap|mprotect|vm_remap|mach_vm_\w+|madvise)\("
    members = "".join(fns.values())
    bare = re.sub(r'"(?:[^"\\\n]|\\.)*"', '""', re.sub(r"//[^\n]*", "", members))
    check("every call of the system is in a member of GuestMemory",
          (collections_count(re.findall(system, code)), collections_count(re.findall(system, bare))),
          ({"mmap": 3, "munmap": 2, "mprotect": 6, "vm_remap": 1},
           {"mmap": 3, "munmap": 2, "mprotect": 6, "vm_remap": 1}))
    crate = "".join(re.sub(r"//[^\n]*", "", f.read_text())
                    for f in sorted((ROOT / "rust/crates/ios32-guest-memory/src").glob("*.rs"))
                    if f.name != "tests.rs")
    crate += re.sub(r"//[^\n]*", "", (ROOT / "rust/crates/ios32-core/src/guest_memory.rs").read_text())
    check("...nor the Rust one's, which declares no function of anyone else's",
          re.findall(r'extern "C" \{|\blibc\b|\bstd::(?:fs|env|process|io|os)\b|' + system, crate), [])
    taking = sorted(name for name, body in fns.items() if re.search(r"ios32_guest_memory_\w+\(book_", body))
    check("each function that hands the Rust ledger on holds the lock that is for it",
          (taking, [name for name in taking if "book_mu_" not in fns[name]]),
          (["closePages", "commit", "committedBytes", "mapRange", "openPages", "regions", "release",
            "reset"], []))
    doors = {"isMapped": ("'m', addr, 0) != 0", "ios32_guest_memory_is_mapped(&win_, addr)"),
             "isWritable": ("'w', addr, 0) != 0", "ios32_guest_memory_is_writable(&win_, addr)"),
             "regionEnd": ("'e', addr, 0))", "ios32_guest_memory_region_end(&win_, addr)"),
             "readable": ("'r', offset, n) != 0", "ios32_guest_memory_readable(&win_, offset, n)")}
    check("a question is the ledger's answer, of the window alone, and nothing after it",
          [name for name, (traced, rust) in doors.items()
           if not re.fullmatch(r"[^\n]*\{\n    if \(tracing\(\)\) return [^\n]*" + re.escape(traced) + r";\n"
                               r"    return " + re.escape(rust) + r";\n\}\n", fns[name])], [])
    check("the window is the object's first member, and the accessors add to its base",
          ("    static_assert(__builtin_offsetof(GuestMemory, win_) == 0 &&\n"
           "                      __builtin_offsetof(Ios32GuestWindow, base) == 0," in fns["reserve"],
           header.count("win_.base + addr"), "base_" in header.replace("win_.base", ""),
           "    uint8_t* base() const { return win_.base; }" in header),
          (True, 6, False, True))
    window = (ROOT / "rust/crates/ios32-guest-memory/src/window.rs").read_text()
    fields = re.findall(r"^    (?:uint8_t\*|uint64_t|uint32_t|void\*) (\w+);$",
                        abi[abi.index("typedef struct Ios32GuestWindow {"):abi.index("} Ios32GuestWindow;")], re.M)
    check("the header's window is the crate's, field for field",
          (fields, re.findall(r"^    pub\(crate\) (\w+): ",
                              window[window.index("pub struct GuestWindow {"):window.index("\n}\n", window.index("pub struct GuestWindow {"))], re.M)),
          (["base", "page_size", "page_shift", "closed_count", "closed_lo", "closed_hi", "spans",
            "readable", "writable", "closed"],) * 2)
    core = read_source("core/include/ios32/rust/core.h")
    # The ledger added functions and changed none, and the version stood at 1. What has moved it
    # since is the interpreter's -- what a step answers, a field of its state, a run's flags -- and
    # the lowering's, when the functions nothing called went and a build's view lost the field
    # nothing read: the header and the library say one number, whatever it is.
    lib = read_source("rust/crates/ios32-core/src/lib.rs")
    check("the ABI's version is not the ledger's to move: functions were added and none changed",
          (re.findall(r"#define IOS32_RUST_ABI_VERSION (\d+)u\n", core),
           "ABI_VERSION" in (ROOT / "rust/crates/ios32-core/src/guest_memory.rs").read_text()),
          (re.findall(r"pub const ABI_VERSION: u32 = (\d+);\n", lib), False))

    # And what a caller sees is what it saw.
    def regions() -> tuple[int, str]:
        env = {k: v for k, v in os.environ.items()
               if not k.startswith("IOS32_GUEST_MEMORY_TRACE")}
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--regions", "--classes", "0"],
                           capture_output=True, text=True, timeout=300, env=env)
        out = r.stdout
        return r.returncode, out[out.index("guest address space"):out.index("entry point")]
    once, again = regions(), regions()
    check("an image's regions, spans and committed bytes are read from the one ledger, the same every time",
          (once[0], again[0], once[1] == again[1], "span 0x" in once[1], "committed : " in once[1]),
          (0, 0, True, True, True))
    check("the notes name the ledger",
          "**The guest window's ledger.**" in (ROOT / "docs/architecture.md").read_text(), True)


@tier("mac")
def check_the_window_answers_as_on_record() -> None:
    """tests/frozen/guest_memory.txt: --guest-memory-fuzz's sequences made to one window, and its answers held to a record.

    Two windows changed alike and compared after every change was a
    comparison that needed both ledgers. `m32run --guest-memory-fuzz N SEED record`
    makes the same kinds of sequence to one window and writes a line a
    sequence: how many changes, a digest of the changes and a digest of every
    answer the pair was compared by, the kernel's account of the pages after
    each commit among them. A path in place of `record` holds a run to it.
    The record was made while the C++ ledger and the Rust one both answered
    it; the Rust one, which is the only one now, is held to it. The addresses
    asked at are drawn from a stream of their own, so the changes are the
    seed's whatever a ledger answers and the first digest says only whether
    the generator is what it was.

    A window is spoiled three ways after the first commit of each sequence,
    and each fails the hold on the answers and never on the changes: a
    region nobody mapped, a page nobody closed, and a page closed to the
    host behind the ledger's back. The run says which kind of answer moved
    when the window was spoiled -- the lists, the questions' answers, the
    kernel's account -- by asking the same addresses a moment before: a
    region and a closed page move all three, and a page protected behind
    the ledger's back moves the kernel's account and nothing else, which is
    why that account is in the digest. A recorded answer changed is what a
    record with a digit changed is.
    """
    print("\nthe window against its record")
    from tools import frozen
    base = {k: v for k, v in os.environ.items()
            if not k.startswith("IOS32_GUEST_MEMORY_TRACE")}
    record = frozen.PARTS["guest_memory"].path
    run = frozen.PARTS["guest_memory"].runs[0]
    frozen_record_holds("guest_memory", "the window's ledger")
    lines = frozen.body(record.read_text())
    check("a line a sequence, each with changes in it",
          (len(lines), all(l.startswith("guest-memory/fuzz/") and int(l.split()[1]) >= 24 for l in lines),
           sum(int(l.split()[1]) for l in lines) > 20000), (400, True, True))
    r = subprocess.run(run.argv(str(record)), capture_output=True, text=True, timeout=900, env=base)
    m = re.search(r"in one window, (\d+) changes of which (\d+) refused, (\d+) questions, "
                  r"(\d+) sets of host protections", r.stdout)
    asked = m and tuple(int(g) for g in m.groups())
    check("the one window is asked every change the record's lines count, ten million questions and a thousand "
          "sets of host protections, and the record holds",
          (r.returncode, asked and (asked[0] == sum(int(l.split()[1]) for l in lines), asked[2] > 10**7,
                                    asked[3] > 1000)), (0, (True, True, True)))
    moved = {}
    for what in ("map", "close", "prot"):
        argv = run.argv(str(record))
        argv[2:2] = ["--tamper", what]
        r = subprocess.run(argv, capture_output=True, text=True, timeout=900, env=base)
        wrong = re.findall(r"^frozen (\S+): ([A-Z' ]+)", r.stdout, re.M)
        m = re.search(r"tampered: (\d+) sequences, and in (\d+) of them the lists moved, in (\d+) the "
                      r"questions' answers, in (\d+) the kernel's account", r.stdout)
        moved[what] = m and tuple(int(g) for g in m.groups())
        check(f"--tamper {what}: the hold fails on the answers of every sequence spoiled, and on no changes",
              (r.returncode, {w[1] for w in wrong}, len(wrong) > 300,
               len(wrong) <= field(r.stdout, r"tampered: (\d+) sequences")),
              (1, {"NOT THE RECORD'S ANSWER"}, True, True))
    check("a region nobody mapped is seen in the lists, by the questions and by the kernel",
          moved["map"] and (moved["map"][0] > 300, len(set(moved["map"]))), (True, 1))
    check("a page nobody closed is seen in the count, by the questions and by the kernel",
          moved["close"] and (moved["close"][0] > 300, len(set(moved["close"]))), (True, 1))
    check("a page protected behind the ledger's back is seen in the kernel's account alone",
          moved["prot"] and (moved["prot"][0] > 300, moved["prot"][1:3], moved["prot"][3] == moved["prot"][0]),
          (True, (0, 0), True))
    name = lines[3].split()[0]
    r = subprocess.run(run.argv("list")[:-1] + ["list", name], capture_output=True, text=True, timeout=900, env=base)
    check("`list` prints a sequence's changes with the answers' digest after each",
          (r.returncode, len(r.stdout.splitlines()) == int(lines[3].split()[1]),
           re.fullmatch(name + r" change 1 \(\w+[ 0-9a-f]*\): (made|refused), answers so far [0-9a-f]{16}",
                        r.stdout.splitlines()[0]) is not None),
          (0, True, True))
    src = read_source("core/host/m32run.cpp")
    check("the kernel's account is asked of the kernel",
          "mach_vm_region(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64," in src, True)
    notes = " ".join((ROOT / "docs/architecture.md").read_text().split())
    check("the notes say where the record is and what makes it",
          ("`tests/frozen/guest_memory.txt`" in notes, "`m32run --guest-memory-fuzz 400 0x6D656D2D66757A7A record" in notes),
          (True, True))


def collections_count(names: list[str]) -> dict[str, int]:
    """How many times each name is there."""
    return {n: names.count(n) for n in sorted(set(names), key=names.index)}


def _guest_memory_diff(*args: str) -> tuple[int, list[str]]:
    """`m32run --guest-memory-diff ARGS`: its status and what it said, a line an item."""
    env = {k: v for k, v in os.environ.items() if not k.startswith("IOS32_GUEST_MEMORY_TRACE")}
    r = subprocess.run([str(M32RUN), "--guest-memory-diff", *args], capture_output=True, text=True,
                       timeout=900, env=env)
    return r.returncode, r.stdout.splitlines()


def _a_session_with_resets(page: int) -> str:
    """A trace written by hand: what a launcher does to its window over two sessions.

    Only the app resets a window, keeping the range the last session's objects
    live in, so no arm of m32run leaves a reset in a trace of its own. The
    answers are the model's, at every edge of everything named.
    """
    changes = [("reserve", []), ("map", [0, 0x1000, 0]), ("map", [0x1000, 0x7000, 5]),
               ("map", [0x8000, 0x8000, 3]), ("map", [0x40000000, 0x100000, 3]),
               ("map", [0x90000000, 0x200000, 3]), ("commit", []),
               ("unlisted", [0x4C000000, 0x10000]), ("close", [0x90004000, page]),
               ("close", [0x90100000, 2 * page]), ("open", [0x90100000, page]), ("commit", []),
               ("reset", [0x40000000 + page, 2 * page]), ("map", [0x1000, 0x3000, 1]),
               ("close", [0x40000000 + 2 * page, page]), ("commit", []), ("reset", [0, 0]),
               ("map", [0x2000, 0x2000, 3]), ("commit", []), ("release", [])]
    edges = sorted({e + d for what, args in changes if len(args) >= 2
                    for e in (args[0], args[0] + args[1]) for d in (-1, 0, 1, page) if e + d >= 0})
    model = WindowModel(page)
    lines = [f"ios32-guest-memory-trace 1 page {page:x}"]
    for count, (what, args) in enumerate(changes, 1):
        model.change(what, args, True)
        lines.append(" ".join(["w1", what, *(f"{a:x}" for a in args), "1"]))
        for a in edges:
            for q in "mwe":
                lines.append(f"w1 ? {count} {q} {a:x} {model.answer(q, a):x}")
            for n in (0, 4, page):
                lines.append(f"w1 ? {count} r {a:x} {n:x} {model.answer('r', a, n):x}")
    return "\n".join(lines) + "\n"


@tier("local")
def check_the_window_answers_as_its_traces_say() -> None:
    """m32run --guest-memory-diff: what a trace says was done to a window, done to one, and its answers held to the trace's.

    While there were two ledgers this did to a window of each what was done
    to a real one and compared the two after every change. What was done is
    an IOS32_GUEST_MEMORY_TRACE file, which says besides whether each change was made
    and what was answered to a sample of the questions: those are a record,
    and the window -- whose ledger is the Rust one and no other -- is held
    to them by doing the changes again and asking again. Here the files are
    the traces of the arms the suite already runs for what they do to guest
    memory, and a session with resets written by hand with a model's
    answers. A recorded answer changed is caught; a region, a closed page or
    a protection that should not be there is caught where the kernel is
    asked, by the record of the fuzzer's sequences
    (check_the_window_answers_as_on_record).
    """
    print("\nthe window answers as its traces say")
    from tests.harness import CATEGORIES_IMAGE, DISPATCH_IMAGE  # noqa: PLC0415
    base = {k: v for k, v in os.environ.items()
            if not k.startswith("IOS32_GUEST_MEMORY_TRACE")}
    arms = [(PRIMARY_IMAGE, arm, {}) for arm in ("--regions", "--imageslack", "--isawrite", "--tstacks",
                                                 "--faultstacks", "--isawords", "--survey", "--guardfault",
                                                 "--heapbits", "--heap-holes")]
    # And the benchmark mix with its instructions unfused, the image's own functions the overlay knows.
    mix = mix_args()
    if mix is not None:
        arms += [(PRIMARY_IMAGE, "--bench-mix", {"IOS32_NOFUSE": "1"})]
    for image, arm in ((DISPATCH_IMAGE, "--excl"), (CATEGORIES_IMAGE, "--nullfield")):
        if image.exists():
            arms.append((image, arm, {}))
        else:
            print(f"  (skipped: no staged image to trace {arm} with)")
    with tempfile.TemporaryDirectory() as d:
        traces = []
        ran = []
        for i, (image, arm, env) in enumerate(arms):
            path = Path(d) / f"{i:02d}{arm}.trace"
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0",
                                *(mix if arm == "--bench-mix" else []), arm],
                               capture_output=True, text=True, timeout=900,
                               env={**base, **env, "IOS32_GUEST_MEMORY_TRACE": str(path)})
            ran.append(r.returncode)
            traces.append(str(path))
        rc, said = _guest_memory_diff(*traces)
        lines = [l for l in said if ": " in l and " changes, " in l]
        counts = [re.search(r": (\d+) changes, (\d+) of (\d+) recorded answers: (.*)$", l) for l in lines]
        check("every arm that works the guest's memory left a trace, and the window does each again "
              "and answers as recorded",
              (ran, rc, len(lines), [c[4] for c in counts if c and c[4] != "as recorded"]),
              ([0] * len(arms), 0, len(arms), []))
        check("...changes, and the answers on record -- all of them",
              (all(c and int(c[1]) >= 8 and int(c[2]) == int(c[3]) >= 256 for c in counts),
               any(" close " in Path(t).read_text() for t in traces)),
              (True, True))

        page = os.sysconf("SC_PAGESIZE")
        session = Path(d) / "session.trace"
        session.write_text(_a_session_with_resets(page))
        rc, said = _guest_memory_diff(str(session))
        got = re.search(r": (\d+) changes, (\d+) of (\d+) recorded answers: (.*)$", said[-1])
        check("a session that resets, keeping a range and then keeping none, answers as a model "
              "of the window says",
              (rc, got and (got[1], got[2] == got[3], int(got[2]) > 5000, got[4])),
              (0, ("20", True, True, "as recorded")))
        # A change the trace says was refused, which the window makes: the
        # other half of what a trace records.
        lied = Path(d) / "lied.trace"
        lied.write_text(_a_session_with_resets(page).replace("\nw1 commit 1\n", "\nw1 commit 0\n", 1))
        rc, said = _guest_memory_diff(str(lied))
        check("a change recorded as refused that the window makes is said",
              (rc, [l.strip().split(": ", 1)[1] for l in said if l.startswith("  ")][:1]),
              (1, ["recorded as refused, and the window did it"]))

        # A recorded answer spoiled; the bench's trace has pages closed.
        bench = Path(d) / "bench.trace"
        subprocess.run([str(M32RUN), "--guest-memory-bench", "1", "1"], capture_output=True, timeout=600,
                       env={**base, "IOS32_GUEST_MEMORY_TRACE": str(bench)})
        rc, said = _guest_memory_diff("--tamper", "answer", str(bench))
        check("a recorded answer changed is caught against the window",
              (rc, said[0].split(":")[0],
               sorted({l.split(": ")[1].split(" ")[0] for l in said if l.startswith("  ") and ": " in l})),
              (1, "tampered", ["m"]))
        for what in ("map", "close", "prot"):
            r = subprocess.run([str(M32RUN), "--guest-memory-diff", "--tamper", what, str(bench)], capture_output=True,
                               text=True, timeout=600, env=base)
            check(f"--tamper {what} is the fuzzer's to make, and is said to be",
                  (r.returncode, r.stdout, "--guest-memory-fuzz --tamper map|close|prot" in r.stderr), (2, "", True))

        junk = Path(d) / "junk.trace"
        junk.write_text("w1 reserve 1\n")
        rc, said = _guest_memory_diff(str(junk), str(Path(d) / "absent.trace"))
        check("a file that is no trace, or is not there, is said and is no agreement",
              (rc, [l.split(": ")[1] for l in said]), (2, ["not a memory trace", "cannot be opened"]))

    src = read_source("core/host/m32run.cpp")
    check("a window is reserved as any is",
          "struct MemoryWindow {\n    GuestMemory memory;\n" in src, True)
    notes = (ROOT / "docs/architecture.md").read_text() + (ROOT / "docs/debugging.md").read_text()
    check("the notes say how to ask, and what the ledger is known to get wrong as the C++ did",
          ("`m32run --guest-memory-diff" in notes, "`m32run --guest-memory-fuzz" in notes or "`--guest-memory-fuzz" in notes,
           "What the ledger gets wrong" in notes, "regionEnd" in (ROOT / "docs/bridge.md").read_text()),
          (True, True, True, True))
