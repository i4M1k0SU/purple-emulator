"""Encodings for the processor's tables (cpu_*.py): the words of the forms
today's assembler refuses -- the writebacks the architecture calls
UNPREDICTABLE, an immediate with a rotation it would not choose -- and the
names the sweeps give their functions.

Each encoder returns (line, text): the line for asmgen (.inst, .inst.w or
.inst.n) and the disassembly llvm-objdump gives of the word, which
tests/checks/tooling.py holds each table's EXPECT to. The field layouts are
the ARM Architecture Reference Manual's (ARMv7-A and ARMv7-R, A8.8), named
by their encodings there.
"""

from __future__ import annotations

import re

from asmgen import inst, inst_n, inst_w

AL = 0xE


def name_of(state: str, text: str) -> str:
    """A function's name made of its instruction: "a_" or "t_" and the text
    with everything but letters and digits made "_"."""
    body = re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_")
    return f"{state[0]}_{body}"


def _reglist(regs) -> int:
    mask = 0
    for r in regs:
        mask |= 1 << r
    return mask


def _reg(r: int) -> str:
    return {13: "sp", 14: "lr", 15: "pc"}.get(r, f"r{r}")


def _regtext(regs) -> str:
    return "{" + ", ".join(_reg(r) for r in sorted(regs)) + "}"


def _imm(v: int) -> str:
    return f"#{v}"


def _addr(rn: int, imm, p: bool, w: bool) -> str:
    """An address as llvm-objdump writes it: [rn, #imm]!, [rn], #imm, or
    [rn] for an offset of 0 without writeback; imm a register's name or a
    number."""
    off = imm if isinstance(imm, str) else _imm(imm)
    if not p:
        return f"[r{rn}], {off}"
    if off == "#0" and not w:
        return f"[r{rn}]"
    return f"[r{rn}, {off}]{'!' if w else ''}"


# ------------------------------------------------------------------ ARM

_DP = {"and": 0, "eor": 1, "sub": 2, "rsb": 3, "add": 4, "adc": 5, "sbc": 6, "rsc": 7,
       "tst": 8, "teq": 9, "cmp": 10, "cmn": 11, "orr": 12, "mov": 13, "bic": 14, "mvn": 15}


def a_dp_imm(op: str, rd: int, rn: int, rot: int, imm8: int, s: bool = True) -> tuple[str, str]:
    """A1 data processing (immediate) with a rotation the assembler would
    not choose: imm8 rotated right by 2*rot, rot not 0, for a value that
    fits in eight bits unrotated. ARMExpandImm_C keeps C where the rotation
    is 0 and takes bit 31 of the value otherwise, whatever the value; the
    assembler gives a value that fits the rotation 0. llvm-objdump writes
    such a word as "#imm8, #2*rot"."""
    if not rot:
        raise ValueError("a rotation of 0 is the assembler's own; write the mnemonic")
    word = (AL << 28) | (1 << 25) | (_DP[op] << 21) | (int(s) << 20) | (rn << 16) | (rd << 12) | (rot << 8) | imm8
    operands = f"r{rn}, " if op not in ("mov", "mvn") else ""
    return inst(word), f"{op}{'s' if s else ''}\tr{rd}, {operands}#{imm8}, #{2 * rot}"


def a_ldst_imm(load: bool, byte: bool, rt: int, rn: int, imm: int, p: bool, w: bool) -> tuple[str, str]:
    """LDR, LDRB, STR or STRB (immediate), A1: P, U (here 1), W as given."""
    word = ((AL << 28) | (0b010 << 25) | (int(p) << 24) | (1 << 23) | (int(byte) << 22) | (int(w) << 21)
            | (int(load) << 20) | (rn << 16) | (rt << 12) | imm)
    mn = ("ldr" if load else "str") + ("b" if byte else "")
    return inst(word), f"{mn}\t{_reg(rt)}, {_addr(rn, imm, p, w)}"


def a_ldst_reg(load: bool, rt: int, rn: int, rm: int, p: bool, w: bool) -> tuple[str, str]:
    """LDR or STR (register), A1, no shift: P, U (1), W as given."""
    word = ((AL << 28) | (0b011 << 25) | (int(p) << 24) | (1 << 23) | (int(w) << 21) | (int(load) << 20)
            | (rn << 16) | (rt << 12) | rm)
    mn = "ldr" if load else "str"
    return inst(word), f"{mn}\t{_reg(rt)}, {_addr(rn, f'r{rm}', p, w)}"


# The extra load/store instructions: (L, S, H) by mnemonic, LDRD and STRD
# being the L=0 forms with S set.
_EXTRA = {"strh": (0, 0, 1), "ldrd": (0, 1, 0), "strd": (0, 1, 1),
          "ldrh": (1, 0, 1), "ldrsb": (1, 1, 0), "ldrsh": (1, 1, 1)}


