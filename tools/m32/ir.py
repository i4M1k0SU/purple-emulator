"""Lower capstone ARM/Thumb instructions into the fixed-size ios32 IR.

Done offline so the runtime carries no ARM decoder: 32-bit iOS never allowed
JIT, so every byte of guest code is present at build time and there is nothing
to decode later.

PC-relative addressing is resolved here rather than at run time. That removes
the ARM/Thumb "PC reads as +8/+4, word-aligned" rule from the interpreter
entirely -- by the time an instruction reaches the runtime, a literal load is
just a load from an absolute address.
"""

from __future__ import annotations

import re
import struct
from dataclasses import dataclass
from pathlib import Path

import capstone as cs
import capstone.arm as arm

# ---------------------------------------------------------------- opcodes

_DEF = Path(__file__).resolve().parents[2] / "core/include/ios32/ir_opcodes.def"


def _load_ops() -> list[str]:
    names = re.findall(r"^IR_OP\((\w+)\)", _DEF.read_text(), re.M)
    if not names:
        raise RuntimeError(f"no IR_OP entries in {_DEF}")
    return names


OP_NAMES = _load_ops()
OP = {name: i for i, name in enumerate(OP_NAMES)}

# ------------------------------------------------------------------ flags

IF_SETFLAGS = 1 << 0
IF_WRITEBACK = 1 << 1
IF_PREINDEX = 1 << 2
IF_SUBTRACT = 1 << 3
IF_REG_OPERAND = 1 << 4
IF_SHIFT_BY_REG = 1 << 5
IF_ABSOLUTE = 1 << 6
IF_THUMB = 1 << 7

SH_LSL, SH_LSR, SH_ASR, SH_ROR, SH_RRX = 0, 1, 2, 3, 4
SH_NONE = 0xFF


def immediate_is_rotated(imm: int, thumb: bool) -> bool:
    """Whether a data-processing immediate was built with a rotation, so that
    a logical op with S takes C from its bit 31 (ARMExpandImm_C /
    ThumbExpandImm_C). The C++ immediateIsRotated in ir.h, which says why."""
    imm &= 0xFFFFFFFF
    if imm <= 0xFF:
        return False
    if not thumb:
        return True
    lo, hi = imm & 0xFF, (imm >> 8) & 0xFF
    return (imm != (lo | lo << 16) and imm != (hi << 8 | hi << 24)
            and imm != lo * 0x01010101)

LDM_IA, LDM_IB, LDM_DA, LDM_DB = 0, 1, 2, 3

NO_REG = 0xFF
COND_AL = 14  # ARM encoding, i.e. capstone cc 15 minus one
COND_MASK = 0x0F
# Set on records produced by the linear sweep rather than by following control
# flow. Almost all of them are constant pools decoded as if they were code;
# executing one means our code map was wrong, so the runtime reports it.
CONDF_UNVERIFIED = 0x80

RECORD_SIZE = 16
RECORD_FMT = "<HBB4B I 4B"

_REG = {}
for _i in range(13):
    _REG[getattr(arm, f"ARM_REG_R{_i}")] = _i
_REG[arm.ARM_REG_SP] = 13
_REG[arm.ARM_REG_LR] = 14
_REG[arm.ARM_REG_PC] = 15

# VFP/NEON register files. Single-precision registers alias the halves of the
# first sixteen doubles; the IR stores whichever index the instruction names.
_SREG = {getattr(arm, f"ARM_REG_S{i}"): i for i in range(32)}
_DREG = {getattr(arm, f"ARM_REG_D{i}"): i for i in range(32)}
_QREG = {getattr(arm, f"ARM_REG_Q{i}"): i for i in range(16)}

FP_DOUBLE = 1 << 0
FP_EXTRA_WORD = 1 << 1
FP_CMP_ZERO = 1 << 1
FP_CMP_SIGNAL = 1 << 2
# VCVT_F16: the half is the top one, VCVTT's, and not the bottom one.
VCVT_F16_TOP = 1 << 1

NK_INT, NK_SIGNED, NK_UNSIGNED, NK_FLOAT = 0, 1, 2, 3
NEON_QUAD = 1 << 0

# NEON datatype suffix -> (size log2, kind)
_NDT = {
    "i8": (0, NK_INT), "i16": (1, NK_INT), "i32": (2, NK_INT), "i64": (3, NK_INT),
    "s8": (0, NK_SIGNED), "s16": (1, NK_SIGNED), "s32": (2, NK_SIGNED),
    "s64": (3, NK_SIGNED),
    "u8": (0, NK_UNSIGNED), "u16": (1, NK_UNSIGNED), "u32": (2, NK_UNSIGNED),
    "u64": (3, NK_UNSIGNED),
    "f32": (2, NK_FLOAT),
    "8": (0, NK_INT), "16": (1, NK_INT), "32": (2, NK_INT), "64": (3, NK_INT),
}


def _neon_extra(quad: bool, size_log2: int, kind: int) -> int:
    return (NEON_QUAD if quad else 0) | ((size_log2 & 3) << 1) | ((kind & 3) << 3)


# The by-scalar forms (`vmul.f32 q10, q0, d2[1]`) broadcast one lane of the
# last operand. Decoding them as plain element-wise arithmetic multiplies
# lanes 2-3 by whatever the NEIGHBOURING d register happens to hold -- which
# is how the ADX float decoder's predictor blew up to +-1e38 on real songs.
NEON_BYLANE = 1 << 5

# vcvtr: a float-to-integer VCVT that rounds by FPSCR's mode rather than
# toward zero, in the top bit of `extra` the kinds leave free.
FP_CVT_FPSCR_ROUND = 1 << 7

# Bits 5 upwards of `extra` are the operation's own, the way VN_CVT already
# spends 1-6 on its two conversion kinds. Comparisons put the predicate there
# so that eq/ge/gt/le/lt are one opcode rather than five, and VN_REV the width
# of the container its lanes are reversed inside.
NCMP_EQ, NCMP_GE, NCMP_GT, NCMP_LE, NCMP_LT = 0, 1, 2, 3, 4
# VACGE and VACGT: |a| >= |b| and |a| > |b|, of singles and of two registers
# only. vacle and vaclt are the assembler's swap into them.
NCMP_ACGE, NCMP_ACGT = 5, 6
NEON_CMP_SHIFT = 5
NEON_REV_SHIFT = 5


FPK_F32, FPK_F64, FPK_S32, FPK_U32 = 0, 1, 2, 3
_FPK = {"f32": FPK_F32, "f64": FPK_F64, "s32": FPK_S32, "u32": FPK_U32,
        "s16": None, "u16": None}
# VCVT_FIX of sixteen-bit fixed point, `vcvt.s16.f32 s0, s0, #8`: the
# integer side's kind is the word's, and this bit of `extra` says it is a
# halfword -- read from the register's low half, and written there sign- or
# zero-extended. The Rust's FP_FIX_HALFWORD.
FP_FIX_HALFWORD = 1 << 7
_FPK_HALFWORD = {"s16": FPK_S32, "u16": FPK_U32}

_CS_SHIFT = {
    arm.ARM_SFT_LSL: SH_LSL,
    arm.ARM_SFT_LSR: SH_LSR,
    arm.ARM_SFT_ASR: SH_ASR,
    arm.ARM_SFT_ROR: SH_ROR,
    arm.ARM_SFT_RRX: SH_RRX,
    arm.ARM_SFT_LSL_REG: SH_LSL,
    arm.ARM_SFT_LSR_REG: SH_LSR,
    arm.ARM_SFT_ASR_REG: SH_ASR,
    arm.ARM_SFT_ROR_REG: SH_ROR,
    arm.ARM_SFT_RRX_REG: SH_RRX,
}
_SHIFT_BY_REG = {
    arm.ARM_SFT_LSL_REG, arm.ARM_SFT_LSR_REG, arm.ARM_SFT_ASR_REG,
    arm.ARM_SFT_ROR_REG, arm.ARM_SFT_RRX_REG,
}


@dataclass
class Record:
    op: int = 0
    cond: int = COND_AL
    flags: int = 0
    rd: int = NO_REG
    rn: int = NO_REG
    rm: int = NO_REG
    rs: int = NO_REG
    imm: int = 0
    shift_type: int = SH_NONE
    shift_amt: int = 0
    size: int = 4
    extra: int = 0

    def pack(self) -> bytes:
        return struct.pack(
            RECORD_FMT, self.op, self.cond, self.flags, self.rd, self.rn, self.rm,
            self.rs, self.imm & 0xFFFFFFFF, self.shift_type, self.shift_amt,
            self.size, self.extra,
        )


# ------------------------------------------------------------- lowering

# stem -> IR opcode, for the plain register/immediate data-processing forms
_ALU3 = {
    "add": "ADD", "adc": "ADC", "sub": "SUB", "sbc": "SBC", "rsb": "RSB",
    "rsc": "RSC", "and": "AND", "orr": "ORR", "eor": "EOR", "bic": "BIC",
    "orn": "ORN",
    # Thumb-2 wide immediate forms; identical semantics, never set flags
    "addw": "ADD", "subw": "SUB",
}
_ALU2 = {"mov": "MOV", "mvn": "MVN"}
_CMP = {"cmp": "CMP", "cmn": "CMN", "tst": "TST", "teq": "TEQ"}
_SHIFT_OPS = {"lsl": "LSL", "lsr": "LSR", "asr": "ASR", "ror": "ROR", "rrx": "RRX"}
_EXT = {
    "uxtb": "UXTB", "uxth": "UXTH", "sxtb": "SXTB", "sxth": "SXTH",
    "uxtab": "UXTAB", "uxtah": "UXTAH", "sxtab": "SXTAB", "sxtah": "SXTAH",
    "uxtb16": "UXTB16", "sxtb16": "SXTB16",
    "uxtab16": "UXTAB16", "sxtab16": "SXTAB16",
}
_UNARY = {"clz": "CLZ", "rev": "REV", "rev16": "REV16", "revsh": "REVSH", "rbit": "RBIT"}
_LOADS = {
    "ldr": "LDR", "ldrb": "LDRB", "ldrh": "LDRH", "ldrsb": "LDRSB",
    "ldrsh": "LDRSH", "ldrd": "LDRD",
}
_STORES = {"str": "STR", "strb": "STRB", "strh": "STRH", "strd": "STRD"}
# The load-linked / store-conditional pair. Only the store names a status
# register, which is what makes its operand list one longer than the load's.
_EXCL_LOADS = {"ldrex": "LDREX", "ldrexb": "LDREXB", "ldrexh": "LDREXH",
               "ldrexd": "LDREXD"}
_EXCL_STORES = {"strex": "STREX", "strexb": "STREXB", "strexh": "STREXH",
                "strexd": "STREXD"}
_MUL = {
    "mul": "MUL", "mla": "MLA", "mls": "MLS", "umull": "UMULL",
    "smull": "SMULL", "umlal": "UMLAL", "smlal": "SMLAL", "sdiv": "SDIV",
    "udiv": "UDIV", "umaal": "UMAAL",
}
# 3-operand DSP multiplies, same operand shape as `mul`
_MUL3 = {
    "smulbb": "SMULBB", "smulbt": "SMULBT", "smultb": "SMULTB",
    "smultt": "SMULTT", "smmul": "SMMUL", "smmulr": "SMMULR",
    "smulwb": "SMULWB", "smulwt": "SMULWT", "smuad": "SMUAD", "smuadx": "SMUADX",
    "smusd": "SMUSD", "smusdx": "SMUSDX",
}
# The 64-bit halfword multiply-accumulates: RdLo, RdHi, Rn, Rm.
_MUL_WIDE_HALF = ("smlalbb", "smlalbt", "smlaltb", "smlaltt", "smlald", "smlaldx",
                  "smlsld", "smlsldx")
_BARRIERS = {"dmb": 0, "dsb": 1, "isb": 2}
# ARMv6's parallel adds and subtracts, as the PARALLEL op's `imm`: the kind
# times eight plus the operation. See ir_opcodes.def.
_PAR_KINDS = ("s", "q", "sh", "u", "uq", "uh")
_PAR_OPS = ("add16", "asx", "sax", "sub16", "add8", "sub8")
_PARALLEL = {k + o: i * 8 + j for i, k in enumerate(_PAR_KINDS)
             for j, o in enumerate(_PAR_OPS)}
_SAT32 = {"qadd": "QADD", "qsub": "QSUB", "qdadd": "QDADD", "qdsub": "QDSUB"}

_COND_SUFFIXES = ("eq", "ne", "cs", "hs", "cc", "lo", "mi", "pl", "vs", "vc",
                  "hi", "ls", "ge", "lt", "gt", "le")

_KNOWN_STEMS = (
    set(_ALU3) | set(_ALU2) | set(_CMP) | set(_SHIFT_OPS) | set(_EXT)
    | set(_UNARY) | set(_LOADS) | set(_STORES) | set(_MUL) | set(_BARRIERS)
    | set(_EXCL_LOADS) | set(_EXCL_STORES)
    | {"movw", "movt", "ldm", "ldmia", "ldmib", "ldmda", "ldmdb", "stm", "stmia",
       "stmib", "stmda", "stmdb", "push", "pop", "b", "bl", "blx", "bx", "cbz",
       "cbnz", "tbb", "tbh", "it", "adr", "nop", "svc", "bkpt", "pld", "pldw",
       "yield", "smulbb", "smulbt", "smultb", "smultt", "smmul", "smmla",
       "smlabb", "smmls", "smmulr", "smmlar", "smmlsr", "smlabt", "smlatb", "smlatt",
       "smulwb", "smulwt", "smlawb", "smlawt", "smuad", "smuadx", "smusd", "smusdx",
       "smlad", "smladx", "smlsd", "smlsdx", "smlalbb", "smlalbt", "smlaltb",
       "smlaltt", "smlald", "smlaldx", "smlsld", "smlsldx",
       "pkhbt", "addw", "subw", "trap", "udf",
       "ubfx", "sbfx", "bfi", "bfc", "mrs", "msr", "clrex", "swp", "swpb",
       "mcr", "mcr2", "mrc", "ssat", "usat", "ssat16", "usat16", "pkhtb", "sel", "usad8", "usada8"}
    | set(_PARALLEL) | set(_SAT32)
)


