"""The Python lowering, an instruction at a time, and the staged app's image read back by m32run.

The first two are cross-validation: the Python analysis and the C++ loader
reach the same facts by completely different routes -- Python parses Mach-O
directly, C++ reads back the flat image after mapping it into the guest
address space -- so agreement is real evidence that the image build and the
loader are both correct. Divergence has already caught one live bug (weak
coalescing binds being overwritten with import traps).
"""

from __future__ import annotations

import re
import subprocess
import sys

import capstone as cs

from tests.harness import PRIMARY, PRIMARY_IMAGE, ROOT, check, field, run_m32run
from tests.harness import tier  # noqa: E402
from tools import fixtures  # noqa: E402
from tools.m32 import ir as irmod
from tools.m32 import MachO
from tools.m32 import ObjCImage
from tools.m32 import image as imagemod


def lower_one(hexbytes: str, thumb: bool):
    """One instruction as capstone decodes it at 0x1000, and the record tools/m32/ir.py lowers it to."""
    mode = cs.CS_MODE_THUMB if thumb else cs.CS_MODE_ARM
    md = cs.Cs(cs.CS_ARCH_ARM, mode)
    md.detail = True
    instruction = next(iter(md.disasm(bytes.fromhex(hexbytes), 0x1000)))
    return instruction, irmod.lower(instruction, thumb)


def emit_one(hexbytes: str, thumb: bool) -> str:
    """The C tools/m32/recompiler.py writes for that record."""
    from tools.m32.recompiler import Emitter  # noqa: PLC0415
    instruction, rec = lower_one(hexbytes, thumb)
    em = Emitter.__new__(Emitter)  # only _body is exercised; no image needed
    return "\n".join(em._body(0x1000, rec, 0, 0x10000, set()) or [])


