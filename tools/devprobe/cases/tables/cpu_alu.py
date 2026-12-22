"""The integer instructions with one result, for cases/cpu_integer.m: each a
function that runs one instruction, ARM and Thumb, on the registers of a
DPGenFrame. Every one is run on the same 320 inputs (cpu_integer.m) and said
by its r0 and APSR afterwards.

The registers, the same in every function:
  r0  the destination (and its earlier value, for BFI, BFC and MOVT)
  r1  the first operand (Rn)
  r2  the second (Rm), the value shifted
  r3  a shift amount, for the register-shifted forms
  r4  an accumulator (Ra)
APSR comes in with NZCV, Q clear and GE as the input says.

What is here (ARMv7-A with the DSP and media instructions, as an A6 has):
- data processing, the 16 operations of ARM and Thumb-2's, each by register
  (with S and without), by immediate (Thumb-2's patterns of a byte that
  keep C, and rotated forms that set C from bit 31 -- and in ARM, a word
  with a rotation the assembler would not choose, which ARMExpandImm_C
  reads by the rotation rather than the value) and with a shift; and the
  shifter on its own, every immediate shift at 0, 1, 31 and 32 and RRX and
  every register shift, through MOVS, ANDS and ADCS; and Thumb's 16-bit
  forms, which set the flags outside an IT block;
- the multiplies with one result, the halfword and dual ones, the most
  significant word ones, USAD8 and USADA8;
- saturation: SSAT, USAT (with their shifts), SSAT16, USAT16, QADD, QSUB,
  QDADD, QDSUB, which set Q;
- the parallel additions and subtractions of every prefix, which set GE
  (the S and U ones), and SEL, which reads it;
- the bit instructions: CLZ, RBIT, REV, REV16, REVSH, UBFX, SBFX, BFI, BFC,
  the extends with every rotation, PKHBT, PKHTB, MOVW and MOVT.

The long multiplies are cpu_long.py's, MRS, MSR, ADR and the changes of
state cpu_special.py's, and the divides cpu_divide.py's (a build of traps).
"""

from __future__ import annotations

from asmgen import arm, thumb

from _cpu_enc import a_dp_imm, name_of

FUNCTIONS = []
EXPECT = {}


def add(state: str, text: str) -> None:
    """The instruction as a function of its own, once: a form two of the
    lists below make is one function."""
    name = name_of(state, text)
    if all(f.name != name for f in FUNCTIONS):
        FUNCTIONS.append((arm if state == "a" else thumb)(name, text))


def add_word(state: str, encoded: tuple[str, str], name: str) -> None:
    line, said = encoded
    FUNCTIONS.append((arm if state == "a" else thumb)(name, line))
    EXPECT[name] = [said]


# ------------------------------------------------------------------ data processing

_LOGICAL = ("and", "eor", "orr", "bic", "mov", "mvn", "tst", "teq")
_ARITH = ("add", "adc", "sub", "sbc", "rsb", "rsc", "cmp", "cmn")
_COMPARE = ("tst", "teq", "cmp", "cmn")
_MOVES = ("mov", "mvn")


def _dp(op: str, s: bool, operand2: str, wide: str = "") -> str:
    """The instruction: rd r0, rn r1, then operand2."""
    if op in _COMPARE:
        return f"{op}{wide} r1, {operand2}"
    if op in _MOVES:
        return f"{op}{'s' if s else ''}{wide} r0, {operand2}"
    return f"{op}{'s' if s else ''}{wide} r0, r1, {operand2}"


# ARM: each operation by register with and without S, by three immediates
# -- one rotation 0 (C kept), two rotated with bit 31 set and clear -- and
# by a register shift and an immediate shift.
for op in _LOGICAL + _ARITH:
    add("a", _dp(op, True, "r2"))
    if op not in _COMPARE:
        add("a", _dp(op, False, "r2"))
    for imm in ("#0xff", "#0xff000000", "#0x3fc"):
        add("a", _dp(op, True, imm))
    add("a", _dp(op, True, "r2, lsr r3"))
    add("a", _dp(op, True, "r2, asr #32"))