# it / itt / ite / ittt / itte / itttt ... all just set up the next 1-4
# instructions' conditions, which capstone has already folded into each one.
_IT_RE = re.compile(r"^it[te]{0,3}$")


def stem_of(mnemonic: str) -> str:
    """`addseq.w` -> `add`, keeping the S bit and condition in the record."""
    m = mnemonic.split(".")[0]
    if _IT_RE.match(m):
        return "it"
    if m in _KNOWN_STEMS:
        return m
    for cc in _COND_SUFFIXES:
        if m.endswith(cc):
            base = m[: -len(cc)]
            if base in _KNOWN_STEMS:
                return base
            if base.endswith("s") and base[:-1] in _KNOWN_STEMS:
                return base[:-1]
    if m.endswith("s") and m[:-1] in _KNOWN_STEMS:
        return m[:-1]
    return m


# The three data-processing opcodes that read the carry in. capstone reports
# `update_flags` for all of them whichever way the S bit went -- their carry-in
# is an implicit CPSR *use*, and the detail field conflates use with def -- so
# for these the mnemonic decides instead.
_CARRY_IN_STEMS = ("adc", "sbc", "rsc")


def _sets_flags(instruction, stem: str) -> bool:
    """Whether the S bit is set, taking capstone's word for it where it is good.

    `adc r0, r0, r0` is the instruction that matters: gcc's __divsi3 is a chain
    of `cmp` / `adc` / `subhs` triples, and an `adc` that wrongly rewrites the
    carry leaves the `subhs` behind it dead. The remainder then never shrinks,
    so every quotient came back as 2^k-1 -- 18432000/44100 = 511 instead of 417,
    which is how a guest's MP3 frames come to be measured 512 bytes long
    instead of 418.
    """
    if stem not in _CARRY_IN_STEMS:
        return bool(instruction.update_flags)
    # `adc` / `adcs` / `adchs` / `adcshs`: whatever follows the stem starts with
    # the S when there is one, and no condition suffix begins with `s`.
    return instruction.mnemonic.split(".")[0][len(stem):].startswith("s")


def _reg(op) -> int:
    return _REG.get(op.reg, NO_REG)


def _apply_shift(ir: Record, op) -> None:
    sh = getattr(op, "shift", None)
    if not sh or sh.type == 0:
        return
    ir.shift_type = _CS_SHIFT.get(sh.type, SH_NONE)
    if sh.type in _SHIFT_BY_REG:
        ir.flags |= IF_SHIFT_BY_REG
        ir.rs = _REG.get(sh.value, NO_REG)
    else:
        ir.shift_amt = sh.value & 0xFF


def _set_operand2(ir: Record, op) -> bool:
    """operand2 is either an immediate or a (possibly shifted) register."""
    if op.type == arm.ARM_OP_IMM:
        ir.imm = op.imm & 0xFFFFFFFF
        return True
    if op.type == arm.ARM_OP_REG:
        ir.flags |= IF_REG_OPERAND
        ir.rm = _reg(op)
        _apply_shift(ir, op)
        return ir.rm != NO_REG
    return False


class _RotatedImm:
    """Stands in for the `#imm8, #rot` pair, holding the constant it denotes."""

    type = arm.ARM_OP_IMM
    shift = None
    subtracted = False

    def __init__(self, imm: int):
        self.imm = imm


def _fold_rotated_imm(ops):
    """Rebuild ARM's 12-bit data-processing immediate from its two halves.

    The encoding is an 8-bit value plus a rotation, and capstone prints -- and
    hands over -- both halves whenever that pair is not the only way to spell
    the constant. Every data-processing arm below is written against the
    operand count of the syntactic form, so the spare operand made all of them
    fall through to UNSUPPORTED: `mvn r0, #128, #8` is nothing more exotic than
    the sign mask `fabsf` builds, and Unity's AOT code is full of them.
    """
    if len(ops) < 2 or ops[-1].type != arm.ARM_OP_IMM \
            or ops[-2].type != arm.ARM_OP_IMM:
        return ops
    rot = ops[-1].imm & 31
    v = ops[-2].imm & 0xFFFFFFFF
    folded = _RotatedImm(((v >> rot) | (v << (32 - rot))) & 0xFFFFFFFF)
    # A byte spelled with a rotation, which no assembler writes: ARMExpandImm_C
    # reads it as rotated all the same. See _byte_rotated.
    folded.rotation = rot if folded.imm <= 0xFF else 0
    return list(ops[:-2]) + [folded]


_LOGICAL_OPS = ("AND", "EOR", "ORR", "BIC", "ORN", "MOV", "MVN", "TST", "TEQ")


def _byte_rotated(ir: Record, ops) -> Record:
    """A logical instruction's constant, with S, that is a byte rotated by a
    rotation other than nought -- `ands r0, r1, #0x3f, #2` -- says the rotation as a
    shift of it, ROR by the amount, so that with S it clears C as ARM's
    ARMExpandImm_C does (an iPhone 5 does). The Rust lowering's
    Draft::byte_rotated."""
    rotation = getattr(ops[-1], "rotation", 0) if ops else 0
    if (rotation and OP_NAMES[ir.op] in _LOGICAL_OPS and ir.flags & IF_SETFLAGS
            and not ir.flags & (IF_REG_OPERAND | IF_ABSOLUTE)):
        ir.shift_type = SH_ROR
        ir.shift_amt = rotation
    return ir


def _names_tpidrurw(ops) -> bool:
    """`p15, 0, Rt, c13, c0, 2`: TPIDRURW, the user read-write thread ID
    register, which an iPhone 5 lets user code read and write, a word for
    each thread. The Rust lowering's coprocessor_read and coprocessor_write."""
    return (ops[0].type == arm.ARM_OP_PIMM and ops[0].imm == 15
            and ops[1].type == arm.ARM_OP_IMM and ops[1].imm == 0
            and ops[2].type == arm.ARM_OP_REG
            and ops[3].type == arm.ARM_OP_CIMM and ops[3].imm == 13
            and ops[4].type == arm.ARM_OP_CIMM and ops[4].imm == 0
            and ops[5].type == arm.ARM_OP_IMM and ops[5].imm == 2)


def _pc_value(addr: int, thumb: bool, align: bool) -> int:
    """What r15 reads as during execution of the instruction at `addr`."""
    pc = addr + (4 if thumb else 8)
    return (pc & ~3) if (align and thumb) else pc


