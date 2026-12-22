# Static recompilation

`tools/m32/recompiler.py` translates a guest image into C, one C function per guest
function, and `make RECOMPILER=1` links the result into the macOS harness. It was
the main execution path while the apps Purple Emulator ran were staged and
translated on a Mac and built into the host. It is not any more: the launcher
converts every app on the device and interprets it, and no iOS build links a
translation. The recompiler stays as the interpreter's second opinion -- both
engines run the same IR and share one `CpuState` -- and as the tests' reference.

What follows is its record. Measurements are of the staged image of the
time, from when the translated guest was what ran.

## Why static recompilation is viable here

32-bit iOS never permitted JIT, so guest binaries contain no self-modifying code
and no runtime codegen — the failure mode that normally sinks static recompilers
is structurally absent. Mach-O also ships `LC_FUNCTION_STARTS` (exact function
boundaries *and* the ARM/Thumb flag) and `LC_DATA_IN_CODE` (literal pools and
jump tables), so code discovery needs no heuristics.

Measured on that image:

- 99.7% of `__text` decodes from `LC_FUNCTION_STARTS` alone
- 547 of 214,132 instructions (0.26%) need runtime dispatch
- 301 distinct instruction forms in the whole image; **9 of them cover 50%**,
  49 cover 90%, 133 cover 99%
- 99.9% of instructions lowered to IR

## Building it

```bash
make recompiler-mac      # guest -> 12 MB of C -> object files
make RECOMPILER=1        # links the recompiled guest into m32run
```

`make recompiler-mac` is separate because it is the slow part. Nothing installed on
a phone links a translation any more -- every app the launcher runs is one
somebody added, and there is no generated code for those -- so this is the
interpreter's second opinion and the tests' reference, not an execution engine
anybody ships. It was one, and that cost something: a build without it
starts, plays, and is merely bad -- a third of the frame rate, the
movie stuttering, audio short of real time. In m32run the line to check is
`N recompiled functions available`; if N is zero, that is the whole
explanation for whatever else looks wrong. The launcher says
`ios32: interpreting everything`, and means it.

3,896 functions, 99.81% of instructions translated -- 410 fallback sites in
211,019 emitted instructions. The rest are VFP/NEON forms the emitter does not
know and become single interpreted instructions in place. (The figure here read
89.5% for a long time, from before the NEON coverage was closed by census.)
Recompiled code and the interpreter share one `CpuState`, so the two interleave
freely and an incomplete emitter costs speed rather than correctness.

The recompiled build reaches exactly the same point as the interpreter -- same
messages, same handles, same stopping place -- which is the property worth
having: the interpreter is the reference implementation and the recompiler now
agrees with it across the whole boot path.

## Static recompilation, and what compiled code cannot do

