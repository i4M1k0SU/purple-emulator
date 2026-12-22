"""Static recompiler: guest ARM -> C, compiled ahead of time by clang.

This was the main execution path, and is now the macOS harness's: m32run links
its output when built with RECOMPILER=1 (see the Makefile). The launcher carries no
app of its own to translate ahead of time; it converts what a person adds on
the device and interprets it. 32-bit iOS never allowed JIT, so the guest
contains no runtime code generation and the whole image can be translated
offline; the interpreter stays as the reference implementation and as the
fallback for the 0.26% of instructions that need a runtime dispatch.

Each guest function becomes a C function over a RecompilerCpu*. Control flow inside
a function is `goto`; a call is a C call; an indirect branch goes through the
runtime's dispatch table. Emitting C rather than machine code means clang does
the register allocation, which is both far less work and better than anything
hand-rolled here would manage.

Anything the emitter does not know how to translate becomes a call back into
the interpreter for that one instruction, so an incomplete emitter costs speed
rather than correctness.
"""

from __future__ import annotations

import bisect
import os
import re

import argparse
import sys
from collections import defaultdict

from . import ir as IR
from .disassembler import CodeMap, Disassembler, functions
from .macho import MachO

# Ops the emitter can translate. Everything else falls back per instruction.
_ALU = {
    "ADD": "+", "SUB": "-", "AND": "&", "ORR": "|", "EOR": "^",
}


def _reg(n: int) -> str:
    return f"c->r[{n}]"


def _pcval(addr: int, thumb: bool) -> int:
    """What r15 reads as during the instruction at `addr`.

    The interpreter sets r15 before every step; compiled code has no such
    moment, so any operand naming r15 has to become the constant here. Missing
    this makes `add r0, pc` read whatever r15 last happened to hold, which is
    how the recompiled `main` returned without doing anything.
    """
    return addr + (4 if thumb else 8)