def lower(instruction, thumb: bool) -> Record:
    """capstone instruction -> one IR record. Never raises: anything not
    handled becomes UNSUPPORTED so the coverage report stays honest."""
    # capstone's filler for an encoding with no name carries no detail at all,
    # so every field below it would raise. It reaches here only from an address
    # control flow proves is code, which in practice is a compiler's trap.
    if instruction.id == 0:
        return Record(op=OP["UNSUPPORTED"], size=instruction.size,
                    flags=IF_THUMB if thumb else 0)
    ir = Record()
    ir.size = instruction.size
    ir.cond = (instruction.cc - 1) if instruction.cc else COND_AL
    if ir.cond > 15:
        ir.cond = COND_AL
    if thumb:
        ir.flags |= IF_THUMB
    stem = stem_of(instruction.mnemonic)
    if _sets_flags(instruction, stem):
        ir.flags |= IF_SETFLAGS

    ops = instruction.operands
    if stem in _ALU3 or stem in _ALU2 or stem in _CMP:
        ops = _fold_rotated_imm(ops)
    n = len(ops)

    def unsupported() -> Record:
        out = Record(op=OP["UNSUPPORTED"], size=instruction.size, imm=instruction.id)
        out.flags = ir.flags & IF_THUMB
        return out

    # ---- floating point / SIMD
    #
    # `f` as well as `v`, because the deprecated list transfers are spelled
    # fstmdbx and fldmiax and are VFP like everything else here.
    if instruction.mnemonic.startswith("v") or instruction.mnemonic.startswith("f"):
        out = _lower_vfp(ir, instruction, thumb)
        if out is not None:
            return out
        out = _lower_neon(ir, instruction, thumb)
        if out is not None:
            return out
        # Vector forms are still deferred; keep them distinguishable from
        # scalar VFP so the coverage report stays meaningful.
        ir.op = OP["NEON_TODO"] if _is_vector(instruction) else OP["VFP_TODO"]
        ir.imm = instruction.id
        ir.rd = ir.rn = ir.rm = ir.rs = NO_REG
        return ir

    # ---- data processing
    if stem in _ALU3:
        ir.op = OP[_ALU3[stem]]
        if n == 3:
            ir.rd, ir.rn = _reg(ops[0]), _reg(ops[1])
            if not _set_operand2(ir, ops[2]):
                return unsupported()
        elif n == 2:
            # two-operand form: rd = rd <op> operand2
            ir.rd = ir.rn = _reg(ops[0])
            if not _set_operand2(ir, ops[1]):
                return unsupported()
        else:
            return unsupported()
        if ir.rd == NO_REG or ir.rn == NO_REG:
            return unsupported()
        # `add rd, pc, #imm` materialises an address; fold it now
        if ir.rn == 15 and not (ir.flags & IF_REG_OPERAND) and ir.op == OP["ADD"]:
            ir.op = OP["MOV"]
            ir.rn = NO_REG
            ir.imm = (_pc_value(instruction.address, thumb, True) + ir.imm) & 0xFFFFFFFF
            ir.flags &= ~IF_REG_OPERAND
            ir.flags |= IF_ABSOLUTE
        # and `subw rd, pc, #imm` -- ADR's backward form (T2), from the same
        # Align(PC,4) base
        if (ir.rn == 15 and not (ir.flags & IF_REG_OPERAND) and ir.op == OP["SUB"]
                and not (ir.flags & IF_SETFLAGS)):
            ir.op = OP["MOV"]
            ir.rn = NO_REG
            ir.imm = (_pc_value(instruction.address, thumb, True) - ir.imm) & 0xFFFFFFFF
            ir.flags |= IF_ABSOLUTE
        return _byte_rotated(ir, ops)

    if stem in _ALU2:
        ir.op = OP[_ALU2[stem]]
        if n != 2:
            return unsupported()
        ir.rd = _reg(ops[0])
        if ir.rd == NO_REG or not _set_operand2(ir, ops[1]):
            return unsupported()
        if (ir.flags & IF_REG_OPERAND) and ir.rm == 15:
            # `mov rd, pc`
            ir.flags &= ~IF_REG_OPERAND
            ir.rm = NO_REG
            ir.imm = _pc_value(instruction.address, thumb, False)
            ir.flags |= IF_ABSOLUTE
        return _byte_rotated(ir, ops)

    if stem in _CMP:
        ir.op = OP[_CMP[stem]]
        if n != 2:
            return unsupported()
        ir.rn = _reg(ops[0])
        if ir.rn == NO_REG or not _set_operand2(ir, ops[1]):
            return unsupported()
        ir.flags |= IF_SETFLAGS
        return _byte_rotated(ir, ops)

    if stem in ("movw", "movt"):
        ir.op = OP["MOVW" if stem == "movw" else "MOVT"]
        if n != 2 or ops[1].type != arm.ARM_OP_IMM:
            return unsupported()
        ir.rd = _reg(ops[0])
        ir.imm = ops[1].imm & 0xFFFF
        return ir if ir.rd != NO_REG else unsupported()

    if stem in _SHIFT_OPS:
        ir.op = OP[_SHIFT_OPS[stem]]
        if stem == "rrx":
            if n != 2:
                return unsupported()
            ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
            return ir
        if n == 3:
            ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
            src = ops[2]
        elif n == 2 and ops[1].type == arm.ARM_OP_REG and \
                getattr(ops[1], "shift", None) and ops[1].shift.type != 0:
            # ARM renders `MOV r0, r4, LSL #9` as `lsl r0, r4` with the amount
            # hanging off the source operand, not as a third operand. Reading it
            # as the Thumb two-operand form (`lsls r4, #18`) makes the
            # destination its own source and turns the shift amount into a
            # register number -- so `r0 = r4 << 9` silently became
            # `r0 = r0 << r4`, which is how CRI's mixer ended up carving its
            # work buffer at a wild address.
            ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
            sh = ops[1].shift
            if sh.type in _SHIFT_BY_REG:
                ir.flags |= IF_SHIFT_BY_REG
                ir.rs = _REG.get(sh.value, NO_REG)
                if ir.rs == NO_REG:
                    return unsupported()
            else:
                ir.shift_amt = sh.value & 0xFF
            return ir if ir.rd != NO_REG and ir.rm != NO_REG else unsupported()
        elif n == 2:
            ir.rd = ir.rm = _reg(ops[0])
            src = ops[1]
        else:
            return unsupported()
        if src.type == arm.ARM_OP_IMM:
            ir.shift_amt = src.imm & 0xFF
        elif src.type == arm.ARM_OP_REG:
            ir.flags |= IF_SHIFT_BY_REG
            ir.rs = _reg(src)
        else:
            return unsupported()
        return ir if ir.rd != NO_REG and ir.rm != NO_REG else unsupported()

    if stem in _UNARY:
        ir.op = OP[_UNARY[stem]]
        if n != 2:
            return unsupported()
        ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
        return ir if ir.rd != NO_REG and ir.rm != NO_REG else unsupported()

    if stem in _EXT:
        ir.op = OP[_EXT[stem]]
        if n == 2:
            ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
            _apply_shift(ir, ops[1])
        elif n == 3:
            ir.rd, ir.rn, ir.rm = _reg(ops[0]), _reg(ops[1]), _reg(ops[2])
            _apply_shift(ir, ops[2])
        else:
            return unsupported()
        return ir if ir.rd != NO_REG else unsupported()

    if stem in _MUL:
        ir.op = OP[_MUL[stem]]
        if stem in ("mul", "sdiv", "udiv") and n == 3:
            ir.rd, ir.rn, ir.rm = _reg(ops[0]), _reg(ops[1]), _reg(ops[2])
        elif stem in ("mla", "mls") and n == 4:
            ir.rd, ir.rn, ir.rm, ir.rs = (_reg(ops[0]), _reg(ops[1]),
                                          _reg(ops[2]), _reg(ops[3]))
        elif stem in ("umull", "smull", "umlal", "smlal", "umaal") and n == 4:
            # rd = low result, rs = high result
            ir.rd, ir.rs, ir.rn, ir.rm = (_reg(ops[0]), _reg(ops[1]),
                                          _reg(ops[2]), _reg(ops[3]))
        else:
            return unsupported()
        return ir

    if stem in _MUL3:
        if n != 3:
            return unsupported()
        ir.op = OP[_MUL3[stem]]
        ir.rd, ir.rn, ir.rm = _reg(ops[0]), _reg(ops[1]), _reg(ops[2])
        return ir if NO_REG not in (ir.rd, ir.rn, ir.rm) else unsupported()

    # 4-operand DSP multiply-accumulate: rd = ra + (rn * rm high/half)
    if stem in ("smmla", "smlabb", "smmls", "smmlar", "smmlsr", "smlabt", "smlatb",
                "smlatt", "smlawb", "smlawt", "smlad", "smladx", "smlsd", "smlsdx"):
        if n != 4:
            return unsupported()
        ir.op = OP[stem.upper()]
        ir.rd, ir.rn, ir.rm, ir.rs = (_reg(ops[0]), _reg(ops[1]),
                                      _reg(ops[2]), _reg(ops[3]))
        return ir if NO_REG not in (ir.rd, ir.rn, ir.rm, ir.rs) else unsupported()

    # The 64-bit halfword multiply-accumulates, low word in rd and high in rs.
    if stem in _MUL_WIDE_HALF:
        if n != 4:
            return unsupported()
        ir.op = OP[stem.upper()]
        ir.rd, ir.rs, ir.rn, ir.rm = (_reg(ops[0]), _reg(ops[1]),
                                      _reg(ops[2]), _reg(ops[3]))
        return ir if NO_REG not in (ir.rd, ir.rs, ir.rn, ir.rm) else unsupported()

    # SSAT/USAT: the shifted rm clamped to `imm` bits, signed or unsigned.
    if stem in ("ssat", "usat"):
        if n != 3 or ops[1].type != arm.ARM_OP_IMM:
            return unsupported()
        ir.op = OP[stem.upper()]
        ir.rd, ir.rm = _reg(ops[0]), _reg(ops[2])
        ir.imm = ops[1].imm & 0xFFFFFFFF
        _apply_shift(ir, ops[2])
        return ir if NO_REG not in (ir.rd, ir.rm) else unsupported()

    # SSAT16/USAT16: SSAT's and USAT's records with `extra` bit 0 set, each
    # halfword clamped on its own; no shift. See the Rust lowering's
    # saturate_halves.
    if stem in ("ssat16", "usat16"):
        if n != 3 or ops[1].type != arm.ARM_OP_IMM:
            return unsupported()
        ir.op = OP[stem[:4].upper()]
        ir.rd, ir.rm = _reg(ops[0]), _reg(ops[2])
        ir.imm = ops[1].imm & 0xFFFFFFFF
        ir.extra = 1
        return ir if NO_REG not in (ir.rd, ir.rm) and ir.rd != 15 else unsupported()

    if stem == "pkhbt":
        if n != 3:
            return unsupported()
        ir.op = OP["PKHBT"]
        ir.rd, ir.rn, ir.rm = _reg(ops[0]), _reg(ops[1]), _reg(ops[2])
        _apply_shift(ir, ops[2])
        return ir if NO_REG not in (ir.rd, ir.rn, ir.rm) else unsupported()

    if stem == "pkhtb":
        if n != 3:
            return unsupported()
        ir.op = OP["PKHTB"]
        ir.rd, ir.rn, ir.rm = _reg(ops[0]), _reg(ops[1]), _reg(ops[2])
        _apply_shift(ir, ops[2])
        return ir if NO_REG not in (ir.rd, ir.rn, ir.rm) else unsupported()

    # The parallel adds and subtracts, SEL and the byte-difference sums: rd, rn,
    # rm, and for USADA8 the accumulator in rs.
    if stem in _PARALLEL or stem in ("sel", "usad8"):
        if n != 3:
            return unsupported()
        ir.op = OP["PARALLEL"] if stem in _PARALLEL else OP[stem.upper()]
        ir.imm = _PARALLEL.get(stem, 0)
        ir.rd, ir.rn, ir.rm = _reg(ops[0]), _reg(ops[1]), _reg(ops[2])
        return ir if NO_REG not in (ir.rd, ir.rn, ir.rm) and ir.rd != 15 else unsupported()
    if stem == "usada8":
        if n != 4:
            return unsupported()
        ir.op = OP["USADA8"]
        ir.rd, ir.rn, ir.rm, ir.rs = (_reg(ops[0]), _reg(ops[1]),
                                      _reg(ops[2]), _reg(ops[3]))
        return ir if NO_REG not in (ir.rd, ir.rn, ir.rm, ir.rs) and ir.rd != 15 \
            else unsupported()
    # QADD and its kin are written `qadd rd, rm, rn`: rm is the one added to.
    if stem in _SAT32:
        if n != 3:
            return unsupported()
        ir.op = OP[_SAT32[stem]]
        ir.rd, ir.rm, ir.rn = _reg(ops[0]), _reg(ops[1]), _reg(ops[2])
        return ir if NO_REG not in (ir.rd, ir.rn, ir.rm) and ir.rd != 15 else unsupported()

    if stem in ("trap", "udf"):
        ir.op = OP["UDF"]
        ir.imm = ops[0].imm if n else 0
        return ir

    if stem == "adr":
        # adr rd, label == add rd, pc, #offset. Resolve it to a plain constant.
        if n != 2 or ops[1].type != arm.ARM_OP_IMM:
            return unsupported()
        ir.op = OP["MOV"]
        ir.rd = _reg(ops[0])
        ir.imm = (_pc_value(instruction.address, thumb, True) + ops[1].imm) & 0xFFFFFFFF
        ir.flags &= ~IF_SETFLAGS
        ir.flags |= IF_ABSOLUTE
        return ir if ir.rd != NO_REG else unsupported()

    if stem in ("ubfx", "sbfx"):
        ir.op = OP["UBFX" if stem == "ubfx" else "SBFX"]
        if n != 4:
            return unsupported()
        ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
        ir.imm = (ops[2].imm & 0xFF) | ((ops[3].imm & 0xFF) << 8)  # lsb | width<<8
        return ir

    if stem in ("bfi", "bfc"):
        ir.op = OP["BFI" if stem == "bfi" else "BFC"]
        if stem == "bfi" and n == 4:
            ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
            ir.imm = (ops[2].imm & 0xFF) | ((ops[3].imm & 0xFF) << 8)
        elif stem == "bfc" and n == 3:
            ir.rd = _reg(ops[0])
            ir.imm = (ops[1].imm & 0xFF) | ((ops[2].imm & 0xFF) << 8)
        else:
            return unsupported()
        return ir

    # ---- memory
    if stem in _LOADS or stem in _STORES:
        ir.op = OP[_LOADS.get(stem) or _STORES[stem]]
        return _lower_memory(ir, instruction, stem, thumb) or unsupported()

    if stem in _EXCL_LOADS or stem in _EXCL_STORES:
        return _lower_exclusive(ir, instruction, stem) or unsupported()

    if stem == "clrex":
        ir.op = OP["CLREX"]
        return ir

    # `swp rd, rm, [rn]`: the pre-v6 atomic exchange, which only ever arrives
    # out of an armv6 slice. A bare base register -- SWP has no displacement
    # and no index, so a form claiming one is a decode of something else.
    if stem in ("swp", "swpb"):
        if n != 3 or ops[2].type != arm.ARM_OP_MEM:
            return unsupported()
        m = ops[2].mem
        if m.index or m.disp:
            return unsupported()
        ir.op = OP["SWP" if stem == "swp" else "SWPB"]
        ir.rd, ir.rm = _reg(ops[0]), _reg(ops[1])
        ir.rn = _REG.get(m.base, NO_REG)
        if NO_REG in (ir.rd, ir.rm, ir.rn):
            return unsupported()
        return ir

    if stem in ("push", "pop", "ldm", "ldmia", "ldmib", "ldmda", "ldmdb",
                "stm", "stmia", "stmib", "stmda", "stmdb"):
        return _lower_multi(ir, instruction, stem) or unsupported()

    # ---- control flow
    if stem in ("b", "bl", "blx"):
        if n == 1 and ops[0].type == arm.ARM_OP_IMM:
            ir.op = OP["B"] if stem == "b" else (
                OP["BL"] if stem == "bl" else OP["BLX_IMM"])
            ir.imm = ops[0].imm & 0xFFFFFFFF
            return ir
        if n == 1 and ops[0].type == arm.ARM_OP_REG and stem == "blx":
            ir.op = OP["BLX_REG"]
            ir.rm = _reg(ops[0])
            return ir
        return unsupported()

    if stem == "bx":
        if n != 1 or ops[0].type != arm.ARM_OP_REG:
            return unsupported()
        ir.op = OP["BX"]
        ir.rm = _reg(ops[0])
        return ir

    if stem in ("cbz", "cbnz"):
        if n != 2:
            return unsupported()
        ir.op = OP["CBZ" if stem == "cbz" else "CBNZ"]
        ir.rn = _reg(ops[0])
        ir.imm = ops[1].imm & 0xFFFFFFFF
        ir.cond = COND_AL  # the test is the opcode, not a condition code
        return ir

    if stem in ("tbb", "tbh"):
        ir.op = OP["TBB" if stem == "tbb" else "TBH"]
        if n != 1 or ops[0].type != arm.ARM_OP_MEM:
            return unsupported()
        base = _REG.get(ops[0].mem.base, NO_REG)
        ir.rn = base
        ir.rm = _REG.get(ops[0].mem.index, NO_REG)
        if base == 15:
            ir.flags |= IF_ABSOLUTE
            ir.imm = _pc_value(instruction.address, thumb, False)
        return ir

    # ---- system / misc
    if stem == "it":
        ir.op = OP["NOP"]  # conditions are already folded into each instruction
        ir.cond = COND_AL
        return ir
    if stem in ("nop", "yield"):
        ir.op = OP["NOP"]
        return ir
    # `mcr p15, 0, Rt, c7, ...`: armv6's spelling of the three barriers and of
    # cache maintenance. See the C++ lowering for why the rest is a no-op.
    # `mcr p15, 0, Rt, c13, c0, 2` writes TPIDRURW, the thread's word user
    # code may read and write: rm is Rt.
    if stem in ("mcr", "mcr2") and n == 6:
        if _names_tpidrurw(ops):
            ir.op = OP["MCR_TPIDRURW"]
            ir.rm = _reg(ops[2])
            if ir.rm in (NO_REG, 15):
                return unsupported()
            return ir
        if (ops[0].type == arm.ARM_OP_PIMM and ops[0].imm == 15
                and ops[1].type == arm.ARM_OP_IMM and ops[1].imm == 0
                and ops[3].type == arm.ARM_OP_CIMM and ops[3].imm == 7
                and ops[4].type == arm.ARM_OP_CIMM
                and ops[5].type == arm.ARM_OP_IMM):
            crm, opc2 = ops[4].imm, ops[5].imm
            kind = {(10, 5): 0, (10, 4): 1, (5, 4): 2}.get((crm, opc2))
            if kind is None:
                ir.op = OP["NOP"]
            else:
                ir.op = OP["BARRIER"]
                ir.extra = kind
            return ir
        return unsupported()

    # `mrc p15, 0, Rt, c13, c0, 3`: TPIDRURO, the thread's TSD array. See the
    # C++ lowering. `mrc p15, 0, Rt, c13, c0, 2` reads TPIDRURW. Every other
    # MRC stays unsupported.
    if stem == "mrc" and n == 6:
        if _names_tpidrurw(ops):
            ir.op = OP["MRC_TPIDRURW"]
            ir.rd = _reg(ops[2])
            if ir.rd in (NO_REG, 15):
                return unsupported()
            return ir
        if (ops[0].type == arm.ARM_OP_PIMM and ops[0].imm == 15
                and ops[1].type == arm.ARM_OP_IMM and ops[1].imm == 0
                and ops[2].type == arm.ARM_OP_REG
                and ops[3].type == arm.ARM_OP_CIMM and ops[3].imm == 13
                and ops[4].type == arm.ARM_OP_CIMM and ops[4].imm == 0
                and ops[5].type == arm.ARM_OP_IMM and ops[5].imm == 3):
            ir.op = OP["MRC_TPIDRURO"]
            ir.rd = _reg(ops[2])
            if ir.rd in (NO_REG, 15):
                return unsupported()
            return ir
        return unsupported()

    # `mrs Rd, apsr` and `msr apsr_<fields>, Rn`: the flags into a core
    # register and back. See the C++ lowering. `extra` bit 0: writes NZCV.
    if stem == "mrs":
        if (n == 2 and ops[0].type == arm.ARM_OP_REG and ops[1].type == arm.ARM_OP_REG
                and ops[1].reg == arm.ARM_REG_APSR):
            ir.op = OP["MRS"]
            ir.rd = _reg(ops[0])
            if ir.rd in (NO_REG, 15):
                return unsupported()
            return ir
        return unsupported()
    if stem == "msr":
        if (n == 2 and ops[0].type == arm.ARM_OP_SYSREG
                and ops[1].type in (arm.ARM_OP_REG, arm.ARM_OP_IMM)
                and ops[0].reg in (arm.ARM_SYSREG_APSR_NZCVQ, arm.ARM_SYSREG_APSR_NZCVQG,
                                   arm.ARM_SYSREG_APSR_G)):
            ir.op = OP["MSR"]
            # Bit 0 writes NZCV and Q, bit 1 writes GE.
            ir.extra = ((0 if ops[0].reg == arm.ARM_SYSREG_APSR_G else 1) |
                        (0 if ops[0].reg == arm.ARM_SYSREG_APSR_NZCVQ else 2))
            if ops[1].type == arm.ARM_OP_IMM:
                # Bit 2: the value is the constant in imm, `msr apsr_nzcvq, #k`.
                ir.extra |= 4
                ir.imm = ops[1].imm & 0xFFFFFFFF
                return ir
            ir.rm = _reg(ops[1])
            if ir.rm in (NO_REG, 15):
                return unsupported()
            return ir
        return unsupported()

    if stem in _BARRIERS:
        ir.op = OP["BARRIER"]
        ir.extra = _BARRIERS[stem]
        return ir
    if stem in ("pld", "pldw"):
        ir.op = OP["PLD"]
        return ir
    if stem == "svc":
        ir.op = OP["SVC"]
        ir.imm = ops[0].imm if n else 0
        return ir
    if stem == "bkpt":
        ir.op = OP["BKPT"]
        ir.imm = ops[0].imm if n else 0
        return ir

    return unsupported()