def a_ldst_extra(mn: str, rt: int, rn: int, imm: int, p: bool, w: bool) -> tuple[str, str]:
    """STRH, LDRD, STRD, LDRH, LDRSB or LDRSH (immediate), A1: P, U (1), W."""
    l, s, h = _EXTRA[mn]
    word = ((AL << 28) | (int(p) << 24) | (1 << 23) | (1 << 22) | (int(w) << 21) | (l << 20) | (rn << 16)
            | (rt << 12) | ((imm >> 4) << 8) | (1 << 7) | (s << 6) | (h << 5) | (1 << 4) | (imm & 0xF))
    regs = f"r{rt}, r{rt + 1}" if mn in ("ldrd", "strd") else f"r{rt}"
    return inst(word), f"{mn}\t{regs}, {_addr(rn, imm, p, w)}"


_BLOCK = {"da": (0, 0), "ia": (0, 1), "db": (1, 0), "ib": (1, 1)}


def a_block(load: bool, mode: str, rn: int, regs, w: bool) -> tuple[str, str]:
    """LDM or STM (IA, IB, DA, DB), A1."""
    p, u = _BLOCK[mode]
    word = ((AL << 28) | (0b100 << 25) | (p << 24) | (u << 23) | (int(w) << 21) | (int(load) << 20) | (rn << 16)
            | _reglist(regs))
    mn = ("ldm" if load else "stm") + ("" if mode == "ia" else mode)
    return inst(word), f"{mn}\tr{rn}{'!' if w else ''}, {_regtext(regs)}"


# ------------------------------------------------------------------ Thumb

# The 32-bit loads and stores with an 8-bit immediate and P, U and W
# (LDR T4, LDRB T3, LDRH T3, LDRSB T2, LDRSH T2, STR T4, STRB T3, STRH T3):
# the first halfword's bits 8 (signed), 6-5 (size) and 4 (load).
_T_LDST = {"strb": 0xF800, "strh": 0xF820, "str": 0xF840, "ldrb": 0xF810, "ldrh": 0xF830, "ldr": 0xF850,
           "ldrsb": 0xF910, "ldrsh": 0xF930}


def t_ldst_imm8(mn: str, rt: int, rn: int, imm: int, p: bool, w: bool) -> tuple[str, str]:
    """A 32-bit load or store with an 8-bit immediate, U set, P and W given."""
    hw1 = _T_LDST[mn] | rn
    hw2 = (rt << 12) | (1 << 11) | (int(p) << 10) | (1 << 9) | (int(w) << 8) | imm
    return inst_w((hw1 << 16) | hw2), f"{mn}\t{_reg(rt)}, {_addr(rn, imm, p, w)}"


def t_ldst_dual(load: bool, rt: int, rt2: int, rn: int, imm: int, p: bool, w: bool) -> tuple[str, str]:
    """LDRD or STRD (immediate), T1: the offset in words, U set."""
    hw1 = 0xE840 | (int(p) << 8) | (1 << 7) | (int(w) << 5) | (int(load) << 4) | rn
    hw2 = (rt << 12) | (rt2 << 8) | (imm // 4)
    mn = "ldrd" if load else "strd"
    return inst_w((hw1 << 16) | hw2), f"{mn}\tr{rt}, r{rt2}, {_addr(rn, imm, p, w)}"


def t_block_w(load: bool, db: bool, rn: int, regs, w: bool) -> tuple[str, str]:
    """LDM.W (T2), LDMDB (T1), STM.W (T2) or STMDB (T1)."""
    hw1 = (0xE900 if db else 0xE880) | (int(w) << 5) | (int(load) << 4) | rn
    mn = ("ldm" if load else "stm") + ("db" if db else ".w")
    return inst_w((hw1 << 16) | _reglist(regs)), f"{mn}\tr{rn}{'!' if w else ''}, {_regtext(regs)}"


def t_block_n(load: bool, rn: int, regs) -> tuple[str, str]:
    """LDM (T1) or STM (T1), 16 bits: an LDM writes back unless its base is
    in the list; an STM always writes back."""
    word = (0xC800 if load else 0xC000) | (rn << 8) | _reglist(regs)
    wb = (not load) or rn not in regs
    return inst_n(word), f"{'ldm' if load else 'stm'}\tr{rn}{'!' if wb else ''}, {_regtext(regs)}"


# ------------------------------------------------------------------ the text llvm-objdump gives

def normalize(text: str) -> str:
    """Disassembly as the tables' EXPECT and the check compare it: lower
    case, one space for any run of blanks, immediates in decimal."""
    text = re.sub(r"#(-?)0x([0-9a-f]+)", lambda m: f"#{m.group(1)}{int(m.group(2), 16)}", text.lower())
    text = re.sub(r"\s+", " ", text).strip()
    return re.sub(r"\s*,\s*", ", ", text)
