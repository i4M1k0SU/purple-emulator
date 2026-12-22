"""Loads and stores whose writeback the architecture calls UNPREDICTABLE,
for cases/cpu_memory.m (ARM, a run of cases) and cases/cpu_traps.m (ARM
and Thumb, a build of traps): what the A6 does where the base register is
also loaded or stored -- LDR, LDRB, LDRH, LDRSB, LDRSH and LDRD with Rt or
Rt2 the base, STR, STRB, STRH and STRD storing the base they write back,
LDM and STM with writeback and the base in the list -- and what STR and
STM store of PC. Each is one function in a "regs" frame, written by its
encoding: today's assembler refuses them. A few defined forms beside them
(an LDM with the base in the list and no writeback, an STM whose base is
the lowest register, Thumb's 16-bit LDM, which writes back only where the
base is not in its list) say that the case reads the rest right.

The case gives every register r0-r11 an address of its own in a buffer
(r_i = the buffer + 0x100 + 0x10 * i), r12 the offset 8, the buffer words
of their own, and says each register and each word of the buffer that
changed.

EXPECT is what llvm-objdump makes of each word (tests/checks/tooling.py).
"""

from __future__ import annotations

from asmgen import arm, thumb

from _cpu_enc import (a_block, a_ldst_extra, a_ldst_imm, a_ldst_reg, t_block_n, t_block_w, t_ldst_dual,
                      t_ldst_imm8)

FUNCTIONS = []
EXPECT = {}


def add(name: str, encoded: tuple[str, str]) -> None:
    line, said = encoded
    FUNCTIONS.append((arm if name.startswith("a_") else thumb)(name, line))
    EXPECT[name] = [said]


# ARM.
add("a_ldr_pre_wb_rt_is_rn", a_ldst_imm(True, False, 0, 0, 4, True, True))
add("a_ldr_post_rt_is_rn", a_ldst_imm(True, False, 0, 0, 4, False, False))
add("a_ldr_reg_pre_wb_rt_is_rn", a_ldst_reg(True, 0, 0, 12, True, True))
add("a_ldr_reg_post_rt_is_rn", a_ldst_reg(True, 0, 0, 12, False, False))
add("a_ldrb_pre_wb_rt_is_rn", a_ldst_imm(True, True, 0, 0, 1, True, True))
add("a_ldrh_pre_wb_rt_is_rn", a_ldst_extra("ldrh", 0, 0, 2, True, True))
add("a_ldrsb_pre_wb_rt_is_rn", a_ldst_extra("ldrsb", 0, 0, 1, True, True))
add("a_ldrsh_post_rt_is_rn", a_ldst_extra("ldrsh", 0, 0, 2, False, False))
add("a_ldrd_pre_wb_rt_is_rn", a_ldst_extra("ldrd", 0, 0, 8, True, True))
add("a_ldrd_pre_wb_rt2_is_rn", a_ldst_extra("ldrd", 0, 1, 8, True, True))
add("a_ldrd_post_rt_is_rn", a_ldst_extra("ldrd", 0, 0, 8, False, False))
add("a_ldrd_rt2_is_rn_no_wb", a_ldst_extra("ldrd", 0, 1, 8, True, False))
add("a_str_pre_wb_rt_is_rn", a_ldst_imm(False, False, 0, 0, 4, True, True))
add("a_str_post_rt_is_rn", a_ldst_imm(False, False, 0, 0, 4, False, False))
add("a_strb_pre_wb_rt_is_rn", a_ldst_imm(False, True, 0, 0, 1, True, True))
add("a_strh_post_rt_is_rn", a_ldst_extra("strh", 0, 0, 2, False, False))
add("a_strd_pre_wb_rt_is_rn", a_ldst_extra("strd", 0, 0, 8, True, True))
add("a_strd_post_rt2_is_rn", a_ldst_extra("strd", 0, 1, 8, False, False))
add("a_ldmia_wb_base_lowest", a_block(True, "ia", 0, [0, 1], True))
add("a_ldmia_wb_base_middle", a_block(True, "ia", 1, [0, 1, 2], True))
add("a_ldmdb_wb_base_lowest", a_block(True, "db", 0, [0, 1], True))
add("a_ldmib_wb_base_highest", a_block(True, "ib", 2, [1, 2], True))
add("a_ldmia_base_in_list_no_wb", a_block(True, "ia", 0, [0, 1], False))
add("a_stmia_wb_base_lowest", a_block(False, "ia", 0, [0, 1], True))
add("a_stmia_wb_base_middle", a_block(False, "ia", 1, [0, 1, 2], True))
add("a_stmdb_wb_base_highest", a_block(False, "db", 2, [0, 1, 2], True))
add("a_str_pc", a_ldst_imm(False, False, 15, 0, 0, True, False))
add("a_stmia_pc", a_block(False, "ia", 0, [1, 15], False))

# Thumb: the 32-bit forms with an 8-bit offset (P and W set, or P clear
# and W set: Thumb's post-index), LDRD and STRD, LDM.W, LDMDB and STM.W,
# and the 16-bit LDM and STM.
add("t_ldr_pre_wb_rt_is_rn", t_ldst_imm8("ldr", 0, 0, 4, True, True))
add("t_ldr_post_rt_is_rn", t_ldst_imm8("ldr", 0, 0, 4, False, True))
add("t_ldrb_pre_wb_rt_is_rn", t_ldst_imm8("ldrb", 0, 0, 1, True, True))
add("t_ldrh_post_rt_is_rn", t_ldst_imm8("ldrh", 0, 0, 2, False, True))
add("t_ldrsb_pre_wb_rt_is_rn", t_ldst_imm8("ldrsb", 0, 0, 1, True, True))
add("t_ldrsh_pre_wb_rt_is_rn", t_ldst_imm8("ldrsh", 0, 0, 2, True, True))
add("t_str_pre_wb_rt_is_rn", t_ldst_imm8("str", 0, 0, 4, True, True))
add("t_strb_post_rt_is_rn", t_ldst_imm8("strb", 0, 0, 1, False, True))
add("t_strh_pre_wb_rt_is_rn", t_ldst_imm8("strh", 0, 0, 2, True, True))
add("t_ldrd_pre_wb_rt_is_rn", t_ldst_dual(True, 0, 1, 0, 8, True, True))
add("t_ldrd_pre_wb_rt2_is_rn", t_ldst_dual(True, 0, 1, 1, 8, True, True))
add("t_ldrd_post_rt_is_rn", t_ldst_dual(True, 0, 1, 0, 8, False, True))
add("t_ldrd_rt_is_rt2", t_ldst_dual(True, 0, 0, 2, 8, True, False))
add("t_strd_pre_wb_rt_is_rn", t_ldst_dual(False, 0, 1, 0, 8, True, True))
add("t_strd_post_rt2_is_rn", t_ldst_dual(False, 0, 1, 1, 8, False, True))
add("t_ldm_w_wb_base_lowest", t_block_w(True, False, 0, [0, 1], True))
add("t_ldmdb_wb_base_middle", t_block_w(True, True, 1, [0, 1, 2], True))
add("t_stm_w_wb_base_highest", t_block_w(False, False, 1, [0, 1], True))
add("t_ldm_n_base_in_list", t_block_n(True, 0, [0, 1]))
add("t_ldm_n_base_not_in_list", t_block_n(True, 2, [0, 1]))
add("t_stm_n_base_lowest", t_block_n(False, 0, [0, 1]))
add("t_stm_n_base_not_lowest", t_block_n(False, 1, [0, 1]))