def _lower_memory(ir: Record, instruction, stem: str, thumb: bool) -> Record | None:
    ops = instruction.operands
    is_double = stem in ("ldrd", "strd")
    memory_i = 2 if is_double else 1
    if len(ops) <= memory_i or ops[memory_i].type != arm.ARM_OP_MEM:
        return None

    ir.rd = _reg(ops[0])
    if is_double:
        ir.rs = _reg(ops[1])
    m = ops[memory_i].mem
    ir.rn = _REG.get(m.base, NO_REG)
    if ir.rd == NO_REG or ir.rn == NO_REG:
        return None

    post = len(ops) > memory_i + 1  # trailing operand => post-indexed
    if not post:
        ir.flags |= IF_PREINDEX
    # Post-indexing *is* a write-back: P=0 has no encoding that leaves the base
    # alone, so the trailing operand settles it and capstone's summary is only
    # ever a second opinion. It is a wrong one for the byte forms --
    # `ldr r2, [r1], r3` reports writeback and `ldrb r2, [r1], r3` does not,
    # across every U and every index shift -- and taking it at face value loads
    # the right byte and then leaves the pointer where it was, so a copy loop
    # reads the same byte until its counter runs out.
    if post or instruction.writeback:
        ir.flags |= IF_WRITEBACK
    # A load into its own base register keeps what it loaded. The architecture
    # calls the combination unpredictable and compilers of the era wrote it
    # regardless: `ldrne r5, [r5], #0` is a conditional dereference in place,
    # assembled from a post-indexed load with nothing to add. That code shipped
    # and ran, so on the processors of its day the register ended as the word
    # that was loaded, which is also what the first core to document the case
    # says of itself. Written back afterwards instead, it ends as the address
    # it already was, and a pointer becomes a pointer to itself. The address is
    # formed the same either way -- only the write-back goes -- so every
    # engine that runs the record agrees without knowing the case exists. A
    # store is left alone: it has nothing to put in the register but the base.
    if stem in _LOADS and (ir.rd == ir.rn or (is_double and ir.rs == ir.rn)):
        ir.flags &= ~IF_WRITEBACK

    if m.index:
        ir.flags |= IF_REG_OPERAND
        ir.rm = _REG.get(m.index, NO_REG)
        if ir.rm == NO_REG:
            return None
        # `ldrb r2, [r4, -r1]` is reported by capstone with scale 1 and the
        # sign carried on the operand instead, so the scale alone misses it and
        # the address comes out as base + index. That is not a wrong address in
        # the usual sense: with a negative index register the loop still walks,
        # just in the opposite direction, so it corrupts memory in front of the
        # buffer and returns normally. It cost a long hunt through CRI's file
        # system to find, having first looked like a null handle.
        if m.scale < 0 or getattr(ops[memory_i], "subtracted", False):
            ir.flags |= IF_SUBTRACT
        _apply_shift(ir, ops[memory_i])
    else:
        disp = m.disp
        if post:
            tail = ops[memory_i + 1]
            if tail.type == arm.ARM_OP_IMM:
                # A displacement inside the brackets carries its own sign; a
                # post-index immediate never does. `ldr r1, [r6], #-8` is
                # reported as a positive eight with the direction parked on
                # `subtracted`, exactly as the register form below, so taking
                # the immediate at face value walks the base the wrong way.
                # That is the loop libstdc++'s unguarded partition uses to
                # bring `last` down to meet `first`: sent upward instead, it
                # left the vector at the first swap and marched both ends a
                # megabyte through Unity's heap, unlinking the memory
                # manager's block ring on the way past.
                disp = -tail.imm if getattr(tail, "subtracted", False) else tail.imm
            elif tail.type == arm.ARM_OP_REG:
                ir.flags |= IF_REG_OPERAND
                ir.rm = _REG.get(tail.reg, NO_REG)
                if ir.rm == NO_REG:
                    return None
                # A post-indexed register may be shifted, and may be
                # subtracted, and both are reported on this trailing operand
                # rather than on the memory one -- so the index case above,
                # which reads them off the memory operand, sees neither.
                # `ldr r2, [r0], r1, lsl #4` walks an array of sixteen-byte
                # entries; taken as a bare register it advanced by two bytes,
                # and Unity's memory manager then looked for its allocator
                # table two bytes into itself, found a word of nothing where an
                # allocator belonged, and called through its vtable. Every
                # allocation the guest made branched to zero.
                if getattr(tail, "subtracted", False):
                    ir.flags |= IF_SUBTRACT
                _apply_shift(ir, tail)
                disp = 0
        if disp < 0:
            ir.flags |= IF_SUBTRACT
            disp = -disp
        ir.imm = disp & 0xFFFFFFFF

    # A literal pool load: fold PC into an absolute address so the runtime
    # never has to know how r15 reads.
    if ir.rn == 15 and not (ir.flags & IF_REG_OPERAND):
        base = _pc_value(instruction.address, thumb, True)
        addr = base - ir.imm if (ir.flags & IF_SUBTRACT) else base + ir.imm
        ir.flags |= IF_ABSOLUTE
        ir.flags &= ~(IF_SUBTRACT | IF_WRITEBACK)
        ir.imm = addr & 0xFFFFFFFF
    return ir


def _lower_exclusive(ir: Record, instruction, stem: str) -> Record | None:
    """`ldrex rd, [rn]` and `strex rd, rt, [rn]`, with rd the store's status.

    The runtime keeps no exclusive monitor -- it records the address and lets
    every store report success -- so a lock-free retry loop can never observe
    contention, and code that reads a failed store as evidence that someone
    else got there first reads the opposite. That divergence from the hardware
    has to be closed before a guest thread can be switched between the two
    halves of a pair. It is still the better of the two answers available:
    a guest's reached code can have a thousand instructions that are one half
    or the other, and refusing them makes every one a hard stop.
    """
    ops = instruction.operands
    store = stem in _EXCL_STORES
    # The doubleword pair names one register more: LDREXD Rt, Rt2 and
    # STREXD Rd, Rt, Rt2, with the second of the pair in `rs`.
    dual = stem in ("ldrexd", "strexd")
    memory_i = (2 if store else 1) + (1 if dual else 0)
    if len(ops) != memory_i + 1 or ops[memory_i].type != arm.ARM_OP_MEM:
        return None
    ir.op = OP[(_EXCL_STORES if store else _EXCL_LOADS)[stem]]
    ir.rd = _reg(ops[0])
    if store:
        ir.rm = _reg(ops[1])
        if ir.rm == NO_REG:
            return None
    if dual:
        ir.rs = _reg(ops[memory_i - 1])
        if ir.rs == NO_REG:
            return None
    m = ops[memory_i].mem
    ir.rn = _REG.get(m.base, NO_REG)
    if ir.rd == NO_REG or ir.rn == NO_REG:
        return None
    # Thumb-2 permits a displacement that ARM does not; it is carried in the
    # immediate and the runtime adds it. An index register is still refused:
    # nothing in the encoding of an exclusive access has one, so a form that
    # claims otherwise is a decode of something that is not one.
    if m.index:
        return None
    ir.imm = m.disp
    return ir


def _lower_multi(ir: Record, instruction, stem: str) -> Record | None:
    ops = instruction.operands
    if stem in ("push", "pop"):
        ir.op = OP["STM"] if stem == "push" else OP["LDM"]
        ir.rn = 13
        ir.extra = LDM_DB if stem == "push" else LDM_IA
        ir.flags |= IF_WRITEBACK
        reg_ops = ops
    else:
        if not ops:
            return None
        ir.op = OP["LDM"] if stem.startswith("ldm") else OP["STM"]
        ir.rn = _reg(ops[0])
        if ir.rn == NO_REG:
            return None
        suffix = stem[3:] or "ia"
        ir.extra = {"ia": LDM_IA, "ib": LDM_IB, "da": LDM_DA, "db": LDM_DB}[suffix]
        if instruction.writeback:
            ir.flags |= IF_WRITEBACK
        reg_ops = ops[1:]

    mask = 0
    for op in reg_ops:
        r = _reg(op)
        if r == NO_REG:
            return None
        mask |= 1 << r
    if not mask:
        return None
    ir.imm = mask
    return ir


# ------------------------------------------------------------------ VFP

# Every VFP/NEON stem the lowering knows. Needed to strip condition suffixes
# safely: `vmls` ends in "ls", which is also a condition code, so a suffix may
# only be removed when what is left is itself a real stem.
_V_STEMS = {
    "vldr", "vstr", "vldm", "vldmia", "vldmdb", "vstm", "vstmia", "vstmdb",
    "vpush", "vpop",
    # The deprecated spellings of the four list transfers, which is how a
    # compiler of this era wrote a function's VFP prologue and epilogue.
    "fldmiax", "fldmdbx", "fstmiax", "fstmdbx",
    "vmov", "vdup", "vcmp", "vcmpe", "vmrs", "vmsr", "vcvt", "vcvtr",
    "vadd", "vsub", "vmul", "vnmul", "vdiv", "vmla", "vmls", "vneg", "vabs",
    "vnmla", "vnmls", "vfma", "vfms", "vfnma", "vfnms",
    "vsqrt", "vand", "vorr", "veor", "vbic", "vmin", "vmax", "vrhadd", "vaddl",
    "vld1", "vld2", "vld3", "vld4", "vst1", "vst2", "vst3", "vst4",
    "vext", "vzip", "vuzp", "vtrn", "vswp", "vpadd", "vbsl", "vmvn", "vmovn",
    "vrev16", "vrev32", "vrev64", "vrecpe", "vrecps", "vrsqrte", "vrsqrts",
    "vceq", "vcge", "vcgt", "vcle", "vclt",
    "vmull", "vmlal", "vmlsl", "vqadd", "vqsub", "vtst", "vshr",
    "vqrshrn", "vqrshrun",
    # The set a census of every staged app named as missing. Membership here
    # is not decoration: an app writes `vshleq.i32` and another
    # `vmovlne.u32`, and a stem the set does not know keeps its condition
    # suffix -- so `vshleq` never matches the `vshl` arm below however
    # complete that arm is. That is the same failure the `fstmiaxeq` comment
    # above records, one stem list later.
    "vshl", "vsra", "vshrn", "vshll", "vmovl", "vsubl", "vsubw", "vaddhn",
    "vsubhn", "vpaddl", "vpadal", "vpmax", "vpmin", "vabd", "vorn", "vbit",
    "vbif", "vsli", "vsri", "vtbl", "vtbx",
    # Handled below but never listed, so a conditional spelling of either has
    # been falling through since they were written.
    "vrshr", "vrshrn", "vqmovn", "vqmovun", "vaddw",
    # What the census found still reached once everything above was lowered.
    "vhadd", "vhsub",
    # And what a census of 191 apps named after that.
    "vqshrn", "vqshrun", "vrsra", "vrshl", "vqshl", "vqshlu",
    "vqdmulh", "vqrdmulh", "vqdmull", "vqdmlal", "vqdmlsl", "vabdl", "vabal",
    "vaba", "vclz", "vcls", "vcnt", "vqabs", "vqneg", "vraddhn", "vrsubhn",
    # And what an iPhone 5 was asked about and nothing took: the conversions
    # to and from a half in one half of a single, the absolute compares and
    # the saturating rounding shift by a register.
    "vcvtb", "vcvtt", "vacge", "vacgt", "vqrshl",
}


def _v_stem(mnemonic: str) -> str:
    """`vld1eq.64` -> `vld1`, without mangling `vmls`."""
    base = mnemonic.split(".")[0]
    if base in _V_STEMS:
        return base
    for cc in _COND_SUFFIXES:
        if base.endswith(cc) and base[: -len(cc)] in _V_STEMS:
            return base[: -len(cc)]
    return base


def _reg_class(op):
    """('s'|'d'|'q'|'c'|None, index) for a register operand."""
    if op.type != arm.ARM_OP_REG:
        return None, None
    r = op.reg
    if r in _SREG:
        return "s", _SREG[r]
    if r in _DREG:
        return "d", _DREG[r]
    if r in _QREG:
        return "q", _QREG[r]
    if r in _REG:
        return "c", _REG[r]
    return None, None


def _is_vector(instruction) -> bool:
    """True for the NEON forms rather than scalar VFP.

    Q registers are always vector. D registers are vector too unless the
    datatype is f64 or absent -- `vmul.f32 d0, d1, d2` operates on two lanes,
    while `vmul.f64 d0, d1, d2` is one scalar double.
    """
    classes = {_reg_class(o)[0] for o in instruction.operands}
    if "q" in classes:
        return True
    if "d" not in classes:
        return False
    dtypes = _dtypes(instruction.mnemonic)
    return bool(dtypes) and "f64" not in dtypes


def _dtypes(mnemonic: str) -> list[str]:
    return mnemonic.split(".")[1:]


def _scalar_shape(instruction, dtypes):
    """Scalar VFP or not, and at what precision.

    ARM spells single-precision scalar operations on S registers and
    double-precision ones on D registers. The same `.f32` on a D or Q register
    is the NEON vector form operating on two lanes, which this does not claim.
    """
    if _is_vector(instruction):
        return None
    classes = {_reg_class(o)[0] for o in instruction.operands if o.type == arm.ARM_OP_REG}
    if "f64" in dtypes:
        return "d" if classes <= {"d", "c"} else None
    if "f32" in dtypes:
        return "s" if classes <= {"s", "c"} else None
    return None


_VFP_ARITH = {
    "vadd": "VADD", "vsub": "VSUB", "vmul": "VMUL", "vnmul": "VNMUL",
    "vdiv": "VDIV", "vmla": "VMLA", "vmls": "VMLS",
    "vnmla": "VNMLA", "vnmls": "VNMLS",
    "vfma": "VFMA", "vfms": "VFMS", "vfnma": "VFNMA", "vfnms": "VFNMS",
}
_VFP_UNARY = {"vneg": "VNEG", "vabs": "VABS", "vsqrt": "VSQRT"}


