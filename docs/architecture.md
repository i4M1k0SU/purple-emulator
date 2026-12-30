# How Purple Emulator works

## From an .ipa to a running app

1. **Adding.** A person hands the launcher an `.ipa` or a `.app`. The bundle
   goes into the launcher's `Documents/apps`, without an image.
2. **Converting.** The first time an app is opened, the launcher builds
   `Documents/images/X_app/guest.i32` for `Documents/apps/X.app`, leaving the
   bundle as it was. The converter is the Rust core behind C++ doors
   (`core/src/lower/`, `rust/crates/ios32-macho`, `ios32-lower`,
   `ios32-image`): it
   reads the Mach-O, takes its 32-bit ARM slice, finds the code (below),
   lowers every instruction to a fixed-size IR record, resolves binds to trap
   addresses, and notes which functions have host stand-ins. A binary that is
   still encrypted, or that has no 32-bit ARM slice, is refused with a reason.
   The libraries an app carries beside its executable -- a Swift runtime, an
   embedded framework -- are converted the same way, once per distinct file,
   and shared between apps that carry the same one.
3. **Running.** A session (`core/host/guest_runtime.mm`) maps the image into a
   fresh guest window, binds the imports to the bridges, registers the guest's
   classes with the real Objective-C runtime, runs the initialisers and enters
   the app's own entry point, which calls `UIApplicationMain`. From there UIKit
   drives the app as it would on a phone of its day. One process runs one
   guest at a time.

**Where a guest's screens go.** The guest's windows are real UIWindows that
the launcher scales, with one transform, to fit the screen the guest is told
it has into the display (`ios32/GuestChrome.swift`), so the guest goes on
laying out and hit-testing in the points it was built for. What the guest
presents of its own -- its controllers, from
`-presentModalViewController:animated:` or
`-presentViewController:animated:completion:` -- goes up inside its window,
full screen as every presentation of its era was, and is scaled with it. What
is the host's own interface goes up instead in the dialogue window
(`Ios32HostWindow`, in `core/src/bridge/objc_bridge/standins_alerts_popovers.mm`),
which carries no transform and lies over the guest's windows: the stand-ins'
alerts, sheets and notices, the share sheet, the alert controller, and a
screen of the host's the guest presents -- the composers, the camera and the
photo library, a document's preview, the App Store's page and the rest of the
list `Ios32SideOf` keeps -- at the host's size, in the style the screen
brings and the orientation the scene is in, with the guest's picture left as
it is underneath. The guest still dismisses such a screen from the controller
it presented it on. [uikit.md](uikit.md) ("A screen of the host's the guest
presents") has the rule, the list and what stays in the guest's window. The
launcher's way out is in front of the dialogue window, and a screen there
that reaches its corner -- the camera, full screen, whose switch is under
the ✕ -- is something it is over, as the guest's picture can be: a tap there
is the screen's and the way out asks after a hold of two seconds
([uikit.md](uikit.md), "The way out over a screen of the host's").

**Which way up.** The launcher turns the host to the orientation a guest
starts in before any of its code runs, as iOS turned the status bar before
an app's first line -- the plist's -- and from the launch's last settle
turns an app that starts upright and names the way the device is held to
it, as UIKit turned it at once, and lets the scene follow the device among
the orientations the guest's rule
allows: its plist and its controllers, asked as its SDK's UIKit asked them,
both landscapes for any landscape app, never upside down on a phone. Each
turn of the scene is told to the guest in its UIKit's order where the rule
allows it -- the controller's question, the status bar's will-change, the
rotation callbacks, the screen's new shape between portrait and landscape,
the device's notification, the did-change -- and nothing where it does not
(`HostFollow` in `ios32/Ios32App.swift`, `+theDeviceTurnedTo:from:` in
`core/host/guest_runtime/runtime_rotation.mm`, the rule and the order the
core's). An app that turns its own world is told no turn: its picture is
kept upright by the scene's half turn, and the accelerometer it reads is
turned half round to match.
[uikit.md](uikit.md) ("A device turned after the launch") has the rule
table; `IOS32_ROTATE_AFTER_LAUNCH=0` holds every guest where it started.

## Two converters

`tools/m32/` is the Python original of the converter, and still the reference:
the image format ([image-format.md](image-format.md)) is written by
`tools/m32/image.py`, the converter the app runs -- the Rust lowering and
code map, laid out as a file by `rust/crates/ios32-core/src/build.rs` (`ios32_image_build`) -- must agree with
it byte for byte, and the tests compare the two (`m32run --build-image`
writes the app's side's image). The images' manifest (`make image-manifest`,
kept in the private overlay with what says which apps they are of)
fingerprints the images built from the payloads under `apps/`, which are not
in the repository.

`ir_opcodes.def` is the single source of truth for the opcode set: C++ includes it
to build the enum, `tools/m32/ir.py` parses the same file, and the Rust's enum
(`rust/crates/ios32-ir/src/opcodes.rs`) is held to it by a const assert that reads
the file as it compiles, so the three cannot drift.

## How code is found

*Written against the staged image; "this image" is that one.*

Decoding linearly between consecutive `LC_FUNCTION_STARTS` entries also
swallows the constant pools clang parks after a function's last instruction,
and ARM decodes those into convincing nonsense — coprocessor instructions,
writes to PC. Recursive descent from the function starts separates code from
data exactly instead. Jump tables come from `LC_DATA_IN_CODE` where it exists;
it is emitted per object file and the prebuilt CRI middleware in this image
carries none, so the rest are recovered from the `cmp rIndex, #k` bounds check
clang emits before every table. That heuristic agrees with `LC_DATA_IN_CODE`
wherever the two overlap and is wrong on none.

ARM code uses a different switch idiom, position-independent and therefore
invisible to every relocation in the file:

```
    ADR   Rbase, table
    LDR   Roff, [Ridx, Rbase]     ; entries are offsets from the table itself
    ADD   PC,   Roff, Rbase
```

Recognising it took `__text` coverage from 94.8% to 98.3%. Instructions covered
by an IT block need the same care in the other direction: they have to be
decoded together with the IT that conditions them, *and* each one still has to
have its own branches followed. Recording them at decode time made the code map
skip them as already-seen, which silently dropped the target of every `ble`
inside an IT block.

The `cmp` bound is a heuristic and it does miss: it wants the conditional
branch that reads the compare's flags, and clang will happily schedule a dozen
instructions in between and combine the result through `movhi`/`movne` into a
plain `bne`. When it comes up empty the table bounds itself instead. Entries
are forward offsets and the case bodies follow the table, so reading entries
until the table would overrun the nearest one it points at gives the exact
length -- which closed the last four unresolved tables in this image, one of
them inside the movie player.

Anything recursive descent cannot reach is still swept linearly and flagged, so
an unresolved jump table degrades into a reported error at run time rather than
a silent jump into nothing.

A write to pc ends the straight line as a branch does: `mov pc, r12`, `add pc,
r12, #1`, `ldr pc, [sp], #4`, unconditional and with no `mov lr, pc` in front to
make it a call. In ARM each changes the instruction set by the address's bit 0,
and so does Thumb's load, and until revision 14 the walk went on past one in its
own set: the devprobe's changes of set by a write to pc had the code of the
other set behind them walked as the branch's, and the branch, arriving there by
its address's bit 0, was refused it as no function (`Interpreter::lowerOnDemand`
takes the walk's reading in the other set over only for a function's shape) and
ran the walk's reading. What is behind such a write now is the sweep's, which a
branch of either set takes over.

A function's shape there is one that saves lr in its first instructions, a C++
thunk, a leaf where the two readings cannot both be code, or a few instructions
and an unconditional `b` to a function that saves lr: `mov r3, #0; b f`, which a
compiler makes of a function that ends by calling another, was refused, and the
thread that called it through its pointer went on in the walk's Thumb reading of
the two words.

An address a frame wrote down as its own way back in is asked for no shape: the
landing-pad dispatch in the jump buffer of an SjLj frame, which the prologue
stores with bit 0 set for Thumb, and the return address longjmp goes to
(`Interpreter::enterWhereAFrameSaid`). No branch leads to the first, so the
image's map has it as whatever lies in front of it, the sweep's guess or the ARM
of a function whose walk ran on into it. The raise took the bit off and left the
set to the map, and a game's own exception, caught two frames up, went from a
pad read as ARM to nowhere. `IOS32_UNWINDWATCH=1` prints a frame's resume
address as the frame has it, and what the map says there.

A constant that reads as an `it` must not give its condition to the code behind
the pool, and the loads are what say that a word is a constant: the walk's, and
the sweep's where the walk reached none. But a load is a guess where it is read
out of a constant. A stripped binary's function can be a whole library long, and
any constant in it that no load names and that reads as `ldr rN, [pc, #k]` names
a word of real code -- for the sweep, and for the walk, which goes on past a call
that never returns into the pool behind it. One named the `cmp r2, #0; it eq` of
a game's `png_set_read_fn`; the `moveq` behind it ran whatever the flags were,
the default reader took the place of the game's own, and the first picture was a
"Read Error". So an `it` keeps its block where code runs straight into its word,
since no code falls into a pool (`code_runs_into`, revision 15). For an `it` the
walk read, that is the walk's own code; for one the sweep read, whatever stands
in front. A call in front says nothing -- one that never returns has the pool
behind it -- nor does the padding after one. Where loads name the words in front
as well, as a constant that reads as a `vldr d` names two, the question is put
of the first of them. And where one of the loads is the walk's, the better
witness, the code has to be the walk's too and to run into the word before the
first as well: a table of constants behind a return reads as a line of code to
the sweep. Where the walk met such a load before the word, it stepped over the
word and read what is behind it alone; what the `it` in it covers reads as
covered after all.

## Guest memory

The guest is given a full 4 GiB reservation so any 32-bit address maps to a
valid host address (translation is one add, unmapped pages fault naturally).
`ios32::GuestMemory` (`core/src/guest_memory.cpp`) reserves it and protects
its pages; which regions are mapped in it, and what bridge code is told when
it asks whether a guest pointer may be followed, is a ledger kept in Rust --
see [The Rust core](#the-rust-core).
The app's image loads at its original `vmaddr`, so its slide is zero and its
Mach-O rebases are no-ops; the libraries it carries are given a slide. Each
distinct import gets a unique trap address planted at every bind site, so
calling an unimplemented import fails by name.

**A window's base is not on a boundary.** A guest address goes to this side
as `host(addr)`, the base plus the word, and wherever such an address comes
back to the guest it is handed the word again: the address's distance from
the base, `GuestMemory::guestAddressOf`, for an address `GuestMemory::holds`
says is in the window. Never its low 32 bits. The base is wherever the host's
`mmap` put the 4 GiB, and nothing says where that is: on a Mac it has always
happened to start on a 4 GiB boundary (0x300000000), so a pointer cut to its
low half came back as the guest's word and the mistake could not be seen; a
simulator on another kernel put it at 0x346928000, and every such pointer
came back 0x46928000 too far on. A `^v` argument is the common road out --
the callee is handed the address so that it can read through it -- and
`+[NSValue valueWithPointer:]` keeps exactly that, so `-pointerValue` and
`-getValue:` of such a value, a struct's pointer field (`nativeStructToGuest`),
a `void **` a callee fills (`narrowPointee`), a pointer answered on the libffi
path and through NSInvocation, and an invocation's argument the guest reads
back are the roads in, and each asks `narrowPointer` in
`core/src/bridge/objc_bridge/encodings.mm`: the word for an address in the
window, and the low half, as before, for anything else -- a word that was
never widened, a token's, a host pointer the guest can only pass on. A
callback's pointer argument (`trampolineCall`) and an object's handle
(`handleFor`) asked the window already. `IOS32_GUEST_MEMORY_SKEW=N` (see
[debugging.md](debugging.md)) maps N bytes more, rounded to whole host pages,
in front of the window and starts it after them, so that a Mac's base is off
the boundary as well; `m32run --pointervalue` sends each of the roads in as
the guest does, and the suite runs it with the window where the Mac puts it
and with a skew of 0x46928000
(`check_a_pointer_into_the_window_comes_back_as_the_guests_word`). Below 4 GiB
a window would make a word and an address in it the same numbers; nothing is
mapped there on an Apple host, whose executables reserve the first 4 GiB.

## Engines

- **The interpreter** runs the IR. It is what runs on a device and in the
  simulator, and it is the reference the other engines are held to. Every
  instruction is run by Rust (`rust/crates/ios32-interpreter`), in its own loop;
  the C++ that owns the interpreter's state (`core/src/interpreter.cpp`) answers
  what only the host can and, while a debug facility is armed, does the
  fetching itself and hands the Rust a record at a time (see "The
  interpreter's loop" under
  [The Rust core](#the-rust-core)). No instruction is interpreted in C++:
  `execute()`, the C++ interpreter the Rust was written from, is deleted.
- **Stand-ins** (`core/include/ios32/standins.h`) are host implementations of
  library functions that are expensive only because they are interpreted --
  stb_image's zlib decoder is the case that made them. They are matched by name
  at conversion, and only names specific enough that a function answering to one
  cannot be anything else, or by the hash of the function's own bytes. Four are
  Rust and answered by the loop itself where it arrives at one
  (`rust/crates/ios32-interpreter/src/standin.rs`); the inflating one hands the
  guest a block of its own heap, which is C++, and is `core/src/standins.cpp`
  (see "The stand-ins the loop answers" under [The Rust core](#the-rust-core)). An image may have several, and an interpreter
  keeps the addresses of all its images' in one table that both loops and
  the JIT ask about an arrival (see "The stand-ins the loop is told of"
  under [The Rust core](#the-rust-core)).
- **The static recompiler** (`tools/m32/recompiler.py`) translates an image to C,
  which `make RECOMPILER=1` links into the macOS harness. See
  [recompiler.md](recompiler.md).
- **A block JIT** (`rust/crates/ios32-jit`; `ios32::Jit` in
  `core/src/jit.cpp` is its host, and `core/src/jit_host.cpp` the code
  buffer) is an engine of the interpreter's own run: where an interpreter
  has one, a slice its plain loop would have run runs in the JIT's loop
  instead, which is that loop with compiled blocks for the straight lines the
  emitter takes, and ends as the interpreter's would have, step for step (see
  "The JIT under the interpreter's run" under
  [The Rust core](#the-rust-core)). A JIT is a session's: every interpreter
  of the session, on whatever thread, runs in the one. It is in the app only
  where the app is built for it, which is one build setting, `IOS32_JIT`:
  0 in the configurations the scheme `ios32` builds, so the app as the
  App Store has it has no JIT -- no symbol of it in its library, nothing of
  the two files, and in its interpreter neither the member that says which
  JIT nor the test of it -- and 1 in Release-JIT, which the scheme
  `ios32 JIT` builds, for the
  simulator or for a device (see "The app's build with the JIT" under
  [The Rust core](#the-rust-core)). In such a build a session has one
  where it is asked for -- by the launcher, or by `IOS32_ENGINE=jit`, which
  beats the launcher -- and the process's JIT is ready, which is one answer
  the process gives of itself ("The JIT's state", under the same heading).
  Nor does `m32run` have it: in the
  harness the JIT is linked into `build/m32run-jit` alone -- `m32run` with
  those two files and with two compiled again under `-DIOS32_JIT=1`:
  `core/host/m32run.cpp`, which is the one place the JIT's arms (`--bench-jit`,
  `--jit-diff`, `--jit-slices`, `--jit-threads`, `--jit-faults`, the JIT's lines of
  `--loadbase`, `--heapbits` and `--guardfault`) are turned on, and
  `core/src/interpreter.cpp`, whose branch to the JIT, and what its fault
  handler and landing pad make of a fault inside a block, are not compiled
  at all for `m32run` or for the app as the project builds it.
  `make` builds both, `make jit-check` reads their symbols -- none with
  `jit` in its name in `m32run` -- and a check that runs the JIT runs
  `m32run-jit` and fails if it is missing or older than what it is built
  from. `core/host/jit_probe.c`, which
  the app carries in either build, is where that answer is made; on a stock
  iPhone no debugger has attached to, it is "waiting" or "never", and nothing
  the process generated is run.

## Floating point in the interpreter

The interpreter's floating point is the Rust's, described under The Rust core
("The scalar floating point in the loop", "NEON in the loop"). This section
is what it was written from: the C++ interpreter, `execute()`
(`core/src/interp/execute.cpp`, `neon_op.cpp`, `neon_helpers.cpp`), which is
deleted. Its shape was arrived at by measurement, the Rust has the same shape
for the same reasons, and what it answered is what the Rust is held to, so
the reasons are kept here in the past tense.

`execute()` was one switch over the opcode, inlined into the loop. The
integer set was answered in that switch, and VFP and NEON by three functions
it called:

- `fpOp` was the test for a VFP short vector -- FPSCR's LEN or STRIDE not
  zero -- and nothing else, inlined into `execute()`. When the test failed,
  which is every instruction of every app but the few with hand-written VFP,
  it went on to `fpScalar`; when it held it called `fpOpVector`, kept out of
  line, which stepped `fpScalar` through the registers of the vector. The two
  had been one function, and the loop's ten saved registers were then pushed
  and popped in front of every VFP instruction whether or not it was a
  vector. (`fp_op`, `fp_op_vector` and `fp_scalar` of
  `rust/crates/ios32-interpreter/src/vfp.rs` are the three now.)
- `fpScalar` was one VFP instruction on one element.
- `neonOp` was one NEON instruction, answered by `neonOpAll` behind it. For
  the forms a census of the collection put at the top, that did the whole
  register on the host's own NEON; for the rest it looped over the lanes.

A call out of the loop is not free -- `fpScalar` and `neonOp` were functions
of a hundred cases each, with a frame and ten or twelve registers to save --
and for an instruction whose whole work is a load or a move the call was most
of what it cost: two to three nanoseconds over an integer instruction of the
same shape. So the forms a compiler's scalar float code is mostly made of
were answered in the switch itself, by helpers inlined there, and still are,
in the Rust's dispatch:

- VLDR and VSTR; VMOV between the core and the VFP registers in all six
  pairings and VMRS in both forms; VCMP and VCMPE.
- VMOV between two VFP registers or of an immediate, while FPSCR's LEN and
  STRIDE are zero. With either set they are short vectors.

NEON's share of a float loop was answered one step further out, at `neonOp`'s
door. On armv7 a compiler writes scalar float arithmetic as NEON on a D
register -- `vmul.f32 d0, d1, d0` -- so these are as much of such a loop as
the VFP forms are. `neonOp` was a function with no frame that answered a
dozen forms and left the rest, by a jump, to `neonOpAll`: the f32 add,
subtract, multiply, the four multiply-accumulates and min and max on a whole
D or Q register, AND, ORR, EOR and BIC, and the register move. Integer lanes
and by-scalar operands shared those opcodes and went on in. These had been in
the switch as well, for a day, and 0.9 ns an instruction faster there (3.1
against 3.8, from 6.5); eleven more cases changed how the compiler laid out
the loop, an integer MOV measured 7% slower, three runs out of three, and
they went to the door.

The sums and products of that door were written as instructions rather than
as C or intrinsics, because it was compiled twice: given two NaNs the
hardware answers with its first operand's, and a compiler that sees `a + b`
may put either first, differently in each copy. The order was fixed to the
one the single copy had always been compiled to, and that order is what
`tests/neon_oracle.txt` records and the Rust writes out. The per-lane loop
behind it was C, and for a multiply-accumulate of two or three NaNs it never
agreed with the host path on whose payload comes back. Neither is what a
device answered: NEON arithmetic there runs with default-NaN and
flush-to-zero whatever FPSCR says, and here it did not until FPSCR's mode
was put in the host's FPCR (below, "FPSCR's mode").

VMAX and VMIN on f32 were a compare and a select on the host, which was the
per-lane loop's `x > y ? x : y` bit for bit -- the second operand for a NaN
on either side and for two zeros of different sign. That is not the
device's answer, and since 2026-12-18 they are the host's `fmax` and
`fmin`, which are ARM's FPMax and FPMin, as an iPhone 5 answers ("The
iPhone's answers", under The Rust core); the compare and select are what
the interpreter answers where the answers are execute()'s.

The arithmetic is the host's: the host's scalar and NEON instructions, a
multiply and an add rounded separately as VMLA rounds them (the C++ had
contraction turned off for its whole file; the Rust writes the two
instructions). In the C++ FPSCR's rounding mode was read by `vcvtr` only;
flush-to-zero and default-NaN were not emulated, and a NaN's payload was
propagated as the host propagates it. The Rust has the guest's mode in the
host's FPCR while the guest runs ("FPSCR's mode", below), and with
`IOS32_FP_MODE=0` is the C++ again in that.

Each change to how an instruction was reached was held to the route it
replaced by a differential of the C++'s own two halves over a guest
function: `m32run <image> --neon-diff`, the host-NEON path against the
per-lane loop (`IOS32_NEON_GENERIC=1` was the loop for a whole run), and
`--vfp-diff`, the short way against the long (`IOS32_VFP_SLOW=1`). Both
modes and both variables went before the C++ did. What its routes answered
is on record -- `tests/vfp_oracle.txt` and `tests/neon_oracle.txt`, every
form over chosen operands (see "The scalar floating point, on record"
below), and `tests/frozen/interpreter.txt`, whole guest functions among its runs
-- and the Rust is held to those. `IOS32_FPWATCH`, which had every float
instruction sent the long way so that the per-lane loop could look at it, is
a report the Rust interpreter makes where it makes a single
(`rust/crates/ios32-interpreter/src/fpwatch.rs`): the same lines, and no
instruction goes another way for it.

## FPSCR's mode

An armv7 iPhone starts every thread with FPSCR 0x03000000: flush to zero
(FZ, bit 24), the default NaN (DN, bit 25), round to nearest and no flag
raised -- before `main`, on the main thread, in a pthread even when the
thread that made it had cleared FZ and DN and set rounding toward zero, and
on a global queue's worker (an iPhone 5 on iOS 9.0.2,
`tools/devprobe/cases/floating_point.m`). Under it scalar VFP reads a
denormal operand as nought and makes nought of a denormal result, and
answers every NaN as 0x7FC00000; a guest that clears FZ and DN keeps its
denormals and the payloads of its NaNs in VFP, and NEON goes on flushing and
answering the default NaN, as ARMv7's NEON runs under the standard value --
FZ, DN, to nearest -- whatever FPSCR says. Until 2026-12-16 none of it was
emulated: every thread began at FPSCR 0, the host's FPCR was the process's
own, which flushes nothing and propagates a NaN's payload, and FPSCR's
rounding mode was read by VCVTR and by nothing else. The four bytes
0x00000010 read as a float were 0 on the phone and 2.24e-44 here.

The host's FPCR has FPSCR's rounding mode, FZ, DN and AHP at the same bits,
22 to 26, and the host's instructions answer under them as ARMv7's VFP does
under FPSCR: an input flushed with IDC, a result flushed after rounding with
UFC and no IXC, the same default NaN. So while guest code runs the host's
FPCR carries those five bits of the guest's FPSCR, and wherever control
leaves the guest for code of the host's it is the host's own again
(`core/include/ios32/fp_mode.h`, `rust/crates/ios32-interpreter/src/fp_mode.rs`).
`Interpreter::runInner` reads the host's FPCR before its landing pad is
armed and writes the host's back when the run ends, by a destructor (a C++
exception that went through would put it back too), if the run put the
guest's in. Inside a run the host's code runs in two places, and each has
the host's FPCR while it does: the landing pad, which puts it back first
whether the fault was the guest's access or the host's; and an SVC the C++
answers (`hostRecord`). Every trap to the bridge ends the run, so the bridge
and everything a framework does for it run under the host's FPCR, and a
callback into the guest is a run of its own. A write is made only where
FPCR does not hold the value already: `mrs fpcr` is a cycle, and a write
that changes it some thirty, serialising.

The guest's mode goes in where a run first needs it, not where the run
begins. A run -- from the host's call or a stop's return to the next stop --
is often a few integer instructions: a getter, a stub and its trap, a
retain. The scope that `runInner` makes marks the guest's FPSCR as pending,
a bit of the stored field that is none of the register's (bit 28:
`kFpscrPending`, `fp_mode::PENDING`; the four flags are kept apart, and
VMRS, VMSR and the `<fenv.h>` bridges read and write the register without
it), and whatever of the guest's first answers under FPCR puts the mode in
and clears the mark (`fp_mode::live`, `fpLive`): in the interpreter a
record of VFP's arithmetic, conversions and block moves, by the test of
FPSCR's length and stride it made already with the one bit more in it
(`fp_vectors_or_pending`), a compare by a test of its own, and a record of
NEON's by the compare of FPSCR against the standard value it made already
(`fp_mode::neon_off_standard`) -- any NEON record, so that a loop of integer
lanes takes the cold way once and not every time round; an import of libm's
or of libgcc's float helpers answered inside the run, the Rust's and
`fastImport`'s, as the device's libm ran under the caller's FPSCR, and any
import not known to be integers alone; a stand-in, which may be the
language's own float arithmetic (the Haar cascade's products and sums are
the host's instructions at run time under that FPCR, as the guest's copy of
the function was the device's under FPSCR); a compiled body. Where the
host's code has run inside the run, the pad or an SVC, FPSCR is pending
again. When the run ends the host's FPCR is put back if it is not there,
and the mark is cleared: between runs the field is the register's. A run
that was integers alone writes FPCR at neither end, and the host's code
sees the guest's mode nowhere it did not before: a stop's host side, a
framework's arithmetic, is under the host's FPCR whether the run before it
made a float or not. What was weighed and not done is the other half,
leaving the guest's mode in FPCR across a stop whose host side makes no
float: the bridge has no one door to the frameworks -- its 127 files call
them wherever a trap is answered, and any may hand a `CGFloat` to UIKit --
so each stop left
under FZ and DN would be a claim about everything it reaches, and one
mistaken claim is a denormal flushed inside a framework on a thread it
keeps.

NEON's float arithmetic -- the sums, products and accumulates, minima and
maxima, absolute differences, the pairwise forms, the compares, the
estimates and their steps, the conversions -- runs under ARMv7's standard
value whatever FPSCR's mode is. Under the mode iOS starts a thread with,
that is FPCR as it is, and costs the interpreter a compare of FPSCR a
record. Under any other the interpreter runs such a record between two
writes of FPCR, to the standard value with the guest's AHP and back
(`neon::off_standard`); and a block of the JIT's that holds one asks FPSCR's
length, stride and mode together, in the words in front of its pushes where
a block of VFP asks its length and stride, and answers `NOT_ENTERED` unless
they are nought, nought and the standard value: the loop walks its records,
counted under `a block not entered, with FPSCR's length or stride set or its
mode not iOS's default`. A block of scalar VFP alone asks nothing of the
mode but that it is in FPCR: a block that holds anything FPCR answers --
VFP's arithmetic, the three of one operand, the conversions, the compares,
NEON's float arithmetic (`answers_under_fpcr`) -- asks the pending mark in
the same question, the one bit more in the word it masks FPSCR with, or the
question's six words where it asked none (a compare, a fused product), and
answers `NOT_ENTERED` while it is set. The loop, so answered with the mark
set, puts the mode in and enters the block again, which had changed and
counted nothing; a block a link came to answers as the block before it, and
the loop comes to it by its own entry. The four lane operations that were written as a language's compares --
a compare's lanes, the pairwise minimum and maximum, the Newton-Raphson
steps' test for nought by infinity, the absolute difference's sign -- are
the host's compare instructions now (`floating_point::equal32` and its two
kin), which see a denormal as nought where FPCR flushes them; a compare a
language writes is `fcmp` too, but nothing obliges a compiler to keep it
one where it can prove a comparison of bits the same with nothing flushed.

The compiler's `...vfp` helpers -- the softfp arithmetic, conversions and
compares Apple's libcompiler_rt has, a VMOV in, one VFP instruction and a
VMOV out each -- are answered by the host's one instruction for the device's
(`vfp_op` in `core/include/ios32/fp_mode.h`): in the loop
(`Interpreter::fastImport`) under the mode `fpLive` puts in, and by the
bridge, where a call goes the long way, under the guest's mode for the
answer (`FpGuestModeFor`). So each raises the flags that one instruction
raises, IOC for a conversion of a NaN or a value past the range among them,
and no other: the language's `x + y` in an expression that chose among the
four operations was all four made and one kept, and a sum of 1 and 0 raised
DZC from the quotient nobody asked for. The fourteen comparisons are VCMP, a
quiet compare whose NZCV is left in FPSCR as it was on the device, where the
guest read it back after the call; the answer is read off those flags as
compiler-rt's conditional moves read them (`vfp_op::compareAnswer`). The
integer helpers answer a divisor of nought with a quotient of nought, as
before, and with the device's remainders: `___moddi3` and `___umoddi3` the
dividend where its high word is nought and nought where it is not, and
`___divmodsi4` and `___udivmodsi4` no remainder written at all
(`core/include/ios32/helper_answers.h`, and `imports.rs` for the two of the
library's). Held to an iPhone 5's answers, result and flags under FZ and DN
clear and set, and the run of traps' for the comparisons and the divides by
nought (`check_the_compilers_helpers_answer_as_the_device_did`,
`tests/data/device_helpers_iphone5_ios9.txt`).

VMSR writes FPCR where the five bits changed, and FPSR's cumulative flags;
VMRS reads FPSCR with the flags FPSR has raised since. FPSR has IOC, DZC,
OFC, UFC, IXC and IDC at FPSCR's bits, and they are the thread's: the
guest's arithmetic raises them and so does whatever the host's code does on
the thread between, as a framework's code raised them into the caller's
FPSCR on the device. A pthread of the guest's starts with none raised, and
so does a callback on a thread the guest is not on. But not at a slice's
end, which is no stop of the guest's: the bridge runs a callback, and a
hosted thread its body, in slices of `kGuestSlice` steps, and between two
its own code runs on the thread -- the stall watch, the turn offered, a
clock read as a double -- where on the device nothing ran between two of the
guest's instructions. So a run that stops at its step limit keeps FPSR's
flags as they stood, and the run that goes on from there writes them back
before the guest's next instruction (`Interpreter::run`); a call begun
afresh takes none of them. The devprobe's sweep of VMLA.F64 read IXC after
max + (1 - 2^-53) * inf, an exact infinity, at its 916th call under every
mode, where the 131,072nd step of the case's callback fell between its VMSR
and its VMRS (`tools/devprobe/cpu_replay.py` runs the CPU cases in slices of
one step, the host raising every flag between two, to see that no other
does). QC is FPSR's at the same
bit, and is read there too: a saturating instruction of the host's -- the
interpreter's `sqxtn`, a block's narrowing -- sets it in FPSR, and a lane the
interpreter clamps as a number sets it in the stored FPSCR, so VMRS reads the
two together and VMSR writes both, as an iPhone 5's VQADD and its kin leave
QC set (before 2026-12-18 QC stayed whatever VMSR wrote). A write keeps of
FPSCR what an iPhone 5's keeps -- 0xffffffff reads back 0xfff7009f: the
trap enables and the reserved bits are nought whatever is written, on a VFP
that does not trap (`FPSCR_WRITABLE`, `CpuState::kFpscrWritable`).
VCVTR converts by the host's instruction that rounds as FPSCR says
(`fcvtns`, `fcvtps`, `fcvtms`, `fcvtzs` and the unsigned four), which
raises IXC where the value was not whole as the device's did; rounding to
an integral value first and converting after raised nothing. VRECPE and
VRSQRTE are the architecture's integer recurrence as before, and the host's
estimate is run beside them for the flags alone. The `<fenv.h>` bridges
read and write FPSCR as VMRS and VMSR do.

Every Interpreter starts at 0x03000000: the main thread's, a pthread's
whatever its maker's FPSCR was, a callback's on a thread of the host's -- a
queue's worker, the audio thread, a display link, a run loop. A callback on
a thread the guest is on -- a framework calling back from inside a call the
guest made -- starts with the FPSCR that guest code had, as the device's
framework called back under the caller's; the calls of one `GuestCalls`, a
sort's comparisons, carry it from one to the next. What a callback leaves
of the mode is not carried back to its caller, where on the device the
register is one.

What is not the device's: the frameworks run under the host's FPCR, where
on the device they ran under the caller's FPSCR -- inside a framework a
denormal the device's VFP flushed is kept here. What a framework hands back
is answered as the device left it: a float, a double or a CGFloat a send
answers with (on each of its paths, libffi's, the plain struct's and
NSInvocation's) or a generated bridge does, and each float of a struct
answered by value, is the zero of its sign where the caller's FPSCR has FZ,
with UFC raised in the thread's FPSR as VFP's flush of a result raises it
(`frameworkAnswer`, `core/include/ios32/fp_mode.h`): on the phone
-[NSString floatValue] of "1.5e-45" was 0, and so were -doubleValue and
CFStringGetDoubleValue of "1e-310". Not libm's, which the generated bridges
call too (`gen::Frame::answer` asks the callee's library): the device's
asinh, atanh, expm1, expm1f, log1pf and sinhf answered a denormal with
itself under FZ, and nextafter and remainder made one. What the boundary
cannot tell is a denormal a framework only handed back, a stored CGFloat or
an NSNumber's double, which the device's kept and which is flushed here;
and it touches nothing written through a pointer (-getValue:, an out
parameter), nothing a framework hands a callback, and nothing the guest
hands a framework, which the device's VFP read as nought under FZ
(`m32run --fpanswers`, `check_framework_floats_answer_as_ios_9_left_them`).
CoreGraphics' geometry is answered otherwise again: it was NEON's on the
device, which flushes whatever
FPSCR says, and `CGAffineTransformScale` of the identity by the denormal
0x00000010 answered 0 with IDC raised under every mode the probe set; so
the bridge's CGRect and CGAffineTransform calls read their CGFloats and
write their answers as NEON does, a denormal nought and IDC or UFC raised
in the thread's FPSR (`CgBridge::neonInput`, `neonResult`). And the flags VMRS reads have in
them whatever the host's code raised on the thread, which is not what the
device's frameworks raised. libc's number conversions are the exception the
bridge makes by hand, because the device measured them: printf writes a
subnormal double as the zero of its sign where the caller's FPSCR has FZ,
and strtod, atof and scanf's `%lf` read a decimal number whose value is
subnormal as that zero (with ERANGE), as libc's gdtoa did under FZ on the
phone, while a hexadecimal one and strtof, which gdtoa builds from the bits,
keep their subnormals
(`flushesToZero`, `libc_bridge/personality_format_scan.mm`; see
[bridge.md](bridge.md#printf-scanf-the-numbers-and-the-locale)).

On record (`m32run --interpreter-diff vfp` and `neon`): every group the
oracles had is run from the FPSCR it was (FZ and DN clear, to nearest), and
answers as it did but for two of VFP's, the conversions of a word to a
single, which round by FPSCR's mode now as ARMv7's VFP does and were made
again; NEON's float forms start from 0x03000000 and were made again, their
NaNs the default and their denormals flushed. The groups of the mode are
new: VFP's arithmetic, compares and conversions under each of the fifteen
modes that are not the one the others are run under, and NEON's float forms
under each of the sixteen values of FPSCR's mode, all over operands that
include what the devprobe asked the iPhone, and each with the flags its
cases raised in its digest. A check holds the FZ1DN1 groups to the device's
answers, bits and flags, case for case (`tests/checks/fp_mode.py`). With
`IOS32_FP_MODE=0` the two oracles are the old records,
`tests/vfp_oracle_mode_off.txt` and `tests/neon_oracle_mode_off.txt`, group
for group. `--interpreter-diff gen`, `corpus` and `lockstep`, whose record
is execute()'s and whose register files draw FPSCR's rounding mode, run with
the mode no part of FPCR. `m32run IMAGE --fpcr-boundary` asks FPCR on both
sides of each place control crosses -- a VMSR and the arithmetic after it
with no trap between, an SVC the C++ answers, a trap the bridge answers, a
callback on the same thread, a pthread, a global queue's worker, bsearch
calling the guest's comparator back from inside its trap, a fault's landing
pad, and the divide by nought a guest's 1/0 raised read back by VMRS and by
`fetestexcept` -- and
`--fp-mutate exit|pad|bracket|question|start|svc|vmsr|inherit|live|enter`
has the mode make one mistake for it to see. Before its routine the probe
calls back a function that is integers alone, a trap and a VMRS, and the
host's FPCR is to be the host's before it, at its trap and after it; with
`exit`, which leaves in FPCR whatever a run put there, that line still
holds and every exit of a run that made a float fails, which is the mode
going in where it is needed and not where a run begins. `live` is a first
float instruction that says the mode is in and leaves FPCR the host's, and
`enter` a block of float arithmetic that does not ask the mark. The scalar
oracle steps each record under a scope that leaves the mode pending, so a
record that answers under FPCR and does not put the mode in moves its
groups under every mode but the host's own.

What it costs, in the process's own cycles (`/usr/bin/time -l`, the least of
four rounds of the build before it, this one and this one with
`IOS32_FP_MODE=0` in turn, each under `taskpolicy -b` on a Mac other builds
were sharing): a run of guest code -- from the host's call or a stop's
return to the run's end -- costs some seventy cycles more, the two writes of
FPCR, to the guest's mode and back. `--bench-mix`, 25.9 million runs of some
seventeen instructions each (calls of its thirty entries and their stops at
the bridge), took 19.5 G cycles before and 21.6 G after interpreted (+11%),
and 12.6 and 14.9 G through the JIT (+18%); with the variable set, 19.8 and
13.0. `--import-loop`, whose imports are answered inside the loop and switch
nothing, and `--sendwalks`, whose sends are a stop each, moved less than the
ten per cent their counts, mostly the process's start, move by from round to
round.

That was the mode written where every run begins. Put in where a run first
needs it, measured the same way -- the build with the mode written at both
ends of every run, this one and this one with `IOS32_FP_MODE=0` in turn, the
least of six rounds, each run under `taskpolicy -b` -- `--bench-mix` took
20.8 G cycles before and 18.8 G after interpreted (-9.5%), and 14.3 and
12.4 G through the JIT (-13.2%); with the variable set, 18.6 and 12.2, so
what is left of the mode's cost there is 0.9% and 1.6%, the runs of its
mix that make a float. `--import-loop` took 3.19 G for 3.19 and
`--sendwalks` 1.55 for 1.60, inside what they move by from round to round,
and the instructions the process retired are within 0.3% on each. What the
JIT's loop costs between blocks is what it was (`what_the_loop_costs`: a
block arrived at 131.4 host instructions for 131.8): the mark is asked in a
block's own words and where a block was not entered, never in the loop's. A
run that does make a float still pays the two writes, some seventy cycles,
and through the JIT one arrival more where a link came to its first block of
floats; a guest whose every run between two stops makes a float is where it
was before.

## The Rust core

The parts of the core that only compute -- that call no Objective-C, no UIKit
or Metal and nothing of the guest's operating system -- are Rust: reading an
`.ipa`, decoding PVRTC, translating GLSL, reading a Mach-O and the parts of
an image that only compute, the ledger of guest memory, the lowering with
the code map, the interpreter, and the block JIT of `m32run-jit` and of
the app where it is built with one.
They moved a part at a time, each with the C++ it was written from kept
beside it until what the two answered alike was on record, and that C++ is
deleted. What is C++ still is what was never to move -- the bridges, which
stay Objective-C++, the loader, the layout of an image, the inflating stand-in,
which hands the guest a block of the bridge's heap -- the
doors callers had, each a few lines that hand a call to the library, and of
the interpreter the loop the debug facilities have, which fetches for itself
and hands the Rust a record at a time, and the host's answers to the three
records that are its own. An import whose whole answer is the guest's
registers and memory is not a bridge's either: its one body is Rust, which
the loop answers where the guest calls it (see "The imports the loop answers
itself").

**Layout.** One Cargo workspace, `rust/`, with a crate a part under
`rust/crates/`: `ios32-unzip`, `ios32-pvrtc`, `ios32-glsl`, `ios32-macho`,
`ios32-image`, `ios32-guest-memory`, `ios32-interpreter`, `ios32-lower`, `ios32-ir` (the
lowered record those three read or write, and its opcodes), `ios32-jit` (the
block JIT, which `m32run-jit` links and the app built with `IOS32_JIT=1`), `ios32-almix` (the
mixer the AVAudioEngine OpenAL renders through), `ios32-dh` (the arithmetic of the Diffie-Hellman
the libc bridge answers for CommonCrypto), and `ios32-core`. The toolchain (`rust-toolchain.toml`), the formatting
(`rustfmt.toml`) and Cargo's settings (`.cargo/config.toml`) are at the root of
the repository. The crates the parts use are not in it: cargo fetches them
from crates.io at the versions and checksums `rust/Cargo.lock` pins (every
build is `--locked`), and rustup installs the toolchain and targets
`rust-toolchain.toml` names, both the first time a build needs them. Cargo's
output goes to `build/rust`.

**One static library.** `ios32-core` is the only crate that is a
`staticlib`, `libios32_core.a`, and every other crate is an rlib it pulls in.
A Rust static library carries the standard library, so two of them in one
executable would define it twice: a part is a new crate under `ios32-core`,
never a second library. It is linked statically into `m32run` and the host
tools by the Makefile (`$(RUST_LIB)`, built for `aarch64-apple-darwin`) and
into the app for `aarch64-apple-ios` and `aarch64-apple-ios-sim`; nothing is a
dynamic library. With the Cargo feature `jit` off, which is how both are
built, the library holds no JIT: `ios32-jit` is an optional dependency of
`ios32-core` that only the feature names, `make rust-check` reads the
library's symbols to say so, and the library with the feature is built apart,
in `build/rust-jit`, for `build/m32run-jit` and for the app where it is
built with the JIT.

**Where the Rust side is checked.** The library is built for Apple's systems
alone, and the workspace is also built for arm64 Linux, for its checks: a
Linux runner's minute costs a tenth of a Mac's, and the interpreter and the
JIT are arm64's, so the checks run there are the ones the phone's processor
answers. `make rust-check-linux` is rustfmt, clippy with the feature `jit` and
without, and every crate's tests, into `build/rust-linux`;
`make rust-check-apple` is what only a Mac can run -- clippy over what only
Apple's systems compile, the tests built for them alone (the Makefile's
`RUST_APPLE_TESTS`), what the JIT's loop costs, and the library's symbols --
and does not run the first half's tests again; `make rust-check` is both, on
a Mac, and is what the suite runs. Linux has its own answers where the code
asks the system: the table of listed accesses is an ELF section bounded by
`__start_i32_ext` and `__stop_i32_ext`, the shelf's pages are mapped with
Linux's numbers and counted in its four kilobytes, `malloc_size` is glibc's
`malloc_usable_size`, `strerror_r` is POSIX's `__xpg_strerror_r`, and the
JIT's tests that run a block's words map them read, write and run and clean
the caches with libgcc's `__clear_cache`. The lowering's tests link the
capstone the Python binding carries (`pip install capstone==5.0.9`, its
`libcapstone.so`): ios32-lower's build script asks `IOS32_PYTHON`, or
`python3`, where it is, stops the build if the release is not 5.0.9 -- by
pip's own word, the package's metadata, since the binding's
`capstone.__version__` is numbers written into its source and 5.0.9 left
them at 5.0.7 -- and names it in its `OUT_DIR` as the library's soname, for
the tests to find when they run. On a Mac they link the static library the
Makefile builds from the submodule (`build/third_party/macos/libcapstone.a`;
`make rust-check` builds it first). What stays Apple's: the C ABI of the `.ipa` reader and the
reader's `Foundation`, which ask CoreFoundation, and their tests; the four
tests that hold the host's libm to the bridge's record of a Mac's and to an
iPhone's, whose last bits, NaNs and flags glibc answers otherwise; what the
JIT's loop costs, counted by Darwin's `proc_pid_rusage` and bounded by the
Apple build's words; and the two benchmarks against Accelerate's vDSP. Each
says why where it is, and a check of the suite reads the sources for every
test built for Apple alone and holds `RUST_APPLE_TESTS` to them.

**The app's build with the JIT.** One number, `IOS32_JIT`, a build setting
of the project that is 0 in Debug and in Release and 1 in a third
configuration, Release-JIT, which is Release with that number and not one
other difference, at the project's level and at the target's. The app is
built two ways and each is a scheme: `ios32`, whose archive is the App
Store's build and has no JIT, and which is not submitted for now
([building.md](building.md), "The two builds"), and `ios32 JIT`, every action of which uses
Release-JIT and whose product is published as an unsigned .ipa.
`tools/make_ipa.sh` is the one command for that: the scheme built for
`generic/platform=iOS` with `CODE_SIGNING_ALLOWED=NO`, `ios32.app` under
`Payload`, zipped into
`build/ipa/PurpleEmulator-<version>-build<number>-jit-<commit>.ipa`, the
version and the build number the bundle's own, with its SHA-256 beside it
-- it refuses to pack a bundle whose stamp is not this tree's or whose
executable lacks the Rust JIT's entry, and a version that is not numbers
and dots. Continuous integration runs it for a tag of a version and on
request ("What CI runs", below). (`xcodebuild ... IOS32_JIT=1` on the scheme `ios32` is a
build with the JIT as it was: everything below hangs on the number and
nothing on the configuration's name.) The JIT scheme's Run starts the app
with no debugger, and says why in a pre-action that is only words, a
scheme having no place for a comment: Xcode's own debugger is a debugger
attached, and cannot answer the breakpoint a device with TXM is asked
through (below). No script phase names a configuration or a products
directory by one, so each is right for the third as it was for two; the
Rust core is cargo's release profile whatever the configuration.

Six things read the number: which Info.plist the target is given and
which string catalog it leaves out ("Nothing of it in the build without
the JIT", below), and four more. The launcher's Swift is handed it as a
compilation condition of the same name, made of the number in each
configuration (`SWIFT_ACTIVE_COMPILATION_CONDITIONS` is
`$(IOS32_JIT_SWIFT_$(IOS32_JIT))`, and only `IOS32_JIT_SWIFT_1` is
defined), for what a build without the JIT is not to contain. Every C, C++ and
Objective-C++ file is handed it as the macro of the same name
(`GCC_PREPROCESSOR_DEFINITIONS`), which is what compiles the interpreter's
branch to the JIT, its fault handler's arm and the member that says which
JIT (`core/src/interpreter.cpp`, `core/include/ios32/cpu.h`), and the
launcher's making and destroying of a session's JIT
(`core/host/guest_runtime.mm`). `core/src/jit.cpp` and
`core/src/jit_host.cpp` are among the project's sources, each whole file
under `#if IOS32_JIT`, so the list of sources is one list and a build
without the JIT compiles the two to nothing. And the phase that builds the
Rust core (Build the Rust core) builds the library with `--features jit`
into `build/rust-jit` where the setting is 1, and without the feature into
`build/rust` where it is 0, and refuses any other value: neither library
ever stands where the other is expected, and the C++ and the library
cannot be of two minds. No entitlement is added. The code buffer of such
a build is the two views of the same pages
(`core/src/jit_host.cpp`): both iOS SDKs leave the `MAP_JIT` toggle out.
Whether the kernel grants the second view to a simulator's process has not
been asked yet -- a build is not a run -- and on a device it is granted
only to a process a debugger has attached to. Whether it was, and what
came of it, is the state below, and a session runs in the JIT only where
that is "ready".

What a build left behind is held to one list or the other, whole
(`check_a_built_app_is_one_build_or_the_other`, over whatever
`ios32.app` under `build/` was built from the tree as it stands -- its
stamp, `ios32-commit.txt`, is HEAD and the tree has no edits; a product of
another tree is named and passed over): which list is said by the library the
build was handed, which lies beside the app. Without the JIT the
executable has no symbol of the Rust JIT, of `ios32::Jit` or
`ios32::JitCode`, or of the functions the state is made by, no
`brk #0xf00d` among its instructions, and not the state's line; with it,
each of those and the breakpoint once.

**The JIT's state.** Whether a process may run code it generates is not a
property of the build. It is a property of how this copy was signed and
launched, and on a phone it changes while the process runs: a debugger
attaches. So the app gives one answer of its JIT, made in one place
(`core/host/jit_probe.c`, which is C and in the project's sources) and
read wherever anything is decided by it, by a switch with every case:

| state | what it is |
| --- | --- |
| not built | this build has no JIT (`IOS32_JIT` is 0) |
| never | this copy cannot run generated code however long it waits: signed without `get-task-allow`, or the simulator's host refused the mapping |
| waiting for a debugger | a device, a copy with `get-task-allow`, and no debugger has attached yet -- or, where the buffer is prepared through one, none is attached now |
| ready | the code buffer is mapped and a block of two instructions (`mov w0, #42; ret`) was run from it and answered 42; with how the buffer is backed |
| failed | a debugger was there, and the buffer could still not be made or the block did not answer; with the step |

It is made in three steps, and only the last runs anything generated. The
signals (`jitSignalsRead`) are syscalls, every one of which answers with an
error and none with a signal: the process's code-signing flags
(`csops`), whether a debugger is attached now (`P_TRACED`, by `sysctl`),
the system's version, whether it is 26 or later by the SDK's own test, and
the kernel's word on what guards code signing
(`security.codesigning.monitor`). The gate (`jitGate`) reads nothing else,
so it is a table: no JIT in this build; never; wait; or try to make the
buffer one of its ways. And the try maps the process's buffer that way
(`ios32_jit_code_map`, which is `JitCode::ofProcess` with a plan), with
what the kernel granted read back, and runs the block from it
(`ios32_jit_code_test`). The Mac tries what `JitCode` would have taken; the
simulator the two views; a device waits.

A build without the JIT takes none of those steps. Its state is the
constant "not built", and the whole of the making -- the signals, the gate,
the wait, and the older questions the line carries, which map a page of
anonymous memory to make it read-execute and try a `MAP_JIT` region -- is
compiled only where `IOS32_JIT` is 1. What is left of the file without it
is the state, a listener nobody calls, one line (`ios32: JIT: not built:
...`) and the kind's word, and its object has no undefined symbol: the app
as the App Store has it asks the system for no memory to run code from,
and reads neither its flags nor its debugger to say it has no JIT.

*A device.* A copy signed for development has `get-task-allow`, and a
debugger attaching to it latches `CS_DEBUGGED` on for the life of the
process, after which the kernel lets it run pages nobody signed. Until the
flag is seen, one thread asks `csops` twice a second and nothing generated
runs. When it is seen: the two views, the block, ready -- on a device
whose code signing is not guarded by TXM. The state is made on the thread
that asks first, which is the launcher's main thread as the app starts, so
a device is never tried there: one that has its debugger already -- it was
launched under it -- is said to be waiting, and the thread that waits
tries at once.

On one where it is (iOS 26 and later) a page runs only if the debugger
prepared the region it is in, which the process asks for with a breakpoint
the debugger's script answers: `brk #0xf00d` with x16 = 1, x0 the address
and x1 the size, the answer in x0; and the same breakpoint with x16 = 0
sends the debugger away. A region made after that would need the debugger
again, so the whole buffer -- 128 MB reserved -- is prepared once and never
grown, and the buffer is backed a third way, *prepared*: the first view
made read-execute and read back, the debugger asked, the second view made
of what it prepared, both read back and found the same pages, the debugger
sent away, and then the block. A `brk` nobody answers kills the process,
so one function executes one (`throughDebugger`), and it reads the
process's flags itself, first: nothing is executed unless `CS_DEBUGGED` is
among them and the kernel does not say the debugger has gone. `CS_DEBUGGED`
is a latch nothing clears, so with TXM the wait goes on while a debugger
that attached is not attached now, and a second one that comes is asked.
What cannot be ruled out is said where it is: a debugger that leaves
between the question and the breakpoint, and one that is attached and is
not the one whose script answers (Xcode's own stops there).

Every step is said before it is taken, a line a step
(`ios32: JIT: ...`), and the state with every signal it was read from is
one line (`ios32: JIT on this device: ...`; [debugging.md](debugging.md)).
In a build with the JIT the log is a file from before main
(`logFromTheStart`, a constructor that opens the file and no more), so the
line before a step that killed the process is in it.

And it is in it with a debugger attached, which is when those lines are
said. `NSLog` writes a line to stderr -- the file -- only while no debugger
is attached: for a traced process CoreFoundation leaves stderr to the
system's log, which copies its lines there only where the environment asks
(`OS_ACTIVITY_DT_MODE`, which Xcode sets, or `CFLOG_FORCE_STDERR`). A
phone's log of a run launched under StikDebug began at the test block for
that reason: it is the first line said after the debugger was sent away.
So a build with the JIT has an `NSLog` of its own
(`core/host/log_under_debugger.h`, included by the runtime
under `IOS32_JIT`), which the linker binds the executable's calls to in
place of Foundation's -- the runtime's, the bridges', a guest's -- and the
launcher's Swift a function of the same name that hands its line to the
same place (`ios32/JitLog.swift`, whole under `#if IOS32_JIT`). It says
the line to the system's log through Foundation's `NSLogv`, and where
stderr is the log's file, a debugger is attached now (`P_TRACED`) and
neither variable is set, it writes the line to stderr itself in `NSLog`'s
form. The question is asked for every line, since a debugger comes and
goes; a line said in the instant one attaches or leaves can be written
twice or not at all. `build/log_under_debugger_check` holds it on the Mac,
whose CoreFoundation is the phone's in this: the same part in a process
that marks itself traced, beside `-foundation`, which is Foundation's
`NSLog` alone and leaves the line out. A build without the JIT has none of
it: the one debugger it meets is Xcode's.

The launcher's runtime answers the state as an object
(`+[Ios32Runtime jitState]`, `Ios32JitStateKind`, which is closed) and
posts `Ios32JitStateDidChangeNotification` on the main thread when the
waiting thread has said it changed. A launch reads it and maps nothing:
`chooseEngine` (`core/include/ios32/engine.h`) is handed what the launcher
asked for and a function that answers how the buffer is backed where the
state is ready and why not where it is not, and `IOS32_ENGINE` beats what
was asked -- but neither it nor the launcher can have a session in the JIT
where the state is anything but ready.

*The setting.* The launcher's model (`ios32/LauncherModel.swift`, over the
settings' own, `ios32/SettingsModel.swift`) has the
state as an enum of its own (`JitState`, made of the runtime's closed kind
by a switch with each case), publishes it, asks it as the launcher starts
-- which is what begins the wait on a device -- and takes the notification.
The engine a person chooses is `Engine`, JIT or Interpreter, JIT by
default; what a guest runs in is `effectiveEngine`, the JIT where the
setting says so and the state is ready, read at a launch and at no other
time. So a change of the setting, and a debugger attaching, are the next
launch's, and a guest that is running keeps its engine. What Settings show
is `JitState.row`, one of three: the segmented picker for ready; the same
picker for waiting, held at Interpreter -- the engine every launch runs in
until then -- and greyed (`JitState.Row.choosable`), which can be changed
when the notification comes, with nothing relaunched; and nothing for not
built, never and failed, so that a build without the JIT has the screen it
had. `JitState` is in a file of its own (`ios32/JitState.swift`) that needs
nothing but Foundation, so a check compiles it by itself and asks it.

*The button.* Under the waiting picker a build with the JIT has a button,
Open StikDebug, which opens StikDebug with its own request:
`stikdebug://enable-jit?bundle-id=<this bundle>&pid=<this process>`, and
`&script-name=universal.js` where the debugger is to prepare the code
buffer. Where it is, is one function, `JitState.enablerURL(installed:...)`:
an address for a JIT waiting for a debugger to come, where the system says
StikDebug can be opened (`canOpenURL`, asked as the launcher starts and
each time it comes to the front), and nil -- no button -- for everything
else: ready by whatever means, a debugger attached and the buffer being
made, never, failed, not built, StikDebug not installed. What a wait is
for is the runtime's to say, with the state (`JitWants`: a debugger, a
debugger that prepares, or nothing; closed, like the kind), which is how
the script is named only with TXM and the button goes while the buffer is
made. Pressing it asks the system for time first
(`beginBackgroundTask`), because the next step is the wait's thread
seeing the debugger while StikDebug is in front.

*Nothing of it in the build without the JIT.* Everything that names
StikDebug is the build with the JIT's alone: the function and the model's
half are under `#if IOS32_JIT`; the rows are a view in a file whole under
it (`ios32/JitWaitingRows.swift`), the button and its footer with them;
their words are a string catalog of their own, `ios32/JIT.xcstrings`,
which a build without the JIT excludes (`EXCLUDED_SOURCE_FILE_NAMES` is
`$(IOS32_JIT_NOT_BUILT_$(IOS32_JIT))`); and `LSApplicationQueriesSchemes`,
without which `canOpenURL` answers no, is in `ios32/Info-JIT.plist`, which
is `Info.plist` with that one key more and is the target's Info.plist
where the number is 1 (`INFOPLIST_FILE` is
`$(IOS32_JIT_INFOPLIST_$(IOS32_JIT))`: the target generates its Info.plist
merged with a file, and an `INFOPLIST_KEY_` setting is not honoured for
this key -- tried, and the product had none). A built app is read for it,
every file of the bundle: the name in no case and no encoding without the
JIT. The saved number of the setting is the one it had while its other
case was the recompiler, and keeps its meaning (0 the fast engine, 1
everything interpreted), so nothing is migrated; the recompiler's case is
gone from the app, and the recompiler itself is the harness's as before.

No suite here touches a device, so the phone is played
(`tools/jit_state_check.cpp`, built by `make` as `build/jit_state_check`):
`jit_probe.c` as the app compiles it with the JIT and the real code
buffer, with the process's flags and its debugger what a scenario says,
and a handler of SIGTRAP -- which is what a `brk` nobody answers raises on
the Mac -- for the debugger's script. The handler checks that the
instruction it was stopped at is `brk #0xf00d`, reads x16, x0 and x1 there,
answers in x0 and steps over it. Twelve scenarios: this Mac; a simulator;
a copy without `get-task-allow`; no debugger coming; one attaching with no
TXM; with TXM, one attaching and staying, the process launched under one,
one that went before it was asked, one that went and another that came,
one that prepares nothing, one that answers another address, and a kernel
that will not say whether one is attached. And the file's own shape,
compiled for both iOS SDKs: a build with the JIT has one `brk`, in that
function, reached from the two that prepare and detach; a build without
has none, and no undefined symbol either.

What a phone's first log is to settle: whether "26 or later" is the right
test for TXM (the monitor's word is read and logged and decides nothing
yet; `IOS32_JIT_TXM=0|1` says it over the test); whether the second view
is to be made after the debugger prepared the first (so it is) or before
(`IOS32_JIT_PREPARE_VIEWS=first`); whether 128 MB is prepared in one call,
how long that takes and what it charges the process (each is in the line
after the breakpoint; `IOS32_JIT_CODE_MEMORY_BYTES` asks for less); and
whether the process runs while the debugger's app attaches.

**The boundary.** Rust is a library that C++ calls. Its C ABI is the
`#[unsafe(no_mangle)] pub extern "C" fn`s of `ios32-core`, every one named
`ios32_`, and the headers in `core/include/ios32/rust/` declare them by hand,
one header a part; a check holds the two lists to each other by name, and
`ios32_rust_abi_version()` against `IOS32_RUST_ABI_VERSION` says whether a
library and its headers are of one ABI (`m32run --rust` prints both). A
status or a kind crosses as the number its header gives it and is a `#[repr]`
enum on the Rust side of the call, made there of the part's own types; each
number is held by a const assert beside the enum, a static_assert in the C++
that reads the header's name, and a check that reads both lists. Inside the
workspace a refusal is an error type of the crate's, which implements
`Display` and `std::error::Error`: the Mach-O reader's still tells a refusal
the C++ made too (`Refused`) from one of its own (`Guarded`). No
panic crosses: the release profile aborts on one, and clippy refuses every
crate of the workspace an index, a slice, an unwrap, an expect, a `panic!`
or an `unreachable!` outside its tests. No C++ or Objective-C
exception unwinds through a Rust frame either, so a callback handed to Rust
catches what it throws. Rust keeps no global state that changes and reads no
environment; what it needs it is handed. `unsafe` is for the boundary itself
and the low layer of guest memory, each block with the reason it is sound
beside it.

**One side.** While a part was moving its C++ stayed beside the Rust, and a
variable, `IOS32_RUST_CORE`, said which answered: Rust for every part unless
it was `0` or a list without the part's name. It was read once, as the
process started (`core/src/rust_switch.cpp`), and asked at the door of a part
-- once per archive, texture, program or guest window, never per
instruction. A part's differential ran both sides on the same input and
compared every byte of what they answered. The parts were `unzip`, `pvrtc`,
`glsl`, `macho`, `memory`, `interpreter`, `lower` and, in `build/m32run-jit` alone
then, `jit`.

None of that is in the tree. The C++ of each part was deleted a part at a
time, each deletion held by the part's frozen record (below), and the switch
went last: there is no `rust_switch.cpp`, nothing reads the variable, and
`m32run --rust` prints the library's ABI version beside its headers' and
nothing else. A check or a tool that ran twice, once a side, runs once.

The last commit with both sides is the tag `cxx-last` (f0839d4b). A fault
that is suspected of being the Rust's and not the format's is put to the C++
there: `git worktree add ../ios32-cxx cxx-last`, `make` in it, and the same
input under `IOS32_RUST_CORE=0` -- the live differentials (`--unzip-diff`,
`--glsl-diff`, `--macho-diff`, `--guest-memory-diff`, `--lower-diff runs|image`,
`--loop-diff`, `pvrtc_check diff`, the two JITs of `--jit-diff`) are all in
that tree, with the notes that say how each is read. It answers for the
inputs of its day; an input made since is the Rust's alone, held by the
reference where there is one (`tools/m32/` for the lowering and the image)
and by the record for the rest.

The C++ interpreter went later than the rest, and `cxx-last` is not its last
commit. The last commit that has `execute()` is the parent of the one that
deleted `core/src/interp/execute.cpp`, which `git log --diff-filter=D
--format=%h -1 -- core/src/interp/execute.cpp` names. In that tree `m32run
--interpreter-diff` is the live differential -- two interpreters, the C++ and the
Rust, compared after every instruction -- and `record` after a mode's
arguments makes the interpreter's record; a fault suspected of being the
Rust interpreter's is put to `execute()` there (`--interpreter-diff record HEX
PC` for one record, `lockstep IMAGE` for a function, `m32run IMAGE
--cxx-execute ...` for a whole run).

**Frozen answers.** A differential needs both sides, and the C++ of a part
that has moved is to be deleted. Before it is, what the part's differential
asks is written down with what was answered, while the two agree: a text file
a part under `tests/frozen/`, in the shape of `tests/vfp_oracle.txt` -- lines
`NAME COUNT DIGEST`, a chunk of cases, how many they are and a 64-bit digest
of every answer, or `NAME COUNT INPUT-DIGEST ANSWER-DIGEST` where the mode
makes its inputs itself, so that a generator that changed reads as "the input
moved" and never as a wrong answer. No output is stored whole; a chunk is
small enough that the mode's `list NAME` prints its cases. The mode that ran
both sides has three forms, by the one side there is:
`record` prints the lines, a path holds the run to the lines of its prefix
in that file -- status 1 and the name of each line that is not the record's,
that the record has and the run did not make, or the other way about -- and
`list`. The reading and the holding are `core/host/frozen.h`.
`tools/frozen.py` is the table of them: `python3 tools/frozen.py hold [PART]`
holds every run of a part, `record PART` makes its file again, with the
commit, the compilers and each command in lines that begin `#`, which no
hold reads. An input that is not in the repository -- a staged app's binary
or image -- is named in a line by its SHA-256 and by nothing else; a hold
skips the ones a tree does not have and says how many, and making the record
again keeps their lines; an input the suite makes is named in the record by
a `# input` line and made again for every run. The lines over staged inputs
are not the tree's either: an app a person has is theirs, and so is what was
answered of it. They are the private overlay's (`tools/fixtures.py`), in
`frozen/` under the tree's file's name -- `private/frozen/lower.txt` beside
`tests/frozen/lower.txt` -- and the tree's record says so in a line of its
own. A run's lines are all in one of the two, since a line over a staged
input is named by the input's SHA-256 from the mode's prefix on, and each run
is held to the file its lines are in: a mode is given that file as it is
given any record, and `core/host/frozen.h` reads one file a hold. A tree
without the overlay's record holds the tree's lines and says that it skipped
the rest; `record` writes the overlay's where there is one, or where there
are staged inputs to make it of; `print --overlay PART` prints it. A hold of
the overlay's lines needs the apps, and is the local tier's alone. While a part had two sides
the suite held its record with each -- that both passed is what said a record
was both sides'. It holds each part once now, makes the record again twice
and compares it with the tree's,
holds a record with a digit changed and a line renamed to see each refused
by name, and spoils an answer on the way to see the hold fail
(`frozen_record_holds` in `tests/harness.py`, and a check a part). The
interpreter's record is the one that is not made again
(`tests/frozen/interpreter.txt`, below). The other parts' records are the one
side's own answers, which that side can print whenever it is asked; the
interpreter's is what `execute()` answered, made while the Rust agreed with
every answer, and `execute()` is deleted. `python3 tools/frozen.py record
interpreter` and `m32run --interpreter-diff ... record` each say so, with the commit
that could, and the suite holds that they do in place of making it twice.
`tests/vfp_oracle.txt`, `tests/neon_oracle.txt` and the memory watch's
record, which are records of the same kind kept outside `tests/frozen/`, are
held and not made again either. `tests/integer_oracle.txt` is the one record
of that kind that is the Rust interpreter's own answers -- the integer forms a
block JIT makes by hand, written down after `execute()` was gone -- and
`m32run --interpreter-diff integer record` prints it again where its cases
change. `tests/neon_edges_oracle.txt` is another: the edges of the NEON forms
unit 7j of the JIT's speed made the host's own instructions in the interpreter
and a block's -- a rounding's half and either side of it for each amount, a
saturation's two ends either side of where the shift puts them, every lane a
multiply by one lane takes, the registers shared every way, a transfer across
the page the window begins -- written down from the interpreter as it was
before any of those arms changed (b82843b2's, a lane at a time), and printed
again by `m32run --interpreter-diff neon-edges record` only where its cases
change.

A record is re-recorded with `python3 tools/frozen.py record PART` -- but the
interpreter's, which cannot be -- and only for one of two reasons: its inputs moved (a generator grew a form, a shader
source changed), or an answer was wrong and is fixed.

The rule for a record that has to change -- a fault both sides shared is
fixed, a generator grows a form -- is this: the commit that records it again changes no
source, and its diff of the frozen file is read line by line against the
change that moved the answers. A line that moved and that the change does
not explain is a regression. The C++ answers only for what was recorded on
the day; for a new input there is no second opinion once it is gone, except
by building the last commit that had it, which the tag `cxx-last` names. What
a record depends on besides
the part is in its lines' first digest where there is one: gen's and
fields' and words' lines move when `guest_encoder.cpp` or a generator's
stream does, the GLSL lines when a fixed-function or GLKit shader source
does, and those lines then say "the input moved".

| part | record | made and held by |
|---|---|---|
| PVRTC | `tests/frozen/pvrtc.txt` | `build/pvrtc_check frozen record \| FILE \| list NAME`: the levels, refusals and lengths `diff` put through two decoders; `--tamper answer\|input` in front spoils one case in a hundred |
| guest window | `tests/frozen/guest_memory.txt` | `m32run --guest-memory-fuzz 400 0x6D656D2D66757A7A record \| FILE \| list NAME`: the fuzzer's kinds of sequence made to one window, a line a sequence; `--tamper map\|close\|prot` in front spoils the window after each sequence's first commit and says which kind of answer moved. A trace's recorded answers (`--guest-memory-diff`) are a record already |
| .ipa reader | `tests/frozen/unzip.txt` | `m32run --unzip-frozen tests/frozen/unzip record \| FILE \| list NAME`: the four archives there, each whole and damaged 274 ways from a seed, a line sixteen copies, with what `--unzip-diff` wrote down of each; `--tamper tree\|bar\|result` in front spoils what is written down of each. `--unzip-frozen ARCHIVE record` is one archive's line, by its SHA-256 |
| JIT | `tests/frozen/jit.txt` | `m32run-jit --jit-diff cases record \| FILE \| list NAME`, and the same after `gen 200000 1`, `fields 200000 1` and `words IMAGE`: the emitter's blocks, a line a case, 64 runs, 256 runs, 4,096 starts. `m32run-jit IMAGE --classes 0 --mix FILE --jit-diff all --frozen record \| FILE \| list NAME`: the JIT's runs, a line 8 functions of the profile (the mix's, `--mix`) and 64 of the table (`mix` holds the profile's lines alone). `--mutate KIND` and `--tamper word`, or `reg\|memory\|stat` for the runs, spoil the JIT as they spoiled the second of two. The image's lines are by its SHA-256, and IMAGE is the image the record names (`make recorded-image`, below the table) |
| GLSL translator | `tests/frozen/glsl.txt` | `m32run --glsl-frozen SET record \| RECORD \| list NAME` for `ff`, `glk` and `tests/shaders`: the translator's answers, 64 pairs a line; `--glsl-frozen --fuzz 24 SET ...` for those and `tests/shaders/edge`: 24 mutants of each pair that is mutated. `--tamper` in front changes one field of each answer and counts, a field at a time, whether the answer's line changed. The edge pairs' own answers stay in `tests/shaders/edge/expected.tsv`; the shaders the checks write and a guest's corpus directory are not recorded |
| Mach-O reader | `tests/frozen/macho.txt` | `m32run --macho-frozen FILE record \| RECORD \| list NAME`: the reader's fields, three tables and the launcher's questions for a binary, a line each, or the sentence it was refused or guarded with; `--macho-frozen fuzz FILE ...`: the damaged copies `--macho-fuzz` made, 64 of a kind a line. Over the binaries the image checks make and every staged executable, by SHA-256; `--tamper field\|table\|launcher` in front spoils one reading in three. What `--load-diff` and the image built both ways held is held by the refusals the checks spell out, by the Python converter and by the images' manifest, and has no record of its own |
| lowering | `tests/frozen/lower.txt` | `m32run --lower-diff gen 60000 7 record \| RECORD \| list NAME`, and the same after `words 60000 7`: the one lowering's records, 1,024 runs a line. `--lower-diff frozen-image FILE record \| RECORD \| list NAME`: what it builds of a binary -- the map's span, its four bitmaps, what the walk counted, the records, the pc map, a line each -- over the binaries the image checks make and every staged executable, by SHA-256. `--mutate KIND` and `--tamper` in front. `runs` had no record (gen and words between them show every fault it showed) and went with the C++ lowering; `decode` has none, and loses neither of its sides |

| interpreter | `tests/frozen/interpreter.txt` | Held, and not made again. `m32run --interpreter-diff gen 150000 3 RECORD \| list NAME`, and the same after `gen 500000 7` and `gen 500000 99`: a thousand records a line against three register files each, the scratch block each seed leaves, and a line (`told`) for what a memory watch was told of every run that did not fault. `--interpreter-diff corpus IMAGE ...`: every distinct record of the staged image, a thousand a line against eight register files. `--interpreter-diff lockstep BINARY ...`: every function of the binary that image is staged from (the Makefile's `APP`) through one engine's loop, eight a line, and the writable regions at the end. `--null-page` in front of gen and corpus, and `--watched` in front of lockstep, are records of their own (`interpreter/null-page/`, `interpreter/watched/lockstep/`). The record was made of `execute()`'s answers with both engines running, at the last commit that had `execute()`; `record` is refused now, with that said. A hold runs the Rust and the host's three records. lockstep's own lines are held six ways: the Rust loop, checked and (`--plain`) as an app runs it, the loop the debug facilities have (`--instrumented`) by either step, and `--null-page` in each loop. lockstep again at 600,000 steps a function (`interpreter/lockstep-600000-1/`), and of the four Mach-O binaries in `tests/frozen/interpreter/` each function to its end, two of them from twelve seeds (`interpreter/lockstep-3000000-SEED/`, the binaries named in `# input` lines). `--mutate KIND` and `--tamper reg\|flag\|next\|memory\|told` in front. corpus's lines are by an image's SHA-256 and lockstep's by the binary's: corpus is a census of lowered records, held over the image the record names (`make recorded-image`, below the table) whatever the lowering is now, and lockstep, which builds its image itself, is held over the lowering of the day. `vfp` and `neon` are held to `tests/vfp_oracle.txt` and `tests/neon_oracle.txt`, which are `execute()`'s answers too and are not made again either |

**The image the records name.** The interpreter's corpus lines, the JIT's
words and runs and the memory watch's record are named by the SHA-256 of one
image: the staged binary as the `tools/m32` of 59c74bf4 lowered it (lowering
revision 12; the commit the interpreter's record was made at, which
`tools/frozen.py` names as `RECORDED_LOWERING`). `make recorded-image`, which
`make apps` runs, makes it again from the staged binary with that commit's
lowering, byte for byte, as `build/frozen/recorded.i32`, and the holds and the
checks run those lines over it and not over the staged image: a change to the
lowering moves the staged image and its SHA-256, and the interpreter's lines
cannot be made again over another one, `execute()` being deleted. The
interpreter and the JIT read an image of an earlier revision as they read the
staged one -- an opcode is appended and never renumbers the ones before it,
and a field's new meaning is a value no earlier record holds -- so the record
holds what it held when the lowering was revision 12. A clone without that
commit makes no such image, says so, and the checks that need it skip.

The corpus drivers under `tools/compat/` take `--record FILE` and `--hold
FILE` for the same purpose over a corpus of archives: a line an archive,
named by the archive's SHA-256, written to a file that is not in the
repository (`build/compat/frozen/`) and held to on a later pass
(`tools/compat/frozen_corpus.py`).

**The OpenAL mixer.** `rust/crates/ios32-almix` mixes every playing source of
the AVAudioEngine OpenAL backend into the output inside each render cycle, as
Apple's OpenAL does: `core/src/al_engine.mm` decides what each call answers and
what each source sounds like, and tells the mixer through
`core/include/ios32/rust/almix.h`; one AVAudioSourceNode's render block calls
`ios32_almix_render` on the output unit's thread. Two handles, the API side's and
the render side's; the render side allocates, frees, locks and waits for
nothing, the commands crossing in a ring and what each voice says coming back
under a sequence count, and what the render side may read freed on the API
side only once it says it is done (see [audio.md](audio.md), "How the engine
makes it heard", and the crate's `lib.rs`). No dependency: std and
`core::arch::aarch64` (the resampler is NEON); its benchmark declares
Accelerate's vDSP by hand to measure it against the crate's own loops, which
won, so the library itself does not use it. The crate denies `unsafe` but in
the modules that need it, each saying why: the state both sides share and the
owners of what the API side lends the render side (`shared`), the rings'
slots, a voice reading what it was lent, NEON and the floating-point mode; and
`Api::start`, `Api::queue` and `Api::release_sound` are `unsafe` to call, their
caller promising that the sounds they name outlive every render and pump that
may read them, and giving each back as the box it was made in.

**PVRTC.** `rust/crates/ios32-pvrtc` decodes the textures Metal will not make
(see [graphics.md](graphics.md)); it has no dependency and no `unsafe`. What
GL hands over, a format's number and two signed sizes, is made into a `Level`
or refused at the door; past it the format is an enum that says its depth and
whether it keeps alpha, and a side is an unsigned power of two.
`core/include/ios32/pvrtc_decode.h` is still what an upload includes: inline,
it makes the checks before it allocates and calls `ios32_pvrtc_decode`, and
that is all it is. The C++ decoder the Rust was written from stood in that
header as `pvrtc_cxx::` while the part moved and is deleted; `pvrtc_check
diff`, which ran every power-of-two shape up to 1024 a side through both in
all four formats, and what both must refuse, went with it, and so did `bench`.
`pvrtc_check frozen` is `diff`'s cases held to `tests/frozen/pvrtc.txt` by the
one decoder (see "Frozen answers" above), `frozen -` answers levels on stdin
with a count and two digests, and `tools/compat/pvrtc_corpus_diff.py` feeds
that the textures of a corpus of archives. Besides the record, the GPU is a
second opinion that stays: `pvrtc_check metal` holds every square level to
Metal's own PVRTC.

**The .ipa reader.** `rust/crates/ios32-unzip` takes the `.app` out of an
`.ipa`: the zip container read by hand as the C++ reader that was
`core/src/unzip.cpp` read it, record for record, inflate through miniz_oxide
and CRC-32 through crc32fast. `core/include/ios32/rust/unzip.h` tells what an
extraction promises, and `ios32_unzip_extract` is what an install calls, once
an archive: it answers the whole result (`Ios32UnzipResult`: the status, the
detail, the bundle's name and the members installed damaged or left out as
shadowed, each text with a NUL after it), which the caller reads and frees
(`ios32_unzip_result_free`); `ios32_unzip_status_name` is a status's short
name. What CoreFoundation answers -- a name in Unicode's composed form, the
same folded for a volume that ignores case, the executable an Info.plist
names -- the reader asks CoreFoundation itself (`src/foundation.rs`), with
the functions and arguments the C++ door used to answer its callbacks with;
it is asked only of an archive with a damaged member or two spellings of one
path. A refusal's OS error is strerror's words after the detail, the sentence
the C++ reader said, put there in `rust/crates/ios32-core/src/unzip.rs`; they
are read through `strerror_r` into a buffer of the call's own
(`src/strerror.rs`, which the image build's words of a failed write are read
through too), since `strerror` may answer one that a call on another thread
writes.
Nothing is called back but the caller's progress. The C++ door
(`ios32::extractAppFromIpa` in `core/src/unzip.cpp`, `ios32/unzip.h`), which
answered the four callbacks of `Ios32UnzipHost` and made the result into
`std::string`s, is deleted: an archive cost one call into the library and,
for a damaged one, a call back for each name compared, and costs the one call
now. A tool that links the library for another part links CoreFoundation with
it (`RUST_FRAMEWORKS` in the Makefile), the library being one object. Inside
the crate an extraction is a `Result`: the bundle's name and the two lists,
or a `Refusal`, an enum with a variant for each thing that refuses and what
it has to say. The status's number and the errno are made of that in
`ios32-core` and nowhere in the reader. A read of the archive that runs past
its end is the archive's damage, `IOS32_UNZIP_CORRUPT`; one the file system
refuses keeps its errno, where it was read as damage too and the errno
dropped: of the central directory, or of no room for it, it is
`IOS32_UNZIP_NOT_A_ZIP` with the errno's words, as a file that cannot be
opened is, and of a member's bytes "could not read" and the member,
`IOS32_UNZIP_WRITE_FAILED`, whose words are everything else the file system
refused. No status's number changed.

Inflate writes into a room that is not a ring -- a window of 32 KiB and
256 KiB above it, moved down when it fills -- so that miniz_oxide checks a
distance against what has been written and refuses one too far back where
zlib refused it. A stream that is whole decodes to the bytes zlib made of
it, one cut short yields every byte its input decides, and one that is wrong
stops where zlib stopped, with one exception that
`Scratch::copy` in `rust/crates/ios32-unzip/src/member.rs` lists in full: a
dynamic block whose header zlib refused and miniz_oxide takes (a
literal/length code with no end-of-block symbol, or a code of one symbol
that zlib did not allow). There the reader's file begins with what the C++
reader left and goes on; the member is damaged either way unless what it
decodes to has the length and CRC-32 its directory entry promised.

`m32run --unzip-diff <ipa>...` held the two to each other while there were
two: an archive was extracted by one, the result, every call of the progress
bar and every path of the tree (kind, mode, length, SHA-256 or link target)
were written down, the tree was removed and the other did the same.
`m32run --unzip-frozen` is the one reader held to a record of what both
wrote down, `tests/frozen/unzip.txt`, over the archives in
`tests/frozen/unzip` and their damaged copies (see "Frozen answers"); the
archive of that one exception is not among them, and what the reader keeps
of it is spelled out in a check. `tools/compat/unzip_corpus_diff.py` runs
`--unzip-frozen` over a corpus of archives, a tree on the disk at a time,
writing a line an archive or holding a pass to the lines of an earlier one,
and can be stopped and started again. Python's `zipfile` is a second opinion
that stays: the suite compares what an install leaves with what it reads.

**GLSL.** `rust/crates/ios32-glsl` is the GLSL ES 1.00 to MSL translator (see
[graphics.md](graphics.md#glsl-es-to-metal)): the C++ translator that stood
in `core/src/glsl_msl.cpp` written again by hand, to the same MSL byte for
byte, the same reflection and the same words for every refusal. The C++ is
deleted, and that file is the door. A source and a name are bytes there, never a
`str` -- a shader is whatever the guest gave `glShaderSource` -- and the C
library's classes of character are the "C" locale's. The three thread-local
variables the C++ kept the structs of the shader in are a value handed to
whoever spells a type; the crate has no dependency and no `unsafe`, and
clippy refuses it an index, an unwrap or a panic, since the library aborts on
one. It is laid out by what a translation does and not as the C++ file is:
`usage.rs` finds what of its globals a stage reads, `flatten.rs` spreads the
struct uniforms and the sampler arrays into what a buffer and a binding hold,
`link.rs` puts what the two shaders declare together as one program's,
`reflect.rs` numbers the attributes and lays the uniforms out, and
`declare.rs`, `functions.rs` and `entry.rs` write the program's three parts.
A stage is a `Stage` and never a bool, with a `PerStage<T>` of what there is
one of for each; what a declaration may not have is an `Option`; a uniform is
a `UniformKind`, a value in the buffer or a sampler at a slot; and a program
is its MSL or the words of its refusal, a `Result`, beside a `Reflection`
that is as far as the translation got. A statement and an expression are
enums, each kind holding what it is made of, with the operators enums of
their own; whatever walks a tree goes down it through one match that names
every kind, and the emitter's matches name every kind too, so that a kind
nothing writes does not build, where the C++ had a sentence for one after
its switch. A type is a `Type`, one of the language's or one of the stage's
structs, whose word, Metal spelling and layout one `impl` answers, where it
was a string looked up in four lists; and a parameter that is `out` or
`inout` is passed by reference by its `Passing`, not by a `&` in front of
its type's name. The preprocessor reads a line that begins with `#` once,
into a `Directive`; keeps the conditionals a line is inside as a stack of
groups, each with whether it is taken and whether an arm of it has been,
where there were two stacks of bools; and evaluates an `#if` with a cursor
over the expression its macros came to. A constant integer expression -- an
array's size, which the parser counts as it reads it, and a sampler array's
subscript, folded from the tree -- is one arithmetic (`fold.rs`) counted in
either of the two ways the C++'s two folders counted, a 32-bit int with a
number as `atoi` reads it and a 64-bit one with a number only where it is
digits, kept apart as two `Count`s: the record's answers are those two
countings.
Since the C++ went, forms the language has and both refused are taken: a struct
or an array inside an array of structs, a struct or an array uniform read
whole, an array of bool vectors, a sampler array indexed by a loop's counter,
a struct declared where its variable is, a `const int` that is a sum (see
[graphics.md](graphics.md#uniforms)).
The C structs' flags, their -1 and
their two texts are made from those in `rust/crates/ios32-core/src/glsl.rs`
and nowhere else. `ios32_glsl_translate` returns a program the library owns,
the fields of `GlslProgram` in its order with a length beside each text and
array, and `ios32_glsl_program_free` takes it back
(`core/include/ios32/rust/glsl.h`).
`ios32::glslTranslate` is still what a link calls: it hands the sources over
and copies what Rust answered into the `GlslProgram` its callers know. Seven
things were changed in both translators while there were two, and are the
record's answers: a
source that ends inside a `precision` statement is refused, where the C++
went round for good looking for the `;`; an array of more than 65536
elements is refused wherever each element would be written out -- a sampler
array, an array varying at the stage boundary, the zeros of a file-scope
array -- where the C++ wrote until the memory was gone; an array of fewer
than one element is refused where it is declared, as GLSL ES 1.00 has it
(4.1.9: a size is a constant integral expression greater than zero), where
`uniform vec4 u[1-2];` was 4294967280 bytes of uniform and the one after it
was laid over the one before; uniforms that come to more bytes than 32
bits count are refused, where four gigabytes of them came to none; a
source nested more than 128 deep is refused, where both had run out of stack and
the process ended (see [graphics.md](graphics.md#how-deep-a-shader-may-nest));
the index a struct uniform's member is read through once the struct is
spread, `light[0].m` as `light__m[0]`, is an index as the parser makes one,
where the C++'s had an empty text and a constant both stages declared with
the two spellings was written twice; and an `#if` or `#elif` whose
expression begins with the letters `elif` is read whole, where both had taken
them off and `#if elifant` was `#if ant`.
One limit was Rust's
alone: a macro expansion past 16 MiB is refused as `std::bad_alloc`, which is
what the C++ said when it ran out. It is what the substitutions of a source
make in all -- every level of a macro inside another and every pass of an
`#if` counted -- and is asked before each piece is put on, so that no buffer
grows past it; asked of a line once the line was made, a line that named a
macro of a megabyte forty times was forty megabytes first, and each
substitution inside another held what it had made beside what every one it
was inside had made so far.

`m32run --glsl-diff` was the differential: a pair through `glsl_cxx::` and
`glsl_rust::`, and everything a caller can read compared -- `ok`, the
refusal's words, the MSL byte for byte, every field of the reflection. What
both answered is on record, and two arms of `m32run` read the same sets with
the one translator (`core/host/m32run/glsl_diff.cpp`). A set is `ff` (the
pair behind each of the 4096 fixed-function variant words), `glk` (GLKit's
3625 programs) or a directory: `*.glslpair` files, as `IOS32_GLSL_CORPUS`
writes a session's links and `m32run --ffshaders` the variants, and
`*_vs.glsl` by `*_fs.glsl`. `--fuzz N` adds N mutants of each pair from a
generator seeded by the pair's own bytes: a token gone, doubled, moved or
swapped, a directive or a group put in, a line gone, the source cut short,
carriage returns for line feeds, a byte that is no part of the language.

- `m32run --glsl-frozen [--fuzz N] SET record | RECORD | list NAME` puts one
  set's pairs, or their mutants, through the translator and holds the answers
  to `tests/frozen/glsl.txt` (see "Frozen answers"). `--tamper` in front
  changes one field of each answer and counts, a field at a time, whether the
  line of the answer changed with it, which is how the digest is shown to
  leave no field out.
- `m32run --glsl-say [--fuzz N] [--kinds] [--lines] SET...` translates and
  counts: how many pairs of each set translate, how many mutants, and with
  `--kinds` the refusals met by their words; `--lines` prints a line a pair
  with all that was answered for it. It holds nothing.

`tests/shaders/edge` is 164 pairs made to reach each thing the translator
does and each of its refusals -- all but one, which nothing can reach -- with
what was answered for each in `expected.tsv`, a row a pair, as both
translators answered when the Rust was written from the C++ (the last fifteen,
GL_EXT_shader_texture_lod's level and gradient forms, gl_LastFragData and its
three refusals, dFdy's sign, gl_InstanceIDEXT and its refusal, and the matrix
attributes, their places and the two refusals of what does not fit, as the one
answered when they came; 021-builtins as it was answered once dFdy took its
target's sign; and 002-bound-collision and 003-attribute-unread once Metal took
what they came to); the suite holds
`--glsl-say --lines` to that table, and the crate's own tests hold the Rust
to it with overflow checks on. `tools/compat/glsl_corpus_scan.py` gathers the
shader files of a corpus of archives into a directory those arms read, and
with `--record` or `--hold` writes or holds a line an archive. The last times
of the two, by the last binary that had both, on a busy host: 483 us a pair
in C++ and 364 in Rust over the 4,940 pairs of the generated sets and
`tests/shaders`, and 90 against 25 over the edge pairs and their mutants.

**Mach-O.** `rust/crates/ios32-macho` reads the binary an image is built
from: the slice of a universal binary (armv7s, then armv7, then armv6, passing
over one that cannot be read or is still encrypted), the load commands, the
symbol tables, the function starts from each of their four sources, the
data-in-code table, and on request the rebases, the exports and the binds --
from the opcode streams of `LC_DYLD_INFO`, or from the indirect symbols, the
external relocations and the symbol table of an image that predates them,
prebinding included. It is the C++ reader that stood in
`core/src/lower/macho.cpp` written again, as lenient where that one learned to
be and with the same sentence for every binary it refuses; names are borrowed
from the file, and the crate has no dependency and no `unsafe`. The C++ reader
is deleted: that file is now the copying of the Rust reader's view into
`lower::MachO` and nothing else.

`lower::MachO` is still what the image build and the disassembly read. Its
constructor fills the same fields from the view `ios32_macho_open` and
`ios32_macho_view` give (`core/include/ios32/rust/macho.h`); `rebases()`,
`exports()`, `binds()` and `prebindingFixes()` ask the handle, which every
copy of the object shares and the last frees. `segment`, `section`,
`sectionData`, `stubSections` and `read` are C++ over the same bytes.

A view or a table says `IOS32_MACHO_REFUSED` with the sentence the C++ threw,
or `IOS32_MACHO_GUARDED` with one of this reader's own, for the inputs the C++
answered by running out of memory or of stack: a universal binary inside its
own slice, an opcode stream that names more addresses than the file has bytes,
an export trie that points at a node twice or names more than it could hold.
No linker wrote any of those. One more thing is done differently and comes to
the same answer: a load command of no size, which the C++ read again for
every command the header says is left, is read once.

**The image build is one call.** The converter the app runs is
`ios32_image_build` (`core/include/ios32/rust/image.h`,
`rust/crates/ios32-core/src/build.rs`): the binary parsed, refused if still
encrypted, its slice said where it is not the one expected, its code mapped and
lowered, its stand-ins found by the lists `ios32-image` keeps
(`STANDIN_NAMES`, `STANDIN_CODES`, held to `kStandinNames` and `kStandinCodes`
of `ios32/standins.h` by a test), and the tables laid out, written to a file or
handed back. The C++ that drove it (`core/src/lower/image.cpp`, with the doors
of `ios32/lower.h`) is deleted: it called into the library for every string
it put in the table, every bind's library name, the slots, the span and the
stand-ins, and copied every field of the binary out of the reader's view
through `lower::MachO` first; a conversion is one call now, and its progress
the only call back. The launcher's questions of an app's binary are called
directly too: `ios32_image_header_is_of`, `ios32_image_prebinding_fixes_for`
and `ios32_image_substitution_count_for` (`UINT32_MAX` for a binary that does
not parse, which the launcher takes as no reason to convert again, where the
C++ threw). `lower::MachO` (`core/src/lower/macho.cpp`) is no longer in the
app: it is the C++ view of the reader that m32run's Mach-O and lowering
differentials digest, and m32run alone links it. What the build makes is the
C++'s byte for byte: the old m32run and the new built the same image, said the
same and exited the same of 225 binaries -- the image checks' own, the
interpreter's recorded Mach-Os and 125 damaged copies of the thin ones -- and
`tools/frozen.py hold lower macho` holds. Two binaries it built from are
refused since, neither of which a linker writes: one whose zero-fill
`__mod_init_func` is larger than the file, of which it made a table at the
size the section's header said, up to four gigabytes, before reading a word;
and one whose image would not fit in four gigabytes, where the 32-bit offsets
of its tables wrapped round and a table was written over another.

**The image.** `rust/crates/ios32-image` is what writing an `.i32` image and
opening one do to bytes alone (`core/include/ios32/rust/image.h`). Of the
writer, the build (`rust/crates/ios32-core/src/build.rs`): the string table, whose order is part of
the format; which bind slots the image answers itself (`localDefinitions`); a
library's name; where a slot lies in the payloads; the stand-ins a binary is
eligible for, by name and by the FNV-1a hash of a function's bytes, with the
lists of `ios32/standins.h` handed in; the span of its segments; and the three
questions the launcher asks of a binary it has converted --
`substitutionCountFor`, `prebindingFixesFor` and `imageHeaderIsOf` -- which
open the file in Rust and copy no field out. Of the reader,
`core/src/image.cpp`: what an image is asked before anything reads it, and
the bit a record that says the next one follows it in the guest's address
space. Each is reached from the C++ function that was there, which is now
the call and nothing else: the version each kept for `IOS32_RUST_CORE=0`,
under the `macho` part of the switch, is deleted with the C++ reader. The
layout of the file, the mapping, `ImageRoom` and the `Loader` are C++; the
compressed form a device keeps an image in is the crate's
([image-format.md](image-format.md), "The packed form"); the code map and the
lowering are the part `lower`'s.

The crate has its own copy of the format's numbers -- `kImageVersion`,
`kLoweringRevision`, the sizes of the records -- which a check holds to
`image.h` and `ios32_image_format()` hands back for `m32run --image-format`
to print beside the C++'s. A record of the code is not its own:
`rust/crates/ios32-ir` has the sixteen bytes as one type (`Record`, read out of
an image's bytes by `Record::from_bytes`), the flags as a type with a name a
bit (`Flags`), the opcode as an enum held to
`core/include/ios32/ir_opcodes.def`, the one file that says what the opcodes are,
and the question the linear bits ask of a record, `Record::interworks`, which
is `recordInterworks` of `ir.h` as a match that names every opcode. The
interpreter's loop reads a record through the same crate.

The check of an image refuses three things the C++ of `Image::open` did not:
an export or a rebase table that runs past the end of the file, a segment
whose payload is not all there, and a string table whose last string does not
end. The C++ opened such an image and read past its end; the builder writes
none, so they are met only in a file cut short or damaged after it was
written.

What holds the reader is on record. While there were two readers, arms of
`m32run` (`core/host/m32run/probe_machodiff.cpp`) set the switch's bit for the
part one way and then the other inside one process: `--macho-diff FILE...`
read each binary through `lower::MachO` both ways and compared every field,
the private ones too, the rebases, the exports, the binds, the prebinding
count, and what the launcher's three questions answer; `--macho-fuzz FILE...`
damaged each binary a few thousand ways, the same ways every run, and put
each copy through the same comparison -- cut at every load command and table,
one bit flipped, a count or an offset made enormous or nought, an opcode
stream begun with a repeat of 2^40, and universal binaries whose slices
overlap or hold their own container; and `--load-diff IMAGE...` opened each
image both ways and compared what `Image::open` said and the linear bits.
What is left:

- `--macho-frozen [fuzz] FILE record | RECORD | list NAME` is the first two
  asked of the one reader, with its answers as the lines of
  `tests/frozen/macho.txt` (see "Frozen answers"). A hold says what the
  reader made of the binary in a line -- the slice, the counts, or the
  sentence it was refused or guarded with -- and, of damaged copies, how many
  each guard took. `tools/compat/macho_corpus_diff.py` puts the binaries of a
  corpus of archives to it -- each app's executable, its `Frameworks/*.dylib`
  and its frameworks' executables -- an app at a time, written under TMPDIR
  and deleted before the next, and writes a line an archive or holds a pass
  to an earlier one's.
- `--image-open IMAGE...` says what `Image::open` says of each image: its
  records and how many of them are linear, or its refusal. The refusals are
  spelled out in a check, sentence by sentence.
- `--image-pack IMAGE PACKED` and `--image-unpack PACKED IMAGE` make the form a
  device keeps an image in, and undo it; `--image-expanded PACKED FILE` says
  what became of the file a packed image was expanded into.
- `--image-format` prints the format's numbers as the library has them beside
  the C++'s.

An image's bytes have a second opinion that stays: the Python converter
builds the same file by another hand, the suite compares the two byte for
byte, and the images' manifest fingerprints every staged app's image.
The last times of the two readers, by the last binary that had both, on a
busy host: a 1.5 MB executable opened in 1.04 ms by the C++ and 1.06 by the
Rust, its three tables read in 1.14 and 0.73, the launcher's questions in 2.30
and 0.75; a 6 MB image opened in 2.1 and 2.4.

**The guest window's ledger.** `rust/crates/ios32-guest-memory` keeps the books of the
guest's address space (see [Guest memory](#guest-memory)): the regions
`mapRange` was asked for, the three tables of spans made from them -- all of
the regions, the readable ones, the writable ones -- each built to one side
and published whole, the bitmap of pages a guest has closed, the protections a
commit applies, and the questions bridge code asks before it follows a guest
pointer. It has no dependency, and outside its tests nothing in it indexes,
unwraps or panics. A guest address there is a `GuestAddr`, a number with no
way to a pointer but `GuestWindow::host`, which moves the reservation's base
and turns no integer into a pointer. A protection is a `Prot`, the three bits
by name and every other bit kept as asked, and the ledger's own calls take
both types; the end of a run is an `Option`, None for an address in no run,
which the number the C ABI answers cannot tell from the last address there is.

`ios32::GuestMemory` is still what everything calls, and still makes every
call of the system itself -- the reservation, `mprotect`, the blanking of a
reset, `vm_remap`: the crate calls nothing. Its first member is an
`Ios32GuestWindow` (`core/include/ios32/rust/guest_memory.h`), a `#[repr(C)]` struct
the two languages share by value with the base at offset nought, so
`read`/`write`/`host` and the interpreter's loads and stores are the
instructions they were: one add to a word loaded from the object's own
address. Beside it is an `Ios32GuestMemoryBook`, the ledger, and a mutex held around
every call that takes one; the questions take the window alone and no lock,
from any thread. The ledger is made when a window reserves its space and
freed when it gives the space up, and it is the only one: the C++ ledger it
was written from -- `mem_cxx::Ledger`, what `GuestMemory` was -- stood beside
it while the part moved, for a window reserved with the part off, and is
deleted. A window the library will make no ledger for is not reserved. The
ABI's version did not go up: the part added functions and changed none, and a
library without them does not link.

What a commit applies is worked out there from the regions' edges, where the
C++ kept an entry for every page of every region and sorted them into a map:
the same `mprotect` calls, in microseconds where a session's arenas took ten
milliseconds. `isWritable` is a search of the writable regions' table where
the C++ walked the list of regions with no lock.

What holds the ledger is on record, and two arms of `m32run` hold it to that
(`core/host/m32run/probe_guest_memory_diff.cpp`). `IOS32_GUEST_MEMORY_TRACE=<file>` writes every
change made to every window of a process, in order, with whether it was made,
and a sample of what the windows answered (see [debugging.md](debugging.md)).
`m32run --guest-memory-diff TRACE...` keeps a window for each one in the file, does to
it what the file says was done, and holds it to the file: whether each change
is made or refused as recorded, and what the file says was asked, asked again
after the same number of changes and answered the same. `--tamper answer`
changes one recorded answer on the way, and the status is 1 because the
comparison sees it. `m32run --guest-memory-fuzz N SEED record | FILE | list NAME`
makes N sequences of changes of its own -- regions that overlap, touch, nest,
have no size or no access or run past the top; pages closed and opened at
edges, twice, not whole; ranges opened unlisted, shared, given fresh pages;
resets that keep a range and that keep none; the space given up and reserved
again -- to one window, and digests after every change whether it succeeded
and with what sentence, the regions, the committed bytes, the count of closed
pages, and `isMapped`, `isWritable`, `regionEnd`, `isClosed` and `readable` of
0, 1, 4 and 8 bytes, a host page and a megabyte, at every edge a change has
named and at every region's, a byte and a page either side, and at addresses
drawn from a seed; after each commit, the protection of every host page of
the window as `mach_vm_region` reports it. Those are the lines of
`tests/frozen/guest_memory.txt` (see "Frozen answers"), written while two windows, one
with each ledger, were put through the same sequences and compared in all of
that. `--tamper map|close|prot` in front spoils the window after each
sequence's first commit -- a region nobody mapped, a page nobody closed, a
page's protection changed behind the ledger -- and says which kind of answer
moved for it, asked at the same addresses a moment before: the first two move
the lists, the questions and the kernel's account, and the third the kernel's
account alone. The suite traces the arms it already runs for what they do to
guest memory and puts each trace to `--guest-memory-diff`, with a session that resets,
written by hand: only the app resets a window.

`m32run --guest-memory-bench` times the ledger's questions and a session's changes
(see [debugging.md](debugging.md)). Timed against the C++ ledger turn and
turn about while there were two, the quickest of nine runs of each by the
last binary that had both, on a host busy with other work: `isMapped`,
`regionEnd` and `readable` 4.9 to 5.6 ns against 6.2 to 7.0 with no page
closed and 5.6 to 9.4 against 7.1 to 12.8 with three closed, `isWritable` 8
to 10 ns against 24 to 26, a session's twenty regions mapped in 48 us against
278, and the commit after them in 12 us against 9.7 ms.

**What the ledger gets wrong.** The Rust ledger answers as the C++ did where
the C++ was wrong, so that a difference between them was always a mistake in
the move; these are known, are in the record's answers, and are each to be
put right in a change of its own, which records `tests/frozen/guest_memory.txt` again:

- `closePages` tells the host before it marks the pages, so a reader on
  another thread can be told a page may be read after it has stopped being
  readable, and a commit opens a closed page for a moment before it closes it
  again.
- `reset` withdraws the readable table before it blanks and nothing else:
  `isMapped`, `isWritable` and `regionEnd` go on answering for pages that are
  being taken away. And if the first blanking fails it returns with the
  readable table still withdrawn.
- `reset` does not look at the range it is asked to keep. One that is not
  whole host pages loses the start of its first page and leaves everything
  above it mapped and listed by nobody; one that runs past the top is listed
  past the top, and the commit after it protects pages that are not the
  window's. The app keeps the guest heap, which is neither.
- `readable(offset, n)` adds the two without looking: an `n` near 2^64 wraps
  to a small end and is taken for a read that fits.
- `mapRange` lists a region before it opens its pages and leaves it listed if
  the host refuses.
- `regionEnd`, with pages closed far apart inside one span, reads every word
  of the bitmap between the lowest and the highest.
- A second `reserve` with no `release` between leaks the first reservation.
- A load or a store of several bytes at the very top of the space runs up to
  seven bytes past the reservation: nothing is reserved after it.

**The interpreter's state.** The interpreter moves in slices, and what moved
first is nothing that runs: the state the two sides will share.
`core/include/ios32/rust/interpreter.h` declares it in C -- `Ios32Cpu`, the 432
bytes that `CpuState` and `RecompilerCpu` already were, and `Ios32Interpreter`, which is
that register file followed by what the loop keeps beside it: the window's
base, the image the last fetch landed in (`code`, `pcmap`, `linear`, the map's
base and counts, the slide), the range of the stub sections, the step and
fusion counters, where and why it last stopped, the instruction set the last
branch named, the two classifications the compiled-entry gate reads, and
pointers to the memory watch, the null-page switch, the function TPIDRURO
asks and the C++ a run calls back into. `ios32::Interpreter` begins with exactly those members in exactly
that order -- `cpu_` is at offset nought, and `cpu()` and every other user of
the class are as they were -- so a pointer to an interpreter is a pointer to
the `Ios32Interpreter` the Rust loop is handed, and a trap, an import answered in
the loop and a callback into the guest cross the boundary without a byte
being copied. `rust/crates/ios32-interpreter` has the same structs
(`src/state.rs`); the record and the opcodes are `rust/crates/ios32-ir`'s
(`src/record.rs`, and `src/opcodes.rs`, an enum held to
`core/include/ios32/ir_opcodes.def` by a constant that walks the file as the
crate is compiled).

**One layout.** Nothing compiles the two sides together, and until the C++
interpreter was deleted what stood between a program and a library of
another layout was a question asked as the process started: where the
library said other sizes, every record went to `execute()` instead. There is
nothing to go to now, so a mismatch is made impossible to build. The layout
is said once, in numbers: `core/include/ios32/rust/interpreter_layout.def`, a line
a struct's size (`IOS32_LAYOUT_SIZE(Ios32Interpreter, 800)`) and a line a field's
offset and size (`IOS32_LAYOUT_FIELD(Ios32Interpreter, base, 432, 8)`), for every
field of the six structs the two sides share -- the register file, the
state, what a JIT's slices over the state came to, the callbacks, a
stand-in and the differential's check. `interpreter.h` includes the
list under macros that make each line a `static_assert` on the header's own
struct, so every C++ file that sees the header is compiled against it. The
crate reads the same file as text while it is compiled
(`rust/crates/ios32-interpreter/src/layout.rs`) and holds it, line for line and
in order, to a table made of `size_of` and `offset_of` over its structs; a
pattern that names every field of each struct is what makes the table miss
none. A struct changed on one side alone does not compile on that side, and
the list changed to match does not compile on the other: a tree that builds
is one layout, and the library built from it is that layout's.
`Interpreter`'s constructor holds its own members to the header's struct, a
`static_assert` a member, as before.

What compiling cannot see is a library from another tree linked into this
program, and that is refused as the process starts: a static initialiser
asks the library what it was built with (`ios32_interpreter_format`) and, where a
size or an offset is not this program's, prints one sentence that names both
layouts and the first thing apart (`Interpreter::layoutRefusal`) and aborts.
`m32run --interpreter-format` prints every size and offset as the library answers
it beside the header's, and `--interpreter-format refusal ROW=VALUE` the sentence
for the library with one of those made another number.

**The interpreter's loop.** `rust/crates/ios32-interpreter` has the loop for the
integer instructions, the scalar floating point and NEON: what
`Interpreter::runLoop<false>` was, and the C++ interpreter's `execute()`,
written again over that state (`src/run.rs`; `src/execute.rs`, which is `execute`, an
arm an opcode, and a module an instruction family that the arms call:
`integer.rs`, `multiply.rs`, `transfer.rs`, `branch.rs`, `vfp.rs`,
`neon.rs`) -- the same fetch, a
pointer that walks the records while the image's table says the next record
is the next instruction; the same fusion of a compare with the conditional
branch after it; data processing with every shifter form and the carry a
rotated constant leaves, the multiplies, saturation and packing, the bit
fields and extensions, loads and stores, the block moves, the exclusive
pairs, branches and interworking, each writing what the C++ wrote in the
order it wrote it. It is the only loop a slice with no debug facility armed
runs in: the plain C++ loop it was written from -- `runLoop` with neither
template parameter set -- stood beside it behind the part `interpreter` and is
deleted (the tag `cxx-last` has it).

The loop is one source, `walk`, and has three entries, told apart by a const
parameter that is settled where each is compiled. `run_loop` is the whole
of it, and is what `ios32_interpreter_run` was and is. `arrive` is one
arrival and no record: it answers the record the pc has landed on -- a
`Place`: the record, its number in the cached image, its address -- and what
the arrival charged the slice, or the stop it came to. `walk_line` is the
straight line from a place, for so many instructions or until the pc leaves
the line, a compare answered with its branch counting two as it does in a
run. A `Place` can also be read as the records the loop would fall through
from it (`Place::line`), and `Interpreter::names`, `names_by_value` and
`names_if_none_did` are the three ways a record and the loop leave the
instruction set for the next arrival, by what they are. The two parts are
for an engine that runs a straight line some other way than a record at a
time, and the block JIT is the one there is (below); nothing the app or
`m32run` links calls them, and the library they link holds none of their
code. A part that ends short of a stop says so through a pointer that a run
is handed and writes nothing to, which is what leaves a run's own code as
it was: `ios32_interpreter_run`, compared in the library as words and
relocations, is the same before the parts and after.

No record a guest ran went through the C++ `execute()` by the time it was
deleted. It used to run three kinds: every record of a slice with a debug facility armed
(`runLoop<true>`: a trace, a watch, the opcode count, the profile, and the
window of the profile a long call arms by itself, which real sessions run);
the records the Rust loop handed back; and `stepOne`, which compiled code
falls back on. Each is a step of the Rust's now. `ios32_interpreter_step` runs
one record against the state at a pc -- `execute` and nothing of the loop --
and `Interpreter::stepGuest` (`core/src/interpreter/run.cpp`) is the call, put in
line where `execute()` was: in the loop of the facilities, in `stepRecord`
and in `stepOne`. What a step answers besides "it ran" is one function's,
`stepLeft`: a fault is landed on the pad that is armed, as `runRust` lands
one (and with no pad armed -- a probe stepping a record by itself -- is a
stop, `MemoryFault`, where a fault in the C++ took the process); the fault a
guest asked for of a null-page load likewise, with the address the Rust
said; a stop is returned with its reason; and the three records that are
the host's go to `hostRecord`, which is UDF's and BKPT's stop and
`supervisorCall`, the kernel's answers to the few traps a guest makes
inline, which was the SVC case of `execute()`'s switch; the two are a part
of their own (`core/src/interpreter/host_record.cpp`).

So the loop of the facilities is C++ still, and none of the interpreting in
it is: it is the fetch, the fusion of a compare with its branch
(`condHolds`), the arrivals, and the facilities themselves, which read the
registers after a record as they always did. While a memory watch is armed
the step is the observing one (`ios32_interpreter_step_checked`), which tells the
watch of each store before it makes it -- `IOS32_MWATCH`'s lines, by
`detail::reportWrite` as before -- and the plain one otherwise, asked a
record. A call into the library a record costs the loop of the facilities
more than `execute()` inlined did; what that comes to is under "The
facilities' loop, timed" below.

**The facilities' loop, timed.** A record in that loop is a call into the
library where it was `execute()` put in line, and what that costs was
measured against the commit before the series that made it so, on a host
that was not quiet (load 7 to 10), so in host instructions retired
(`/usr/bin/time -l`, the arm's work done many times less the arm with it done
once) as well as in time by turns, six rounds. Under `IOS32_PC_PROFILE`, which
counts every instruction, a function of scalar doubles (`--bench ADDR`)
runs 186 host instructions a guest instruction for 168, an integer one 181
for 165, and `--bench-mix` 266 for 248: 7 to 11% more, and 13 to 21% in the
best times (2,084 ms for 1,718 on the doubles). That is what a run under a
trace, a watch or `IOS32_PC_PROFILE` pays. The window of the profile a long call
arms by itself was a sixteenth of a period then (it is a two hundred and
fifty-sixth now), and there it did not show: the same function with the profile armed and a window a period runs 110 host
instructions a guest instruction for 111, because the plain loop -- fifteen
sixteenths of it -- lost thirteen tests of a flag from its float arms in the
same series (85 for 88 on that function, 165 for 168 on `--bench-mix`) and
that is more than the window gained. `stepOne` was some twenty-four host
instructions more an instruction then: a function the block JIT interprets
71% of (`m32run-jit --bench-jit ADDR`) was 9% slower through the JIT, and
one it compiles whole was as it was. Nothing was slower where no facility is
armed: an import's call was 1% fewer host instructions, and the sends
(`--sendwalks`) were inside their own spread from run to run.

Sixteen of `stepOne`'s twenty-four were not the step. The window's base, the
table of callbacks and `IOS32_FPWATCH`'s flag were put into the state before
every step, by `stepOne`, by `stepRecord` and at the top of the loop of the
facilities, and none of the three changes while an interpreter lives. They
are set when the interpreter is made, and a step sets nothing up: `stepOne`
is twenty-nine host instructions around the call into the library for
forty-five. Counted over 40,000 calls of that function less one, both
engines of `--bench-jit` together, a call is 81,841 host instructions for the
85,076 it was with `execute()` still in the tree: 0.4% from the test of which
interpreter to use, which went with `execute()`, and 2.7% from the three
stores. A function the JIT compiles whole is 141,587 for 141,941, which is
the spread of the count from one run to the next.

`execute()` itself stayed a stage longer, for one caller: `m32run
--interpreter-diff` told its first interpreter to run its records through it
(`setCxxExecute`, `stepRecordCxx`), so that the differential had a C++
interpreter to hold the Rust to. It is deleted, with everything only it
used -- the shifter and the second operand (`shiftValue`, `operand2`), the
loads and stores (`memoryOp`), the block moves (`multiOp`), the scalar
floating point (`fpOp`, `fpScalar` and the forms the switch answered),
NEON's door and the lane arithmetic behind it (`neonOp`, `neonOpAll`;
`core/src/interp/execute.cpp`, `neon_op.cpp`, `neon_helpers.cpp` and the tail
of `interpreter.cpp`) -- and with the door and the switch. A record no lowering
makes, which `execute()` ran and no guest has, is a stop the Rust gives. What
`execute()` answered is on record, and the Rust is held to that ("The
interpreter's differential" below); a library built for another layout,
which used to make every interpreter one that ran its records through
`execute()`, cannot be built into the program at all ("One layout" above).
Where the paragraphs below set the Rust loop against "the C++ loop", that
is the plain one, and the figures are from while it stood: `m32run
--loop-diff`, which took them, went with it.

The loop steps to the next record without a fetch wherever the image's table
says the next record is the next instruction, and that rests on the table
never saying so after a record that may change the instruction set
(`Record::interworks`). The checked instantiation says so where it steps: a
`debug_assert!` that whatever set a branch has named is the set the record
stepped from is in. A release build has no such assertion, so what runs it is
the crate's own tests (`src/run.rs`), which drive the loop over records made
for them with callbacks of their own -- a straight line walked to the end of
a slice, a branch off it and the host's stop handed back, one step's answer,
and a table that lies about a BX, which the assertion stops.

**The straight line, counted at its ends.** The loop kept its books a record
at a time: the slice's count and the state's `steps` each went up by one --
the second a load and a store of the state, which the next record's waited
on -- r15 was written twice, as the instruction reads it and then as the
address it went to, the image's table was read for the record's bit, and the
opcode's number was made an `Op` by comparisons that came out as three ranges.
None of that is read while the pc stays on the line, and the line is walked in
stretches now (`walk`). Where a stretch begins -- an arrival, or the end of
the last one -- `line_ahead` reads eight bytes of the table and answers how
far the line may be walked with nothing asked: up to the first record from
here the table does not say falls into the next, within the room the slice
has, and 56 records at most. Below that a record falls into the next with
neither count kept, nothing asked and r15 left for the next record to write;
each count is its base plus the number of the record the pc is on, and is
written where it is kept where the stretch ends and before anything is called
that could read it: the C++'s door for a record only the linear sweep vouched
for (with r15 put where the old loop left it), the host's record, and every
return. A compare answered with its branch goes on with the stretch where
both records are inside it. Where a stretch ends the loop is what it was, a
record at a time: the bit asked, the counts written, r15 written. `stop_pc`
is still written a record at a time, for whatever the C++ is asked while a
record runs. And `Op::from_u16` asks first whether the number is past the end
of the list: with that known, its comparison an opcode is one comparison,
where it had come out as three ranges and five comparisons on the way to
every record's dispatch.

Nothing that reads the state sees a difference: the counts, r15, `stop_pc`,
the fused pairs and the set named are what they were at every return and
every call out. A test walks a loop of 141 records -- a compare and a branch
not taken in it, and a branch back -- for every budget from 1 to 400, with
fusion and without, and holds the run to the same loop run a slice of one
record at a time, and the checked instantiation to the plain
(`a_long_line_is_walked_as_a_record_at_a_time_walks_it_for_every_budget`).
A walk of the line for an engine (`walk_line`) is not walked in stretches:
it is a record at a time as it was, with its counts kept the stretch's way,
because the JIT's loop has that walk in its words and a stretch made every
block the JIT arrives at or falls into four host instructions dearer
(`what_the_loop_costs_between_blocks_is_held`).

What it did to the time, on this Mac (Apple M3), the builds by turns, three
runs each, best guest instructions a second of the plain loop, and host
cycles a guest instruction (`/usr/bin/time -l` of a run less a run of one
call), the loop before it against this one: the staged image's integer DCT
235 to 290 M/s, 15.4 to 12.5 cycles; its criSvm_ExecuteMain (CRI's) 164 to
185; its render callback 162 to 182; its function of scalar doubles 221 to
263; `--bench-mix` 193 to 226; and a large Unity image's own code: a 4x4
matrix product 230 to 295, a hash 215 to 260, a loop over points in floats
with compares 248 to 314, a word copy unrolled four times 243 to 298 --
1.12 to 1.29 times. The host instructions a guest instruction fell by 6 to
9 (80 to 72 on the DCT), or not at all where the lines are short (114 on
criSvm_ExecuteMain, whose lines are 4.6 instructions long), and the cycles
by 10 to 21 %: what went was a load and a store of the state's count that
every record waited on, more than the instructions themselves.

Those figures are with every block a branch goes to begun on sixteen bytes
(`.cargo/config.toml`, `-align-all-nofallthru-blocks=4` for the 64-bit Arm
targets), and they are not without it. The same source laid out as the
compiler happened to was 2 to 21 % faster than the loop before it (267 on
the DCT, 169 on criSvm_ExecuteMain, 276 on the matrix product); another
build of it, whose source differed only in what is compiled for
`walk_line`, was 15 to 39 % faster (301, 191, 314), with the same instructions
retired to within two a guest instruction; aligned, the same source was 10 to
32 % faster (297, 183, 303), before `Op::from_u16` was made one comparison.
The loop before it is the same with the alignment or without (235, 164, 229).
An arm is reached by a jump and left by one, and the head of the next record's
is on the way back; where those begin decides the cycles by a tenth or more,
as was found of the spellings of the enums ("An opcode nobody runs does not
build", below).

**An arm's commonest form first.** A family's function reads the form of a
record from its flags every time: whether operand two is a register or the
constant, shifted or not, whether the flags are set, whether the constant is
an address the lowering resolved, whether rd is the pc; a load or store,
whether its offset is a register, taken away, written back. Most records are
in one form. Counted over `--bench-mix` (a measure-only build that tallied
every record the loop ran by its opcode and flags), 10.8 % of the records
are a MOV of a register with nothing else to it, 9.3 % an LDR at a constant
offset, 6.6 % an ADD of a constant and 4.3 % of a register, 3.9 % an STR at a
constant offset, 2.0 % a MOV of a constant, 1.9 % a SUB of a constant. So
`mov` (MOV and MVN), `add_sub` (for ADD and SUB) and `memory_op` (for LDR
and STR) decode that form first -- `Operand::of` and `word_offset`, which
answer the operand folded (rm's number or the constant) or the offset, or
nothing for any other form -- and answer it with an arm that is handed what
was decoded and reads nothing more of the record (`moved`, `summed`,
`load_word`, `store_word`); any other form is the function as it was. The
decoding is a function of the record alone and the arms are functions of
what it decoded, so that a cache of straight lines decoded ahead of time
could hold the same and call the same. The record's format, the image, the
lowering, the JIT and the C++ are as they were. A crate test steps twenty
thousand records of those opcodes and of their neighbours (ADC, RSB, CMP,
the narrower loads and stores and the pairs), every form and either
instruction set, with the forms decoded and with none decoded, in both
instantiations, and holds every register, the flags, the window, the answer
and the stop to be the same
(`a_form_decoded_first_is_what_the_record_answers_undecoded`).

What it was worth, by turns against the loop before it, four runs each, the
best: the staged image's criSvm_ExecuteMain 186.0 to 189.4 M guest
instructions a second, its render callback 183.7 to 187.1, `--bench-mix`
224.0 to 230.5, the Unity image's word copy 298.0 to 307.7 -- 2 to 3 % --
and the DCT 297.6 to 292.2 and the matrix product 295.8 to 295.3, level.
Built with the forms asked inside `execute`'s arms in place of the
families' functions, and for all ten loads and stores, it was the same within
the spread (2 to 4 % on the short lines); with CMP's two forms and the logical
four's as well, no better. A form tried first costs the records that are not
in it two or three instructions, and a build is the compiler's layout of the
whole loop: the derived counts a guest instruction (host instructions and
cycles of a run less a run of one call) moved by two to three host
instructions between builds of the same source made two ways, so it is the
time that decides here. The design study of threaded code reached the same
place from its model: arms split by form inside this loop are worth little
while the loop's own work a record stays, and are worth most as the decoder of
a cache of decoded stretches. That cache was built and measured on the phone,
and lost there by a fifth even with every stretch found in it -- the main
thread's stretches are five or six instructions and its cache ten megabytes --
so it is not in the tree.

Three more were built after it and are not kept, each by turns against it.
The four flag bytes read as one
word and gathered into a nibble by one multiplication, and written as one
word where all four or three are -- the layout as it is, every byte being 0
or 1 on both sides and in the JIT -- took a conditional record's test from
14 host instructions to 9 and the time nowhere: 0 to 2 % either way. A
MOVW and the MOVT after it into the same register answered in one dispatch
and counted as two, as a compare and its branch are, was 4 to 26 % slower
wherever the question was put: it is a question on the tail every arm
shares, where the opcode is no longer a constant, and the registers it took
sent others to the stack. And `next_pc` kept out of the frame -- it was
there because its address was handed to the C++'s door for the host's
records; handed a word of its own instead, the loop's stores to the stack
went from 31 to 5 -- was 1 to 3 % slower on seven of the nine functions.
Each of the three belongs to a loop that does not pay this one's toll a
record: inside a decoded stretch the flags can stay in a register, a pair
can be one item and the next item is known.

`execute` answers every record, and hands three to the host having changed
nothing: SVC, BKPT and UDF, the stops, whose reason, pc and report -- and for
an SVC the kernel's answer to the few traps a guest makes inline -- belong to
the loop that owns the bridge. The loop hands that one record to the host
(`rustHostOp`, `Interpreter::hostRecord`) over the same state and goes on or
stops as it is told. That door is what let the loop move a slice at a time, and it used to
take more: what the lowering could not name, TPIDRURO, a transpose of two
registers that overlap, a load from the null page, and every store while a
memory watch was armed. Each is the Rust's now.

- UNSUPPORTED, VFP_TODO and NEON_TODO are a stop the Rust gives, with the
  reason the C++ gave (`UnsupportedOp`, `SimdNotLowered`), the pc and the
  record, and so is a record whose opcode is no opcode. Nothing is changed
  but r15, which reads as the instruction read it, as the C++'s stop left it.
  The loop that owns the bridge asks of such a stop, and of UDF's and
  BKPT's, what an iPhone 5 raises there (`ObjCBridge::guestSignalOf`,
  `ios32_interpreter::signal::raised`, of the record and the instruction's
  word): SIGILL at UDF, CP15, VMRS of a register but FPSCR, what ARMv8 added
  and an encoding nothing names, SIGTRAP at BKPT and at the UDF of
  `__builtin_trap`, and nothing at an instruction the A6 runs and no arm
  here takes. A signal is the guest's handler's where it installed one, as
  a fault is; with none, the stop is the stop. VFP_TODO and NEON_TODO are
  asked of their word too: ARMv8's VSEL and VRINTR come out as VFP_TODO.
  Where the guest arrives at an encoding the decoder has no name for in code
  lowered on arrival (`lowerOnDemand`), that run is the one record the
  image's map makes of such an encoding -- UNSUPPORTED with no instruction's
  number -- where it was no record at all and a stop with no code; and a
  handler is entered, and its context's pc resumed, in the set the pointer's
  bit 0 and the context's CPSR name (`Interpreter::enterByPointer`).
- TPIDRURO is the base of the running context's TSD array, which only the
  bridge knows. The state is handed a pointer to the host's own pointer to
  the function that says (`tls_base`, `ios32_guest_tls_base`), and the Rust
  calls it; where no bridge has said, the register reads nought.
- TPIDRURW, the thread register user code may write (`mrc` and `mcr p15, 0,
  Rt, c13, c0, 2`: MRC_TPIDRURW and MCR_TPIDRURW), is a word of the register
  file's, `r[16]`, which no record names as a core register: a thread's own,
  nought where its register file began, as an iPhone 5 answers it
  ("The iPhone's answers"). A register file is made afresh for a call into
  the guest (`readyForAnotherCall`), so a callback starts with it nought.
- A load from the null page -- of any form, asked of the lowest address it
  reads before anything is read -- is the fault a device takes there and not
  a read of what the loader left: the address is put in `fault_addr`, and
  the run ends as a fault of the loop's own does (`IOS32_RUN_NULL_FAULT`),
  landed on the same pad. The switch it asks (`null_page_faults`,
  `setNullPageFaults`) is on for every guest; a harness turns it off.
- A store is told of before it is made by the instantiation that observes
  (`CHECK`, `src/check.rs`): written down for `--interpreter-diff`, and reported
  through `Ios32InterpreterHost::stored` where the memory watch covers the
  address it begins at, which is how `GuestMemory::write` asked. The report
  is `detail::reportWrite`, the watch's own, so `IOS32_MWATCH`'s line is the
  same line. The plain instantiation compiles no report; it makes no store
  while any watch is armed and hands such a record to the host, which runs
  it by the observing step: the one case besides the three stops.

A record no lowering makes -- an operand an encoding does not have -- is a
stop too (`Leave::Unmade`), as an unsupported one is: no guest runs one, and
what the C++ made of each was never an answer anybody chose.

**The stand-ins the loop is told of.** An arrival at a function the host
answers for itself is the host's, and the loop has to know where those are
to take every other arrival by itself. It was told of one address
(`host_pc`), which is enough for an image with one stand-in; an interpreter
with two was told of none, so its run was not a plain one: every arrival of
every slice went to `rustArrive` and `runLoop<false, true>` -- the way round
the paragraph below is about -- and, in a build with the JIT, no slice of
the session was handed to its JIT, which said nothing of it. An image can
have two: a phone ran such an image a whole session with the setting at JIT
and the JIT compiled no block.

The loop is told of all of them now. An interpreter keeps the stand-ins of
its images in the order of their addresses (`Interpreter::settleStandins`,
`core/src/interpreter.cpp`), and its shared state has the table
(`standins`, `standin_count`: `Ios32Standin`, an address and the stand-in's
number) and one word that says where the table lies, `standin_range`: the
first address in its low half and, in its high half, two more than the last
is past the first. `at_standin` (`rust/crates/ios32-interpreter/src/run.rs`)
asks `(pc - first) < span` of that word and reads the table only for a pc
inside the span, bit 0 of the pc set or not; `arriveAtImport` asks the same
of the same word (`Interpreter::atStandin`). A table with nothing in it has
a span of nought, which no pc is inside, and a table of one has that one
address in it: so a run's arrivals are plain whatever the number of
stand-ins, and whether a slice is the JIT's no longer depends on it.

The table, and the list of images a fetch outside the cached one walks, are
the session's and not made again for each interpreter: callGuest makes one
for every call into the guest, and each added every image again -- a vector
grown an image at a time, each image's stand-ins read out of guest memory,
sorted and told to the loop -- with 2.3 KB of opcode counts allocated and
zeroed beside them. The first interpreter of a loader makes them as before
and leaves a copy (`Interpreter::SessionCode`), kept by the loader's serial
as the stub tables are, and every later one of the loader's executable
points at that copy (`shareCode`); one that a harness gives a stand-in or an
image of its own takes a copy of its own first (`ownCode`), and the opcode
counts are made where they are asked for (`setOpCounts`). Everything else
an interpreter has -- registers, steps, its stop, its slice counts for the
JIT -- is still made with it. `m32run --bench-callback` prices a call: on
the host, making and dropping one went from 105 ns to 42 (170 to 42 with
three images), and a call into a guest function that answers at once from
202 ns to 135.

A sort the bridge answers with the guest's comparator -- qsort, qsort_r,
qsort_b, heapsort, mergesort, and bsearch -- makes one such call for every
comparison, and what it costs is mostly how many: a comparison through
callGuest was about four times what the comparator itself ran. So qsort
and its two kin are the quicksort of Bentley and McIlroy ("Engineering a
Sort Function", 1993; `core/include/ios32/guest_sort.h`), where they were a
heapsort, with the two guards a sort whose input the guest chooses needs:
the insertion pass after a partition that moved nothing gives up after n
moves, and the pivot it moved is put back at the boundary the partition
found; and past twice log2 n partitions a range is heapsorted. 1000 sorted
elements take 3004 comparisons where they took 17,583, 1000 random 9,985
where 16,858, and McIlroy's adversary 31,872 (100,853 without the depth
bound). heapsort is still a heapsort and mergesort still a binary insertion,
stable. Every comparison is between two elements where they lie in the
array -- the pivot is compared at the front -- because a comparator may
look at where its arguments are. Which of two equal elements comes first is
the algorithm's and has not been compared with the device's libc. A
comparator that an exception leaves through towards an outer @catch stops
the sort, and the sort's return lands it (`returnToGuest`).

And a comparison is one call of a `GuestCalls` (`core/include/ios32/objc_bridge.h`)
that the sort makes once, where it was a `callGuest` of its own: a call
slice, an `Interpreter`, the thread named as the one inside, the bridge's
section left for the guest run and taken back, the slot's bookkeeping --
about three quarters of what a comparison cost -- are made once for the
sort, and bsearch's probes are made the same way. callGuest is a
`GuestCalls` of one call. Each call still has everything a callGuest has:
the refusals asked again before it (the session shut down, the guest
dead, no session live), a stop it asked for and left standing put back
after it, and the one loop every call runs (`runGuestCall`) -- the budget
from the call's own first step, the slices and the turn offered at their
ends, a Mach stop parked at a slice's end, the session ending underneath
it. The interpreter is made ready for each call as a new one is
(`Interpreter::readyForAnotherCall`) and hands in what it counted of the
JIT's slices when it goes. Between two calls a slice's worth of short ones
is told to the stall watch and offers the turn, as the end of a slice
inside a call does. The section is the guest's to give up from the first
call to the last, so what the host does between two -- swapping elements
in guest memory -- touches nothing else of the bridge's, and mergesort
takes its heap cell before the calls and gives it back after. Between two
calls the caller's interpreter is the live one again (`current_`), as it
was between two callGuests, so a crash in the sort's own host code is
reported with the caller's frames. A call that does not return ends the
calls there with callGuest's epilogue and answer: a fault, an abandonment
or a refusal stops the sort with the reason, an exception on its way to an
outer @catch stops it -- told by that call having ended the calls, not by
the session's flag for a waiting exception, which another thread's raise
sets -- and is landed by its return. The epilogue is made by every user in
the open (`finish()`), because it runs guest code -- the render callbacks,
the thread pump -- and a throw out of a destructor is `std::terminate`; the
destructor makes it only for a user that left without, and not while an
exception is leaving. One thing is meant to differ: where a sort is made by
a thread in no other call, the thread pump, the commit of a transaction the
guest left open and the audio pump ran at the end of every comparison, and
they run once at the end of the sort -- with the audio pumped at every
slice's worth of comparisons as well, so a long sort on a guest thread of
its own does not hold the render callbacks off. On the host (`m32run --bench-sorts`) a comparison went from
about 250 ns to about 135, and the whole bench from 57.4 thousand million
instructions to 41.6 with the quicksort and 24.1 with this.

Making the interpreter for a call allocated, too: the builder of the stub
tables was handed to `Interpreter::cachedStubTables` as a `std::function`
whose lambda did not fit its small buffer, so every interpreter made
allocated a block and freed it, the cached tables notwithstanding -- and
where the allocator's free took its slow path for that block, a call into
the guest cost 15% more for reasons that had nothing to do with the call.
The tables are built by the interpreter that asks, inside the function:
`--bench-callback` makes and drops an interpreter in about 44 ns where it
took 66, and its million calls and million interpreters retire 3.17
thousand million instructions where they retired 3.94.

What an arrival anywhere else costs is what it cost. The one address was a
mask, a load, a compare and a branch; the span is a load of the one word, a
subtraction, a compare with its high half shifted down and a branch -- four
host instructions for four, read off the library's code. (Two words, a first
address and a span, are two loads: the fields are too far into the state
for a load of a pair.) Inside the span and off the table an arrival pays
for the table, a compare an entry up to its own address; an image has a
stand-in or two. `runRust` no longer works out, a run, whether there is
exactly one stand-in and which, and a run is that much shorter.

The other way to say it was a mark on the record at each stand-in's
address, read with the record's other marks when the loop lands on it, and
a record is writable where a session holds it -- the image is mapped
private, and the mark of a record nobody has verified is cleared in place.
It was not taken. A record's eight flags are all in use, and a bit of its
condition byte is read on the way to every instruction, by the interpreter
(`Cond::of`), by the emitter and by the recompiler's generator, each of
which would have to mask it; and a mark is the image's, where a stand-in
is an interpreter's: `IOS32_NO_STANDINS` turns them off for a process, a
harness gives one interpreter some and the next none
(`Interpreter::addStandin`), and a function that does not begin by pushing
is passed over when the interpreter is made, not when the image is built.

The table is one interpreter's and is not shared. An interpreter is made
over the images its loader has at that moment -- its constructor adds each,
with its stand-ins -- and runs on one thread at a time; the table is put in
order and told to the loop at the end of each `addImage`, before the
interpreter has run, and nothing writes it after. So no thread reads one
half made: the session's JIT is shared by its threads, and the table it
asks about is the one of the interpreter each slice is handed. A library
loaded later in a session is in the table of every interpreter made after
it -- each callback's, each new thread's -- which is how its records and
its stubs come to an interpreter too.

`m32run-jit IMAGE --classes 0 --jit-standins`
(`core/host/m32run/probe_jitstandins.cpp`) asks it of interpreters with
one, two and three stand-ins that are not neighbours -- the staged image's
own, one put at another function of the image, one at a function written
above the image, so that the whole image lies inside the span -- by the
interpreter and by a JIT: each of three calls and a branch that is no call
is answered by the stand-in; a function between two stand-ins runs as
before; a call that arrives on a record of the cached table is the host's
only because the loop was told so (with the table read one entry short,
that is the line that says NO); a function fallen into runs its own body;
and the JIT compiled blocks and ran its slices in them. With `plain` made
to depend on the number again, the lines of two and of three say the JIT
compiled no block.

**The stand-ins the loop answers.** Four of the five stand-ins need nothing
but the guest's registers and memory: the cascade's node walk
(`IcvEvalHidHaarClassifier`), the bilinear row resample
(`BilinearRowResample`), a culling test of a box against planes
(`IntersectAabbPlaneBounds`) and a hash table's lookup of an int key
(`DenseHashFindInt`). They are Rust, in the interpreter's crate
(`rust/crates/ios32-interpreter/src/standin.rs`), and the loop answers one
where it arrives at the function's entry: in `walk`, an arrival the loop
does not land on by itself (`plain_arrival` said no) and that is at a
stand-in of the table (`in_loop`) is answered there -- r0 the answer, the
pc back from lr, the set the branch named forgotten, neither classification
true, the slice charged as a compiled body is (`IOS32_CHARGE`, read by
`strtoull` as `kCompiledStepCharge` reads it) -- and the loop goes on to
the caller's next record with no call into the C++. Before, the loop
stopped there, `rustArrive` ran `runLoop<false, true>`'s arrival, the C++
ran the stand-in and handed the record at the return address back: on
`m32run-jit IMAGE --classes 0 --standin-loop`, which calls each function
from a guest loop, 200,001 arrivals were asked of the C++ for 200,000 calls
of the cascade and 20,001 for 20,000 rows, and now one each (the routine's
own first arrival). The JIT's arrivals are the loop's (`arrive`), so a
JIT's calls are answered the same way, with nothing of the JIT changed.

What is asked of the C++ still is what has to be. The inflating stand-in
returns a block of the guest's heap, which is the bridge's `GuestHeap`, so an
arrival at it is the host's as before, and `Interpreter::runStandin` runs it
(`stbiZlibDecodeStandin`, `core/src/standins.cpp`). A slice with a probe or a
gate asks the C++ of every arrival, and a call the host makes into the guest
(`Interpreter::call`) never passes the loop's arrival: for those the C++ asks
the same Rust through `ios32_standin_run`, handing it the process's memory
watch and its report, so a write the watch covers is told as
`GuestMemory::write` tells one. The checked instantiation
(`m32run --interpreter-diff`) leaves every stand-in to the C++ too. A
stand-in that declines -- a cascade whose code hashes to a build this side
has not read, a tree that does not end, a row that is no row -- writes
nothing and is answered by the guest's own function, by the C++'s arrival
as before. A guest access of a stand-in's is one of the loop's listed
accesses, so a wild pointer is a fault the loop returns, with the registers
untouched, landed as any of its faults is; asked from `Interpreter::call`,
where no pad is armed, it is the call's `MemoryFault` rather than a fault of
the process. Whether stand-ins are on (`IOS32_NO_STANDINS`), the heap the
session published, how many were registered and what each answered are one
copy, in Rust, read by the loop and by the C++ through
`ios32_standins_*` and `ios32_standin_calls`/`_bytes`.

The arithmetic is the guest's. The cascade is single precision with each
product rounded before the sum it goes into, as armv7's VMLA rounds; Rust
never contracts a multiply and an add into one, and the release library's
code for it has five `fmul`, two `fadd` and no fused instruction. The
resample is 32-bit wrapping and truncating, with a shift by a register taken
modulo 32 as the host's register shift and the C++ it was written from took
it. What the C++ answered is on record: `ios32-interpreter`'s
`standin_cases.txt` is the C++'s answers on 2,000 cascades and 500 rows a
xorshift makes, written by it in m32run on an image that has both before it
was deleted, and the crate's tests make the same inputs and hold the Rust
to them; and `--haar-diff` and `--resample-diff` hold it to the guest's own
machine code (20,000 and 4,000 cases, all identical). Asked directly, as the
differentials ask, the cascade costs what the C++'s did (0.67 ms for the
20,000) and the resample about 8% more (2.76 ms for the 4,000 against
2.56): each access is one listed instruction the compiler may not move or
merge. From the guest's loop, where the crossing is the cost, the cascade
went from 14.15 ms to 12.60 for 200,000 calls by the interpreter and from
11.13 to 7.79 by the JIT, and the rows from 25.34 to 24.41 and 25.10 to
24.22 (least of three, the old binary and the new by turns).

The plane test is the first stand-in that leaves more than r0 to answer
for. Its function does its singles with NEON on D registers, whose upper
lanes are whatever the registers held, borrows lr as a pointer into the
planes and leaves it there, and pushes two words; the stand-in leaves all
of it as the guest's code does -- r0, r1, r3, r12, lr, both sets of flags,
d0-d6 lane by lane, the two words -- and `--planes-diff` compares all of
it, not r0 alone. Because lr is
then not where the function returns to, an answered stand-in leaves the pc
at the return address -- lr as the call found it -- and the loop
(`walk`), the C++'s arrival and `Interpreter::call` return from the pc,
where they returned from lr; the inflating one, answered in C++, sets it
the same way.

The hash lookup is the first stand-in for a function that calls others,
and the first that writes below the stack. find calls find_position and
the iterator's advance with relative BLs, so the hash of find's own bytes
says where its callees are and not what they are: the first call at an
address hashes those two as well and keeps the verdict, as the cascade's
check does. And it is the first that may decline after looking: it makes
every read the three functions make before it writes anything, so a call
it could not answer to the word -- a read that faults or is in the null
page, where a guest with a handler of its own takes a fault on purpose; a
read or the iterator inside the stack words the call writes, which the
guest would read after writing; a walk that does not end -- is declined
with nothing written and the guest's own code runs it. `--hash-diff`
compares the whole window the cases live in, not the words the stand-in
says it writes, and holds a decline to those reasons.

**An import's call through the Rust loop.** A guest calls an import by
branching to its stub; the stub's pointer names a trap; the trap stops the
run, the bridge answers, and the run is entered again at the return address.
In the C++ loop the stub and the trap are two turns of the arrival at the top
of `runLoop`, inside the frame the loop already has. The Rust loop asks the
C++ for an arrival it does not take by itself (`rustArrive`), and that used
to be `runLoop<false, true>` whatever the arrival was: the whole arrival,
with the probes' line buffers, the stand-ins, the compiled-entry gate and
code lowered where the guest arrives, so a function entered with seven pairs
of registers saved, half a kilobyte of frame and a stack guard, to read one
pointer and return a stop. Now the two turns are functions of their own,
`takeStub` and `takeTrap` (`core/src/interpreter/run.cpp`), written once and put
in line where `runLoop` had them -- the C++ loop's machine code is what it
was, but for one `cbz` that is a `tbz` -- and `arriveAtImport` runs them for
the Rust loop without that frame, when the run's arrivals are plain
(`IOS32_INTERPRETER_PLAIN_ARRIVAL`: no probe and no gate; an arrival at a
stand-in's address is not one of its two turns). It is a prefix of
`runLoop`'s turns and decides nothing of its
own: what is neither a stub nor a trap, and what follows a trap the loop
answered, is `runLoop`'s as before. A run that begins on a stub or a trap
asks before the Rust loop is entered, and if the answer is the stop the loop
is not entered at all. And `runRust` no longer calls three functions to ask
which of two debugging switches is set (`floatFlags`, forty-three
instructions and two guard checks a run; in line now).

`m32run --bench-import` prices a trap by starting a run on it, so what it
says of the Rust loop is now mostly the last of those: by turns on a quiet
host, through each loop, `_pthread_self` 33 ns a call before and 29 after
against the C++ loop's 27, `_malloc` 49 to 50 and 46 against 44 to 45. What
a call from the middle of a run saves is the first two; what it still pays
over the C++ loop is `runRust`'s setting up of each run and the callback,
because the C++ loop is one function and this is two.

None of this is in the C++ loop's own path, and it cost the C++ loop 3% all
the same, on a function of scalar doubles (`--loop-diff ADDR`, the C++
loop's best 207 to 211 ms for 203 to 205), with one instruction of
`runLoop<false, false>` changed. The linker puts `runRust` before that
function; `runRust` had grown by 284 bytes; and the loop began 40 bytes
past a 64-byte boundary where it had begun 12 past one. `runLoop` is
declared `aligned(64)` now (`core/include/ios32/cpu.h`), so that where its
blocks fall in a cache line is its own and not its neighbour's, and with
that it is where it was: 203.6 ms for the base's 203.2 in one sitting, and
level or ahead on the two integer functions.

**The imports the loop answers itself.** An import's answer is in one of
two places, and which is decided by what the answer reads.

Where it reads nothing but the guest's registers and memory -- libm (the
single and double functions, `ldexp`, `modf`, `frexp`, the `lround` and
`lrint` families, `abs` and `div`), the OSAtomic family on words, bytes and doublewords with
`OSMemoryBarrier`, the C string functions that write or search (`strcpy`,
`strncpy`, `strcat`, `strncat` and their `_chk` spellings, `strchr`,
`strrchr`, `strstr`, `strcasecmp`, `strncasecmp`, `memchr`, the
`memset_pattern` family), the libgcc helpers the C++ loop's table lacked
(`___fixdfdi`, `___fixsfdi`, `___fixunssfdi`, `___floatdisf`,
`___floatundisf`, `___cmpdi2`, `___ucmpdi2`, `___divmodsi4`,
`___udivmodsi4`), libstdc++'s `std::string::compare` against a string and
against a C string, and `gettimeofday`, which reads the host's clock and
nothing of the bridge's -- the one body is Rust
(`rust/crates/ios32-interpreter/src/imports.rs`), with one table of the
names it answers, and `LibcBridge::call` has no arm for any of them. The
loop answers one where it arrives at it, at the door it calls for every
arrival it does not land on by itself: the host's table names the
library's arrival (`ios32_interpreter_arrive`, `run::arrive_answering_imports`)
and the shared state the C++'s own (`arrive_host`, `rustArrive`). An
arrival in a stub section or at a trap in a plain slice (`imports::in_loop`)
takes the stub as `takeStub` takes it -- the pointer read, ip set for the
two indirect forms, the set the pointer names -- from the interpreter's own
copy of its stub sections (`Ios32StubSection`, made with the C++'s
`StubTables`), and at the trap finds the import's kind in the table the
session's bridge handed the interpreter with the C++ loop's
(`Ios32ImportTable`, a byte an import, filled by
`ObjCBridge::classifyImports` asking the library of each name,
`ios32_import_kind`). The answer is made there, counted where `fastImport`
counts -- the traps owed to the bridge (`fast_traps`, which moved into the
shared state with `fast_answered`), the JIT's `imports_answered`,
`IOS32_SYMHIST`'s array -- the return made as the bridge makes it, and the
return address landed as the loop lands a record, with no call into the
C++; every other arrival goes on to `rustArrive` as before. It is at the
door and not a question in `walk`'s own words because the loop is inlined
in the JIT's: a second call in its arrival, cold and never made on the way
through it, was nine host instructions more on every block a JIT arrives at
(`what_the_loop_costs_between_blocks_is_held`). Every `kFastTrapRun`-th call
is the bridge's (`IOS32_FAST_TRAP_RUN`, held to the library's constant by
its test), so a guest that loops on `pow` still lets the pump in. The JIT's
arrivals are the loop's, so a JIT's calls are answered the same way;
nothing of the JIT changed. Every other way to one of these imports reaches
the same function: the C++ loop of the debug facilities, and an arrival the
Rust loop handed over, through `fastImport`, which asks `ios32_import_take`
for a kind the table names; and the bridge, for the call the loop leaves
it -- an interpreter's first, every `kFastTrapRun`-th, one declined, one
compiled code or a probe makes -- through `LibcBridge::call`, where
`entrySection` gives every such name `kEntryRust` and the call is
`ios32_import_answer`.

What the bridge answered is what the Rust answers, and the record says so.
libm's answers come from the host's own libm, the same functions called by
name, and nothing is fused; the four `lround` functions were the first
exception, because the C++ never called them -- clang made each the one
instruction (FCVTAS), which rounds half away, saturates and answers a NaN
with nought, where the library answers the most negative, and the Rust
makes the same.

The rest of the exceptions are an iPhone's: where the device's libm was
seen to answer otherwise than the host's at its edges, the Rust answers as
it did (`imports/libm.rs`; an iPhone 5 on iOS 9.0.2,
`tools/devprobe/cases/libc_math.m`, every function on 92 inputs, or 64
pairs, under FPSCR as a process starts with it and with FZ and DN clear).
`sin`, `tan`, `atan`, `atan2`, the base of `pow`, `ceil`, `atanf`, `cbrtf`,
`logf`, `log2f`, `log10f`, `frexp` and `frexpf` read a denormal as a nought
of its sign whatever FPSCR says, and `tanhf` answers plus nought for a
nought or a denormal of either sign; `asinf`, `modf` and `modff` answer a
denormal as it is where FZ would flush it, `fmin` and `fmax` answer the
operand they chose and not a flushed copy, and `ldexp` scales a denormal as
a number and makes nought of a denormal answer. `sin`, `cos` and `tan` of
an infinity are a quiet NaN of its sign; an invalid `fmod` is
0x7FFC000000000000; `powf` of a negative base to a power that is not whole
is the signalling NaN 0x7F8000FF; `lgamma(-0)` is minus infinity. `lrint`
and `llrint` round as FPSCR's mode says (FCVTNS, FCVTPS, FCVTMS or FCVTZS,
whose flags are ARM's), `lrint` saturated to 32 bits with a NaN the most
negative, and `lround` saturates to 32 bits too, where the 64-bit answer
was cut to its low word -- but answers nought for plus infinity and the
largest doubles, as the device did (1e300 is the most positive there);
`nearbyint` is `rint`, the inexact flag and all, as the device's is. And
`atanf`, `asinf`, `acosf`, `exp2f` and `coshf` are the host's double
rounded to a single, as the device's were on more of the inputs than the
host's singles -- `atanf` on all but two, `exp2f` on all, `coshf` on all but
one, and π and π/2, which the host's singles round toward nought, for
`asinf`, `acosf` and `atanf` -- and `atan2f` is so where an operand is a
nought, a denormal or an infinity, whose answers are those constants.
Twelve of these -- `nearbyint`, `lrint`, `llrint`, `frexp`, `frexpf`,
`cbrtf`, `tanhf`, `coshf`, `erf`, `log1p`, `lgamma`, `tgamma` -- were
generated bridges, which run under the host's FPCR, and
are answered here under the guest's mode now: under FZ the device's `erf`,
`log1p`, `lgamma` and `tgamma` flushed what the host's flushes under it.
Below the edges, the device's double `sin`, `cos`, `tan` and `atan` were
correctly rounded on every input but one of `sin`'s, and the host's are a
unit or two out on some (`tan` on 35 of 84, and on a third of random
inputs). Where FPSCR rounds to nearest the four are correctly rounded here
too (`imports/correctly_rounded.rs`): evaluated in double-double
arithmetic, quickly with the series' leading terms in double-doubles to
within some 2^-66 and, where that leaves the rounding open, again with
every term that matters to within some 2^-103, the argument reduced by
π/2 as Payne and Hanek reduce it, from 1280 bits of 2/π, and rounded where
the bound on the error says which double is nearer -- and the host's
answer kept where even the second cannot say, which no input of the
device's nor any of three million random ones held to MPFR's was; the
first settles all but some three in a thousand. That costs: a call is
some eight to thirty times the host's, a microsecond or so where the host's
libm takes some tens of nanoseconds. Under a directed rounding the host's
answer stands, as before. What is left
is the last bit of the other algorithms (the device's `sinf`, `cosf`,
`expf`, `logf`, `hypotf` are not correctly rounded, which the host's are),
`sin`'s one input the device did not round correctly, `tgamma`'s errors of
up to 550 units in the last place and `lgamma`'s of two, and `expm1` just
below the overflow threshold, which the device answered -1; `rust/crates/ios32-interpreter/src/libm_device.txt` is what the
device answered, and the crate's test lists each input still answered
otherwise. A guest string is bounded as `gview` bounded
it (the region it starts in, through the C++'s own `GuestMemory::regionEnd`
handed over as `Ios32Interpreter::region_end`, and 16 MB), a null or
unmapped one read as empty and one with no terminator in its region read
to the region's end; a write is made where `room` found room for it, and a
refusal is the bridge's, in its words (`Refusal::words`). In the loop a
refusal is a decline -- nothing written, and the bridge is asked, and
refuses -- and so is a write while a memory watch is armed, which the
bridge reports as `GuestMemory::write` reports one; and so is a doubleword
OSAtomic on a cell an exclusive pair cannot reach (four-aligned), which the
bridge reads and writes as it did. Every touch of guest memory an answer
makes -- a string's bytes read where they lie (nothing is copied), a move,
a fill, a compare, an atomic, a word the bridge wrote with no bound
(`modf`'s, `gettimeofday`'s) -- is a listed access (`memory.rs`), which
`regionEnd` cannot vouch for: it says a page is mapped, not that it may be
written. So a pointer into a page that will not take the access -- the null
page a `__TEXT` at 0x1000 maps read and execute, a word not aligned for the
exclusive pair -- is a refusal, `NAME: a guest access faulted`, by every
path, where the bridge's own reads and writes took the host down and the
loop, which runs with the pad armed, would have stopped the guest with a
memory fault: the same call answered differently by the way it came.
(Partway, for a write that spans pages: what was written before the fault
stays.) And no frame an answer makes holds anything with a destructor,
because a fault outside the listed accesses -- this side's own, not the
guest's -- still jumps to the pad over them, which runs none.
`m32run IMAGE --import-fault` writes through each writing import into a
read-only page by the bridge's door and by the loop, interpreter and JIT.
A Barrier form (`OSAtomicAdd32Barrier` and the rest) is its plain form's
answer between two full fences (`fence(SeqCst)`, `dmb ish`), as Apple's
Barrier forms are: the exclusive pair alone is acquire and release on its
word and lets a store before it pass a load after it, which a Dekker flag
raised with a Barrier form and read with a plain load on two guest threads
-- each on a host thread of its own, at once -- depends on not happening.
The plain forms keep what the pair gives them. The fences cost nothing
`--import-loop` can see; the listed accesses cost the string answers a few
ns a call against the host's own C library (`strchr` 25.2 to 31.6 ns by the
JIT, `strcpy` 33.0 to 38.0), half or less of what a stop cost them still.
What `LibcBridge::call`
answered before its arms were deleted is `ios32-interpreter`'s
`import_cases.txt`, written by `m32run IMAGE --import-cases write`: 3,048
calls over the 134 names -- 3,280 over 146 since the twelve libm names the
generated bridges answered came, whose lines are the Rust's, and with the
lines of the device's edges above made again -- with signed zeros, subnormals, infinities and
NaNs of both kinds, pointers that are null, unmapped, past the region or
into a string that runs to its last byte, std::strings with an embedded NUL
and with a length past their memory. The crate's tests run every line
through the Rust as the bridge asks and as the loop asks, and `m32run
--import-cases FILE` runs it through the bridge's door, which is the C ABI
into the same Rust; all of them answer as the record says.

What it saves is the stop. `m32run-jit IMAGE --classes 0 --import-loop`
calls an import 200,000 times from a guest loop: for each of these, 200,000
calls stopped and 200,001 arrivals were asked of the C++ before, and 49 and
50 now (the bridge's turn, one in `kFastTrapRun`). By the JIT, `pow` went
from 122.2 ns a call to 39.5, `floorf` from 114.7 to 23.3, `___fixdfdi` from
187.1 to 24.7, `OSAtomicAdd32Barrier` from 150.2 to 32.3,
`std::string::compare` from 210.5 to 65.5, `strcpy` from 121.4 to 46.1 and
`gettimeofday` from 99.1 to 32.2 (least of three, the old binary and the new
by turns, on a host with a load of ten), and the interpreter saves about as
many nanoseconds (`pow` 165.4 to 70.8). On `--bench-mix` the stops at an
import fell from 6,018,592 to 4,285,397 -- the calls of `gettimeofday`,
`___strcat_chk` and `strcpy` -- and the JIT's session says the same: the
arrivals asked of the host from 8,688,436 to 6,954,674, the imports answered
without leaving the loop from 2,669,957 to 4,403,152. A first version looked
the import's name up in the table on every call, for the words of a refusal
the loop never says, and was slower than the stop for the names late in the
table; it no longer does.

Where the answer reads the bridge's own state -- `pthread_self`, which is
the running context's identity; `pthread_getspecific` and
`pthread_setspecific`, which are the context's TSD array or the map behind
it; `___error`, the session's errno cell -- the one body is the bridge's,
and the C++ loop calls it without a stop: four kinds of `FastImport` past
`RbPrev`, answered by `ObjCBridge::answerInLoop` through the table's
`answer`, which is `contextId` and `LibcBridge`'s `getSpecific`,
`setSpecific` and `errnoAddress` -- the bodies the arms call. Asked from
the loop, outside the bridge's section, each declines what the section is
for: a key past the TSD array or a context with none (the map is the
section's), a cell not made yet (the heap is the arm's), and any of the
four while an exception a nested run raised is waiting for the next return
to the guest to land it (`returnToGuest`). `IOS32_TSDWATCH` is in the
bodies and says what it said. These are an arrival asked of the C++ each
call -- the stop and the bridge's dispatch are what they save, not the
crossing -- which is the price of keeping one body where the state is. On
`--import-loop` the four stopped 200,000 times in 200,000 calls before and
49 now, with an arrival asked of the C++ each call still; by the JIT
`pthread_self` went from 72.2 ns a call to 31.9, `pthread_getspecific` from
164.9 to 35.4, `pthread_setspecific` from 164.7 to 36.7 and `___error` from
150.3 to 33.6, and by the interpreter from 113.6 to 68.8, 187.4 to 72.5,
207.7 to 76.6 and 194.0 to 70.9. On `--bench-mix` the stops at an import
fell from 4,285,397 to 696,780, the 3,589,494 calls of `pthread_self` that
CRI's critical section makes (`criCs_Enter`, whose call by
`--bench-jit ADDR` stops no more and went from 26.83 ms for 200,000 to
17.07 by the JIT).

**The scalar floating point in the loop.** VFP is laid out as the C++ laid
it out. The loads, stores, moves and compares are arms of `execute`'s own
match -- a compiler writes scalar float code as loads, stores and moves
around the arithmetic, and each is a few host instructions -- and the
arithmetic, the conversions, the block moves and the write of FPSCR are one
function out of line (`fp_scalar`, as `fpScalar` was), behind the one test of
FPSCR's length and stride, with the short-vector loop cold beside it.
FPSCR's rounding mode, flush to zero and default NaN are the host's FPCR's
while the guest runs, and each host instruction answers under them as the
guest's VFP did under FPSCR; VCVTR reads FPSCR's rounding mode itself, and
VMRS reads the cumulative flags the thread's FPSR has raised ("FPSCR's
mode", above). With `IOS32_FP_MODE=0` none of that is so, as none of it was
in the C++: VCVTR read the mode and nothing else did.

What is different is that no floating-point operation here is written as
arithmetic. `src/floating_point.rs` is the host's instructions one at a time -- `fadd`,
`fnmul`, `fmadd`, `fcvt`, `frinti` -- each inside `asm!` with its operands
where they were written, and `vfp.rs` puts them in ARMv7's order, which is
what an iPhone 5 answers: VNMUL is `fnmul` of rn by rm, its NaN negated with
it; VMLA adds the product to d, d first; VMLS adds the negated product to d,
VNMLA the negated product to the negated d, VNMLS the product to the negated
d, each negation a turn of the sign that a NaN takes too (ARM's FPNeg). The
compiled C++ had them otherwise -- VNMUL of rm by rn, VMLA the product plus
d, VMLS d less the product, VNMLA the negated product less d -- which is what
`tests/vfp_oracle.txt` records and what the interpreter answers where the
answers are execute()'s (`ios32_ir::answers`, below: "The iPhone's
answers"). `a + b` in Rust would be the right number and either NaN, at the
compiler's pleasure, as it is in C++. A product is rounded
before it is added -- two instructions -- but for the four VFPv4 forms, which
are the fused instruction. Negation and absolute value are the sign bit and
no instruction at all, and a move is bits, so a signalling NaN goes through
them as it is. A float to an integer is Rust's `as`, which is ARM's
conversion: toward nought, saturated, a NaN nought.

`IOS32_FPWATCH` is this side's. It names the pc of each single that leaves
any sane range -- past a thousand million in size, from two operands that
were not -- the first forty a scalar instruction makes and the first forty
NEON makes in lane 0, and it used to be made by the C++: under it the loop
handed every float instruction to `fpScalar` and to `neonOpAll`'s per-lane
loop, one at a time, so that they could look. Now the host asks the
environment once a process and tells a run with one flag
(`IOS32_INTERPRETER_FPWATCH`); `vfp::arithmetic` and `neon::singles` test the bit
where they have made a single and call `fpwatch::scalar` or
`fpwatch::vector`, cold and out of line, with what it was made of. The lines
are the C++'s to the byte -- `ios32: fpwatch birth N at PC op=N a=.. b=..
acc=.. -> ..` and `ios32: fpwatch neon-birth N at PC op=N lane=0 x=.. y=..
-> ..` -- which takes C's `%g` written out (`fpwatch::General`: six
significant digits correctly rounded, the exponent form below 1e-4 and from
1e6, no trailing noughts, a NaN with no sign) and `%#x`, where nought is
`0`. `m32run --fpwatch-births` runs the records that decide them, and the
suite holds what it leaves on stderr to what the C++ left for the same
records. The opcode in a line is the record's number, read through
`Record::opcode_number`, which nothing decides anything by. `IOS32_VFP_SLOW`,
which sent the scalar forms to `fpScalar` for `m32run --vfp-diff` to compare
the two, went with that mode.

**An opcode nobody runs does not build.** A record carries its opcode as a
number, and in the Rust loop the number is an `Op` -- an enum of the 289
names of `ir_opcodes.def`, in its order -- from one place on:
`Record::opcode`, which is `Op::from_u16` and answers `None` for a number past
the end of the list. Such a record takes the path a record the loop does
not run takes; no lowering writes one. `opcodes.rs` is held to the file as the
crate is compiled, both ways: every `IR_OP` line has to be the next name, and
every variant has to be that name with the underscores out (`VnAdd` for
`VN_ADD`), so an opcode added in one place and not the other stops the build.

No match on an opcode has an arm for the rest
(`clippy::wildcard_enum_match_arm` is denied for the crate and for
`ios32-ir`, whose `Record::interworks` is the other such match, and
`make rust-check` runs clippy with warnings as errors). `execute` names every
opcode, and the three that are the host's are one arm that says why: SVC,
BKPT and UDF, the stops, whose reason, pc and report belong to the loop that
owns the bridge. (There were seven; UNSUPPORTED, VFP_TODO and NEON_TODO are
stops the Rust gives, and MRC_TPIDRURO it answers through a pointer it is
handed.) So an opcode added to the file is a build that fails -- "pattern
`Op::...` not covered" at `execute` -- until somebody has said what it does,
where before it fell into an arm for the rest and ran in the C++ or stopped
there, unnoticed.

Where one arm used to tell a family apart by asking the opcode again, the
opcode is now sorted once, where it is named. A NEON opcode becomes a `Neon`:
what it does (forty-five things) and which of a family it is (`Arith::Add`,
`Narrow::RoundingShift`, `Long::DoublingMultiplyAdded`), and a scalar VFP one
a `Vfp`; every integer family that shared an arm -- the moves, the tests, the
eight that are one addition, the logical five, the shifts, the extensions,
the exclusive pairs, the bit fields, the saturations and each kind of
multiply -- is an arm an opcode over one function with the difference handed
in, as a small enum of its own (`Sum::Rsc`, `Half::High`, `Onto::Subtracted`)
or a closure. No arm of `execute` names more than one opcode but the two that
do nothing, the two the lowering put off and the three that are the host's,
and none asks its opcode what it is. Each match behind that is over a small list with none left out.
`neon::run` and the functions the integer arms call are compiled into the
loop with the opcode a constant, so the sorting costs nothing at run time:
the conversion is one comparison a record, against the count, and the
dispatch is the one indirect branch it was.

The other closed sets the loop reads are enums too, each made of its number
at one place by a match that names every number. A condition is a `Cond`
(`src/condition.rs`), of the low four bits of a record's `cond`: AL and NV are
named as the two that hold whatever the flags, and no arm holds by default.
A shift is a `Shift`, made by `Shift::of` of a record's `shift_type`, which
answers none for a number that names no shift. What `execute` answers is a
`Result` -- it ran, or a guest access of it faulted, or it is the host's, or
it is a record to stop at and why (`Leave`, `Refusal`) -- so a guest access
is `?` where it was a macro. Why a run ended is a `Stop`
and what one stepped record answered a `Result<u32, Unstepped>`, the next pc
or why there is none; the numbers the C++ reads for them are in
`ios32-core`, where the C ABI is, and the stops the loop gives by itself --
the slice spent, the return, and the two reasons it stops at a record for --
are held to `ios32::StopReason` by a `static_assert` in
`core/src/interpreter.cpp`. The mistakes `m32run --interpreter-diff --mutate` has the
checked instantiation commit are a `Mutation` (`src/check.rs`), the header's
`IOS32_MUTATE_*` in its order. The four flags and FPSCR's four are read and
written through methods of the register file (`carry()`, `set_nz`,
`set_fp_flags`); the bytes are the C++'s, and stay bytes.

Three things about the shape are there by measurement and not by taste, and
`--loop-diff` by turns was what to ask before changing one (`--bench-mix`
and `--bench` of the function are what there is now). There was a
fourth. While some arms of `execute` were shared by a few opcodes and asked
part of the way down which of them they were running, two opcodes were
compared through `SAME`, a pointer to `==`, and not by `==` itself, because a
comparison the compiler could see before the dispatch was built split each
such arm into a copy an opcode: when `Op` moved to `ios32-ir` and that
happened by itself the loop came out 25,600 bytes for 20,416 and measured an
eighth slower on scalar floating point. The arms are split on purpose now,
an arm an opcode, and nothing in the loop compares two opcodes through a
pointer. Split so, the loop was slower by itself, and three more things about
it were measured to find the form that is not (`m32run --loop-diff ADDR`,
the scalar doubles, each build in turn four times on a quiet host; the Rust
loop's best time for a hundred calls, the build before at 200.3 to 201.5 ms).
With every family put in line: 214.8. With the families a compiler seldom
writes each a function of its own, a call from each of their arms -- the
halfword, word-by-halfword, most-significant-word and dual multiplies, SSAT
and USAT, USAD8, the QADD four, the UXTB16 four and SWP, `#[inline(never)]`
-- and the rest in line: 208.3. That with the record read where it lies in
the image, a field at a time, where the loop had copied its sixteen bytes to
the stack and read them back a byte at a time on the way to every dispatch:
203.6. And that with the loop's question of a compare -- is the record after
it the branch on its flags -- asked after the compare has run and not before
the dispatch, so that the compiler, which knows the opcode at the end of each
arm, has no other instruction ask it: 198.4, and that is the form kept. It is
faster than the build before on everything measured: 7.03 ms for 7.32 on the
integer DCT, 4.96 for 5.19 on criSvm_ExecuteMain, and `--bench-mix`
3,442 ms for 3,465. One form was faster still and is not kept, because it is
`SAME` again: the same question asked before the dispatch through a pointer
to `==`, 183.2 to 188.8 ms on the doubles, 6.86 and 4.88 on the other two.
Asked there through `core::hint::black_box` it was 225.7. The figures of the
next paragraph were taken on a host that was crawling, as ratios of the two
loops in one process; these are times on a quiet one. `Op::from_u16` is
`#[inline]` and not `inline(always)`: put into the loop as written, its
comparisons were threaded into the dispatch behind it and the loop came out
more than twice the size and a fifth to a third slower. `Vfp` is one flat
list and not families inside families as `Neon` is, because the scalar
floating point is all in the loop and a second level of match there was a
second branch a record. And only the NEON the loop answers itself -- the
arithmetic on whole registers of singles and the bitwise five -- goes through
`neon::run`; the other ninety-two opcodes are a call each to
`neon::run_behind`, which keeps their sorting out of the loop's text. With
those the loop is as fast as it was before the enum on the integer and
scalar code measured and faster on most of the vector code; the integer NEON
that goes behind the call pays one call more than it did and is some 5%
slower for it, level with the C++.

When the closed sets became enums the same question was asked of each
change by itself, and this is what it answered (`m32run --loop-diff
ADDR:60:7`, a function of scalar doubles, each build in turn and two or
three times over; the figure is the Rust loop's speed as a multiple of the
C++ loop's in the same process, at the median of the rounds, and the build
before was 0.97 to 1.06). A change that leaves `ios32_interpreter_run` the same
instructions needs no clock, and that is the first thing to ask: `Cond`,
`Mutation`, the register file's methods, `Stop` and the flags written a
byte each from a bool all did. `Result` in place of the three-way answer
made the loop 48 instructions shorter and no slower (0.98 to 1.08), and
`Shift` 48 shorter again and no slower (0.94 to 1.02) -- as long as
`operand2` still asks whether there is a shift at all before it reads the
amount; asking `Shift::of` first, which reads better, was 0.92 to 0.93.
Three more spellings were built and are not kept. The next pc as what
`execute` answers, `Result<u32, _>`, in place of the reference it writes
through: 0.87 to 0.94 on that function, and level on the integer ones; as
an enum of "the next instruction" and "this address" every arm set three
registers for it and three more instructions followed each. The flags
written from a nibble (`set_nzcv(word >> 28)`), which reads as the status
word does: 0.94. The instruction set a branch names as a type of its own in
place of the `WANT_*` numbers: 0.87 to 0.91. All of them at once, 0.83. The
instructions run do not explain it: counted for the build that had them all
(`/usr/bin/time -l`, instructions retired over 400 calls less those over
one), they came out within a hundredth of the build before on each of three
functions. What moves is where the compiler puts the loop's blocks and
which registers it keeps what in, and on code whose branches the data
decides the loop is sensitive to that by a tenth either way.

**NEON in the loop.** A vector operand is handled in one of two shapes
(`src/vector.rs`). As bits it is one 128-bit integer, least significant lane
first, whose lanes are read out as numbers wide enough that nothing one
instruction makes of two of them overflows; a saturating add is then the sum
clamped, a rounding shift the sum of the lane and half a unit shifted, a
widening multiply the product -- the sentences the architecture describes
them by, written once for every lane size and both signs, with no
intermediate to get wrong. Or it is a host vector register, for the forms a
decoder or a transform spends its time in: the float arithmetic, integer add,
subtract and multiply and the two that accumulate, the rounding shift, the
saturating narrow, the widening multiplies, the transpose and the
conversions between singles and words -- and since unit 7j of the JIT's
speed, which counted what a phone's session of an image still walked, the
rounding halving add (`urhadd`, `srhadd`), the widening add and the add of
a wide and a narrow lane (`uaddl`, `saddl`, `uaddw`, `saddw`), the rounding
narrow (`urshl` or `srshl` by the amount negated, then `xtn`), the reversals
within a container (`rev64`, `rev32`, `rev16`) and the two de-interleaves and
interleaves (`uzp1`/`uzp2`, `zip1`/`zip2`), each on a D register's
arrangement where it is one, since the halves of a D pair are not a Q
register's. `src/simd.rs` is those host
instructions one at a time inside `asm!`, as `src/floating_point.rs` is the scalar ones
and for the same reason: `fadd` answers its first operand's NaN, so the
order is written and not left to a compiler. A Q register is loaded with one
`ldr` and a D register with one that leaves the upper half nought, so a D
instruction is the Q one with nothing in its upper lanes.

The orders are what `tests/neon_oracle.txt` records, and every one of its 484
groups is the Rust's own answer and the record's digest. A float lane that
goes one at a time (a pairwise sum, an absolute difference, the two
Newton-Raphson steps, a conversion with fraction bits, half precision) is the
scalar instruction of `floating_point.rs` for that lane; the estimates are the
architecture's integer recurrence. What the record's `extra` says of an
operand is an enum each for its width, its lane and its kind, and a record no
lowering makes -- a lane size an encoding does not have, a lane index past
the end of its register, a Q register named by d31 -- is a stop before
anything is changed. A transpose of two registers that overlap is not one of
those: the encoding is UNPREDICTABLE on the guest's hardware and an assembler
writes it all the same, the C++ has always done something definite with it
-- the lanes traded a pair at a time in place, each trade reading what the
one before left -- and the Rust does that (`transpose_overlapping`); the
record's 136 such cases hold it. A float lane is answered under ARMv7's
standard value of FPSCR's mode -- flush to zero, the default NaN, to nearest
-- whatever FPSCR says, as an iPhone's NEON answers ("FPSCR's mode", above);
a lane clamped by a saturating instruction sets FPSCR.QC, the stored
FPSCR's where the lane is the interpreter's arithmetic and FPSR's where it is
the host's instruction, and VMRS reads both ("FPSCR's mode").
Each of 7j's arms answers what the lane-at-a-time sentence did, bit for bit:
`tests/neon_oracle.txt` and `tests/neon_edges_oracle.txt` -- the latter
written down from the arms before they changed -- hold them, and four
mistakes of the checked instantiation (`vn-rhadd-signed`, `vn-zip-halves`,
`vn-widen-sign`, `vn-rshrn-amount`) show in both. A one-lane permute of a
D register of sixty-four-bit lanes, which nothing moves, still goes a lane
at a time, as does every form the census did not rank.

The forms a compiler's scalar float code is made of -- f32 arithmetic on a
whole D or Q register, the bit operations and the move -- are answered in
the loop itself, each arm compiled for its one opcode, and the rest in one
function out of line (`neon::rest`). The C++ has the same split and keeps its
door a function of its own, because eleven more cases in `execute`'s switch
moved its loop over a cliff; the Rust loop was measured both ways and is
faster on float vector code with the door in it and no slower on integer
code.

No switch sends a vector instruction to the C++. `IOS32_NEON_GENERIC`,
whose per-lane loop `m32run --neon-diff` held this NEON to over a whole
guest function, went with the mode, and the record is what holds the bits.

One case is nobody's to match. A load or store of whole registers that
faults partway -- its first byte mapped and a later one not -- leaves, in
the C++, whatever the C library's `memcpy` had moved when it faulted, which
on this host is some of a register for one size and the middle register of
three for another. The Rust loop reads the whole run before it writes a
register and stores a register at a time. That it faulted, and where, is the
same; what the transfer was moving is not compared for that one case, and
the differential counts how often it met it.

**The two loops, as they were timed.** `m32run <image> --loop-diff
<addr>[:iters[:rounds]]` ran one guest function through the plain C++ loop
and through the Rust one in one process, in rounds whose order swapped, so
that what a busy host took it took from both; it put the image's writable
data back before each run, printed each loop's best and median time, and
held what every run left -- r0-r14, NZCV, FPSCR, d0-d31, the scratch memory,
the instructions a call -- to the first. It existed because `--bench-mix`,
which is what an addition to the loop is weighed against, is integer code:
the twelve opcodes it runs most have no floating point among them. It went
with the plain C++ loop. What it held of the two's answers was then held
nearer by `--interpreter-diff lockstep`, a run at a time against the C++
`execute()`, and is on record now that `execute()` is gone: the functions
it was pointed at -- the staged image's, and the scalar and vector loops of
`tests/checks/interpreter.py` -- are held to `tests/frozen/interpreter.txt`, each to
its end (`check_scalar_float_loops_run_to_their_ends_as_on_record`,
`check_vector_loops_run_to_their_ends_as_on_record`).

What it measured, by turns and best of forty-one rounds a loop, three runs of
each (a ratio above one is the Rust loop ahead; the median is beside it where
it says something else). Scalar floating point: a function of the staged
image that transforms a block in doubles, 424,638 instructions a call, 1.03x,
1.03x and 1.04x. Vectors, five loops assembled for the purpose
(`_VECTOR_LOOPS` in `tests/checks/interpreter.py`): f32 arithmetic on D registers,
which is how a compiler writes scalar float code for armv7, 1.06x to 1.08x;
the same on Q registers 1.11x to 1.13x; a single loaded into the low half of a
register the next instruction reads whole 1.03x to 1.06x; the integer shapes
of an inverse transform -- widening multiply-accumulate, rounding shift,
saturating narrow, transpose -- each of them a host instruction in both
loops, 1.06x to 1.08x; and a dozen forms that go a lane at a time in both,
1.71x and 1.72x, since a lane read out of an integer is cheaper than one
copied out of memory. Two functions of the staged image that are a quarter
and a sixth NEON by what they run, 206 and 2,353 instructions a call:
1.01x to 1.17x (0.95x to 0.98x at the median) and 0.99x to 1.04x (0.90x to
0.93x), which at six and eight milliseconds a round is the host's noise as
much as the loop's.

Two functions are behind, and by one cause that is not floating point. The
integer DCT of the staged image, 835 instructions a call with no loop in
them, runs at 0.92x and 0.93x (0.91x and 0.92x at the median), where it was
before either float slice moved. The butterfly of `check_vfp_inline_forms`,
ninety-three instructions in a line of which eighty-five are VFP and NEON,
runs at 0.95x and 0.97x -- 142.9 ms against 135.5 at best -- where it took
505 ms against 341 while NEON was a call into the C++ for each instruction.
What the two have in common is a long straight line of unlike instructions:
the loops above, eight to twelve instructions round, are ahead on the same
opcodes. Why a line is slower in one loop than the other has not been found:
each is one function with two indirect branches, the Rust's 3,104 host
instructions and the C++'s 3,643.

`--bench-mix`, integer code, eleven runs each by turns: the C++ loop 132.6
M instructions/s at best and 112.3 at the median, the Rust loop 143.0 and 115.0.

So the Rust loop was as fast as the C++ one on integer, scalar float and
vector code -- ahead on loops, level on the functions an app shipped, and
behind by a twelfth at most on two long straight lines, as it was. Making
`interpreter` the default was a decision, not a measurement, and so was deleting
the plain C++ loop. With it gone the Rust loop itself runs as it did, by
turns against the build before (seven rounds, a host with a load of ten to
sixteen): `--bench-mix` 3,596 ms at best against 3,636 and 4,120 at the
median against 4,122; a send through `--sendwalks` 135 to 225 ns at best
against 133 to 221, and 0.96 to 0.99 of it at the median; `--bench-import`
of `_malloc` 38 ns a call against 40 and of `_pthread_self` 17 against 17.

An arrival -- the pc anywhere but the next record -- the loop takes by itself
only where there is nothing to it: a verified record of the cached image, in
the instruction set the arriving branch named, at an address that is no stub
and no trap, with no probe armed, no compiled body to enter, and not the
address of a function the host has a stand-in for. Everything else is
`Ios32InterpreterHost::arrive`, which is the C++ loop's own arrival and no second
copy of it: `runLoop` has a third instantiation, `runLoop<false, true>`, that
runs until the pc is on a record it would execute and returns with the record
instead of executing it. Stubs, traps and the imports answered in the loop,
stand-ins, the compiled-entry gate, probes and code lowered where the guest
arrived are that source for both loops. A record only the linear sweep
vouched for, fallen into, is a third door (`unverified`). The loop is handed
the state as a pointer and makes a reference of it for the stretch between
two calls out and no longer, since the C++ called writes the same object and
may run guest code on another interpreter before it returns; and it owns
nothing, so a frame of it that is jumped over has nothing left undone.

**Faults in the Rust loop.** The C++ takes a guest fault by jumping out of
the signal handler to a pad in `runInner`. The Rust loop's own accesses do
not: each is one host instruction inside `asm!` (`src/memory.rs`) whose address
is written to a table, the section `__DATA,__i32_ext`. `faultHandler` asks
the library whether the pc that faulted is in the table
(`ios32_interpreter_ext_has`, which reads it and calls nothing); if it is, the
handler notes the guest address, sets x17 -- which the access cleared, and
which nothing keeps a value in across an instruction it did not write --
moves the pc past the instruction and returns. The access comes back as a
fault by an ordinary return, the loop returns `IOS32_RUN_FAULT` through its
own frames with the registers as the fault left them, and `runRust` makes the
jump to `runInner`'s pad itself. So what a fault does from there on --
`answerGuardFault`, a guest's own Mach handler, `MemoryFault` -- is one piece
of code for both loops. The fault a guest asked for of a load from the null
page is landed the same way, with no access made and no handler run: the
loop says the address (`IOS32_RUN_NULL_FAULT`, `fault_addr`). The two atomic forms (the store half of an exclusive
pair, and SWP) are a load-exclusive and a store-exclusive, each listed, with
x17 looked at between them. Where the compare of an exclusive store fails,
what was read is stored back under the same exclusive access: the C++'s
compare-and-swap is one host instruction that wants the page writable
whether or not it writes, so a guest's STREX with a stale reservation on a
page it may only read faults there, and has to fault here. (`gen` met the
case once in two million records, when NEON joined what it draws.)
A fault inside one of the doors is a fault in C++
and jumps to the pad from where it is. The section's bounds are the linker's
(`section$start$__DATA$__i32_ext`), and on arm64e the handler's write of the
pc would need signing; neither has been tried on a device.

**The interpreter's differential.** What held the Rust loop to the C++ was
`m32run --interpreter-diff` (`core/host/m32run/probe_interpreter_diff.cpp`): two
interpreters, each over a guest window of its own that started out the same
-- the first running the C++ `execute()` and the second the Rust, with the
three records that are the host's answered by the host -- given the same
instruction and compared after it: r0-r15, NZCV, d0-d31, FPSCR, GE, the
exclusive monitor, where control goes next and in which instruction set,
whether it faulted and at which address or stopped and why, the bytes it
stored and what a memory watch was told of them. `execute()` is deleted, and
the mode, which keeps its name, is what holds the Rust to the record of that
comparison.

It runs the one interpreter there is. A record is one step of the Rust's
(`Interpreter::stepRecordRust`: one lowered record run as the loop would run
it at that pc, with the next pc out, so that a branch's target is in the
answer and not only the registers); the three that are the host's go through
the door a guest's go through (`stepRecord`), where the host answers them;
and a record no lowering makes is a stop. The step is taken under a memory
watch over the whole space (`setStoreLog` in `guest_memory.h`: while a
thread has a log set, a store the watch covers is noted there instead of
being reported), so that every store is told to the watch as it would be
under `IOS32_MWATCH`. Each run is made a digest of the same things two
engines were compared by, and the digests are held to
`tests/frozen/interpreter.txt`, whose lines are what `execute()` answered while
the Rust agreed with every one. A hold that fails names each line that is
not the record's; `list NAME` prints a line's runs, a record and a register
file each with the digest of what was answered; and `record HEX PC` runs one
record again and says, a register file a line, how it ended and what it
left. With no record after a mode's arguments the run is only counted --
how much ran, faulted and stopped, which records were the host's and which
no lowering makes, by opcode -- and what it can say is wrong is what a run
shows wrong by itself. `record` after a mode's arguments, which made the
record, is refused: a record is `execute()`'s answers, and the sentence says
which commit can make one.

Three modes are drawn from a seed, because each finds what the others cannot. `lockstep IMAGE` runs
every function of an image from made-up arguments through each engine's own
loop, a step at a time, so the fetch, the fusion of a compare with its branch
and every arrival are in it; it is only as wide as the paths those arguments
take. `corpus IMAGE-or-RECORDS...` runs every distinct record of what it is
given against eight register files each, with no image under them
(`tools/compat/interpreter_corpus.py` lists the distinct records of every `.i32`
under a directory into one file for it); it is as wide as what apps shipped,
and has only the constants compilers chose. `gen N [SEED]` assembles real ARM
and Thumb machine code with a small encoder of its own -- data processing with
every shifter form and every rotated constant, the Thumb-2 modified
immediates with their three byte patterns, the multiplies, saturation and
packing, loads and stores in every addressing mode, the block moves, the
exclusive pairs, branches, IT blocks, scalar VFP, and every NEON form the
`neon` mode below assembles with its registers and amounts drawn -- and puts it through `lowerRun`,
the lowering an image is made by, so the records are what a converter would
have written and a constant's history is in them: whether 0x00ff00ff was a
byte pattern or a rotation is not something a made-up record can say.
`record HEX PC` runs one record again. Each of the three is held to its
record (`tests/frozen/interpreter.txt`; see "Frozen answers"): the file has a
digest a chunk of what `execute()` answered, and a path after a mode's
arguments holds the Rust alone to it. A digest is of everything the
comparison compared -- a fault and its
address, or whether the record ran, why it stopped, where control goes and
in which set; the registers, flags, float registers, FPSCR, GE and the
exclusive monitor; the bytes wherever it stored -- with a digest beside it of
what was asked: the record, its pc and the register file it started from.
Two things no record was made of, and a hold refuses a run that meets one: a
transfer of whole registers that faults partway, whose leavings the C++ did
not decide (it moved the run with one `memcpy`, and what that had copied
when it faulted was the C library's affair), and a record no lowering makes,
which the Rust stops at and `execute()` ran; the recorded runs of gen and
corpus meet neither.

What two engines were compared by and a chunk's digest does not have was put
on record beside it before `execute()` went, each made of its answers as the
rest was:

- *What a memory watch is told.* gen and corpus step under a watch over the
  whole space, and a mode's last line, `told`, is a digest of what the watch
  was told over every run that did not fault: how many stores, and the
  address, width and value of each in order. A run that faults is left out,
  as the live comparison leaves it out. `lockstep --watched` is a record of
  its own (`interpreter/watched/lockstep/`): both loops are then the loop the
  debug facilities have, a record a step by the instantiation that observes,
  and what the watch was told is in each run's digest. `--tamper told`
  spoils one value the watch was told and nothing a guest sees, and fails
  those lines and no other. The same is one line more of each oracle,
  `what else two engines were compared by`: over every case, the set a
  branch named, GE, the exclusive monitor and what the watch was told.
- *The null-page switch.* `--null-page` in front of a mode is the switch
  on, as every process has it now: a load from the null page is a device's
  fault and reads nothing. Without it the mode turns the switch off, which
  is what execute() ran with and the records were made with. execute()
  asked it of the ten loads of one or two registers alone, so gen and corpus
  under `--null-page` step those ten with the switch on and every other
  record with it off, as the record has them reading the page; that every
  form of load asks it is held by the crate's own test and by `m32run
  --nullfield`. gen and corpus under
  it are records of their own (`interpreter/null-page/`). lockstep has none: the
  staged image's first page is not mapped, a load from it faults at the same
  address either way, and the lines `execute()` made with the switch on are
  the image's own -- so a hold of those with `--null-page` in front holds the
  fault the Rust makes, and where each loop lands it.
- *The loops.* lockstep's lines were made through the C++ interpreter's loop
  and are held through the Rust loop by its checked instantiation, which is the
  one `--mutate` reaches, by the plain one an app runs (`--plain`), and
  through the loop the debug facilities have by the step that observes
  (`--instrumented`) and by the plain step a trace or the profile's window
  runs (`--plain --instrumented`).
- *A run by itself.* A hold has nothing to compare a run with, and still
  refuses what a run shows wrong alone: a record stopped at or handed to the
  host with the state already changed, and a store the step noted that the
  watch was not told of.

- *What a change to the lowering costs.* A staged image has the lowering in
  it: a change to what a record is, or to which records a function is made
  of, is another image with another SHA-256. corpus is named by the image and
  stays so, because it is a census of that image's distinct records -- its
  lines are of records, and after such a change there are other records to
  count; with `execute()` deleted no tree makes them again, so they are held
  over the image they were made of, which `make recorded-image` makes again
  from the binary with the lowering of the commit the record was made at
  ("The image the records name" above). The first change of the kind since
  the record was the lowering's revision 13. lockstep
  is named by the binary the image is staged from
  (`tools/frozen.py`'s `staged_app`, which finds it as the Makefile's `APP`
  is found, and answers nothing in a tree without the app): every family of
  it over the app -- `interpreter/lockstep/`, `interpreter/watched/lockstep/`,
  `interpreter/lockstep-600000-1/` and the five other ways its lines are held --
  builds the image from the binary on the day and is held to what the
  binary's functions left, so it outlives the change wherever the records
  still mean what the instructions did. What the records do not reach after
  such a change are the records the new lowering makes that the old one did
  not: gen, whose records are lowered on the day from the encoder's machine
  code, the two oracles, and lockstep by binary hold those. The binary is the
  user's app and is not in the repository, nor is any image made of it; the
  four in `tests/frozen/interpreter/` are.

- *A function that runs on.* The record's lockstep gives a function 2,000
  steps. Four checks ran it live for longer -- the staged image at 600,000
  steps a function, 33,958,870 instructions, and loops and probes of their own
  to each one's end, the probes from twelve seeds -- and those runs are
  records too (`interpreter/lockstep-600000-1/`, `interpreter/lockstep-3000000-SEED/`).
  The loops and probes are four Mach-O binaries, kept beside the record
  (`tests/frozen/interpreter/*.dylib`, 33 KB each and mostly noughts) as the
  checks' sources built them on the day; lockstep given a Mach-O binary
  builds its image itself, as `m32run --build-image` does, and names its
  lines by the binary, so that what is kept does not have the image's format
  in it. A transfer of whole registers that faults partway (below), which gen
  and corpus make no record of, is met three times by the image's long run
  and is settled there: what the transfer was moving -- the registers of a
  load, the mapped bytes of a store -- is put to nought before a record or a
  hold looks, and the count is said.

- *The watch's own lines.* What a watch is told is the address, width and
  value handed to `detail::reportWrite`; the line that function prints -- the
  pc a store is attributed to, the writer it describes, the budget that
  disarms it -- is on record apart, end to end: the memory watch's record is
  what `IOS32_MWATCH` printed of `m32run IMAGE --no-bridge` under six watches
  while `execute()` ran every record (`m32run --cxx-execute`, which told
  every interpreter of a process what `--interpreter-diff` told its first, and
  went with `execute()`), and the Rust prints the same bytes. m32run reads
  the variable by the function the launcher reads it by
  (`armMemoryWatchFromEnvironment`).

What went with the live comparison is memory between a function's runs: it
compared the bytes at every store after each run and the scratch block every
64, and the record has the scratch block at each function's end, every
writable region at the end, and under `--watched` each store's address,
width and value as it was made.
`--seed` moves all of it, and
`--tamper reg|flag|next|memory|told` spoils an answer now and then, which is
how the suite knows a hold is looking: a run with no record cannot notice.

`lockstep` runs the interpreter an instruction at a time half the time and a
short run of instructions the other half, because a run of one never falls
from a record into the next and the straight line is most of what a loop
does. It runs the checked instantiation of the Rust loop -- the same source
with `CHECK` true, which is the one `--mutate` reaches -- or, with
`--plain`, the loop as an app runs it. With `--instrumented` it goes through
the loop the debug facilities have, the C++ fetch and fusion with each
record a step of the Rust's, which is what a slice under a trace, a watch or
the profile's window runs in; its hold fails for every mistake `lockstep`'s
fails for but `fused-fall`, which is a mistake of the Rust loop's own fetch.
With `--watched` the run is under a memory watch over the whole space, as
`IOS32_MWATCH` arms one over a range: it is then in the facilities' loop,
every store is told to the watch, and what the watch was told -- the
address, the width and the value of each store, in order -- is in the run's
digest.

`--mutate KIND` is the acceptance test of the checker itself. Thirty-two
mistakes are built into the checked instantiation (`IOS32_MUTATE_*`;
`m32run --interpreter-diff mutations` lists them), each a way an interpreter has
been or could be wrong, and each has to fail a hold in some mode. The table
is of the modes whose comparison of two engines caught each, and the holds
fail to the letter of it -- lockstep's, corpus's and gen's of
`tests/frozen/interpreter.txt`, vfp's and neon's of the two oracles:

| mistake | lockstep | corpus | gen | vfp | neon |
| --- | --- | --- | --- | --- | --- |
| `asr-carry`: ASR by 32 or more leaves the carry alone | | caught | caught | | |
| `thumb-pattern`: a Thumb byte-pattern constant read as rotated | | | caught | | |
| `cond-hi`: HI holds on C alone | caught | caught | caught | | |
| `rsc-carry`: RSC borrows nothing | | caught | caught | | |
| `ldm-db`: a decrement-before block starts a word high | caught | caught | caught | | |
| `thumb-lr`: a Thumb call leaves an even return address | caught | caught | caught | | |
| `strex-width`: STREXB succeeds on a word's reservation | | | caught | | |
| `umlal-high`: UMLAL forgets the accumulator's high word | | | caught | | |
| `extend-rotate`: SXTAH and its kin ignore the rotation | | | caught | | |
| `thumb-pc`: r15 reads eight ahead in Thumb | caught | caught | caught | | caught |
| `fused-fall`: a fused branch not taken skips a record | caught | | | | |
| `strb-wide`: STRB stores the whole register | caught | caught | caught | | |
| `writeback`: a post-indexed access forgets its writeback | caught | caught | caught | | |
| `vadd-order`: VADD takes its operands the other way round | | caught | caught | caught | |
| `vmla-order`: VMLA sums the other way round from the answers' -- under the records', d plus the product, as its source reads | | | caught | caught | |
| `vmla-fused`: VMLA rounds once, as VFMA does | | | caught | caught | |
| `vnmla-sign`: VNMLA is -(d + p), and an exact cancellation -0 | | | caught | caught | |
| `vcmp-unordered`: an unordered compare leaves V clear | caught | caught | caught | caught | |
| `vcvtr-mode`: VCVTR rounds to nearest whatever FPSCR says | | | caught | caught | |
| `vcvt-nan`: a NaN converts to the most negative integer | caught | caught | caught | caught | |
| `vmov-quiet`: a single moved between registers is quieted | caught | caught | caught | caught | |
| `fldmx-word`: the deprecated block moves forget their extra word | | | caught | caught | |
| `vector-wrap`: a short vector runs on into the next bank | caught | caught | caught | caught | |
| `fix-extend`: a double's signed fixed-point result is not sign-extended | | | caught | caught | |
| `vn-add-order`: a float lane's sum takes its operands the other way round | caught | caught | caught | | caught |
| `vn-mla-fused`: a vector VMLA rounds once, as VFMA does | | | caught | | caught |
| `vn-qadd-wrap`: a saturating add or subtract wraps | | | caught | | caught |
| `vn-rshr-truncates`: a rounding shift right adds no half | | caught | caught | | caught |
| `vn-recpe-table`: VRECPE answers the next entry of its table | | caught | caught | | caught |
| `vn-narrow-half`: VMOVN keeps the high half of each lane | | | caught | | caught |
| `vn-scalar-lane`: a by-scalar operand is the lane beside the one named | | caught | caught | | caught |
| `vn-load-writeback`: a vector load or store moves its base a register too far | caught | caught | caught | | caught |
| `vn-rhadd-signed`: a rounding halving add reads its lanes with the other sign | caught | caught | caught | | caught |
| `vn-zip-halves`: VZIP and VUZP write each register the other's lanes | | caught | caught | | caught |
| `vn-widen-sign`: VADDL and VADDW widen their lanes with the other sign | | caught | caught | | caught |
| `vn-rshrn-amount`: VRSHRN forgets its amount | | caught | caught | | caught |

(On the image the suite stages, 2,000 steps a function, 150,000 generated
records.) Four of the integer ones are seen by `gen` alone -- no function of
that image, from those arguments, and no record of it meets them -- and one
by `lockstep` alone, since it is a mistake of the fetch and no single record
has a fetch. The floating-point ones are each a way of being right about the
number and wrong about the bits, or right for every input a program is
likely to have: `vfp` sees every one of them and is the only mode that says
so by construction, since the others meet two NaNs in one instruction, a tie
under a rounding mode or an exact cancellation only as often as their
register files happen to hold them. The eight about vectors are the same
kind -- the order of two NaNs, a product rounded or not, the one input in
thousands that saturates, the half a rounding adds, one entry of a table, the
other half of a lane, the lane beside the one named, a base moved eight bytes
too far -- and `neon` sees each by construction. (`thumb-pc` is in its column
because every fifth of its cases is run from the Thumb encoding, and a
register file is compared whole.) The register files `gen` and `corpus`
draw hold, a quarter of the time, a float value an operation turns on in
each single, a quarter a double's, and an eighth the ends of an integer
lane's range at one of the four widths.

**The iPhone's answers.** Where ARMv7 leaves an answer to the processor, or
where the interpreter answered otherwise than ARM does, it answers as an
iPhone 5 (an A6 on iOS 9.0.2) answered tools/devprobe's CPU cases
(2026-12-18). MRS reads the user mode, 0x10 in APSR's low bits, and Q; SSAT
and USAT, QADD, QSUB, QDADD and QDSUB, and the halfword, word-by-halfword
and dual multiplies that accumulate (and SMUAD) set Q where they clamp or
overflow, and MSR writes it -- Q is bit 27 of the state's `ge`, where APSR
has it, beside GE's four. A write of FPSCR keeps what the A6's keeps; the
four VFP multiply-accumulates and VNMUL answer a NaN in ARMv7's order and
sign; a saturating NEON lane sets QC ("FPSCR's mode"). The exclusive monitor
is the A6's: an STREX goes through while the reservation holds and names the
granule its address is in, the LDREX's doubleword (`RESERVATION_GRANULE`:
the A6 let an STREX through to the other word of it, and not to a word 128
bytes on), at whatever width the LDREX was; and a store of this thread's to
that granule between ends the reservation, whether the value it stores is
the one there or not. An LDM with a write-back that loads its own base keeps
the word it loaded, the base the lowest of its list, between or the highest.
TPIDRURW reads and writes, a word of the thread's register file, and VMRS
of a register other than FPSCR -- FPSID, MVFR0, MVFR1, FPEXC, which the A6
keeps from user code with SIGILL -- is no record the lowering makes, the
instruction not taken, where it was the move of FPSCR's flags into APSR's;
run, it is that SIGILL, the guest's handler's where it has one.
NEON's VMAX, VMIN, VPMAX and VPMIN are ARM's FPMax and FPMin, the host's
`fmax` and `fmin` (+0 the greater zero, a NaN the default one), VABD is
`fabd`, VCMPE raises IOC for a quiet NaN (`fcmpe`), VRSQRTE's estimate
raises no IXC, and VFP's conversions from fixed point round to nearest
whatever FPSCR's mode, and to fixed point raise IOC alone past a word's
range. The lowering takes SSAT16 and USAT16 (SSAT's
and USAT's records with `extra` bit 0), MSR of a constant (`extra` bit 2,
the constant in `imm`), and a logical instruction's constant that is a byte
its encoding rotated -- `ands r0, r1, #0x3f, #2`, which no assembler writes
-- as rotated (a ROR of it in the record's shift), so that with S it clears C
as ARMExpandImm_C does. And it takes what the A6 runs and no lowering took
before, each a record the interpreter answers and a block of the JIT's
walks: VCVTB and VCVTT (VCVT_F16), under FPSCR's mode and AHP as the host's
`fcvt` is under FPCR's; VCVT of a halfword's fixed point (VCVT_FIX with
`FP_FIX_HALFWORD`: the low half read, or written sign- or zero-extended,
past its range the nearest end and IOC alone); VACGE and VACGT (VN_CMP's
predicates 5 and 6, the host's `facge` and `facgt`); VQRSHL
(VN_QRSHL_REG); and VRECPE.U32 and VRSQRTE.U32 (the estimates of unsigned
words, the table looked up by the top nine bits). Each is said where it is
(`rust/crates/ios32-interpreter`, `ios32-lower`, the JIT's emitter), and
each was execute()'s otherwise. The records `--interpreter-diff`,
`--lower-diff` and `--jit-diff` hold were made against execute(), so those
three run with the answers execute()'s: one switch a process
(`rust/crates/ios32-ir/src/answers.rs`), on unless `IOS32_DEVICE_ANSWERS=0`,
which the C++ reads once (`ios32::setDeviceAnswers`), as `IOS32_FP_MODE=0`
is the floating point execute() had. What the iPhone answered is held by
`check_the_processor_answers_as_the_iphone_did`: tools/devprobe/cpu_replay.py
writes the CPU cases again -- the same tables' functions, assembled as the app's are, called on
the same frames -- `m32run --guest-frames` runs each by the interpreter and,
in build/m32run-jit, by the JIT, and every line is held to
`tests/data/devprobe_cpu_iphone5.jsonl`, the iPhone's -- of the build of
traps, too, the CP15 reads and writes, VMRS of the registers user code may
not read and TPIDRURW -- but for the loads into their own base (below the A6
raises SIGILL or adds the offset), where the user chose the era's answer,
and TPIDRURW written and read back across a sleep and a yield, which the
iPhone's kernel cleared in between and Purple Emulator's thread keeps. Each function
runs three ways: lowered where the engine arrives in it; from an image
`--build-image` made of a binary that holds the functions as the app's
executable does (`--guest-frames JOB OUT IMAGE`), walked from its function
starts as the launcher converts an app; and from that image in slices of one
step, the host raising every cumulative flag between two. The first alone
had all the lines the iPhone's while the app's own run, which is the second
and the third, differed in seventeen: the Thumb behind ARM's `mov pc, r12`
and `add pc, r12, #1` and the ARM behind Thumb's `ldr pc, [sp], #4`, which
the walk had read in the branch's own set ("How code is found"), and the
IXC a slice's end left in the flags of fourteen sweeps of VMLA.F64 and its
kin ("FPSCR's mode"). The lowering that made these records was revision 14
(`kLoweringRevision`; 13 took what an iPhone 5 runs, 14 the write to pc as a
branch to the walk), so that an image converted before is converted again.

**The scalar floating point, on record.** A fourth mode, `vfp`, is not drawn
from a seed. It assembles every scalar VFP instruction the interpreter runs --
the five two-operand arithmetic instructions, the four that accumulate and
the four that fuse, negate, absolute value and square root, both compares
with and without the register, every conversion between the two precisions
and the two integer kinds including VCVTR under each of FPSCR's four modes
and the fixed-point forms at eight fraction widths, every move, FPSCR read
and written, VLDR and VSTR with a literal, and the block moves in each
direction with VPUSH, VPOP and the deprecated forms that step a word further
-- puts each through `lowerRun`, and runs it from register files that hold
chosen values: quiet and signalling NaNs with payloads that tell them apart,
the two zeros, the two infinities, denormals, the largest and smallest finite
numbers, and the values a rounding or a saturation turns on. An instruction
with two operands meets every pair of some forty values and one with three
every triple of nineteen, eight of them NaNs, so each kind of NaN is in each
operand position against each other kind; each is run again with its
registers shared, and again under FPSCR's length and stride. Every register,
flag and stored byte that comes out goes into a digest a group, 158 groups
over some 180,000 cases, with a line more for what else two engines were
compared by case by case.

`tests/vfp_oracle.txt` is what the C++ answered: a group, its cases, its
digest. It exists because the source does not say. Which NaN a host addition
returns is its first operand's before its second's, and a signalling one
before a quiet one; which operand is first is the compiler's choice, made
where nobody reads it. `d + a * b` was compiled as the product plus d, so
VMLA answers the product's NaN where VMLS, compiled as d minus the product,
answers the accumulator's; `-(a * b)` is one host instruction with b before
a; `-d + -(a * b)` became that negated product minus d, so VNMLA turns the
sign of a product's NaN and leaves an accumulator's alone. Not all of that is
ARM's order -- its VMLA is the accumulator plus the product -- and all of it
is what guests have been running on. `vfp tests/vfp_oracle.txt` holds the
Rust to it and says which group is not as recorded, `vfp` alone prints each
group's digest, and `vfp list 'GROUP'` prints a group's cases one a line,
inputs and what they changed. `vfp record` made the record and is refused
now. A compiler that chose otherwise one day would have changed the C++'s
answers without a line of source changing, and this was where that would
show; the Rust writes each operation as the host's instruction, and no
compiler chooses. Since FPSCR's mode is the host's FPCR's ("FPSCR's mode"),
two of its groups -- a word converted to a single, which rounds by FPSCR's
mode as ARMv7's VFP does -- and its last line are the Rust's answers, made
again, and the groups "... under FZ1DN1 RN" and the rest are new: the
arithmetic, compares and conversions under the fifteen other modes, each
with the cumulative flags its cases raised in its digest. What execute()
answered is kept as `tests/vfp_oracle_mode_off.txt`, which `IOS32_FP_MODE=0`
is held to.

**The vectors, on record.** `neon` is the same mode for NEON
(`core/host/m32run/probe_interpreter_neon.cpp`), made before the Rust loop has a
line of it. It assembles every form the lowering takes -- the encoder was
written from the lowering's arms, and all 106 vector opcodes come out of it
but the register move, which capstone spells as VORR and which is run from a
record made by hand because an older image may hold one -- in ARM and in
Thumb, D and Q, at every lane size and kind the encoding has, by one lane of
a register at each index, and with every shift amount an immediate can name.
The two encodings are held to lower to one record but for the flag that says
which set it came from, and every fifth case is run from the Thumb one. A
float lane with two operands meets every pair of the singles the `vfp` mode
uses and one that accumulates every triple of the nineteen; an integer lane
meets every pair of sixteen to twenty values a width -- the ends of the
range signed and unsigned and what is next to them, the values a narrowing
clamps and the ones it lets through -- with each lane after the first paired
differently, so a wrong lane is a different number; a shift by register
meets thirty-two counts, either side of each width in both directions; each
form is run again with its registers shared, the destination of a widening
one being the pair its sources live in. Loads and stores are run at every
size, every alignment the form may claim, with the base left alone, moved
past what was transferred and moved by a register, from three addresses. 484
groups over some 730,000 cases, a second. Since NEON's float arithmetic is
answered under ARMv7's standard value ("FPSCR's mode"), the float forms run
from FPSCR 0x03000000 and their groups are the Rust's answers, made again;
and every float form but the variants that share registers runs again from
each of the sixteen values of FPSCR's mode, "VN_ADD.f32 under FPSCR 00c00000"
and the rest, which answer alike, lane for lane. `tests/neon_oracle_mode_off.txt` is the record as
execute() made it, which `IOS32_FP_MODE=0` is held to.

`tests/neon_oracle.txt` is what the C++ answered. Some of it the source
says and some it does not. The C++ fixed the operand order of a vector's
sum, product and fused accumulate with instructions written out, because the
same body compiled in two places had answered two ways; so a vector VMLA is
the accumulator plus the product and answers the accumulator's NaN, where
the scalar VMLA -- left to the compiler -- answers the product's. The lanes
the per-lane loop still runs (a pairwise sum, an absolute difference, the
Newton-Raphson steps) were left to the compiler like the scalar ones. A
float maximum is its second operand unless the first is greater, which is
neither ARM's VMAX nor the host's: a NaN on either side answers the second
operand, and -0 after +0 is -0. None of it is default-NaN mode, which is
what a device's NEON runs in; it is what guests had been running on here
until 2026-12-16, and what `IOS32_FP_MODE=0` answers
(`tests/neon_oracle_mode_off.txt`).

The app's C++ was compiled at -Os by Xcode and m32run's at -O2, and a record
of what one compiler setting chose is no record of the other. `interpreter.cpp`
compiled with the Makefile's flags at -Os and linked into an m32run in place
of the -O2 object made both records byte for byte, the 484 groups of this
one and the 158 of `vfp`: the records were the app's C++ as much as the
harness's.

**The lowering.** `rust/crates/ios32-lower` is the lowering: the reading of
capstone, every instruction's lowering -- the integer set, the scalar
floating point and NEON -- and the code map an image is built from. It moved
a slice at a time with the C++ it was written from beside it, behind the part
`lower`, and the C++ is deleted (`core/src/lower/disasm.cpp`, `ir/vfp.cpp`,
`ir/neon.cpp` and all of `ir.cpp` but two doors; the tag `cxx-last` has
them). The lowering does not decode
ARM: it reads what capstone 5.0.9 says of an encoding -- the instruction's
number, the text of its mnemonic and operands, the operands capstone lists --
and an image is byte for byte what it is because of that release's answers,
the wrong ones included. So the Rust calls the capstone the C++ called,
the one `m32run` and the app already link (built from the submodule
`third_party/capstone`; see "capstone and libffi"), through a binding written by hand
(`src/capstone.rs`, the only file of the crate that may hold `unsafe`): seven
functions, and of `cs_insn`, `cs_detail`, `cs_arm` and `cs_arm_op` the
fields that are read. The static library calls capstone and does not contain
it -- `cs_*` are undefined in `libios32_core.a` and resolved by whatever
links it, so a process has one decoder; only a crate's own test binary names
the library to link. Nothing past the binding sees a pointer: a decode is a
`Run` that owns capstone's array, an `Instruction` borrows its two texts
from it as bytes, and an operand is read out as a value whose kind is an
enum. The reference lowering reads a register out of an operand without
asking whether it is one, and `Operand::word` is where that is kept.

A C structure read at the wrong offset is no error anybody is told of, so
every number the binding relies on -- 106 sizes, offsets and enumerators --
is held three ways: the Rust asserts each against its own declarations
(`held!`), `core/src/lower/capstone_abi.h` has the same list and asserts each
against capstone's headers wherever the lowering's doors are compiled
(`core/src/lower/ir.h` includes it, and `ir.cpp` is in the app's build and in
`m32run`'s), and
`m32run --lower-format` prints the library's number beside the header's and
capstone's, then decodes a handful of encodings chosen for their operands
with the binding and with `cs_disasm` and compares every field. A decoder is
not opened on a capstone that does not say it is 5.0, and the refusal is in
words; the patch level is not something `cs_version` answers, and the
headers' 5.0.9 is asserted where they are included.

**The lowering's probe.** An image had to come out the same bytes whichever
lowering made it, and "the same" includes what nobody would write on purpose:
the reference fills a record a field at a time and, where it gives up part of
the way, some of what it had written stays in the record that comes out. A
second implementation written tidily would repair that and change the image.
So a differential was made before any instruction moved: `m32run
--lower-diff` (`core/host/m32run/probe_lowerdiff.cpp`) put the same bytes
through both lowerings and compared every record's sixteen bytes, and before
the C++ went its answers were written down (`tests/frozen/lower.txt`, see
"Frozen answers"). There is one lowering now, and the probe asks it and holds
it to that record:

- `gen N SEED record | RECORD | list NAME` takes machine code from the
  encoder `--interpreter-diff gen` draws from
  (`core/host/m32run/guest_encoder.cpp`, one file both include), so the
  lowering is held on what the engines are run on.
- `words N SEED ...` takes words nobody assembled: random ARM words, and runs
  of random Thumb halfwords with an `it` put in front of some. Most of that
  is no instruction, or one read from the middle of another, which is where
  a lowering gives up part of the way; code that is what it says would not
  show a leak.
- `frozen-image MACHO ...` is the build's own path. `lowerCodeOf`
  (`core/src/lower/code.h`, which only m32run links) is the build up to the point a file is laid
  out, and its answer -- the code map's span, its four bitmaps, what the walk
  counted, the records and the pc map -- is a line a part.
- `decode FILE...` holds what is under the lowering: every code section
  decoded by the Rust binding and by `cs_disasm`, in both sets, with and
  without capstone's filler, and every field of every instruction compared.
  It is two readings still, and `--tamper record|count` spoils one.
- `bytes HEX arm|thumb ADDRESS [N]` lowers one run and prints each
  instruction with its record.

After `record` a mode prints its lines; after a record's path it holds
itself to them and says each line that is not the record's; `list NAME`
prints what one line is of, a run at a time with its bytes and its records,
which is how a line that moved is read. `--tamper record|count|map|pcmap`
spoils an answer and `--mutate KIND` has the lowering commit a fault, which
is how the suite knows a hold is one. `runs`, which put every code section
of an image through `lowerRun` from every place an instruction could start,
`image`, which compared two builds, and the timings needed two lowerings
and went with the second; every fault `runs` showed, gen or words shows.
`tools/compat/lower_corpus_diff.py` puts the executable and the libraries of
every archive of a corpus to `frozen-image`, and writes or holds a line an
archive, as `macho_corpus_diff.py` does for the reader.

**The integer instructions.** The integer set is the `mnemonic` and
`integer` modules of `ios32-lower`. The lowering goes by
capstone's text -- a number does not tell `adcs` from `adc` -- so a mnemonic
is read first: the stem, found by taking a condition and an `s` off only
where what is left is a stem that is known (`mls` ends in `ls`), and looked
up in one table that is the reference's `_KNOWN_STEMS` and its tables of
opcodes together. What the table answers is a `Form`, an enum with a variant
for each way operands are read -- `Arithmetic { op, reads_carry }`,
`Memory { op, access, pair }`, `Block { access, mode }` -- carrying an `Op`
of `ios32-ir` and never a number. Each form has a function that matches the
operands' shape with a slice pattern (`[rd, rn, second]`, `[rd, second]`) and
fills a `Draft`, a record whose registers are `Option<CoreReg>` and whose
shift is an `Option<ShiftKind>`; "not taken" is `None` out of any of them,
and the sixteen bytes are made in one place at the end. No match on an enum
has an arm for the rest, and `lowered_here` names all 289 opcodes, so an
opcode added to `ir_opcodes.def` does not build until somebody has named it
there.

Three things the reference does are kept on purpose and said where they are.
It reads a register out of an operand without asking what the operand is
(`loosely`, over `Operand::word`). It asks that the registers of some forms
be core registers and not of others (`rrx`, the plain multiplies, the bit
fields). And where it resolves `mov r0, pc, lsl r3` to a constant it leaves
the shift in the record -- the kind, the register, the flag that says there
is one -- beside a constant it was never applied to
(`Draft::keeps_the_pc_as_a_constant`). No compiler writes that form; code
read in the wrong set is full of it, and an image holds such records.

The callers call the library. Code lowered where the guest arrives is one
call of `ios32_lower_run` (`Interpreter::lowerOnDemand`), and a build's code
is one call of the Rust lowering inside the Rust build (`build.rs`); the
doors of C++ there were (`lowerRun`, `lowerBytes` in `core/src/lower/ir.cpp`,
`lowerCode` in `core/src/lower/image.cpp`) are deleted, and the fault
`--mutate` asks for is the process's (`ios32_lower_set_mutation`). Every instruction is the
Rust's, a record of the form it names or of not being taken: the door back
to the C++ an instruction at a time that there was while the floating point
and NEON moved -- an outcome that said "not mine", and a callback a run
handed a `cs_insn` to -- was counted over a corpus of 3,725 archives in
every mode of the differential, reached by none, and taken out before the
C++ itself was.

**The scalar floating point.** A mnemonic that begins `v` or `f` -- the
deprecated `fldmiax` and its three kin are VFP like the rest -- is the `float`
module's (`src/float.rs`, `src/vfp.rs`). Its stem is found as the reference
finds it: the text before the first dot, with a condition taken off only
where what is left is a stem (`vmls` ends in `ls`) and nothing else, since no
stem of these takes an `s`. Which stems there are is the scalar forms' table
and NEON's together -- the reference's `_V_STEMS` exactly -- so a mnemonic of
NEON's still loses its condition. A stem names a list of forms, in the
order the reference tries them -- `vcvt` is `Convert` and then
`ConvertFixed` -- and a form says which operands it admits, which is all that
decides whether it is the one tried: the first that admits them lowers or
refuses, and a refusal goes on to NEON. The datatypes after the dots are read
once into a `Datatypes` of `Datatype`s, an enum of the spellings the forms
ask about (`f32`, `s16`, the bare `8` of `vtbl.8`) and one for every other, and
a conversion's two sides are an `FpKind`.

**NEON.** `src/neon.rs` has a form for each way NEON's operands are read --
`Elementwise { op, bitwise, by_scalar }`, `MultiplyLong(op)`,
`SaturatingShiftRightNarrow { rounding, unsigned_out }`,
`Structure { access, members }` and forty-six more -- and a stem names them
in the reference's order: `vmov` is `LaneToCore`, `CoreToLane` and `Move`,
`vcvt` is `Convert`, `ConvertHalf` and `ConvertFixed`. A register is a
`VecReg`, a double or a quad named by its first double; the lanes a datatype
names are `Lanes { size, kind }`, a `LaneSize` and a `Kind`, and what a
record's `extra` says of them is made in one place. What capstone says only
in its text -- the lane of `vmul.f32 q8, q9, d0[1]`, the empty brackets of
`vld1.32 {d0[], d1[]}, [r0]` -- comes from the operand text read once into
values (`src/text.rs`), the first time a form asks: registers with their files
and subscripts, lists, immediates as capstone prints them, shifts, memory
operands with their alignment and write-back. Most forms never ask, and the
first read is of the operands asked about, the first, the last and the first
list. The C++ scanned the bytes for brackets, and the crate's
tests hold the reading's three answers to such scans over every text capstone
prints for a few hundred thousand random words in each set.

The record of an instruction no form takes is `VFP_TODO`, or `NEON_TODO` for
one that is a vector's, with capstone's number in `imm` -- and with what the
forms that refused it left behind. The reference fills a record a field at a
time and does not take back what it wrote when a form gives up part of the
way: a structure load whose list it refuses after it has written the lanes and
the write-back -- `vld4.16 {d30, d0, d2, d4}, [r0]!`, a list that wraps past
d31 -- comes out `NEON_TODO` with both. A form says what it leaves, by name, in
the `Left` it refuses with; only the transfers, the block moves and `vmov` of
the scalar forms and four of NEON's leave anything, and nothing else of an
attempt reaches a record.

**The code map.** Which addresses of a binary's __TEXT are instructions, and
in which set, is `src/map/` of the crate, from the view of the Mach-O reader
of `ios32-macho`, through the handle the reader opened. The reference is
still `tools/m32/disassembler.py`, and each
heuristic is a function named for the reference's: `seeds` has the code
ranges, the function starts with the static constructors and the entry, the
stubs and gcc's switch helpers by name and by their words; `walk` the
descent, the literals and what an `adr` names, and the pool exits; `tables`
the jump tables of each shape, the bounds check in front of them, the tables
the image does not hold and the calls through a register a literal loaded;
`sweep` the sweep and what the walk takes from it afterwards -- ARM and Thumb
entries a swept `blx` names, RVCT's relative init tables, Thumb pointers in
literals -- and last the IT blocks read out of constants, given up unless code
runs straight into the word. The map is
bitmaps over the executable range (`Bits`, a `Vec<u64>` with the window's
base), as the C++'s were, and no decode outlives the question it answers:
`reader` opens a capstone session for each, and an instruction the walk reads
while it decodes others is a `Held`, the instruction kept with the session it
came out of. The IT cover is a `BTreeMap`, and the one place it is gone
through -- the blocks given up -- goes in address order, as the C++ did at
the end over its hash map; what is given up does not depend on the order
either way. What the map counts is `Stats`, the eleven counters the C++ kept;
a refusal is a `Refusal` in the words the C++ refused with, and the tables
whose size a binary's numbers
decide are reserved with `try_reserve`, so a bitmap that cannot be had is
"out of memory building image" and not an abort. The walk reports its
progress through the build's callback, a C function the caller passes with
its context (`Ios32ImageProgress`), which cannot throw. A
binary's code is made in one call, `ios32_lower_code`
(`src/code.rs`): the map, then the second pass -- every
address the map recorded decoded again as it was recorded, lowered in the set
it was recorded in, a swept record marked and never let displace a walked one
from its halfword -- and the pc map. No record depends on another but for its
number, so the second pass is cut among up to four threads, a share of 32,768
instructions at the least, and makes what one thread makes
(`the_records_are_the_same_however_many_threads_make_them`). The sweep's search
for a constant made pc-relative asks each address's word whether it can be an
`add` of the pc before the address is decoded again. The two took a third to
two fifths off a build: libxml2 for armv7 in 0.42 s where it was 0.76. The
layout of the file stays in
`image.cpp`, which writes the image from the Rust's records where they lie
and asks `lower::codeRanges` (there too, since the C++ map went) for the
sections it lays out; `lowerCodeOf` copies the records into the
`LoweredCode` the probe digests.

`m32run --lower-diff --mutate KIND` has the Rust commit one fault, to show
the record would say so; `m32run --lower-diff mutations` lists them. Which
modes caught each while there were two lowerings to compare -- `gen` and
`words` of 60,000 records with seed 7, `runs` over the first 32 KB of each
section of the staged image, `image` of the staged binary. The `gen` and
`words` columns are also which holds of the record fail today
(`check_the_lowering_answers_as_on_record`); `runs` and `image` are as they
were measured, and went with the C++:

| fault | what the Rust does wrong | gen | words | runs | image |
| --- | --- | --- | --- | --- | --- |
| `adc-flags` | takes capstone's word for the S bit of `adc`, `sbc`, `rsc` | yes | yes | yes | yes |
| `literal-align` | resolves a Thumb literal load from the pc unaligned | yes | yes | yes | yes |
| `backward-adr` | leaves `subw rd, pc, #imm` a subtraction | yes | yes | yes | no |
| `index-sign` | tells a subtracted index by the scale alone | yes | yes | yes | yes |
| `rotated-imm` | does not make one operand of a rotated immediate's two halves | yes | yes | yes | no |
| `it-cond` | keeps capstone's condition on the record of an `it` | yes | yes | yes | yes |
| `unsupported-id` | leaves capstone's number out of a record not taken | yes | yes | yes | yes |
| `leak` | clears the shift the reference leaves beside a resolved `mov rd, pc` | no | yes | yes | no |
| `ldm-mask` | sets a block move's bits by place in the list, not by register | yes | yes | yes | yes |
| `thumb-flag` | does not say a record not taken was read as Thumb | yes | yes | yes | yes |
| `lane` | reads a lane subscript as nought | yes | yes | no | yes |
| `fldmx-word` | does not say `fldmiax` and its kin step a word further | yes | yes | no | no |
| `vcvt-fraction` | loses a fixed-point conversion's fraction bits | yes | no | no | no |
| `broadcast` | loads `{d0[], d1[]}` as whole registers | yes | yes | no | yes |
| `vext-bytes` | keeps `vext`'s immediate in lanes, not bytes | yes | yes | no | no |
| `vmvn-constant` | moves `vmvn`'s constant as printed, not inverted | yes | yes | yes | no |
| `stride` | takes a structure list's stride as one | yes | yes | yes | no |
| `vmrs-core` | lowers `vmrs r0, fpscr` as the move of the four flags | yes | no | no | no |
| `post-index` | takes capstone's word for a post-indexed structure's write-back | yes | yes | yes | yes |
| `todo-leak` | makes the record of what nothing takes from nothing | no | yes | yes | no |
| `todo-kind` | says `VFP_TODO` of what is a vector's | yes | yes | yes | no |

`leak` is the tidy lowering, and `gen` does not catch it: the encoder never
names the pc as a shifted operand, because no compiler does. `todo-leak` is
the tidy record of what nothing takes, and `gen` does not catch it either:
what leaves the lanes and the write-back behind is a structure list the
encoder would not assemble, one that wraps past d31. `words` catches both,
as `runs` did, which is what it is for. `vcvt-fraction` and `vmrs-core` are met
only where the encoder makes them; random words rarely spell either, and the
first 32 KB of the staged image has neither.

The code map has twelve faults of its own, after those (`Mutation::of_the_map`
says which are its). `gen` and `words` lower code with no map and meet
none of them; a build meets each where a binary has what the rule is about --
the staged binary for five, and for the other seven a binary made for the
purpose, whose build is on record with the staged one's
(`check_each_fault_of_the_code_map_has_a_binary_on_record`). Each is a
`frozen-image` hold that fails, on what was built or on how much
(`check_the_lowering_answers_as_on_record`):

| fault | what the Rust does wrong | gen, words | build of the staged binary | build of a binary made for it |
| --- | --- | --- | --- | --- |
| `unverified-dropped` | records an address of the sweep's without saying so | no | yes | -- |
| `sweep-wins-slot` | lets a swept record take a walked one's halfword of the pc map | no | no | yes |
| `table-length` | takes a tbb or tbh table an entry longer than its bound | no | yes | -- |
| `it-cover-lost` | records a walked `it` without naming what it covers | no | yes | -- |
| `literal-unmarked` | does not mark the word a pc-relative load reads | no | yes | -- |
| `prologue-in-it` | lets a swept IT block cover a `push {..., lr}` | no | no | yes |
| `adr-unnoted` | does not note what an `adr` takes the address of | no | yes | -- |
| `guard-over-span` | believes an ARM table's bounds check where the table is shorter | no | no | yes |
| `helper-by-name` | knows gcc's switch helpers by their names alone | no | no | yes |
| `starts-ignored` | walks into a listed function of the other set | no | no | yes |
| `pool-exit-undecoded` | takes the word past a pool for code though it decodes to nothing | no | no | yes |
| `swept-load-believed` | lets a swept load take the block of an `it` that code runs into | no | no | yes |

`sweep-wins-slot` is the rule no binary of the staged apps shows: the sweep
steps through a function at its own parity, so a swept record shares a slot
with a walked one only on the odd halfword of a code section that starts on an
odd address, which is what the binary made for it has. Of the staged apps,
the live `image` under each of the six of the 43 binaries up to 16 MB showed
`pool-exit-undecoded` on seven, `guard-over-span` on three, `starts-ignored`
on two and `prologue-in-it` on one; `helper-by-name` and `sweep-wins-slot` on
none. `swept-load-believed`, which came later, shows on none of them either:
the game it was found in is not one of those.

Time was measured while both lowerings stood, on the Mac the tools run on, by
turns in one process, with modes of the probe that went with the C++
(`bench-insn`, `bench`, `bench-convert`): one instruction lowered
with the decoding left out cost the C++ 120 to 213 ns and the Rust 75 to
135, the floating point's and NEON's among them; of those alone, which
`bench-insn` timed apart, the Rust's was 0.61 to 1.06 of the C++'s, the operand
text read only for a form that asks. A call of `lowerRun` over an image's
code, where capstone is most of the time, was 2 to 11% shorter; and of a
conversion, the pass that decodes each address again and lowers it was 3 to
9% shorter, which in the whole of one -- the code map and capstone -- is
within what a loaded host varies by. The code map is two thirds of a
conversion (0.57 of 0.86 s for the staged binary, 12.8 of 19.4 s for the 36.6
MB one), and the Rust's took what the C++'s did: 0.97 to 1.04 of it by turns
in one process, where two C++ maps came out 0.95 to 1.03 of each other; with
the records the Rust's too, a whole build was 0.89 to 1.04 of the C++'s, and a
build of the 36.6 MB binary retired 148.9 G instructions against the C++'s
151.5 to 153.1 G.

**The JIT.** The block JIT of `build/m32run-jit` is Rust:
`rust/crates/ios32-jit` is its emitter and its loop, behind the
Cargo feature `jit`. `ios32::Jit` (`core/src/jit.cpp`) is what stays C++, and
is the host's: it holds the process's code buffer, hands the Rust JIT an
`Ios32JitHost` that is the one callback to install a block, and tells the
interpreters it is for that their slices have a JIT -- every interpreter of
a session, or the one a harness made it for. The C++ emitter
and dispatch loop the Rust was written from stood behind the same class
while the part moved, chosen by `IOS32_RUST_CORE`, and are deleted; what the
two emitted, word for word, and how the two JITs' runs ended was the record
`tests/frozen/jit.txt`, which has been made again since, on purpose, where
the one JIT changed what it answers (below).

**The JIT's record.** The emitter is a function -- the records a fetch
answers from an address on, in; a block's arm64 words, its counts and the
opcode it declined, out (`ios32_jit_emit`) -- with nothing mapped, written
or run. Two emitters that give the same words give the same runs, so
`m32run-jit --jit-diff` (`core/host/m32run/probe_jitdiff.cpp`) held the
second to the first by its words, and holds the one to the record of them:

- `words IMAGE` asks for the block at every address of an image that has a
  record -- 213,212 of the staged image, in a third of a second -- and not
  at the function starts alone, because the loop enters wherever
  the last block left. `words IMAGE PC` prints that one block. A block is a
  stretch of one straight line, so the fetch the emitter is handed says with
  each record whether the instruction after it is fallen into from it: the
  image's own table for its records, and for a run of records made by one of
  the other modes, that it is one line from end to end.
- `gen N SEED` takes real ARM and Thumb from the encoder `--interpreter-diff gen`
  draws from, lowered and laid out as runs of one to forty records with a
  return after most, and asks for a block from every record of each.
- `fields N SEED` takes records nobody lowered; see the emitter, below.
- `cases` is a few blocks of records made by hand.

After a mode's arguments, `record` prints its lines, a path holds the run to
the lines of `tests/frozen/jit.txt`, and `list NAME` prints a line's blocks;
a hold prints one line of totals with a hash of everything the emitter
answered, the opcodes that ended blocks and why the emitter declined them.
The runs have a record too: `m32run-jit IMAGE --jit-diff mix|all --frozen
record`, a path or `list NAME` runs each function of the profile and of the
image's table by the JIT alone and digests what a second JIT was held to the
first in -- the stop, r0-r14, the flags, d0-d31, the scratch memory, how
many instructions ran, what was left to the interpreter and every counter
but the clock's (see "Frozen answers"). The Rust JIT was the C++ one's
equal in all of that on the 3,808 functions of the staged image's table and
profile, 637 of which fault in compiled code. What ended a block is folded
as the record has it: an opcode by its number, and none by the count of
opcodes there were when the record was made, 285, as the runs' refusals are
the first 285 opcodes' and any after them that was refused -- so an opcode
appended to `ir_opcodes.def` moves no line where it moves no word.

The record was made again when the JIT became an engine of the
interpreter's run, and every line of it moved but five of the cases: a
block hands a destination a register held back marked and whole where it
handed it back with bit 0 cleared (every block that ends in a return, so
every line that digests more than a few blocks); a block ends where its
straight line does and never between a compare and the conditional branch
the interpreter answers with it; and a run counts every instruction, ends a
slice where the interpreter would, and takes every arrival as the
interpreter does. The five cases that did not move are the ones with no
register in their way out and one line each: a branch, a conditional
branch, a Thumb call, a compare-and-branch on zero, and the refusal after a
register was taken.

The record was made a third time when a fault inside a block became the
interpreter's (below): a block load that loads its own base keeps the word
in a scratch register until the last word is in, which is one `mov` more
and another register in one load, and a function that faults leaves what
the interpreter leaves. No case has such a load with a word after the base,
and none of the cases' twenty-two lines moved; every line of `gen` and of
`fields` did, each a digest of hundreds of blocks with such a load among
them; eight of the image's fifty-three lines of words, which is where its
blocks with one are; and of the runs, forty-eight of the sixty-one lines of
the image's table and none of the profile's four -- the lines with a
function that faults in compiled code, where the registers, the count of
instructions and what was left to the interpreter are now the guest's own.

`m32run-jit IMAGE --jit-diff [mix|all|ADDR]` without `--frozen` is the live
comparison that stays: each function by the interpreter, by the generated C
where there is any, and by the JIT. Nothing differs between the JIT and the
interpreter: of the staged image's profile, 29 functions agree, none
differs and 1 is not reproducible, and of the first 1,500 of its table
1,487, none and 13. A check holds the counts where they are. (They were 28,
1 and 1, and 1,456, 31 and 13, while the JIT had a loop of its own: one
function's stand-in, `core/src/standins.cpp`, was run by the interpreter's
arrival and not by that loop, which ran the guest's own copy. And 1,457, 30
and 13 until a fault in a block was put back to the record it was in: the
thirty fault in compiled code, where the guest's registers were still the
host's when the page was missing.)

`--mutate KIND` has the JIT commit one mistake (`m32run-jit --jit-diff
mutations` lists the fifty-five; `core/include/ios32/jit.h`), compiled into
a checked instantiation of the emitter and of the loop
(`Emitter<true>`, `Jit<H, true>`; `check.rs` is `jit.h`'s list, and a test of
the crate reads the header to say so) and into nothing that is measured. It
goes with a hold, and the hold fails: `cases` notices each of the emitter's
forty-six but `ldrd-second`, which is of a line alone. `words` notices
thirty-eight of them in the staged image's own blocks; `lsr-zero` and
`asr-zero` show in `cases`
and `fields`, because no lowering records a right shift by nought;
`vmla-fused` and `vn-mla-fused` show in `cases`, `gen` and `fields`, the
image having no VMLA, the scalar one or NEON's of singles; and
`barrier-dropped`, a guest's DMB, DSB or ISB made no word as the emitter
made it until 2026-12-13, in `cases` and `fields`, the image having no
barrier and the encoder writing none ("The JIT that runs", below).
(`max-records` showed in `cases` alone while a record that read the pc
ended a block: no image at hand had a straight run of 193 records the
emitter took, and the staged one has now.)
`cache-tag` and `entries` are the loop's and show in the runs, and
`turn-fault`, the loop's third, in `--jit-faults` ("A block counts itself",
below, with the emitter's one of the turn, `turn-left`). Four of the
emitter's went with unit 7i, which gave every guest register a host
register of its own ("The guest's registers and flags between blocks",
below): `dest-first`, `load-in-skip`, `rollback` and `turn-flags` were
mistakes of a block that loaded what it read, allocated as it went and
found the flags in the state, and none of that is left to get wrong; the
loop's entry's `entry-flags` and the way back's `leave-order` are in their
place.
Three are of floating point -- `vadd-order`, `vmla-fused`, `vcmp-unordered`
-- and what each does to an answer is a NaN's payload, a last bit, the V of
an unordered compare: no run of the image's functions is handed the operands
that show one, and the oracle run through blocks is what does (below, "The
scalar floating point"). And three are of NEON -- `vn-lane-kind`,
`vn-mla-fused`, `vn-max-nan`: a sum of single lanes made as a sum of words,
an accumulate of single lanes rounded once, a maximum that answers its first
operand for a NaN. The first shows in four of the image's functions run a
slice at a time, and all three in NEON's oracle run through blocks ("The
NEON a compiler writes for scalars").
Three of the emitter's -- `rotated-imm`, `blx-lr`, `imm-shifted` -- are in
hundreds of the image's blocks and in no run of 1,516 functions, which is
the reason the words are on record. `--tamper word`, and `reg`, `memory` or
`stat` for the runs, spoils the answer to show the record is looking.
`bit0` is what it was by another route: a destination a register held is
handed back as an address is, unmarked and with its bit 0 on it.

**The JIT's emitter.** Its words were the C++'s on every block asked for:
the 213,212 addresses of the staged image, 3,210,593 words with one hash on
both sides; three million records from the encoder under three seeds; and
`fields`, a mode made for an emitter written again -- records nobody
lowered, every field drawn within what it can hold, six million of them --
which walks the branches no image reaches.

It is the C++'s algorithm and not its shape:

- `a64.rs`: an instruction is a variant of `enum A64` with typed operands --
  a host register `X`, a `Cond` of fourteen with `inverted()`, `Shifted`,
  `Sum`, `Logic`, `Field`, `Access`, a guest register, a flag -- and `encode`
  is the one place a word is made. An alias is a function that answers the
  form it is an alias of (`A64::mov`, `lsl`, `bfi`, `cmp_zero`). The C++ had
  thirty-eight functions returning `uint32_t` and registers that were `int`s,
  minus one for "none".
- `cache.rs`: where each guest register lives, `HOMES`: a host register of
  its own, the same in every block -- `x6` to `x17`, then the callee-saved
  `x19` to `x21`; a guest register is a `Guest`, which the pc cannot be made
  into. Until unit 7i it was a register cache, a `Copy` value of fifteen
  slots, each `InState`, `Clean(X)` or `Dirty(X)`, that handed host
  registers out in the order a block first touched guest registers.
- `form.rs`: `form(op)` is the one match on an opcode, with no arm for the
  rest: a hundred and forty-four opcodes name the shape they are emitted in
  and the other 145 are named in four `=> Form::Interpreter(Family::...)`
  arms, a family an arm (the long multiplies, bit fields and doubleword
  transfers were a fifth until 7g took them) -- what is left of the scalar
  floating point; what is left of NEON's loads and
  stores, an element at a time; the rest of NEON; everything
  else -- so an
  opcode added to `ir_opcodes.def` does not build until it is put in one or the
  other. A family is what one piece of work would take, and what the
  interpreter walks for a JIT is counted by them (`tally.rs`). `implemented`
  is read off the same match, where the C++ kept a second list beside its
  switch; `Jit::implemented` is that answer.
- `tally.rs`: why an instruction of a slice was the interpreter's and not a
  block's (`Cause`, fourteen of them), what the JIT keeps of that for a
  record a walk begins at (`Why`), and the sum of what the session's
  interpreters counted (`Sums`). See "What a session's JIT did" below.
- `emit.rs`: an instruction is emitted or refused whole. A refusal is `Err`
  with one of eighteen reasons, taken with `?`; what the instruction had done
  by then is undone by value -- the words cut back, the state (where the
  flags are, and what a block notes of its floating point) the copy taken
  before -- where the C++ restored a list
  of thirteen fields that its comments called the file's bug history. How a
  block leaves is an `Exit` that carries its own operands (`To`, `Reg`, `If`,
  `RegIf`, `Zero`). The emitter keeps its two buffers between blocks.

What it kept of the C++'s shape was what the words were: the three runs of a
block (callee-saved pushes, cache loads, body), the order host registers are
handed out in and operand two before the destination, the limits of 192
records and 4,096 words. The limits are what is left of it since unit 7i.

What it has that the C++'s had not is what running under the interpreter's
run takes, each a thing the interpreter does and the emitter did not:

- *A block is a stretch of one straight line.* It reads an iterator of
  records, each the one the record before falls into (`Place::line` of the
  interpreter's crate over the image's table at run time), and not a map
  from addresses: where the table says the next instruction is no
  fall-through, the block ends, and what runs next is an arrival. `Emitted`
  carries a `Shape` for the loop: the bytes the block spans, whether the
  line goes on past it, the set its records are in, and the compares in it
  the interpreter would have counted as fused.
- *The slide.* A record of a library holds the addresses the image was
  built with, and the interpreter adds the image's slide to a branch's
  target, to an address the lowering folded into a move, and to a literal's
  address. So does the emitter (`slid`, `moved`), and for an image at nought
  the words are the words on record. It added nothing before, and every
  block of a library branched and loaded as if the library were at nought.
- *The instruction set at an exit.* A destination that a register held --
  `bx`, `blx`, a load or a pop of the pc, an ARM `mov pc` -- is handed back
  whole, bit 0 and all, under a mark in bit 32 of what the block answers
  (`BY_VALUE`; `orr x0, x0, #0x100000000`; where the exit is conditional
  the block has a way out for each side, "Blocks that go to each other"
  below), and the loop notes the set the bit names for the next arrival,
  as `execute` does. The block cleared the
  bit and the loop looked up whatever record the map had. `blx` to an
  address names the other set and a Thumb write of the pc Thumb, by the
  block's `Shape`.
- *A compare and its branch.* The interpreter answers an unconditional
  compare and the conditional branch after it as one step of two
  instructions, and asks nothing between them -- not whether the slice is
  spent, not whether anybody has arrived at the branch. A block never ends
  between the two: the branch is taken into it past the limits and past the
  mark of an unverified record, so a block may be 193 records.
- **The pc as an operand.** The pc is no register of a block's -- nothing
  keeps it while a block runs -- and a record that named r15 ended its
  block, with the reason `the pc as a register`. It was the first reason in
  integer code by far: Thumb code adds the pc to reach every global (`add
  r0, pc`), ARM code loads through it with an index (`ldr r0, [pc, r1]`) and
  jumps through a table by adding to it (`add pc, pc, r0, lsl #2`). Of the
  staged image's 213,212 block starts 56,601 ended at such a record, and of
  the profile's mix 3.7% of the instructions were walked for it, a record a
  walk, each walk cutting a block in two.
  What a record reads of the pc is a number known when the block is made.
  The interpreter writes r15 before each record it runs (`pc_operand`,
  `rust/crates/ios32-interpreter/src/run.rs`: the record's address with bit
  0 off, and eight more in ARM or four in Thumb), and every arm reads it
  from there with no alignment -- where an instruction aligns the pc, a
  literal load or an `adr`, the lowering has worked the address out and the
  record holds it, with no register (`IF_ABSOLUTE`). A block is made at the
  address its records run at, so an image's slide is in the number already.
  So the emitter puts it in a scratch register (`Emitter::reads`) where a
  record reads the pc: as either operand of a sum, a bitwise operation, a
  test or a move, as what a shift by a constant shifts, as the base or the
  index of a load or a store -- an access like any other, with its line --
  as the value a store stores, and as the register `bx` leaves by. A base
  that is the pc with a constant from it is one number, and has no guard in
  front of it where that number is outside the null page. A sum or a
  bitwise operation into the pc, under no condition and setting no flag,
  ends its block by the value, as `mov pc` does (`leaves_by`): in ARM
  marked, with the set in its bit 0, and in Thumb the address in Thumb; the
  interpreter's arm returns before it would set a flag, so none is set.
  What is still `Refused::Pc`, which now reads `the pc where no form takes
  it`: the pc written by an instruction that is no move, sum, bitwise
  operation or load of a word, or written with the flags (the return from
  an exception); read by a multiply, a divide, an extension, a count of
  zeros or a `cbz`; the base of a block move, or of an access that writes
  it back; and the register `blx` calls through. Each is unpredictable or
  nothing a compiler writes, and no record of the staged image is one: its
  blocks are 192,746 of 1,146,657 records where they were 178,718 of
  731,952, and nothing in it ends a block for the pc. A computed pc under a
  condition is refused as it was (`a computed pc under a condition`).
  One mistake more for the record to notice: `thumb-pc`, the pc read eight
  ahead in Thumb, which the interpreter's differential has too. Held to the
  interpreter a slice at a time, 445 of the image's 3,926 functions differ
  with it.

- **The scalar floating point.** The emitter was integer only, and a
  function of doubles ran no faster through the JIT than interpreted: the
  staged image's function of scalar doubles was walked for 60.7% of its
  instructions -- a load of a double, an add, a multiply, a store -- in
  57,129 walks a call, with a block of 2.2 records between two walks, and a
  walk costs what its records cost the interpreter and some eighty host
  instructions more. It
  is the host's own now, an instruction for an instruction, and what
  decides the rest is the order of the operands: the host answers its first
  operand's NaN before its second's, so each host instruction is given its
  operands where the interpreter gives them (`fp_arith32`, `fp_arith64`,
  `rust/crates/ios32-interpreter/src/vfp.rs`; `Emitter::float_arith`), and
  `tests/vfp_oracle.txt` is the record of what that answers.
  What a block takes (`form.rs`, thirty-one opcodes; `a64.rs` has the forms,
  each held to an assembler's word by a test of the crate): VLDR and VSTR, a
  guest access each with its line, a literal's address with the slide and
  the pc as a base the number a record reads there; VLDM and VSTM, an
  access a register with a line each and the base written back after the
  last -- each load with the null-page guard in front of its first access; the six moves between core registers and float registers, which are
  words of the state read into a guest register's host register or written
  from it; VMOV between float registers, as bits, and of a constant; VADD,
  VSUB, VMUL, VDIV and VNMUL, which is `fnmul` of rn by rm; the four that
  accumulate as two instructions, the product rounded before the sum (VMLA
  is d plus the product, VMLS d plus the negated product, VNMLA the negated
  d plus the negated product, VNMLS the negated d plus the product, the
  negation of d an `fneg`, as the interpreter's; where the answers are
  execute()'s, its orders); the four fused ones as one; VNEG and
  VABS, which turn and clear the sign bit whatever the rest is, and VSQRT;
  VCVT between the precisions and to and from a word, through a double as
  the interpreter converts -- toward nought, saturated, a NaN nought; VCMP;
  and VMRS APSR_nzcv.
  The guest's float registers are in the state, and every record that writes
  one writes it there: there is no write-back, and nothing for a fault to put
  back. Beside that a block keeps a float cache (`floats.rs`, unit 7m): which
  host register -- `v16` to `v31` and `v4` to `v7`, none of them the caller's
  -- holds the value of which guest D register, or of a single whose D
  register has none, so that the record after reads the register and not the
  state. That spares a store and a load of the same bytes back to back, which
  the host waits on, and above all a load of a double just after a store of
  one of its singles, which waits for the store to reach the cache: a
  compiler's `vldr s0` and the `vmul.f32 d16, d0, d4` after it, the NEON it
  writes for scalars. A single written into a double the cache has goes into
  its lane (`ins`) as well as into the state; a double read where the cache
  has a single of it is the two put together (`zip1`), with the half it does
  not have read from the state, where it was not just stored; a Q register
  is its two D registers put together. The bits above a value are whatever
  the host instruction left there, and every record that reads from the
  cache reads lanes it names. The cache is emptied after a record that
  writes floats it is not told of (`FloatUse::Behind`: the permutes, the
  widening and narrowing forms, the rounding shift, a load of structures)
  and after any float record under a condition, whose skip may have jumped
  over what it would have put in a register; it is empty where a block or a
  turn begins, and it is part of the state a refused record puts back. Two
  mistakes of `--mutate` are of it, `float-behind` and `float-skipped`.
  A compare is the host's `fcmp`, and its four flags a byte each of FPSCR's
  in the state. `fcmp` takes the host's NZCV: where the guest's own flags are
  there they are kept over it (`mrs`, `msr`), and where they are in the
  state, what the compare left is left -- so the `vmrs` that follows a
  compare, which is how every compiler reads one, has no word of its own:
  the host's NZCV is the guest's from there (`State::compared`, which holds
  for the one record after a compare). A `vmrs` anywhere else copies the
  four bytes that are one word to the four that are one word, or gathers
  them into the host's NZCV where the guest's flags are there.
  *A block not entered.* FPSCR's length and stride make one record of
  arithmetic several instructions, on a run of registers that wraps inside
  its bank (`fp_op_vector`); hand-written assembly of the VFP era sets them,
  and the interpreter asks at every such record. A block is emitted for the
  scalar case, so a block that holds one -- a move between float registers,
  one of the three of one operand, arithmetic that is not fused
  (`Form::steps_under_a_length`, which is the interpreter's
  `Vfp::steps_under_a_length`) -- asks once, in six words in front of its
  pushes: FPSCR's bits 16 to 18 and 20 to 21, and with either set it answers
  `NOT_ENTERED` (bit 33 of what a block answers, beside `BY_VALUE`) having
  changed nothing. The loop walks the block's records and no further, and
  counts them under a cause of their own ("The JIT under the interpreter's
  run"). Nothing a block takes writes FPSCR's length or stride -- VMSR is
  the interpreter's -- so what was asked holds to the block's end. A block
  that holds anything FPCR answers asks, in the same words, that FPSCR's
  mode is in the host's FPCR and not pending (bit 28 of the field, bit 12
  of what the question masks; "FPSCR's mode"), and one that asked nothing
  of the length asks that alone. A block
  that holds NEON's float arithmetic asks FPSCR's mode in the same words,
  one more: its bits 16 to 25 are to be FZ and DN alone, with no length,
  no stride and rounding to nearest, the mode NEON's float arithmetic runs
  under whatever FPSCR says and the host's FPCR has only under that mode
  ("FPSCR's mode"); its records are walked under any other, each between
  two writes of FPCR.
  What is left to the interpreter (`Family::VfpArithmetic`, and one reason):
  VCVT to and from fixed point, which scales in double on the way; the VCVT
  that rounds by FPSCR's mode (`a conversion rounded by FPSCR's mode`);
  FPSCR read into a core register and written from one; and a block move of
  float registers that writes back to the pc, which is refused for the pc. `IOS32_FPWATCH` is a report
  the interpreter makes where it makes a single, so a slice with it set is
  not the JIT's at all.
  *The oracle through blocks.* `m32run-jit --interpreter-diff --blocks vfp
  tests/vfp_oracle.txt` runs every case of the scalar oracle with its record
  as a block: the block the emitter makes of the one record at the case's
  address (`ios32_jit_emit`), installed once a record and called as the loop
  calls one, on the case's register file. What it left is digested as a
  step's leavings are, and the 158 groups answer the record's digests: of
  the 179,217 cases 174,555 ran as a compiled block, 2,100 were walked
  because the block asked FPSCR and was not entered (the 28 groups under a
  length whose record is several), and 2,562 were the interpreter's because
  the emitter takes no form of the record, by opcode in the totals (VCVT_FIX
  1,894, the VCVT that rounds by FPSCR's mode 648, VMRS and VMSR of a core
  register 10 each). A case stepped is not counted as compiled. The record's
  last line, what a memory watch was told of each case's stores, is not made
  through blocks, which tell no watch. `--jit-mutate KIND` has the emitter
  commit one of its mistakes there: `vadd-order` moves VADD's four groups
  and no other, `vmla-fused` VMLA's, `vcmp-unordered` VCMP's eight.
  What it comes to (`--bench-jit`, a call; `IOS32_ENGINE=jit build/m32run-jit
  IMAGE --classes 0 --bench-mix` for the mix): the function of scalar
  doubles runs none of its 424,638 instructions interpreted where 257,738
  were, in 36,288 blocks of 11.7 instructions for 77,166 of 2.2 with 57,129
  walks between them, and 5.7 million host instructions a call for 36.3
  million; the image's two functions of singles, whose arithmetic is NEON on
  D registers, walk 494 of 2,353 and 59 of 206 where they walked 1,326 and
  147, all of what is left of it NEON; and the profile's mix interprets
  0.4% of its instructions for 1.9%. Of the staged
  image's 213,212 block starts the blocks are 201,884 of 1,258,075 records
  where they were 192,746 of 1,146,657, and the emitter takes 95.9% of the
  image's instructions for 91.6%.

- **The NEON a compiler writes for scalars.** A compiler's float code is as
  much NEON as VFP: `vadd.f32 d0, d1, d2` for a sum of singles, `vmul.f32
  q8, q9, q10` in a decoder's transform, `vld1.32`/`vst1.32` for a matrix's
  rows, a `vdup` and a `vmov` of a lane around them. With the scalar forms
  taken, that was what the staged image's two functions of singles still
  walked (494 of 2,353 instructions a call and 59 of 206), and what an audio
  decoder is made of. The emitter takes it now, as the host's own vector
  instructions on `v0` to `v3`, in the interpreter's instruction order
  (`neon.rs`: `singles`, `bitwise` and the arms of `rest`), which
  `tests/neon_oracle.txt` is the record of.
  What a block takes (`form.rs`, twenty-four opcodes; `a64.rs` has the forms,
  each held to an assembler's word): VADD, VSUB and VMUL of singles on a whole
  D or Q register, the first operand first; VMLA and VMLS as two
  instructions, the product rounded and then the accumulator plus it or less
  it -- so of two NaNs the accumulator's is answered, where the scalar VMLA
  answers the product's -- and VFMA and VFMS as one, the second factor
  first; VMAX and VMIN as a compare and a select (`fcmgt`, `bsl`) that
  answers the second operand unless the first is greater, or less, which is
  neither ARM's maximum nor the host's `fmax`: a NaN on either side answers
  the second. The last operand of any of them may be one lane of a D
  register, spread to every lane (`vmul.f32 q0, q1, d2[1]`). VAND, VORR, VEOR
  and VBIC and the move between registers, on the bits whatever the lanes;
  VNEG and VABS, of singles the sign bit and of integer lanes the host's
  `neg` and `abs`; VCVT between lanes of singles and of words, as the host
  converts -- toward nought, saturated, a NaN nought, and to the nearest
  single. Integer lanes of the arithmetic are taken where the record is one
  host instruction however a lane is read: add, subtract, multiply and the
  two accumulates (`add`, `sub`, `mul`, `mla`, `mls`). VLD1 and VST1 of one
  to four whole registers, a guest access a register with a line each, the
  base alone, moved past what was transferred, or moved by a register --
  written back after the last access. VDUP from a core register and from a
  lane, and VMOV of an immediate, which is a pattern of thirty-two bits
  known when the block is made; a lane to a core register, which is the word
  of the state the lane is in and for a lane narrower than a word its bits,
  signed where the record says so; and a core register to a lane, which
  writes the lane's bytes of the state and no others.
  A D operand is loaded with nought above it and its low half stored, as the
  interpreter loads and stores one (`ldr d`, `str d`); a Q operand is sixteen
  bytes of the state, which begins eight bytes into a sixteen, so the scaled
  `ldr q` reaches none of them: d0 to d14 by the unscaled form, and the rest
  by an offset in a scratch register (two words). Nothing is kept in a host
  register from one record to the next, as for the scalar forms.
  *A load reads every register before it writes any.* The interpreter's
  VLD1 does, so that one which faults has changed nothing; a block's reads up
  to four registers into `v0` to `v3` -- the fourth host register is there
  for this record alone -- and writes them to the state after the last
  access. A store stores as it goes, and what was stored before a fault is
  stored again when the interpreter runs the record again. A load has the
  null-page guard in front of its first access, of the base, the lowest
  address it reads, as the interpreter asks it of every load; a store none.
  What is refused, with a reason of its own (`NEON lanes or operands the host
  has no one instruction for`, `Refused::Vector`): a minimum and a maximum of
  integer lanes, which are by how a lane is read; a product of sixty-four-bit
  lanes, which the host has not; a conversion that is not between singles and
  words; float lanes that are not singles; and the records no lowering makes
  -- a Q operand named by the last D register, a lane past the end of its
  register, a load of no registers or of more than four. What is left to the
  interpreter by opcode (`Family::Neon`, three since unit 7j took the
  structures of two): one element loaded to a lane, stored from one or loaded
  into every lane. The rest of NEON is `Family::NeonRest`, sixty-three
  opcodes since 7j took fifteen of its seventy-eight (the next item), and
  sixty-four with VQRSHL's (December 2026): VEXT, the compares, the shifts
  but the rounding one, the saturating arithmetic, the estimates.
  *The oracle through blocks.* `m32run-jit --interpreter-diff --blocks neon
  tests/neon_oracle.txt` runs every case of the NEON oracle with its record
  as a block, as the scalar oracle is run, and the 484 groups answer the
  record's digests: of the 729,615 cases 204,386 ran as a compiled block and
  525,229 were the interpreter's, by opcode in the totals -- 12,320 of an
  opcode the emitter takes, the minimum and the maximum of integer lanes;
  4,816 of the five that are left of the loads and stores; and 508,093 of the
  rest of NEON. `--jit-mutate KIND` has the emitter commit one of three
  mistakes there: `vn-lane-kind`, a sum of singles made as a sum of words,
  moves VADD's group of singles and no other; `vn-mla-fused`, an accumulate
  rounded once, VMLA's two of singles; `vn-max-nan`, a maximum that answers
  its first operand for a NaN, VMAX's of singles.
  What it comes to (`--bench-jit`, a call): the function of singles of 2,353
  instructions walks 2 of them where it walked 494, in 78 blocks of 30.1
  instructions for 399 of 4.7, and 42,775 host instructions a call for
  149,257; the one of 206 walks 1 for 59, in 9 blocks of 22.8, and 7,551
  host instructions for 19,430. The profile's mix has no NEON to speak of and
  is what it was. By the plan's static measure the emitter refuses 7.7% of
  the records of an audio decoder's transform where it refused 58.7% -- what
  is left is the permutes -- and 0.3% of a matrix multiply for 82.5%.

- **The rest of NEON, by census (unit 7j).** With the NEON a compiler writes
  for scalars taken, a phone's session of an image that decodes video and
  audio with CRI's middleware still walked 4.8% of its 6.8 thousand million
  instructions for "other NEON". Counted over that image (every record a
  block begun at refuses, by form) and by its functions called from the
  harness (`--bench FN:N:A0,A1,...`), that is a
  video decoder's motion compensation -- VRHADD of unsigned bytes, VADDL of
  them, VRSHR #2 and VRSHRN #2, VUZP -- and its inverse transform -- VMULL and
  VMLSL by one lane, VQRSHRN #13, VTRN, VSWP, VRSHR #6 -- and the audio
  decoder's transform -- VREV64 of words, VUZP, VZIP, VTRN, VSWP and VLD2.
  Each is now the host's own instructions, first in the interpreter
  (`simd.rs`, the item on NEON in the loop) and then in a block, in the
  interpreter's instruction order: `vector_halving`, `vector_permute`,
  `vector_widen`, `vector_narrow`, `vector_rounding_shift` and
  `vector_structures` (`form.rs`: fifteen opcodes of the rest of NEON and two
  of its loads and stores, so a block took 142 opcodes and named 143 the
  interpreter's, until unit 7k took the table branches). A permute reads both registers and writes the first and
  then the second, on a D register's arrangement or a Q register's (`uzp1`
  of `.8b` is not the low half of `uzp1` of `.16b`); a reversal is `rev64`,
  `rev32` or `rev16` on the whole register, a container of one lane a move.
  The widening forms are the host's of the low halves (`uaddl`, `uaddw`,
  `umull`, `umlal`, `umlsl` and the signed ones), a multiply's last operand
  one lane spread first. A rounding narrow by an amount up to the narrow
  lane's width is one instruction (`rshrn`, `sqrshrn`, `uqrshrn`,
  `sqrshrun`), by nought the narrowing alone (`xtn`, `sqxtn`, ...), and past
  it the rounding shift of the wide lanes (`srshr`, `urshr`) and then the
  narrowing, as the interpreter has it; the host's rounding keeps every bit it
  needs, as the interpreter's `srshl` does, and the clamp after it is the
  same clamp. The host's narrowing sets FPSR's QC where it clamps, which
  VMRS reads as the interpreter's own clamps. Structures of
  two, VLD2 and VST2 of whole registers, are sixteen bytes a pass, two
  accesses of eight with a line each before the pass's two registers are
  written (`uzp1`/`uzp2` of a D register's lanes), or after they are read
  (`zip1`/`zip2`) -- a fault leaves what the interpreter, running the record
  again, writes over, since it writes each element as it goes. What stays
  the interpreter's, a lane at a time: a transpose of registers that
  overlap, one lane of sixty-four bits in a D register, structures of three
  and four, lanes and amounts no lowering makes, and a walked record of these
  forms is counted under "other NEON" as before (`Cause::NeonRest`), so a
  phone's line says the same of the same record.
  *Held to.* The edges of every one of these forms were written down from the
  interpreter before any of its arms changed (`tests/neon_edges_oracle.txt`,
  234 groups, 25,225 cases); through blocks 24,907 of them run as a compiled
  block and 318 are the interpreter's (one element loaded or stored, and the
  transposes of one register with itself), and every group answers the
  record. NEON's own oracle through blocks: 294,186 of its 729,615 cases
  compiled where 204,386 were, every group the record's. Five mistakes of the
  emitter's show there and only for their own opcodes: `vn-rhadd-sign`,
  `vn-permute-halves`, `vn-widen-sign`, `vn-narrow-round` and
  `vn-structure-members`; `--jit-faults` has five forms more (VLD2 and VST2,
  each faulting in its block and put back to its record).
  *What it comes to*, host instructions a call of that image's functions,
  before and after, the interpreter alone and through a session's JIT: the
  audio transform 489,977 and 359,926 interpreted, 241,194 and 14,830 through
  the JIT (it walked 360 of its 3,070 instructions in 176 walks, and walks
  none: its first loop is one block that goes round); the inverse transform
  25,182 and 25,179 interpreted (its forms were the host's already), 14,731
  and 1,806 through the JIT; the motion compensations 24,515 to 156,650 and
  10,882 to 61,811 interpreted, 18,930 to 125,519 and 888 to 2,155 through
  the JIT. The staged image's functions and the profile's mix, which have
  none of these forms, are what they were. Statically, the emitter refuses
  none of the audio transform's records, where it refused 54 for these
  forms.

- **The forms a managed runtime's code is made of.** Mono's code -- what a
  Unity build of the era runs -- is made of what a compiler for C seldom
  writes: a shift by a register, as an instruction (`lsr r0, r1, r2`) and as
  operand two (`and r0, r1, r2, lsl r3`), the bit fields, a load and a store
  of two words, a call under a condition (`blne`), the long multiplies. Each
  is arithmetic with an edge the host does not share -- a shift takes the low
  byte of its register whole where the host's takes five bits of it, a field
  ends at bit 31 at the latest, two words are two accesses -- so what the
  interpreter answers at each edge is written down first, as the floats'
  NaNs were: `m32run --interpreter-diff integer` (`probe_interpreter_integer.cpp`)
  assembles each instruction in ARM, and in Thumb where Thumb has it, puts it
  through the lowering and steps it over operands chosen for their edges --
  an amount at 0, 31, 32, 33, 64 and 255, with bits above the byte and
  without; every least bit and width of a field, and the fields no encoding
  names; two words by every way of addressing them, with the base or the
  index one of the pair, across a page's edge, and of the registers ARM's
  encoding has no pair of; a call under every condition -- and digests a
  group. `tests/integer_oracle.txt` is the record, 240 groups and the last
  line of what else two engines are compared by: the Rust interpreter's own
  answers, which `record` prints again. Unit 7k added the shifter's carry
  before the emitter took it -- a shift with the flags by every constant
  amount the encoding has and by a register, ARM's, Thumb-2's and Thumb's two
  bytes; a logical operation and a test with the flags, of a register
  shifted by a constant each of the four ways and of a constant rotated and
  not, ARM's and Thumb's; each with C clear and set and V set and not, and
  under every condition -- a sum of a register rotated by a constant, and
  TBB and TBH, of a table by a register and of one after the instruction by
  the pc, under every condition: 73 groups, the 167 before them answering as
  they did. `m32run-jit --interpreter-diff
  --blocks integer tests/integer_oracle.txt` runs every case with its record
  as a block of the emitter's, as the two oracles before it are run, and says
  by opcode what the emitter takes no form of.
  The first thing it showed was a mistake of a form the emitter already
  took: `bxne pc`, a branch under a condition by the pc's value, left for the
  flags' word -- the block's end gathers the flags through the two low
  scratch registers, and the pc was in one. The flags are brought to the
  host's before the pc is read, as an ADC's are.
  *A shift by a register* (`Emitter::shift_by_register`) is the host's
  variable shift (`lslv`, `lsrv`, `asrv`, `rorv`; `A64::ShiftBy`), which takes
  its amount by thirty-two where the guest takes the low byte of the register
  whole: by 32 a word is nought, or its sign, and by 33 to 255 the same, where
  the host's answers the word shifted by the amount's low five bits. So the
  amount's low byte is taken into a scratch register, the host shifts by it,
  and then thirty-two is taken from it: of a logical shift nothing is kept
  where that is not negative (`and rd, rd, s, asr #31`), and an arithmetic one
  is shifted by thirty-one more (the same, inverted, as the amount). Four words
  and five, and no flag asked or touched -- the guest's may be in the host's.
  A rotation is the host's `rorv` alone: by a multiple of 32 it is the word,
  whatever the guest's byte is above its five bits. As operand two the value
  is made in the first scratch register through the third, and the consumer
  folds no shift of its own. What stayed the interpreter's: a shift by a
  register whose flags take the shifter's carry (a shift with the flags, a
  logical operation with them, a test; unit 7k took them, below), the pc as
  either register (`Refused::Pc`), and a
  record that names one for an offset (no encoding has it; the interpreter
  would shift by the record's constant: `Refused::Shift`, which is otherwise a
  rotate through the carry). Through blocks 37,894 of the oracle's cases are
  compiled where there were 1,088; `--jit-mutate shift-32`, the host's shift
  left as it is, answers other digests for the 67 groups such a shift is
  compiled in and for no other.
  *The bit fields* are one host instruction each: UBFX and SBFX the host's
  (`ubfm`, `sbfm` with the field's top bit), BFI the host's `bfm` of the
  register into itself, and BFC the same of the zero register -- the bits
  around the field are the register's own, so it is read before it is
  written. A field that ends at bit 31 is one of these too, and the whole
  register is a move. A field no encoding names -- no bits, or a bit past the
  thirty-second -- is what the interpreter makes of it: nought for an extract,
  and nothing at all for an insert, whose record has no words. The pc as
  either register is the interpreter's. Through blocks 76,374 of the oracle's
  cases are compiled, every one of the four's 528 fields among them.
  *A load and a store of two words* (`Emitter::pair`) are two guest accesses,
  the first register's word at the address and the second's four bytes on,
  the address worked out as a single register's is (`Emitter::place`, which
  `memory` shares) and the second's made in the third scratch register after
  the null page's guard, which asks of the first address alone, as the
  interpreter asks. Each access has a line, and both are the record's: a
  fault at either is put back to the record's start and the interpreter
  runs it. So a word loaded must not be in a register the record reads
  until both are in -- only the first can be, the second access being the
  last: where the first register is the base or the index, its word waits in
  a scratch register and is moved after the second access. A store changes
  nothing but memory, and a word stored before the fault is stored again
  with what it was. The base written back lands after both. Refused, and
  the interpreter's: a pair ARM's encoding has no word for -- an odd first
  register, or a second that is not the one after it (Thumb's are any two)
  -- and one register loaded twice (`Refused::Pair`, "two registers that
  are no pair"), a load that writes back to a base it loads
  (`Refused::WritebackInList`), the pc as any of the three. Through blocks
  77,306 of the oracle's cases are compiled; the 20 left are its pairs that
  are no pair. `--jit-faults` has twenty forms of them where it had two the
  interpreter took: each way of addressing them, the base the first of the
  pair or the second, the index the second, a base the block wrote, under a
  condition and with no compare before; each faults in its block with each
  of its words the first over the edge, and nothing differs. Two mistakes
  show there: `ldrd-base`, the first word put straight in the base, where the
  base is one the block wrote (then the fault at the second word is run again
  from the word loaded: the recovery writes back what the block wrote); and
  `ldrd-second`, the second access given the line of the record after it, in
  all twenty forms (the fault at the second word goes on past the record
  with that word not moved). The second is of a line alone, which no block's
  words show: `--jit-diff cases` and `words` hold the words, and the crate's
  test of every mistake holds the lines too. A function of the staged image
  made of them walks none of its 602 instructions a call where it walked 65,
  in 100 blocks of 6.0 instructions for 165 of 3.3, and runs 4,883 host
  instructions a call (`--bench-jit`).
  *A call under a condition* (`blne`, and in Thumb a `bl` or a `blx` inside an
  IT block) is a branch under it: its two ways out are the address after it,
  fallen into, and the call's, as `b<cc>`'s are, and each may be linked. What
  it adds is lr, written where the call is made and left where it is not
  (`Emitter::links_if`): the return address in the first scratch register
  and a `csel` of it and lr on the host's flags, which are brought there
  first (`A64::Select`). lr is read for it, so that the way not taken writes
  back what it held. A `blx` through a register under a condition keeps what
  it goes through in the second scratch register before lr is written, as one
  with no condition does, and leaves by that value where it is made. A call
  under a condition to the other instruction set -- Thumb's `blx` to an ARM
  function -- names that set where it is made and nowhere else
  (`Shape::named_where_taken`: the way out to the address after it names
  none), and such a block does not go round. `Refused::PredicatedCall` is
  gone. Through blocks 79,322 of the oracle's cases are compiled;
  `--jit-mutate call-links`, lr written whatever the condition says, answers
  other digests for the calls under a condition, to an address and through
  a register, and for no other group.
  *The long multiplies* are the host's own sixty-four bits (`Emitter::long`):
  `umaddl` or `smaddl` (`A64::MulLong`) of the two words into a scratch
  register, onto nought or -- of an accumulate -- onto what the two registers
  held, joined into one by one instruction (`orr x, low, high, lsl #32`,
  `A64::JoinHalves`: a host register that holds a guest's has nought above
  its word); then the low word to the first register and the high to the
  second (`lsr x, x, #32`, `A64::HighHalf`). Both operands are read before
  either register is written. With the S bit N is bit 63 and Z whether all
  sixty-four bits are nought, C and V left: made of one word that has the
  high word's top bit and is nought where both words are (`high | ((low |
  -low) >> 1)`), and the flags of a logical operation on it. One register for
  both words, which the architecture leaves undefined, is the interpreter's
  (`Refused::Pair`), and so is the pc. Through blocks 97,680 of the oracle's
  119,377 cases are compiled; the 24 left of the four are the records made
  by hand into one register. `--jit-mutate long-high`, the second register
  given the low word, answers other digests for the four's twelve groups that
  are compiled and for no other. `Family::Fields` is gone: what the census
  calls `a bit field, a doubleword transfer or a long multiply` is now a
  transfer of two registers that are no pair, a long multiply into one, and
  a record of these the emitter takes that is walked for another reason.
  *What it comes to.* By the plan's static measure -- every record of a
  function, to the next function's start, classed by what the emitter answers
  for a block begun at it, with the records after a refused one that the
  emitter has no form of walked with it -- a large Unity image's loader
  function has none of its 49 records refused where it had 16.3%, and its
  allocator 3 of 476 (0.6%: `tst r, r, lsl r`, whose carry is the
  shifter's) where it had 5.9%; the whole image 1.92% of 6.9 million where
  it had 4.23% (most of what is left is data in the code, and `svc`; the
  transfers of two registers that are no pair, 13,147, are nearly all words of
  a literal pool read as `ldrdeq` with an odd register). The staged image's
  refused records are 0.53% where they were 1.10%, and the first reason is
  now a shift with the flags (`lsls`), whose carry is the shifter's. Run
  (host instructions a call, a session's JIT, the least of three): the
  profile's mix walks nothing where it walked 0.4% of its instructions, and
  runs 1.1% fewer host instructions; the functions earlier units timed are
  what they were within the measure's spread; and of the Unity image's
  functions the harness can call that run these forms, one of shifts by a
  register runs 1,505 host instructions a call for 5,718, one of tests and
  fields 1,797 for 2,029, one of bit fields 43,148 for 44,202.

- **What is left of the integer forms, by census (unit 7k).** After unit 7j
  a phone's session of the image unit 7j counted ran 97.8% of its
  instructions inside blocks; of what the interpreter walked the most was
  "another form of an opcode the emitter takes" (1.5% of the session) and
  "another opcode the emitter leaves" (0.5%). A census of that image --
  every record, by whether a block begun at it is refused at it -- has them in
  its video decoder: a loop over a block's coefficients of Thumb's 16-bit
  shifts, which set the flags (`lsrs r6, r5, #24`, `lsrs r0, r0, #11`), tests
  of a rotated constant (`tst.w r5, #0x400000`) and a table branch (`tbh [pc,
  r6, lsl #1]`). The integer oracle has their edges (above); the emitter takes
  them in that order.
  *A shift with the flags* takes C out of the shifter, the one thing of
  ARM32's flags the host's do not have. By a constant the bit is known when
  the block is made (`ShiftedOut::of`, as `ios32_interpreter`'s
  `Shift::apply` has it): the last bit shifted out -- `32 - n` of a shift
  left, `n - 1` of one right, a shift right by nought being by thirty-two,
  the top bit of a rotation by a multiple of thirty-two -- or none, of a
  shift left or a rotation by nought, which leave C, or nought, of a logical
  shift past thirty-two. It is taken out of the register as it is into the
  third scratch register (`ubfx`), before the destination, which may be the
  same register, is written (`Emitter::carry_by_constant`). By a register
  (`Emitter::carry_by_register`) C is worked out without a flag asked or
  touched, out of a value of sixty-four bits that is the word with C beside
  it -- above it to shift left, below it to shift right, with the sign above
  of an arithmetic shift -- shifted by the amount's low byte
  (`A64::ShiftBy64`; `A64::Bitfield64`, `A64::Orr64` make and read it): by
  nought the bit read is C as it was, by one to thirty-two the last bit of
  the word shifted out, and past that nought or the sign. The host's shift
  takes six bits of its amount, so an amount of sixty-four and more is made
  nought for a logical shift and sixty-three for an arithmetic one. A
  rotation's carry is the top bit of the word rotated by the host's `rorv`,
  and C as it was where the amount is nought. C as it was comes from the
  host's NZCV by a `cset`, or from the state's byte (`A64::LoadFlag`). Then
  N and Z of the result and C of the shifter, V left (`Emitter::set_nz_carry`):
  where the flags are the host's, the host's N and Z are put into its NZCV
  beside the guest's V and the carry put in with `bfi`; where they are the
  state's, three bytes are stored. `Refused::ShiftSetsFlags` is gone.
  `--jit-mutate shift-carry`, C left as it was, answers other digests for
  the sixteen groups of the oracle of a shift with the flags and for no
  other.
  *A logical operation or a test with the flags* takes C from its operand
  two's shifter the same way (`Emitter::operand2_and_carry`): a rotated
  constant's bit 31, known when the block is made, or C left where the
  constant is no rotation (`ios32::immediateIsRotated`'s answer, ARM's and
  Thumb's); a register shifted by a constant, the last bit shifted out of it
  as it is; by a register, the carry of `carry_by_register` with the value
  made through the second scratch register, the third holding the carry. The
  carry is worked out before anything is written and before rn is read, which
  may be the pc in the second scratch register by then; a test's result is in
  the second scratch register. A record whose operand leaves no carry -- a
  register not shifted, or shifted left by nought -- is made as before.
  `Refused::ShifterCarry` is gone. A shift by thirty-two and past it as
  operand two, which Thumb-2's encoding spells as a record holds it where
  ARM's spells it nought, is nought or the sign as the interpreter has it,
  and `Refused::ShiftTooFar` is gone with it. *A sum of a rotated register*
  (`add r0, r1, r2, ror #27`), which arm64's sums cannot fold, is the
  rotation into the first scratch register and the sum of that
  (`Refused::RotatedInSum` gone); the four with a carry or reversed flattened
  their operand already. Through blocks 157,091 of the oracle's 157,611 cases
  are compiled; what is left is the table branches and the records made by
  hand of registers the encodings have no word for. `--jit-mutate
  logic-carry`, C left as it was where operand two was shifted, answers other
  digests for the 58 groups of such an operand and for no other;
  `rotated-imm` -- a rotated constant's carry forgotten, which made the
  emitter take what it refused -- for the constants' eight groups and the one
  under a condition; `sum-ror`, the rotation left out, for the sums, the
  differences and the compares that fold their operand. The staged image has
  no sum of a rotated register, and no record any more that is refused after
  it took a host register: `sum-ror` and `rollback` show in the cases alone.
  *The table branches* (`Emitter::table`; `Form::Table`, two opcodes of
  `Family::Rest`): TBB and TBH load a byte or a halfword of the table -- at
  the address the lowering resolved, with the slide, or at what rn holds, the
  pc as it reads -- at the index or twice it, a guest access with the record's
  line and the null page's guard in front of it, as the interpreter asks it
  of a table's entry as of any load; and
  the guest goes to the record's pc as it reads, four past the record, and
  twice the entry past that. A table branch stays in Thumb and names no set,
  as the interpreter's does not, so the block leaves by the value as an
  address, as a Thumb write of the pc does. Under a condition -- the last of
  an IT block, which no compiler of the census writes -- it is the
  interpreter's (`Refused::PredicatedExit`), as every way out by a value
  that is no interworking branch is. A table branch the emitter takes and the
  loop walks for another reason is counted under "another opcode the emitter
  leaves", as before. The emitter takes 144 opcodes and names 141. Through
  blocks 157,119 of the oracle's cases are compiled; `--jit-mutate
  table-entry`, the entry not doubled, answers other digests for the four
  groups by a register and of the pc and for no other.
  *What it comes to.* Of that image's records 117 refuse the block begun at
  them where 1,016 did, every one of them an opcode the emitter leaves (the
  most-significant-word multiplies, NEON's one-element transfers); none of
  its video decoder's. Host instructions a call: the decoder's inverse
  transform the harness can call 3,517 for 9,893, a hash 3,688 for 26,242, a
  function of the staged image's that tests the shifter's carry 1,205 for
  4,201; every other row as it was.

- *A line an access.* A guest access is the one word of a block that can
  fault, and beside each block the emitter writes a line for each
  (`AccessLine`): which word it is, how far into the block's records and
  bytes its record is, which guest registers the block had written when
  that record began -- those are in host registers and nowhere else -- and
  whether the guest's flags were the host's. Since unit 7i that is every
  register and the host's flags, at every line: a block goes on from
  whatever block left the registers in their homes (`Emitter::homes`,
  `cache::ALL`). A line is eight bytes. With
  them a fault is put back to the start of its record and the interpreter
  runs the record (`Jit::recover`; "The JIT under the interpreter's run"),
  which asks one thing of the emitter: that a record can be run from its
  start a second time after its first run went as far as any access of it.
  Nothing a record changes before its last access may be something it
  reads. A load or a store of one register makes its access before it
  writes the destination or the base -- a write-back is a `mov` after the
  access, from a value worked out before it. A block move writes its base
  back after its last word. And a block load that loads its own base, with
  words still to load after it, keeps that word in a scratch register until
  the last one is in (`held_base`): loaded straight into the base's host
  register, it would be what the second run loaded from. Every other
  register a block load writes it only writes, so one loaded before the
  fault is loaded again with the same word. (A paired compare and branch
  cannot come before an access in its block: the branch ends the block.)

The reason for a refusal is new, and a hold's
totals print it: of the staged image's blocks that a declined record ends,
the first cause is the pc named as an operand (56,601, `add rX, pc` chief
among them), ahead of every opcode the emitter does not take (34,684).

**The JIT that runs.** What makes memory executable is not in the crate.
`core/src/jit_host.cpp` (`JitCode`) reserves 128 MB, filled as blocks come,
and `install` is the one place a block's words are written into it; then
`sys_icache_invalidate`, of the addresses the block runs at, and only then
the address is answered. The JIT hands it a vector of words and gets an
address to call; the Rust never has the buffer's address to write through
and asks the system for nothing. One word of what was installed is written
afterwards, by `patch`, the same way and with the cache told the same: a
link from a block's way out to another block, a `b` over a `b` and nothing
else ("Blocks that go to each other"). Full,
`install` answers null, the JIT remembers the record as one to interpret
from, and one line says so (`ios32: the JIT's code buffer is full ...`).

The buffer is the process's one (`JitCode::ofProcess`), mapped when the
first JIT is made and never unmapped, and every JIT of the process puts its
blocks in it, one after another, under the buffer's lock. A JIT takes the
buffer when it is made and gives it back when it is destroyed; with no JIT
holding it the buffer is empty again and the next block is written at its
start (the instruction cache is told of each range written, so what comes
to an address another block had is what runs there). So code is written
over only when no thread can be running it: a session that is over and held
back at its stop has its JIT yet, holds the buffer, and the next session's
blocks go after its own.

The buffer is backed one of three ways, chosen once a process, by a plan
its first caller hands it (`JitCode::Plan`: the app's state says the
simulator's and a device's, "The JIT's state" above) or by the variable:

- *The toggle.* One `MAP_JIT` region, which a thread has writable or
  executable and never both: the copy is between the two halves of
  `pthread_jit_write_protect_np`. macOS only -- both iOS SDKs declare the
  call unavailable, the simulator's too, so the file as it was compiled for
  no build but the Mac's.
- *Two views.* The same pages mapped twice: an anonymous mapping made
  read-write, mapped a second time by `vm_remap` (of `mach/vm_map.h`, which
  both iOS SDKs have; `mach_vm.h` in them is one line, "unsupported"), and
  the first then made read-execute. Blocks are written through the second
  and run through the first, so no thread loses the code while another
  compiles. This is what the simulator has, and a device once a debugger
  has attached.
- *Prepared.* The two views with a debugger asked, between the making of
  the first and of the second, to prepare the region code runs from, and
  sent away after: a device whose code signing TXM guards. `JitCode` is
  handed the two calls (`Debugger`) and executes no breakpoint itself.

Neither is believed by its return value. iOS answers a request for memory
that is both writable and executable with a writable mapping and calls it
success, so what the kernel granted is read back (`vm_region_recurse_64`,
as `core/host/jit_probe.c` asks): a `MAP_JIT` mapping is the buffer only if
its entry is a JIT one with all three protections -- it used to be taken on
`mmap`'s word -- and of the two views one is read-execute, the other
read-write, and a word written through the one is read through the other.
The Mac takes the toggle, and the two views where a region is not granted;
`IOS32_JIT_CODE_MEMORY=two-views` (or `toggle` or `prepared`, and then
nothing else will do) chooses, so that the suite runs the JIT's checks
through both. `JitCode::test` runs a block of two instructions from the
buffer and takes it out again, which is what says a buffer runs code at
all before a guest's block is put in it.
`m32run-jit` says which under `jit code buffer:`. What stood here before as
the fallback, plain memory flipped whole to read-write around each block
and back, is gone: it took the code from under every other thread.

The Rust JIT is an `Ios32Jit` the C++ object owns, made with an
`Ios32JitHost` that is `install` and nothing else. It is shared: every
function of its ABI but the two that make and free one takes it `const`,
and any number of threads are in `ios32_jit_run` at once, each with an
interpreter's state of its own. The library keeps no JIT and no other
global; the object is the host's, handed to each call.

*A guest's barriers.* Threads in one JIT's blocks at once are the guest's
threads on host threads that run in parallel, on a host that orders memory
weakly: a load may be answered before a load in front of it, and a store
seen by another core after one behind it. What a guest orders it orders with
DMB, DSB and ISB -- the data stored, a barrier, the pointer that publishes
it stored, and on the other side the pointer loaded, a barrier, the data
loaded; a spin lock let go with `dmb ; str`; the atomics of libc++ and of a
managed runtime -- and a block made no word of any of the three
(`Form::Nothing`, as of a NOP) until 2026-12-13, while the interpreter made
each a sequentially consistent fence. A ring of render commands built on
such a hand-off crashed under the JIT every time and never under the
interpreter. A block makes each a `dmb ish` now (`Form::Fence`,
`A64::DmbIsh`, `d5033bbf`), which is what `fence(SeqCst)` is on this host:
the two engines answer the three with one instruction. It is enough for the
three as a guest in user mode uses them on its own memory: every core is in
the inner shareable domain; what a DSB adds to a DMB is a wait for cache and
TLB maintenance and for the instructions after it, none of which a guest
here issues or can watch; and an ISB orders no load or store, while a guest
that leans on one for the acquire of a load -- the load, a branch on it, the
ISB -- has more than that of a full barrier. The barriers ARMv6 wrote to
CP15 (`mcr p15, 0, rt, c7, c10, 5`, `c10, 4` and `c5, 4`) are lowered to the
same record and are the same word. Nothing in a block moves a guest access
across another -- each is the one word of its record, in the records' order
-- so the barrier stands where the guest's did. CLREX made no word either,
and left the reservation an LDREX made standing; a block clears it now, a
store of nought to its byte of the state (`Form::ClearExclusive`,
`strb wzr, [x0, #404]`), which is where the interpreter's LDREX and STREX
keep it -- they stay the interpreter's, a STREX being a compare-and-swap --
and what the interpreter's CLREX does. What follows an LDREX up to the STREX
or CLREX that ends its reservation is walked with it, whatever the emitter
takes: a store of the guest's to the reservation's granule ends the
reservation (below, "The iPhone's answers"), and a block's store does not
ask. And a slice that begins with a reservation standing -- the slice before
ended between the LDREX and its STREX, at its step limit or at a trap the
bridge answered -- has the interpreter run on a record at a time until the
reservation is ended, and the loop arrives from there (`reserved` in
`rust/crates/ios32-jit/src/run.rs`, out of the loop's line and cold, which
left what a block arrived at costs as it was): entered there, a block's store left it
standing and the STREX after it went through, which the CPU cases run in
slices of one step showed of `cpu.excl.a_store_same_value` and its two kin.
`m32run-jit IMAGE --classes 0
--jit-fences` shows both: the words of a block of each barrier and of CLREX
between a load and a store, each lowered from its bytes; and a writer of
data and then a flag and a reader of the flag and then the data, on two host
threads in one JIT, which read nothing stale in twenty rounds of a million
turns -- and with `--mutate barrier-dropped`, the block as it was, 480,724
reads of the data older than the flag in the same twenty million one run and
148,396 another, in every round of both (by the interpreter none, in five
rounds of 100,000). A turn of the
reader alone, two loads and the barrier between them, is 2.54 ns with it
and 1.67 without, at the background priority the suite runs at.

`blocks.rs` is in two parts for that. What a thread reads on its way from
block to block takes no lock (`Blocks`): what was made of each record -- a
block's entry and what the loop needs to go on from it, or how far to
interpret -- is written once, whole, and kept where it is until the JIT is
freed (`shelf.rs`), and the cache in front -- a slot to a record, 2^23 of
them ("The cache in front of the blocks", below) -- is atomic words that
each name one such entry or nothing. A thread loads the word (an acquire
of the release it was stored with, so the entry it finds is whole) and
compares the entry's record with its own; a slot given to another record
since is a miss, and one read a moment before it was is still a block that
may be run, since nothing compiled is moved or freed while the JIT lives.
What only compiling touches is under the JIT's lock (`Ledger`, with the
emitter and the host): the map for the misses, the counts of what was
compiled, and the blocks that were installed by the address of their
words, each with the lines of its accesses, which is what a fault's pc is
looked up in. A record nothing was made of yet is compiled under the lock
by the thread that came to it, and a thread that came to it meanwhile
waits, asks again, and finds it made: a record is compiled once. The order
is what makes a block safe to find: its words where they run and the
instruction cache told (`install`), its lines in the ledger, the entry on
the shelf, and only then the slot. The lock is never held across a block
or a call of the interpreter -- a fault in either leaves by the host's
jump, which unlocks nothing -- and `Jit::run` owns nothing as before.

What a block is
of is the record it begins at, by where the record lies, and not a pc: two
images, and code lowered a second time in the other instruction set, have
records of their own at one address, and a record stays where it is for as
long as its image does -- which is why a JIT is destroyed before its
session's image is unmapped. The count of a block's entries is in
the entry the slot names, and is kept only by a JIT that was asked to count
what runs (`IOS32_JIT_COUNTED`: a harness's): on the way into every block
it is a write to memory all the threads of a session share, and a
session's JIT counts what it compiled and nothing else on the way from
block to block.

*What a session's JIT says it ran.* What it does say, when it ends, is how
many guest instructions its slices ran inside blocks and how many the
interpreter walked for it between blocks (`Stats::in_blocks`, `walked`;
`Jit::ranSaid` in `core/src/jit.cpp` is the sentence, with the share of
each). The two are the whole of what the slices ran: an arrival runs no
instruction, by either engine. A log of a session that was slow in the JIT
then says whether its blocks ran the guest or the interpreter did, under
the JIT's name.

**What a session's JIT did, counted in each interpreter's own state.** That
share is not what decides how fast a session is. A phone ran two games with
the JIT and neither felt faster, and the measurements made for stage 7 of
the JIT say why: what a block costs is the way
to it. The loop pays about 121 host instructions before the first word of
a block it arrives at and after its last, 75 for one it falls into, and 62
to begin and end a walk of the interpreter's, whose records then cost what
they cost the interpreter, 74 each -- and the blocks a game runs are two to
four records long. So what a log has to say is how many blocks were
entered and how the loop came to each, how long they were, how often the
interpreter walked between them, and what it walked.

A JIT that counts what runs (`IOS32_JIT_COUNTED`) has a count in each
block, which is a write to memory every thread of the session shares on
the way into every block: a harness's. A session's counts all of the above
and writes nothing shared for it. Each interpreter counts in its own state
-- `Ios32Tally`, the last thing in the `Ios32Interpreter` the loop is
handed (`ios32/rust/interpreter.h`; `Tally` in
`rust/crates/ios32-interpreter/src/state.rs`), which only the thread that
runs it writes. The state is 800 bytes for 600, in every build (824
since a block goes round inside itself, 832 since blocks go to each
other and 856 since a way out by a register asks a table, below): one layout
whether or not a JIT is built in, as before, and nothing of the
interpreter's own loop reads the new words (`ios32_interpreter_run` is the
same 6,736 instructions).

What the loop writes, and where (`Jit::run`, `rust/crates/ios32-jit/src/
run.rs`):

- `arrived`, where an arrival answers a record, and `fell`, where the line
  goes on from a block's last record or from a walk's. That is the one
  count a block pays, at a place the loop already knows how it came there.
  Where neither a block nor a walk comes of the record -- the slice ends
  on it, or a memory watch has the rest of the slice -- the count is taken
  back, on a path that is cold.
- `walks`, and `walks_arrived` for a walk begun where the pc arrived. So
  the blocks the loop entered are `arrived + fell - walks`, and those
  fallen into `fell` less the walks that were (`Ran::of`, `blocks.rs`); a
  block that faulted is among them. (A turn a block takes inside itself is
  a block entered too, counted by the block: `turns`, below.) How the loop came to a walk is not kept in a
  register from the arrival to the walk: an arrival notes in the loop's
  frame what was left of the slice when it answered, and a walk begun with
  exactly that much left is one arrived at -- a block or a walk between
  takes some.
- `walked`, the instructions each walk ran, by why (below).
- `slices` and `steps`: a slice notes the state's count of instructions as
  it begins (`open`, `from`) and adds what it ran when it ends. What ran
  inside blocks is `steps` less what was walked. A slice a fault inside a
  block ends is ended by the fault's landing (`Jit::recover`), with the
  records of the block before the fault in it; one ended by a fault taken
  in C++, under an arrival, is ended at the landing pad
  (`Interpreter::endTallySlice`, from `runInner`).

and the host three more, in the same state, where only it sees them
(`core/src/interpreter/run.cpp`, under `IOS32_JIT`): `host_arrivals`, each
arrival the loop asks it about (`rustArrive`); `imports_answered`, each
import answered without leaving the loop (`fastImport`); `import_stops`,
each arrival that is the stop at an import (`arriveAtImport`).

*Why an instruction was interpreted.* Each instruction a walk ran has one
cause of fourteen (`Cause`, `tally.rs`; `ios32_jit_walked` gives the words
to the C++). Eight are of the record -- what the emitter would not take of
it, by what would have to be built for it to: the pc where no form takes it;
another form of an opcode the emitter takes (a computed pc under a
condition, an operand rotated through the carry, a narrow load of the pc, a
block move of nothing or written back into its own list; a call under a
condition was one until 7g, and the shifter's carry and a rotated operand of
a sum until 7k); a VFP load, store or move; VFP arithmetic, a compare or a conversion;
NEON arithmetic on whole registers, a load, a store or a
duplicate; other NEON; a bit field, a doubleword transfer or a long
multiply (since 7g took the four, a transfer of two registers that are no
pair and a long multiply into one); any other opcode. They are read off the emitter's own answer for
the record a walk begins at and off `form.rs`'s families for the records
after it. (Since the emitter took the scalar floating point nothing is walked under
the first of VFP's two, every load, store and move being a block's, and the
second is of what it leaves: fixed point, the conversion that rounds by
FPSCR's mode, FPSCR as a word. And since it took the NEON a compiler writes
for scalars, the first of NEON's two is of what that leaves: lanes or
operands the host has no one instruction for -- a minimum or a maximum of
integer lanes -- one element loaded or stored, and structures of several.)
Six are of the walk, whatever its records
were: the end of a slice inside a block; a record nobody had verified; the
rest of a slice with a memory watch armed; the record a fault inside a
block was put back to; a block the code buffer had no room for; and a
block not entered, with FPSCR's length or stride set, which is said in the
line only where it is not nought, as each of them is.

The JIT settles why once, when it first comes to a record it makes no
block at (`Jit::compile`), and keeps it with the stretch (`Why`,
`Made::Interpreted`): one cause where every record of the stretch has it,
which is one record alone most often, or the count of the stretch's
records under each cause, as wide as the counts they are added to. The
loop writes two words into its frame before a walk -- the record, and
where that `Why` is kept (`Kept`) -- and when the walk has ended a function
that is not the loop's own words (`walked`) reads them back and counts: one
sum for a stretch of one cause, four two-word sums for a whole stretch of
several, and record by record, by opcode, only where a walk ended short of
a stretch with several. Written to memory and read back, and counted out
of line, for the reason `Jit::run` gives: the loop has the whole of the
interpreter's loop in it, and a value held across that is a register its
straight line no longer has.

*Handing in.* What a JIT says of itself is the sum of what its interpreters
handed in (`Stats`, from `in_blocks` on; `Sums` in `tally.rs`). An
interpreter hands in when it ends (`Interpreter::~Interpreter`, of a
session's JIT) -- one is made for every callback into the guest, so this is
most of them -- into counts the process keeps of the JIT by its number
(`g_jits[n].handed`, `core/src/interpreter.cpp`) and not into the JIT, which
a guest thread's interpreter may outlive. The JIT's loop hands in at the
end of a slice of an interpreter that has counted 65,536 instructions
(`HAND_IN`), so a thread that runs for the life of the session is in the
counts but for its last moment. A harness's JIT, which is one
interpreter's, asks that interpreter whenever its counts are read
(`Jit::stats`). Whoever reads a JIT's counts takes what the process holds
into it first (`takeHandedIn`, `ios32_jit_take`).

*What it costs.* `cargo test --release -p ios32-jit what_the_loop_costs`
runs the loop over made-up lines with a block that is a function of a few
instructions, so that what is counted is the loop, and reads the host
instructions the process retired (`proc_pid_rusage`). `make rust-check`
and `make rust-check-apple` run it, alone and in release, on a Mac: the
count is Darwin's, and the bounds the Apple build's. It held a block to four host
instructions over what it cost with nothing counted (and holds it now to
two over what it cost before a block counted itself: "A block counts
itself", below):

| | nothing counted | counted |
|---|---|---|
| a block arrived at | 121.03 | 121.03 |
| a block fallen into | 74.54 | 75.79 |
| a walk, beside its records, of one cause | 61.54 | 85.30 |
| a record walked | 74.00 | 74.00 |

An arrival's count and its note of what is left were got back from how
the loop asks the cache (below); a walk pays about 24 more, and one of a
stretch with several causes about ten more than that. So a session's
integer code is what it was, and floating point, which is walked, is some
5% dearer until it is compiled.

The cache is asked what was made of a record (`Blocks::find`) and answers
where that is kept, or nothing: one pointer, so that what a miss finds
after compiling is the same answer as a hit's and not a second one for the
loop to tell from the first. The loop reads what was made once, there:
a block that what is left of the slice is enough for, which it enters, and
counts where the JIT counts what runs; a block longer than what is left;
nothing compiled, for so many records. Each of the last three is a walk,
and what the walk is counted by is written in the arm that knows it, so
that nothing of a walk is worked out on the way to a block. (The cache
answered what to do, as an enum, until the counts: with one more thing in
it the compiler no longer saw through the two places it was made, and a
block arrived at cost twelve host instructions more.)

**A block counts itself, and one that branches to its own start goes round
inside.** What a block costs is the way to it ("What a session's JIT did",
above): some 120 host instructions of the loop around a block arrived at.
A loop of the guest's that is one block -- a byte copy of six instructions
whose last branches to its first, a count that runs down -- paid that a
turn: the block left, the loop arrived at the address it had just left for,
found the same block and entered it. Stage 7e of the JIT's speed
is blocks that go to each other, and this is its
first half: what a block has to do for itself before any block can go to
another, and the one case where the other is itself.

*A block counts itself.* A block was a function of the state and the guest
window's base that answered where the guest goes next, and the loop did
the counting after it: its records off what was left of the slice and onto
`steps`, its compares answered with their branch onto `fused_pairs`. Now a
block is handed what is left of the slice, in a register, and answers two
words -- where the guest goes next, and what is left then
(`Ios32JitEntry`, `Ios32JitAnswer` in `ios32/rust/jit.h`; `Entry`,
`Answer` in `run.rs`) -- and on its way out it adds its records to `steps`
and its pairs to `fused_pairs` in its own words: a load, an add and a
store for each count, and one `sub` of the register (`Emitter::epilogue`,
`counted`; the forms are `A64::LoadCount`, `StoreCount`, `CountImm`,
`CountReg`, of sixty-four bits, in `a64.rs`). So the loop asks one thing of
a block before it enters it, that what is left is enough for its records,
and nothing after: which is what a block that goes to another will ask of
that one. A block that answers it was not entered has counted nothing and
hands back what it was handed, so the loop no longer takes anything back.

The registers moved for it. `x0` is the state, `x1` what is left of the
slice (`X::LEFT`) -- the second argument, so that it is handed back where
it lies -- `x2` the guest window's base, `x3` to `x5` the three a block
computes in, and the guest's registers live in `x6` to `x17` and then in
`x19` on: twelve that cost nothing where there were thirteen, so a block
that touches thirteen guest registers saves one where it took fourteen to.
(Since unit 7i each has a home of its own there, the same in every block,
and the loop's entry pushes the three that are callee-saved: below.)
Every block is four words longer, and seven where it has a pair; over the
staged image's 209,017 blocks that is 7,092,756 words for 6,174,580.

*What it costs the loop.* `what_the_loop_costs` (above) runs the loop with
what stands in for a block counting itself as a block's words do, so that
the sum is what is held: a block arrived at is 118.03 host instructions
where it was 120.03 on the same host, and one fallen into 70.83 for 72.81
-- the four words a block now runs and the loop's way to it are two less
together than the loop's way was alone. A block of one and the walk after
it are what they were, 227.1 together. The test holds a block to two over
what it was.

*A block that goes round.* Where a block's last record branches to its own
first -- by an address, in its own instruction set: `b`, `b<cc>`, and `bl`
of a function that calls itself -- the block is made to go round inside
itself (`Emitted::round`, `Round`). The turn is four words after the
last record's own: the branch's condition, inverted, over the rest; what
is left, less a turn (`sub x1, x1, #records`); over the next word where
that is less than nought (`A64::LeaveIfNegative`, `tbnz x1, #63`, which
asks nothing of the flags); and the branch back to the first word of the
body, a `b`. (It was three, the test and the branch back one `tbz`, until
the branch had to be a word that may be written over while a thread is
executing it: "Blocks that go to each other", below.) In front of the
first turn, once: what is left as the block was
entered is put in the state (`Ios32Interpreter::turns_from`), and the
register becomes what will be left *after* the turn under way, so that the
test of a turn is one subtraction. The guest's registers stay in the
host's from one turn to the next, and nothing is written to memory on the
way round.

The flags stay in the host's too. Until unit 7i that took a second making
of the block: a block was made with the guest's flags in the state as its
first record found them, a turn ended with them in the host's NZCV
wherever its branch was conditional, and the emitter made such a block
again from its first record with the flags in the host's and brought them
there once, in front of the first turn. Every block is made so now -- the
flags are in NZCV from a block's first word, whoever enters it -- and a
block that goes round is made once.

On its way out, by the branch not taken or with less left than a turn,
the block counts what its turns ran in one go: the instructions are what
was left as it was entered less what is left now, the turns those by its
length (`udiv`), the compares the turns' -- added to `steps`,
`fused_pairs` and, for the turns after the first, to the tally's `turns`
(`Emitter::turn`). Where it leaves for its own first record with less left
than a turn, it counts that too (`turns_cut`), and the loop arrives there,
finds the block too long for what is left and has the interpreter run the
slice out, exactly as when the block left at every turn.

Measured by the crate's test, which for this runs the words (pages it maps
for them; `run.rs`, `mod words`): a turn of a block of six records costs
9.03 host instructions, 4.03 over the 5 words of its records, where the
same six in two blocks that branch to each other -- what a block that
branched to itself was -- cost 117.03 a block over theirs with the loop
between them. The test holds a turn to six. In the staged image 234 blocks went round (255 since
7g, whose forms make longer lines of a block), a turn of which is
14.6 records in 36.9 words on average; the profile's one function with
such loops, the integer DCT, takes six turns inside of the 41 blocks a call
enters, and is 6,586 host instructions a call for 7,535; the function of
scalar doubles takes 10,118 of its 36,288, and is 4.36 million for 5.75.

*When a block may.* A turn skips an arrival, so the arrival must be one
that would always have answered the block's own first record: the loop's
own plain arrival (`plain_arrival`), with the set the branch names -- the
block's -- on a verified record that the cached image's map has at that
address, which is no stub's, trap's or stand-in's. `Jit::compile` asks
that when it makes the block, of the state it makes it for
(`Place::is_its_own_arrival`, `ios32-interpreter`'s `run.rs`: the
arrival's question again, of a state it does not change, held to the
arrival by a test) and of every interpreter that has run a slice in the
JIT -- the one question a link asks, `loops_own`, under "One question"
below -- and the emitter is told the answer (`Turns::Inside`,
`Turns::Asked`). A record once verified stays so, an interpreter's table
of stand-ins is whole before its first run, and the JIT is handed only
slices whose arrivals are plain; where the answer stops holding -- an
interpreter comes that has a stand-in at the block's first record, an
image's map gives the address up -- the turn is undone for good, as below.
The differential's emitter, which has no state, makes its blocks as
`Turns::Inside`, so the record has the turn's words.

*What a turn does not ask.* The loop asks two things of the process on
its way to every block: whether a memory watch has been armed, and whether
the null page's switch is as it was when the blocks were made. A turn asks
neither. Nothing a block runs arms the one or throws the other, so this is
about another thread: and whoever throws either says so to the JIT, which
writes the turn's branch back over with a branch to where the block
leaves (`Round::undone`, `Ledger::turn_each`), as it undoes its links:
the thread comes back to the loop at the end of the turn it is in, where
it saw the switch before a block went round. That, and what puts the
branch back, is with the links' own undoing below.

*A fault in a later turn.* `Jit::recover` reads how many turns went before
off what is left -- the block put what it was entered with in the state,
and its register holds what would be left after the turn under way -- and
counts those turns as the block would have on its way out. What it puts
back is what any fault in a block is put back from: every register out of
its home, and the flags out of NZCV, where every turn begins with them as
the first does. (Until unit 7i a line said which registers the first turn
had written by its record, and a fault in a later turn put back every
register the block wrote anywhere.)

*How a turn is counted.* A turn taken inside a block is a block entered,
in the line a session says of itself and in a counted JIT's entries: it is
one where the block leaves and the loop arrives, so the counts of a JIT
that goes round read beside those of one that does not, and
`instructions a block` is still what a block is long. The blocks entered
are `arrived + fell - walks + turns` (`Ran::of`), and the line says the
turns apart: `E blocks were entered, F of them fallen into from the
instruction before, G arrived at and T a turn taken inside a block that
branched to its own start`. The block counts its turns itself, in the
state's tally, on its way out; the loop counts nothing for them. The
state is 824 bytes for 800: `turns_from`, and the tally's `turns` and
`turns_cut`. (A JIT that counts what runs a block at a time has the block
count its turns itself as well, since blocks go to each other: below.)

*What holds it.* `--jit-slices` at 1, 7 and 131,072 over the image and the
library beside it finds no slice that differs, and says of each run how
many of the blocks entered were a turn inside and how often a block left
with less left than a turn -- a slice that ended inside a loop of one
block, which is where a turn that asked the wrong thing of what is left
would show: over the image with N of 7, 1,499,436 of the 3,621,827 blocks
entered were a turn inside and 500,562 slices ended inside such a loop;
with N of 131,072, 2,297,930 of 4,102,291 and 65; and with N of 1 no turn
is taken, a slice being one instruction.
`--jit-faults` has two routines that go round, each with its third turn's
load over the edge: one writes its base, its count, the word and a sum
after the load, and in the other a move under a condition writes a
register in the second turn alone. Two mistakes are the turn's
(`m32run-jit --jit-diff mutations`): `turn-left`, a turn taken with one
instruction less left than it runs, which changes a block's words and
shows in `cases`, which has two blocks that go round, and in the image's
own; and `turn-fault`, the loop's, a fault in a later turn put back as one
in the first, the turns before it uncounted. Both show in `--jit-faults
--mutate KIND`, and the crate's tests run the first beside the interpreter.
(A third, `turn-flags`, a turn begun with the flags the first found, went
with unit 7i, which made every turn begin as the first does.)

**Blocks that go to each other.** The second half of stage 7e. A block
that left for an address went back to
the loop, which arrived at the address, found what was made of the record
there and entered it: some 120 host instructions between the last word of
one block and the first of the next, where the two are four or five guest
instructions each. The loop now does that once for a pair of blocks, and
leaves a branch from the one's way out to the other's words: a *link*. In
the profile's mix 48.4 million of the 90.4 million blocks a run enters are
entered so, and the loop comes to 41.8 million where it came to 90.3.

*A way out.* A block had one end, which made where the guest goes next into
a value -- for a branch under a condition, a select between two addresses
-- and returned it. It has a way out now for each address it can leave for
(`Emitter::way`, `Leave` in `emit.rs`): what that way out answers, loaded
into `x3` from sixty-four bits the block keeps behind its words; a `b` to
the word after it; and behind that what hands `x3` back to whoever called
-- the two words `mov x0, x3 ; ret` until unit 7i, and since then a branch
to the block's way back to the loop, which stores the guest's registers
and flags first (below). A branch under a condition, a `cbz`, and a return
under a condition whose line goes on have two, with one `cbnz` in front to
choose (`Emitter::epilogue`). Everything a block does at its end whichever
way it leaves comes before them: its count of itself and what is left of
the slice -- and until unit 7i the registers it changed and the flags
written to the state and the callee-saved registers it used popped. So the
next record finds everything where it looks by the time the `b` is
reached, and the `b` can as well go into another block as back. That one
word is all a link is.

*What a block answers.* A block answered the address, and the loop read
the rest off the block it had entered: the set its last record names,
whether the line goes on past it, which record is after it. With blocks
going on to each other the block that comes back is not the one that was
entered. So a block of a JIT's answers where the JIT keeps *the way out it
left by* (`Way` in `ways.rs`; the answer has bit 63 on it, `A_WAY`, which
no address and no value of a register's has): the address, the set the
branch names, whether the line goes on there and to which record, and
whether the way out is linked. A block's ways out are made before the host
is handed its words -- the words hold their addresses, which `Jit::place`
writes into the sixty-four bits (`Emitter::keep`) -- and stay where they
are while the JIT lives, like the words (`Tail`, `Held`). What a register
held is answered as it was, under `BY_VALUE`, and the loop needs nothing
more for it, with two exceptions: the line goes on past the block, a
return under a condition, so that a value that is the address after it is
fallen into as the interpreter falls into it; or bit 0 of the value is no
instruction set, a Thumb write of the pc. There the block says which way
out it left by in its own word of the state (`turns_from`, which a block
has finished with by its end), and marks the value `SEE_WAY` (bit 34;
`by_a_way` in `run.rs`). The emitter with nobody to keep its books
(`ios32_jit_emit`: the differential's blocks, and the oracles') leaves the
address in the sixty-four bits, so those blocks answer what a block always
did; `Ios32JitBlock::entry` says which word of one is the function.

*The way in by a link.* Beside the words the loop enters a block at
(`Layout::entry`) is a second entry, for another block's branch
(`Layout::linked`, five words since unit 7i, which put it behind the loop's
entry and its loads): `sub x4, x1, #records ; tbnz x4, #63, <not
entered>`, which is the loop's own question before it enters a block --
that what is left of the slice is enough for all of it -- asked of the same
number; for a block that asks FPSCR's length and stride, that question
too; then the entry is counted in the state's tally
(`Ios32Tally::linked`), and the words go on into the ones the loop enters
at. Where either question says no, the block has changed nothing, and
returns `x3` -- which still holds what the block before loaded there: that
block's way out, answered exactly as if it had not been linked -- by its
way back to the loop, which stores what the block before left in the
homes. From there
the loop does what it always did: arrives or falls, finds the block too
long for what is left, or is told it was not entered, and has the
interpreter walk. So a slice ends where it ended, by the code that ended
it.

*When a link is made.* By the loop, where it next goes from a way out to
something made (`Jit::link`): it notes the way out a block answered in its
frame (`Kept::from`), and on its way to whatever comes next asks one byte
of it -- whether it is still to be linked -- so that a way out is linked
once, or found never to be, and is not asked about again (`Way::unlinked`,
`never`). The link itself is under the JIT's lock: the host writes the
branch (`Ios32JitHost::patch`, `JitCode::patch`), and the JIT keeps the
list of the words it had written (`Links`, `Ledger::undo_links`).

A way out the line *falls* from goes to the record after the block's last,
and that is where the loop is: a fall is no arrival, and nothing more is
asked. A way out by a *branch* stands for an arrival, which the link goes
round, so the arrival has to be one that would always have answered the
same record:

- the loop came to the address the branch names. An arrival the host
  answered that came back somewhere else -- a stand-in ran, an import was
  answered -- is never linked;
- the record there is of the instruction set the branch names: no link
  goes across a change of set that the arrival would not have settled;
- the arrival is the loop's own for this interpreter
  (`Place::is_its_own_arrival`, the question 7e-1 asks for a turn: a
  verified record of the cached image at that address, which is no stub's,
  trap's or stand-in's), in a slice whose arrivals are plain;
- and the block the way out is of is of the same image, since an arrival
  in another image is the host's, which moves the tables the loop reads.

A record once verified stays so, and an interpreter's stubs and stand-ins
are whole before its first slice. What can change is in the next two
paragraphs: another interpreter, and an image's map.

*Every interpreter of the session.* A JIT is a session's, and a link made
by one thread is taken by every thread. Two interpreters of one session
can differ in where an arrival is the host's: one made after a library was
loaded has that library's stubs and stand-ins, and one made before has
not (`Interpreter::settleStandins`). So the JIT keeps apart the kinds of
interpreter that run slices in it -- by three words of the state: where
the import stubs are, what the table of stand-ins spans, how many there
are (`Seen`, asked as a slice begins) -- and the first slice of a kind it
has not seen has every link undone and that interpreter's stubs and
stand-ins noted (`Jit::seen_anew`, `Ledger::host_answers`). No link is
made to an address any interpreter seen has a stub or a stand-in at, and
an interpreter is seen before it runs a block. With more than four kinds
the JIT makes no link again, and no block of it goes round.

*One question.* A link stands for an arrival, and so does a turn inside a
block: each skips `plain_arrival`, and is right for a thread only where
that thread's arrival would have been the loop's own and would have
answered the same record. That is asked in one place and one way
(`loops_own`, `run.rs`): of the interpreter at hand, that an arrival is
the loop's own at all (`IOS32_INTERPRETER_PLAIN_ARRIVAL`) and that the
place is its own arrival (`Place::is_its_own_arrival`); and of the JIT's
ledger, that no interpreter seen has a stub or a stand-in at the address
and that no image's map has given it up (`Ledger::host_answers`), with the
kinds of interpreter still kept apart. `Jit::link` asks it of the block it
has come to; `Jit::compile` asks it of a block's own first record before
it lets the block go round. Until this was one question a turn was asked
of the interpreter the block was made for and of no other: an interpreter
that came later with a stand-in at that record, and fell into the block --
which is no arrival -- went round past its stand-in from the second turn
on. Now the first slice of a kind not seen (`Jit::seen_anew`, which every
JIT asks, one that links nothing too) undoes, beside the links, the turn
of every block that goes round at an address that is the host's for the
newcomer: its branch back is written over with the branch to where the
block leaves, for good (`Ledger::unturn`), and the block leaves for its
own first record at the end of each turn, where the loop arrives and the
stand-in answers.

*An address a map gives up.* One thing writes an image's map after it is
built: `lowerOnDemand`, which lowers the code at an address again in the
set a branch named and has the map give those addresses up, so that every
fetch finds them in the run from then on. Where what it gave up was a
record somebody had verified -- the walk's reading in the other set -- an
arrival there was the loop's own until that moment, and a link or a turn
may stand for it. So the host says so, when the map is written, to every
JIT there is (`tellJitsOfAddressesGivenUp`, `ios32_jit_given_up`,
`Jit::given_up`): the range is the host's from then on
(`Ledger::host_answers`), every link is undone -- to be made again by the
loop where the one question still says yes -- and a block that goes round
at one of those addresses has its turn undone for good. A thread that was
on its way through a link at that moment runs the one block the link went
to, as one that had arrived a moment earlier would have.

*Why one word may be written while a thread is running it.* A link is
made, and undone, while other threads are in the block it is part of. The
architecture says which instructions that may be done to (the Arm ARM,
"Concurrent modification and execution of instructions"): where the
instruction that was there and the instruction written are both among a
short list -- `B`, `BL`, `NOP`, `BRK`, `SVC`, `HVC`, `SMC`, `ISB` -- a
thread executing that address executes the one or the other, whole. Of
any other pair it promises nothing. So the word a link is written over is
a `b`, as made, and is only ever written with a `b`: a thread at a way out
goes to the block the link names or to the two words that take it back to
the loop, and both are right. `JitCode::patch` writes nothing else -- it
reads the word that is there and refuses unless that and the new one are
both a `b` -- and writes the four bytes, at an address that is a multiple
of four, in one store, so that no thread fetches half of each. The
instruction cache is told afterwards (`sys_icache_invalidate`), as it is
of a block; a core that still has the old word executes the old word a
little longer, which is a thread having passed a moment earlier. That is
also why the turn of a block that goes round is four words where it was
three: its branch back was a test of what is left (`tbz`), which is not
on the list, and is now that test and a `b` after it (`Round`). Nothing
else of a block is ever written, and a link is never undone for the
code's sake: nothing compiled is freed or moved while the JIT lives.

The word is written the way a block is, on each backing of the code
buffer: under the thread's toggle of the MAP_JIT region -- which is the
writing thread's alone, so the region stays executable for the threads
that are in it -- or through the second view of the same pages. A device's
prepared region is the two views again, with the debugger asked in
between (`JitCode::mapTwoViews`): the write is the same store through the
same view, but whether a region prepared so takes a write to a page that
has been run from is the phone's to say, and has not been tried
([debugging.md](debugging.md), `IOS32_JIT_LINKS`).

*What brings a thread back.* The loop asks two things of the process on
its way to every block: whether a memory watch is armed, and whether the
null page's switch is as it was when the blocks were made. A thread going
from block to block by links is on its way to none, and neither is one
going round inside a block. So whoever throws either switch says so, to
every JIT there is (`detail::g_switch_thrown`, which `setMemoryWatch`,
`setStoreLog` and `setNullPageFaults` call once the switch is as it is to
be; `tellJitsOfSwitches`, `ios32_jit_switched`, `Jit::switched`), and the
JIT undoes what stands between a thread and the loop:

- *a memory watch armed*: every link is written back as it was made, and
  the branch back of every block that goes round is pointed at where the
  block leaves (`Jit::watched`, `Ledger::turn_each`, `Round::undone`). A
  thread comes back to the loop at the end of the block it is in -- of the
  turn it is in -- and the loop, finding the watch, hands what is left of
  its slice to the interpreter, which tells the watch of every store. The
  loop does the same itself where it finds a watch armed by a hand that
  could not say. Once no watch is armed the links are made again by the
  loop as it comes to them, and the turns by the first slice that begins
  (`Jit::turn_again`);
- *the null page's switch*: the same, and what was compiled is forgotten
  (`Jit::regard_null_page`, `Blocks::forget`): each block made before is
  marked, and no link is made from one or to one again. A thread comes
  back, and the block made in place of the one it was in has a guard in
  front of its loads, or has none.

A link is not made while either stands in the way: `Jit::link` asks both
again under the lock the undoing takes, since a link made a moment after
its undoing would stay. So a thread runs on after a switch is thrown for
as long as it did before there were links: to the end of the block it is
in.

*Counting.* A block entered by a link is a block entered: `entered` is
`arrived + fell - walks + turns + linked` (`Ran::of`), and the line says
them apart -- `E blocks were entered, F of them fallen into from the
instruction before, G arrived at, T a turn taken inside a block that
branched to its own start and K entered from another block by a link` --
and then `; N links were made between blocks`, with ` and M of them
undone` where any were. The block counts the entry itself, on its way in,
in the tally of the state it runs over. A JIT that counts what runs a
block at a time (a harness's) has its blocks do that too, since the loop
that counted an entry is not there: an entry by a link, and the turns
taken inside, are each added to sixty-four bits of the block's own, in one
step no other thread comes between (`ldadd`; `Emitter::count_what_runs`,
`Layout::entries`). The state is 832 bytes for 824: the tally's `linked`.

*Refusing links, and a buffer that is full.* `IOS32_JIT_LINKS=0`, read
once (`Jit::links`), has no JIT of the process make one: every way out
goes back to the loop as it is made to, no word is written after it is
installed, and the line says so. It is for comparing, and for a device
whose prepared region will not take the write. A block the code buffer
has no room for is no block, and the way out to it is found never to be
linked: it stays a way out.

*What it costs, and what it saves.* A link is eight host instructions:
the load of the answer and the branch on the way out, and on the way in
the test of what is left and the count of the entry. `what_the_loop_costs`
runs two blocks of six records that branch to each other
(`a_turn_costs`): 36.5 host instructions a block linked, for 119.0 with no
link made, 5 of them the records' own. What is left of the 36 was what a
block did at its two ends whoever came next -- its registers and flags
written to the state and read back from it -- which unit 7i took: 18.5
since ("The guest's registers and flags between blocks"). Every block is longer for it: 9,471,612 words over the staged
image's 209,017 blocks for 7,092,756, 11.4 a block. The loop itself
costs two host instructions more a block it comes to, the way out noted
and asked about; with links refused the functions measured cost what they
did (below). Host instructions a call through a session's JIT, 3358111c
and this, with links and with `IOS32_JIT_LINKS=0`:

| | 3358111c | with links | `IOS32_JIT_LINKS=0` |
|---|---|---|---|
| the integer DCT | 6,586.4 | 3,479.3 | 6,521.0 |
| the scalar doubles | 4,365,199 | 2,028,371 | 4,343,286 |
| singles of 2,353 | 42,444.2 | 38,496.3 | 42,393.7 |
| singles of 206 | 7,580.1 | 7,363.5 | 7,575.5 |
| criSvm_ExecuteMain | 30,625.1 | 24,336.8 | 30,542.6 |
| the render callback | 28,118.8 | 24,057.6 | 28,042.0 |
| the profile's mix, whole (millions) | 49,050.3 | 45,188.3 | 48,846.5 |

*What holds it.* `--jit-slices` at 1, 7 and 131,072 over the image and the
library beside it finds no slice that differs, and says how many links the
JITs made and how many blocks were entered by one: over the image with N
of 131,072, 1,788,281 of the 4,102,291 blocks entered, by 5,492 links;
over the library, 1,802,526 of 1,816,550 by 9,467; with N of 7, where a
slice ends inside a chain of linked blocks all the time, 384,299 of
3,621,827 and 387,772 of 1,461,198; with N of 1 no link is made. The
blocks entered are to the count what they were before there were links.
`--jit-threads` 4 and 8, at the three N, runs one session's JIT from that
many threads in turn and at once: nothing differs, and the two JITs
compile, link and enter the same to the count (7,003 links with N of 7).
`--jit-links` runs a routine linked every way a branch goes and one that
goes round, each to its end beside the interpreter, and then each on a
thread of its own with no end to its slice while another thread arms a
memory watch, and once more while another throws the null page's switch:
the thread comes back, the watch is told of its next store, the load is
the fault a device takes. `--jit-faults` has a routine whose fault is in a
block entered by a link; `--jit-standins` one that calls a function five
times from a loop, linked to it where it has no stand-in and never where
it has. All of it holds on two views as on the toggle. Three mistakes are
the links' (`m32run-jit --jit-diff mutations`): `link-left`, a block
entered by a link with one instruction less left than it runs, which
changes every block's words and shows in `--jit-slices 7`; `link-standin`,
the loop's, a link made where the host answered the arrival, which
`--jit-standins` shows; and `link-kept`, the loop's, the links left where
what was compiled is forgotten, which `--jit-links` shows by a thread that
does not come back. A fourth is the one question's: `turn-standin`, the
loop's, whether a block goes round asked of the one interpreter it was
made for, which `--jit-standins` shows with two interpreters of one JIT
whose tables differ -- a function that is a loop of one block, fallen
into, runs five turns for the interpreter with no stand-in at it, and for
the one that has is answered by the stand-in at the second, by the
interpreter and by the JIT the first made the block in. The crate's tests
run the words (`run.rs`, `mod words`): linked blocks beside the
interpreter in slices of 0 to 45 instructions, the two switches from
another thread and from the loop, a block a link comes to that is not to
be entered, two kinds of interpreter in one JIT for a link and for a
turn, an address a map gave up, and what a link costs.

**Ways out by a register.** Unit 7f of the plan. After links, what was
left of the loop between two blocks was the ways out that have no address
to be linked to: a block that leaves by `bx lr`, `pop {..., pc}`, `blx rN`,
`ldr pc, ...` or `mov pc, rN` came back to the loop every time, which made
an arrival -- the stub range, the trap range, the stand-ins' span, the
image's map, verified, the set named: some fifty host instructions -- and
then asked the cache in front of the blocks what was made of the record.
A return comes to the same few addresses again and again, and each time
the answer is the same record and the same block.

*The table of arrivals.* So the JIT keeps the arrivals it has an answer
for (`rust/crates/ios32-jit/src/arrivals.rs`), by what an arrival asks: the
address and the instruction set. An answer is the first three words of
what was made of a record (`Door`, the head of `blocks.rs`'s `Info`, laid
out as written): the address with bit 0 set where the record is Thumb,
which is what a register holds that a `bx` goes by; where the records of
the record's image begin; and the host's address of the block's entry for
links. The table is slots of one word, each nought or where such a thing
is kept, behind a first word that is its mask, and a cell names the table
that is to be read. It is sized from the image -- a slot to four bytes of
the largest image a block has been made of, a power of two between 4,096
and eight million slots, indexed by the address by two (`Arrivals::fit`,
asked where a block is compiled) -- so two addresses of one image share a
slot only where they are a whole table apart, neighbours never do, and the
pages of it that are ever written are those of the code that ran: the
memory is asked for as noughts. A slot shows the answer that came to it
last. (The cache in front of the blocks, by where a record lies, is asked
after it as after any arrival, and by a block fallen into: "The cache in
front of the blocks", below, says how large it is since.)

*Who puts an answer there.* The loop, after an arrival it made the long
way: where that arrival answered a record at the address the table was
asked about -- not one the host answered somewhere else, an import's call
that came back after it -- and a block is made of the record whose answer
the table does not show, `Jit::arrived` shows it, under the JIT's lock, if
the arrival there is the loop's own for every interpreter that has run a
slice in the JIT: `loops_own`, the one question a link and a turn ask
("One question" above), and not while one of the process's two switches
stands in the way. Where the question says no the answer is never shown.
So what is in the table is exactly the arrivals `plain_arrival` would
answer with that record, for every interpreter seen -- but for one thing
an interpreter has that the JIT does not keep, which image it has cached:
the arrival reads that image's map and no other, and an arrival at an
address of another image is the host's, which changes the tables the loop
reads. So whoever follows an answer first holds its image to the one the
interpreter has (`Interpreter::code`).

*Who reads it.* The loop, before it makes an arrival (`Jit::tabled`): for
an even pc, an answer whose record is in the set the branch before named
-- or no set was named, where the arrival takes the record the map has in
whichever set it is -- and whose image is this interpreter's. It leaves
the state as the arrival would have (`stop_pc`, the note of the set at
nought), counts an arrival and makes none. And a block, in its own words,
at a way out by a register's value where the value is all the loop would
need -- bit 0 of it the set, and no record the line goes on to
(`Emitter::probe`, of a block of a JIT that was told where its cell is,
`Emitter::probe_arrivals`; a block the differential makes asks no table).
It makes what it would answer the loop in `x3`, the value under
`IOS32_JIT_BY_VALUE` and `IOS32_JIT_PROBED`; reads the cell, the table's
mask, the slot of the value by two; and with a slot that shows nothing,
shows another address or set, or shows a record of another image than
`x0`'s, answers the loop. (It tells two words apart by an `eor` and a
`cbnz`, and computes in `x22`, which the loop's entry pushed: the guest's
flags are in NZCV and its registers in their homes, and go on into the
block found, since unit 7i.) Otherwise it leaves the note of the set at
nought, counts itself in the state's tally, marks its answer
`IOS32_JIT_PROBE_HIT` and branches to the block's entry for links -- the
entry a link comes to, which asks what the loop asks before it enters a
block and, where the block is not to be entered, answers what is in `x3`:
the loop then arrives as it always did, and takes the count back by the
mark. Twenty-four words on the way to a block found, ten to none, and the
way back's twenty to that.

*What a reader can see.* Neither reader takes a lock, and both read
memory another thread may be writing. What they read is three words -- the
cell, the mask, a slot -- each aligned and written whole; a table is kept
where it is while the JIT lives, with its mask written before the cell
names it; and what a slot names was whole before the slot named it, on
the shelf it never leaves, and nothing of it that a reader reads is
written again. So a reader finds an answer that was right when it was
shown, or nothing: there is no half of anything to see. What can change
under it is whether the answer is still to be followed, and that is the
next paragraph: whoever finds that out takes the answer away, and a
reader that already had it in hand follows that one answer -- into one
block, at whose end it is back at a way out and reads the table again.
That is what a thread does that had executed a link's branch a moment
before the link was written back, and nothing a slice of the interpreter's
could not have done by arriving a moment earlier.

*The two switches, another interpreter, a map.* A thread going from block
to block by what its ways out find in the table is on its way to no
question of the loop's, like one among linked blocks. So where a memory
watch is armed the cell is made to name a table of one slot that shows
nothing (`Jit::watched`, `Arrivals::read`: by whoever arms it, through
`Jit::switched`, and by the loop where it finds one), and is put back by
the first slice that begins with none; and where the null page's switch
is thrown every answer is taken out of the table with the blocks
forgotten (`Jit::regard_null_page`, `Arrivals::empty`: each slot that
shows one is nought again), and the blocks made in their place are shown
as the loop comes to them. `Jit::arrived` asks both switches again under
the lock the emptying takes. The first slice of an interpreter of a kind
not seen empties the table too, before that interpreter reads it
(`Jit::seen_anew`), and so does a map that gives an address up
(`Jit::given_up`): what is shown again is what the one question still
says yes to. With more kinds of interpreter than the JIT keeps apart
nothing is shown again.

*Counting.* A block entered from a way out by a register is a block
entered: the entry it comes in by counts it in the tally's `linked`, as
it counts one a link came to, and the way out counts it in `probed`, so
the line says the two apart -- `K entered from another block by a link
and P from another block's way out by a register` -- and `entered` is
what it was. `; A of the arrivals were answered by the table of arrivals,
in which an answer was put D times, in S slots, and M ways out by a
register found no block in it to enter` follows the links: `A` is among
the arrived at. The state is 856 bytes for 832, and the ABI's version 13.
A JIT that counts what runs a block at a time counts these entries as it
counts a link's, in the block entered.

*Refused with the links.* `IOS32_JIT_LINKS=0` has no JIT keep a table: no
answer is shown, no block is made with the words that ask, and the loop
of such a JIT is made apart (`Jit::run_as`), with nothing in it that
asks. The line says `; no link was made between blocks, no arrival
answered from a table and no table asked at a way out by a register,
IOS32_JIT_LINKS being 0`.

*What it costs, and what it saves.* By the crate's test of the words
(`what_the_loop_costs`): two blocks that go to each other by a register,
each a count and a `bx`, are 115.0 host instructions a block arrived at
and 38.0 where each way out finds the other in the table -- what a block
linked costs, and the asking. An arrival of the loop's that the table
answers is 115.0 for 131.0 with the block that stands in there: the
arrival's fifty for the table's thirty-five, with the cache in front of
the blocks asked after it as after any arrival. (Carried from the table to
the block's entry it would spare that lookup, which is eight host
instructions and not the fifteen put on it; it is not carried, since no
form of it costs a block fallen into nothing: "The answer not carried",
below.) A way out by a
register that finds nothing costs the block ten words and the loop four
over what it did.

Host instructions a call through a session's JIT (`IOS32_ENGINE=jit
build/m32run-jit IMAGE --classes 0 --bench FN:N` under `/usr/bin/time -l`,
the least of three of many calls less the least of three of one, by the
calls between), the tree before and this one, with links and with
`IOS32_JIT_LINKS=0`:

                            58e5123a      this tree           58e5123a refused  this tree refused
    the integer DCT          3,538.2        3,501.3   -1.0%          6,528.7        6,539.2   +0.2%
    the scalar doubles     2,033,612      2,023,451   -0.5%        4,347,249      4,333,134   -0.3%
    singles of 2,353        39,002.4       38,047.3   -2.4%         42,143.0       42,758.8   +1.5%
    singles of 206           7,416.5        7,215.6   -2.7%          7,595.1        7,657.5   +0.8%
    criSvm_ExecuteMain      24,468.7       23,418.0   -4.3%         30,635.3       30,801.0   +0.5%
    the render callback     24,176.6       23,150.2   -4.2%         28,104.8       28,279.3   +0.6%
    the mix, M              45,591.8       45,204.3   -0.8%         49,258.8       49,816.5   +1.1%

It is a few per cent and not the plan's forty, and the reason is what
these calls are and not what a way out costs. The plan counted 29.6% of
the mix's blocks as ending at a register and took them for returns inside
a call; the mix is thirty functions called one at a time, thirty-one
million slices of fourteen instructions, and nearly all of those ways out
are the return that ends the call: to the sentinel, where there is no
block, and to which a link stands no nearer than the table does. Of the
profile's mix's 90,425,582 blocks the loop arrives at 34,940,971 where it
arrived at 40.8 million, and the table answers 32,270,763 of those
arrivals -- a slice's first, mostly -- at sixteen host instructions the
cheaper; 5,867,566 blocks are entered from another block's way out by a
register; and 25,260,236 ways out by a register find no block, the
call's own return among them every time, at fourteen host instructions
more than before. The three sums come to little: 45,204.3 M host
instructions for 45,591.8 by the whole process, most of which is not the
way between blocks at all: twenty-five million calls at some nine hundred
host instructions each and six million stops at an import at as many, by
the plan's own counts of each. (The plan's figure of host instructions a guest
instruction was read by an instrument that is not in the tree; by its
model, which counts a block's way in and not the call around it, the mix
was to go from 17.2 to 10.9 by this unit, and it does not move.) What
moves is a function that
returns inside its own call (criSvm_ExecuteMain, the render callback: over
four per cent), and a guest whose slices are long: a session's slice is
131,072 instructions or ends at an import, and its returns go to its
callers. That is the phone's to say, by `P` beside `M` in the line.

With links refused this tree is within a half per cent of the tree
before with links refused, but for the mix and the two of NEON, 0.8 to
1.5% more. A JIT that links nothing asks, as each slice begins, whether
its interpreter's kind has been seen -- which only a JIT that links asked
before, and which a block that goes round needs of every JIT ("One
question") -- and that is some eighteen host instructions a slice by the
mix's count, of slices that are fourteen guest instructions long there.
The loop of such a JIT is otherwise what it was: a block arrived at
131.03 by the crate's test, one fallen into 85.02.
(A word of the state says so since: below, "Seen, a word of the state".)

Speed by turns (the bench's own `ms total`, the four by turns nine times,
least / median, on a Mac the crawls were running on, load 6 to 11):

                                   58e5123a           this tree                  58e5123a refused   this tree refused
    the integer DCT x 200,000        32.0 / 32.7        32.2 / 32.7    0.99x       58.1 / 58.5        56.4 / 56.8
    the scalar doubles x 400         77.7 / 78.9        77.0 / 78.6    1.01x      115.7 / 118.0      112.5 / 115.8
    singles of 2,353 x 20,000        44.3 / 44.8        41.4 / 42.7    1.07x       47.3 / 47.5        47.5 / 47.7
    singles of 206 x 200,000         72.3 / 75.2        74.6 / 75.8    0.97x       74.7 / 77.2        75.1 / 77.9
    criSvm_ExecuteMain x 200,000    219.1 / 222.4      216.8 / 220.1   1.01x      287.9 / 292.4      286.3 / 287.1
    the render callback x 200,000   213.0 / 218.0      205.0 / 214.0   1.04x      267.3 / 268.7      266.7 / 269.6
    --bench-mix                   1,748.2 / 1,777.5  1,752.6 / 1,766.1 1.00x    1,986.4 / 2,030.3  2,004.0 / 2,021.1

Which is what the counts of host instructions say: nothing here is slower
by more than its noise, and what gains is a function that returns inside
its own call, by a few per cent.

The interpreter is not slower: `ios32_interpreter_run` is the 6,736
instructions it was, word for word but for the addresses of constants
outside it, and `_run_checked` 7,808, `_step` 5,536 and `_step_checked`
6,218 likewise. `m32run`, which has no JIT, by the whole process's host
instructions, the least of three: `--bench-mix` 73,704.1 M for 73,714.2,
`--bench ADDR` of the scalar doubles 35.57 M a call for 35.59,
`--sendwalks` 3,110.0 M for 3,154.8, `--bench-import _malloc` 1,451.4 M for
1,450.8 and `_strlen` 1,468.3 M for 1,466.3.

*What holds it.* `--jit-slices` at 1, 7 and 131,072 over the image and
the library beside it finds no slice that differs, with the blocks
entered to the count what they were, and says what the table did
(`...from another block's way out by a register...`): a function run
alone to its first import returns to nobody, so there it is mostly a
slice's first arrival that the table answers. `--jit-threads` 4 and 8 at
the three N find nothing that differs, and the two JITs compile, link and
enter the same to the count; which thread's arrival showed an answer, and
who found it, is the clock's and is said and not compared. (So is one thing
that is older than the table and was taken for the links': with eight
threads and slices of one instruction the round at once entered one or two
blocks fewer than the round in turn, one run in three. The loop reads the
cache in front of the blocks, on a miss has the block made or found under
the lock, and reads the slot again; two records of one slot asked for by
two threads at once, and the slot is the other's by then: the loop takes
that for a record nobody has verified and walks one instruction, which is
right. Asked again instead it was two to six host instructions more on the
way to every block, three ways tried, so the loop is as it was, and the
probe says how many blocks went so and holds the rest to the count. Since
the cache has a slot to a record, two records of one image share none, and
this is a thing of two images' records: "The cache in front of the
blocks", below.) `--jit-links`
has a third routine, two blocks that go to each other by `bx` under a
condition (so that the line goes on and the two are one table), run to
its end beside the interpreter -- 1,995 of its 2,000 blocks entered from
the other's way out -- and then on a thread of its own with no end to its
slice while another thread arms a memory watch, and again while another
throws the null page's switch: the thread comes back, the watch is told
of its next store, the load is the fault a device takes. `--jit-faults`
has a routine whose fault is in a block entered from a way out by a
register, put back as any is. `--jit-standins` has two interpreters of
one JIT call a function five times through a register: the table answers
the calls of the one with no stand-in at it, and none of the other's,
which are the host's, all five. All of it holds on two views as on the
toggle, and with `IOS32_JIT_LINKS=0`, where nobody asks a table. Two
mistakes are the table's, both the loop's (`m32run-jit --jit-diff
mutations` lists thirty-nine): `probe-standin`, an answer shown, or left,
where the host answers the arrival for an interpreter seen, which
`--jit-standins` shows by five calls answered with the function's own
block; and `probe-kept`, the table left as it is by the two switches,
which `--jit-links` shows by a thread that does not come back for either.
The crate's tests run the words (`run.rs`, `mod words`): an arrival the
table answers beside the interpreter in slices of 0 to 14 instructions,
in the set named and in the other, to the sentinel; two kinds of
interpreter in one JIT; the two switches and a map that gives an address
up; a thread going from block to block by the table while another throws
each switch; and what it costs.

**The guest's registers and flags between blocks.** Unit 7i of the plan.
Once blocks went on into each other -- by a
link, by what a way out found in the table of arrivals, round a block's own
turn -- what was left between two of them was what a block did at its two
ends whoever came next: it wrote back every guest register it had changed
and the flags (four `cset`s and four byte stores), and the block after it
loaded every register it read and brought the flags into NZCV (a word and
six instructions). Two blocks of six records linked to each other spent
eighteen host instructions a block on that, of 36.5. A phone's session of
a large Unity image entered 10.75 G blocks by a link and 1.65 G from a way
out by a register in 197 seconds, against some 0.41 G the loop entered.

*Homes.* Every guest register lives in a host register of its own, the same
in every block (`cache.rs`, `HOMES`): r0 to r11 in `x6` to `x17`, r12, sp
and lr in `x19` to `x21`. And the guest's flags are in NZCV from a block's
first word to its last (`Flags::InHost`, `State::START`). So a block's body
loads no register and writes none back, and nothing is written at a way
out: a link, a way out that finds a block in the table, and a turn each go
on with everything where the next record looks for it. The register cache
that handed host registers out as a block first touched guest registers is
gone, and with it every load and store a block's body made of them.

*The loop's entry and the way back.* The words the loop calls
(`Layout::entry`) push `x19` to `x22` -- the last three homes, and `x22`,
which a way out by a register's value computes in (`X::P0`) -- load all
fifteen registers into their homes (seven `ldp` and an `ldr`), bring the
flags into NZCV and branch past the way in by a link to where the two
entries come together (`Layout::joined`): eighteen words. Every way out
that does not go on into another block branches to one place behind the
ways out (`Emitter::way_back`, `Layout::back`): every register stored from
its home (seven `stp` and a `str`), the flags a byte each, the pops, and
`mov x0, x3 ; ret`: twenty words. A way in by a link that turns the block
away goes there by the block's first word, a `b`, and stores what the block
before left in the homes. Between the loop's entry and its way back the
state's registers and flags are what the last way back left; the host's are
the guest's. Two mistakes are of this (`m32run-jit --jit-diff mutations`):
`entry-flags`, the loop's entry leaving NZCV as the loop had it, and
`leave-order`, the registers stored after the pops; both change every
block's words and show in `--jit-slices 7 1 mix`.

*What a fault puts back.* Every line says every register is in its home and
the flags in NZCV (`AccessLine::written` is `cache::ALL`), and
`Jit::recover` puts all fifteen back from the frame, whatever block came
before. The handler keeps `x0` to `x28`, which has the three callee-saved
homes; the pad's jump puts back what the loop had in them.

*A compare of floating point.* The host's `fcmp` takes NZCV, which holds the
guest's flags in every block now: it parks them in `x5` (`mrs`) and leaves
FPSCR's flags in NZCV for a `vmrs` right after it, which then has no word;
any other record puts the guest's back first (`msr`), and so do the block's
end and a compare under a condition, inside its skip (`State::parked`).

*What a block is now.* In front, the word a turned-away link leaves by, the
loop's entry, and the way in by a link (24 words, 34 where the block asks
FPSCR); behind the ways out, the way back (20). Over the staged image's
211,186 blocks that is 16,311,236 words for 10,613,079, 77 a block for 50:
what a linked run of blocks executes of it is the body, the ways out and the
five words of the way in by a link, and the rest is the loop's.

*What it costs and what it saves.* `what_the_loop_costs`, by the words: two
blocks of six records linked to each other, 18.5 host instructions a block
for 36.5 -- 13.5 over the records' own, the link's own eight with the
block's count of itself and its condition made a value; two of a count and
a `bx` that go to each other by the table, 35.0 for 38.0. The loop's way
into a block and back is the dearer: the six with no link made 136.0 for
117.0, the two of a count and a `bx` arrived at 150.0 for 115.0 -- every
register loaded and stored, the flags brought and written, three homes
pushed and popped, where a block of a few registers had loaded and stored
those. Host instructions a call through a session's JIT (`IOS32_ENGINE=jit
--bench`, many calls less one, the least of three; d05fbb33 and this):

| | d05fbb33 | 7i | |
|---|---|---|---|
| the integer DCT | 3,020.8 | 2,475.0 | -18.1% |
| the scalar doubles | 1,793,650 | 1,513,567 | -15.6% |
| singles of 2,353 | 35,255.8 | 34,667.2 | -1.7% |
| singles of 206 | 6,324.6 | 6,420.3 | +1.5% |
| criSvm_ExecuteMain | 22,865.1 | 22,552.8 | -1.4% |
| the render callback | 22,444.5 | 22,319.2 | -0.6% |
| the profile's mix, whole (millions) | 43,074.8 | 43,415.9 | +0.8% |

The mix is a harness's: each of its 25 million calls is the loop's entry and
a way back, and 34 million of its 89 million blocks are entered by the loop.
A phone's session enters thirty-nine of every forty by a link, the table or
a turn. In time (the benches' own `ms total`, the two binaries in turn, the
least of nine) the gain is the larger: the integer DCT 1.47 times as fast,
the scalar doubles 1.27, criSvm_ExecuteMain and the render callback 1.07,
the mix and the singles of 206 as they were. The likely reason, not measured
apart: a store of a register or a flag and its load again just after, which
the host waits on, no longer comes between two blocks, as 7m took it from
between two records of floating point.

*What holds it.* `--jit-slices` at 1, 7 and 131,072 over the image and the
library beside it: no slice differs, and the blocks entered, the turns, the
links and the blocks entered by one are what they were, to the count.
`--jit-diff all`: 3,779 of the image's functions agree with the interpreter
on the registers, the flags, d0 to d31 and memory, none differs, 117 are not
reproducible, as before. `--jit-faults`, `--jit-links`, `--jit-standins`,
`--jit-threads`, the oracles through blocks and the record (`tests/frozen/jit.txt`,
made again: every block's words moved, and no function of the runs stops
another way, runs another number of instructions or enters another number
of blocks) hold, on two views as on the toggle. The crate's tests run the
words: two blocks that set the flags in one and read the carry first in the
other, and read what the other wrote, by a link and by the table, beside
the interpreter in slices of 0 to 45
(`registers_and_flags_go_from_block_to_block_in_the_hosts_and_leave_what_the_interpreter_leaves`),
and the two mistakes beside it.

**The cache in front of the blocks.** The loop finds what was made of a
record by a direct-mapped cache (`Blocks::find`, `blocks.rs`): a slot is a
record's by where the record lies, `(address >> 4) & mask`, and names what
was made of it or nothing, and a slot that names another record's is a
miss -- the JIT's lock, the map behind the cache, the slot shown again
(`Jit::miss`): some 350 host instructions by the plan's count. It had 16,384
slots. A phone's session of an image compiled 16,817 blocks, and one of a
large Unity image far more, so every slot was shared, and two hot records of
one slot missed each other every time either came round.

*A slot to a record.* It has 8,388,608 slots now (`CACHE_BITS`, 23), the
most the table of arrivals has (`arrivals::MOST`). An image's records lie
one after another, so every record of an image of up to eight million --
the largest here has 6.9 million -- has a slot of its own, and a miss is a
record's first time, a record of one image whose slot one of another
image's has, or two threads at once. The mask is a constant as it was, and
the lookup the three instructions it was: where the slots are, the slot's
number by one `ubfx`, the slot.

*Its memory.* The slots are pages the system hands over as noughts
(`shelf.rs`, `Front`: `mmap`, read and written and never run -- not the
allocator, which may hand a session's JIT pages the last one gave back and
write every byte of them to nought first). None of them is memory until a
slot on it is given something, and nothing walks them: the shelf lists the
slots it gives an entry, and where every slot is to show nothing -- the
null page's switch, `Blocks::forget` -- it has those show nothing
(`Shelf::show_nothing`). So the cache costs the pages of the records that
ran, at half their bytes (a slot is eight bytes and a record sixteen), and
sixty-four megabytes of addresses a JIT, of an app that has the extended
address space. Over 97,030 of a large Unity image's functions in one
session's JIT -- the start of each, 165 thousand things made across 72% of
its table, which is as thin as a session spreads -- the process's peak
footprint is 302.5 MB for 271.0.

*Why not sized from the image.* The table of arrivals is sized by the
largest image a block was made of, and a larger one is made where a larger
image comes, read through a cell. For the cache that is a load more on the
way to every block -- the cell, the mask beside the slots, then the slot --
and an old table in a reader's hand to reason about. A table sized from an
image is a slot to each of its records too, so its pages are these pages;
what this spends instead is addresses, and no reader ever has slots the
shelf does not.

*What a reader sees.* What it always did: a slot is one atomic word,
written whole, naming what was whole before it named it and is kept where
it is while the JIT lives. The slots are never replaced, so a reader has
the slots the shelf has; a slot shown nothing a moment after a reader
loaded it is a block that reader runs once more, as before.

*The instantiation `--mutate` runs* uses the first 16,384 slots, the cache
as it was (`Jit::MASK`, `CHECKED_MASK`): two records of the staged image
share a slot there, so that the record's runs of it still notice a cache
answered without its record compared (`cache-tag`). Its answers are the
same: nothing the record holds counts a miss.

*Counting.* A miss is counted by the loop, in the state's tally, which is
the thread's own (`Ios32Tally::missed`), and so is whether what was made
was found behind the cache (`found_behind`): a slot another record had
taken since, or a record another thread had just made. The line says `;
the cache in front of the blocks missed M times in S slots, R of them where
something had been made of the record before`, and `--jit-threads` says it
of each JIT. The state is 872 bytes for 856, and the ABI's version 14.

*What it did.* `--jit-threads 1 131072 1`, one session's JIT over every
function, and two sessions' lines:

| | misses, 16,384 slots | of them found behind | misses, a slot a record | of them found behind |
|---|---|---|---|---|
| a large Unity image, 97,030 functions (143,793 blocks) | 169,014 | 4,191 | 164,823 | 0 |
| the staged image and the library, 6,417 functions (13,115 blocks) | 13,462 | 32 | 13,430 | 0 |
| the profile's mix (260 blocks) | 260 | 0 | 260 | 0 |
| the Unity image's 460 initialisers (571 blocks) | 571 | 0 | 571 | 0 |

A harness's run comes to each function once or a few times, so most of its
misses are first times; what an app's frames come round to again and
again is the phone's to say, by `R`.

*What it costs.* `what_the_loop_costs` (the crate's test) is what it was: a
block arrived at 131.03 host instructions, 115.03 where the table answers
the arrival, one fallen into 85.04 for 85.02, a walk 89.06 for 89.08 and a
record walked 65.00. Host instructions a call through a session's JIT,
04ba4a49 and this (`IOS32_ENGINE=jit build/m32run-jit IMAGE --classes 0
--bench FN:N` under `/usr/bin/time -l`, the least of three of many calls less
the least of three of two, the two binaries by turns), with links and with
`IOS32_JIT_LINKS=0`:

                            04ba4a49     this tree       04ba4a49 refused  this tree refused
    the integer DCT          3,499.7       3,496.0          6,570.1          6,545.4
    the scalar doubles     2,019,092     2,015,165        4,346,971        4,342,922
    singles of 2,353        37,663.9      37,532.0         42,360.7         42,591.8
    singles of 206           7,205.0       7,200.6          7,635.0          7,651.7
    criSvm_ExecuteMain      23,377.7      23,373.3         30,692.8         30,697.9
    the render callback     22,833.6      22,844.2         27,974.8         27,990.8
    shifts by a register     1,351.5       1,345.5          1,335.4          1,330.9
    tests and fields         1,744.0       1,736.2          2,460.3          2,455.6
    bit fields              43,266.4      43,367.9         96,357.0         96,321.9
    the mix, M              44,623.9      44,622.3         49,319.4         49,320.5

The last three are the large Unity image's, which the harness can call and
which run 7g's forms, 400,000 calls of the first two and 40,000 of the
third: the image's load is 2.4 thousand million host instructions, and fewer
calls are its noise. Every row is the base's to its noise, which by runs of
the singles of 2,353 refused a hundred thousand times is a few tenths of a
per cent of a run's calls (42,370.8 and 42,379.8 the least of three). The
interpreter is not slower: `ios32_interpreter_run` is the 6,736 instructions
it was, word for word but for the addresses of constants outside it, and
`_run_checked` 7,808, `_step` 5,536 and `_step_checked` 6,218 likewise;
`m32run`, by the whole process, the least of three: `--bench-mix` 73,654.4 M
for 73,672.3, `--bench ADDR:400` of the scalar doubles 15,499.6 M for
15,500.5, `--sendwalks` 3,207.7 M for 3,143.3, `--bench-import _malloc`
1,456.7 M for 1,456.5.

*A switch thrown.* `cache-kept`, a mistake of the loop's (forty in all,
nine the loop's): the cache left showing what it showed where what was
compiled is forgotten, so that the loop's lookup finds a block made the
other way. `--jit-links` shows it -- the thread that was among blocks
loading from the null page, the switch thrown by another, finds them again
and takes no fault -- and so does the crate's test of the null page's
switch, where the block made without a guard is entered after it.

*Seen, a word of the state.* A slice asked, as it began, whether the JIT
had seen its interpreter's kind: three words of the state (where its import
stubs are, what its stand-ins span, how many they are) held to each kind the
JIT keeps, the first in so many words -- some eighteen host instructions a
slice, which every JIT pays, one that links nothing too, since a block that
goes round needs the answer of every JIT ("One question"). The state has a
word for it now (`Ios32Interpreter::jit_seen`, the last of the state, after
the counts, so that nothing a block reads by its offset moves): the mark of
the JIT that has noted the interpreter's kind -- where that JIT's table of
kinds is (`Jit::mark`), which no other JIT's is while it lives -- or
nought. A slice that begins in the JIT its word names asks nothing more: a
load and a compare. One that does not asks the kind as it did -- with no
lock where the kind has been seen, as it has for every interpreter of a
session but the first of its kind, a callback's or a guest thread's -- has
it noted by `Jit::seen_anew` where it has not, and the word says so. The
host makes the word nought where what it says may no longer hold: an
interpreter handed another JIT (`Interpreter::setJit`), one whose stand-ins
are settled again (`settleStandins`); a state the host makes is nought from
the first. The state is 880 bytes for 872, and the ABI's version 15.

What it saves, by the whole process of the profile's mix, whose thirty-one
million slices are fourteen instructions each (the least of three, by
turns): a JIT that links nothing runs it in 48,955.8 M host instructions
where it ran it in 49,331.8 M, 0.8% fewer, and one that links in 44,250.7 M
for 44,623.1 M. `what_the_loop_costs` is what it was (a block arrived at
131.03, by the table 115.03, fallen into 84.98, a walk 89.11, a record
walked 65.00): the word is asked in front of the question of the kind, in
the loop's own function, and the kind asked behind it as it was. Every
other shape tried -- the word with the kind asked out of the loop's words,
the turns asked first, the question in a function of its own -- had the
loop five host instructions a block arrived at the dearer, its registers
being the compiler's, and a JIT that links nothing 0.5% the dearer on the
mix for all that it saved a slice.

*The answer not carried.* What the table of arrivals answers is the head
of what was made of the record (`Door`, `Info`), so the loop has, before
it would make the arrival, what it then asks the cache in front of the
blocks for. Carried to the block's entry it would spare that lookup: eight
host instructions -- the slot's number, where the slots are, the slot's
address, the slot, whether it shows anything, its record, the compare, the
branch. It is not carried. Every form of it tried costs a block fallen
into some three host instructions, and saves an arrival the table answers
three or four (`what_the_loop_costs`; at the tree whose cache has a slot to
a record, a block arrived at 131.03, by the table 115.03, fallen into
85.04):

| | by the table | fallen into |
|---|---|---|
| the answer held beside the place, asked where the cache is | 111.03 | 88.00 |
| the arm the table answers enters the block, what it answers seen to after either way's call | 111.03 | 88.01 |
| the same, the two questions read again from the state | 112.03 | 88.02 |
| one call of the block, after the two ways join | 111.03 | 88.01 |
| the arm a whole copy of the entry and what follows it, joining nothing | 112.03 | 89.01 |
| the carried way out of the loop's words, a function of its own | 140.03 | |

(7f tried the first and had eleven more on the way to a block fallen
into.) Why, by the disassembly: the loop is one function of some 7,250
instructions with the interpreter's walk in it, and every value it keeps
from one block to the next is in a callee-saved register or in its frame
already. A second way into a block's call has the compiler keep one more
of them in the frame on every way through the loop -- the address of the
null page's switch, the address of the register file's doubles -- the fall
included, and the fall is the way that is to stay what it is. The `--mutate`
that was to show a carried answer used for the other instruction set has
nothing to show, there being no carried answer.

**What a JIT holds.** Unit 7l of the plan. A phone's session of a large
Unity image, launched alone in a process, weighed 891 and 949 MB with the
guest still up under the JIT (host heap 365 and 340) where it weighed 704
and 788 interpreted (223 and 231): some 100 to 125 MB of host heap more for
154 thousand blocks, beside the code, which is written into the region the
debugger prepared and was charged before the launch. Which of the JIT's
structures that is, the log could not say. It says it now.

*What is counted, and where.* `Jit::holding` (`Holding`, `blocks.rs`;
`ios32_jit_holding`, `Ios32JitHolding`; `Jit::holding` and `Jit::heldSaid`
in C++) works each part out from the structure itself where it is asked,
under the JIT's lock, and nothing of it is on the loop's way or a word of a
block's:

- the cache in front of the blocks and the tables of arrivals are slots on
  pages the system hands over as noughts, which cost nothing until a slot
  on one is written: each is its pages ever written, of sixteen kilobytes,
  noted as a slot is given something -- under the shelf's lock, and the
  JIT's for the table (`shelf::Pages`, a bit a page: 512 bytes for the
  cache's 4,096 pages) -- and kept when a slot shows nothing again, since a
  page written stays charged. The cache's pages are the system's (`mmap`);
  the tables of arrivals are the allocator's, which counts a table as in use
  whole, written or not, and the clause says that beside its pages
  (`arrivals_asked`, the live table and every table it outgrew);
- what was made of each record and what each block keeps outside its
  words (`Info`, `Tail`) are a box each, of one size: their count times
  `malloc_size` of one;
- the ledger's vectors -- the blocks by where their words are, the lines of
  their guest accesses, the links -- their capacity times their element;
  the map behind the cache, its buckets, each an entry and a control byte,
  as the standard library lays them out; and the rest of what it keeps a
  list of together.

The app's line where a session's JIT is gone, `m32run-jit`'s session line,
`--bench-jit`'s summary and `--jit-threads` (of the JIT of the round in
turn, beside what the process grew by while it was made and ran) say it:
`; beside its code it held T, the allocator counting A of what it asked
for as in use: the cache in front of the blocks ... of pages written of the
64.0 MB its slots span, the table of arrivals ... of pages written of the
... asked of the allocator, what was made of N records ... (B bytes each),
the ways out and counts of M blocks ... (C bytes each), the map behind the
cache ..., the blocks by where their words are ..., the lines of their guest
accesses ..., the links ... and its other lists ...`. `T` is the whole as
the system charges it, which is what the footprint reads; `A` as the
allocator counts it, which is what the host heap reads.

*What it came to on this host.* The JIT of `--jit-threads 1 131072 1` --
every function of an image, one after another, in one JIT, which is as thin
as a session spreads -- with `IOS32_NO_STANDINS=1` (a stand-in handed
zeros faults outside the guest), and the profile's mix as a session runs it
(`IOS32_ENGINE=jit --bench-mix`):

| | a large Unity image | a smaller image | the mix |
|---|---|---|---|
| blocks (things made) | 207,560 (225,936) | 8,635 (8,647) | 260 (260) |
| the footprint grew by | 269.9 MB | 13.1 MB | 2.0 MB (peak, against the interpreter) |
| the host heap grew by | 177.1 MB | 9.1 MB | |
| its code | 53.4 MB | 2.1 MB | 48 KB |
| held, as the system charges it | 194.6 MB | 9.5 MB | 1.3 MB |
| held, as the allocator counts it | 174.8 MB | 9.1 MB | 2.2 MB |
| the cache's pages written | 46.5 MB (24%) | 2.6 MB | 624 KB |
| the table of arrivals' pages written (asked) | 37.4 MB (64.0) (19%) | 1.9 MB (4.0) | 560 KB (2.0 MB) |
| what was made, 160 bytes each | 34.5 MB (18%) | 1.3 MB | 41 KB |
| the tails, 128 bytes each | 25.3 MB (13%) | 1.1 MB | 33 KB |
| the blocks by where their words are | 26.0 MB (13%) | 1.6 MB | 52 KB |
| the lines of their accesses | 14.5 MB (7%) | 512 KB | 8 KB |
| the map behind the cache, the links, the rest | 4.3, 2.0, 4.3 MB | 272, 64, 267 KB | 9, 4, 12 KB |

So the host heap grew by what the allocator counts of the JIT, to 2.3 MB of
177 and to the tenth of 9.1; and the footprint by its code and what it
holds, but for 21.9 MB of 269.9 (8%) and 1.5 of 13.1. That rest is the
allocator's own: the pages the system had given the process's own mappings
grew by 99.8 MB, which is the code's 53.4 and the cache's 46.5 to the
tenth, and the allocator's zones by 175 MB where the JIT asked 174.8 -- the
room between its boxes, and the pages of a vector's buffer freed for a
larger one (by the dirty pages of each mapping, a measure that was not
committed). Some 980 bytes a block in all, of which the two tables of slots
are 420 and what is kept a block -- its box, its tail, its place among the
installed, its lines, its key in the map -- the rest.

*Nothing was made smaller.* No part is most of it: the largest, the
cache's pages, is a quarter of what the JIT holds and a sixth of what the
footprint grew by; by the host heap's count the table of arrivals is 64 MB
of 177, and of that the system charges what was written. What is kept a
block is half, in five structures each under a fifth. So nothing of the
loop's way was weighed against a saving, and nothing changed: the line is
there for the phone's next run to say how a real session spreads, which a
harness that comes to every function once does not.

**The JIT under the interpreter's run.** The JIT was an object a harness
called -- `Jit::call`, `Jit::resume` -- with a dispatch loop of its own: the
sentinel, the trap page, a block's entry, or one instruction handed to
`Interpreter::stepOne`. That loop knew nothing of an arrival, so it ran the
guest's copy of a function the host stands in for; it handed a trap to
`Interpreter::run(1)` and returned what came back, so an import the
interpreter answers in its loop ended the run as "step limit"; its budget
counted block entries, and a block's instructions were in nobody's `steps`;
and a stretch the emitter does not take -- floating point, NEON -- was a
call out of the library and back an instruction.

It runs under `Interpreter::run` now, and nothing calls it. The one place a
slice is handed to the Rust loop, `Interpreter::runRust`
(`core/src/interpreter/run.cpp`), hands it to `ios32_jit_run` instead where
the interpreter has a JIT and the slice is one the Rust loop would have
taken its own arrivals in -- no probe and no compiled-entry gate, with any
number of stand-ins -- with no check hung on the interpreter, the compare
and its branch fused, and the floats not watched (`IOS32_FPWATCH`: the
report is the interpreter's, made where it makes a single, and a block
makes its singles itself). A slice with a debug
facility armed never gets that far: `runInner` sends it to the loop of the
facilities as before. Neither is silent: a slice of an interpreter that has
a JIT and is run by the interpreter is counted by why (`JitSliceReason`:
a facility, a probe, the gate, a check, `IOS32_NOFUSE`, `IOS32_FPWATCH`;
`noteSliceElsewhere`, on the paths that are not the plain one), and the
session says the counts when its JIT ends. `ios32_jit_run` takes what `ios32_interpreter_run`
takes and answers what it answers, and what follows it -- the fault landed
on `runInner`'s pad, `answerGuardFault`, the callers' loops over the stops
-- is the same code for both.

*A fault in a block.* A block touches guest memory with no bounds check --
the 4 GiB window is the check -- so a guest access of a block can fault:
an address the guest never mapped, or a page it closed and has a handler
for. The guest's registers are in the host's when it does, and no block
can be gone back into. So the fault handler (`core/src/interpreter.cpp`),
for a pc inside the code buffer, keeps x0 to x28 and the flags before it
jumps to `runInner`'s pad as it does for any armed fault, and the pad asks
the library: `ios32_jit_recover` (`Jit::recover`) finds the block and the
line of the access by the pc, writes back each guest register the line
says the block had written when the record began, out of the host register
it lives in, and the flags where they were the host's; counts the records
of the block before that one in `steps`, as the block would have had it
returned; puts the pc on the record; and has the interpreter's own loop run
that one record (`walk_line`, for one instruction). The record faults
again -- as the interpreter faults: its handler's arm steps over the access
and the loop answers the fault, with r15, the pc of the stop, the registers
and the address the interpreter leaves. From there the pad is the pad:
`answerGuardFault` offers the fault to the guest's own handler, which sees
its own registers and may move them, and otherwise it is the stop. Nothing
of a fault is written twice. Until this, a fault in a block was landed with
the state as the block had left it: registers written and not stored were
lost, `steps` was short by what the block had run, and a guest's handler
was asked about a state that was not the guest's.

*A memory watch armed inside a slice.* The interpreter's plain loop
compiles no report of a store, and so asks at every store whether a watch
has been armed since the slice began, and hands the record to the loop that
reports if one has; a block asks nothing. The JIT's loop asks on its way
to every block -- a load and a branch -- and with a watch armed by then,
what is left of the slice is the interpreter's own loop with no block
entered (`interpreted_from`). The slice after it is the facilities' loop
either way. It asked only after an arrival that had run something of the
host's, an import answered in the loop or a stand-in, while a JIT was one
thread's and nothing else could have armed a watch inside a slice; a watch
is the process's, and another thread of the session may arm one while this
one is in a block. The stores of the block that was running then are the
last that go untold.

*The null page.* A device never maps the null page (`__PAGEZERO`), and a
load from it faults at the load; the host can read that page wherever the
image's first segment shares a host page of 16 KB with it. So the
interpreter asks before every load, of the lowest address it reads -- of
one register, of two, a block load, the exclusives, VLDR and VLDM, NEON's,
TBB and TBH (`null_page_fault`, `transfer.rs`) -- while the process's
switch is on (`setNullPageFaults`), which it is for every guest. It was on
only for a guest that installed handlers for SIGSEGV and SIGQUIT -- a
runtime that makes its null-reference exception of the fault -- or under
`IOS32_NULL_PAGE_FAULTS=1`, and asked of a load of one register or two
alone; every other guest read the poison word the loader leaves there. A
compiled load asked nothing, and until stage 5 the JIT declined every slice
while the switch was on: such a guest ran interpreted whatever its engine.
Now a block made while it is on has a null-page guard in front of each
load the emitter takes, two words that touch no flag -- `lsr w4,
<address>, #12` and `cbz w4`, to a word behind the block's return -- and
that word is `ldrb w4, [x4]`: a load from the host's own address nought,
which nothing is mapped at, with an `AccessLine` of its own that says what
the load's says. So the guard leaves by a fault, and a fault in a block is
already the interpreter's: the handler takes a fault at address nought
whose pc is in the code buffer for a block's, the pad has
`ios32_jit_recover` put the record back, and the interpreter runs the load
and answers the null page's fault in its own way, with the address, r15,
the stop's pc and what the guest's handler is told. A literal whose
address the lowering resolved outside the page has no guard; a store has
none, as the interpreter asks nothing of one: the page is read-only where
the host maps it. The guard costs a load two host instructions as it runs,
the shift and the branch not taken, and the block three words
(`a_guard_costs`). A block made with the switch off -- by a harness that
holds the engines to what they read there -- has no guard and must not run
with it on, so a
JIT's blocks are all of one kind: the loop asks on its way to every block
-- a load and a compare, like the watch -- whether the switch is as it was
when they were made, and where it is not it drops what the table has
(`Blocks::forget`: the slots and the map, under the JIT's lock) and has the
emitter make the other kind from then on. What was dropped stays where it
is, with its lines: a thread inside one runs it out, and its fault is put
back as before. A guarded block is right with the switch off too -- a
guard that fires for nothing is put back to its record, and the
interpreter runs the load.

The JIT's loop (`Jit::run`, `run.rs`) is the interpreter's loop with one
more way to run a straight line, and it is made of the interpreter's: of
`arrive` and `walk_line`, the two parts of that loop that are entries of
their own (see "The interpreter's loop"). So an arrival through the JIT is
the arrival of `run_loop`, the same code -- the sentinel, the plain arrival
on a verified record of the cached image in the set the branch named, and
for everything else `Host::arrive`, the C++ arrival whole: a stub, a trap
and the imports answered in the loop, a stand-in, code lowered where the
guest arrived, a record nobody has verified, an address with no code.

The JIT's loop arrives by `arrive`; at the record it answers, it looks for
a block of the line from there. If there is one and what is left of the
slice is at least the records it runs, the block runs -- all of them, each
time -- and `steps`, the count of fused pairs and the budget move by what
the interpreter would have moved them: the block moves them itself ("A
block counts itself", above). Then the loop does what the
interpreter does after the record that ended it: the set a branch named is
left for the next arrival, and the address after the block is fallen into
where the line goes on and that is where it went, and arrived at otherwise.
If there is no block -- the emitter declined the record, or the host had no
room -- or the block is longer than what is left of the slice, the line is
walked by `walk_line`: to the end of what the emitter takes no form of (one
walk for a stretch of floating point, not one a record), or to the end of
the slice, where it stops as the interpreter stops. So a slice ends between
two instructions the interpreter's would have ended between, with the pc,
the registers and `steps` it would have had, and a block ends nowhere a
slice of the interpreter's cannot. One answer more of a block is that it
was not entered: it holds floating-point arithmetic and found FPSCR's
length or stride set ("The scalar floating point", above), and has changed
nothing. Its records are then walked like those of a block too long for
the slice -- as many as it has and no more, so that the record after it is
asked about as it would have been -- by a function out of the loop's own
words (`Jit::unentered`), and counted for that. The loop reads the answer
only under the mark of a register's value, where it already knows the
answer is no address: a block that leaves for an address is not asked, and
what the loop costs between blocks is what it was (`what_the_loop_costs`:
120 host instructions around a block arrived at and 73 around one fallen
into). A record nobody has verified is never
compiled from and never remembered as one to interpret: the interpreter
verifies it on its way past (or stops, under `IOS32_STRICTCODE`), and it is
asked about again the next time -- it used to be put down as "no block" for
good.

*One JIT a session.* Which JIT an interpreter runs in is a number in the
interpreter (`Interpreter::jit_`), which counts the process's JITs
(`addJit`, in `core/src/interpreter.cpp`: sixteen at most) and is nought
for none. An `ios32::Jit` made over a session's `Loader` is that
session's: every `Interpreter` made over the loader while it lives takes
its number in its constructor -- the main context's, the one
`ObjCBridge::callGuest` makes for each callback, each guest thread's -- so
a callback pays a scan of the table for its JIT and nothing else, and they
all run in the one, on whatever threads they are on. A `Jit` made over an
interpreter is that interpreter's alone, which is what the harness's
probes make. The process may have more than one at a time because a
session that is over may not be gone: one held back at its stop, with a
callback of its own still in the guest, keeps its image, and a JIT is
destroyed where the image is given back and not before. The addresses
blocks run at are one range for the process, the code buffer's, which the
fault handler tells a fault in a block by.

Which engine a session has is settled where the session is made, by one
function both the launcher and the harness ask (`chooseEngine`,
`core/include/ios32/engine.h`): in a build with a JIT, `IOS32_ENGINE=jit`
is the JIT if the process is given memory to run code from, and anything
else -- `interpreter`, another word, nothing -- the interpreter; in a build
without one the variable is ignored. Either way the reason is said, on a
line of its own after the launch line (`ios32: engine: ...`;
[debugging.md](debugging.md)). The launcher (`+launch:`,
`core/host/guest_runtime/runtime_launch.mm`) makes the session's `Jit`
over the loader as soon as the loader has loaded, before the bridge and
the first interpreter, and destroys it in `reclaimSession`, between the
bridge's word that nothing of the session can run again
(`ObjCBridge::releaseGuestCode`) and the image's unmapping: a session held
back at its stop keeps its JIT with its image, and a hosted thread that did
not stop in time is inside a host call and runs no instruction again
(`stopHostedThreads`), which is what the image's own unmapping rests on.
`m32run-jit` reads the variable the same way, which is how the suite's
thread probes are run through the JIT.

The member is compiled only with `IOS32_JIT`, and is where four bytes are
padding without it, so that an `Interpreter` is laid out alike either way
and is no longer (the constructor holds both, in both builds):
`m32run-jit` links its own `interpreter.o`, which has the member, with
`m32run`'s objects for everything else, which do not, and the interpreter
of a build without the JIT has neither the member nor the test of it.

What holds it is `m32run-jit IMAGE [--lib IMAGE] --jit-threads THREADS N
SEED [mix|all|COUNT]` (`core/host/m32run/probe_jitthreads.cpp`): one JIT
made over the session's loader, and THREADS host threads that each take the
same functions in the same order -- so that each function's blocks are
first asked for by all of them at about once -- by the interpreter and
then by the JIT, a slice at a time, with `--jit-slices`'s own comparison.
A thread has 64 KB of its own for a function's stack and argument, and
everything else the guest could write is made read-only for the probe: a
function that writes what it was not handed faults there, in both engines
and on every thread, so that a function is the same function whoever else
is running (and none is "not reproducible"). The work is done twice, a
thread's worth after another by one JIT and then all at once by a second,
and the two JITs are to have compiled the same blocks, of the same
records, in the same words, entered them as often and put as many faults
back: a block compiled twice or an entry lost shows there, and a block
found before it was whole in a slice. With four threads over the staged
image and the libxml2 beside it -- 6,417 functions a thread -- N of 1, 7
and 131,072 and seed 1, through either way of backing the buffer: every
slice of every thread agrees, 6,460 of each round's 25,668 runs of a
function end in a fault, and what the JIT compiled and ran at once is what
it did in turn to the count (at 7: 31,393 blocks of 122,613 records,
18,294,227 entries, 2,969 faults put back from inside a block; at 131,072:
18,428 blocks, 20,898,480 entries, 6,064 faults put back). Eight threads
the same. The crate's own test has four threads come to sixty-four
lines at once and each line compiled once; with the question "has another
thread made it meanwhile" taken out of the miss, it counts 67 blocks for
64.

`m32run-jit IMAGE --jit-sessions` (`core/host/m32run/probe_jitsessions.cpp`)
walks the life of the JITs of a process that runs one session after
another: a second JIT made while the first lives has its blocks after the
first's, and the first still runs what it compiled; with the first gone a
third's go after the second's, since the second holds the buffer; with
every JIT gone the buffer holds nothing and a fourth's blocks are at its
start; sixteen live at once and the seventeenth is refused, with the
reason, and its interpreter runs interpreted; and an interpreter made over
a session's loader after the session's JIT runs in it, one made before
does not, and none does once the JIT is gone.

What holds it there is `m32run-jit IMAGE [--lib IMAGE] --jit-slices N SEED
[mix|all|ADDR]` (`core/host/m32run/probe_jitslices.cpp`): each function of
the profile, of the image's table and of the table of every library loaded
beside it, by the interpreter and by the JIT, in slices of 1 to N
instructions whose lengths the seed draws for both, and after every slice
the stop, r0-r15, the flags, d0-d31, FPSCR, the count of instructions and
of fused pairs, the stop's pc, a trap's import, the set the last branch
named and the 64 KB the function is handed (digested every 8,192
instructions and wherever a slice ends in anything but its length). N of 1
is lockstep. The seed fills the low kilobyte of the 64 KB too, unless it is
nought. A function runs to its first import, and the profile's are run again
with their imports served; two of those are on a list of functions that two
runs of one engine differ on then, with why (one reads the clock, one is
left a count the process keeps), which `--bench-jit` reads beside its
differential too. The interpreter runs each function twice first, and one
that is not the same twice is counted apart. A function that faults is
compared in the slice that faults as in any other, with the address of the
fault besides, and how many of the functions that agree end in one is said.
Over the staged image and the libxml2 the launcher ships, loaded 0x10000000
from where it was built for, with N of 1, 7 and 131,072 and seed 1: of 3,926
functions of the image none differs (3,742 agree, 674 of them to a fault
and in it, and 184 are not reproducible, at 7), and of 2,491 of the library
none (2,483, 366 of them to a fault, and 8). Until a fault in a block was
put back, the 674 and the 366 were held only up to the slice that faulted;
with the registers a block had written left out of what is put back, 82 of
the image's functions differ at N of 7 with nothing in memory. With the
slide left out of the emitter, 1,715 of the library's differ. `--mutate
KIND` in front has the JIT commit a mistake, and eighteen of the
thirty show over the image -- twelve of them on the profile's thirty
functions alone, which a check runs. Of the three of floating point one is
among them, in one function: `vcmp-unordered`, where the made-up arguments
of a function of the image compare a NaN. What shows the other two is a
NaN's payload and a last bit, and the oracle run through blocks has those.
Of the three of NEON one is among them too, in four functions:
`vn-lane-kind`, a sum of singles made as a sum of words; the other two wait
for a NaN or a last bit likewise, and NEON's oracle run through blocks has
them.

The functions of an image fault where they happen to. `m32run-jit IMAGE
--jit-faults` (`core/host/m32run/probe_jitfaults.cpp`) is the list of what
the emitter makes instead: every form of guest access, a routine each, in
ARM and where there is a 16-bit encoding in Thumb -- the eight kinds of
load and store by every way of addressing them, a load of the pc, a load
into its own base, a literal past the edge of what is mapped, an access
under a condition, and block moves each way they run, with the pc, with
write-back, and with the base among the registers loaded, first, in the
middle and last, where the block itself wrote the base; and the float
registers' -- VLDR and VSTR of a single and of a double, under a condition
and from a base the block wrote, and VLDM and VSTM each way they run, with
write-back, of singles and of doubles, a run of doubles also with a
register of it half over the edge; and NEON's whole registers -- VLD1 and
VST1 of one to four of them, with the base alone, moved past them and moved
by a register, from a base the block wrote, and likewise with a register
half over the edge. Each routine first
writes a register and compares, so that there is something to put back,
and is run three ways by the interpreter and by the JIT: with its address
unmapped (a block move once for each of its words being the first over the
edge, the words before it having moved), with the fault answered by a
handler that moves the base and has the access made again, and with
nothing faulting; and two ways more with the address in the guest's null
page -- mapped and readable for the run -- and the null page's switch on,
with nobody to answer and with the handler; and everything the two
left is compared, d0-d31, what the handler was told and the registers it
saw among it. Of the 83 forms 32 are a load of one register, and each of those leaves
its block by the guard and is put back; last, one load under one JIT with
the switch thrown four times reads the page, faults, reads it and faults,
its block made again each time. The JIT counts the
faults it put back, so a form whose fault did not come out of a block does
not pass as one that did. 116 forms, 250 runs unmapped: all agree, 242 of
the faults put back from inside a block and 8 the interpreter's own, in the
four forms the emitter declined (a load and a store of two registers, and a
block move written back to a register in its own list). Since 7g took the
transfers of two words there are 134 forms, twenty of them those, and 288
runs unmapped: 282 put back from inside a block and 6 the interpreter's own,
in the block moves; 48 of the forms are a load of one register or of two,
which leave their block by the guard in the null page. Since every load asks
the null page's question there are 139 forms and 87 of them are a load run
in the null page, of which 86 leave their block by the guard and one -- a
block load written back to a register in its own list, which the emitter
declines -- is the interpreter's own record. Its last part has
no fault in it: four records of arithmetic on doubles under one JIT, with
FPSCR's length and stride nought, set, set and nought, which is a block
entered, not entered and walked twice -- four instructions each time,
counted for that -- and entered again, one block made once, with what the
two engines left the same each time and other under a length than without. With the base of a
block load not kept back, the two forms that load a base the block wrote
differ. And `m32run-jit IMAGE --guardfault` runs the guest's own Mach
exception handler for a page the guest closed -- the probe `m32run` has --
with the routines that fault compiled: its lines are `m32run`'s, with one
more to say five faults were put back from inside a block.

What is not known yet is what a phone says of its code memory.

A guest fault in compiled code is a real fault, and the handler lands it by
a jump over `ios32_jit_run`'s frame to the pad of the run it is under, with
the host's registers kept for `ios32_jit_recover` (above).
That frame owns nothing: every `Vec`, the map and the emitter belong to the
`Ios32Jit` on the heap. `--bench-jit ADDR:iters` times a call through the
interpreter, the generated C and the JIT -- each by `Interpreter::call`,
the JIT's with a JIT made for the interpreter -- and holds the three to each
other in what it left. The engines run one after another over the image's own
data, which nothing puts back between them, so the interpreter runs the
calls twice before the others do: where the two runs differ -- a function
that counts its calls in a global, as one of the staged image's does,
whose r1 was N+1 by the interpreter and 3(N+1) by the JIT, a red `!=` for a
JIT that did nothing wrong -- it says `differential: not reproducible: two
runs of the interpreter differ, in r1 0x15 then 0x2a; it leaves something in
the guest's own data`, and holds the others to what the two agree on (`on the
rest, interpreter == JIT`), as `--jit-slices` counts such a function apart.
Putting the image's data back between engines would not be exact: a call's
imports leave what they leave in the guest's heap and in the bridge. While
there were two JITs it timed them by turns, and the
counts it printed of each -- 10 blocks, 387 records, 806 words, 40 entries a
call, 3,224 bytes -- were equal and the times within noise of each other.
`--loadbase` and `--heapbits` run their routines by the JIT as well as by
the interpreter, by the same call.

`make rust-check` is rustfmt, clippy with warnings as errors and the crates'
own tests -- and one of them a second time, alone and in release, which is
the test of what the JIT's loop costs between two blocks -- and the suite
runs it. CI runs it in two halves, `make rust-check-linux` on arm64 Linux and
`make rust-check-apple` on a Mac ("Where the Rust side is checked", above).

## The macOS harness

*Written when the harness first reached the guest's `main`; the output below
is as it was recorded then.*

The guest's `main` runs to completion against the real Objective-C runtime.
`[[NSAutoreleasePool alloc] init]` dispatches into actual Foundation, the
app delegate's `+class` resolves to a native class synthesised from the
guest's own metadata, and the run stops at `UIApplicationMain` — the correct
place to stop on macOS, where UIKit does not exist.

```
== objective-c bridge ==
  34 imported classes resolved to native objects
  108 guest classes registered natively, 530 ivar offsets relocated
  1250 IMP trampolines installed (220 methods not marshallable yet)
  8 without a resolvable superclass on this host:
     [the names of eight classes of the app's own]

== entry point ==
  guest application:didFinishLaunchingWithOptions: stopped:
    receiver is the unresolved class _OBJC_CLASS_$_UIWindow, sending alloc
  4 messages sent, 144 native object handles
  1 guest-class instance allocated in the guest window (32 bytes)
  25 instructions executed inside native -> guest callbacks
```

`main` calls the `UIApplicationMain` shim, which instantiates the delegate and
sends it the launch callback; the guest's own method then runs until it tries to
create its window. Those 8 unregistered classes are exactly the `UIView` and
`UIViewController` subclasses — their superclasses are iOS-only, so this is the
host talking, not the bridge. `--no-bridge` stops instead at the first
`objc_msgSend`, which keeps the layer below independently testable.

## The suite and where it runs

`python3.14 tests/run_tests.py` runs every check and says `all good` when
none failed. A check is a function of a module of `tests/checks` whose name
begins `check_`; it takes no argument, and says which of three tiers it
needs by one decorator of `tests/harness.py` (`@tier("anywhere")`,
`@tier("mac")`, `@tier("local")`):

- **anywhere**: Python 3.14, capstone 5.0.9 as pip installs it, git, the Rust
  toolchain `rust-toolchain.toml` names, and the tree with its submodules
  checked out. Nothing built and
  nothing of Apple's. These read the sources, run the Python tools and
  capstone, and build and read synthetic inputs of their own.
- **mac**: macOS and Xcode -- `xcrun`, the SDKs, Apple's clang, `metal`,
  `plutil` and the rest -- and what `make` builds of the tree under `build/`:
  `m32run`, `m32run-jit`, `glslc`, `pvrtc_check`, the GPU and JIT check tools
  and the objects and Rust libraries they are linked from.
- **local**: what only a developer's Mac has -- the apps under `apps/` and the
  images made of them (the primary app's image under `build/fixtures/`,
  `build/apps/`, the recorded image under `build/frozen/`), the private
  overlay that says which app is which (below), the launcher Xcode built,
  `/Volumes`, the home folder. A check that uses such a thing when it is there and skips when it
  is not is of this tier too: elsewhere it would pass having held nothing.
  So is one that holds what this Mac itself is, which a CI runner -- a
  virtual Mac of another macOS release -- is not: what a Mac Catalyst app of
  the check's own shows and answers here, the Apple GPU's own PVRTC, the
  processor's counters, and what this macOS release's UIKit and libc
  answer. Each says why, in a comment over its `@tier("local")`.

Each tier has what the one before it has. `--only` takes a comma-separated
list of them -- `--only anywhere`, `--only mac`, `--only anywhere,mac` -- and
runs the checks of those tiers alone; `main()` then asks only for what they
need (`build/m32run` and `generated_bridges.o` for mac and local, the staged
app and its image for local), and the run ends with a line for each tier it
did not run, with how many check functions of it were passed over.

**Which app is which.** Nothing in the tree names an app: which apps a
checkout has under `apps/` is its person's. A check asks for an app by the
part it plays -- `tests/harness.py` has `PRIMARY`, the app most of the local
checks, `m32run` by hand and the frozen records' staged lines are of, and its
image `PRIMARY_IMAGE`; `CATEGORIES_APP`, one with Objective-C categories of
its own; `DISPATCH_APP`, one that imports libdispatch; `ARMV6_SYMTAB_APP`;
`CONFORMS_TO_PROTOCOL_APP` -- and `tools/fixtures.py` answers from the
private overlay's `fixtures.toml`. The overlay is `private/` at the top of
the tree, or the directory `IOS32_PRIVATE` names; it is not part of the code,
and the public tree has none. A part there is a table with the bundle under
`apps/` and the executable in it:

```toml
[primary]
bundle = "Name.app"
executable = "Name"
```

What a check knows of the app it is about -- an address in its code, a
symbol, class or method name, a size, a string -- is the overlay's too, in
`fixture-values.toml`, a table a check, which `fixtures.values("<name>")`
reads (with tomllib: the checks' Python, not make's). A check whose table is
not there skips, as one whose app is not.

`python3 -m tools.fixtures parts` lists the parts and what each is. The
Makefile's `APP` is the same answer (`python3 -m tools.fixtures where
primary`) unless the command line names one, and its `IMAGE` is the part's
place, `build/fixtures/primary.i32`, not the app's. With no overlay, no such
part in it, or no such app under `apps/`, a check of the part finds nothing
there and skips, as it does when an app is not staged; `make image` and the
other targets that read `APP` stop and say how to name one. The overlay keeps
what is made of a person's apps as well: the images' manifest (`make
image-manifest`, held by `check_image_manifest`), the census's report (`make
census`) and the notes on particular apps, whose pointers into the code
`check_the_app_notes_point_at_code_that_is_there` holds. All of it is local,
and the harness takes a file under the overlay as of that tier.

The decorator is also what runs a check: it registers the function, and
nothing lists the checks by hand, so a check written is a check run.
`run_tests.py` names the modules once, in `MODULES`, and runs them in that
order, each module's checks in the order the module defines them. The
modules are in the order of the first check of each when `main()` listed the
checks one by one, but for `tooling`, which is last: two of its checks run
`make jit-check` and `make rust-check`, and make builds again whatever of
`m32run`, `m32run-jit` and the Rust libraries is older than what it is made
from, so a check after them could run something other than what the checks
before them ran. No check calls another by its name: one that did would run
it twice, once collected and once in the caller's tier, so what two checks
share is a helper with no tier. One check runs others again on purpose --
the JIT's runs the thread checks of `objc_threads.py` through `m32run-jit`
-- and a check run from inside another is run as part of that one, whatever
tiers were chosen.

`--jobs N` runs N checks at a time, each in a process forked from the
suite's. What a check prints, with what the programs it runs print, is kept
and printed whole in the suite's order, so the run reads as one at a time
does. So a check writes where no other does: a temporary directory, or one
of its own under `build/tmp`. Two kinds have nothing beside them and are run
after the rest, one at a time: those of `tooling`, for what its `make`
builds, and those of local, which measure this Mac -- its frames, its
counters, its GPU. A check that raises has failed by its name and the others
are still run, with `--jobs` and without.

With `--only`, the harness watches the process while a check runs
(`sys.addaudithook`): a program it runs or a file it opens or lists that is
of a later tier than its own fails the check at once, named, whether or not
the thing is there. A program is of mac unless it is one a Linux machine
with Python and git has or lies under `build/`; a file is of local under
`apps/`, the private overlay, the staged images' places in `build/`, `/Volumes` and the home
folder (but the interpreter's own files, the temporary directory and the
Rust toolchain's), and of mac elsewhere under `build/` and in Xcode's and
the system's places. So a wrong tier shows on a Mac, which has everything,
and not first on Linux. Without `--only` nothing is watched and the suite
counts and ends as it always did.

Two checks hold the tiers themselves (`tests/checks/tooling.py`):
`check_every_check_says_which_tier_it_runs_in` reads every check's source
-- one `@tier`, one of the three words, nothing else, no argument, no name
defined twice and none called by its name -- and holds what `run_tests.py`
collects to it: `MODULES` names every module of `tests/checks` once, and
every check they define is run, in their order and in its tier, and nothing
else is; and
`check_a_check_that_reaches_past_its_tier_is_stopped_there` runs checks that
reach for `build/`, `xcrun`, `apps/` and the staged image under `--only` in
a process of their own, and holds the failures and what they name.

### What CI runs

`.github/workflows/tests.yml` runs on a push to main, on a tag `vX.Y.Z` and
on a pull request, whose older runs a newer one cancels:

- **linux** (`ubuntu-26.04-arm`): `make rust-check-linux` -- the Rust side's
  formatting, clippy and tests, built into `build/rust-linux` -- and
  `python3 tests/run_tests.py --only anywhere`.
- **macos** (Xcode 27.3): the Metal toolchain, which the runner's Xcode
  does not carry, `make all`, `make rust-check-apple` -- what of the Rust
  side only Apple's targets can check -- and
  `python3 tests/run_tests.py --only mac`. The toolchain is downloaded once
  for an Xcode and exported (`xcodebuild -downloadComponent MetalToolchain
  -exportPath`, some 870 MB), kept in the Actions cache under the build of
  that Xcode, and imported from there (`-importComponent`): a run whose
  Xcode's toolchain is in the cache downloads nothing, and one with a new
  Xcode downloads and keeps its own.

Both runs of the suite have `--jobs` with the number of processors the runner
has.

`.github/workflows/release.yml` makes what a release has, the .ipa with the
JIT and the add-on's packages, and runs no check: on a tag `vX.Y.Z` and when
somebody runs it by hand, and on nothing else. Its job **ipa** (Xcode 27.3) holds a tag to the
project's `MARKETING_VERSION` before it builds -- a release's name and its
bundle cannot disagree -- runs `tools/make_ipa.sh`, refuses anything but one
.ipa of the commit (no `-dirty`) with its SHA-256, and keeps the two among
the run's artifacts under the .ipa's name; it needs no Metal toolchain, the
app's shaders being compiled at run time. Its job **addon** does the same with
`tools/make_addon.sh` and the package for each kind of jailbreak, on a runner of
its own: Theos, roothide's Theos, the SDK and Homebrew's `ldid`, which only the
packages are made with, are never beside the .ipa. Its job **release**, for a
pushed tag alone, takes the two artifacts, checks each SHA-256, makes nothing
where a package is missing, and makes a draft release of the tag with
`gh`, which the maintainer reads and publishes. Only that job's token may
write, and it runs nothing of the tree, no checkout and no action but the one
that takes an artifact; the builds' tokens read.
`check_what_a_release_has_is_built_by_continuous_integration`
(`tests/checks/jit.py`) holds the workflow to all of it.

Every action the workflows use is named by the full SHA of the commit it
runs, with the release that commit is in written after it as a comment
(`actions/checkout@<sha> # v7.0.1`), and one action is one commit in both
(the same check): a tag is its owner's to move, and a
workflow that names one runs whatever it names that day; moving one on is
naming the commit its new release's tag names, and that release. Theos, its SDK
and roothide's Theos are checked out by such an action, each at a commit the workflow
names; `ldid` and `xz` are Homebrew's of the day. Nothing
else is fetched to run but the Metal toolchain from Apple: the Rust
toolchain is the runner's rustup installing what `rust-toolchain.toml`
says, capstone is pip's 5.0.9, and the two submodules are the commits the
tree records, checked out with it one commit deep (`submodules: true`) in
both jobs -- Linux reads their licence texts and headers, and macOS builds
them, which `make all` does first in a few seconds, so nothing of them is
cached.

A minute of the macOS runner costs about ten of the Linux one, so what Linux
can run is not run on macOS. The local tier is run by hand, on a Mac with the
apps staged: `make image && make`, then the whole suite. `make rust-check` on
that Mac is both Rust halves at once.

## Apple's names the launcher carries

Purple Emulator adds no use of an API Apple does not publish, and puts one
it has in a public API's terms where a public API does the same (AGENTS.md,
"APIs Apple does not publish"). What the published build -- the .ipa, with
the JIT -- names of Apple's that the SDK does not declare is watched by a
record of it, `tests/data/apple-nonpublic-names.txt`, a name a line, which
`tools/nonpublic.py` makes from a launcher built in Release-JIT:

```bash
tools/make_ipa.sh                      # or the scheme `ios32 JIT` built into build/xcode
python3.14 tools/nonpublic.py check    # how the newest Release-JIT build differs from the record; exit 1 if it does
python3.14 tools/nonpublic.py record   # write the record again from it
python3.14 tools/nonpublic.py list     # its names and where each is (or an ios32.app named after list)
```

The record is kept for two reasons. What Apple does not publish is
Apple's to change or to take away, with no notice and no word of it in
the SDK -- a selector the bridge sent to a view was in neither iOS 16.4's
UIKit nor iOS 27.3's -- so a new iOS is tried against every use the
record lists. And App Review takes an app that uses published APIs and no
other, so the App Store's build is not submitted while the launcher uses
any ([building.md](building.md), "The two builds"). The App Store's build, Release without
the JIT, is the published one less the JIT: when the record was moved to
the published build the only name it gained was the JIT's `csops`.

A name is Apple's and not published when the simulator runtime's shared
cache has it as a string -- a selector, a class, a symbol, a key Apple's
code uses, or the class or the selector of a method's symbol
`-[Class selector]`, which is all a direct method leaves -- and no
declaration of the iPhoneOS SDK names it. The SDK's declarations are read
from its headers with their comments taken out, the subframeworks'
(`System/Library/SubFrameworks`) and the cryptexes' among them: the classes
and protocols an `@interface` or `@protocol` declares, the methods'
selectors, a property's name, getter and setter (no setter for one that is
read-only), the C functions, externs, types, enumerators, members and
macros, the one name a macro stands for (`#define res_init res_9_init`),
and what a macro pastes together where one is invoked
(`DISPATCH_DECL(dispatch_queue)` declares `dispatch_queue_t` and the
protocol `OS_dispatch_queue`); and from every module's `.swiftinterface`
its types -- which is where a class only Swift sees, `UIHostingController`,
is published -- what Objective-C sees of its members, and what its
inlinable code calls by `@_silgen_name`. A word of a comment, a class only
forward-declared with `@class`, an instance variable, a word of a macro's
body or a function's, and a Swift member only Swift reaches declare
nothing. A C function's symbol is published with it, so a string `_name`
is published where `name` is a C name. The runtime is the one of the SDK's
version among those `xcrun simctl list runtimes` lists, or the newest,
read where that listing says it is mounted, which is a path with a random
part.

What is read of the binary -- the executable, and `ios32.debug.dylib`
beside it in a Debug build -- is what can name an API, and a line of the
record says where the name is:

- `import`: a symbol it imports, as its C name or the class it is. An
  import is Apple's by where it is bound, and what the compiler imports for
  the code is not counted -- the Swift runtime, the C++ library, ARC's and
  the blocks' entries, the classes of constant literals, the stack guard;
  nor is a string that is the symbol of one, as a guest's import the bridge
  answers by its symbol.
- `sends`, `defines`, `protocol`, `property`, `selector`: a name of
  `__objc_methname`, told apart by the Objective-C metadata: a selector the
  code refers to, a method of its own classes and categories, a method of a
  protocol it carries (its own or one it adopts), a property of its own, and
  any other. A name that is only an instance variable of a class of its
  own is not counted; one that is somewhere else too says `ivar` as well.
- `class`: a name of `__objc_classname`.
- `string`: a C string shaped as a name -- a selector with its colons, a
  name that begins with an underscore, one in camel case, or words joined
  by underscores. A C string that names a function, one beginning with a
  capital or joined by underscores, is Apple's also where the cache has its
  symbol, `_` and the name.

A name that is only spelt as one of Apple's -- a key of a property list or
an archive, a piece of a longer name the code compares, a font, a word of
the launcher's own -- is listed in `tests/data/apple-nonpublic-noise.txt`
with the reason, and is not counted. A name of the launcher's own that
nothing outside its code asks for -- a method or a property of a class of
its own, a key of a dictionary it keeps in memory -- is given one the cache
does not have instead; the list keeps the ones something kept goes by, a
value in the defaults or a directory on disk, and the names in the shaders
the launcher writes, which the GLSL translator's frozen record reads.

`check_the_launcher_names_of_apples_only_what_the_record_lists`
(`tests/checks/launcher.py`, local) holds the newest launcher built in
Release-JIT under `build/` -- `build/xcode`, a DerivedData of its own
there, or `tools/make_ipa.sh`'s `build/ipa/derived` -- to the record: a
name come, a name gone and a name found in another place each fail it, and
so does a name of the noise list the launcher no longer has. A build
without the JIT (the App Store's) or with the crawler in it
(`IOS32_CRAWLER=1` on the command line) is not the published one and is
skipped, as a Mac with no SDK or no simulator runtime is
(`check_the_record_of_apples_names_is_of_the_published_build`,
`tests/checks/tooling.py`, holds which build is read). The record names
the SDK and the runtime it was made with: another of
either can move a name in or out with no change to the code, and the check
says so before it fails. The SDK's names and what the cache was asked are
kept in `build/nonpublic/`, so that only the first run reads the cache's
4 GB. `check_the_sdk_is_read_for_what_it_declares_and_not_its_words`
(`tests/checks/tooling.py`) holds the reading of the headers to a header
and an interface of the SDK's shapes.

The record sees names, not uses, and not every name (AGENTS.md says which):
a name public on one class and not on the class it is sent to, one the SDK
declares only as unavailable on iOS, one put together at run time, one in
a Swift string literal of 15 bytes or fewer -- kept in the code rather than
among the C strings -- a function looked up by a name of one word, and a
name today's iOS no longer has, which the record does not list because the
runtime has no such name to call.

## What the app is made of that is not its own

The launcher's Settings end with the licences (Settings > Licenses,
`ios32/LicensesView.swift`): the app's own first -- GPL-3.0-only, with the
additional permission for the App Store its maintainer holds and the note
that its names and icon are not licensed (`LICENSE-APPSTORE.md`,
`TRADEMARKS.md` and `LICENSE`, which is the GPL's text as published and is
held to its MD5) -- and then what someone else wrote: capstone and libffi,
built from their submodules, the libxml2 the bundle ships as guest code, every crate of
`rust/Cargo.lock` that is not the workspace's, and the Rust standard
library that `libios32_core.a` carries, each with its version, the licence
the app uses it under and the text. None of it is written by hand in Swift.
`licenses/licenses.toml` names each part and where its text is read from --
a file of the repository, a crate's file in cargo's registry, the notice at
the head of a source file, or the toolchain's notices of the standard
library kept as text in `licenses/sources/rust-std/`, which the tool
narrows to the crates std is built with for iOS -- those std depends on in
the library's `Cargo.lock` that the toolchain's standard library for the
iOS targets has, at the lock's versions, read from the toolchain itself --
and condenses to each notice's own lines and each licence's standard text
once (1.4 MB to some 36 KB) -- and `tools/licenses.py` copies the texts into
`licenses/` and writes them into `ios32/LicenseTexts.swift` as string
literals, which the app compiles like any of its files: the project's
`ios32` folder is synchronised with the file system. The page of a text is
a UITextView that cannot be edited, so that a part of it can be selected,
and it shows the text by its paragraphs rather than its lines
(`ios32/LicenseLayout.swift`): the texts are kept as published,
hard-wrapped at some 72 columns, and a view that wrapped them again at a
phone's width showed every paragraph ragged, so a paragraph's lines are
joined for the view to wrap once, while list items, copyright lines, rules,
centred titles, tables and indented blocks keep their own lines and
Markdown's headings are set as headings; the words and their order are the
text's, and a selection copies what is shown. What the app links from the
SDK is iOS's and carries no notice; the manifest lists those libraries and
frameworks all the same, so that a new one, or a library linked by its
path, is noticed. The suite holds the data to the tree
(`tests/checks/licenses.py`): a dependency with no entry, a text that is no
longer its source's and a Swift file that is not the texts' each fail it.
The standard library's notices are a release's, and the toolchain's channel
is `stable`: the tool asks `rustc --version`, where there is a rustc, and
says when they are another release's.

**capstone and libffi.** The two C libraries of someone else's that the
core links -- capstone, which the lowering reads every ARM and Thumb
instruction through, and libffi, which the bridge calls a framework's
functions and methods with and makes the closures a framework calls back
into the guest through -- are git submodules, `third_party/capstone` and
`third_party/libffi`, each at the commit of a release's tag (capstone
5.0.9, libffi 3.8.3; `.gitmodules` says where each is fetched from), and
the Makefile builds them from their source, one release one way, into a
static library for each Apple system: `build/third_party/macos/` for
`m32run`, the check tools and the Rust side's tests on a Mac,
`iphoneos/` and `iphonesimulator/` for the app (`make third-party`, or
`third-party-<SDK>` for one; the project's phase "Build capstone and
libffi" asks for its SDK's, and `OTHER_LDFLAGS` links the two from there).
They used to be built libraries checked into the tree -- capstone's for the
three, libffi's for a device with no record of how it was made -- while the
Mac and the simulator linked the SDK's libffi through headers copied from
the Mac's SDK: a device's calls were compiled against one release's headers
and linked with another's library. capstone is the files and flags its own
Makefile compiles for ARM alone, and not the diet build, which drops the
text and the register lists the walk reads; that Makefile is not run,
because it takes `CC` and `CFLAGS` from the environment and a build phase's
environment is the app's. libffi is the sources its `Makefile.am` compiles
for aarch64, with `FFI_EXEC_TRAMPOLINE_TABLE` as its configure has it for
every arm64 Apple system: a closure is a slot of a page of trampolines that
is the library's own text, remapped, so a device makes one without the
right to map code. The release's tag has no `configure` and nothing of
what it makes, so the three headers it would make are kept in
`third_party/libffi-config/` -- `ffi.h`, the template with configure's six
values in; `fficonfig.h`, every template answered for an arm64 Apple
system; and `ffitarget.h`, which includes the submodule's
`src/aarch64/ffitarget.h` that configure would copy -- each saying at its
head what it holds and why, and the code includes `<ffi.h>` through them on
every SDK. Linux builds neither: its Rust tests link pip's capstone. The
suite holds the gitlinks to the commits chosen and the checkouts to them
(`check_the_submodules_are_the_releases_chosen`), capstone to one release
wherever one is named -- its headers, pip's package, the build script, the
C++'s assertion, the workflow, the notes and the licence screen
(`check_capstone_is_one_release_everywhere`) --, the libffi headers to the
submodule's templates (`check_the_libffi_headers_are_its_templates_filled_in`),
and what is built to its platforms, its members and its trampoline table,
with a closure made and called on the Mac
(`check_capstone_and_libffi_are_built_for_each_sdk`).

## See also

- [bridge.md](bridge.md): how guest calls reach the real frameworks.
- [threads.md](threads.md): how guest threads run.
- [graphics.md](graphics.md) and [audio.md](audio.md).
- The launcher itself is SwiftUI, in `ios32/`: the grid of apps and their
  conversion, the hold that edits it (`HomeHold.swift`) and the tap off the
  icons that ends the editing (`HomeTap.swift`), Settings, the controls kept
  over a running guest -- the way out, held two seconds where it is over the
  picture or over a screen of the host's the app opened, such as the camera,
  and its question, whose Restart ends the session and boots the app
  again under the launch card without the list (`LauncherModel.restart`)
  (`GuestChrome.swift`), the two landscapes and the quarter turns that go
  with each, said once (`Landscape.swift`; see
  [uikit.md](uikit.md), "A landscape picture is turned for the landscape it
  was drawn for"), and the crawler the compatibility survey drives
  (`GuestCrawler.swift`; see [compat-survey.md](compat-survey.md)).
