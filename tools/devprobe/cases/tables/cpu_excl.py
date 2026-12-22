"""The exclusive monitor, for cases/cpu_memory.m: each function a sequence
of LDREX and STREX (and what may come between them) in a "regs" frame, and
the case says the status each STREX wrote and the memory afterwards.

The registers the case gives: r4 the word A (8-aligned), r5 A + 4 (the same
reservation granule), r6 A + 128 (another), r2 the value an STREX stores,
r3 another value, r11 the value a sequence that calls stores, r10 and r11
the pair STREXD stores, r7 a C string and r8 the function called (getpid or
strlen, by the name). Statuses are r0 (and r3, r10, where a second STREX or
a call is in the way): 0 the store was made, 1 it was not.

The monitor is the A6's: whether an STREX to another address than the
LDREX's, or of another size, succeeds is IMPLEMENTATION DEFINED, as is
whether an ordinary store to the address clears it; and whether a system
call (getpid) or a plain call into the system's library (strlen) between
the two lets the STREX through is the kernel's and the library's. A
sequence of two threads is no question with one answer, and is not here.
"""

from __future__ import annotations

from asmgen import arm, thumb

FUNCTIONS = []

_SEQUENCES = {
    "twice": ("ldrex r1, [r4]", "strex r0, r2, [r4]", "strex r3, r2, [r4]"),
    "clrex": ("ldrex r1, [r4]", "clrex", "strex r0, r2, [r4]"),
    "no_ldrex": ("clrex", "strex r0, r2, [r4]"),
    "other_word_same_granule": ("ldrex r1, [r4]", "strex r0, r2, [r5]"),
    "other_granule": ("ldrex r1, [r4]", "strex r0, r2, [r6]"),
    "store_same_value": ("ldrex r1, [r4]", "str r1, [r4]", "strex r0, r2, [r4]"),
    "store_other_value": ("ldrex r1, [r4]", "str r3, [r4]", "strex r0, r2, [r4]"),
    "store_other_word": ("ldrex r1, [r4]", "str r3, [r5]", "strex r0, r2, [r4]"),
    "word_then_byte": ("ldrex r1, [r4]", "strexb r0, r2, [r4]"),
    "half_then_word": ("ldrexh r1, [r4]", "strex r0, r2, [r4]"),
    "two_ldrex_first": ("ldrex r1, [r4]", "ldrex r3, [r6]", "strex r0, r2, [r4]"),
    "two_ldrex_second": ("ldrex r1, [r4]", "ldrex r3, [r6]", "strex r0, r2, [r6]"),
    "byte": ("ldrexb r1, [r4]", "strexb r0, r2, [r4]"),
    "half": ("ldrexh r1, [r4]", "strexh r0, r2, [r4]"),
    "double": ("ldrexd r0, r1, [r4]", "strexd r3, r10, r11, [r4]"),
    # A call between: r9 what LDREX read, r10 the status; the call may
    # change r0-r3 and r12.
    "call_getpid": ("ldrex r9, [r4]", "blx r8", "strex r10, r11, [r4]"),
    "call_strlen": ("ldrex r9, [r4]", "mov r0, r7", "blx r8", "strex r10, r11, [r4]"),
}

for name, body in _SEQUENCES.items():
    FUNCTIONS.append(arm(f"a_{name}", *body))
for name in ("twice", "clrex", "other_word_same_granule", "store_same_value", "word_then_byte", "double"):
    FUNCTIONS.append(thumb(f"t_{name}", *_SEQUENCES[name]))