@tier("local")
def check_the_staged_image_reads_back_as_its_binary() -> None:
    """The staged app's image, built by the Python and read back by m32run's loader and bridge, is its binary.

    They reach the same facts by completely different routes -- Python parses
    Mach-O directly, C++ reads back the flat image after mapping it into the guest
    address space -- so agreement is real evidence that the image build and the
    loader are both correct.
    """
    mo = MachO.from_file(str(PRIMARY))
    objc = ObjCImage(mo)
    out = run_m32run()

    print("image build")
    blob = PRIMARY_IMAGE.read_bytes()
    problems = imagemod.verify(mo, blob)
    check("image self-verification", problems, [])

    print("\nheader agreement")
    check("entry", field(out, r"entry\s+: (0x[0-9a-f]+)", lambda s: int(s, 16)),
          mo.entry & ~1)
    check("segments", field(out, r"segments\s+: (\d+)"),
          len([s for s in mo.segments if s.segname != "__PAGEZERO" and s.vmsize]))
    check("sections", field(out, r"sections: (\d+)"), len(mo.sections))
    check("functions", field(out, r"functions: (\d+)"), len(mo.function_starts))
    check("initialisers", field(out, r"initialisers: (\d+)"),
          (mo.section("__DATA", "__mod_init_func").size // 4))

    print("\nbinds and imports")
    undef = {s.name for s in mo.symbols if s.is_undefined and s.name and not s.is_stab}
    all_binds = mo.binds()
    weak = [b for b in all_binds if b.weak]
    check("distinct imports", field(out, r"(\d+) distinct symbols"), len(undef))
    check("bind sites", field(out, r"(\d+) bind sites"), len(all_binds) - len(weak))
    check("weak coalescing binds", field(out, r"(\d+) weak coalescing binds"), len(weak))

    # Every symbol the loader made a trap for must be an undefined Mach-O symbol.
    trapped = set(re.findall(r"^\s+0xf[0-9a-f]+\s+\d+\s+\S+\s+(\S+)", out, re.M))
    check("trapped symbols are all undefined", sorted(trapped - undef), [])
    check("all undefined symbols trapped", sorted(undef - trapped), [])

    print("\nobjective-c read back from guest memory")
    check("classes in __objc_classlist", field(out, r"(\d+) classes in __objc_classlist"),
          len(objc.classes))
    check("classes with native superclass",
          field(out, r"(\d+) classes derive from a native class"),
          sum(1 for c in objc.classes if c.superclass_external))

    # The interpreter must walk start -> main -> [NSAutoreleasePool alloc] and
    # stop at the Objective-C boundary. Every value below is IDA's reading of
    # the staged app's _main, so this pins the loader, the IR lowering,
    # PC-as-operand semantics, the symbol stubs and the import traps all at once.
    print("\ninterpreter reaches the objc boundary")
    raw = run_m32run("--no-bridge")
    tail = raw[raw.index("== entry point =="):]
    check("entry stops on an import trap", "import trap" in tail, True)
    check("import is objc_msgSend", "_objc_msgSend" in tail, True)
    check("selector argument is \"alloc\"", '"alloc"' in tail, True)
    m = re.search(r"r0 = (0x[0-9a-f]+)\s+\[import trap\]", tail)
    check("receiver is an import trap", bool(m), True)
    if m:
        cls = re.search(
            rf"{m.group(1)}\s+\d+\s+\S+\s+(\S+)", raw
        )
        check("receiver is NSAutoreleasePool",
              cls.group(1) if cls else None, "_OBJC_CLASS_$_NSAutoreleasePool")
    ran = re.search(r"(\d+)/(\d+) initialisers ran to completion", raw)
    check("all initialisers accounted for", bool(ran), True)

    run = run_m32run("--run")

    # The bridge takes the guest all the way through main. Every guest class
    # either gets a native counterpart or is reported as missing a superclass
    # on this host -- on macOS that is exactly the UIKit-derived ones, since
    # UIView and UIViewController do not exist here.
    print("\nobjective-c bridge")
    registered = field(run, r"(\d+) guest classes registered natively")
    unresolved = re.search(r"(\d+) without a resolvable superclass", run)
    n_unresolved = int(unresolved.group(1)) if unresolved else 0
    check("every guest class accounted for", registered + n_unresolved,
          len(objc.classes))
    uikit_derived = sum(
        1 for c in objc.classes
        if c.superclass_external and c.superclass_name in ("UIView", "UIViewController")
    )
    check("unresolved are exactly the UIKit-derived classes", n_unresolved,
          uikit_derived)
    check("ivar offsets relocated", field(run, r"(\d+) ivar offsets relocated") > 0,
          True)

    check("main reaches UIApplicationMain", "_UIApplicationMain" in run, True)
    # The stand-in shim resolves the guest's delegate class by name and calls
    # into it; seeing the callback at all proves the name round-tripped through
    # a real NSString.
    check("delegate launch callback invoked",
          "application:didFinishLaunchingWithOptions:" in run, True)
    check("messages actually dispatched", field(run, r"(\d+) messages sent") >= 3,
          True)

    # native -> guest: UIKit-shaped callbacks reach guest code through IMP
    # trampolines, and instances of guest classes have to be allocated inside
    # the guest window so guest code can reach its own ivars off self.
    print("\nnative -> guest callbacks")
    check("IMP trampolines installed",
          field(run, r"(\d+) IMP trampolines installed") > 1000, True)
    check("guest instance allocated in the guest window",
          field(run, r"(\d+) guest-class instances allocated") >= 1, True)
    check("guest code ran inside a native callback",
          field(run, r"(\d+) instructions executed inside native") > 0, True)
    check("delegate launch callback completed", "delegate launch callback returned" in run,
          True)


@tier("local")
def check_the_staged_apps_code_is_lowered_and_mapped() -> None:
    """What tools/m32/image.py says of the staged app's code: how much is lowered, and how the code map came out.

    How much of the staged app's code that is -- the share lowered, what is left unsupported, how much is reached
    by control flow and how much of __text is code -- is the private overlay's (tools/fixtures.py's values()).
    """
    known = fixtures.values("check_the_staged_apps_code_is_lowered_and_mapped")
    if known is None:
        print(f"  \033[33mskip\033[0m no [check_the_staged_apps_code_is_lowered_and_mapped] in the private overlay's "
              f"{fixtures.VALUES_FILE}")
        return
    # Scalar VFP is lowered; what is left should be NEON only.
    print("\ninstruction coverage")
    img_out = subprocess.run(
        [sys.executable, "-m", "tools.m32.image", str(PRIMARY), "-o", "/dev/null"],
        capture_output=True, text=True, cwd=ROOT,
    ).stdout
    lowered = field(img_out, r"lowered [\d,]+ \((\d+)\.\d%\)")
    check("nearly all instructions lowered", lowered >= known["lowered_percent_at_least"], True)
    check("no unsupported integer instructions",
          field(img_out, r"unsupported ([\d,]+)", lambda s: int(s.replace(",", ""))) < known["unsupported_under"],
          True)

    print("\ncode map")
    # An `ble` sitting inside an IT block used to have its target dropped, so
    # whole basic blocks were reachable only by the linear sweep -- and the
    # interpreter refuses to run swept code.
    check("no swept code inside an IT block's targets",
          field(img_out, r"([\d,]+) reached by control flow",
                lambda s: int(s.replace(",", ""))) > known["reached_over"],
          True)
    check("nearly all of __text is code",
          field(img_out, r"(\d+)\.\d% of __text is code"), known["code_percent"])
    # Every computed branch in the image has to resolve, because the case
    # bodies of an unresolved one are reachable by nothing else: no relocation
    # points at them, the entries are self-relative offsets, and the
    # interpreter refuses to run what only the linear sweep found. One
    # unresolved table in a movie player left it unable to count its own
    # frames, and the decode thread died part-way through a picture with the
    # half-written frame left on screen.
    check("every jump table resolves",
          field(img_out, r"jump tables resolved, (\d+) not"), 0)


@tier("anywhere")
def check_instruction_lowering() -> None:
    """Instructions whose lowering produced a wrong answer rather than an error, each decoded and lowered alone."""
    # Two lowering bugs that produced wrong answers rather than errors, so
    # nothing that reads a built image would have caught them. Both are pinned by decoding the
    # exact instruction rather than by looking at the built image, so they stay
    # meaningful if the app is ever swapped for another.
    print("\ninstruction lowering")

    # ARM renders `MOV r0, r4, LSL #9` as a two-operand `lsl` with the amount
    # attached to the source. Read as the Thumb two-operand form it became
    # `r0 = r0 << r4`, which is how CRI's mixer carved its work buffer at a
    # wild address and took the host with it.
    instruction, rec = lower_one("8404a0e1", thumb=False)
    check("ARM lsl rd, rm, #imm names the right source",
          (instruction.mnemonic, rec.rd, rec.rm, rec.shift_amt), ("lsl", 0, 4, 9))
    instruction, rec = lower_one("3405a0e1", thumb=False)
    check("ARM lsr rd, rm, rs is a register shift",
          (instruction.mnemonic, rec.rd, rec.rm, rec.rs), ("lsr", 0, 4, 5))
    # `ldrb r2, [r4, -r1]` -- capstone leaves the scale at 1 and puts the sign
    # on the operand, so a lowering that reads only the scale computes
    # base + index. With a negative index register that still walks, in the
    # wrong direction, so it silently overwrites whatever sits in front of the
    # buffer and returns normally: CRI's path normaliser wiped the file-system
    # loader that way, and the movie player then hung waiting for a file that
    # could never be read.
    instruction, rec = lower_one("012054e7", thumb=False)
    check("ARM ldrb rd, [rn, -rm] subtracts the index",
          (instruction.mnemonic, rec.rn, rec.rm, bool(rec.flags & irmod.IF_SUBTRACT)),
          ("ldrb", 4, 1, True))
    instruction, rec = lower_one("0120d4e7", thumb=False)
    check("ARM ldrb rd, [rn, rm] still adds",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_SUBTRACT)), ("ldrb", False))

    # A post-indexed access always writes the base back -- P=0 has no encoding
    # that leaves it alone -- but capstone reports `writeback` for
    # `ldr r2, [r1], r3` and not for `ldrb r2, [r1], r3`, for every U and every
    # index shift, and likewise for the whole ldrt/strbt/ldrht family. Taking
    # its word loads the right byte and then leaves the pointer where it was,
    # so a copy loop reads the same byte until its counter runs out. 231
    # records across the four staged images are the byte forms; the trailing
    # operand is what settles it, so it is derived here and capstone's answer
    # is only ever additional.
    instruction, rec = lower_one("0320d1e6", thumb=False)  # ldrb r2, [r1], r3
    check("post-indexed ldrb by register writes the base back",
          (instruction.mnemonic, instruction.writeback,
           bool(rec.flags & irmod.IF_WRITEBACK),
           bool(rec.flags & irmod.IF_PREINDEX)), ("ldrb", False, True, False))
    instruction, rec = lower_one("0320c1e6", thumb=False)  # strb r2, [r1], r3
    check("so does the store direction",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_WRITEBACK)), ("strb", True))
    instruction, rec = lower_one("032151e6", thumb=False)  # ldrb r2, [r1], -r3, lsl #2
    check("and the shifted, subtracted form keeps all three",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_WRITEBACK),
           bool(rec.flags & irmod.IF_SUBTRACT), rec.shift_amt),
          ("ldrb", True, True, 2))
    instruction, rec = lower_one("032091e6", thumb=False)  # ldr r2, [r1], r3
    check("the word form capstone gets right is unchanged",
          (instruction.mnemonic, instruction.writeback,
           bool(rec.flags & irmod.IF_WRITEBACK)), ("ldr", True, True))
    instruction, rec = lower_one("0420d1e4", thumb=False)  # ldrb r2, [r1], #4
    check("so is the post-indexed immediate",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_WRITEBACK), rec.imm),
          ("ldrb", True, 4))
    instruction, rec = lower_one("11f8042b", thumb=True)   # ldrb r2, [r1], #4
    check("and the Thumb-2 spelling of it",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_WRITEBACK), rec.imm),
          ("ldrb", True, 4))
    # Pre-indexed without the `!` must stay alone: it is the same operand
    # shape minus the trailing one, and that is the whole of the distinction.
    instruction, rec = lower_one("0320d1e7", thumb=False)  # ldrb r2, [r1, r3]
    check("a plain indexed load still writes nothing back",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_WRITEBACK),
           bool(rec.flags & irmod.IF_PREINDEX)), ("ldrb", False, True))

    # `ldr r2, [r3, r2, lsl #5]!` -- pre-indexed, and the register it loads
    # into is the one the address was computed from. ARM computes the address,
    # performs the access, and only then writes the base back, so the write-back
    # has to use the address already computed. Recomputing it afterwards reads
    # an r2 the load has just replaced, and leaves r3 pointing wherever the
    # loaded word happened to say. 816 instructions in one staged app write a
    # base back; CRI's USM header parser is built out of this one, and with it
    # wrong the movie never loads.

    body = emit_one("8222b3e7", thumb=False)  # ldr r2, [r3, r2, lsl #5]!
    check("pre-indexed write-back reuses the computed address",
          "uint32_t wb = ea;" in body and "c->r[3] = wb;" in body, True)
    check("pre-indexed write-back is not recomputed after the load",
          "c->r[3] = c->r[3] +" in body, False)

    # The Thumb two-operand form must keep working: there rd really is rm.
    instruction, rec = lower_one("8404", thumb=True)
    check("Thumb lsls rd, rm, #imm still folds rd into rm",
          (rec.rd, rec.rm, rec.shift_amt), (4, 0, 18))

    # capstone reports `update_flags` for adc/sbc/rsc whichever way the S bit
    # went: their carry-in is an implicit CPSR use and its detail field does not
    # separate use from def. gcc's __divsi3 is a chain of `cmp` / `adc` /
    # `subhs` triples, so an `adc` that rewrites the carry leaves every `subhs`
    # behind it dead and the remainder never shrinks -- 18432000/44100 came back
    # as 511 instead of 417. An MP3 frame is then measured 512 bytes long
    # instead of 418, so FMOD's frame hunt walks the whole file a byte at a time
    # and hits EOF. 200 instructions of one staged app's reached code and 109 of
    # another's are one of these three with S clear.
    instruction, rec = lower_one("0000a0e0", thumb=False)  # adc r0, r0, r0
    check("ARM adc with S clear does not set flags",
          (instruction.mnemonic, instruction.update_flags,
           bool(rec.flags & irmod.IF_SETFLAGS)), ("adc", True, False))
    instruction, rec = lower_one("0000b0e0", thumb=False)  # adcs r0, r0, r0
    check("ARM adcs still sets them",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_SETFLAGS)), ("adcs", True))
    # The S sits in front of the condition, and no condition suffix opens with
    # one, so the two spellings stay apart.
    instruction, rec = lower_one("0100c320", thumb=False)  # sbchs r0, r3, r1
    check("a conditional sbc with S clear does not set them",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_SETFLAGS)), ("sbchs", False))
    instruction, rec = lower_one("0100d320", thumb=False)  # sbcshs r0, r3, r1
    check("a conditional sbc with S set does",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_SETFLAGS)), ("sbcshs", True))
    instruction, rec = lower_one("41eb0303", thumb=True)   # adc.w r3, r1, r3
    check("Thumb adc.w with S clear does not set them",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_SETFLAGS)), ("adc.w", False))
    instruction, rec = lower_one("51eb0303", thumb=True)   # adcs.w r3, r1, r3
    check("Thumb adcs.w does",
          (instruction.mnemonic, bool(rec.flags & irmod.IF_SETFLAGS)), ("adcs.w", True))
    # Nothing else may lose its S along the way: `subs` shares the mnemonic
    # shape and is what the chain's own bookkeeping runs on.
    instruction, rec = lower_one("015053e2", thumb=False)  # subs r5, r3, #1
    check("subs is untouched", (instruction.mnemonic,
          bool(rec.flags & irmod.IF_SETFLAGS)), ("subs", True))

    # ARM stores a data-processing immediate as an 8-bit value plus a rotation,
    # and capstone hands over both halves whenever that pair is not the only way
    # to spell the constant. Every data-processing arm of the lowering is
    # written against the operand count of the syntactic form, so the spare
    # operand sent 1,849 instructions of one staged app's reached code to
    # UNSUPPORTED -- among them the 0x7fffffff a float absolute value is masked
    # with.
    instruction, rec = lower_one("8004e0e3", thumb=False)  # mvn r0, #128, #8
    check("ARM rotated immediate is folded into one constant",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, hex(rec.imm)),
          ("mvn", "MVN", 0, hex(0x80000000)))
    instruction, rec = lower_one("141c81e2", thumb=False)  # add r1, r1, #20, #24
    check("the three-operand form folds it too",
          (instruction.mnemonic, rec.rd, rec.rn, hex(rec.imm)), ("add", 1, 1, hex(0x1400)))
    # The fold reads the last two operands, so an immediate that capstone has
    # already spelled out must not be mistaken for half of a pair.
    instruction, rec = lower_one("141081e2", thumb=False)  # add r1, r1, #20
    check("a plain immediate is left alone",
          (instruction.mnemonic, rec.rd, rec.rn, hex(rec.imm)), ("add", 1, 1, hex(0x14)))

    # `strex rd, rt, [rn]` names the status register first and the value
    # second, so reading them in the other order stores the success code where
    # the value belongs. 1,160 instructions of one staged app's reached code are
    # one half of the pair or the other, and every one was a hard stop while the
    # lowering had no arm for them.
    instruction, rec = lower_one("9f0f91e1", thumb=False)  # ldrex r0, [r1]
    check("ldrex loads through the base register",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rn), ("LDREX", 0, 1))
    instruction, rec = lower_one("910f82e1", thumb=False)  # strex r0, r1, [r2]
    check("strex separates status, value and address",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.rn), ("STREX", 0, 1, 2))
    # Thumb-2 allows a displacement here that ARM does not. It used to be
    # refused, which made every loop built on one a hard stop -- one guest
    # increments a refcount at `[r0, #8]` that way -- so it is carried in the
    # immediate and the runtime adds it to the base.
    instruction, rec = lower_one("42e80110", thumb=True)  # strex r0, r1, [r2, #4]
    check("a displaced exclusive store carries its displacement",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.rn,
           rec.imm),
          ("strex", "STREX", 0, 1, 2, 4))
    instruction, rec = lower_one("50e8021f", thumb=True)  # ldrex r1, [r0, #8]
    check("and a displaced exclusive load carries its own",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.imm),
          ("LDREX", 1, 0, 8))

    # `vaddl.u8 q8, d16, d17` -- the destination Q register is the pair the
    # sources live in, which is legal and is what compilers emit. Sixteen-bit
    # results written in place land on top of the eight-bit inputs still to be
    # read, so every lane after the first reads back the high byte of the
    # result before it. The whole of CRI's motion compensation is built out of
    # this instruction, and the movie came out as the right blocks in the right
    # places with noise where the detail should be.
    body = emit_one("a100c0f3", thumb=False)  # vaddl.u8 q8, d16, d17
    check("widening add stores no lane before every lane is read",
          body.index("uint64_t t[") < body.index("g_setlane"), True)
    check("widening add reads its sources through the temporary",
          body.count("t[") >= 16, True)

    # `vnmla.f32 s14, s8, s10`, out of a staged app. ARM puts the sign on the
    # whole accumulate rather than on the product, so a lowering that reads it
    # as a vmla with a negated multiplicand computes n*m - d and agrees with the
    # hardware only while the accumulator happens to be zero.
    instruction, rec = lower_one("457a14ee", thumb=False)
    check("vnmla is its own operation, not a negated vmla",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm),
          ("vnmla.f32", "VNMLA", 14, 8, 10))
    # Written as ARM's FPAdd(-d, -(n*m)) rather than -(d + n*m): the same
    # number, except that an exact cancellation is +0 as the hardware gives it.
    check("the emitted vnmla negates the accumulator and the product",
          emit_one("457a14ee", thumb=False),
          "g_setsf(c, 14, -g_sf(c, 14) + -(g_sf(c, 8) * g_sf(c, 10)));")
    # `vnmls.f64 d6, d5, d7`. D registers are two NEON lanes
    # everywhere except under `.f64`, where they are one scalar double.
    instruction, rec = lower_one("15ee076b", thumb=True)
    check("vnmls on a double is scalar, not a two-lane vector",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op],
           bool(rec.extra & irmod.FP_DOUBLE)),
          ("vnmls.f64", "VNMLS", True))

    # `uxtb16 r0, r2, ror #8`. Two bytes are extended at once into
    # separate halfwords of the result, and the rotate chooses which two, so
    # losing either the pairing or the rotate is a plausible wrong number
    # rather than a failure.
    instruction, rec = lower_one("7204cfe6", thumb=False)
    check("uxtb16 keeps the rotate that picks its bytes",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm,
           rec.shift_type, rec.shift_amt),
          ("uxtb16", "UXTB16", 0, 2, irmod.SH_ROR, 8))
    body = emit_one("7204cfe6", thumb=False)
    check("uxtb16 takes both bytes from the rotated word",
          "g_ror(c->r[2], 8)" in body and "(t >> 16) & 0xffu" in body, True)
    # `uxtab16 r0, r3, r2, ror #8`: the accumulate is per halfword, so the two
    # results must take their addends from the two halves of rn separately or
    # the low one carries into a number it has nothing to do with.
    body = emit_one("7204c3e6", thumb=False)
    check("uxtab16 accumulates each halfword against its own half of rn",
          "(c->r[3] & 0xffffu)" in body and "(c->r[3] >> 16)" in body, True)