*This was the first arrangement. [Compiled threads](#compiled-threads-fuel-unwinding-and-the-idle-pump),
below, is what replaced it for guest threads.*

Compiled code has no step budget and its position lives on the C stack rather
than in a pc, so a translated function runs to completion or not at all. That is
fine for a call the scheduler is waiting on anyway, and fatal for a cooperative
guest thread whose entry point is an endless service loop. Guest threads
therefore run interpreted; their code is middleware bookkeeping rather than the
render path, so nothing that matters pays for it.

The same boundary explains why an untranslated instruction inside a jump table
needs care. Interpreting it and handing the resulting pc to the dispatcher looks
right and is not: the dispatcher is call-shaped, running until the pc reaches
`lr`, and after the first `bl` in a function `lr` points into the middle of it.
Resolved table targets are emitted as plain `goto`s instead.

## Compiled threads: fuel, unwinding, and the idle pump

Guest threads used to be interpreted almost entirely, and the staged image's
movie decoder lives on one: 39 million interpreted instructions a second
bought 3.8 movie frames. Three mechanisms now let the threads run the whole translated image,
and together they took the movie to 16 frames a second with audio at full rate:

**Entry on calls only.** A thread's interpreter enters a compiled body when the
pc lands on a translated function's entry -- but only when it arrived there by
an actual taken call. The entry check is "pc equals a function start", and a
call is not the only way to arrive: a function whose first instruction is also
its loop head passes through its own entry every iteration, and entering the
body from there runs the function a second time on top of its own half-finished
iteration. A ring buffer's write pointer advanced twice per chunk that way.

**Fuel.** Compiled code has no step count, so a slice budget cannot end a
compiled loop -- and a guest spin-wait polling a flag another cooperative
thread must set is a loop that never ends on its own. Every backward branch in
the generated code now pays a two-instruction fuel check; the outermost entry
fills the tank (small -- fuel exists to bound spins, not to meter work, and the
first version filled it per nested entry, which topped the spin up every
iteration and hung the boot). Running dry is not an error: the body parks its
loop target in `resume_pc`, folds the C stack with `halted`, and the
interpreter carries on from that exact instruction.

**Unwind instead of interpreting underneath.** `ios32_dispatch` used to
interpret untranslated targets in place, one `run(1)` per instruction, in a
loop that could neither park a thread nor run at speed. It now just unwinds:
`resume_pc` carries the destination, every compiled frame folds, and the one
run loop that already knows how to handle traps, parks and slices continues
from there. At every instruction boundary the registers and the guest stack
are exactly the guest machine's own, so compiled frames can always be
abandoned -- the same property that lets a `pthread_cond_wait` reached under
compiled frames park: the bridge raises the same unwind, and the thread
re-enters its trap next slice as if it had interpreted every step to it.

**The idle pump.** With all of that in place the frame loop still spent most of
each frame asleep in the run loop while the decoder starved, so a run-loop
observer now runs the threads whenever the main thread is about to sleep,
under a wall-clock budget (`IOS32_IDLE_PUMP`, 8 ms by default). `pumpThreads`
itself is rate-limited and time-boxed the same way, because "one slice per
thread" stopped being a bounded amount of work the day the threads could enter
compiled bodies.

*The default changed later: `IOS32_IDLE_PUMP` became the size of one bite,
6 ms, and bites chained through a wake timer for as long as anything was
runnable, so the total idle supply was the sleep itself. Since 2026-12 every
guest thread has a host thread of its own and the cooperative scheduler is
gone (see [threads.md](threads.md#the-cooperative-scheduler)): the idle pump is
one pump of the guest's queued work and the audio, and `IOS32_IDLE_PUMP=0`
only leaves it out.*

Two designs were tried and measured worse. Answering an unparkable wait with a
spurious wakeup livelocked the boot: a wait loop compiled below a call spins on
the spurious return and never unwinds to the scheduler. And servicing symbol
stubs in place from `ios32_dispatch` -- attractive because compiled decode
loops call memcpy per block, and each of those otherwise unwinds the whole
compiled stack -- broke the message-send fast path, which sets the pc to a
guest method and expects its caller to run it; the correct completion test
exists, but an interaction elsewhere still wedged mid-song, so it is reverted
until it can be finished properly.

*Both have since landed in other shapes. A wait reached from compiled code now
comes back as a spurious wakeup, because the waits are in the threads' root
functions, which are always interpreted (see `IOS32_THREAD_COMPILED` in
`core/src/interpreter.cpp`); and the hottest imports are serviced in place, as
[Compiled re-entry](#compiled-re-entry) below describes.*

## Compiled re-entry

*In the README this followed [The beeping was one ignored
subscript](audio.md#the-beeping-was-one-ignored-subscript).*

The second push at the gap landed, one verified change at a time, after the
first attempt's lesson was found. All three of the first attempt's failures --
the nil GL view, the float-as-receiver corruption, the mid-run stall -- turned
out to share one cause that had nothing to do with the ideas themselves:
`last_was_call_` survived across run() boundaries. Between two runs sits a
bridge service that moves the pc, and when the serviced call was the last
instruction of its function, the return address is the *next* function's
entry; the stale flag let the gate execute that entire neighbouring function
as if it had been called. One line -- clear the flag at every run() entry --
and the previously-fatal changes hold:

- the inner gate is on for **every** context, so the main context and nested
  callbacks re-enter compiled code after an unwind instead of interpreting to
  the end of the callback;
- the hottest imports (memcpy, memset, malloc, the libgcc division helpers)
  are serviced in place from compiled code, off a whitelist, with the pc
  parked on the trap so a completion test can tell "the handler returned"
  from "the handler handed control to guest code";
- the idle pump budget is 28 ms, measured: 8 ms left the machine mostly
  asleep mid-song, 28 cut the music's silent fraction from 51 to 46 per cent
  and tripled how long the stream runs before collapsing, 45 starved the main
  context's own frame work and gave the gain back.

Every step was verified by the same scripted cycle (tools/verify_game.sh:
boot, navigate, play until the failure cut, grade the produced waveform and
the fault counters), because the first attempt's real mistake was stacking
five changes and reading one number.

A further push -- compiled re-entry at loop heads -- was tried and backed out. The
attractive idea is to stop the movie decoder starving: run the main context's
guest code compiled too (not just the worker threads), service the hottest
imports -- memcpy, memset, the division helpers -- in place instead of
unwinding the stack for each, and re-enter compiled code at loop heads rather
than only at function entries so ejected loops do not finish interpreted.

The codegen side of it -- an `entry_pc` switch over each function's loop
heads, honest returns that record where the guest went, an authoritative
loop-entry table -- worked mechanically, but the guest's logic stalled
mid-run with it enabled, and the session's verification budget went to
landing the three changes above instead. It stays behind `IOS32_LOOP_ENTRY`
(default off) as the next lever: the music still misses real time by half,
and ejected or unwound loops still interpret to their end because the loops
that matter contain no calls to re-enter on.

*Loop-head re-entry has since been turned on by default: every verification
cycle since the `last_was_call_` hardening ran green with it, and it shortens
boot by several seconds. `IOS32_LOOP_ENTRY=0` turns it off; see `kLoopEntry`
in `core/src/interpreter.cpp`.*
