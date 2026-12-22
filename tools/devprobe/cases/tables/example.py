"""The example table: how a table is written, for cases/example_generated.m
and cases/example_traps.m.

ADDS as ARM and as Thumb, each by its mnemonic and by its encoding, so that
the four are to answer alike; VFPv4's fused multiply-add as ARM and as
Thumb; and the permanently undefined instruction of each state, which only
the trap example runs. See tools/devprobe/asmgen.py for what a table says.
"""

from asmgen import arm, inst, inst_n, inst_w, thumb

FUNCTIONS = [
    arm("adds_arm", "adds r0, r1, r2"),
    thumb("adds_thumb", "adds.w r0, r1, r2"),
    # The same instructions as the words of their encodings: ADDS (register)
    # A1 and T3, Rd r0, Rn r1, Rm r2, no shift.
    arm("adds_arm_inst", inst(0xE0910002)),
    thumb("adds_thumb_inst", inst_w(0xEB110002)),
    # s0 + s1 * s2, rounded once: VFPv4, which the A6 has and armv7 has not.
    arm("vfma_arm", "vfma.f32 s0, s1, s2", frame="vfp"),
    thumb("vfma_thumb", "vfma.f32 s0, s1, s2", frame="vfp"),
    # UDF #0, A1 and T1: SIGILL where the system says so, and the end of an
    # emulator that stops on it.
    arm("udf_arm", inst(0xE7F000F0), note="Run by the trap example alone."),
    thumb("udf_thumb", inst_n(0xDE00), note="Run by the trap example alone."),
]
