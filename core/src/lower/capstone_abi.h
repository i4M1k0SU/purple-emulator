// capstone's structures and numbers, held to what the Rust binding wrote down.
//
// rust/crates/ios32-lower/src/capstone.rs reads cs_insn, cs_detail, cs_arm and
// cs_arm_op at offsets of its own writing and passes capstone numbers of its
// own writing. IOS32_CAPSTONE_LAYOUT is that list, and this asserts every
// entry of it against capstone's headers as this translation unit sees them.
// Included by ir.h, so it is compiled wherever the lowering is: by the
// Makefile for m32run and by Xcode for the app, each with the headers of the
// capstone it links.
#pragma once

#include <capstone/capstone.h>

#include <cstddef>

// Every size, offset and enumerator of capstone 5.0.9 the Rust binding relies
// on: X(name, the number the Rust has, the same thing asked of capstone's own
// headers). The Rust asserts each number against its own declarations
// (`held!` in rust/crates/ios32-lower/src/capstone.rs, the same names and
// numbers in the same order); the static_asserts below hold each against the
// expression, wherever the lowering's doors are compiled (ir.h); and `m32run
// --lower-format` prints the library's numbers beside both. A capstone
// rebuilt at another release does not build until this list has been read
// again.
//
// CS_OPT_SKIPDATA is here for a reason of its own: the number after it,
// CS_OPT_SKIPDATA_SETUP, takes a pointer where this one takes CS_OPT_ON, and a
// binding that had the wrong one of the two crashed inside cs_option.
#define IOS32_CAPSTONE_LAYOUT(X) \
    X(sizeof_csh, 8, sizeof(csh)) \
    X(sizeof_cs_insn, 248, sizeof(cs_insn)) \
    X(alignof_cs_insn, 8, alignof(cs_insn)) \
    X(cs_insn_id, 0, offsetof(cs_insn, id)) \
    X(cs_insn_address, 8, offsetof(cs_insn, address)) \
    X(cs_insn_size, 16, offsetof(cs_insn, size)) \
    X(cs_insn_mnemonic, 42, offsetof(cs_insn, mnemonic)) \
    X(sizeof_mnemonic, 32, sizeof(cs_insn::mnemonic)) \
    X(cs_insn_op_str, 74, offsetof(cs_insn, op_str)) \
    X(sizeof_op_str, 160, sizeof(cs_insn::op_str)) \
    X(cs_insn_detail, 240, offsetof(cs_insn, detail)) \
    X(sizeof_cs_detail, 1864, sizeof(cs_detail)) \
    X(cs_detail_arm, 96, offsetof(cs_detail, arm)) \
    X(sizeof_cs_arm, 1768, sizeof(cs_arm)) \
    X(cs_arm_cc, 20, offsetof(cs_arm, cc)) \
    X(cs_arm_update_flags, 24, offsetof(cs_arm, update_flags)) \
    X(cs_arm_writeback, 25, offsetof(cs_arm, writeback)) \
    X(cs_arm_op_count, 32, offsetof(cs_arm, op_count)) \
    X(cs_arm_operands, 40, offsetof(cs_arm, operands)) \
    X(operands_len, 36, sizeof(cs_arm::operands) / sizeof(cs_arm_op)) \
    X(sizeof_cs_arm_op, 48, sizeof(cs_arm_op)) \
    X(cs_arm_op_shift_type, 4, offsetof(cs_arm_op, shift.type)) \
    X(cs_arm_op_shift_value, 8, offsetof(cs_arm_op, shift.value)) \
    X(cs_arm_op_type, 12, offsetof(cs_arm_op, type)) \
    X(cs_arm_op_reg, 16, offsetof(cs_arm_op, reg)) \
    X(cs_arm_op_imm, 16, offsetof(cs_arm_op, imm)) \
    X(cs_arm_op_fp, 16, offsetof(cs_arm_op, fp)) \
    X(cs_arm_op_mem_base, 16, offsetof(cs_arm_op, mem.base)) \
    X(cs_arm_op_mem_index, 20, offsetof(cs_arm_op, mem.index)) \
    X(cs_arm_op_mem_scale, 24, offsetof(cs_arm_op, mem.scale)) \
    X(cs_arm_op_mem_disp, 28, offsetof(cs_arm_op, mem.disp)) \
    X(sizeof_arm_op_mem, 20, sizeof(arm_op_mem)) \
    X(cs_arm_op_subtracted, 40, offsetof(cs_arm_op, subtracted)) \
    X(CS_ARCH_ARM, 0, CS_ARCH_ARM) \
    X(CS_MODE_ARM, 0, CS_MODE_ARM) \
    X(CS_MODE_THUMB, 16, CS_MODE_THUMB) \
    X(CS_OPT_DETAIL, 2, CS_OPT_DETAIL) \
    X(CS_OPT_SKIPDATA, 5, CS_OPT_SKIPDATA) \
    X(CS_OPT_ON, 3, CS_OPT_ON) \
    X(CS_ERR_OK, 0, CS_ERR_OK) \
    X(CS_API_MAJOR, 5, CS_API_MAJOR) \
    X(CS_API_MINOR, 0, CS_API_MINOR) \
    X(ARM_OP_INVALID, 0, ARM_OP_INVALID) \
    X(ARM_OP_REG, 1, ARM_OP_REG) \
    X(ARM_OP_IMM, 2, ARM_OP_IMM) \
    X(ARM_OP_MEM, 3, ARM_OP_MEM) \
    X(ARM_OP_FP, 4, ARM_OP_FP) \
    X(ARM_OP_CIMM, 64, ARM_OP_CIMM) \
    X(ARM_OP_PIMM, 65, ARM_OP_PIMM) \
    X(ARM_OP_SETEND, 66, ARM_OP_SETEND) \
    X(ARM_OP_SYSREG, 67, ARM_OP_SYSREG) \
    X(ARM_SFT_INVALID, 0, ARM_SFT_INVALID) \
    X(ARM_SFT_ASR, 1, ARM_SFT_ASR) \
    X(ARM_SFT_LSL, 2, ARM_SFT_LSL) \
    X(ARM_SFT_LSR, 3, ARM_SFT_LSR) \
    X(ARM_SFT_ROR, 4, ARM_SFT_ROR) \
    X(ARM_SFT_RRX, 5, ARM_SFT_RRX) \
    X(ARM_SFT_ASR_REG, 6, ARM_SFT_ASR_REG) \
    X(ARM_SFT_LSL_REG, 7, ARM_SFT_LSL_REG) \
    X(ARM_SFT_LSR_REG, 8, ARM_SFT_LSR_REG) \
    X(ARM_SFT_ROR_REG, 9, ARM_SFT_ROR_REG) \
    X(ARM_SFT_RRX_REG, 10, ARM_SFT_RRX_REG) \
    X(ARM_CC_INVALID, 0, ARM_CC_INVALID) \
    X(ARM_CC_EQ, 1, ARM_CC_EQ) \
    X(ARM_CC_HS, 3, ARM_CC_HS) \
    X(ARM_CC_LO, 4, ARM_CC_LO) \
    X(ARM_CC_HI, 9, ARM_CC_HI) \
    X(ARM_CC_LS, 10, ARM_CC_LS) \
    X(ARM_CC_AL, 15, ARM_CC_AL) \
    X(ARM_REG_INVALID, 0, ARM_REG_INVALID) \
    X(ARM_REG_APSR, 1, ARM_REG_APSR) \
    X(ARM_REG_FPSCR, 6, ARM_REG_FPSCR) \
    X(ARM_REG_LR, 10, ARM_REG_LR) \
    X(ARM_REG_PC, 11, ARM_REG_PC) \
    X(ARM_REG_SP, 12, ARM_REG_SP) \
    X(ARM_REG_D0, 14, ARM_REG_D0) \
    X(ARM_REG_D31, 45, ARM_REG_D31) \
    X(ARM_REG_Q0, 50, ARM_REG_Q0) \
    X(ARM_REG_Q15, 65, ARM_REG_Q15) \
    X(ARM_REG_R0, 66, ARM_REG_R0) \
    X(ARM_REG_R12, 78, ARM_REG_R12) \
    X(ARM_REG_S0, 79, ARM_REG_S0) \
    X(ARM_REG_S31, 110, ARM_REG_S31) \
    X(ARM_SYSREG_APSR_G, 257, ARM_SYSREG_APSR_G) \
    X(ARM_SYSREG_APSR_NZCVQ, 258, ARM_SYSREG_APSR_NZCVQ) \
    X(ARM_SYSREG_APSR_NZCVQG, 259, ARM_SYSREG_APSR_NZCVQG) \
    X(ARM_INS_ADD, 2, ARM_INS_ADD) \
    X(ARM_INS_B, 11, ARM_INS_B) \
    X(ARM_INS_BL, 16, ARM_INS_BL) \
    X(ARM_INS_BLX, 17, ARM_INS_BLX) \
    X(ARM_INS_BX, 19, ARM_INS_BX) \
    X(ARM_INS_BXJ, 20, ARM_INS_BXJ) \
    X(ARM_INS_CBNZ, 22, ARM_INS_CBNZ) \
    X(ARM_INS_CBZ, 23, ARM_INS_CBZ) \
    X(ARM_INS_IT, 67, ARM_INS_IT) \
    X(ARM_INS_LDM, 79, ARM_INS_LDM) \
    X(ARM_INS_LDR, 83, ARM_INS_LDR) \
    X(ARM_INS_LDRD, 86, ARM_INS_LDRD) \
    X(ARM_INS_MOV, 106, ARM_INS_MOV) \
    X(ARM_INS_POP, 127, ARM_INS_POP) \
    X(ARM_INS_PUSH, 128, ARM_INS_PUSH) \
    X(ARM_INS_TBB, 263, ARM_INS_TBB) \
    X(ARM_INS_TBH, 264, ARM_INS_TBH) \
    X(ARM_INS_TRAP, 266, ARM_INS_TRAP) \
    X(ARM_INS_UDF, 277, ARM_INS_UDF) \
    X(ARM_INS_VLDR, 363, ARM_INS_VLDR)

#define IOS32_CAPSTONE_HELD(name, number, expression) \
    static_assert(static_cast<long long>(expression) == (number), \
                  "capstone's " #name " is not what rust/crates/ios32-lower/src/capstone.rs has");
IOS32_CAPSTONE_LAYOUT(IOS32_CAPSTONE_HELD)
#undef IOS32_CAPSTONE_HELD

static_assert(CS_VERSION_MAJOR == 5 && CS_VERSION_MINOR == 0 && CS_VERSION_EXTRA == 9,
              "the lowering reads the answers of capstone 5.0.9");
