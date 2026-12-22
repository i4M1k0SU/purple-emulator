"""The instructions of cases/cpu_integer.m that are not a sweep: MRS and MSR,
the reads of PC (ADR forward and back, a MOV and an ADD of PC), and the
changes of instruction set an ARMv7 processor defines.

- msr_*, mrs: APSR written from r1 through each mask (and, in ARM, an
  immediate), read back with MRS into r0. Q is bit 27 and GE bits 19-16.
- pc_*, adr_*: r0 is an address of the function's own code; the case says
  it as its distance from where the function begins, which is the same on
  every run. Thumb reads PC as the instruction's address plus 4, and ADR
  (and an ADD to PC's value) aligns it down to 4 first; ARM's is plus 8. A
  Thumb function begins its body 16 bytes in, so the forms ending "_a2",
  after one 16-bit NOP, run at an address that is 2 more than a multiple
  of 4.
- to_thumb_*, to_arm_*, stay_thumb_*: a change of state by each way into
  it, and back, r1 counting what ran: 11 the code in the other state and
  100 what follows back in the function's own -- 111 when both ran, as
  they are to. In ARM state BX, BLX, an ALU write to PC (MOV, ADD) and a
  load of PC (LDR, POP of two registers) go to Thumb when bit 0 is set. In
  Thumb a load of PC and BX go to ARM where bit 0 is clear, while a MOV or
  an ADD to PC stays in Thumb whatever bit 0 is (BranchWritePC); a
  processor that changed state there would run Thumb code as ARM.
"""

from __future__ import annotations

from asmgen import arm, inst, thumb

FUNCTIONS = []

for state, make in (("a", arm), ("t", thumb)):
    FUNCTIONS += [
        make(f"{state}_msr_nzcvq", "msr APSR_nzcvq, r1", "mrs r0, apsr"),
        make(f"{state}_msr_g", "msr APSR_g, r1", "mrs r0, apsr"),
        make(f"{state}_msr_nzcvqg", "msr APSR_nzcvqg, r1", "mrs r0, apsr"),
        make(f"{state}_mrs", "mrs r0, apsr"),
    ]
# MSR of an immediate, ARM's alone: 0xf8000000, NZCV and Q.
FUNCTIONS.append(arm("a_msr_nzcvq_imm", "msr APSR_nzcvq, #0xf8000000", "mrs r0, apsr"))

# ------------------------------------------------------------------ PC

_n = [0]


def label(what: str) -> str:
    _n[0] += 1
    return f"Ldpcpu_special_{what}_{_n[0]}"


def _arm_pc() -> list:
    fwd, back = label("fwd"), label("back")
    return [
        arm("a_adr_fwd", f"adr r0, {fwd}", "nop", "nop", f"{fwd}: nop"),
        arm("a_adr_back", f"{back}: nop", "nop", f"adr r0, {back}"),
        arm("a_pc_mov", "mov r0, pc"),
        arm("a_pc_add_imm", inst(0xE28F0004)),   # add r0, pc, #4 (A1, which ADR also is)
        arm("a_pc_sub_imm", inst(0xE24F0004)),   # sub r0, pc, #4
        arm("a_pc_add_reg", "add r0, r1, pc"),
    ]


def _thumb_pc(pad: list, tag: str) -> list:
    fwd, skip, wfwd, back = label("fwd"), label("skip"), label("wfwd"), label("back")
    return [
        thumb(f"t_adr_fwd_n_{tag}", *pad, f"adr.n r0, {fwd}", f"b {skip}", ".p2align 2", f"{fwd}: .long 0",
              f"{skip}:"),
        thumb(f"t_adr_fwd_w_{tag}", *pad, f"adr.w r0, {wfwd}", "nop", f"{wfwd}: nop"),
        thumb(f"t_adr_back_w_{tag}", *pad, f"{back}: nop", f"adr.w r0, {back}"),
        thumb(f"t_pc_mov_{tag}", *pad, "mov r0, pc"),
        thumb(f"t_pc_add_reg_{tag}", *pad, "add r0, pc"),
    ]