def _lower_vfp(ir: Record, instruction, thumb: bool):
    stem = _v_stem(instruction.mnemonic)
    dtypes = _dtypes(instruction.mnemonic)
    ops = instruction.operands
    n = len(ops)

    def fp_reg(op, want):
        kind, idx = _reg_class(op)
        return idx if kind == want else None

    # ---- loads and stores ------------------------------------------------
    if stem in ("vldr", "vstr") and n == 2 and ops[1].type == arm.ARM_OP_MEM:
        kind, idx = _reg_class(ops[0])
        if kind not in ("s", "d"):
            return None
        ir.op = OP["VLDR" if stem == "vldr" else "VSTR"]
        ir.extra = FP_DOUBLE if kind == "d" else 0
        ir.rd = idx
        m = ops[1].mem
        ir.rn = _REG.get(m.base, NO_REG)
        if ir.rn == NO_REG or m.index:
            return None
        disp = m.disp
        if disp < 0:
            ir.flags |= IF_SUBTRACT
            disp = -disp
        ir.imm = disp
        ir.flags |= IF_PREINDEX
        if ir.rn == 15:
            base = _pc_value(instruction.address, thumb, True)
            ir.imm = ((base - ir.imm) if (ir.flags & IF_SUBTRACT) else
                      (base + ir.imm)) & 0xFFFFFFFF
            ir.flags |= IF_ABSOLUTE
            ir.flags &= ~IF_SUBTRACT
        return ir

    # ---- register lists ---------------------------------------------------
    # The `f...x` names are the deprecated forms of the same four transfers:
    # the same registers move, and the base steps one word further over a slot
    # the format reserves. An app whose compiler wrote them has an fstmdbx in
    # every function's prologue and an fldmiax in every epilogue, which are
    # then most of what it has unlowered, and the first it meets is the one
    # it stops on.
    if stem in ("vpush", "vpop", "vldmia", "vldmdb", "vstmia", "vstmdb", "vldm",
                "vstm", "fldmiax", "fldmdbx", "fstmiax", "fstmdbx"):
        reg_ops = ops if stem in ("vpush", "vpop") else ops[1:]
        if not reg_ops:
            return None
        kinds = {_reg_class(o)[0] for o in reg_ops}
        if kinds not in ({"s"}, {"d"}):
            return None
        double = kinds == {"d"}
        indices = [_reg_class(o)[1] for o in reg_ops]
        if indices != list(range(indices[0], indices[0] + len(indices))):
            return None  # VFP lists are always contiguous; bail if not
        load = stem in ("vpop", "vldmia", "vldmdb", "vldm", "fldmiax", "fldmdbx")
        ir.op = OP["VLDM" if load else "VSTM"]
        ir.extra = (FP_DOUBLE if double else 0)
        if stem in ("fldmiax", "fldmdbx", "fstmiax", "fstmdbx"):
            ir.extra |= FP_EXTRA_WORD
        ir.imm = indices[0]
        ir.shift_amt = len(indices)
        if stem in ("vpush", "vpop"):
            ir.rn = 13
            ir.flags |= IF_WRITEBACK
            if stem == "vpush":
                ir.flags |= IF_SUBTRACT  # decrement-before
        else:
            ir.rn = _REG.get(ops[0].reg, NO_REG)
            if ir.rn == NO_REG:
                return None
            if instruction.writeback:
                ir.flags |= IF_WRITEBACK
            # Decrement-before: the base moves down first, so the lowest
            # register lands at the lowest address of the new block.
            if stem in ("vstmdb", "vldmdb", "fstmdbx", "fldmdbx"):
                ir.flags |= IF_SUBTRACT
        return ir

    # ---- moves ------------------------------------------------------------
    if stem == "vmov":
        classes = [_reg_class(o) for o in ops]
        # two cores <-> two consecutive singles
        if n == 4 and [c[0] for c in classes] == ["s", "s", "c", "c"]:
            if classes[1][1] != classes[0][1] + 1:
                return None
            ir.op = OP["VMOV_CORES_TO_SS"]
            ir.rd, ir.rn, ir.rm = classes[0][1], classes[2][1], classes[3][1]
            return ir
        if n == 4 and [c[0] for c in classes] == ["c", "c", "s", "s"]:
            if classes[3][1] != classes[2][1] + 1:
                return None
            ir.op = OP["VMOV_SS_TO_CORES"]
            ir.rd, ir.rs, ir.rm = classes[0][1], classes[1][1], classes[2][1]
            return ir
        # core <- single / single <- core
        if n == 2 and classes[0][0] == "c" and classes[1][0] == "s":
            ir.op = OP["VMOV_S_TO_CORE"]
            ir.rd, ir.rm = classes[0][1], classes[1][1]
            return ir
        if n == 2 and classes[0][0] == "s" and classes[1][0] == "c":
            ir.op = OP["VMOV_CORE_TO_S"]
            ir.rd, ir.rm = classes[0][1], classes[1][1]
            return ir
        # two cores <-> double
        if n == 3 and classes[0][0] == "c" and classes[1][0] == "c" and classes[2][0] == "d":
            ir.op = OP["VMOV_D_TO_CORES"]
            ir.rd, ir.rs, ir.rm = classes[0][1], classes[1][1], classes[2][1]
            return ir
        if n == 3 and classes[0][0] == "d" and classes[1][0] == "c" and classes[2][0] == "c":
            ir.op = OP["VMOV_CORES_TO_D"]
            ir.rd, ir.rn, ir.rm = classes[0][1], classes[1][1], classes[2][1]
            return ir
        # fp <- fp, scalar only
        if n == 2 and classes[0][0] == classes[1][0] and classes[0][0] in ("s", "d"):
            if classes[0][0] == "d" and "f64" not in dtypes and dtypes:
                return None  # `.f32`/`.i32` on D registers is the vector form
            ir.op = OP["VMOV_REG"]
            ir.extra = FP_DOUBLE if classes[0][0] == "d" else 0
            ir.rd, ir.rm = classes[0][1], classes[1][1]
            return ir
        # fp <- immediate
        if n == 2 and ops[1].type == arm.ARM_OP_FP and classes[0][0] in ("s", "d"):
            double = "f64" in dtypes
            if classes[0][0] == "d" and not double:
                return None  # vector immediate
            ir.op = OP["VMOV_IMM"]
            ir.extra = FP_DOUBLE if double else 0
            ir.rd = classes[0][1]
            if double:
                # The VFP 8-bit immediate expands into the top of the double;
                # its low 32 bits are always zero, so only the high word needs
                # carrying and it fits in `imm`.
                lo, hi = struct.unpack("<2I", struct.pack("<d", ops[1].fp))
                if lo != 0:
                    return None
                ir.imm = hi
            else:
                ir.imm = struct.unpack("<I", struct.pack("<f", ops[1].fp))[0]
            return ir
        return None

    # ---- comparisons ------------------------------------------------------
    if stem in ("vcmp", "vcmpe"):
        shape = _scalar_shape(instruction, dtypes)
        if shape is None or n != 2:
            return None
        ir.op = OP["VCMP"]
        ir.extra = (FP_DOUBLE if shape == "d" else 0)
        if stem == "vcmpe":
            ir.extra |= FP_CMP_SIGNAL
        ir.rn = _reg_class(ops[0])[1]
        if ops[1].type == arm.ARM_OP_REG:
            ir.rm = _reg_class(ops[1])[1]
        else:
            ir.extra |= FP_CMP_ZERO
        return ir

    # `vmrs apsr_nzcv, fpscr` moves four condition flags; `vmrs r0, fpscr`
    # hands over the whole register, and is the opening of the read-modify-
    # write that turns VFP's short vectors on. See the C++ lowering.
    #
    # Any other register -- FPSID, MVFR0, MVFR1, FPEXC -- is one user code may
    # not read: an iPhone 5 raises SIGILL for each. No record of the floating
    # point's is that, so the instruction is not taken, as no MRC but the
    # thread registers' is; read as `vmrs apsr_nzcv, fpscr` it wrote the flags
    # and went on. See the Rust's vfp::names_a_register_user_code_may_not_read.
    if stem == "vmrs":
        if n == 2 and not (ops[1].type == arm.ARM_OP_REG and ops[1].reg == arm.ARM_REG_FPSCR):
            out = Record(op=OP["UNSUPPORTED"], size=instruction.size, imm=instruction.id)
            out.flags = ir.flags & IF_THUMB
            return out
        if (n == 2 and _reg_class(ops[0])[0] == "c"
                and ops[1].type == arm.ARM_OP_REG
                and ops[1].reg == arm.ARM_REG_FPSCR):
            ir.op = OP["VMRS_CORE"]
            ir.rd = _reg_class(ops[0])[1]
            return ir
        ir.op = OP["VMRS"]
        return ir

    if stem == "vmsr":
        if (n == 2 and ops[0].type == arm.ARM_OP_REG
                and ops[0].reg == arm.ARM_REG_FPSCR
                and _reg_class(ops[1])[0] == "c"):
            ir.op = OP["VMSR"]
            ir.rm = _reg_class(ops[1])[1]
            return ir
        return None

    # ---- conversions ------------------------------------------------------
    # vcvtr is the float-to-integer one that rounds by FPSCR.
    if stem in ("vcvt", "vcvtr") and len(dtypes) == 2 and n == 2:
        dst, src = _FPK.get(dtypes[0]), _FPK.get(dtypes[1])
        if dst is None or src is None:
            return None
        dk, di = _reg_class(ops[0])
        sk, si = _reg_class(ops[1])
        if dk not in ("s", "d") or sk not in ("s", "d"):
            return None
        # Scalar conversions name the 32-bit side with an S register; the same
        # mnemonic on two D registers is the two-lane NEON form.
        want_d_dst = dst == FPK_F64
        want_d_src = src == FPK_F64
        if (dk == "d") != want_d_dst or (sk == "d") != want_d_src:
            return None
        by_fpscr = stem == "vcvtr"
        if by_fpscr and (dst not in (FPK_S32, FPK_U32) or src not in (FPK_F32, FPK_F64)):
            return None
        ir.op = OP["VCVT"]
        ir.extra = (dst << 4) | (src << 1) | (FP_CVT_FPSCR_ROUND if by_fpscr else 0)
        ir.rd, ir.rm = di, si
        return ir

    # ---- a single and a half in one half of a single: `vcvtb.f16.f32 s0, s2`
    # narrows s2 into the bottom half of s0 and keeps the top, and
    # `vcvtt.f32.f16 s0, s2` widens the top half of s2. `imm` 0 widens and 1
    # narrows, as VN_CVT_F16's; `extra` bit 1 is the top half.
    if stem in ("vcvtb", "vcvtt") and len(dtypes) == 2 and n == 2 and set(dtypes) == {"f32", "f16"}:
        dk, di = _reg_class(ops[0])
        sk, si = _reg_class(ops[1])
        if dk != "s" or sk != "s":
            return None
        ir.op = OP["VCVT_F16"]
        ir.imm = 0 if dtypes[0] == "f32" else 1
        ir.extra = VCVT_F16_TOP if stem == "vcvtt" else 0
        ir.rd, ir.rm = di, si
        return ir

    # ---- to and from fixed point, on one register. The third operand is the
    # fraction bits. Scalar where both operands are S registers, or both are D
    # and the float side is a double: two D registers with f32 lanes are the
    # vector form, lowered with NEON.
    # A halfword's fraction bits are 0 to 16 and a word's 1 to 32.
    if stem == "vcvt" and len(dtypes) == 2 and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        halfword = any(t in _FPK_HALFWORD for t in dtypes)
        dst, src = (_FPK_HALFWORD.get(t, _FPK.get(t)) for t in dtypes)
        if dst is None or src is None:
            return None
        fdst, fsrc = dst in (FPK_F32, FPK_F64), src in (FPK_F32, FPK_F64)
        if fdst == fsrc:
            return None
        dbl = FPK_F64 in (dst, src)
        dk, di = _reg_class(ops[0])
        sk, si = _reg_class(ops[1])
        if dk != ("d" if dbl else "s") or sk != dk:
            return None
        if not (0 <= ops[2].imm <= 16 if halfword else 1 <= ops[2].imm <= 32):
            return None
        ir.op = OP["VCVT_FIX"]
        ir.extra = (dst << 4) | (src << 1) | (FP_DOUBLE if dbl else 0) | (FP_FIX_HALFWORD if halfword else 0)
        ir.rd, ir.rm = di, si
        ir.imm = ops[2].imm
        return ir

    # ---- arithmetic -------------------------------------------------------
    if stem in _VFP_ARITH and n == 3:
        shape = _scalar_shape(instruction, dtypes)
        if shape is None:
            return None
        ir.op = OP[_VFP_ARITH[stem]]
        ir.extra = FP_DOUBLE if shape == "d" else 0
        ir.rd = _reg_class(ops[0])[1]
        ir.rn = _reg_class(ops[1])[1]
        ir.rm = _reg_class(ops[2])[1]
        return ir

    if stem in _VFP_UNARY and n == 2:
        shape = _scalar_shape(instruction, dtypes)
        if shape is None:
            return None
        ir.op = OP[_VFP_UNARY[stem]]
        ir.extra = FP_DOUBLE if shape == "d" else 0
        ir.rd = _reg_class(ops[0])[1]
        ir.rm = _reg_class(ops[1])[1]
        return ir

    return None


# ------------------------------------------------------------------ NEON

_NEON_ARITH = {
    "vadd": "VN_ADD", "vsub": "VN_SUB", "vmul": "VN_MUL", "vmla": "VN_MLA",
    "vmls": "VN_MLS", "vand": "VN_AND", "vorr": "VN_ORR", "veor": "VN_EOR",
    "vbic": "VN_BIC", "vmin": "VN_MIN", "vmax": "VN_MAX", "vrhadd": "VN_RHADD",
    "vaddl": "VN_ADDL",
    # VFPv4's fused pair, and the reason an armv7s slice is not just a faster
    # armv7 one: neither has an armv7 encoding at all, so no app that predates
    # the iPhone 5 can contain one and nothing under apps/ does. What does
    # contain them is any armv7s build that reaches for NEON by name --
    # `clang -arch armv7s` turns vfmaq_f32, vfma_f32 and vfmsq_f32 into
    # `vfma.f32 q8, q10, q9` and its D-register and vfms siblings, which is
    # measured rather than assumed; the contraction flags were tried too and
    # this clang does not fuse an auto-vectorised `d[i] += x[i] * y[i]` into
    # one. Without these two entries every such instruction becomes NEON_TODO
    # and the guest stops on "SIMD not lowered" the first time it reaches one.
    # The scalar S and D forms are VFP and are lowered by _lower_vfp above;
    # only the vector forms arrive here, and `vfma.f64 d0, d1, d2` is a scalar
    # double while `vfma.f32 d12, d13, d14` is two lanes -- the datatype is the
    # only thing that separates them.
    "vfma": "VN_FMA", "vfms": "VN_FMS",
}
_NEON_UNARY = {"vneg": "VN_NEG", "vabs": "VN_ABS", "vclz": "VN_CLZ", "vcls": "VN_CLS",
               "vcnt": "VN_CNT", "vqabs": "VN_QABS", "vqneg": "VN_QNEG"}