class Emitter:
    # `prefix` namespaces every symbol this emitter defines, so more than one
    # app's translation can be linked into one host. Only definitions are
    # renamed: everything the generated code calls into -- g_call, the
    # dispatcher, the register-file helpers -- is the single shared runtime and
    # must keep its own name.
    def __init__(self, mo: MachO, cm: CodeMap, prefix: str = ""):
        self.mo = mo
        self.cm = cm
        self.pfx = f"{prefix}_" if prefix else ""
        self.out: list[str] = []
        self.starts = {f.addr for f in functions(mo)}
        self.translated = 0
        self.fallback = 0
        self.op_fallbacks: dict[str, int] = defaultdict(int)
        # Loop-head guest pc -> containing function start. The authoritative
        # set of addresses the interpreter may re-enter compiled code at
        # mid-function: exactly the entry-switch cases emitted below.
        self.loop_entries: dict[int, int] = {}

    # -------------------------------------------------------------- helpers

    def w(self, line: str) -> None:
        self.out.append(line)

    def _operand2(self, r: IR.Record, pc: int | None = None) -> str:
        """The value of ARM's flexible second operand, as a C expression."""
        if not (r.flags & IR.IF_REG_OPERAND):
            return f"0x{r.imm:x}u"
        if r.rm == 15:
            if pc is None:
                return None
            return f"0x{pc:x}u"
        v = _reg(r.rm)
        if r.shift_type == IR.SH_NONE:
            return v
        amt = (f"({_reg(r.rs)} & 0xff)" if (r.flags & IR.IF_SHIFT_BY_REG)
               else str(r.shift_amt))
        if r.shift_type == IR.SH_LSL:
            return f"({v} << {amt})" if not (r.flags & IR.IF_SHIFT_BY_REG) else \
                   f"(({amt}) >= 32 ? 0u : ({v} << ({amt})))"
        if r.shift_type == IR.SH_LSR:
            n = r.shift_amt if not (r.flags & IR.IF_SHIFT_BY_REG) else None
            if n is not None:
                return "0u" if n == 0 or n >= 32 else f"({v} >> {n})"
            return f"(({amt}) >= 32 ? 0u : ({v} >> ({amt})))"
        if r.shift_type == IR.SH_ASR:
            n = r.shift_amt if not (r.flags & IR.IF_SHIFT_BY_REG) else None
            if n is not None:
                n = 31 if n == 0 or n >= 32 else n
                return f"((uint32_t)((int32_t){v} >> {n}))"
            return f"((uint32_t)((int32_t){v} >> (({amt}) >= 32 ? 31 : ({amt}))))"
        if r.shift_type == IR.SH_ROR:
            return f"g_ror({v}, {amt})"
        return None  # RRX needs the carry; let it fall back

    def _logic_carry(self, r: IR.Record) -> list[str] | None:
        """What a logical op that sets flags does to C, as C statements; None
        when that is the interpreter's to work out.

        The shifter's carry: a register shifted by anything but LSL #0 sets it,
        and so does an immediate that was built with a rotation, from its bit
        31 -- see immediate_is_rotated. Anything else leaves C alone. This
        used to leave it alone every time.
        """
        if r.flags & IR.IF_REG_OPERAND:
            unshifted = r.shift_type == IR.SH_NONE or (
                r.shift_type == IR.SH_LSL and not (r.flags & IR.IF_SHIFT_BY_REG)
                and r.shift_amt == 0)
            return [] if unshifted else None
        if r.flags & IR.IF_ABSOLUTE:
            return []
        # A byte the encoding rotated all the same says so as a rotation of it
        # (ir.py's _byte_rotated), and ARMExpandImm_C reads it as rotated.
        if IR.immediate_is_rotated(r.imm, bool(r.flags & IR.IF_THUMB)) or (
                r.shift_type == IR.SH_ROR and r.shift_amt):
            return [f"c->c = {(r.imm >> 31) & 1};"]
        return []

    def _addr(self, r: IR.Record, pc: int | None = None) -> str | None:
        """Effective address for a load or store."""
        if r.flags & IR.IF_ABSOLUTE:
            return f"0x{r.imm:x}u"
        if r.flags & IR.IF_REG_OPERAND and r.rm == 15:
            return None  # rare enough to interpret rather than fold
        # `ldr rd, [pc, rm]` is a table lookup off a constant base; the CRI
        # middleware is full of them.
        base = f"0x{pc:x}u" if r.rn == 15 else _reg(r.rn)
        if r.flags & IR.IF_REG_OPERAND:
            off = _reg(r.rm)
            if r.shift_type not in (IR.SH_NONE, IR.SH_LSL):
                return None
            if r.shift_type == IR.SH_LSL and r.shift_amt:
                off = f"({off} << {r.shift_amt})"
        else:
            off = f"0x{r.imm:x}u"
        if not (r.flags & IR.IF_PREINDEX):
            return base  # post-indexed: the access uses the unmodified base
        return f"({base} - {off})" if (r.flags & IR.IF_SUBTRACT) else f"({base} + {off})"

    def _writeback_value(self, r: IR.Record) -> list[str]:
        """The base register's new value, worked out *before* the access.

        ARM computes the address, performs the access, and only then writes the
        base back -- so the write-back has to use values from before the load.
        Emitting it afterwards as a fresh expression reads registers the load
        has had every chance to overwrite. `ldr r2, [r3, r2, lsl #5]!` is the
        case that matters: recomputing `r3 + (r2 << 5)` after the load leaves
        r3 pointing wherever the loaded word happened to say, and CRI's USM
        header parser is built out of exactly this instruction: a movie of a
        game that plays one before its title screen never loads, and the game
        never reaches its title screen.
        """
        if not (r.flags & IR.IF_WRITEBACK) or (r.flags & IR.IF_ABSOLUTE):
            return []
        if r.rn == 15:
            return []
        if r.flags & IR.IF_PREINDEX:
            # Pre-indexed: the address just computed *is* the new base.
            return ["uint32_t wb = ea;"]
        base = _reg(r.rn)
        if r.flags & IR.IF_REG_OPERAND:
            off = _reg(r.rm)
            if r.shift_type == IR.SH_LSL and r.shift_amt:
                off = f"({off} << {r.shift_amt})"
        else:
            off = f"0x{r.imm:x}u"
        op = "-" if (r.flags & IR.IF_SUBTRACT) else "+"
        return [f"uint32_t wb = {base} {op} {off};"]

    def _writeback(self, r: IR.Record) -> list[str]:
        if not (r.flags & IR.IF_WRITEBACK) or (r.flags & IR.IF_ABSOLUTE):
            return []
        if r.rn == 15:
            return []
        return [f"{_reg(r.rn)} = wb;"]

    # ------------------------------------------------------------ one record

    def emit_record(self, addr: int, r: IR.Record, fn_lo: int, fn_hi: int,
                  labels: set[int]) -> None:
        op = IR.OP_NAMES[r.op]
        body = self._body(addr, r, fn_lo, fn_hi, labels)
        if body is not None:
            # Compiled code never writes r15, so any read of it has to become
            # the constant the interpreter would have put there. _operand2
            # handles the flexible operand; this catches every other position --
            # `add r2, pc, r2` names r15 as rn, and reading the stale slot gave
            # a function pointer 24 bytes off, which is how CRI's worker thread
            # was launched into the middle of a jump table.
            pcv = _pcval(addr, bool(r.flags & IR.IF_THUMB))
            body = [ln.replace("c->r[15]", f"0x{pcv:x}u") for ln in body]
        if body is None:
            self.fallback += 1
            self.op_fallbacks[op] += 1
            # One interpreted instruction. It may branch, so honour the pc it
            # hands back rather than assuming the next address.
            self.w(f"  {{ uint32_t np = ios32_interpreter_one(c, 0x{addr:x}u);")
            self.w(f"    if (c->halted) return;")
            # A jump table is a branch *within* this function, and ios32_dispatch
            # is call-shaped: it interprets until the pc reaches lr. That is the
            # right thing for a call and wrong for a switch, because after the
            # first `bl` in the function lr points into the middle of it -- so
            # the interpreted case body was abandoned wherever that happened to
            # be. The code map already resolved these targets, so they become
            # ordinary gotos and never leave compiled code at all.
            targets = [t for t in self.cm.jump_tables.get(addr, []) if t in labels]
            if targets:
                self.w("    switch (np) {")
                for t in sorted(set(targets)):
                    if t <= addr:
                        self.w(f"      case 0x{t:x}u: "
                               f"if (g_fuel(c, 0x{t:x}u)) return; goto L_{t:x};")
                    else:
                        self.w(f"      case 0x{t:x}u: goto L_{t:x};")
                self.w("      default: break;")
                self.w("    }")
            # Whether one interpreted instruction can move the pc decides what
            # the guard costs elsewhere. A deferred vector op cannot branch, so
            # its "went somewhere unexpected" arm is unreachable -- and making
            # that arm halt instead of dispatch keeps the containing function
            # out of ios32_dispatch entirely, which is what lets the park-free
            # analysis hand it to guest threads. Scalar deferrals get the same
            # treatment only when the pc is not their destination.
            vec = op.startswith("VN_") or op.startswith("NEON") or op.startswith("VFP")
            branchy = op in ("TBB", "TBH", "UDF") or (not vec and (r.rd == 15 or r.rn == 15))
            if branchy:
                self.w(f"    if (np != 0x{addr + r.size:x}u) {{ ios32_dispatch(c, np); return; }} }}")
            else:
                self.w(f"    if (np != 0x{addr + r.size:x}u) {{ c->halted = 1; return; }} }}")
            return

        self.translated += 1
        cond = r.cond & IR.COND_MASK
        if cond != IR.COND_AL and cond != 15:
            self.w(f"  if (g_cond(c, {cond})) {{")
            for line in body:
                self.w(f"    {line}")
            self.w("  }")
        else:
            for line in body:
                self.w(f"  {line}")

    def _body(self, addr: int, r: IR.Record, fn_lo: int, fn_hi: int,
              labels: set[int]) -> list[str] | None:
        op = IR.OP_NAMES[r.op]
        setf = bool(r.flags & IR.IF_SETFLAGS)
        nxt = addr + r.size
        pcv = _pcval(addr, bool(r.flags & IR.IF_THUMB))

        if op in ("NOP", "PLD", "BARRIER", "CLREX"):
            return ["/* nop */"]

        # ---- moves
        if op in ("MOV", "MVN"):
            v = self._operand2(r, pcv)
            if v is None or r.rd == 15:
                return None
            carry = self._logic_carry(r) if setf else []
            if carry is None:
                return None
            out = [f"{_reg(r.rd)} = {v};" if op == "MOV" else f"{_reg(r.rd)} = ~({v});"]
            if setf:
                out.append(f"g_nz(c, {_reg(r.rd)});")
                out.extend(carry)
            return out
        if op == "MOVW":
            return [f"{_reg(r.rd)} = 0x{r.imm & 0xFFFF:x}u;"]
        if op == "MOVT":
            return [f"{_reg(r.rd)} = ({_reg(r.rd)} & 0xffffu) | 0x{(r.imm & 0xFFFF) << 16:x}u;"]

        # ---- add / subtract, the only ops whose flags need the full carry
        if op in ("ADD", "SUB", "CMP", "CMN", "ADC", "SBC", "RSB"):
            b = self._operand2(r, pcv)
            if b is None:
                return None
            a = _reg(r.rn)
            if op == "RSB":
                a, b = b, a
            sub = op in ("SUB", "CMP", "SBC", "RSB")
            operand = f"~({b})" if sub else f"({b})"
            if op == "ADC":
                ci = "c->c"
            elif op in ("SBC",):
                ci = "c->c"
            else:
                ci = "1" if sub else "0"
            writes = op not in ("CMP", "CMN")
            flags = 1 if (setf or not writes) else 0
            expr = f"g_addc(c, {a}, {operand}, {ci}, {flags})"
            if not writes:
                return [f"(void){expr};"]
            if r.rd == 15:
                return None
            return [f"{_reg(r.rd)} = {expr};"]

        if op in ("AND", "ORR", "EOR", "BIC", "ORN", "TST", "TEQ"):
            b = self._operand2(r, pcv)
            if b is None:
                return None
            carry = self._logic_carry(r) if (setf or op in ("TST", "TEQ")) else []
            if carry is None:
                return None
            a = _reg(r.rn)
            expr = {
                "AND": f"({a} & {b})", "ORR": f"({a} | {b})", "EOR": f"({a} ^ {b})",
                "BIC": f"({a} & ~({b}))", "ORN": f"({a} | ~({b}))",
                "TST": f"({a} & {b})", "TEQ": f"({a} ^ {b})",
            }[op]
            if op in ("TST", "TEQ"):
                return [f"g_nz(c, {expr});", *carry]
            if r.rd == 15:
                return None
            out = [f"{_reg(r.rd)} = {expr};"]
            if setf:
                out.append(f"g_nz(c, {_reg(r.rd)});")
                out.extend(carry)
            return out

        # ---- shifts as standalone ops
        if op in ("LSL", "LSR", "ASR"):
            amt = (f"({_reg(r.rs)} & 0xff)" if (r.flags & IR.IF_SHIFT_BY_REG)
                   else str(r.shift_amt))
            v = _reg(r.rm)
            if op == "LSL":
                expr = f"(({amt}) >= 32 ? 0u : ({v} << ({amt})))"
            elif op == "LSR":
                expr = f"(({amt}) >= 32 ? 0u : ({v} >> ({amt})))"
            else:
                expr = f"((uint32_t)((int32_t){v} >> (({amt}) >= 32 ? 31 : ({amt}))))"
            out = [f"{_reg(r.rd)} = {expr};"]
            if setf:
                out.append(f"g_nz(c, {_reg(r.rd)});")
            return out

        # ---- multiply
        if op == "MUL":
            out = [f"{_reg(r.rd)} = {_reg(r.rn)} * {_reg(r.rm)};"]
            if setf:
                out.append(f"g_nz(c, {_reg(r.rd)});")
            return out
        if op == "MLA":
            return [f"{_reg(r.rd)} = {_reg(r.rn)} * {_reg(r.rm)} + {_reg(r.rs)};"]
        if op == "MLS":
            return [f"{_reg(r.rd)} = {_reg(r.rs)} - {_reg(r.rn)} * {_reg(r.rm)};"]
        if op in ("UMULL", "SMULL"):
            cast = "(uint64_t)" if op == "UMULL" else "(int64_t)(int32_t)"
            return [
                f"{{ uint64_t p = (uint64_t)({cast}{_reg(r.rn)} * "
                f"{cast}{_reg(r.rm)});",
                f"  {_reg(r.rd)} = (uint32_t)p; {_reg(r.rs)} = (uint32_t)(p >> 32); }}",
            ]
        if op == "UDIV":
            return [f"{_reg(r.rd)} = {_reg(r.rm)} ? {_reg(r.rn)} / {_reg(r.rm)} : 0u;"]
        if op == "SDIV":
            return [
                f"{_reg(r.rd)} = {_reg(r.rm)} ? (uint32_t)((int32_t){_reg(r.rn)} / "
                f"(int32_t){_reg(r.rm)}) : 0u;"
            ]

        # ---- extension and bitfield
        if op in ("UXTB", "UXTH", "SXTB", "SXTH"):
            v = _reg(r.rm)
            if r.shift_type == IR.SH_ROR and r.shift_amt:
                v = f"g_ror({v}, {r.shift_amt})"
            expr = {
                "UXTB": f"({v} & 0xffu)", "UXTH": f"({v} & 0xffffu)",
                "SXTB": f"((uint32_t)(int32_t)(int8_t)({v} & 0xffu))",
                "SXTH": f"((uint32_t)(int32_t)(int16_t)({v} & 0xffffu))",
            }[op]
            return [f"{_reg(r.rd)} = {expr};"]
        if op in ("UXTB16", "SXTB16", "UXTAB16", "SXTAB16"):
            v = _reg(r.rm)
            if r.shift_type == IR.SH_ROR and r.shift_amt:
                v = f"g_ror({v}, {r.shift_amt})"
            cast = ("(uint32_t)(int32_t)(int8_t)"
                    if op in ("SXTB16", "SXTAB16") else "")
            lo, hi = f"{cast}(t & 0xffu)", f"{cast}((t >> 16) & 0xffu)"
            if op in ("UXTAB16", "SXTAB16"):
                # Each halfword accumulates on its own, so a carry out of the
                # low one is dropped rather than reaching the high one.
                lo = f"{lo} + ({_reg(r.rn)} & 0xffffu)"
                hi = f"{hi} + ({_reg(r.rn)} >> 16)"
            return [f"{{ uint32_t t = {v}; {_reg(r.rd)} = "
                    f"(({lo}) & 0xffffu) | ((({hi}) & 0xffffu) << 16); }}"]
        if op == "CLZ":
            return [
                f"{_reg(r.rd)} = {_reg(r.rm)} ? (uint32_t)__builtin_clz({_reg(r.rm)}) : 32u;"
            ]
        if op == "REV":
            return [f"{_reg(r.rd)} = __builtin_bswap32({_reg(r.rm)});"]
        if op in ("BFI", "BFC"):
            lsb, width = r.imm & 0xFF, (r.imm >> 8) & 0xFF
            if width == 0 or lsb + width > 32:
                return None
            mask = (((1 << width) - 1) << lsb) & 0xFFFFFFFF
            src = f"({_reg(r.rm)} << {lsb})" if op == "BFI" else "0u"
            return [f"{_reg(r.rd)} = ({_reg(r.rd)} & 0x{(~mask) & 0xFFFFFFFF:x}u) | "
                    f"({src} & 0x{mask:x}u);"]

        if op in ("UBFX", "SBFX"):
            lsb, width = r.imm & 0xFF, (r.imm >> 8) & 0xFF
            if width == 0 or lsb + width > 32:
                return None
            mask = (1 << width) - 1
            expr = f"(({_reg(r.rm)} >> {lsb}) & 0x{mask:x}u)"
            if op == "SBFX":
                sh = 32 - width
                expr = f"((uint32_t)((int32_t)({expr} << {sh}) >> {sh}))"
            return [f"{_reg(r.rd)} = {expr};"]

        # ---- memory
        # A load into pc is a computed jump -- the symbol stubs are exactly
        # this -- so read the target and hand it to the dispatcher.
        if op == "LDR" and r.rd == 15:
            a = self._addr(r, pcv)
            if a is None:
                return None
            return [f"ios32_dispatch(c, g_r32({a}) & ~1u); return;"]

        if op in ("LDRD", "STRD"):
            a = self._addr(r, pcv)
            if a is None or r.rd == 15 or r.rs == 15:
                return None
            out = [f"{{ uint32_t ea = {a};"]
            out += ["  " + w for w in self._writeback_value(r)]
            if op == "LDRD":
                out.append(f"  {_reg(r.rd)} = g_r32(ea);")
                out.append(f"  {_reg(r.rs)} = g_r32(ea + 4);")
            else:
                out.append(f"  g_w32(ea, {_reg(r.rd)});")
                out.append(f"  g_w32(ea + 4, {_reg(r.rs)});")
            out += ["  " + w for w in self._writeback(r)]
            out.append("}")
            return out

        loads = {"LDR": "g_r32", "LDRB": "g_r8", "LDRH": "g_r16"}
        stores = {"STR": "g_w32", "STRB": "g_w8", "STRH": "g_w16"}
        if op in loads or op in stores or op in ("LDRSB", "LDRSH"):
            a = self._addr(r, pcv)
            if a is None or r.rd == 15:
                return None
            out = [f"{{ uint32_t ea = {a};"]
            out += ["  " + w for w in self._writeback_value(r)]
            if op in loads:
                out.append(f"  {_reg(r.rd)} = {loads[op]}(ea);")
            elif op == "LDRSB":
                out.append(f"  {_reg(r.rd)} = (uint32_t)(int32_t)(int8_t)g_r8(ea);")
            elif op == "LDRSH":
                out.append(f"  {_reg(r.rd)} = (uint32_t)(int32_t)(int16_t)g_r16(ea);")
            else:
                cast = {"STR": "", "STRB": "(uint8_t)", "STRH": "(uint16_t)"}[op]
                out.append(f"  {stores[op]}(ea, {cast}{_reg(r.rd)});")
            out += ["  " + w for w in self._writeback(r)]
            out.append("}")
            return out

        if op in ("LDM", "STM"):
            regs = [i for i in range(16) if r.imm & (1 << i)]
            if not regs or r.rn == 15:
                return None
            count = len(regs)
            decrement = r.extra in (IR.LDM_DA, IR.LDM_DB)
            before = r.extra in (IR.LDM_IB, IR.LDM_DB)
            base = _reg(r.rn)
            if not decrement:
                start = f"({base} + 4)" if before else base
            else:
                start = (f"({base} - {count * 4})" if before
                         else f"({base} - {count * 4} + 4)")
            out = [f"{{ uint32_t ea = {start};"]
            returns = False
            for i in regs:
                if op == "LDM":
                    if i == 15:
                        out.append("  { uint32_t t = g_r32(ea); ea += 4;")
                        returns = True
                        continue
                    out.append(f"  {_reg(i)} = g_r32(ea); ea += 4;")
                else:
                    out.append(f"  g_w32(ea, {_reg(i)}); ea += 4;")
            if r.flags & IR.IF_WRITEBACK:
                delta = -count * 4 if decrement else count * 4
                out.append(f"  {base} = {base} + {delta};")
            if returns:
                # A pop into pc is a return, and the popped value says where
                # to. Recording it in r15 is what makes returns honest: a body
                # entered at a loop head has no meaningful lr to fall back on,
                # and even a call-entered body may leave by tail call.
                out.append("  g_setpc(c, t); return; }")
            out.append("}")
            return out

        # ---- control flow
        # Every backward goto pays a fuel check first. Compiled code has no
        # step count, so without this a guest spin-wait -- a loop polling a
        # flag another cooperative thread must set -- runs for ever inside one
        # compiled body, and the scheduler that would have run the other
        # thread is exactly what it is starving. The check is two instructions
        # in the common case, and out of fuel is not an error: the interpreter
        # resumes at the loop target with the registers the body just wrote.
        if op == "B":
            t = r.imm & ~1
            if fn_lo <= t < fn_hi and t in labels:
                if t <= addr:
                    return [f"if (g_fuel(c, 0x{t:x}u)) return;", f"goto L_{t:x};"]
                return [f"goto L_{t:x};"]
            return [f"{self._call(t)} return;"]
        if op in ("BL", "BLX_IMM"):
            t = r.imm & ~1
            lr = (nxt | 1) if (r.flags & IR.IF_THUMB) else nxt
            table = self.cm.jump_tables.get(addr)
            if table is not None:
                return self._switch_helper(addr, lr, table, fn_lo, fn_hi, labels)
            return [f"c->r[14] = 0x{lr:x}u;", self._call(t)]
        if op == "BX":
            if r.rm == 14:
                return ["g_setpc(c, c->r[14]); return;"]
            return [f"ios32_dispatch(c, {_reg(r.rm)} & ~1u); return;"]
        if op == "BLX_REG":
            lr = (nxt | 1) if (r.flags & IR.IF_THUMB) else nxt
            # The halted check is what lets a dispatch that unwound -- a park,
            # an untranslated target, an empty fuel tank -- fold this frame
            # too, instead of running on into the code after the call.
            return [
                f"{{ uint32_t t = {_reg(r.rm)} & ~1u;",
                f"  c->r[14] = 0x{lr:x}u; ios32_dispatch(c, t);",
                "  if (c->halted) return; }",
            ]
        if op in ("CBZ", "CBNZ"):
            t = r.imm & ~1
            test = "==" if op == "CBZ" else "!="
            if fn_lo <= t < fn_hi and t in labels:
                fuel = f"if (g_fuel(c, 0x{t:x}u)) return; " if t <= addr else ""
                target = f"{fuel}goto L_{t:x};"
            else:
                target = f"{self._call(t)} return;"
            return [f"if ({_reg(r.rn)} {test} 0) {{ {target} }}"]

        fp = self._fp_body(op, r, pcv)
        if fp is not None:
            return fp
        return self._neon_body(op, r)

    # ------------------------------------------------------------ scalar FP

    # The instructions FPSCR's length applies to, which is the same list
    # Interpreter::fpOp expands. Everything else -- loads, stores, compares,
    # the transfers to and from core registers -- is scalar whatever the
    # length says, and stays compiled even inside a function that sets one.
    _FP_VECTORISABLE = frozenset((
        "VMOV_REG", "VMOV_IMM", "VADD", "VSUB", "VMUL", "VNMUL", "VDIV",
        "VMLA", "VMLS", "VNMLA", "VNMLS", "VNEG", "VABS", "VSQRT",
    ))

    def _fp_body(self, op: str, r: IR.Record, pcv: int) -> list[str] | None:
        dbl = bool(r.extra & IR.FP_DOUBLE)
        rd, rn, rm = r.rd, r.rn, r.rm

        if getattr(self, "fn_sets_fpscr", False) and op in self._FP_VECTORISABLE:
            return None

        if op in ("VLDR", "VSTR"):
            if r.flags & IR.IF_ABSOLUTE:
                ea = f"0x{r.imm:x}u"
            elif r.rn == 15:
                return None
            else:
                sign = "-" if (r.flags & IR.IF_SUBTRACT) else "+"
                ea = f"({_reg(r.rn)} {sign} 0x{r.imm:x}u)"
            if op == "VLDR":
                return ([f"c->d[{rd}] = g_r64({ea});"] if dbl
                        else [f"g_setsb(c, {rd}, g_r32({ea}));"])
            return ([f"g_w64({ea}, c->d[{rd}]);"] if dbl
                    else [f"g_w32({ea}, g_sb(c, {rd}));"])

        if op in ("VLDM", "VSTM"):
            count, first = r.shift_amt, r.imm
            width = 8 if dbl else 4
            total = count * width
            start = (f"({_reg(r.rn)} - {total})" if (r.flags & IR.IF_SUBTRACT)
                     else _reg(r.rn))
            out = [f"{{ uint32_t ea = {start};"]
            for i in range(count):
                reg = (first + i) & 31
                if op == "VLDM":
                    out.append(f"  c->d[{reg}] = g_r64(ea);" if dbl
                               else f"  g_setsb(c, {reg}, g_r32(ea));")
                else:
                    out.append(f"  g_w64(ea, c->d[{reg}]);" if dbl
                               else f"  g_w32(ea, g_sb(c, {reg}));")
                out.append(f"  ea += {width};")
            if r.flags & IR.IF_WRITEBACK:
                delta = -total if (r.flags & IR.IF_SUBTRACT) else total
                out.append(f"  {_reg(r.rn)} = {_reg(r.rn)} + {delta};")
            out.append("}")
            return out

        if op == "VMOV_REG":
            return ([f"c->d[{rd}] = c->d[{rm}];"] if dbl
                    else [f"g_setsb(c, {rd}, g_sb(c, {rm}));"])
        if op == "VMOV_IMM":
            # The VFP 8-bit immediate only ever sets the top of the value, so a
            # double literal's low word is zero by construction.
            return ([f"c->d[{rd}] = 0x{r.imm:x}ull << 32;"] if dbl
                    else [f"g_setsb(c, {rd}, 0x{r.imm:x}u);"])
        if op == "VMOV_S_TO_CORE":
            return [f"{_reg(rd)} = g_sb(c, {rm});"]
        if op == "VMOV_CORE_TO_S":
            return [f"g_setsb(c, {rd}, {_reg(rm)});"]
        if op == "VMOV_D_TO_CORES":
            return [f"{_reg(rd)} = (uint32_t)c->d[{rm}];",
                    f"{_reg(r.rs)} = (uint32_t)(c->d[{rm}] >> 32);"]
        if op == "VMOV_CORES_TO_D":
            return [f"c->d[{rd}] = {_reg(rn)} | ((uint64_t){_reg(rm)} << 32);"]

        arith = {"VADD": "+", "VSUB": "-", "VMUL": "*", "VDIV": "/"}
        if op in arith:
            o = arith[op]
            if dbl:
                return [f"g_setdf(c, {rd}, g_df(c, {rn}) {o} g_df(c, {rm}));"]
            return [f"g_setsf(c, {rd}, g_sf(c, {rn}) {o} g_sf(c, {rm}));"]
        if op == "VNMUL":
            return ([f"g_setdf(c, {rd}, -(g_df(c, {rn}) * g_df(c, {rm})));"] if dbl
                    else [f"g_setsf(c, {rd}, -(g_sf(c, {rn}) * g_sf(c, {rm})));"])
        if op in ("VMLA", "VMLS"):
            o = "+" if op == "VMLA" else "-"
            if dbl:
                return [f"g_setdf(c, {rd}, g_df(c, {rd}) {o} "
                        f"g_df(c, {rn}) * g_df(c, {rm}));"]
            return [f"g_setsf(c, {rd}, g_sf(c, {rd}) {o} "
                    f"g_sf(c, {rn}) * g_sf(c, {rm}));"]
        if op in ("VNMLA", "VNMLS"):
            # ARM's FPAdd(-d, -p) and FPAdd(-d, p): an exact cancellation is
            # +0, where -(d + p) would be -0.
            neg = "-" if op == "VNMLA" else ""
            if dbl:
                return [f"g_setdf(c, {rd}, -g_df(c, {rd}) + "
                        f"{neg}(g_df(c, {rn}) * g_df(c, {rm})));"]
            return [f"g_setsf(c, {rd}, -g_sf(c, {rd}) + "
                    f"{neg}(g_sf(c, {rn}) * g_sf(c, {rm})));"]
        if op in ("VFMA", "VFMS", "VFNMA", "VFNMS"):
            # These are fused, so the product must reach the sum unrounded;
            # written out as `a * b + c` the C compiler is free to round it
            # first and free not to, which is a different answer either way.
            get = "g_df" if dbl else "g_sf"
            fma = "__builtin_fma" if dbl else "__builtin_fmaf"
            mul = f"{'-' if op in ('VFMS', 'VFNMA') else ''}{get}(c, {rn})"
            acc = f"{'-' if op in ('VFNMA', 'VFNMS') else ''}{get}(c, {rd})"
            put = "g_setdf" if dbl else "g_setsf"
            return [f"{put}(c, {rd}, {fma}({mul}, {get}(c, {rm}), {acc}));"]
        if op in ("VNEG", "VABS", "VSQRT"):
            fn = {"VNEG": "-", "VABS": "", "VSQRT": ""}[op]
            if op == "VNEG":
                return ([f"g_setdf(c, {rd}, -g_df(c, {rm}));"] if dbl
                        else [f"g_setsf(c, {rd}, -g_sf(c, {rm}));"])
            call = "__builtin_fabs" if op == "VABS" else "__builtin_sqrt"
            if dbl:
                return [f"g_setdf(c, {rd}, {call}(g_df(c, {rm})));"]
            return [f"g_setsf(c, {rd}, (float){call}(g_sf(c, {rm})));"]

        if op == "VCVT":
            dst, src = (r.extra >> 4) & 3, (r.extra >> 1) & 3
            get = {IR.FPK_F32: f"(double)g_sf(c, {rm})",
                   IR.FPK_F64: f"g_df(c, {rm})",
                   IR.FPK_S32: f"(double)(int32_t)g_sb(c, {rm})",
                   IR.FPK_U32: f"(double)g_sb(c, {rm})"}[src]
            put = {IR.FPK_F32: f"g_setsf(c, {rd}, (float)(v));",
                   IR.FPK_F64: f"g_setdf(c, {rd}, (v));",
                   IR.FPK_S32: f"g_setsb(c, {rd}, g_f2s(v));",
                   IR.FPK_U32: f"g_setsb(c, {rd}, g_f2u(v));"}[dst]
            # vcvtr rounds by FPSCR's mode first.
            if r.extra & IR.FP_CVT_FPSCR_ROUND:
                get = f"g_round_fpscr(c, {get})"
            return [f"{{ double v = {get}; {put} }}"]

        if op == "VCMP":
            other = ("0.0" if (r.extra & IR.FP_CMP_ZERO)
                     else (f"g_df(c, {rm})" if dbl else f"(double)g_sf(c, {rm})"))
            a = f"g_df(c, {rn})" if dbl else f"(double)g_sf(c, {rn})"
            return [f"g_fcmp(c, {a}, {other});"]
        if op == "VMRS":
            return ["g_vmrs(c);"]
        return None

    # ----------------------------------------------------------------- NEON

    def _neon_body(self, op: str, r: IR.Record) -> list[str] | None:
        if not op.startswith("VN_"):
            return None
        # IOS32_NO_NEON_LOWER=1 sends every vector instruction to the
        # interpreter instead of translating it. Nothing needs it in a normal
        # build; it exists because the interpreter is the reference, and
        # rebuilding with this set answers "is the difference in a vector
        # emitter or in the scalar code around it" in one run rather than a
        # dozen bisections.
        if os.environ.get("IOS32_NO_NEON_LOWER"):
            return None
        e = r.extra
        esize = 1 << ((e >> 1) & 3)
        kind = (e >> 3) & 3
        nbytes = 16 if (e & IR.NEON_QUAD) else 8
        lanes = nbytes // esize

        if op in ("VN_LD1", "VN_ST1"):
            out = [f"{{ uint32_t ea = {_reg(r.rn)};"]
            for i in range(r.shift_amt):
                reg = (r.imm + i) & 31
                out.append(f"  c->d[{reg}] = g_r64(ea);" if op == "VN_LD1"
                           else f"  g_w64(ea, c->d[{reg}]);")
                out.append("  ea += 8;")
            if r.flags & IR.IF_WRITEBACK:
                if r.rm == IR.NO_REG:
                    out.append(f"  {_reg(r.rn)} = ea;")
                else:
                    # Register post-index: the base moves by the register, not
                    # by the number of bytes transferred.
                    out.append(f"  {_reg(r.rn)} += {_reg(r.rm)};")
            out.append("}")
            return out

        if op in ("VN_LD1_LANE", "VN_ST1_LANE"):
            # One element. The whole-register forms move eight bytes, which
            # here would take the lanes either side of this one with it. 71 of
            # these across three apps, and every one of them in a loop that
            # stores a scalar result out of a vector.
            rw = {1: ("g_r8", "g_w8", "uint8_t"), 2: ("g_r16", "g_w16", "uint16_t"),
                  4: ("g_r32", "g_w32", "uint32_t")}.get(esize)
            if rw is None:
                return None
            rd_, wr, cast = rw
            out = [f"{{ uint32_t ea = {_reg(r.rn)};"]
            if op == "VN_LD1_LANE":
                out.append(f"  g_setlane(g_vec(c, {r.rd}), {r.imm}, {esize}, "
                           f"{rd_}(ea));")
            else:
                out.append(f"  {wr}(ea, ({cast})g_lane(g_vec(c, {r.rd}), "
                           f"{r.imm}, {esize}));")
            if r.flags & IR.IF_WRITEBACK:
                if r.rm == IR.NO_REG:
                    out.append(f"  {_reg(r.rn)} = ea + {esize};")
                else:
                    out.append(f"  {_reg(r.rn)} += {_reg(r.rm)};")
            out.append("}")
            return out

        if op in ("VN_LDN_LANE", "VN_STN_LANE", "VN_LDN_DUP"):
            # One structure: element k to or from lane `imm` of register
            # rd + k*rs, or broadcast into every lane of it for the dup form.
            rw = {1: ("g_r8", "g_w8", "uint8_t"), 2: ("g_r16", "g_w16", "uint16_t"),
                  4: ("g_r32", "g_w32", "uint32_t"),
                  8: ("g_r64", "g_w64", "uint64_t")}.get(esize)
            if rw is None:
                return None
            rd_, wr, cast = rw
            out = [f"{{ uint32_t ea = {_reg(r.rn)};"]
            for k in range(r.shift_type):
                v = (r.rd + k * r.rs) & 31
                if op == "VN_STN_LANE":
                    out.append(f"  {wr}(ea, ({cast})g_lane(g_vec(c, {v}), {r.imm}, {esize}));")
                elif op == "VN_LDN_LANE":
                    out.append(f"  g_setlane(g_vec(c, {v}), {r.imm}, {esize}, {rd_}(ea));")
                else:
                    out.append(f"  {{ uint64_t x = {rd_}(ea);")
                    for lane in range(8 // esize):
                        out.append(f"    g_setlane(g_vec(c, {v}), {lane}, {esize}, x);")
                    out.append("  }")
                out.append(f"  ea += {esize};")
            if r.flags & IR.IF_WRITEBACK:
                if r.rm == IR.NO_REG:
                    out.append(f"  {_reg(r.rn)} = ea;")
                else:
                    out.append(f"  {_reg(r.rn)} += {_reg(r.rm)};")
            out.append("}")
            return out

        if op in ("VN_LDN", "VN_STN"):
            # De-interleaving. Memory holds whole structures back to back, so
            # consecutive elements go to *different* registers; the register
            # stride comes from which registers the assembler listed, and only
            # VLD2 has the two-pass form where the pairs are (list[0], list[2])
            # and (list[1], list[3]).
            rw = {1: ("g_r8", "g_w8", "uint8_t"), 2: ("g_r16", "g_w16", "uint16_t"),
                  4: ("g_r32", "g_w32", "uint32_t"),
                  8: ("g_r64", "g_w64", "uint64_t")}.get(esize)
            if rw is None:
                return None
            rd_, wr, cast = rw
            nstruct, inc = r.shift_type, r.rs
            passes = r.shift_amt // nstruct
            out = [f"{{ uint32_t ea = {_reg(r.rn)};"]
            for p in range(passes):
                for e in range(8 // esize):
                    for k in range(nstruct):
                        v = (r.imm + k * inc + p) & 31
                        if op == "VN_LDN":
                            out.append(f"  g_setlane(g_vec(c, {v}), {e}, {esize}, "
                                       f"{rd_}(ea));")
                        else:
                            out.append(f"  {wr}(ea, ({cast})g_lane(g_vec(c, {v}), "
                                       f"{e}, {esize}));")
                        out.append(f"  ea += {esize};")
            if r.flags & IR.IF_WRITEBACK:
                if r.rm == IR.NO_REG:
                    out.append(f"  {_reg(r.rn)} = ea;")
                else:
                    out.append(f"  {_reg(r.rn)} += {_reg(r.rm)};")
            out.append("}")
            return out

        if op == "VN_MOV":
            n = nbytes // 8
            return [f"c->d[{(r.rd + i) & 31}] = c->d[{(r.rm + i) & 31}];"
                    for i in range(n)]
        if op == "VN_MOVI":
            v = r.imm | (r.imm << 32) if esize == 8 else r.imm
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, 0x{v:x}ull);")
            out.append("}")
            return out
        if op == "VN_FROM_CORE":
            # Lowered rather than left to ios32_interpreter_one because these come in
            # pairs inside FMOD's per-sample mixing loop, where one interpreted
            # instruction per lane is the whole cost of the mix.
            return [f"g_setlane(g_vec(c, {r.rd}), {r.imm}, {esize}, "
                    f"{_reg(r.rm)});"]
        if op == "VN_DUP":
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd}); uint64_t v = {_reg(r.rm)};"]
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, v);")
            out.append("}")
            return out
        if op == "VN_DUP_LANE":
            # The lane is read first: source and destination overlap for an
            # in-place broadcast.
            out = [f"{{ uint64_t v = g_lane(g_vec(c, {r.rm}), {r.imm}, {esize});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, v);")
            out.append("}")
            return out

        if op in ("VN_AND", "VN_ORR", "VN_EOR", "VN_BIC"):
            o = {"VN_AND": "&", "VN_ORR": "|", "VN_EOR": "^", "VN_BIC": "& ~"}[op]
            return [f"c->d[{(r.rd + i) & 31}] = c->d[{(r.rn + i) & 31}] {o} "
                    f"c->d[{(r.rm + i) & 31}];" for i in range(nbytes // 8)]
        if op in ("VN_ORR_IMM", "VN_BIC_IMM"):
            # The destination is the source too: these set or clear bits in
            # what is already there. Emitting them as a move would replace it.
            o = "|" if op == "VN_ORR_IMM" else "& ~"
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, "
                           f"g_lane(d, {i}, {esize}) {o} 0x{r.imm:x}ull);")
            out.append("}")
            return out
        if op == "VN_MVN":
            return [f"c->d[{(r.rd + i) & 31}] = ~c->d[{(r.rm + i) & 31}];"
                    for i in range(nbytes // 8)]
        if op == "VN_BSL":
            # The destination is the mask, and each 64-bit chunk is read before
            # the same chunk is written, so this needs no temporary.
            out = []
            for i in range(nbytes // 8):
                d, n, m = ((r.rd + i) & 31, (r.rn + i) & 31, (r.rm + i) & 31)
                out.append(f"c->d[{d}] = (c->d[{n}] & c->d[{d}]) | "
                           f"(c->d[{m}] & ~c->d[{d}]);")
            return out

        if op == "VN_EXT":
            # A window `imm` bytes into rn:rm read end to end. Through a
            # temporary because the destination is regularly one of the two.
            off = r.imm
            if off == 0:
                # The window has not moved, so the result is the *first*
                # operand outright and the second contributes nothing.
                return [f"c->d[{(r.rd + i) & 31}] = c->d[{(r.rn + i) & 31}];"
                        for i in range(nbytes // 8)]
            return [f"{{ uint8_t t[{nbytes}];",
                    f"  memcpy(t, g_vec(c, {r.rn}) + {off}, {nbytes - off});",
                    f"  memcpy(t + {nbytes - off}, g_vec(c, {r.rm}), {off});",
                    f"  memcpy(g_vec(c, {r.rd}), t, {nbytes}); }}"]

        if op == "VN_ZIP":
            # Both registers are read and both are written, so both results are
            # built before either is stored. Element j of the interleaved
            # sequence comes from rd when j is even and rm when it is odd, and
            # the sequence's low half lands back in rd, its high half in rm.
            out = [f"{{ uint8_t* a = g_vec(c, {r.rd}); uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t ta[{nbytes}], tb[{nbytes}];"]
            for j in range(lanes * 2):
                src = "a" if j % 2 == 0 else "b"
                dst, di = ("ta", j) if j < lanes else ("tb", j - lanes)
                out.append(f"  g_setlane({dst}, {di}, {esize}, "
                           f"g_lane({src}, {j // 2}, {esize}));")
            out.append(f"  memcpy(a, ta, {nbytes}); memcpy(b, tb, {nbytes}); }}")
            return out

        if op == "VN_SWP":
            # Whole registers, so this is bytes rather than lanes.
            return [f"{{ uint8_t* a = g_vec(c, {r.rd}); uint8_t* b = g_vec(c, {r.rm});",
                    f"  uint8_t t[{nbytes}]; memcpy(t, a, {nbytes});",
                    f"  memcpy(a, b, {nbytes}); memcpy(b, t, {nbytes}); }}"]

        if op == "VN_TRN":
            out = [f"{{ uint8_t* a = g_vec(c, {r.rd}); uint8_t* b = g_vec(c, {r.rm});"]
            for e in range(0, lanes - 1, 2):
                out.append(f"  {{ uint64_t t = g_lane(a, {e + 1}, {esize});"
                           f" g_setlane(a, {e + 1}, {esize}, g_lane(b, {e}, {esize}));"
                           f" g_setlane(b, {e}, {esize}, t); }}")
            out.append("}")
            return out

        if op == "VN_REV":
            per = (1 << ((e >> 5) & 3)) // esize
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for i in range(lanes):
                src = (i // per) * per + (per - 1 - (i % per))
                out.append(f"  t[{i}] = g_lane(a, {src}, {esize});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_MOVN":
            # Truncating narrow: the D destination is half of the Q source, so
            # every lane is read before any is stored.
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint64_t t[{8 // esize}];"]
            for i in range(8 // esize):
                out.append(f"  t[{i}] = g_lane(a, {i}, {esize * 2});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(8 // esize):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_PADD":
            # Horizontal: rn's adjacent pairs fill the low half of the result
            # and rm's the high half. `vpadd.f32 d18, d19, d18` names its own
            # second source as the destination, so nothing may be stored until
            # both have been read.
            h = lanes // 2
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for src, base in (("a", 0), ("b", h)):
                for i in range(h):
                    lo = f"g_lane({src}, {2 * i}, {esize})"
                    hi = f"g_lane({src}, {2 * i + 1}, {esize})"
                    out.append(
                        f"  t[{base + i}] = g_f2bits(g_bits2f({lo}) + g_bits2f({hi}));"
                        if kind == 3 else f"  t[{base + i}] = {lo} + {hi};")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_CMP":
            # A true lane is every bit set, never one. Lane i depends only on
            # lane i, so an in-place destination is safe.
            pred = (e >> 5) & 7
            cop = {IR.NCMP_EQ: "==", IR.NCMP_GE: ">=", IR.NCMP_GT: ">",
                   IR.NCMP_LE: "<=", IR.NCMP_LT: "<"}.get(pred)
            if cop is None:
                return None
            zero = r.rm == IR.NO_REG
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});"]
            if not zero:
                out.append(f"  const uint8_t* b = g_vec(c, {r.rm});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                if kind == 3:
                    x = f"g_bits2f(g_lane(a, {i}, {esize}))"
                    y = "0.0f" if zero else f"g_bits2f(g_lane(b, {i}, {esize}))"
                elif kind == 1:
                    x = f"g_sext(g_lane(a, {i}, {esize}), {esize})"
                    y = "0" if zero else f"g_sext(g_lane(b, {i}, {esize}), {esize})"
                else:
                    x = f"g_lane(a, {i}, {esize})"
                    y = "0" if zero else f"g_lane(b, {i}, {esize})"
                out.append(f"  g_setlane(d, {i}, {esize}, "
                           f"({x} {cop} {y}) ? ~(uint64_t)0 : 0);")
            out.append("}")
            return out

        if op == "VN_TST":
            # A comparison in all but name, so a true lane is every bit set
            # rather than one -- the vbsl after it selects on the whole lane.
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, "
                           f"(g_lane(a, {i}, {esize}) & g_lane(b, {i}, {esize}))"
                           f" ? ~(uint64_t)0 : 0);")
            out.append("}")
            return out

        if op in ("VN_QADD", "VN_QSUB"):
            # Saturating: the clamp is the whole difference from the plain
            # forms, and it only ever shows at the ends -- which for the
            # `vqsub.u8` in Unity's blend is every channel that goes under
            # black and would otherwise come back white.
            o = "+" if op == "VN_QADD" else "-"
            signed = kind == 1
            sat = "g_sat_s" if signed else "g_sat_u"

            def wide(reg: str, i: int) -> str:
                return (f"(__int128)g_sext(g_lane({reg}, {i}, {esize}), {esize})"
                        if signed else f"(__int128)g_lane({reg}, {i}, {esize})")

            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, "
                           f"{sat}({wide('a', i)} {o} {wide('b', i)}, {esize}));")
            out.append("}")
            return out

        if op == "VN_SHR":
            # Truncating, and the top bits come from the sign only where the
            # datatype named one. A shift by the whole element width has an
            # encoding; shifting a 64-bit value by 64 does not.
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                if kind == 1:
                    v = (f"(uint64_t)(g_sext(g_lane(a, {i}, {esize}), {esize}) >> "
                         f"{min(r.imm, 63)})")
                else:
                    v = ("0" if r.imm >= 64
                         else f"(g_lane(a, {i}, {esize}) >> {r.imm})")
                out.append(f"  g_setlane(d, {i}, {esize}, {v});")
            out.append("}")
            return out

        if op in ("VN_QRSHRN", "VN_QSHRN"):
            # Round, then narrow, then clamp -- in that order, because
            # clamping before the shift would pin every value that is merely
            # wide until the shift makes it fit. `shift_amt` says which pair of
            # ends: 0 signed to signed, 1 unsigned to unsigned, 2 signed to
            # unsigned. The D destination is half of the Q source, so every
            # lane is computed before any is stored.
            # VN_QSHRN is the same without the rounding.
            src = esize * 2
            src_signed = r.shift_amt != 1
            sat = "g_sat_u" if r.shift_amt else "g_sat_s"
            half = 1 << (r.imm - 1) if op == "VN_QRSHRN" else 0
            count = 8 // esize
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                v = (f"(__int128)g_sext(g_lane(a, {i}, {src}), {src})" if src_signed
                     else f"(__int128)g_lane(a, {i}, {src})")
                out.append(f"  t[{i}] = {sat}(({v} + {half}) >> {r.imm}, {esize});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_QDMULH", "VN_QRDMULH"):
            # The high half of twice the product, clamped; see the interpreter.
            bylane = bool(e & IR.NEON_BYLANE)
            bits = esize * 8
            rnd = f" + ((__int128)1 << {bits - 1})" if op == "VN_QRDMULH" else ""
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for i in range(lanes):
                x = f"(__int128)g_sext(g_lane(a, {i}, {esize}), {esize})"
                y = f"(__int128)g_sext(g_lane(b, {r.imm if bylane else i}, {esize}), {esize})"
                out.append(f"  t[{i}] = g_sat_s((2 * {x} * {y}{rnd}) >> {bits}, {esize});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_QDMULL", "VN_QDMLAL", "VN_QDMLSL"):
            # Twice the product, widened and clamped, and for the accumulating
            # two clamped again into the wide destination.
            out_size = esize * 2
            count = 8 // esize
            bylane = bool(e & IR.NEON_BYLANE)
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                x = f"(__int128)g_sext(g_lane(a, {i}, {esize}), {esize})"
                y = f"(__int128)g_sext(g_lane(b, {r.imm if bylane else i}, {esize}), {esize})"
                p = f"(__int128)g_sext(g_sat_s(2 * {x} * {y}, {out_size}), {out_size})"
                if op == "VN_QDMULL":
                    out.append(f"  t[{i}] = (uint64_t){p};")
                else:
                    o = "+" if op == "VN_QDMLAL" else "-"
                    acc = f"(__int128)g_sext(g_lane(d, {i}, {out_size}), {out_size})"
                    out.append(f"  t[{i}] = g_sat_s({acc} {o} {p}, {out_size});")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {out_size}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_ABDL", "VN_ABAL", "VN_ABA"):
            # |a - b|, widened for the first two; the accumulating two add it
            # to what the destination holds, wrapping.
            wide = op != "VN_ABA"
            out_size = esize * 2 if wide else esize
            count = 8 // esize if wide else lanes
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                if kind == 1:
                    x = f"g_sext(g_lane(a, {i}, {esize}), {esize})"
                    y = f"g_sext(g_lane(b, {i}, {esize}), {esize})"
                else:
                    x = f"(int64_t)g_lane(a, {i}, {esize})"
                    y = f"(int64_t)g_lane(b, {i}, {esize})"
                diff = f"(uint64_t)({x} > {y} ? {x} - {y} : {y} - {x})"
                acc = f"g_lane(d, {i}, {out_size}) + " if op != "VN_ABDL" else ""
                out.append(f"  t[{i}] = {acc}{diff};")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {out_size}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_CVT_F16":
            # Through the C half type, which rounds to nearest even.
            if r.imm == 0:
                out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});", "  uint64_t t[4];"]
                for i in range(4):
                    out.append(f"  {{ uint16_t hb = (uint16_t)g_lane(a, {i}, 2); __fp16 h; "
                               f"memcpy(&h, &hb, 2); t[{i}] = g_f2bits((float)h); }}")
                out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
                for i in range(4):
                    out.append(f"  g_setlane(d, {i}, 4, t[{i}]);")
            else:
                out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});", "  uint64_t t[4];"]
                for i in range(4):
                    out.append(f"  {{ __fp16 h = (__fp16)g_bits2f(g_lane(a, {i}, 4)); uint16_t hb; "
                               f"memcpy(&hb, &h, 2); t[{i}] = hb; }}")
                out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
                for i in range(4):
                    out.append(f"  g_setlane(d, {i}, 2, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_CLZ", "VN_CLS", "VN_CNT", "VN_QABS", "VN_QNEG"):
            bits = esize * 8
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for i in range(lanes):
                v = f"g_lane(a, {i}, {esize})"
                if op == "VN_CLZ":
                    expr = (f"({v} == 0 ? {bits} : (uint64_t)__builtin_clzll({v}) - {64 - bits})")
                elif op == "VN_CLS":
                    # the bits below the top one that match it: clz of the lane
                    # xor'd with itself shifted, less the sign bit's own place
                    x = f"(({v} ^ ({v} >> 1)) & {hex((1 << (bits - 1)) - 1)}ull)"
                    expr = (f"({x} == 0 ? {bits - 1} : (uint64_t)__builtin_clzll({x}) - {64 - bits + 1})")
                elif op == "VN_CNT":
                    expr = f"(uint64_t)__builtin_popcountll({v})"
                else:
                    s = f"(__int128)g_sext({v}, {esize})"
                    val = f"-{s}" if op == "VN_QNEG" else f"({s} < 0 ? -{s} : {s})"
                    expr = f"g_sat_s({val}, {esize})"
                out.append(f"  t[{i}] = {expr};")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_MULL", "VN_MLAL", "VN_MLSL"):
            # Widening: the product keeps every bit, which is the whole reason
            # an IDCT reaches for it. Through a temporary for the same reason
            # VN_ADDL is -- the wide destination is the register pair the
            # narrow sources live in, and the accumulating forms read it too.
            out_size = esize * 2
            count = 8 // esize
            signed = kind == 1
            bylane = bool(e & IR.NEON_BYLANE)
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});",
                   f"  uint64_t t[{count}];"]
            if bylane:
                bs = (f"(uint64_t)g_sext(g_lane(b, {r.imm}, {esize}), {esize})"
                      if signed else f"g_lane(b, {r.imm}, {esize})")
                out.append(f"  const uint64_t bs = {bs};")
            for i in range(count):
                av = (f"(uint64_t)g_sext(g_lane(a, {i}, {esize}), {esize})" if signed
                      else f"g_lane(a, {i}, {esize})")
                bv = ("bs" if bylane else
                      (f"(uint64_t)g_sext(g_lane(b, {i}, {esize}), {esize})" if signed
                       else f"g_lane(b, {i}, {esize})"))
                prod = f"({av} * {bv})"
                if op == "VN_MULL":
                    out.append(f"  t[{i}] = {prod};")
                else:
                    o = "+" if op == "VN_MLAL" else "-"
                    out.append(f"  t[{i}] = g_lane(d, {i}, {out_size}) {o} {prod};")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {out_size}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_RECPS", "VN_RSQRTS"):
            # Newton-Raphson refinement of a reciprocal estimate. Infinity
            # against zero is what normalizing a zero-length vector reaches,
            # and there hardware returns the step's identity rather than the
            # NaN the arithmetic gives.
            ident, expr = (("2.0f", "2.0f - x * y") if op == "VN_RECPS"
                           else ("1.5f", "(3.0f - x * y) * 0.5f"))
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(nbytes // 4):
                out.append(
                    f"  {{ float x = g_bits2f(g_lane(a, {i}, 4)),"
                    f" y = g_bits2f(g_lane(b, {i}, 4));")
                out.append(
                    f"    g_setlane(d, {i}, 4, g_f2bits("
                    f"((x == 0.0f && __builtin_isinf(y)) || "
                    f"(__builtin_isinf(x) && y == 0.0f)) ? {ident} : ({expr}))); }}")
            out.append("}")
            return out

        binary = {"VN_ADD": "+", "VN_SUB": "-", "VN_MUL": "*"}
        # By-scalar forms broadcast one lane of rm; reading per-lane there
        # multiplies half the vector by the neighbouring register's bits. The
        # scalar is read before any write, because rm may alias rd.
        bylane = bool(e & IR.NEON_BYLANE)
        if op in binary and kind == 3:  # float lanes
            o = binary[op]
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd});",
                   f"  const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});"]
            if bylane:
                out.append(f"  const uint64_t bs = g_lane(b, {r.imm}, 4);")
            for i in range(lanes):
                bv = "bs" if bylane else f"g_lane(b, {i}, 4)"
                out.append(f"  g_setlane(d, {i}, 4, g_f2bits("
                           f"g_bits2f(g_lane(a, {i}, 4)) {o} "
                           f"g_bits2f({bv})));")
            out.append("}")
            return out
        if op in binary:
            o = binary[op]
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd});",
                   f"  const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});"]
            if bylane:
                out.append(f"  const uint64_t bs = g_lane(b, {r.imm}, {esize});")
            for i in range(lanes):
                bv = "bs" if bylane else f"g_lane(b, {i}, {esize})"
                out.append(f"  g_setlane(d, {i}, {esize}, "
                           f"g_lane(a, {i}, {esize}) {o} {bv});")
            out.append("}")
            return out

        if op in ("VN_RHADD", "VN_ADDL"):
            widen = op == "VN_ADDL"
            out_size = esize * 2 if widen else esize
            count = (8 // esize) if widen else lanes
            signed = kind == 1
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd});",
                   f"  const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});"]
            # The widening form writes twice the bytes it reads and its
            # destination is the register pair the sources live in, so every
            # lane is computed before any is stored. See OP_VN_ADDL in the
            # interpreter for what happens without it.
            if widen:
                out.append(f"  uint64_t t[{count}];")
            for i in range(count):
                av = (f"g_sext(g_lane(a, {i}, {esize}), {esize})" if signed
                      else f"g_lane(a, {i}, {esize})")
                bv = (f"g_sext(g_lane(b, {i}, {esize}), {esize})" if signed
                      else f"g_lane(b, {i}, {esize})")
                expr = (f"({av} + {bv})" if widen
                        else f"(({av} + {bv} + 1) >> 1)")  # rounding halving add
                if widen:
                    out.append(f"  t[{i}] = (uint64_t)({expr});")
                else:
                    out.append(f"  g_setlane(d, {i}, {out_size}, (uint64_t)({expr}));")
            if widen:
                for i in range(count):
                    out.append(f"  g_setlane(d, {i}, {out_size}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_CVT":
            dst, src = (e >> 4) & 3, (e >> 1) & 3
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd});",
                   f"  const uint8_t* a = g_vec(c, {r.rm});"]
            for i in range(nbytes // 4):
                get = {IR.FPK_F32: f"(double)g_bits2f(g_lane(a, {i}, 4))",
                       IR.FPK_S32: f"(double)(int32_t)(uint32_t)g_lane(a, {i}, 4)",
                       IR.FPK_U32: f"(double)(uint32_t)g_lane(a, {i}, 4)"}.get(src)
                put = {IR.FPK_F32: f"g_f2bits((float)v)",
                       IR.FPK_S32: "g_f2s(v)", IR.FPK_U32: "g_f2u(v)"}.get(dst)
                if get is None or put is None:
                    return None
                out.append(f"  {{ double v = {get}; g_setlane(d, {i}, 4, {put}); }}")
            out.append("}")
            return out

        # ---- the set a census of every staged app named as missing. Each
        # mirrors the case of the same name in the interpreter, which is the
        # reference; tools/simd_census.py counts what put them in this
        # order.

        if op == "VN_SHL":
            # Left, by a constant. Shifting out of the top is a discard --
            # vqshl is the one that clamps.
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                v = ("0" if r.imm >= 64 else f"(g_lane(a, {i}, {esize}) << {r.imm})")
                out.append(f"  g_setlane(d, {i}, {esize}, {v});")
            out.append("}")
            return out

        if op in ("VN_RSHL_REG", "VN_QSHL_REG"):
            # VN_SHL_REG below with one direction changed: vrshl rounds what
            # goes right, vqshl clamps what goes left.
            signed = kind == 1
            rnd = op == "VN_RSHL_REG"
            sat = "g_sat_s" if signed else "g_sat_u"
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for i in range(lanes):
                out.append(f"  {{ int sh = (int)(int8_t)(g_lane(b, {i}, {esize}) & 0xff);")
                out.append(f"    uint64_t v = g_lane(a, {i}, {esize});")
                wide = (f"(__int128)g_sext(v, {esize})" if signed else "(__int128)v")
                out.append(f"    __int128 w = {wide};")
                if rnd:
                    left = "(sh >= 64 ? 0 : (v << sh))"
                    right = "(-sh > 64 ? 0 : (uint64_t)((w + ((__int128)1 << (-sh - 1))) >> -sh))"
                else:
                    left = f"{sat}(g_shl_clamp(w, (unsigned)sh), {esize})"
                    right = (f"(uint64_t)(g_sext(v, {esize}) >> (-sh >= 64 ? 63 : -sh))" if signed
                             else "(-sh >= 64 ? 0 : (v >> -sh))")
                out.append(f"    t[{i}] = sh >= 0 ? {left} : {right}; }}")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_QSHL":
            # A left shift clamped to the destination's range; `shift_amt` is
            # VN_QRSHRN's triple, 2 being vqshlu's signed source.
            src_signed = r.shift_amt != 1
            sat = "g_sat_u" if r.shift_amt else "g_sat_s"
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for i in range(lanes):
                v = (f"(__int128)g_sext(g_lane(a, {i}, {esize}), {esize})" if src_signed
                     else f"(__int128)g_lane(a, {i}, {esize})")
                out.append(f"  t[{i}] = {sat}(g_shl_clamp({v}, {r.imm}), {esize});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_SHL_REG":
            # The amount is the signed low byte of each lane of rm, so one
            # instruction is both directions and the datatype decides the fill
            # when it goes right. Every lane is computed before any is stored
            # because rd may be either source -- which is exactly the shape
            # a guest was seen to stop on: `vshl.u32 q10, q5, q10`.
            signed = kind == 1
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for i in range(lanes):
                out.append(f"  {{ int sh = (int)(int8_t)(g_lane(b, {i}, {esize}) & 0xff);")
                out.append(f"    uint64_t v = g_lane(a, {i}, {esize});")
                if signed:
                    right = (f"(uint64_t)(g_sext(v, {esize}) >> "
                             f"(-sh >= 64 ? 63 : -sh))")
                else:
                    right = "(-sh >= 64 ? 0 : (v >> -sh))"
                out.append(f"    t[{i}] = sh >= 0 ? (sh >= 64 ? 0 : (v << sh))"
                           f" : {right}; }}")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_SRA", "VN_RSRA"):
            # Shift right, then add into what the destination already holds;
            # VN_RSRA rounds the shift.
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                if op == "VN_RSRA":
                    w = (f"(__int128)g_sext(g_lane(a, {i}, {esize}), {esize})" if kind == 1
                         else f"(__int128)g_lane(a, {i}, {esize})")
                    v = f"(uint64_t)(({w} + ((__int128)1 << {r.imm - 1})) >> {r.imm})"
                elif kind == 1:
                    v = (f"(uint64_t)(g_sext(g_lane(a, {i}, {esize}), {esize}) >> "
                         f"{min(r.imm, 63)})")
                else:
                    v = ("0" if r.imm >= 64
                         else f"(g_lane(a, {i}, {esize}) >> {r.imm})")
                out.append(f"  g_setlane(d, {i}, {esize}, "
                           f"g_lane(d, {i}, {esize}) + {v});")
            out.append("}")
            return out

        if op == "VN_SHRN":
            # Narrowing and truncating: the source Q register is the pair the
            # destination D sits in, so every lane is computed first.
            src = esize * 2
            count = 8 // esize
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                out.append(f"  t[{i}] = g_lane(a, {i}, {src}) >> {r.imm};")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_MOVL", "VN_SHLL"):
            # Widening, so the destination is the register pair the source
            # sits in: every lane is computed before any is stored, as
            # VN_ADDL's is. vmovl is vshll by zero.
            sh = r.imm if op == "VN_SHLL" else 0
            out_size = esize * 2
            count = 8 // esize
            signed = kind == 1
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                v = (f"(uint64_t)g_sext(g_lane(a, {i}, {esize}), {esize})" if signed
                     else f"g_lane(a, {i}, {esize})")
                out.append(f"  t[{i}] = " + ("0;" if sh >= 64 else f"{v} << {sh};"))
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {out_size}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_SUBL":
            out_size = esize * 2
            count = 8 // esize
            signed = kind == 1
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                av = (f"g_sext(g_lane(a, {i}, {esize}), {esize})" if signed
                      else f"(int64_t)g_lane(a, {i}, {esize})")
                bv = (f"g_sext(g_lane(b, {i}, {esize}), {esize})" if signed
                      else f"(int64_t)g_lane(b, {i}, {esize})")
                out.append(f"  t[{i}] = (uint64_t)({av} - {bv});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {out_size}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_SUBW":
            # Only the second source is narrow; `extra` carries the wide size.
            narrow = esize // 2
            signed = kind == 1
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            for i in range(lanes):
                bv = (f"(uint64_t)g_sext(g_lane(b, {i}, {narrow}), {narrow})" if signed
                      else f"g_lane(b, {i}, {narrow})")
                out.append(f"  t[{i}] = g_lane(a, {i}, {esize}) - {bv};")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_ADDHN":
            # The high half of each wide result. Bit 0 of `imm` subtracts, bit
            # 1 adds half a unit first: vraddhn and vrsubhn.
            src = esize * 2
            count = 8 // esize
            o = "-" if r.imm & 1 else "+"
            half = f" + {1 << (esize * 8 - 1)}ull" if r.imm & 2 else ""
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                out.append(f"  t[{i}] = (g_lane(a, {i}, {src}) {o} "
                           f"g_lane(b, {i}, {src}){half}) >> {esize * 8};")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_PADDL", "VN_PADAL"):
            # Adjacent lanes into lanes twice as wide, inside the same
            # register width -- and rd is usually rm, so the reads all happen
            # first.
            out_size = esize * 2
            count = nbytes // out_size
            signed = kind == 1
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});",
                   f"  uint64_t t[{count}];"]
            for i in range(count):
                lo = (f"g_sext(g_lane(a, {2 * i}, {esize}), {esize})" if signed
                      else f"(int64_t)g_lane(a, {2 * i}, {esize})")
                hi = (f"g_sext(g_lane(a, {2 * i + 1}, {esize}), {esize})" if signed
                      else f"(int64_t)g_lane(a, {2 * i + 1}, {esize})")
                acc = f" + g_lane(d, {i}, {out_size})" if op == "VN_PADAL" else ""
                out.append(f"  t[{i}] = (uint64_t)({lo} + {hi}){acc};")
            for i in range(count):
                out.append(f"  g_setlane(d, {i}, {out_size}, t[{i}]);")
            out.append("}")
            return out

        if op in ("VN_PMAX", "VN_PMIN"):
            # Horizontal like VN_PADD, and read wholly before written for the
            # same reason: either source may be the destination.
            half = lanes // 2
            want_max = op == "VN_PMAX"
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint64_t t[{lanes}];"]
            cmp = ">" if want_max else "<"
            for pair in range(half):
                for which, src in ((0, "a"), (1, "b")):
                    lo, hi = 2 * pair, 2 * pair + 1
                    if kind == 3:
                        x = f"g_bits2f(g_lane({src}, {lo}, {esize}))"
                        y = f"g_bits2f(g_lane({src}, {hi}, {esize}))"
                        v = f"g_f2bits({x} {cmp} {y} ? {x} : {y})"
                    elif kind == 1:
                        x = f"g_sext(g_lane({src}, {lo}, {esize}), {esize})"
                        y = f"g_sext(g_lane({src}, {hi}, {esize}), {esize})"
                        v = f"(uint64_t)({x} {cmp} {y} ? {x} : {y})"
                    else:
                        x = f"g_lane({src}, {lo}, {esize})"
                        y = f"g_lane({src}, {hi}, {esize})"
                        v = f"({x} {cmp} {y} ? {x} : {y})"
                    out.append(f"  t[{pair + which * half}] = {v};")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            for i in range(lanes):
                out.append(f"  g_setlane(d, {i}, {esize}, t[{i}]);")
            out.append("}")
            return out

        if op == "VN_ABD":
            # Taken wide and made positive there: |0 - 255| is 255, which a
            # byte-wide subtraction cannot hold on the way.
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                if kind == 3:
                    x = f"g_bits2f(g_lane(a, {i}, 4)) - g_bits2f(g_lane(b, {i}, 4))"
                    out.append(f"  {{ float v = {x};"
                               f" g_setlane(d, {i}, 4, g_f2bits(v < 0 ? -v : v)); }}")
                elif kind == 1:
                    x = (f"(__int128)g_sext(g_lane(a, {i}, {esize}), {esize})"
                         f" - g_sext(g_lane(b, {i}, {esize}), {esize})")
                    out.append(f"  {{ __int128 v = {x};"
                               f" g_setlane(d, {i}, {esize}, (uint64_t)(v < 0 ? -v : v)); }}")
                else:
                    x = f"g_lane(a, {i}, {esize})"
                    y = f"g_lane(b, {i}, {esize})"
                    out.append(f"  g_setlane(d, {i}, {esize}, "
                               f"{x} > {y} ? {x} - {y} : {y} - {x});")
            out.append("}")
            return out

        if op in ("VN_HADD", "VN_HSUB"):
            # Formed a bit wider than the lanes and halved with truncation.
            # The shift is arithmetic for both kinds, because an unsigned
            # difference can go negative too: `vhsub.u8` of 0 and 1 is 0xff.
            # Each lane is read before it is written and no other lane is
            # touched, so a destination that is also a source is safe.
            o = "+" if op == "VN_HADD" else "-"
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rn});",
                   f"  const uint8_t* b = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                if kind == 1:
                    x = f"g_sext(g_lane(a, {i}, {esize}), {esize})"
                    y = f"g_sext(g_lane(b, {i}, {esize}), {esize})"
                else:
                    x = f"(int64_t)g_lane(a, {i}, {esize})"
                    y = f"(int64_t)g_lane(b, {i}, {esize})"
                out.append(f"  g_setlane(d, {i}, {esize}, "
                           f"(uint64_t)(({x} {o} {y}) >> 1));")
            out.append("}")
            return out

        if op == "VN_ORN":
            out = []
            for i in range(0, nbytes, 8):
                w = i // 8
                out.append(f"c->d[{(r.rd + w) & 31}] = c->d[{(r.rn + w) & 31}]"
                           f" | ~c->d[{(r.rm + w) & 31}];")
            return out

        if op in ("VN_BIT", "VN_BIF"):
            # The mask is the last operand, not the destination; the
            # destination still supplies the bits it does not select.
            out = []
            for i in range(0, nbytes, 8):
                w = i // 8
                mask = f"c->d[{(r.rm + w) & 31}]"
                if op == "VN_BIF":
                    mask = f"~{mask}"
                out.append(f"{{ uint64_t k = {mask};"
                           f" c->d[{(r.rd + w) & 31}] = (c->d[{(r.rn + w) & 31}] & k)"
                           f" | (c->d[{(r.rd + w) & 31}] & ~k); }}")
            return out

        if op in ("VN_SLI", "VN_SRI"):
            # The bits the shift vacates keep what the destination held, so it
            # is a source. A shift of zero (vsli) or of the whole width (vsri)
            # is a plain copy, and the mask stays right there rather than
            # shifting by the element width.
            width = esize * 8
            if op == "VN_SLI":
                shifted = "0" if r.imm >= 64 else f"(v << {r.imm})"
                keep = ((1 << r.imm) - 1) if r.imm else 0
            else:
                shifted = "0" if r.imm >= 64 else f"(v >> {r.imm})"
                if r.imm >= width:
                    keep = (1 << width) - 1
                else:
                    keep = ((1 << width) - 1) ^ ((1 << (width - r.imm)) - 1)
            out = [f"{{ const uint8_t* a = g_vec(c, {r.rm});",
                   f"  uint8_t* d = g_vec(c, {r.rd});"]
            for i in range(lanes):
                out.append(f"  {{ uint64_t v = g_lane(a, {i}, {esize});"
                           f" g_setlane(d, {i}, {esize}, ({shifted} & ~0x{keep:x}ull)"
                           f" | (g_lane(d, {i}, {esize}) & 0x{keep:x}ull)); }}")
            out.append("}")
            return out

        if op in ("VN_TBL", "VN_TBX"):
            # One byte per lane out of a run of D registers. An index past the
            # end is a miss: vtbl writes zero there, vtbx leaves the lane. The
            # table is copied first because the destination may be in it.
            length = r.shift_amt * 8
            out = [f"{{ uint8_t tbl[{length}];"]
            for i in range(r.shift_amt):
                out.append(f"  memcpy(tbl + {i * 8}, &c->d[{(r.imm + i) & 31}], 8);")
            out.append(f"  const uint8_t* ix = g_vec(c, {r.rm});")
            out.append(f"  uint8_t* d = g_vec(c, {r.rd});")
            out.append("  uint8_t t[8]; memcpy(t, d, 8);")
            out.append(f"  for (int i = 0; i < 8; ++i) {{ unsigned k = ix[i];")
            if op == "VN_TBL":
                out.append(f"    t[i] = k < {length}u ? tbl[k] : 0; }}")
            else:
                out.append(f"    if (k < {length}u) t[i] = tbl[k]; }}")
            out.append("  memcpy(d, t, 8);")
            out.append("}")
            return out

        if op == "VN_CVT_FIX":
            # `imm` fraction bits on the integer side, i.e. a scale by a power
            # of two folded into the conversion. In double, as VN_CVT is:
            # ARM rounds once, and a float multiply would round twice.
            dst, src = (e >> 4) & 3, (e >> 1) & 3
            scale = float(1 << r.imm)
            out = [f"{{ uint8_t* d = g_vec(c, {r.rd});",
                   f"  const uint8_t* a = g_vec(c, {r.rm});"]
            for i in range(nbytes // 4):
                get = {IR.FPK_F32: f"(double)g_bits2f(g_lane(a, {i}, 4)) * {scale!r}",
                       IR.FPK_S32: f"(double)(int32_t)(uint32_t)g_lane(a, {i}, 4)"
                                   f" / {scale!r}",
                       IR.FPK_U32: f"(double)(uint32_t)g_lane(a, {i}, 4) / {scale!r}"}.get(src)
                put = {IR.FPK_F32: "g_f2bits((float)v)",
                       IR.FPK_S32: "g_f2s(v)", IR.FPK_U32: "g_f2u(v)"}.get(dst)
                if get is None or put is None:
                    return None
                out.append(f"  {{ double v = {get}; g_setlane(d, {i}, 4, {put}); }}")
            out.append("}")
            return out

        return None

    def _switch_helper(self, addr: int, lr: int, targets: list[int],
                       fn_lo: int, fn_hi: int, labels: set[int]) -> list[str]:
        """A `blx ___switchN` is a switch, not a call.

        The helper takes its table from the return address and leaves through
        the case body, so emitting the branch as a call would resume at the
        table the moment the body returned. Reading the index here instead
        turns the whole idiom into gotos that never leave compiled code, and
        the clamp the helper applies to an out-of-range index is exactly a C
        `default` on the last entry. lr is still written because the guest
        wrote it, and a case body may spill it.
        """
        out = [f"c->r[14] = 0x{lr:x}u;",
               "{ switch (c->r[0]) {"]
        for i, t in enumerate(targets):
            case = "default:" if i == len(targets) - 1 else f"case {i}u:"
            if fn_lo <= t < fn_hi and t in labels:
                fuel = f"if (g_fuel(c, 0x{t:x}u)) return; " if t <= addr else ""
                out.append(f"    {case} {fuel}goto L_{t:x};")
            else:
                out.append(f"    {case} ios32_dispatch(c, 0x{t:x}u); return;")
        out.append("} }")
        return out

    def _call(self, target: int) -> str:
        # Every call site is also the halt check: a guest that has been stopped
        # unwinds through the C stack by returning from each frame in turn.
        if target in self.starts:
            # Through g_call rather than a bare gf_ call, so that forcing a
            # range back onto the interpreter (IOS32_NO_RECOMPILER) reaches direct
            # calls too. Without that a bisection implicates a function and
            # every function it calls, which is no bisection at all.
            return (f"g_call(c, 0x{target:x}u, {self.pfx}gf_{target:x}); "
                    "if (c->halted) return;")
        return f"ios32_dispatch(c, 0x{target:x}u); if (c->halted) return;"

    # ------------------------------------------------------------ function

    def emit_function(self, lo: int, hi: int, records: list[tuple[int, IR.Record]]) -> None:
        # A label for every address something branches to from inside -- but
        # only where an instruction was actually emitted. A target the code map
        # never reached has no label to jump to, so it has to go through the
        # dispatcher instead.
        present = {a for a, _ in records}
        labels: set[int] = set()
        for addr, r in records:
            name = IR.OP_NAMES[r.op]
            if name in ("B", "CBZ", "CBNZ"):
                t = r.imm & ~1
                if t in present:
                    labels.add(t)
        for t in self.cm.jump_tables.values():
            for a in t:
                if a in present:
                    labels.add(a)

        # Loop heads: labels something branches back to. The only mid-function
        # entry points worth a switch case -- the interpreter re-enters
        # compiled code exactly when the guest takes a backward branch.
        backward: set[int] = set()
        for a, r in records:
            if IR.OP_NAMES[r.op] in ("B", "CBZ", "CBNZ"):
                t = r.imm & ~1
                if t in labels and t <= a:
                    backward.add(t)
        for src, tgts in self.cm.jump_tables.items():
            for tt in tgts:
                if tt in labels and tt <= src:
                    backward.add(tt)

        # A function that writes FPSCR may be asking for VFP's short vectors,
        # where one data-processing instruction is up to eight. Compiled code
        # has no idea: it was emitted scalar. So every instruction a length
        # could apply to goes to the interpreter in such a function, which
        # knows how to expand it. The rule is per function because that is how
        # these routines are written -- Unity's set the length in the
        # prologue, use it, and clear it before they return -- and because a
        # test of FPSCR at every VFP instruction everywhere would cost the
        # other twenty-odd apps something for nothing.
        self.fn_sets_fpscr = any(IR.OP_NAMES[r.op] == "VMSR" for _, r in records)

        self.w(f"void {self.pfx}gf_{lo:x}(RecompilerCpu* c) {{")
        if backward:
            for t in sorted(backward):
                self.loop_entries[t] = lo
            self.w("  switch (c->entry_pc) {")
            self.w("    case 0: break;")
            for t in sorted(backward):
                self.w(f"    case 0x{t:x}u: c->entry_pc = 0; goto L_{t:x};")
            # An entry this body does not host. Running from the top would
            # push a frame the eventual epilogue double-pops; falling through
            # to a stale lr would jump anywhere. Unwind, and let the
            # interpreter carry on at the requested pc.
            self.w("    default: c->resume_pc = c->entry_pc; "
                   "c->entry_pc = 0; c->halted = 1; return;")
            self.w("  }")
        for addr, r in records:
            if addr in labels:
                self.w(f" L_{addr:x}:;")
            # The guest address each block came from. Twelve megabytes of
            # generated C is only auditable against a disassembler if the two
            # can be lined up, and lining them up is how a miscompiled
            # instruction gets found once bisection has named the function.
            self.w(f"  /* {addr:x} {IR.OP_NAMES[r.op]} */")
            self.emit_record(addr, r, lo, hi, labels)
        self.w("}")
        self.w("")


# Imports whose bridge handling parks the calling guest thread -- leaves its pc
# on the trap, or asks the scheduler to end its turn -- rather than returning.
# A thread inside a compiled body has nowhere to leave a pc, so reaching one of
# these from compiled code stops the thread dead ("dispatch made no progress").
# Everything else the bridges answer synchronously: memcpy comes back, malloc
# comes back, a GL call comes back. The msgSend family is here not because it
# parks but because it is a door to arbitrary code, on either side of the
# bridge, and no static analysis sees through it.
_PARKING = {
    "_pthread_cond_wait", "_pthread_cond_timedwait", "_pthread_join",
    "_usleep", "_sleep", "_nanosleep", "_sched_yield",
    "_objc_msgSend", "_objc_msgSendSuper2", "_objc_msgSend_stret",
    "_objc_msgSendSuper2_stret",
}


def _blocking_free(lines: list[str], emitted: list[int],
                   stub_names: dict[int, str], pfx: str = "") -> set[int]:
    """Functions a guest thread may enter compiled: they cannot reach a
    *parking* import, directly or through any call.

    A cooperative guest thread blocks by leaving its pc on an import trap and
    being re-entered on its next slice, and that only works while the
    interpreter owns its position. Inside a compiled body there is nowhere to
    leave the pc -- but an import that returns synchronously never needs one,
    and nearly everything the decode path touches (memset, memcpy, malloc, the
    error callback) is exactly that. Only calls that can end in a parked
    thread disqualify a function: the parking imports themselves, any target
    the translator could not resolve statically, and any dispatch into code it
    did not translate -- because interpretation started from inside
    ios32_dispatch cannot park either.

    The first version of this required no bridge contact at all, which kept
    the video decoder interpreted over a few memsets: 39 million interpreted
    instructions a second to advance a 320x240 movie 3.8 frames.
    """
    calls: dict[int, set[int]] = {}
    reaches: dict[int, bool] = {}
    cur = None
    fn_re = re.compile(rf"^void {re.escape(pfx)}gf_([0-9a-f]+)\(RecompilerCpu\* c\) \{{")
    call_re = re.compile(r"g_call\(c, 0x([0-9a-f]+)u")
    disp_re = re.compile(r"ios32_dispatch\(c, ([^)]+)\)")
    for line in lines:
        m = fn_re.match(line)
        if m:
            cur = int(m.group(1), 16)
            calls[cur] = set()
            reaches[cur] = False
            continue
        if cur is None:
            continue
        if "ios32_import(" in line:
            reaches[cur] = True
        for d in disp_re.finditer(line):
            arg = d.group(1)
            if not arg.startswith("0x"):
                reaches[cur] = True  # computed target: could be anything
                continue
            target = int(arg.rstrip("u"), 16)
            name = stub_names.get(target)
            if name is None or name in _PARKING:
                # Not a stub -- interpretation from inside dispatch -- or a
                # stub for an import that parks. Either way, no thread.
                reaches[cur] = True
        c = call_re.search(line)
        if c:
            calls[cur].add(int(c.group(1), 16))

    # Propagate to a fixed point: the sets only grow, so this terminates.
    known = set(emitted)
    changed = True
    while changed:
        changed = False
        for a, callees in calls.items():
            if reaches.get(a):
                continue
            for t in callees:
                if t not in known or reaches.get(t, True):
                    reaches[a] = True
                    changed = True
                    break
    return {a for a in emitted if not reaches.get(a, True)}


def generate(mo: MachO, out_path: str, table_path: str,
             prefix: str = "") -> dict:
    dis = Disassembler(mo)
    cm = CodeMap(dis)
    cm.sweep_unreached()

    by_addr = {}
    for addr, instruction, thumb in cm.sorted_items():
        if addr in cm.unverified:
            continue  # swept guesses are never worth compiling
        by_addr[addr] = IR.lower(instruction, thumb)

    fns = functions(mo)
    em = Emitter(mo, cm, prefix)
    pfx = em.pfx
    em.w('#include "ios32/recompiler_runtime.h"')
    # armv7's VMLA family rounds the product before the sum, and the lines
    # below spell it `d + n * m`; a C compiler left to contract that would
    # fuse it. VFMA's own lines call __builtin_fma. See interpreter.cpp.
    em.w("#pragma clang fp contract(off)")
    em.w("")
    for f in fns:
        em.w(f"void {pfx}gf_{f.addr:x}(RecompilerCpu* c);")
    em.w("")

    # Sorted once and sliced, not re-sorted and re-filtered per function. The
    # cost of the latter is the product of the two counts, which 3,896
    # functions over 211,000 instructions hides and 64,318 over
    # 3.3 million does not: it is the difference between two minutes and hours.
    ordered = sorted(by_addr)

    emitted = []
    for f in fns:
        lo = bisect.bisect_left(ordered, f.addr)
        hi = bisect.bisect_left(ordered, f.end)
        if lo == hi:
            continue
        em.emit_function(f.addr, f.end, [(a, by_addr[a]) for a in ordered[lo:hi]])
        emitted.append(f.addr)

    with open(out_path, "w") as fh:
        fh.write("\n".join(em.out))
        fh.write("\n")

    stub_names: dict[int, str] = {}
    for sec in mo.stub_sections():
        for i in range(sec.size // sec.reserved2):
            idx = mo.indirect_symbols[sec.reserved1 + i]
            if idx < len(mo.symbols):
                stub_names[sec.addr + i * sec.reserved2] = mo.symbols[idx].name
    safe = _blocking_free(em.out, emitted, stub_names, pfx)

    # The dispatch table: guest entry address -> generated function.
    with open(table_path, "w") as fh:
        fh.write('#include "ios32/recompiler_runtime.h"\n\n')
        for a in emitted:
            fh.write(f"void {pfx}gf_{a:x}(RecompilerCpu* c);\n")
        fh.write(f"\nconst uint32_t {pfx}ios32_fn_addrs[] = {{\n")
        for a in emitted:
            fh.write(f"    0x{a:x}u,\n")
        fh.write(f"}};\nconst Ios32Fn {pfx}ios32_fn_impls[] = {{\n")
        for a in emitted:
            fh.write(f"    {pfx}gf_{a:x},\n")
        fh.write("};\n")
        fh.write("// 1 where the function, and everything it calls, can never\n"
                 "// reach the bridge. See ios32_register_functions.\n"
                 f"const unsigned char {pfx}ios32_fn_leafsafe[] = {{\n")
        for a in emitted:
            fh.write(f"    {1 if a in safe else 0},\n")
        fh.write(f"}};\nconst unsigned {pfx}ios32_fn_count = {len(emitted)};\n\n")
        # Loop-head entries, sorted by pc, paired with the body that hosts the
        # matching switch case. The runtime binary-searches the pc.
        loops = sorted(em.loop_entries.items())
        fh.write(f"const uint32_t {pfx}ios32_loop_pc[] = {{\n")
        for pc, _ in loops:
            fh.write(f"    0x{pc:x}u,\n")
        fh.write(f"}};\nvoid (*const {pfx}ios32_loop_fn[])(RecompilerCpu*) = {{\n")
        for _, fnstart in loops:
            fh.write(f"    {pfx}gf_{fnstart:x},\n")
        fh.write(f"}};\nconst unsigned {pfx}ios32_loop_count = {len(loops)};\n\n")
        if prefix:
            # One host can hold several apps' translations, and only the app
            # being launched may own the runtime's tables. A constructor would
            # register all of them at load time, in link order, so registration
            # is a named entry point the launcher calls for its choice instead.
            fh.write(f"void ios32_register_{prefix}(void) {{\n")
            fh.write(f"    ios32_register_functions({pfx}ios32_fn_addrs, "
                     f"{pfx}ios32_fn_impls,\n")
            fh.write(f"                             {pfx}ios32_fn_leafsafe, "
                     f"{pfx}ios32_fn_count);\n")
            fh.write(f"    ios32_register_loop_entries({pfx}ios32_loop_pc, "
                     f"{pfx}ios32_loop_fn,\n")
            fh.write(f"                                {pfx}ios32_loop_count);\n}}\n")
        else:
            # Self-registration, so the runtime needs no link-time reference to
            # this file and a build without it works unchanged.
            fh.write("__attribute__((constructor)) static void ios32_reg(void) {\n")
            fh.write("    ios32_register_functions(ios32_fn_addrs, ios32_fn_impls,\n")
            fh.write("                             ios32_fn_leafsafe, ios32_fn_count);\n")
            fh.write("    ios32_register_loop_entries(ios32_loop_pc, ios32_loop_fn,\n")
            fh.write("                                ios32_loop_count);\n}\n")

    total = em.translated + em.fallback
    return {
        "functions": len(emitted),
        "instructions": total,
        "translated": em.translated,
        "fallback": em.fallback,
        "top_fallbacks": sorted(em.op_fallbacks.items(), key=lambda kv: -kv[1])[:12],
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="m32-recompiler", description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("-o", "--output", required=True, help="generated C file")
    ap.add_argument("-t", "--table", required=True, help="dispatch table C file")
    ap.add_argument("--prefix", default="",
                    help="namespace every emitted symbol with this identifier, "
                         "so several apps can be linked into one host")
    args = ap.parse_args(argv)

    # A prefix that is not an identifier produces 17 MB of C that fails to
    # parse somewhere in the middle, which says nothing about where it came
    # from. The app id it is derived from has to be sanitised by the caller.
    if args.prefix and not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", args.prefix):
        print(f"error: --prefix {args.prefix!r} is not a C identifier",
              file=sys.stderr)
        return 1

    st = generate(MachO.from_file(args.binary), args.output, args.table,
                  args.prefix)
    # Compiled code has no r15: every read of it must have become a constant
    # during emission. One that slips through reads whatever the interpreter
    # last left in the slot, which is a wrong answer rather than an error, so
    # the only way to be sure is to look.
    with open(args.output) as f:
        stale = sum(line.count("c->r[15]") for line in f)
    if stale:
        print(f"error: {stale} reads of r15 survived emission", file=sys.stderr)
        return 1
    pct = 100.0 * st["translated"] / max(1, st["instructions"])
    print(f"wrote {args.output}")
    print(f"  functions   : {st['functions']:,}")
    print(f"  instructions: {st['instructions']:,}")
    print(f"  translated  : {st['translated']:,} ({pct:.1f}%)")
    print(f"  interpreted : {st['fallback']:,}")
    if st["top_fallbacks"]:
        print("  falling back most:")
        for name, n in st["top_fallbacks"]:
            print(f"    {n:>7,}  {name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