@tier("anywhere")
def check_neon_lowering() -> None:
    """The vector maths Unity 4 ships as hand-written assembly, lowered an encoding at a time."""
    # The vector maths Unity 4 ships as hand-written assembly. Every check here
    # is on an encoding taken out of a staged app, and every one of them guards
    # a reading that produces a wrong vector rather than an error -- the failure
    # then surfaces as a wrong pixel or a wrong contact normal somewhere else
    # entirely. The element-level semantics behind them were settled by running
    # this host's own NEON against each candidate, exhaustively for the two
    # estimates and over randomised register files for the rest.
    print("\nNEON lowering")

    # `vext.32 q1, q11, q13, #1`. The encoded field is a byte
    # offset; the assembler prints it divided by the element size it happened
    # to name. Carrying the printed number through rotates the window by a
    # quarter of the distance asked for, and the same `#1` means eight bytes
    # under `.64`.
    instruction, rec = lower_one("ea24b6f2", thumb=False)
    check("vext.32 #1 is a four-byte offset",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm, rec.imm),
          ("vext.32", "VN_EXT", 2, 22, 26, 4))
    instruction, rec = lower_one("66c8f2f2", thumb=False)
    check("vext.64 #1 is an eight-byte offset", (rec.imm, rec.extra & 1), (8, 1))
    # At offset zero the window has not moved, so the result is the first
    # operand outright -- the second contributes nothing at all.
    check("vext #0 copies rn, not rm",
          emit_one("f4ef0100", thumb=True),
          "c->d[16] = c->d[4];")

    # `vpadd.f32 d18, d19, d18` is horizontal: each source
    # contributes the sum of its own two lanes, and this one names its second
    # source as the destination, so a lane stored early destroys a lane not yet
    # read.
    instruction, rec = lower_one("a22d43f3", thumb=False)
    check("vpadd pairs within each source",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm), ("VN_PADD", 18, 19, 18))
    body = emit_one("a22d43f3", thumb=False)
    check("vpadd stores no lane before both sources are read",
          body.index("uint64_t t[") < body.index("g_setlane"), True)

    # `vzip.32 q0, q14` and `vuzp` are inverse permutations of the
    # same pair, so reading one as the other transposes a matrix backwards.
    instruction, rec = lower_one("ec01baf3", thumb=False)
    check("vzip is not vuzp",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm),
          ("vzip.32", "VN_ZIP", 0, 28))
    body = emit_one("ec01baf3", thumb=False)
    check("vzip interleaves rd and rm from lane zero of each",
          "g_setlane(ta, 0, 4, g_lane(a, 0, 4));" in body
          and "g_setlane(ta, 1, 4, g_lane(b, 0, 4));" in body, True)
    # `vuzp.32 q1, q2` shares the interpreter's case with vzip, so
    # it is pinned here rather than assumed to have survived the merge.
    instruction, rec = lower_one("4421baf3", thumb=False)
    check("vuzp is still its own opcode",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.extra),
          ("vuzp.32", "VN_UZP", 2, 4, 0x05))
    # `vtrn.32 d8, d7`: the odd lanes of the first register trade
    # places with the even lanes of the second, which is a swap and not a copy.
    instruction, rec = lower_one("8780baf3", thumb=False)
    check("vtrn on a D pair", (irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.extra & 1),
          ("VN_TRN", 8, 7, 0))
    instruction, rec = lower_one("e420faf3", thumb=False)  # vtrn.32 q9, q10
    check("vtrn on a Q pair keeps the quad bit", (rec.rd, rec.rm, rec.extra & 1),
          (18, 20, 1))

    # The comparisons all share one opcode and differ only in the predicate in
    # `extra`, so a predicate read from the wrong bits inverts a mask that vbsl
    # is about to select on. `vclt.f32 q4, q11, #0` and
    # `vcgt.f32 q10, q11, q9` are the two shapes that appear.
    def cmp_of(hexbytes: str):
        instruction, rec = lower_one(hexbytes, thumb=False)
        return (instruction.mnemonic, irmod.OP_NAMES[rec.op],
                (rec.extra >> irmod.NEON_CMP_SHIFT) & 7, rec.rn, rec.rm)

    check("vceq against zero", cmp_of("6225f9f3"),
          ("vceq.f32", "VN_CMP", irmod.NCMP_EQ, 18, irmod.NO_REG))
    check("vclt against zero is not vcgt", cmp_of("6686b9f3"),
          ("vclt.f32", "VN_CMP", irmod.NCMP_LT, 22, irmod.NO_REG))
    check("vcgt between registers", cmp_of("e24e66f3"),
          ("vcgt.f32", "VN_CMP", irmod.NCMP_GT, 22, 18))
    check("vcge between registers", cmp_of("e66e48f3"),
          ("vcge.f32", "VN_CMP", irmod.NCMP_GE, 24, 22))
    # A true lane is every bit set. Setting it to one instead leaves vbsl
    # selecting a single bit out of each element.
    body = emit_one("e24e66f3", thumb=False)
    check("a true comparison lane is all ones", "~(uint64_t)0" in body, True)

    # `vrev64.32 q14, q14` reverses lanes inside each 64-bit half,
    # not across the register: the mnemonic names the container and the
    # datatype the element, and only their ratio decides how far anything moves.
    instruction, rec = lower_one("6cc0f8f3", thumb=False)
    check("vrev64.32 reverses within each doubleword",
          (irmod.OP_NAMES[rec.op], (rec.extra >> irmod.NEON_REV_SHIFT) & 3,
           (rec.extra >> 1) & 3), ("VN_REV", 3, 2))
    body = emit_one("6cc0f8f3", thumb=False)
    check("vrev64.32 swaps lanes 0-1 and 2-3, never 0-3",
          "t[0] = g_lane(a, 1, 4);" in body and "t[3] = g_lane(a, 2, 4);" in body,
          True)

    # `vbsl q4, q10, q8`. The destination arrives holding the mask
    # and is therefore a third source; treating it as write-only selects on
    # whatever the previous result left behind.
    instruction, rec = lower_one("f08114f3", thumb=False)
    check("vbsl names mask, then-value and else-value",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm), ("VN_BSL", 8, 20, 16))
    check("vbsl selects with the destination as the mask",
          "c->d[8] = (c->d[20] & c->d[8]) | (c->d[16] & ~c->d[8]);"
          in emit_one("f08114f3", thumb=False), True)

    # `vmov.32 r1, d17[1]` and `vmov.u16 r0, d16[0]`.
    # Capstone never fills in the lane subscript, so it has to come from the
    # text; without it every one of these reads lane zero, and the 16-bit form
    # additionally says how the lane reaches the top of the register.
    instruction, rec = lower_one("901b31ee", thumb=False)
    check("vmov to a core register keeps its lane subscript",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm), ("VN_TO_CORE", 1, 17, 1))
    instruction, rec = lower_one("b00b90ee", thumb=False)
    check("vmov.u16 to a core register is a zero-extended halfword",
          (rec.rd, rec.rm, rec.imm, (rec.extra >> 1) & 3, (rec.extra >> 3) & 3),
          (0, 16, 0, 1, irmod.NK_UNSIGNED))

    # `vmov.32 d0[0], r4` and `vmov.32 d0[1], r5`, the two instructions FMOD's
    # mixer opens with. The lane subscript sits on the *first* operand in this
    # direction, so the trailing-bracket search that finds the other one never
    # matched: the pair lowered to nothing and stopped the guest thread the
    # moment a sound was mixed.
    instruction, rec = lower_one("104b00ee", thumb=False)
    check("vmov from a core register names lane, destination and source",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm, (rec.extra >> 1) & 3),
          ("VN_FROM_CORE", 0, 4, 0, 2))
    instruction, rec = lower_one("105b20ee", thumb=False)
    check("vmov from a core register keeps the high lane subscript",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm), ("VN_FROM_CORE", 0, 5, 1))
    check("vmov from a core register writes one lane and leaves the rest",
          "g_setlane(g_vec(c, 0), 1, 4, c->r[5]);"
          in emit_one("105b20ee", thumb=False), True)

    # The armv7s dialect. An armv7s slice is the same program as the armv7 one
    # beside it, compiled with VFPv4 and hardware divide allowed, so what has
    # to be pinned is not that these decode -- capstone decodes them in plain
    # CS_MODE_ARM and CS_MODE_THUMB, with no v8 flag -- but that the lowering
    # takes them, in both instruction sets, and that it tells the scalar forms
    # from the vector ones. Nothing under apps/ carries an armv7s slice, so
    # nothing else in this suite would notice any of it breaking.
    for hexbytes, thumb, want, rd, rn, rm in (
        ("11f210e7", False, "SDIV", 0, 1, 2),
        ("14f533e7", False, "UDIV", 3, 4, 5),
        ("91fbf2f0", True, "SDIV", 0, 1, 2),
        ("b4fbf5f3", True, "UDIV", 3, 4, 5),
    ):
        instruction, rec = lower_one(hexbytes, thumb)
        check(f"{'Thumb' if thumb else 'ARM'} {instruction.mnemonic} is a divide",
              (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm),
              (want, rd, rn, rm))

    # The fused multiply-accumulate, which is the half of armv7s that is not
    # just a faster armv7: armv7 has no encoding of either, and `clang -arch
    # armv7s` writes them for vfmaq_f32 and its siblings.
    # The scalar S and D forms are VFP and belong to the scalar register file;
    # the D form with an f32 datatype is two lanes and belongs to NEON, and
    # telling those two apart is the whole difficulty -- `vfma.f64 d0, d1, d2`
    # and `vfma.f32 d12, d13, d14` differ only in the datatype.
    instruction, rec = lower_one("a0ee810a", thumb=True)   # vfma.f32 s0, s1, s2
    check("a single-precision vfma is scalar VFP",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm), ("VFMA", 0, 1, 2))
    instruction, rec = lower_one("a1ee020b", thumb=True)   # vfma.f64 d0, d1, d2
    check("a double-precision vfma is scalar VFP too",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm), ("VFMA", 0, 1, 2))

    for hexbytes, thumb, want, rd, rn, rm, quad in (
        ("540c02f2", False, "VN_FMA", 0, 2, 4, True),    # vfma.f32 q0, q1, q2
        ("b1fc20f2", False, "VN_FMS", 15, 16, 17, False),  # vfms.f32 d15,d16,d17
        ("02ef540c", True, "VN_FMA", 0, 2, 4, True),     # vfma.f32 q0, q1, q2
        ("0def1ecc", True, "VN_FMA", 12, 13, 14, False),  # vfma.f32 d12,d13,d14
    ):
        instruction, rec = lower_one(hexbytes, thumb)
        check(f"{'Thumb' if thumb else 'ARM'} {instruction.mnemonic} {instruction.op_str} is NEON",
              (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm,
               bool(rec.extra & irmod.NEON_QUAD),
               (rec.extra >> 1) & 3, (rec.extra >> 3) & 3),
              (want, rd, rn, rm, quad, 2, irmod.NK_FLOAT))

    # `vmovn.i32 d16, q8` truncates where vqmovn would saturate,
    # and `extra` carries the destination's lane size rather than the source's.
    instruction, rec = lower_one("2002f6f3", thumb=False)
    check("vmovn narrows to half the named element size",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rm, (rec.extra >> 1) & 3, rec.extra & 1),
          ("VN_MOVN", 16, 16, 1, 0))

    # `vmvn.i32 q8, #0xffff`. Capstone prints what the encoding
    # expands to, which is the value *before* the inversion the mnemonic
    # applies, so lowering it as a plain vmov loads the exact complement of
    # what the guest asked for.
    instruction, rec = lower_one("7f0cc7f3", thumb=False)
    check("vmvn of an immediate stores the complement",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.imm), ("VN_MOVI", 16, 0xFFFF0000))
    instruction, rec = lower_one("e025f0f3", thumb=False)  # vmvn q9, q8
    check("vmvn of a register is its own operation",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rm), ("VN_MVN", 18, 16))

    # The reciprocal estimates and their Newton-Raphson steps. The estimates
    # are architecturally exact -- every mantissa maps to one specified result
    # -- so they stay in the interpreter, where one implementation was matched
    # against this host's NEON across all 2^32 single-precision inputs.
    for hexbytes, want in (("e245fbf3", ("VN_RSQRTE", 20, irmod.NO_REG, 18)),
                           ("6865fbf3", ("VN_RECPE", 22, irmod.NO_REG, 24)),
                           ("f46f66f2", ("VN_RSQRTS", 22, 22, 20)),
                           ("f68f48f2", ("VN_RECPS", 24, 24, 22))):
        instruction, rec = lower_one(hexbytes, thumb=False)
        check(f"{instruction.mnemonic} lowers to its own operation",
              (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm), want)
    # Infinity against zero is what normalizing a zero-length vector reaches,
    # and there the step returns its own identity rather than the NaN the
    # arithmetic gives; losing that turns a degenerate normal into NaN, which
    # then spreads through every transform it touches.
    body = emit_one("f46f66f2", thumb=False)
    check("the rsqrt step answers 1.5 for infinity against zero",
          "__builtin_isinf" in body and "1.5f" in body, True)
    check("the recip step answers 2.0 for infinity against zero",
          "2.0f" in emit_one("f68f48f2", thumb=False), True)


