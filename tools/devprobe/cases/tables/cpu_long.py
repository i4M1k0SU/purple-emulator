"""The multiplies with a result of two words, for cases/cpu_integer.m: run
on the same inputs as cpu_alu.py's and said by r0 (the low word), r5 (the
high word) and APSR. r0 and r5 come in as the accumulator's two halves,
r1 and r2 are the operands.

UMULL, SMULL, UMLAL, SMLAL (with S in ARM, which has it), UMAAL, the
halfword SMLALxy and the dual SMLALD and SMLSLD, ARM and Thumb.
"""

from __future__ import annotations

from asmgen import arm, thumb

from _cpu_enc import name_of

_LONG = ["umull r0, r5, r1, r2", "smull r0, r5, r1, r2", "umlal r0, r5, r1, r2", "smlal r0, r5, r1, r2",
         "umaal r0, r5, r1, r2"]
_LONG += [f"smlal{x}{y} r0, r5, r1, r2" for x in "bt" for y in "bt"]
_LONG += [f"{m}{x} r0, r5, r1, r2" for m in ("smlald", "smlsld") for x in ("", "x")]

FUNCTIONS = [arm(name_of("a", t), t) for t in _LONG]
FUNCTIONS += [arm(name_of("a", t), t) for t in ("umulls r0, r5, r1, r2", "smulls r0, r5, r1, r2",
                                                 "umlals r0, r5, r1, r2", "smlals r0, r5, r1, r2")]
FUNCTIONS += [thumb(name_of("t", t), t) for t in _LONG]