# ARM words the assembler would not make, each a value that fits in a byte
# given with a rotation that is not 0: ARMExpandImm_C takes C from bit 31
# of the value (0 here) where the rotation 0 the assembler would choose
# keeps it. ANDS #0x3f as 0xfc rotated right by 2, MOVS #0 as 0 rotated by
# 2, ORRS #0xfc as 0x3f rotated by 30; and ADDS #0x3f as 0xfc rotated by 2,
# whose C is the adder's whatever the rotation.
add_word("a", a_dp_imm("and", 0, 1, 1, 0xFC), "a_ands_r0_r1_0x3f_rot2")
add_word("a", a_dp_imm("mov", 0, 0, 1, 0x00), "a_movs_r0_0_rot2")
add_word("a", a_dp_imm("orr", 0, 1, 15, 0x3F), "a_orrs_r0_r1_0xfc_rot30")
add_word("a", a_dp_imm("add", 0, 1, 1, 0xFC), "a_adds_r0_r1_0x3f_rot2")

# The shifter: every immediate shift and every register shift, through
# MOVS (the value and its carry), ANDS (a logical operation's C is the
# shifter's) and ADCS (the shifted value into the adder, C in and out).
_IMM_SHIFTS = ("lsl #1", "lsl #31", "lsr #1", "lsr #31", "lsr #32", "asr #1", "asr #31", "asr #32",
               "ror #1", "ror #31", "rrx")
_REG_SHIFTS = ("lsl r3", "lsr r3", "asr r3", "ror r3")
for op in ("mov", "and", "adc"):
    for sh in _IMM_SHIFTS + _REG_SHIFTS:
        add("a", _dp(op, True, f"r2, {sh}"))

# Thumb-2: each operation by register with and without S; the logical ones
# by the four patterns of a byte that keep C (00XY, 00XY00XY, XY00XY00,
# XYXYXYXY -- the last with bit 31 set) and two rotated values, the
# arithmetic ones by one of each; and each with an immediate shift of 32.
_T_LOGICAL = ("and", "eor", "orr", "orn", "bic", "mov", "mvn", "tst", "teq")
_T_ARITH = ("add", "adc", "sub", "sbc", "rsb", "cmp", "cmn")
for op in _T_LOGICAL + _T_ARITH:
    add("t", _dp(op, True, "r2", ".w"))
    if op not in _COMPARE:
        add("t", _dp(op, False, "r2", ".w"))
    imms = (("#0xab", "#0xab00ab", "#0xab00ab00", "#0xabababab", "#0xff000000", "#0x3fc00")
            if op in _T_LOGICAL else ("#0xab", "#0xff000000"))
    for imm in imms:
        # The assembler takes ADC and SBC of an immediate, which have no
        # 16-bit form, only without the width.
        add("t", _dp(op, True, imm, "" if op in ("adc", "sbc") else ".w"))
    add("t", _dp(op, True, "r2, lsr #32", ".w"))

# Thumb-2's shifter: the immediate shifts through MOVS (LSLS.W and its
# kin), ANDS and ADCS, and the register shifts, which are instructions of
# their own here, with and without S.
for op in ("mov", "and", "adc"):
    for sh in _IMM_SHIFTS:
        add("t", _dp(op, True, f"r2, {sh}", ".w"))
for sh in ("lsl", "lsr", "asr", "ror"):
    add("t", f"{sh}s.w r0, r2, r3")
    add("t", f"{sh}.w r0, r2, r3")

# Thumb's 16-bit forms, which set the flags outside an IT block (MOV and
# ADD of registers apart, which set none); the two-operand ones use r0 as
# it comes in.
for text in ("adds.n r0, r1, r2", "subs.n r0, r1, r2", "adds.n r0, r1, #7", "subs.n r0, r1, #7",
             "adds.n r0, #200", "subs.n r0, #200", "movs.n r0, #200", "cmp.n r1, #200",
             "lsls.n r0, r2, #1", "lsls.n r0, r2, #31", "lsrs.n r0, r2, #1", "lsrs.n r0, r2, #32",
             "asrs.n r0, r2, #31", "asrs.n r0, r2, #32",
             "ands.n r0, r2", "eors.n r0, r2", "orrs.n r0, r2", "bics.n r0, r2", "mvns.n r0, r2",
             "adcs.n r0, r2", "sbcs.n r0, r2", "rsbs.n r0, r2, #0", "muls.n r0, r2, r0",
             "lsls.n r0, r3", "lsrs.n r0, r3", "asrs.n r0, r3", "rors.n r0, r3",
             "cmp.n r1, r2", "cmn.n r1, r2", "tst.n r1, r2", "mov.n r0, r2", "add.n r0, r2"):
    add("t", text)

