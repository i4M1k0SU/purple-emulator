"""NEON (Advanced SIMD with VFPv4's fused forms), for cases/cpu_vfp.m: each
function one instruction in a "vfp" frame. As in cpu_vfp.py a name begins
with its shape:

  qb   q0 = q1 op q2              four lanes of singles: pairs of the pool S
  qd   d0 = pairwise op of d2, d4 two pairs of the pool S a call
  qt   q0 = q0 + q1 * q2 and kin  the pool T against T, q0 from the pool A
  qu   q0 = op q1                 singles of the pool U
  qi   q0 = op q1                 integers of the pool I
  qh   q0 = the singles of the four halves in d2 (the pool H)
  qn   d0 = the halves of the four singles in q1 (the pool U)
  zb   q0 = q1 op q2              integers: the lanes of cpu_integer.m's inputs
  zl   q0 = d2 op d4, lanes made long
  za   q0 = q0 + (d2 op d4), lanes made long
  zu   q0 (or d0) = op q1, a shift by an immediate among them
  zs   q0 = q1 shifted by the lanes of q2
  e    an estimate, run on a table of its own (cpu_vfp.m's estimate case)

ARMv7 runs Advanced SIMD floating point under the standard FPSCR value --
FZ and DN set, round to nearest -- whatever FPSCR's own mode says, so the
case runs the floating-point ones under two modes and a directed rounding
and they are to answer alike. Every one clears FPSCR.QC first, and the
saturating integer ones are said with QC as they left it.
"""

from __future__ import annotations

from asmgen import arm

from _cpu_enc import name_of

FUNCTIONS = []


def add(shape: str, text: str) -> None:
    FUNCTIONS.append(arm(f"{shape}_{name_of('a', text)[2:]}", text, frame="vfp"))


# Floating point.
for op in ("vadd", "vsub", "vmul", "vmax", "vmin", "vabd", "vrecps", "vrsqrts"):
    add("qb", f"{op}.f32 q0, q1, q2")
for op in ("vceq", "vcge", "vcgt", "vacge", "vacgt"):
    add("qb", f"{op}.f32 q0, q1, q2")
for op in ("vpmax", "vpmin", "vpadd"):
    add("qd", f"{op}.f32 d0, d2, d4")
for op in ("vmla", "vmls", "vfma", "vfms"):
    add("qt", f"{op}.f32 q0, q1, q2")
for op in ("vabs", "vneg", "vrecpe", "vrsqrte"):
    add("qu", f"{op}.f32 q0, q1")
for t in ("s32", "u32"):
    add("qu", f"vcvt.{t}.f32 q0, q1")
    add("qi", f"vcvt.f32.{t} q0, q1")
    for bits in (1, 16, 32):
        add("qu", f"vcvt.{t}.f32 q0, q1, #{bits}")
        add("qi", f"vcvt.f32.{t} q0, q1, #{bits}")
add("qh", "vcvt.f32.f16 q0, d2")
add("qn", "vcvt.f16.f32 d0, q1")

# The estimates, on their own tables.
add("e", "vrecpe.f32 q0, q1")
add("e", "vrsqrte.f32 q0, q1")
add("e", "vrecpe.u32 q0, q1")
add("e", "vrsqrte.u32 q0, q1")

# Saturating integers, which set QC.
for op in ("vqadd", "vqsub"):
    for t in ("s8", "s16", "s32", "s64", "u8", "u16", "u32", "u64"):
        add("zb", f"{op}.{t} q0, q1, q2")
for op in ("vqdmulh", "vqrdmulh"):
    for t in ("s16", "s32"):
        add("zb", f"{op}.{t} q0, q1, q2")
        add("zb", f"{op}.{t} q0, q1, d4[1]")
for t in ("s16", "s32"):
    add("zl", f"vqdmull.{t} q0, d2, d4")
    add("za", f"vqdmlal.{t} q0, d2, d4")
    add("za", f"vqdmlsl.{t} q0, d2, d4")
for t in ("s16", "s32", "s64", "u16", "u32", "u64"):
    add("zu", f"vqmovn.{t} d0, q1")
for t in ("s16", "s32", "s64"):
    add("zu", f"vqmovun.{t} d0, q1")
for t in ("s8", "s16", "s32"):
    add("zu", f"vqabs.{t} q0, q1")
    add("zu", f"vqneg.{t} q0, q1")
for text in ("vqshl.s8 q0, q1, #7", "vqshl.s16 q0, q1, #15", "vqshl.s32 q0, q1, #31", "vqshl.u32 q0, q1, #1",
             "vqshl.s64 q0, q1, #1", "vqshlu.s32 q0, q1, #3", "vqshlu.s8 q0, q1, #1",
             "vqshrn.s32 d0, q1, #7", "vqrshrn.s32 d0, q1, #7", "vqshrn.u64 d0, q1, #16",
             "vqshrun.s32 d0, q1, #4", "vqrshrun.s64 d0, q1, #31"):
    add("zu", text)
for text in ("vqshl.s8 q0, q1, q2", "vqshl.s32 q0, q1, q2", "vqshl.u16 q0, q1, q2",
             "vqrshl.s16 q0, q1, q2", "vqrshl.u32 q0, q1, q2"):
    add("zs", text)