FUNCTIONS += _arm_pc() + _thumb_pc([], "a0") + _thumb_pc(["nop"], "a2")

# ------------------------------------------------------------------ changes of state


def _to_thumb(name: str, *jump: str, call: bool = False) -> object:
    """ARM into Thumb at Lt by `jump` (r12 holding Lt, its bit 0 as the
    jump needs it), 11 there, and back to ARM for 100."""
    t, a = label("t"), label("a")
    if call:
        return arm(name, f"adr r12, {t}", "orr r12, r12, #1", *jump, "add r1, r1, #100", f"b {a}",
                   ".thumb", f"{t}: adds r1, #11", "bx lr", ".p2align 2", ".arm", f"{a}:")
    return arm(name, f"adr r12, {t}", *jump, ".thumb", f"{t}: adds r1, #11", f"adr.w r12, {a}", "bx r12",
               ".p2align 2", ".arm", f"{a}: add r1, r1, #100")


def _to_arm(name: str, *jump: str, call: bool = False) -> object:
    """Thumb into ARM at La by `jump` (r12 holding La), 11 there, and back
    to Thumb for 100."""
    a, t = label("a"), label("t")
    if call:
        return thumb(name, f"adr.w r12, {a}", *jump, "adds r1, #100", f"b {t}", ".p2align 2", ".arm",
                     f"{a}: add r1, r1, #11", "bx lr", ".thumb", f"{t}:")
    return thumb(name, f"adr.w r12, {a}", *jump, ".p2align 2", ".arm", f"{a}: add r1, r1, #11",
                 f"adr r12, {t}", "orr r12, r12, #1", "bx r12", ".thumb", f"{t}: adds r1, #100")


def _stay_thumb(name: str, odd: bool) -> object:
    """Thumb's MOV to PC with an even or an odd address of Thumb code: it
    stays in Thumb either way, 11 at the target and 100 after it (the 1000
    between is jumped over)."""
    t = label("t")
    return thumb(name, f"adr.w r12, {t}", *(["orr r12, r12, #1"] if odd else []), "mov pc, r12",
                 "addw r1, r1, #1000", f"{t}: adds r1, #11", "adds r1, #100")


def _add_pc_thumb(name: str) -> object:
    """Thumb's ADD to PC (16 bits, Rdn PC): PC + r12, PC being the ADD's
    address plus 4, onto even Thumb code."""
    t, at = label("t"), label("at")
    return thumb(name, f"adr.w r12, {t}", f"adr.w r11, {at}", "sub.w r12, r12, r11", "sub.w r12, r12, #4",
                 f"{at}: add pc, r12", "addw r1, r1, #1000", f"{t}: adds r1, #11", "adds r1, #100")


FUNCTIONS += [
    _to_thumb("to_thumb_bx", "orr r12, r12, #1", "bx r12"),
    _to_thumb("to_thumb_blx", "blx r12", call=True),
    _to_thumb("to_thumb_mov_pc", "orr r12, r12, #1", "mov pc, r12"),
    _to_thumb("to_thumb_add_pc", "add pc, r12, #1"),
    _to_thumb("to_thumb_pop_pc", "orr r12, r12, #1", "push {r2, r12}", "pop {r2, pc}"),
    _to_thumb("to_thumb_ldr_pc", "orr r12, r12, #1", "push {r12}", "ldr pc, [sp], #4"),
    _to_arm("to_arm_bx", "bx r12"),
    _to_arm("to_arm_blx", "blx r12", call=True),
    _to_arm("to_arm_pop_pc", "push {r2, r12}", "pop {r2, pc}"),
    _to_arm("to_arm_ldr_pc", "push {r12}", "ldr pc, [sp], #4"),
    _stay_thumb("stay_thumb_mov_pc_even", False),
    _stay_thumb("stay_thumb_mov_pc_odd", True),
    _add_pc_thumb("stay_thumb_add_pc"),
]
