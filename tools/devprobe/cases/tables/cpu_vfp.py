"""Scalar VFP (VFPv4, single and double), for cases/cpu_vfp.m: each function
one instruction in a "vfp" frame, which sets FPSCR's mode as the case asks
and clears its flags first, so FPSCR afterwards holds what the one
instruction raised.

A function's name begins with its shape, which tells the case its inputs
and how to read its result (cpu_vfp.m's kShapes):

  b32   s0 = s2 op s4                   singles, each of the pool S against each
  t32   s0 = s0 + s2 * s4 and its kin   the pool T against T, s0 from the pool A
  u32   s0 = op s2                      a single of the pool U
  s32   s0 = an integer of the single s2
  w32   d0 = the double of the single s2
  h32   half of s0 = the half of the single s2 (s0 comes in as 0xa5a5a5a5)
  i32   s0 = the single of the integer s2  (the pool I)
  j64   d0 = the double of the integer s2
  g32   s0 = the single of the low or high half of s2 (the pool H)
  xf32  s0 = s0 as fixed point (a single of the pool U in)
  xi32  s0 = the single of s0 as fixed point (an integer of the pool I in)
  c32   FPSCR's NZCV = compare s2 with s4   (the pool S)
  k32   FPSCR's NZCV = compare s2 with 0    (the pool U)
  b64, t64, u64, c64, k64   the same of doubles: d0, d1, d2 (pools D, TD, AD, UD)
  s64   s0 = an integer of the double d1;  n64  s0 = the single of the double d1
  xf64, xi64  d0 = d0 as fixed point, and back

A shape ending in "r" is one of a rounding instruction: the case runs it
under the three directed rounding modes as well as to nearest. The half
conversions (h32, g32) run with FPSCR.AHP set as well.

And fpscr_write_read (raw): FPSCR written with the word at r0 and read
back, FPSCR put back as it was, with no arithmetic between -- which bits a
write keeps.
"""

from __future__ import annotations

from asmgen import arm

from _cpu_enc import name_of

FUNCTIONS = []


def add(shape: str, text: str) -> None:
    FUNCTIONS.append(arm(f"{shape}_{name_of('a', text)[2:]}", text, frame="vfp"))


for op, r in (("vadd", "r"), ("vsub", "r"), ("vmul", "r"), ("vnmul", "r"), ("vdiv", "r")):
    add(f"b32{r}", f"{op}.f32 s0, s2, s4")
    add(f"b64{r}", f"{op}.f64 d0, d1, d2")
for op in ("vmla", "vmls", "vnmla", "vnmls", "vfma", "vfms", "vfnma", "vfnms"):
    add("t32r" if op in ("vmla", "vfma") else "t32", f"{op}.f32 s0, s2, s4")
for op in ("vmla", "vnmla", "vfma", "vfnma"):
    add("t64r" if op in ("vmla", "vfma") else "t64", f"{op}.f64 d0, d1, d2")

for op in ("vabs", "vneg", "vmov"):
    add("u32", f"{op}.f32 s0, s2")
    add("u64", f"{op}.f64 d0, d1")
add("u32r", "vsqrt.f32 s0, s2")
add("u64r", "vsqrt.f64 d0, d1")

for t in ("s32", "u32"):
    add("s32", f"vcvt.{t}.f32 s0, s2")
    add("s32r", f"vcvtr.{t}.f32 s0, s2")
    add("s64", f"vcvt.{t}.f64 s0, d1")
    add("s64r", f"vcvtr.{t}.f64 s0, d1")
    add("i32r", f"vcvt.f32.{t} s0, s2")
    add("j64", f"vcvt.f64.{t} d0, s2")
add("w32", "vcvt.f64.f32 d0, s2")
add("n64r", "vcvt.f32.f64 s0, d1")
for half in ("vcvtb", "vcvtt"):
    add("h32r", f"{half}.f16.f32 s0, s2")
    add("g32", f"{half}.f32.f16 s0, s2")

# Fixed point, in place: to fixed rounds toward zero, from fixed by the mode.
for t in ("s32", "u32"):
    for bits in (1, 16, 31, 32):
        add("xf32", f"vcvt.{t}.f32 s0, s0, #{bits}")
    for bits in (1, 16, 32):
        add("xi32r", f"vcvt.f32.{t} s0, s0, #{bits}")
for t in ("s16", "u16"):
    for bits in (1, 8, 16):
        add("xf32", f"vcvt.{t}.f32 s0, s0, #{bits}")
    add("xi32r", f"vcvt.f32.{t} s0, s0, #8")
add("xf64", "vcvt.s32.f64 d0, d0, #16")
add("xf64", "vcvt.u32.f64 d0, d0, #16")
add("xi64r", "vcvt.f64.s32 d0, d0, #16")
add("xi64r", "vcvt.f64.u32 d0, d0, #16")

for cmp in ("vcmp", "vcmpe"):
    add("c32", f"{cmp}.f32 s2, s4")
    add("k32", f"{cmp}.f32 s2, #0")
    add("c64", f"{cmp}.f64 d1, d2")
    add("k64", f"{cmp}.f64 d1, #0")

FUNCTIONS.append(arm("fpscr_write_read",
                     "ldr r2, [r0]", "vmrs r1, fpscr", "vmsr fpscr, r2", "vmrs r2, fpscr", "vmsr fpscr, r1",
                     "str r2, [r0]", "bx lr", frame="raw"))