# ------------------------------------------------------------------ multiplies with one result

_MUL = ["mul r0, r1, r2", "mla r0, r1, r2, r4", "mls r0, r1, r2, r4"]
_MUL += [f"smul{x}{y} r0, r1, r2" for x in "bt" for y in "bt"]
_MUL += [f"smla{x}{y} r0, r1, r2, r4" for x in "bt" for y in "bt"]
_MUL += [f"smulw{y} r0, r1, r2" for y in "bt"] + [f"smlaw{y} r0, r1, r2, r4" for y in "bt"]
_MUL += [f"{m}{x} r0, r1, r2" for m in ("smuad", "smusd") for x in ("", "x")]
_MUL += [f"{m}{x} r0, r1, r2, r4" for m in ("smlad", "smlsd") for x in ("", "x")]
_MUL += [f"smmul{r} r0, r1, r2" for r in ("", "r")]
_MUL += [f"{m}{r} r0, r1, r2, r4" for m in ("smmla", "smmls") for r in ("", "r")]
_MUL += ["usad8 r0, r1, r2", "usada8 r0, r1, r2, r4"]
for state in "at":
    for text in _MUL:
        add(state, text)
add("a", "muls r0, r1, r2")
add("a", "mlas r0, r1, r2, r4")

# ------------------------------------------------------------------ saturation

_SAT = ["ssat r0, #1, r2", "ssat r0, #8, r2", "ssat r0, #16, r2", "ssat r0, #32, r2",
        "ssat r0, #8, r2, lsl #4", "ssat r0, #16, r2, asr #8",
        "usat r0, #0, r2", "usat r0, #8, r2", "usat r0, #16, r2", "usat r0, #31, r2", "usat r0, #8, r2, asr #4",
        "ssat16 r0, #1, r2", "ssat16 r0, #8, r2", "ssat16 r0, #16, r2",
        "usat16 r0, #0, r2", "usat16 r0, #8, r2", "usat16 r0, #15, r2",
        "qadd r0, r1, r2", "qsub r0, r1, r2", "qdadd r0, r1, r2", "qdsub r0, r1, r2"]
for state in "at":
    for text in _SAT:
        add(state, text)
# An arithmetic shift of 32 is ARM's alone.
add("a", "ssat r0, #16, r2, asr #32")

# ------------------------------------------------------------------ parallel addition and subtraction

for state in "at":
    for prefix in ("s", "q", "sh", "u", "uq", "uh"):
        for op in ("add16", "asx", "sax", "sub16", "add8", "sub8"):
            add(state, f"{prefix}{op} r0, r1, r2")
    add(state, "sel r0, r1, r2")

# ------------------------------------------------------------------ bits

_BITS = ["clz r0, r2", "rbit r0, r2", "rev r0, r2", "rev16 r0, r2", "revsh r0, r2"]
_BITS += [f"{m} r0, r2, #{lsb}, #{w}" for m in ("ubfx", "sbfx")
          for lsb, w in ((0, 1), (4, 8), (31, 1), (0, 32), (16, 16))]
_BITS += [f"bfi r0, r2, #{lsb}, #{w}" for lsb, w in ((0, 1), (4, 8), (8, 24), (0, 32))]
_BITS += ["bfc r0, #4, #8", "bfc r0, #0, #32"]
_BITS += [f"{m} r0, r2{', ror #%d' % rot if rot else ''}"
          for m in ("uxtb", "uxth", "uxtb16", "sxtb", "sxth", "sxtb16") for rot in (0, 8, 16, 24)]
_BITS += [f"{m} r0, r1, r2{', ror #%d' % rot if rot else ''}"
          for m in ("uxtab", "uxtah", "uxtab16", "sxtab", "sxtah", "sxtab16") for rot in (0, 24)]
_BITS += ["pkhbt r0, r1, r2", "pkhbt r0, r1, r2, lsl #16", "pkhbt r0, r1, r2, lsl #31",
          "pkhtb r0, r1, r2, asr #16", "pkhtb r0, r1, r2, asr #31"]
_BITS += ["movw r0, #0x8765", "movt r0, #0x8765"]
for state in "at":
    for text in _BITS:
        add(state, text)