@tier("anywhere")
def check_neon_lowering_the_deferred_set() -> None:
    """The rest of the SIMD the five guest binaries reach, lowered an encoding at a time."""
    # The rest of the SIMD the five guest binaries actually reach. Every
    # encoding below was taken out of one of them by disassembling each
    # function and running the result back through this lowering, so the set is
    # what the apps use rather than what the manual lists; the per-element
    # semantics were settled by running this host's own NEON against each
    # candidate over randomised register files.
    print("\nNEON lowering: the deferred set")

    # `vst1.32 {d9[1]}, [sp]` -- 71 of these across three staged apps, and by a
    # wide margin the commonest thing the lowering refused. One lane is four
    # bytes; the whole-register form is eight, so lowering it as that would take
    # the lane beside it along.
    instruction, rec = lower_one("8df98f98", thumb=True)
    check("vst1 to one lane names the lane, not just the register",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.imm, rec.rn),
          ("vst1.32", "VN_ST1_LANE", 9, 1, 13))
    check("a single-lane store writes four bytes",
          "g_w32(ea, (uint32_t)g_lane(g_vec(c, 9), 1, 4));"
          in emit_one("8df98f98", thumb=True), True)
    # `vst1.32 {d3[0]}, [r4]!` advances by the element, not by the register.
    instruction, rec = lower_one("0d3884f4", thumb=False)
    check("its write-back is one element wide",
          (rec.rd, rec.imm, bool(rec.flags & irmod.IF_WRITEBACK)), (3, 0, True))
    check("...spelled as such in the emitted code",
          "c->r[4] = ea + 4;" in emit_one("0d3884f4", thumb=False), True)
    # `vst1.32 {d20[0]}, [r2:0x20]` -- capstone reports the encoding's alignment
    # hint as the memory operand's displacement. Adding it would store the lane
    # 32 bytes past where the guest asked, which lands inside whatever follows.
    instruction, rec = lower_one("3f48c2f4", thumb=False)
    check("an alignment qualifier is not an offset",
          (rec.rd, rec.rn, rec.imm, "+ 32" in emit_one("3f48c2f4", thumb=False)),
          (20, 2, 0, False))

    # `vld2.32 {d2, d3, d4, d5}, [r5:0x80]`. The four registers are two passes
    # of a *pair*, and ARM pairs (d2, d4) and (d3, d5) -- never the adjacent
    # ones the list appears to name. Read the other way an x,y stream comes back
    # split across the wrong registers.
    instruction, rec = lower_one("af2325f4", thumb=False)
    check("vld2 with four registers is two passes of a pair",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.imm, rec.shift_type,
           rec.rs, rec.shift_amt),
          ("vld2.32", "VN_LDN", 2, 2, 2, 4))
    body = emit_one("af2325f4", thumb=False)
    check("its first pass fills d2 and d4, not d2 and d3",
          "g_setlane(g_vec(c, 2), 0, 4, g_r32(ea));" in body
          and "g_setlane(g_vec(c, 4), 0, 4, g_r32(ea));" in body
          and "g_setlane(g_vec(c, 3), 0, 4, g_r32(ea));" in body, True)
    # `vld4.32 {d0, d2, d4, d6}, [r0]!` -- one pass of four members with the
    # registers strided by two. The stride is spelled only by which registers
    # were listed.
    instruction, rec = lower_one("8d0120f4", thumb=False)
    check("vld4 recovers its register stride from the list",
          (irmod.OP_NAMES[rec.op], rec.imm, rec.shift_type, rec.rs, rec.shift_amt),
          ("VN_LDN", 0, 4, 2, 4))
    body = emit_one("8d0120f4", thumb=False)
    check("...so consecutive words go to d0, d2, d4, d6",
          all(f"g_setlane(g_vec(c, {r}), 0, 4, g_r32(ea));" in body
              for r in (0, 2, 4, 6)), True)
    check("and the base advances by everything transferred",
          "c->r[0] = ea;" in body, True)
    # `vst2.32 {d2, d3, d4, d5}, [r5:0x80]!` is the same permutation outwards.
    instruction, rec = lower_one("ad2305f4", thumb=False)
    check("vst2 is the load's inverse, not its own opcode",
          (irmod.OP_NAMES[rec.op], rec.imm, rec.shift_type, rec.rs), ("VN_STN", 2, 2, 2))

    # `vmull.s16 q14, d22, d0[0]`. Sixteen-bit inputs, a thirty-two-bit product,
    # and a coefficient broadcast from one lane: read as the element-wise
    # multiply it would keep only the low half of every product.
    instruction, rec = lower_one("d6efc0ca", thumb=True)
    check("vmull widens and keeps its lane subscript",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm, rec.imm,
           bool(rec.extra & irmod.NEON_BYLANE), (rec.extra >> 1) & 3),
          ("vmull.s16", "VN_MULL", 28, 22, 0, 0, True, 1))
    body = emit_one("d6efc0ca", thumb=True)
    check("its destination lanes are twice its sources'",
          "g_setlane(d, 3, 4, t[3]);" in body and "g_lane(a, 3, 2)" in body, True)
    check("the broadcast lane is read once, before anything is stored",
          body.index("const uint64_t bs") < body.index("t[0] ="), True)
    # `vmull.s16 q6, d18, d0[2]` takes lane 2, so the subscript is
    # not decoration.
    instruction, rec = lower_one("92efe0ca", thumb=True)
    check("a different lane subscript reaches the record", rec.imm, 2)
    # `vmlsl.s16 q13, d24, d0[1]` subtracts into a destination that
    # already holds the previous product, so it is a third source.
    instruction, rec = lower_one("d8efc8a6", thumb=True)
    check("vmlsl accumulates rather than replacing",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm, rec.imm),
          ("vmlsl.s16", "VN_MLSL", 26, 24, 0, 1))
    check("...reading the wide destination back to do it",
          "t[0] = g_lane(d, 0, 4) - " in emit_one("d8efc8a6", thumb=True), True)

    # `vqrshrn.s32 d8, q14, #0xd`, the instruction after the vmull
    # pair. Round, narrow, clamp -- in that order. Clamping first would pin
    # every accumulator that is merely wide until the shift makes it fit.
    instruction, rec = lower_one("93ef7c89", thumb=True)
    check("vqrshrn narrows to half the named element size",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm,
           (rec.extra >> 1) & 3, rec.shift_amt),
          ("vqrshrn.s32", "VN_QRSHRN", 8, 28, 13, 1, 0))
    body = emit_one("93ef7c89", thumb=True)
    check("it rounds by half a unit of the result before shifting",
          "+ 4096) >> 13" in body, True)
    check("and saturates signed, at the destination's width",
          "g_sat_s(" in body and ", 2);" in body, True)
    check("no lane is stored before every one is computed",
          body.index("uint64_t t[") < body.index("g_setlane"), True)

    # `vorr.i32 q9, #0x3f000000`. Two operands and a datatype where the register
    # form has three and none: the destination is a source, so emitting a move
    # would drop the bits already there.
    instruction, rec = lower_one("c3ef5f27", thumb=True)
    check("vorr against an immediate is not vmov",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.imm),
          ("vorr.i32", "VN_ORR_IMM", 18, 0x3F000000))
    check("it ors into what the register already holds",
          "g_setlane(d, 0, 4, g_lane(d, 0, 4) | 0x3f000000ull);"
          in emit_one("c3ef5f27", thumb=True), True)

    # `vqsub.u8 q11, q12, q11`. The clamp is the whole difference from the plain
    # subtract, and it shows only at the ends: a channel that goes one step
    # under black wraps to white without it.
    instruction, rec = lower_one("f66248f3", thumb=False)
    check("vqsub saturates rather than wrapping",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm,
           (rec.extra >> 3) & 3),
          ("vqsub.u8", "VN_QSUB", 22, 24, 22, irmod.NK_UNSIGNED))
    check("...at zero, because the datatype is unsigned",
          "g_sat_u(" in emit_one("f66248f3", thumb=False), True)

    # `vtst.32 q12, q13, q12`. A comparison in all but name, so a true lane is
    # every bit set and not one -- the vbsl that follows selects on the whole
    # lane.
    instruction, rec = lower_one("f8886af2", thumb=False)
    check("vtst names both sources", (instruction.mnemonic, irmod.OP_NAMES[rec.op],
                                      rec.rd, rec.rn, rec.rm),
          ("vtst.32", "VN_TST", 24, 26, 24))
    check("a lane with bits in common comes back all ones",
          "~(uint64_t)0" in emit_one("f8886af2", thumb=False), True)

    # `vshr.s32 q8, q8, #0x1f` is a sign mask. VN_RSHR would add half a unit
    # first, which turns 0 and -1 into 0 and 0.
    instruction, rec = lower_one("7000e1f2", thumb=False)
    check("vshr does not round the way vrshr does",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm),
          ("vshr.s32", "VN_SHR", 16, 16, 31))
    body = emit_one("7000e1f2", thumb=False)
    check("its shift is arithmetic for a signed datatype",
          "g_sext(g_lane(a, 0, 4), 4) >> 31" in body, True)