# Saturating add and subtract, which clamp where the plain forms wrap.
_NEON_QARITH = {"vqadd": "VN_QADD", "vqsub": "VN_QSUB"}
# Widening multiply. The result lanes are twice the inputs', so these cannot
# share the element-wise arm above however alike they read.
_NEON_MULL = {"vmull": "VN_MULL", "vmlal": "VN_MLAL", "vmlsl": "VN_MLSL"}
# The memory forms, by how many registers one structure spans.
_NEON_MEMORY = {"vld1": 1, "vst1": 1, "vld2": 2, "vst2": 2,
             "vld3": 3, "vst3": 3, "vld4": 4, "vst4": 4}
_NEON_CMP = {"vceq": NCMP_EQ, "vcge": NCMP_GE, "vcgt": NCMP_GT,
             "vcle": NCMP_LE, "vclt": NCMP_LT, "vacge": NCMP_ACGE, "vacgt": NCMP_ACGT}
# Estimate then refine. Unity's Vector3.Normalize is one vrsqrte and two of
# these steps, and the two are useless apart.
_NEON_STEP = {"vrecpe": "VN_RECPE", "vrsqrte": "VN_RSQRTE",
              "vrecps": "VN_RECPS", "vrsqrts": "VN_RSQRTS"}


def _vec_operand(op):
    """(d-register index, is_quad) for a NEON register operand."""
    kind, idx = _reg_class(op)
    if kind == "d":
        return idx, False
    if kind == "q":
        return idx * 2, True
    return None, False


