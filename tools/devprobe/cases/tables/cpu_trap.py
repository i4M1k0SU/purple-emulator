"""Instructions that may raise a signal, for the build of traps
(cases/cpu_traps.m): each one instruction (or, for TPIDRURW, a read, a
write and a read back with the old value put back) in a frame, run as a
step of its own with the signals caught.

- undef_*, bkpt_*: the encodings the architecture leaves undefined for
  good -- the one compilers emit for __builtin_trap, ARM's and Thumb's,
  and Thumb's 32-bit UDF -- and BKPT. (UDF #0 of each state is the
  example's, cases/example_traps.m.)
- swp, swpb: ARMv6's swap, which ARMv7 lets a system turn off.
- mrc_*, mcr_*: CP15 from user mode: the identification registers, the
  cycle counter and its enable, the thread registers, and the three
  barrier operations of CP15 (allowed at PL0 where SCTLR.CP15BEN is set).
  Nothing that writes a register of the system's is here: a user-mode
  write to one is UNDEFINED, and were it not, it would change the system.
  TPIDRURW, the thread's own, is written and put back.
- vmrs_*: VMRS of FPSID, MVFR0, MVFR1 and FPEXC, which PL0 may not read;
  r0 comes in as 0xa5a5a5a5 and APSR with NZCV clear.
- vec_*: a VFP operation with FPSCR.LEN (and STRIDE) set, the short vectors
  of VFPv2 that VFPv3 and later may leave to software (the case sets them
  through the frame, and the frame puts FPSCR back before anything else
  runs).
- ua_*: loads and stores at an address the case chooses -- one, two and
  three bytes past a word, four past a doubleword, and across the end of
  a page whose next page cannot be touched -- r4 the address, r1, r2 and
  r3 what is stored.
"""

from __future__ import annotations

from asmgen import arm, inst, inst_n, inst_w, thumb

FUNCTIONS = [
    arm("undef_trap_arm", inst(0xE7FFDEFE)),
    thumb("undef_trap_thumb", inst_n(0xDEFE)),
    thumb("undef_udf_w_thumb", inst_w(0xF7F0A000)),
    arm("bkpt_arm", inst(0xE1200070)),
    thumb("bkpt_thumb", inst_n(0xBE00)),
    # SWP r0, r1, [r4] and SWPB, A1.
    arm("swp", inst(0xE1040091)),
    arm("swpb", inst(0xE1440091)),
    arm("mrc_midr", "mrc p15, 0, r0, c0, c0, 0"),
    arm("mrc_ctr", "mrc p15, 0, r0, c0, c0, 1"),
    arm("mrc_mpidr", "mrc p15, 0, r0, c0, c0, 5"),
    arm("mrc_pmccntr", "mrc p15, 0, r0, c9, c13, 0"),
    arm("mrc_pmuserenr", "mrc p15, 0, r0, c9, c14, 0"),
    arm("mrc_tpidruro", "mrc p15, 0, r0, c13, c0, 3"),
    thumb("mrc_tpidruro_thumb", "mrc p15, 0, r0, c13, c0, 3"),
    arm("mrc_tpidrurw", "mrc p15, 0, r0, c13, c0, 2"),
    # r1 the old value, r3 what was read after writing r2, r0 after the old
    # one was written back.
    arm("tpidrurw_write_read", "mrc p15, 0, r1, c13, c0, 2", "mcr p15, 0, r2, c13, c0, 2",
        "mrc p15, 0, r3, c13, c0, 2", "mcr p15, 0, r1, c13, c0, 2", "mrc p15, 0, r0, c13, c0, 2"),
    # The two halves of the same with the case waiting between: r1 the old
    # value, then r0 what is there afterwards and r1 written back.
    arm("tpidrurw_set", "mrc p15, 0, r1, c13, c0, 2", "mcr p15, 0, r2, c13, c0, 2"),
    arm("tpidrurw_get_and_put_back", "mrc p15, 0, r0, c13, c0, 2", "mcr p15, 0, r1, c13, c0, 2"),
    # MCR p15, 0, r0, c7, c5, 4 (CP15ISB), c7, c10, 4 (CP15DSB) and c7,
    # c10, 5 (CP15DMB), by their words: the assembler warns of them.
    arm("mcr_cp15isb", inst(0xEE070F95)),
    arm("mcr_cp15dsb", inst(0xEE070F9A)),
    arm("mcr_cp15dmb", inst(0xEE070FBA)),
    arm("vmrs_fpsid", "vmrs r0, fpsid"),
    arm("vmrs_mvfr0", "vmrs r0, mvfr0"),
    arm("vmrs_mvfr1", "vmrs r0, mvfr1"),
    arm("vmrs_fpexc", "vmrs r0, fpexc"),
    thumb("vmrs_mvfr0_thumb", "vmrs r0, mvfr0"),
    # LEN 3 (four elements) into s8, a bank of its own: a vector; into s0,
    # the first bank: a scalar; LEN 1 STRIDE 3 (two elements, stride 2) of
    # doubles.
    arm("vec_len4_s8", "vadd.f32 s8, s16, s24", frame="vfp"),
    arm("vec_len4_s0", "vadd.f32 s0, s16, s24", frame="vfp"),
    arm("vec_len2_stride2_d4", "vadd.f64 d4, d8, d12", frame="vfp"),
    arm("vec_len4_vmov_s8", "vmov.f32 s8, s16", frame="vfp"),
]

_UNALIGNED = [
    ("ldr", "ldr r0, [r4]"), ("ldrh", "ldrh r0, [r4]"), ("ldrsh", "ldrsh r0, [r4]"),
    ("str", "str r1, [r4]"), ("strh", "strh r1, [r4]"),
    ("ldrd", "ldrd r0, r1, [r4]"), ("strd", "strd r2, r3, [r4]"),
    ("ldm", "ldm r4, {r0, r1}"), ("stm", "stm r4, {r1, r2, r3}"),
    ("ldrex", "ldrex r0, [r4]"), ("strex", "strex r0, r1, [r4]"), ("ldrexh", "ldrexh r0, [r4]"),
    ("ldrexd", "ldrexd r0, r1, [r4]"), ("strexd", "strexd r0, r2, r3, [r4]"),
    ("swp", inst(0xE1040091)),
]
_UNALIGNED_VFP = [
    ("vldr_s", "vldr s0, [r4]"), ("vldr_d", "vldr d0, [r4]"), ("vstr_d", "vstr d1, [r4]"),
    ("vldm", "vldmia r4, {d0-d1}"), ("vstm", "vstmia r4, {d1-d2}"),
    ("vld1_8", "vld1.8 {d0}, [r4]"), ("vld1_32", "vld1.32 {d0}, [r4]"),
    ("vld1_64_align64", "vld1.64 {d0}, [r4:64]"), ("vld1_32_align128", "vld1.32 {d0, d1}, [r4:128]"),
    ("vst1_8", "vst1.8 {d1}, [r4]"), ("vst1_64_align64", "vst1.64 {d1}, [r4:64]"),
]
FUNCTIONS += [arm(f"ua_{name}", text) for name, text in _UNALIGNED]
FUNCTIONS += [arm(f"ua_{name}", text, frame="vfp") for name, text in _UNALIGNED_VFP]
FUNCTIONS += [thumb("ua_ldrd_thumb", "ldrd r0, r1, [r4]"), thumb("ua_ldr_thumb", "ldr r0, [r4]")]