@tier("anywhere")
def check_neon_lowering_the_census_set() -> None:
    """The SIMD a census of every staged app named, lowered an encoding at a time."""
    # The set a census of every staged app named, rather than an app that
    # stopped. An app stopped on `vshl.u32 q10, q5, q10`; counting first showed
    # that encoding to be one of 4,511 instructions across fifty-three forms, of
    # which vshl alone was 2,760. Every check below is on an encoding taken out
    # of one of those apps, and the numbers the execution check further down
    # compares against came from running this machine's own arm64 NEON on the
    # same register file.
    print("\nNEON lowering: the census set")

    # `vshl` in both its spellings, and they are different instructions. The
    # immediate form is `.i<size>` because a left shift discards the top bits
    # whatever they meant; the register form takes a *signed* amount per lane
    # and shifts right when it is negative, so it cannot share VN_SHR.
    instruction, rec = lower_one("7665e4f2", thumb=False)
    check("vshl by an immediate is its own operation",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm),
          ("vshl.i32", "VN_SHL", 22, 22, 4))
    # The encoding one staged app dies on, every frame.
    instruction, rec = lower_one("64ffca44", thumb=True)
    check("vshl by a register names the value and the amounts apart",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm),
          ("vshl.u32", "VN_SHL_REG", 20, 10, 20))
    # ARM prints this form as `Qd, Qm, Qn` so that it reads "shift Qm by Qn",
    # which is the reverse of every other three-operand NEON instruction.
    # Taking them the usual way round shifts the amounts by the data.
    body = emit_one("64ffca44", thumb=True)
    check("...with the second operand as the value, not the amount",
          "const uint8_t* a = g_vec(c, 10);" in body
          and "const uint8_t* b = g_vec(c, 20);" in body, True)
    check("a negative amount shifts the other way",
          "sh >= 0 ?" in body and "(v >> -sh)" in body, True)
    instruction, rec = lower_one("53efacc4", thumb=True)
    check("the register form on a D pair keeps its lane size",
          (irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm, rec.extra & 1,
           (rec.extra >> 1) & 3), ("VN_SHL_REG", 28, 28, 19, 0, 1))

    # `vshleq.i32` and `vmovlne.u32` -- two staged apps write both inside IT
    # blocks. A stem the `_V_STEMS` set does not know keeps its condition
    # suffix, so the arm that handles the instruction never matches it however
    # complete that arm is: the same failure `fstmiaxeq` caused once already.
    # These decode the IT and the instruction in one session, because that is
    # the only way capstone attaches the condition at all.
    def lower_in_it(hexbytes: str):
        md = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB)
        md.detail = True
        out = list(md.disasm(bytes.fromhex(hexbytes), 0x1000))[-1]
        return out, irmod.lower(out, True)

    instruction, rec = lower_in_it("08bff8ef7665")
    check("a conditional vshl still lowers",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.cond),
          ("vshleq.i32", "VN_SHL", 0))
    instruction, rec = lower_in_it("18bfe0ff300a")
    check("a conditional vmovl still lowers",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.cond),
          ("vmovlne.u32", "VN_MOVL", 1))

    # `vsra.s32 q8, q15, #8`. The destination arrives holding the running sum,
    # so it is a third source: lowered as a plain shift into rd it would keep
    # only the last term.
    instruction, rec = lower_one("f8ef7e01", thumb=True)
    check("vsra accumulates rather than replacing",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm),
          ("vsra.s32", "VN_SRA", 16, 30, 8))
    check("...reading the destination back to do it",
          "g_lane(d, 0, 4) + " in emit_one("f8ef7e01", thumb=True), True)

    # `vmovl.u16 q11, d22` -- 1,031 of these across nine apps, the second
    # commonest gap. Eight bytes in, sixteen out, and the datatype is the whole
    # content of the instruction: read as a plain vmov it would copy the
    # register beside the source into the top half.
    instruction, rec = lower_one("d0ff366a", thumb=True)
    check("vmovl widens every lane",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm,
           (rec.extra >> 1) & 3, (rec.extra >> 3) & 3),
          ("vmovl.u16", "VN_MOVL", 22, 22, 1, irmod.NK_UNSIGNED))
    instruction, rec = lower_one("d0ef300a", thumb=True)
    check("...sign-extending when the datatype says so",
          ((rec.extra >> 3) & 3, "g_sext" in emit_one("d0ef300a", thumb=True)),
          (irmod.NK_SIGNED, True))
    check("the destination is the pair the source sits in, so nothing is "
          "stored early",
          emit_one("d0ff366a", thumb=True).index("uint64_t t[")
          < emit_one("d0ff366a", thumb=True).index("g_setlane"), True)

    # `vshrn.i16 d23, q11, #2` narrows and truncates where vrshrn rounds, and
    # `extra` carries the destination's lane size rather than the source's.
    instruction, rec = lower_one("ceef3678", thumb=True)
    check("vshrn narrows to half the named element size",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm,
           (rec.extra >> 1) & 3, rec.extra & 1),
          ("vshrn.i16", "VN_SHRN", 23, 22, 2, 0, 0))
    check("and does not round the way vrshrn does",
          "+ 2) >>" not in emit_one("ceef3678", thumb=True), True)

    # `vshll.i32 q11, d19, #32` shifts by the whole source width, which leaves
    # nothing of the source in the low half -- ARM gives that form its own
    # `.i` spelling because no signedness is needed. `vshll.u8 q0, d1, #3`
    # shifts by less and does extend first.
    instruction, rec = lower_one("2363faf3", thumb=False)
    check("vshll by the element width needs no signedness",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm,
           (rec.extra >> 3) & 3), ("vshll.i32", "VN_SHLL", 22, 19, 32, irmod.NK_INT))
    instruction, rec = lower_one("110a8bf3", thumb=False)
    check("a shorter vshll names one", (irmod.OP_NAMES[rec.op], rec.imm,
                                        (rec.extra >> 3) & 3),
          ("VN_SHLL", 3, irmod.NK_UNSIGNED))

    # `vsubl.u8 q15, d25, d1` and `vsubw.u16 q12, q12, d23` are the mirrors of
    # vaddl and vaddw, and differ from each other in which size `extra`
    # carries: the narrow one where both sources are narrow, the wide one
    # where only the second is.
    instruction, rec = lower_one("c9ff81e2", thumb=True)
    check("vsubl widens both sources",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm,
           (rec.extra >> 1) & 3), ("vsubl.u8", "VN_SUBL", 30, 25, 1, 0))
    instruction, rec = lower_one("d8ffa783", thumb=True)
    check("vsubw widens only the second",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm,
           (rec.extra >> 1) & 3), ("vsubw.u16", "VN_SUBW", 24, 24, 23, 2))

    # `vaddhn.i16 d25, q0, q2` keeps the *high* half of each sum. The low
    # half, which a narrowing move would keep, is the half it throws away, and
    # `imm` is the only thing separating it from vsubhn.
    instruction, rec = lower_one("c0ef0494", thumb=True)
    check("vaddhn keeps the high half of each result",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm,
           rec.imm, (rec.extra >> 1) & 3),
          ("vaddhn.i16", "VN_ADDHN", 25, 0, 4, 0, 0))
    check("...by shifting down the destination's own width",
          ") >> 8;" in emit_one("c0ef0494", thumb=True), True)
    instruction, rec = lower_one("023680f2", thumb=False)
    check("vsubhn is the same operation with the other sign",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.imm),
          ("vsubhn.i16", "VN_ADDHN", 1))

    # `vpaddl.u16 q8, q8` and `vpadal.u16 q2, q14`: adjacent lanes into lanes
    # twice as wide, inside the same register width -- and the source is
    # usually the destination, so every lane has to be read before any is
    # written. vpadal additionally adds into what the destination holds.
    instruction, rec = lower_one("f4ffe002", thumb=True)
    check("vpaddl pairs within one register",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm,
           (rec.extra >> 1) & 3), ("vpaddl.u16", "VN_PADDL", 16, 16, 1))
    instruction, rec = lower_one("b4ffec46", thumb=True)
    check("vpadal is vpaddl with the destination as a source",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm),
          ("vpadal.u16", "VN_PADAL", 4, 28))
    check("...spelled as such in the emitted code",
          "+ g_lane(d, 0, 4)" in emit_one("b4ffec46", thumb=True), True)

    # `vpmax.u32` and `vpmin.u32` are horizontal like vpadd and, like it, have
    # no quadword form: each source supplies one half of the result.
    instruction, rec = lower_one("020a21f3", thumb=False)
    check("vpmax reduces within each source",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm),
          ("vpmax.u32", "VN_PMAX", 0, 1, 2))
    instruction, rec = lower_one("120a21f3", thumb=False)
    check("vpmin is not vpmax", irmod.OP_NAMES[rec.op], "VN_PMIN")

    # `vabd.u8 q2, q14, q2`. The subtraction is done wide and made positive
    # there: |0 - 255| is 255, which the byte-wide difference cannot hold.
    instruction, rec = lower_one("0cffc447", thumb=True)
    check("vabd is an absolute difference",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm),
          ("vabd.u8", "VN_ABD", 4, 28, 4))
    check("its unsigned form never wraps",
          "> g_lane(b, 0, 1) ?" in emit_one("0cffc447", thumb=True), True)
    check("its signed form widens first",
          "__int128" in emit_one("e8c76af2", thumb=False), True)

    # `vhadd.u32 q0, q0, q3` and `vhadd.u8 d16, d8, d13` were the last armv7
    # forms a re-census still found reached -- inside tables of addresses rather
    # than in code, but an ordinary instruction all the same, and the one a
    # decoder averages pixels with. vrhadd was lowered all along; this is the
    # one that truncates, and vhsub is the same encoding with the other sign.
    instruction, rec = lower_one("20ff4600", thumb=True)
    check("vhadd is a halving add of its own, not vrhadd",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm,
           (rec.extra >> 3) & 3),
          ("vhadd.u32", "VN_HADD", 0, 0, 6, irmod.NK_UNSIGNED))
    instruction, rec = lower_one("c00224f2", thumb=False)
    check("vhsub is its subtract, signed where the datatype says so",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm,
           (rec.extra >> 3) & 3),
          ("vhsub.s32", "VN_HSUB", 0, 20, 0, irmod.NK_SIGNED))
    check("an unsigned difference is formed wide, where it can go below zero",
          "((int64_t)g_lane(a, 0, 1) - (int64_t)g_lane(b, 0, 1)) >> 1"
          in emit_one("012203f3", thumb=False), True)
    instruction, rec = lower_in_it("08bf20ff4600")
    check("a conditional vhadd still lowers",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.cond),
          ("vhaddeq.u32", "VN_HADD", 0))
    # The check above asks the Python. The phone converts with the Rust, whose
    # stems are the keys of two tables of forms -- a stem list falling behind
    # is how `fstmiaxeq` once made two lowerings disagree on 205 bytes of one
    # app. That the tables' stems are the Python's exactly is held where the
    # tables are read (checks.image.check_the_floating_point_is_lowered_in_rust_by_the_forms_its_stems_name).

    # `vorn q12, q12, q13` is vbic with the complement on the other operand,
    # and `vbit`/`vbif` are vbsl with the mask moved out of the destination.
    instruction, rec = lower_one("78effa81", thumb=True)
    check("vorn complements its second operand",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm),
          ("vorn", "VN_ORN", 24, 24, 26))
    check("...and not its first",
          "c->d[24] = c->d[24] | ~c->d[26];" in emit_one("78effa81", thumb=True),
          True)
    instruction, rec = lower_one("d24126f3", thumb=False)
    check("vbit takes the mask as its last operand",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rn, rec.rm),
          ("vbit", "VN_BIT", 4, 22, 2))
    instruction, rec = lower_one("540132f3", thumb=False)
    check("vbif inverts that mask and nothing else",
          (irmod.OP_NAMES[rec.op], "~c->d[4]" in emit_one("540132f3", thumb=False)),
          ("VN_BIF", True))

    # `vsli.64 d16, d17, #8` and `vsri.32 d4, d5, #7`. The bits the shift
    # vacates keep whatever the destination held -- that is the whole reason
    # the instruction exists, and it makes the destination a source.
    instruction, rec = lower_one("c8ffb105", thumb=True)
    check("vsli inserts rather than replacing",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm),
          ("vsli.64", "VN_SLI", 16, 17, 8))
    check("...keeping the low bits the shift vacated",
          "0xffull" in emit_one("c8ffb105", thumb=True), True)
    instruction, rec = lower_one("1544b9f3", thumb=False)
    check("vsri keeps the high ones instead",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm,
           "0xfe000000ull" in emit_one("1544b9f3", thumb=False)),
          ("vsri.32", "VN_SRI", 4, 5, 7, True))

    # `vtbl.8 d5, {d19}, d16`. Capstone prints the braces but reports the
    # registers inside them as ordinary operands, so the operand count is the
    # only thing that says how long the table is. An index past its end is a
    # miss, and vtbl and vtbx disagree about what a miss leaves behind.
    instruction, rec = lower_one("b3ffa058", thumb=True)
    check("vtbl names its table by first register and length",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm,
           rec.shift_amt), ("vtbl.8", "VN_TBL", 5, 16, 19, 1))
    check("an index past the end writes zero",
          "? tbl[k] : 0;" in emit_one("b3ffa058", thumb=True), True)
    instruction, rec = lower_one("4969b7f3", thumb=False)
    check("vtbx spans two registers and leaves a miss alone",
          (irmod.OP_NAMES[rec.op], rec.imm, rec.shift_amt,
           "t[i] = tbl[k]; }" in emit_one("4969b7f3", thumb=False)),
          ("VN_TBX", 7, 2, True))

    # `vcvt.s32.f32 q1, q1, #4` is a conversion *and* a scale by 2^4. The
    # two-operand form has no third operand at all, so lowering this as that
    # would scale every value by a power of two; a staged app uses #4 to #16.
    instruction, rec = lower_one("bcef522f", thumb=True)
    check("vcvt with a third operand is fixed point",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.imm,
           (rec.extra >> 4) & 3, (rec.extra >> 1) & 3),
          ("vcvt.s32.f32", "VN_CVT_FIX", 2, 2, 4, irmod.FPK_S32, irmod.FPK_F32))
    check("the fraction bits multiply on the way to the integer",
          "* 16.0;" in emit_one("bcef522f", thumb=True), True)
    instruction, rec = lower_one("520ebcf2", thumb=False)
    check("and divide on the way back",
          (irmod.OP_NAMES[rec.op], "/ 16.0;" in emit_one("520ebcf2", thumb=False)),
          ("VN_CVT_FIX", True))

    # SWP, ARM's atomic exchange from before LDREX existed. Deprecated by the
    # time armv7 was defined and never emitted for it, so it turns up only in
    # an armv6 slice -- where it is how Mono writes a spinlock. One staged app
    # runs 48.8 million steps into its own startup and stops on one; there are
    # 185 in it and 196 in another. The encodings are the two forms as capstone
    # renders them.
    instruction, rec = lower_one("931005e1", thumb=False)
    check("swp is an exchange, not a stop",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.rn),
          ("swp", "SWP", 1, 3, 5))
    instruction, rec = lower_one("931045e1", thumb=False)
    check("...and the byte form is its own opcode",
          (instruction.mnemonic, irmod.OP_NAMES[rec.op], rec.rd, rec.rm, rec.rn),
          ("swpb", "SWPB", 1, 3, 5))
    # The interpreter is rust/crates/ios32-interpreter; the exchange is `swap` there.
    transfer = (ROOT / "rust/crates/ios32-interpreter/src/transfer.rs").read_text()
    swp = transfer[transfer.index("pub(crate) unsafe fn swap<const CHECK: bool>("):]
    swp = swp[:swp.index("\n}\n")]
    check("...answered with an atomic exchange rather than a load and a store",
          ("            Swapped::Word => (memory::xchg32(cx.base, addr, v)?, 4, v)," in swp,
           "            Swapped::Byte => (u32::from(memory::xchg8(cx.base, addr, v as u8)?), 1, u32::from(v as u8))," in swp,
           "        Op::Swp => access!(swap::<CHECK>(cx, rec, Swapped::Word)),\n"
           "        Op::Swpb => access!(swap::<CHECK>(cx, rec, Swapped::Byte)),\n"
           in (ROOT / "rust/crates/ios32-interpreter/src/execute.rs").read_text()),
          (True, True, True))
    # rd and rm are the same register in half of an app's uses -- `swp r1, r1,
    # [r3]` is the whole of a test-and-set -- so the source has to be read
    # before the destination is written.
    check("...reading the source before the destination is written",
          swp.index("    let v = cx.cpu.reg(rec.rm);") < swp.index("    cx.cpu.set_reg(rec.rd, old);"), True)

    # armv6 wrote the three barriers as coprocessor writes, because ARMv7 is
    # where DMB, DSB and ISB became instructions. An armv6 Mono opens its
    # compare-and-swap with `mcr p15, 0, r5, c7, c10, 5` and a guest stopped
    # there, one instruction before the LDREX it belongs to; two staged apps
    # have the pair. Everything else CRn c7 names is cache maintenance and there
    # is no cache, so it is a no-op -- but only on p15, only opc1 0 and only c7,
    # because the coprocessor accesses that matter elsewhere are system
    # registers a guest reads and branches on.
    for hexbytes, want, extra in (("ba0f07ee", "BARRIER", 0),   # DMB
                                  ("9a0f07ee", "BARRIER", 1),   # DSB
                                  ("150f07ee", "NOP", 0),       # invalidate I-cache
                                  ("9a0f05ee", "UNSUPPORTED", 0)):  # CRn c5
        instruction, rec = lower_one(hexbytes, thumb=False)
        check(f"{instruction.mnemonic} {instruction.op_str}",
              (irmod.OP_NAMES[rec.op], rec.extra), (want, extra))


