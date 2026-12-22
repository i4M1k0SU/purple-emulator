// Fixed-size IR consumed by both the interpreter and (later) the static
// recompiler. Guest instructions are decoded offline by tools/m32/ir.py, so
// nothing here has to decode ARM at runtime.
#pragma once

#include <cstdint>

namespace ios32 {

enum IrOp : uint16_t {
#define IR_OP(name) OP_##name,
#include "ios32/ir_opcodes.def"
#undef IR_OP
    OP_COUNT
};

const char* irOpName(uint16_t op);

// Record::flags
enum IrFlags : uint8_t {
    IF_SETFLAGS = 1 << 0,    // S bit: update NZCV
    IF_WRITEBACK = 1 << 1,   // write the computed address back to rn
    IF_PREINDEX = 1 << 2,    // offset applied before the access
    IF_SUBTRACT = 1 << 3,    // offset is subtracted, not added
    IF_REG_OPERAND = 1 << 4, // operand2 / offset is rm, not imm
    IF_SHIFT_BY_REG = 1 << 5,// shift amount comes from rs
    IF_ABSOLUTE = 1 << 6,    // PC-relative form resolved offline: use imm as
                             // the final address, ignore rn
    IF_THUMB = 1 << 7,
};

// Record::shift_type, matching the ARM encoding
enum IrShift : uint8_t {
    SH_LSL = 0,
    SH_LSR = 1,
    SH_ASR = 2,
    SH_ROR = 3,
    SH_RRX = 4,
    SH_NONE = 0xFF,
};

// Record::extra for LDM/STM
enum IrLdmMode : uint8_t {
    LDM_IA = 0,  // increment after
    LDM_IB = 1,  // increment before
    LDM_DA = 2,  // decrement after
    LDM_DB = 3,  // decrement before
};

// Record::extra for the scalar FP ops
enum IrFpExtra : uint8_t {
    FP_DOUBLE = 1 << 0,      // operate on D registers rather than S
    // The deprecated `x` forms of the VFP list transfers -- FLDMIAX, FSTMDBX
    // and their pair. They move exactly the registers the plain forms move and
    // then step the base one word further, over a reserved slot the format
    // leaves at the end of the block. Nothing reads that word; what matters is
    // that the base ends up four bytes past where the plain form would leave
    // it, and a prologue that saved with one and restored with the other would
    // otherwise unwind to the wrong place.
    FP_EXTRA_WORD = 1 << 1,
    FP_CMP_ZERO = 1 << 1,    // vcmp against the constant 0
    FP_CMP_SIGNAL = 1 << 2,  // vcmpe
};

// NEON operand description, packed into Record::extra:
//   bit 0     quad (two D registers) rather than a single D
//   bits 1-2  element size, log2 of the byte count (0=8, 1=16, 2=32, 3=64)
//   bits 3-4  element kind
enum IrNeonKind : uint8_t {
    NK_INT = 0,    // signedness does not matter for this operation
    NK_SIGNED = 1,
    NK_UNSIGNED = 2,
    NK_FLOAT = 3,
};

constexpr uint8_t NEON_QUAD = 1 << 0;
inline uint8_t neonExtra(bool quad, uint8_t size_log2, uint8_t kind) {
    return static_cast<uint8_t>((quad ? NEON_QUAD : 0) | ((size_log2 & 3) << 1) |
                                ((kind & 3) << 3));
}
inline bool neonQuad(uint8_t e) { return e & NEON_QUAD; }
inline uint32_t neonElemBytes(uint8_t e) { return 1u << ((e >> 1) & 3); }
inline uint8_t neonKind(uint8_t e) { return (e >> 3) & 3; }
// By-scalar arithmetic (`vmul.f32 q10, q0, d2[1]`): the last operand is one
// broadcast lane (index in imm), not a vector. Decoding it element-wise
// multiplies half the lanes by a neighbouring register's bits.
constexpr uint8_t NEON_BYLANE = 1 << 5;
inline bool neonByLane(uint8_t e) { return e & NEON_BYLANE; }

// vcvt source/destination kinds, packed into Record::extra bits 1-6 as
// (dst << 4) | (src << 1).
// vcvtr: a float-to-integer VCVT that rounds by FPSCR's mode rather than
// toward zero. The kinds above leave the top bit of `extra` free.
constexpr uint8_t FP_CVT_FPSCR_ROUND = 1 << 7;
// VCVT_FIX whose fixed point is a halfword, `vcvt.s16.f32 s0, s0, #8`: read
// from the register's low half and written there sign- or zero-extended. The
// bit FP_CVT_FPSCR_ROUND is, of VCVT's.
constexpr uint8_t FP_FIX_HALFWORD = 1 << 7;
// VCVT_F16 of the top half of a single (VCVTT) and not the bottom one (VCVTB).
constexpr uint8_t VCVT_F16_TOP = 1 << 1;

enum IrFpKind : uint8_t {
    FPK_F32 = 0,
    FPK_F64 = 1,
    FPK_S32 = 2,
    FPK_U32 = 3,
};

constexpr uint8_t kNoReg = 0xFF;
constexpr uint8_t kRegSP = 13;
constexpr uint8_t kRegLR = 14;
constexpr uint8_t kRegPC = 15;

// ARM condition codes; COND_AL means unconditional. The top bit of Record::cond
// is a marker, not part of the condition -- mask with kCondMask.
enum IrCond : uint8_t {
    COND_EQ = 0, COND_NE, COND_CS, COND_CC, COND_MI, COND_PL, COND_VS, COND_VC,
    COND_HI, COND_LS, COND_GE, COND_LT, COND_GT, COND_LE, COND_AL, COND_NV
};

constexpr uint8_t kCondMask = 0x0F;
// Produced by the linear sweep over bytes recursive descent never reached,
// which is usually a constant pool. Control reaching one is the proof the walk
// could not find, so the interpreter names the address and clears the flag
// rather than refusing the record; see verifyOnDemand.
constexpr uint8_t kCondUnverified = 0x80;

#pragma pack(push, 1)
struct Record {
    uint16_t op;
    uint8_t cond;
    uint8_t flags;
    uint8_t rd, rn, rm, rs;
    uint32_t imm;
    uint8_t shift_type;
    uint8_t shift_amt;
    uint8_t size;   // 2 or 4 bytes in the guest
    uint8_t extra;  // LDM mode, barrier kind, ...
};
#pragma pack(pop)

static_assert(sizeof(Record) == 16, "IR record must stay 16 bytes");

// Marks a pc-map slot that holds no instruction.
constexpr uint32_t kNoRecord = 0xFFFFFFFFu;

// Whether a data-processing immediate was built with a rotation. That decides
// the carry a logical op with S leaves behind: ARMExpandImm_C and
// ThumbExpandImm_C take C from bit 31 of a rotated constant and leave it alone
// otherwise. The lowering keeps only the constant, and the constant is enough.
// An ARM constant needs a rotation exactly when it does not fit in eight bits.
// A Thumb-2 one is a rotation unless it is one of the three byte patterns.
//
// Marmalade's word-at-a-time strcmp ends `tsteq ip, #0xff0000; rrxne r0, r0`
// for two strings equal to their terminator. With C left at the 1 the
// subtraction before it set, RRX made 0x80000000 of that equality. Scoreloop's
// key table then never matched "identifier", the only one of its names that
// is word-aligned.
inline bool immediateIsRotated(uint32_t imm, bool thumb) {
    if (imm <= 0xffu) return false;
    if (!thumb) return true;
    const uint32_t lo = imm & 0xffu, hi = (imm >> 8) & 0xffu;
    return imm != (lo | lo << 16) &&      // 0x00XY00XY
           imm != (hi << 8 | hi << 24) &&  // 0xXY00XY00
           imm != lo * 0x01010101u;        // 0xXYXYXYXY
}

// Whether an instruction may change the instruction set: bx, blx, a load of
// pc, a pop into it, an ARM data-processing write to it. The record after one
// is never the straight-line continuation of it, even where the address is
// the next one -- the ARM-to-Thumb veneer `add ip, pc, #1; bx ip` branches to
// exactly that address, in the other set, and taken as a fall-through it ran
// the Thumb function behind it as ARM, to a stop on "unsupported IR op" two
// instructions in.
//
// Two rules of the architecture, and they are not one. A word loaded into pc
// names its set by bit 0 in ARM and in Thumb alike (ARMv7's LoadWritePC, which
// is BXWritePC from ARMv5T on): `ldr pc, [...]` as much as `pop {..., pc}`,
// and the interpreter takes the set from the word for both in either set. A
// data-processing result written to pc does so in ARM alone (ALUWritePC); in
// Thumb, `add pc, r0` and `mov pc, r1` stay in Thumb. The load used to be
// asked the second question, so a Thumb `ldr pc` was said to stay in Thumb:
// where the word it loaded was the next address with bit 0 clear, the loop
// walked on into the Thumb record there instead of arriving at ARM.
//
// rust/crates/ios32-ir's Record::interworks is this, as a match that names
// every opcode, and the two are held to each other: change both.
inline bool recordInterworks(const Record& in) {
    switch (in.op) {
        case OP_BX: case OP_BLX_REG: case OP_BLX_IMM:
            return true;
        case OP_LDM:
            return (in.imm & (1u << kRegPC)) != 0;
        case OP_LDR:
            return in.rd == kRegPC;
        case OP_B: case OP_BL: case OP_CBZ: case OP_CBNZ: case OP_TBB: case OP_TBH:
        case OP_STR: case OP_STRB: case OP_STRH: case OP_STRD: case OP_STM:
            return false;
        default:
            // A Thumb write to pc does not interwork, and ARM's does.
            return in.rd == kRegPC && !(in.flags & IF_THUMB);
    }
}

}  // namespace ios32