def _lower_neon(ir: Record, instruction, thumb: bool):
    stem = _v_stem(instruction.mnemonic)
    dtypes = _dtypes(instruction.mnemonic)
    ops = instruction.operands
    n = len(ops)
    dt = dtypes[0] if dtypes else ""

    # ---- element-wise arithmetic and logic
    if stem in _NEON_ARITH and n == 3:
        rd, q0 = _vec_operand(ops[0])
        rn, _ = _vec_operand(ops[1])
        rm, _ = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None:
            return None
        # The logical ops carry no datatype; they are pure bit operations.
        if stem in ("vand", "vorr", "veor", "vbic"):
            size, kind = 2, NK_INT
        else:
            if dt not in _NDT:
                return None
            size, kind = _NDT[dt]
        ir.op = OP[_NEON_ARITH[stem]]
        ir.extra = _neon_extra(q0, size, kind)
        # A trailing lane subscript makes this the by-scalar form. Capstone
        # reports only the base register, so the subscript comes from op_str.
        lane = re.search(r"\[(\d+)\]\s*$", instruction.op_str)
        if lane:
            if stem not in ("vmul", "vmla", "vmls"):
                return None
            ir.extra |= NEON_BYLANE
            ir.imm = int(lane.group(1))
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- bitwise or/clear against an immediate. The register forms carry no
    # datatype and take three operands; these carry one and take two, because
    # the immediate is a single lane repeated. `vorr.i32 q9, #0x3f000000` is
    # how a guest forces an exponent while keeping a mantissa, so a
    # lowering that dropped the existing bits would round every value to a
    # power of two.
    if stem in ("vorr", "vbic") and n == 2 and ops[1].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        if rd is None or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        # Only the 16- and 32-bit element sizes have an immediate encoding.
        if size not in (1, 2):
            return None
        ir.op = OP["VN_ORR_IMM" if stem == "vorr" else "VN_BIC_IMM"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd = rd
        ir.imm = ops[1].imm & 0xFFFFFFFF
        return ir

    # ---- saturating add and subtract. `vqsub.u8` clamps at zero rather than
    # wrapping, and Unity's per-pixel blend leans on exactly that: read as the
    # plain subtract, a channel that goes one under black comes back as 255.
    if stem in _NEON_QARITH and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        if dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        # Saturation has a direction, and `.i8` does not name one.
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        ir.op = OP[_NEON_QARITH[stem]]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- test bits: a lane with any bit in common comes back all-ones, which
    # makes this a comparison in everything but name and the vbsl that follows
    # read it as one.
    if stem == "vtst" and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        if dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size == 3:
            return None  # VTST has no 64-bit element size
        ir.op = OP["VN_TST"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- widening multiply, and the two forms that accumulate into the wide
    # destination. `vmull.s16 q14, d22, d0[0]` is the shape a
    # hand-written IDCT is built from: sixteen-bit inputs, a thirty-two-bit
    # product, and a coefficient broadcast from one lane. Reading it as the
    # element-wise multiply would keep only the low half of every product,
    # which is the transform's precision thrown away.
    if stem in _NEON_MULL and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None:
            return None
        # Wide destination, narrow sources: any other shape is a different
        # instruction wearing the same name.
        if not dq or nq or mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size == 3:
            return None  # nothing wider than a 64-bit lane to widen into
        # `.p8` multiplies without carries and is a different operation
        # entirely; _NDT has no entry for it, so it never arrives here.
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        ir.op = OP[_NEON_MULL[stem]]
        ir.extra = _neon_extra(True, size, kind)  # the *narrow* size
        lane = re.search(r"\[(\d+)\]\s*$", instruction.op_str)
        if lane:
            idx = int(lane.group(1))
            if idx >= 8 >> size:
                return None
            ir.extra |= NEON_BYLANE
            ir.imm = idx
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    if stem in _NEON_UNARY and n == 2:
        rd, q0 = _vec_operand(ops[0])
        rm, _ = _vec_operand(ops[1])
        if rd is None or rm is None or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        ir.op = OP[_NEON_UNARY[stem]]
        ir.extra = _neon_extra(q0, size, kind)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- pairwise add: the two sources supply the two halves of the result,
    # so this is a horizontal reduction and not an element-wise op at all.
    # Unity's dot product is two of these back to back.
    if stem == "vpadd" and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dt not in _NDT:
            return None
        if dq or nq or mq:
            return None  # VPADD has no quadword form
        size, kind = _NDT[dt]
        if size == 3:
            return None  # and no 64-bit lanes: there is nothing to pair
        ir.op = OP["VN_PADD"]
        ir.extra = _neon_extra(False, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- comparisons. The result is a mask of all-ones lanes, which is what
    # makes vbsl the natural next instruction and why these arrive in pairs.
    if stem in _NEON_CMP and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        if rd is None or rn is None or dq != nq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        pred = _NEON_CMP[stem]
        # An ordered comparison needs to know how to read its operands, and
        # `.i32` does not say. Equality is the only one that can do without.
        if pred != NCMP_EQ and kind == NK_INT:
            return None
        # The absolute ones are of singles, and of two registers.
        if pred in (NCMP_ACGE, NCMP_ACGT) and (kind != NK_FLOAT or ops[2].type != arm.ARM_OP_REG):
            return None
        if ops[2].type == arm.ARM_OP_IMM:
            # Only #0 is encodable, and reading a nonzero one as zero would be
            # silent.
            if ops[2].imm != 0:
                return None
            # Ordering a value against zero says nothing unless it can be
            # negative, and ARM encodes no unsigned form for that reason.
            if pred != NCMP_EQ and kind == NK_UNSIGNED:
                return None
            rm = NO_REG
        else:
            rm, mq = _vec_operand(ops[2])
            if rm is None or mq != dq:
                return None
            # vcle and vclt against a register are assembler sugar that swaps
            # the operands into vcge/vcgt, so an encoding for them cannot
            # exist; seeing one means the decode is wrong.
            if pred in (NCMP_LE, NCMP_LT):
                return None
        ir.op = OP["VN_CMP"]
        ir.extra = _neon_extra(dq, size, kind) | (pred << NEON_CMP_SHIFT)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- bitwise select. The destination arrives holding the mask and leaves
    # holding the result, so it is a source as much as the other two.
    if stem == "vbsl" and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        ir.op = OP["VN_BSL"]
        ir.extra = _neon_extra(dq, 3, NK_INT)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- reciprocal and reciprocal-square-root. The two estimates have a
    # form of unsigned words too, `vrecpe.u32 q0, q1`: fixed point with the
    # point above the top bit, the same table looked up by its top nine bits.
    if stem in _NEON_STEP and (dt == "f32" or (dt == "u32" and stem in ("vrecpe", "vrsqrte"))):
        want = 3 if stem in ("vrecps", "vrsqrts") else 2
        if n != want:
            return None
        rd, dq = _vec_operand(ops[0])
        if rd is None:
            return None
        srcs = []
        for o in ops[1:]:
            r, q = _vec_operand(o)
            if r is None or q != dq:
                return None
            srcs.append(r)
        ir.op = OP[_NEON_STEP[stem]]
        ir.extra = _neon_extra(dq, 2, NK_UNSIGNED if dt == "u32" else NK_FLOAT)
        ir.rd = rd
        if want == 3:
            ir.rn, ir.rm = srcs
        else:
            ir.rm = srcs[0]
        return ir

    # ---- extract. `vext.32 q1, q11, q13, #1` is a window sliding across the
    # two sources end to end, and the immediate counts *elements of the
    # datatype the assembler happened to spell* -- the encoded field is bytes.
    # Taking the printed number for the byte offset rotates a matrix row by a
    # quarter of the distance it should.
    if stem == "vext" and n == 4 and ops[3].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None:
            return None
        if dq != nq or dq != mq or dt not in _NDT:
            return None
        size, _ = _NDT[dt]
        offset = ops[3].imm << size
        if not 0 <= offset < (16 if dq else 8):
            return None
        ir.op = OP["VN_EXT"]
        ir.extra = _neon_extra(dq, 0, NK_INT)  # byte granular, whatever it said
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        ir.imm = offset
        return ir

    # ---- reverse within a container. The container is in the mnemonic and the
    # element size in the datatype, and only their ratio matters.
    if stem in ("vrev16", "vrev32", "vrev64") and n == 2:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        container = {"vrev16": 1, "vrev32": 2, "vrev64": 3}[stem]
        if size >= container:
            return None  # a container has to hold more than one element
        ir.op = OP["VN_REV"]
        ir.extra = _neon_extra(dq, size, kind) | (container << NEON_REV_SHIFT)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- narrowing move, the truncating sibling of vqmovn
    if stem == "vmovn" and n == 2:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq or not mq or dt not in _NDT:
            return None
        src_size, _ = _NDT[dt]
        if src_size == 0:
            return None  # nothing narrower than a byte
        ir.op = OP["VN_MOVN"]
        ir.extra = _neon_extra(False, src_size - 1, NK_INT)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- bitwise not, which the assembler spells the same way whether the
    # source is a register or a literal. The literal form inverts what the
    # encoding expands to, and capstone prints the value *before* that
    # inversion, so lowering it as a plain vmov loads the complement of what
    # the guest asked for.
    if stem == "vmvn" and n == 2:
        rd, q0 = _vec_operand(ops[0])
        if rd is None:
            return None
        if ops[1].type == arm.ARM_OP_IMM:
            if dt not in _NDT:
                return None
            size, kind = _NDT[dt]
            ir.op = OP["VN_MOVI"]
            ir.extra = _neon_extra(q0, size, kind)
            ir.rd = rd
            ir.imm = ~ops[1].imm & 0xFFFFFFFF
            return ir
        rm, mq = _vec_operand(ops[1])
        if rm is None or mq != q0:
            return None
        ir.op = OP["VN_MVN"]
        ir.extra = _neon_extra(q0, 3, NK_INT)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- moves
    # One lane out to a core register. The 8- and 16-bit forms say in their
    # datatype whether the lane is sign- or zero-extended on the way; the
    # 32-bit form fills the register and says nothing.
    if stem == "vmov" and n == 2 and _reg_class(ops[0])[0] == "c":
        src_kind, src_idx = _reg_class(ops[1])
        m = re.search(r"\[(\d+)\]\s*$", instruction.op_str)
        if src_kind != "d" or not m or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size == 3:
            return None  # a 64-bit lane does not fit a core register
        lane = int(m.group(1))
        # A lane past the end of the register would read the neighbouring one,
        # which is a plausible number rather than a fault.
        if lane >= 8 >> size:
            return None
        ir.op = OP["VN_TO_CORE"]
        ir.extra = _neon_extra(False, size, kind)
        ir.rd, ir.rm = _reg_class(ops[0])[1], src_idx
        ir.imm = lane
        return ir

    # A core register into one lane, the mirror of the above. The lane
    # subscript is on the first operand here rather than the last, so the
    # trailing-bracket search that finds the other direction's never matched
    # and the instruction fell through to the vector form, which cannot take a
    # core register as its source -- so it lowered to nothing at all. FMOD's
    # software mixer opens with `vmov.32 d0[0], r4; vmov.32 d0[1], r5`, and
    # stopped the guest thread there the moment a guest actually mixed a sound.
    if stem == "vmov" and n == 2 and _reg_class(ops[1])[0] == "c":
        dst_kind, dst_idx = _reg_class(ops[0])
        m = re.match(r"\s*d\d+\[(\d+)\]", instruction.op_str)
        if dst_kind != "d" or not m or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size == 3:
            return None  # a core register cannot fill a 64-bit lane
        lane = int(m.group(1))
        if lane >= 8 >> size:
            return None
        ir.op = OP["VN_FROM_CORE"]
        ir.extra = _neon_extra(False, size, kind)
        ir.rd, ir.rm = dst_idx, _reg_class(ops[1])[1]
        ir.imm = lane
        return ir

    if stem == "vmov" and n == 2:
        rd, q0 = _vec_operand(ops[0])
        if rd is None:
            return None
        if ops[1].type == arm.ARM_OP_FP:
            if dt != "f32":
                return None
            ir.op = OP["VN_MOVI"]
            ir.extra = _neon_extra(q0, 2, NK_FLOAT)
            ir.rd = rd
            ir.imm = struct.unpack("<I", struct.pack("<f", ops[1].fp))[0]
            return ir
        if ops[1].type == arm.ARM_OP_IMM:
            if dt not in _NDT:
                return None
            size, kind = _NDT[dt]
            ir.op = OP["VN_MOVI"]
            ir.extra = _neon_extra(q0, size, kind)
            ir.rd = rd
            ir.imm = ops[1].imm & 0xFFFFFFFF
            return ir
        rm, _ = _vec_operand(ops[1])
        if rm is None:
            return None
        ir.op = OP["VN_MOV"]
        ir.extra = _neon_extra(q0, 3, NK_INT)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- saturating rounding shift right, narrowing. The last instruction of
    # every butterfly in an IDCT: a 32-bit accumulator rounded down
    # to 16 bits and clamped there. Truncating instead loses half a bit on
    # every one of the sixty-four coefficients, and not clamping turns an
    # overshoot into a sign flip -- a bright pixel that comes back black.
    # vqshrn and vqshrun are the same with the rounding left out.
    if (stem in ("vqrshrn", "vqrshrun", "vqshrn", "vqshrun") and n == 3
            and ops[2].type == arm.ARM_OP_IMM):
        unsigned_out = stem in ("vqrshrun", "vqshrun")
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq or not mq or dt not in _NDT:
            return None  # narrowing only: D destination, Q source
        src_size, src_kind = _NDT[dt]
        if src_size == 0:
            return None  # nothing narrower than a byte
        if src_kind not in (NK_SIGNED, NK_UNSIGNED):
            return None  # the clamp needs to know which end it is at
        if unsigned_out and src_kind != NK_SIGNED:
            return None  # the whole point is a signed source
        # The shift is at most the *destination* width; a wider one has no
        # encoding, so seeing it means the decode is wrong.
        if not 1 <= ops[2].imm <= (4 << src_size):
            return None
        ir.op = OP["VN_QRSHRN" if stem in ("vqrshrn", "vqrshrun") else "VN_QSHRN"]
        # `extra` carries the *destination* lane size, as VN_QMOVN's does.
        ir.extra = _neon_extra(False, src_size - 1, NK_INT)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        # VN_QMOVN keeps this triple in `imm`; here the shift is already
        # there, so it moves to the field next to it.
        ir.shift_amt = (2 if unsigned_out
                        else 1 if src_kind == NK_UNSIGNED else 0)
        return ir

    # ---- shift right by an immediate, keeping the width. The truncating
    # sibling of vrshr below: `vshr.s32 q8, q8, #0x1f` is a sign mask, and one
    # extra rounding bit would make it 0 or 1 instead of 0 or -1.
    if stem == "vshr" and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None  # which bits fill the top depends on it
        if not 1 <= ops[2].imm <= (8 << size):
            return None
        ir.op = OP["VN_SHR"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- rounding shift right, and its narrowing form. The movie decoder's
    # inverse transform ends every row with one of these.
    if stem in ("vrshr", "vrshrn") and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if stem == "vrshrn":
            if dq or not mq or size == 0:
                return None  # narrowing: D destination, Q source
            ir.op = OP["VN_RSHRN"]
            ir.extra = _neon_extra(False, size - 1, kind)
        else:
            if dq != mq:
                return None
            ir.op = OP["VN_RSHR"]
            ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- exchange. No datatype and no lanes: the whole register trades
    # places with the whole other one. A movie decoder can end its 8x8
    # transpose with four of these, and without it the decode thread stops
    # there -- leaving the threads waiting on it asleep for good, no music and
    # no video, and the frame loop spinning until it hits the step limit,
    # with the transposes around it lowered and only the swap not.
    if stem == "vswp" and n == 2:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq:
            return None
        ir.op = OP["VN_SWP"]
        # Only the width is meaningful; the lane size is along for the ride.
        ir.extra = _neon_extra(dq, 3, 0)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- lane permutations of a pair. Both registers are read and both are
    # written, which is why none of them has a separate destination.
    if stem in ("vuzp", "vzip", "vtrn") and n == 2:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size == 3:
            return None  # nothing to permute when a lane is the whole register
        # `vzip.32 d0, d1` and `vuzp.32 d0, d1` would each be a two-element
        # shuffle of a two-element pair, i.e. vtrn, and ARM leaves them
        # undefined rather than pick one.
        if not dq and size == 2 and stem in ("vuzp", "vzip"):
            return None
        ir.op = OP[{"vuzp": "VN_UZP", "vzip": "VN_ZIP", "vtrn": "VN_TRN"}[stem]]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- widening add: the second source is half as wide as the result.
    if stem == "vaddw" and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None:
            return None
        if not dq or not nq or mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]  # the *narrow* datatype
        ir.op = OP["VN_ADDW"]
        ir.extra = _neon_extra(True, size + 1, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- saturating narrow. `vqmovun.s16 d16, q8` takes eight signed 16-bit
    # lanes and writes eight unsigned bytes, clamping each. The movie decoder's
    # motion compensation ends every block with one.
    if stem in ("vqmovn", "vqmovun") and n == 2:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq or not mq:
            return None  # narrowing only: D destination, Q source
        if dt not in _NDT:
            return None
        src_size, src_kind = _NDT[dt]
        if src_size == 0:
            return None  # nothing narrower than a byte
        # `extra` carries the *destination* lane size, which is half the source.
        ir.op = OP["VN_QMOVN"]
        ir.extra = _neon_extra(False, src_size - 1, NK_INT)
        ir.rd, ir.rm = rd, rm
        # 0: signed -> signed, 1: unsigned -> unsigned, 2: signed -> unsigned
        ir.imm = (2 if stem == "vqmovun"
                  else 1 if src_kind == NK_UNSIGNED else 0)
        return ir

    if stem == "vdup" and n == 2:
        rd, q0 = _vec_operand(ops[0])
        if rd is None or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        src_kind, src_idx = _reg_class(ops[1])
        if src_kind == "c":
            ir.op = OP["VN_DUP"]
            ir.extra = _neon_extra(q0, size, kind)
            ir.rd, ir.rm = rd, src_idx
            return ir
        if src_kind == "d":
            # `vdup.32 q8, d2[0]`. Capstone does not fill in neon_lane for this
            # form, so the index comes from the text it printed. CRI's ADX
            # decoder broadcasts a scale factor this way once per block, and
            # without it the audio decode thread stops dead.
            m = re.search(r"\[(\d+)\]\s*$", instruction.op_str)
            if not m:
                return None
            ir.op = OP["VN_DUP_LANE"]
            ir.extra = _neon_extra(q0, size, kind)
            ir.rd, ir.rm = rd, src_idx
            ir.imm = int(m.group(1))
            return ir
        return None

    # ---- half precision to single and back, four lanes at a time: a D
    # register of halves and a Q register of singles. The `imm` says which
    # way.
    if stem == "vcvt" and len(dtypes) == 2 and n == 2 and set(dtypes) == {"f32", "f16"}:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None:
            return None
        widen = dtypes[0] == "f32"
        if (not dq or mq) if widen else (dq or not mq):
            return None
        ir.op = OP["VN_CVT_F16"]
        ir.extra = _neon_extra(widen, 2, NK_FLOAT)
        ir.rd, ir.rm = rd, rm
        ir.imm = 0 if widen else 1
        return ir

    # ---- per-lane conversions
    if stem == "vcvt" and len(dtypes) == 2 and n == 2:
        dst, src = dtypes[0], dtypes[1]
        if {dst, src} - {"f32", "s32", "u32"}:
            return None
        rd, q0 = _vec_operand(ops[0])
        rm, _ = _vec_operand(ops[1])
        if rd is None or rm is None:
            return None
        ir.op = OP["VN_CVT"]
        kinds = {"f32": FPK_F32, "s32": FPK_S32, "u32": FPK_U32}
        # Reuse the scalar vcvt packing for the source and destination kinds,
        # with the quad bit alongside it.
        ir.extra = (NEON_QUAD if q0 else 0) | (kinds[dst] << 4) | (kinds[src] << 1)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- everything below was named by a census of every staged app rather
    # than by an app that stopped. Counting first is the point: `vshl` alone
    # is 2,760 instructions across seven binaries, and the one a guest was seen
    # to stop on -- `vshl.u32 q10, q5, q10` -- is a single member of the
    # commonest gap there was. Adding it alone would have left the other 1,750
    # for the next black screen. tools/simd_census.py makes the ranking these
    # arms were written in.

    # ---- shift left by an immediate. Spelled `.i<size>` and not `.s`/`.u`,
    # because a left shift discards the top bits whatever they meant: there is
    # no signed and unsigned version of it the way there is of vshr.
    if stem == "vshl" and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        # A shift *of* the element width has no encoding here; vshll is how
        # that is spelled, and it widens.
        if not 0 <= ops[2].imm < (8 << size):
            return None
        ir.op = OP["VN_SHL"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- shift by a per-lane amount out of a register, which is *both*
    # directions: the amount is a signed byte, and a negative one shifts
    # right. So this cannot share VN_SHR however alike the two read.
    #
    # The printed operand order is the reverse of every other three-operand
    # NEON form: ARM spells it `VSHL.<dt> Qd, Qm, Qn` so that it reads "shift
    # Qm by Qn", which puts the value second and the amounts third. Taking
    # them the usual way round shifts the amounts by the data.
    #
    # vrshl rounds what it shifts right and vqshl saturates what it shifts
    # left, and vqrshl does both; each is otherwise this.
    if stem in ("vshl", "vrshl", "vqshl", "vqrshl") and n == 3 and ops[2].type == arm.ARM_OP_REG:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        if dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None  # a right shift needs to know what fills the top
        ir.op = OP[{"vshl": "VN_SHL_REG", "vrshl": "VN_RSHL_REG", "vqshl": "VN_QSHL_REG",
                    "vqrshl": "VN_QRSHL_REG"}[stem]]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- saturating shift left by an immediate. vqshlu takes a signed
    # source to an unsigned destination, which is where its clamp is.
    if stem in ("vqshl", "vqshlu") and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        if stem == "vqshlu" and kind != NK_SIGNED:
            return None
        if not 0 <= ops[2].imm < (8 << size):
            return None
        ir.op = OP["VN_QSHL"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        ir.shift_amt = 2 if stem == "vqshlu" else 1 if kind == NK_UNSIGNED else 0
        return ir

    # ---- shift right and accumulate. The destination arrives holding the
    # running sum, so it is a source too -- lowering it as a plain shift into
    # rd throws away every term but the last.
    # vrsra rounds the shift.
    if stem in ("vsra", "vrsra") and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        if not 1 <= ops[2].imm <= (8 << size):
            return None
        ir.op = OP["VN_RSRA" if stem == "vrsra" else "VN_SRA"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- narrowing shift right, truncating where vrshrn rounds. Only the low
    # half of each shifted lane is kept and the shift is at most the
    # destination's width, so no bit an arithmetic shift would have filled
    # differently ever reaches the result -- which is why the datatype is
    # `.i<size>` and says nothing about signedness.
    if stem == "vshrn" and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq or not mq or dt not in _NDT:
            return None  # narrowing only: D destination, Q source
        src_size, _kind = _NDT[dt]
        if src_size == 0:
            return None  # nothing narrower than a byte
        if not 1 <= ops[2].imm <= (4 << src_size):
            return None  # at most the destination's width
        ir.op = OP["VN_SHRN"]
        # `extra` carries the *destination* lane size, as VN_RSHRN's does.
        ir.extra = _neon_extra(False, src_size - 1, NK_INT)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- widening shift left, and its degenerate case. `vshll.i32 q11, d19,
    # #32` shifts by the whole source width, which leaves nothing of the
    # source in the low half and so needs no signedness -- ARM gives that form
    # its own `.i` spelling and its own encoding. The `.s`/`.u` form shifts by
    # less and does extend first.
    if stem == "vshll" and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or not dq or mq or dt not in _NDT:
            return None  # widening only: Q destination, D source
        size, kind = _NDT[dt]
        if size == 3:
            return None  # nothing wider than a 64-bit lane to widen into
        width = 8 << size
        if kind == NK_INT:
            if ops[2].imm != width:
                return None
        elif kind in (NK_SIGNED, NK_UNSIGNED):
            if not 1 <= ops[2].imm < width:
                return None
        else:
            return None
        ir.op = OP["VN_SHLL"]
        ir.extra = _neon_extra(True, size, kind)  # the *narrow* size
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- widening move: every lane into twice its width. The datatype names
    # which bits fill the new top half, and it is the whole content of the
    # instruction -- read as a plain vmov it would copy eight bytes into
    # sixteen and leave the second half holding the register beside it.
    if stem == "vmovl" and n == 2:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or not dq or mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size == 3:
            return None
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        ir.op = OP["VN_MOVL"]
        ir.extra = _neon_extra(True, size, kind)  # the *narrow* size
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- widening subtract, the mirror of vaddl, and vsubw the mirror of
    # vaddw. They differ in which size `extra` carries, exactly as the two
    # additions do: the narrow one where both sources are narrow, the wide one
    # where only the second is.
    if stem in ("vsubl", "vsubw") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dt not in _NDT:
            return None
        size, kind = _NDT[dt]  # the *narrow* datatype in both spellings
        if size == 3 or kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        if not dq or mq:
            return None
        if stem == "vsubl":
            if nq:
                return None
            ir.op = OP["VN_SUBL"]
            ir.extra = _neon_extra(True, size, kind)
        else:
            if not nq:
                return None
            ir.op = OP["VN_SUBW"]
            ir.extra = _neon_extra(True, size + 1, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- add or subtract two wide vectors and keep the *high* half of each
    # result. The datatype names the source, so `vaddhn.i16` reads sixteen-bit
    # lanes and writes bytes -- the low half, which is what a narrowing move
    # would keep, is the half this deliberately throws away.
    if stem in ("vaddhn", "vsubhn", "vraddhn", "vrsubhn") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dt not in _NDT:
            return None
        if dq or not nq or not mq:
            return None  # narrowing: D destination, Q sources
        src_size, _kind = _NDT[dt]
        if src_size == 0:
            return None
        ir.op = OP["VN_ADDHN"]
        ir.extra = _neon_extra(False, src_size - 1, NK_INT)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        # bit 0 subtracts, bit 1 rounds: vraddhn and vrsubhn
        ir.imm = ((1 if stem in ("vsubhn", "vrsubhn") else 0)
                  | (2 if stem in ("vraddhn", "vrsubhn") else 0))
        return ir

    # ---- pairwise add long: adjacent lanes summed into lanes twice as wide,
    # inside the same register width. vpadal adds into what the destination
    # already holds, which makes it a source.
    if stem in ("vpaddl", "vpadal") and n == 2:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]  # the *source* size
        if size == 3:
            return None  # a pair of 64-bit lanes has nothing wider to land in
        if kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        ir.op = OP["VN_PADDL" if stem == "vpaddl" else "VN_PADAL"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        return ir

    # ---- the pairwise reductions vpadd is the addition of. Horizontal like
    # it, and D-only like it: each source supplies one half of the result.
    if stem in ("vpmax", "vpmin") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dt not in _NDT:
            return None
        if dq or nq or mq:
            return None  # there is no quadword form
        size, kind = _NDT[dt]
        if size == 3:
            return None
        if kind == NK_INT:
            return None  # an ordering needs to know how to read its operands
        ir.op = OP["VN_PMAX" if stem == "vpmax" else "VN_PMIN"]
        ir.extra = _neon_extra(False, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- absolute difference. The subtraction is done wide and the absolute
    # value taken there: `vabd.u8` of 0 and 255 is 255, which the byte-wide
    # difference cannot represent on the way.
    if stem == "vabd" and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        if dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if kind == NK_INT:
            return None  # a difference has a sign
        ir.op = OP["VN_ABD"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- the saturating doubling multiplies. The same-width ones keep the
    # high half of twice the product -- the fixed-point multiply of a Q15 or
    # Q31 codec -- and vqrdmulh rounds it; the widening ones keep all of it,
    # as vmull's do, and accumulate it as vmlal's do. Signed only.
    if stem in ("vqdmulh", "vqrdmulh") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if kind != NK_SIGNED or size not in (1, 2):
            return None
        lane = re.search(r"\[(\d+)\]\s*$", instruction.op_str)
        # the scalar is one lane of a D register; otherwise the widths agree
        if lane:
            if mq or int(lane.group(1)) >= 8 >> size:
                return None
        elif mq != dq:
            return None
        ir.op = OP["VN_QDMULH" if stem == "vqdmulh" else "VN_QRDMULH"]
        ir.extra = _neon_extra(dq, size, kind)
        if lane:
            ir.extra |= NEON_BYLANE
            ir.imm = int(lane.group(1))
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir
    if stem in ("vqdmull", "vqdmlal", "vqdmlsl") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or not dq or nq or mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if kind != NK_SIGNED or size not in (1, 2):
            return None
        ir.op = OP[{"vqdmull": "VN_QDMULL", "vqdmlal": "VN_QDMLAL", "vqdmlsl": "VN_QDMLSL"}[stem]]
        ir.extra = _neon_extra(True, size, kind)  # the *narrow* size
        lane = re.search(r"\[(\d+)\]\s*$", instruction.op_str)
        if lane:
            if int(lane.group(1)) >= 8 >> size:
                return None
            ir.extra |= NEON_BYLANE
            ir.imm = int(lane.group(1))
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- absolute difference, widened (vabdl) and accumulated, widened
    # (vabal) or not (vaba). A sum of absolute differences is how a motion
    # search scores a block.
    if stem in ("vabdl", "vabal") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or not dq or nq or mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size > 2 or kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        ir.op = OP["VN_ABDL" if stem == "vabdl" else "VN_ABAL"]
        ir.extra = _neon_extra(True, size, kind)  # the *narrow* size
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir
    if stem == "vaba" and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size > 2 or kind not in (NK_SIGNED, NK_UNSIGNED):
            return None
        ir.op = OP["VN_ABA"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- halving add and subtract. The sum or difference is formed one bit
    # wider than the lanes before it is halved, so `vhadd.u8` of 255 and 255
    # is 255 rather than 127, and the halving truncates -- vrhadd is the one
    # that rounds. The datatype says whether that extra bit is a sign, which is
    # also what `vhsub.u8` of 0 and 1 turns on: 0xff, the top bits of -1, not
    # 0x7f. A re-census after everything above was lowered found these the
    # only armv7 form still reached: `vhadd.u32 q0, q0, q3` and `vhadd.u8 d16,
    # d8, d13`, both inside tables of addresses the walk wandered into -- but
    # this is how a decoder averages two rows of pixels, and an app that does it
    # for real would stop on the first one.
    if stem in ("vhadd", "vhsub") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        if dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        if size > 2 or kind not in (NK_SIGNED, NK_UNSIGNED):
            return None  # .s/.u 8, 16 and 32 are the only encodings
        ir.op = OP["VN_HADD" if stem == "vhadd" else "VN_HSUB"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- or-not, which is vbic with the complement on the other operand.
    # Carries no datatype, like the rest of the pure bit operations.
    if stem == "vorn" and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        ir.op = OP["VN_ORN"]
        ir.extra = _neon_extra(dq, 2, NK_INT)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- bitwise insert. vbsl holds its mask in the destination; these two
    # hold it in the last operand and read the destination for the bits the
    # mask does not select, so all three registers are sources either way.
    if stem in ("vbit", "vbif") and n == 3:
        rd, dq = _vec_operand(ops[0])
        rn, nq = _vec_operand(ops[1])
        rm, mq = _vec_operand(ops[2])
        if rd is None or rn is None or rm is None or dq != nq or dq != mq:
            return None
        ir.op = OP["VN_BIT" if stem == "vbit" else "VN_BIF"]
        ir.extra = _neon_extra(dq, 3, NK_INT)
        ir.rd, ir.rn, ir.rm = rd, rn, rm
        return ir

    # ---- shift and insert. The bits the shift vacates are not zeroed: they
    # keep what the destination already held, which is the entire reason the
    # instruction exists and makes the destination a source.
    if stem in ("vsli", "vsri") and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or dq != mq or dt not in _NDT:
            return None
        size, kind = _NDT[dt]
        width = 8 << size
        # vsli shifts up from zero, vsri down from the whole width; neither
        # range includes the other's end, and an amount outside them is a
        # decode of something that is not this instruction.
        if stem == "vsli":
            if not 0 <= ops[2].imm < width:
                return None
        elif not 1 <= ops[2].imm <= width:
            return None
        ir.op = OP["VN_SLI" if stem == "vsli" else "VN_SRI"]
        ir.extra = _neon_extra(dq, size, kind)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- table lookup. Every operand between the destination and the index
    # vector is a table register: capstone prints the braces but reports the
    # registers inside them as ordinary operands, so the count is what says
    # how long the table is. An index past its end reads nothing -- vtbl
    # writes zero there and vtbx leaves the lane as it found it, and taking
    # one for the other turns a miss into a hole in whatever is being
    # permuted.
    if stem in ("vtbl", "vtbx") and n >= 3 and dt == "8":
        rd, dq = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[-1])
        if rd is None or rm is None or dq or mq:
            return None  # D registers throughout; there is no quadword form
        table = []
        for op in ops[1:-1]:
            idx, q = _vec_operand(op)
            if idx is None or q:
                return None
            table.append(idx)
        if not 1 <= len(table) <= 4:
            return None
        if table != list(range(table[0], table[0] + len(table))):
            return None  # the table is always consecutive registers
        if table[0] + len(table) > 32:
            return None
        ir.op = OP["VN_TBL" if stem == "vtbl" else "VN_TBX"]
        ir.extra = _neon_extra(False, 0, NK_INT)  # byte lanes, always
        ir.rd, ir.rm = rd, rm
        ir.imm = table[0]
        ir.shift_amt = len(table)
        return ir

    # ---- per-lane conversion to and from fixed point. The third operand is
    # how many fraction bits the integer side has, i.e. a multiply or divide
    # by a power of two folded into the conversion. Dropping it -- which is
    # what lowering this as the two-operand form would do -- scales every
    # value by 2^n, and a guest can use #4 through #16.
    if stem == "vcvt" and len(dtypes) == 2 and n == 3 and ops[2].type == arm.ARM_OP_IMM:
        dst, src = dtypes[0], dtypes[1]
        if {dst, src} - {"f32", "s32", "u32"}:
            return None
        # Exactly one side is the float: there is no fixed-to-fixed form.
        if (dst == "f32") == (src == "f32"):
            return None
        rd, q0 = _vec_operand(ops[0])
        rm, mq = _vec_operand(ops[1])
        if rd is None or rm is None or q0 != mq:
            return None
        if not 1 <= ops[2].imm <= 32:
            return None
        ir.op = OP["VN_CVT_FIX"]
        kinds = {"f32": FPK_F32, "s32": FPK_S32, "u32": FPK_U32}
        ir.extra = (NEON_QUAD if q0 else 0) | (kinds[dst] << 4) | (kinds[src] << 1)
        ir.rd, ir.rm = rd, rm
        ir.imm = ops[2].imm
        return ir

    # ---- structure loads and stores
    if stem in _NEON_MEMORY:
        if dt not in _NDT or not ops:
            return None
        size, kind = _NDT[dt]
        nstruct = _NEON_MEMORY[stem]
        load = stem.startswith("vld")
        memory_i = next((i for i, o in enumerate(ops) if o.type == arm.ARM_OP_MEM), None)
        if memory_i is None:
            return None
        regs = []
        for i in range(memory_i):
            idx, _ = _vec_operand(ops[i])
            if idx is None:
                return None
            regs.append(idx)
        if not 1 <= len(regs) <= 4:
            return None  # no encoding names more than four
        m = ops[memory_i].mem
        base = _REG.get(m.base, NO_REG)
        if base == NO_REG or m.index:
            return None
        # `m.disp` is not an offset: capstone puts the encoding's alignment
        # hint there, so `[r2:0x20]` arrives as disp=32 and adding it would
        # store a vector 32 bytes past where the guest asked.
        # `vld1.8 {d16}, [r9], r5` advances the base by a register rather than
        # by the transfer size. Capstone reports that register as a trailing
        # operand and leaves `writeback` clear, so neither is enough on its own.
        post = NO_REG
        if memory_i + 1 < n:
            if ops[memory_i + 1].type != arm.ARM_OP_REG:
                return None
            post = _REG.get(ops[memory_i + 1].reg, NO_REG)
            if post == NO_REG:
                return None
        # `vld1.32 {d20[], d21[]}, [r0]` loads *one* element and broadcasts it
        # to every lane of every listed register. Capstone prints the empty
        # brackets and reports the operands exactly as it does for the plain
        # `{d20, d21}` form, so without reading the text this lowers to a
        # sixteen-byte load -- which is how CRI's ADX decoder came to multiply
        # its samples by whatever happened to follow the scale factor in memory,
        # and why the decoded song was a waveform with full-scale spikes
        # through it.
        braces = instruction.op_str.split("}")[0] if "}" in instruction.op_str else ""
        ir.extra = _neon_extra(False, size, kind)
        ir.rn = base
        ir.rm = post
        if instruction.writeback or post != NO_REG:
            ir.flags |= IF_WRITEBACK

        lane = re.search(r"\[(\d+)\]", braces)
        # A structure's one lane per register, or its one structure broadcast:
        # the registers listed are exactly the structure's, consecutive or
        # every other one.
        if ("[]" in braces or lane) and nstruct > 1:
            dup = "[]" in braces
            if len(regs) != nstruct or (dup and not load):
                return None
            inc = regs[1] - regs[0]
            if inc not in (1, 2) or regs != [regs[0] + k * inc for k in range(nstruct)] or regs[-1] > 31:
                return None
            if lane and (size == 3 or int(lane.group(1)) >= 8 >> size):
                return None
            ir.op = OP["VN_LDN_DUP" if dup else "VN_LDN_LANE" if load else "VN_STN_LANE"]
            ir.rd = regs[0]
            ir.imm = int(lane.group(1)) if lane else 0
            ir.shift_type = nstruct
            ir.rs = inc
            return ir
        if "[]" in braces:
            # `vld1.32 {d20[], d22[]}` has a strided spelling too, and the
            # runtime walks the list by adding one.
            if nstruct != 1 or regs != list(range(regs[0], regs[0] + len(regs))):
                return None  # the de-interleaving broadcasts are not lowered
            ir.op = OP["VN_LD1_DUP"]
        elif lane:
            # `vst1.32 {d9[1]}, [sp]` touches four bytes. Lowering it as the
            # whole-register form would write eight and destroy the lane
            # beside it, which is why this was refused rather than guessed --
            # 71 of them across three apps.
            if nstruct != 1 or len(regs) != 1:
                return None
            if size == 3:
                return None  # a 64-bit "lane" is the whole register
            idx = int(lane.group(1))
            if idx >= 8 >> size:
                return None  # past the end, i.e. the neighbouring register
            ir.op = OP["VN_LD1_LANE" if load else "VN_ST1_LANE"]
            ir.rd = regs[0]
            ir.imm = idx
            return ir
        elif nstruct == 1:
            if regs != list(range(regs[0], regs[0] + len(regs))):
                return None  # VLD1 multiple has no strided form
            ir.op = OP["VN_LD1" if load else "VN_ST1"]
        else:
            # De-interleaving. The assembler spells the register stride by
            # which registers it lists, so it has to be recovered from them:
            # `vld4.32 {d0, d2, d4, d6}` fills every other register, and read
            # as four consecutive ones it would scatter a matrix across the
            # wrong half of the file.
            #
            # ARM's own naming: `regs` outer passes over `nstruct` members
            # each, member k of pass r being D[first + k*inc + r]. Only VLD2
            # has a two-pass form, and there the printed list is consecutive
            # while inc is 2 -- so the pairs are (list[0], list[2]) and
            # (list[1], list[3]), never the adjacent ones.
            passes, rem = divmod(len(regs), nstruct)
            if rem or passes not in (1, 2) or (passes == 2 and nstruct != 2):
                return None
            inc = 2 if passes == 2 else (regs[1] - regs[0])
            if inc not in (1, 2):
                return None
            want = sorted(regs[0] + k * inc + r
                          for r in range(passes) for k in range(nstruct))
            if want != sorted(regs) or max(want) > 31:
                return None
            ir.op = OP["VN_LDN" if load else "VN_STN"]
            ir.shift_type = nstruct
            ir.rs = inc
        ir.imm = regs[0]
        ir.shift_amt = len(regs)
        return ir

    return None