@tier("anywhere")
def check_a_literal_load_names_the_word_it_reads() -> None:
    """A literal load names the word it reads, which is what lets the descent step across a constant."""
    # A constant sitting in the fall-through of a call is what Mono's ahead-of-
    # time trampolines are built from, thousands of times over, and the descent
    # has to step across it: one that decoded as nothing at all used to end the
    # traversal there and leave every trampoline behind it reachable only by
    # the sweep, which is how a Unity worker died mid-load with the main thread
    # still waiting for it.
    from tools.m32.disassembler import literal_targets

    def literals_of(hexbytes: str, thumb: bool, at: int):
        mode = cs.CS_MODE_THUMB if thumb else cs.CS_MODE_ARM
        md = cs.Cs(cs.CS_ARCH_ARM, mode)
        md.detail = True
        instruction = next(iter(md.disasm(bytes.fromhex(hexbytes), at)))
        return literal_targets(cs, instruction, thumb)

    check("an ARM literal load names the word it reads",
          literals_of("04109fe5", False, 0x42ECAC), [0x42ECB8])
    # Thumb reads pc four ahead and aligns it down, so an instruction at an odd
    # halfword names a word the arithmetic alone would miss by two.
    check("a Thumb literal load aligns pc down first",
          literals_of("074b", True, 0x1002), [0x1020])
    check("a register-offset load through pc names nothing",
          literals_of("01109fe7", False, 0x42ECB0), [])
