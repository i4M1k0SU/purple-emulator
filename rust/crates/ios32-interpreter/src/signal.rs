//! What an iPhone 5 raises at an instruction the interpreter stops at: the signal a guest's own
//! handler for it is handed, where the guest installed one -- or nothing, and the stop is the stop
//! it always was.
//!
//! The loop stops at three kinds of record it does not run (`Leave::Host`, `Refusal::Unsupported`):
//! UDF, BKPT, and what the lowering did not take. A device runs none of the first two either: UDF is
//! SIGILL, but for the two words a debugger traps with -- `0xe7ffdefe` and `0xe7ffdeff` in ARM,
//! `0xdefe` and `0xdeff` in Thumb, the first of them what a compiler makes of `__builtin_trap` --
//! which the kernel reports as a breakpoint, SIGTRAP, as it does BKPT. An iPhone 5 on iOS 9.0.2 said
//! so (`tools/devprobe`, the build of traps: `example.trap.udf_arm`, `cpu.traps.undef_trap_arm`,
//! `cpu.traps.undef_udf_w_thumb`, `cpu.traps.bkpt_arm`).
//!
//! What the lowering did not take is of two kinds, which only the instruction's word tells apart: an
//! instruction the A6 runs and this side has no arm for -- a stop of this side's own, which a signal
//! would turn into a lie about the processor -- and one the A6 does not have, which is SIGILL there
//! as UDF is. [`raised`] answers SIGILL for the second kind only, and only where the architecture or
//! the device says so:
//!
//! - a coprocessor of the system's, CP15, in any form: its registers are the kernel's, and what
//!   user code may touch of them -- TPIDRURO, TPIDRURW, the three barriers -- the lowering takes.
//!   An iPhone 5 raised SIGILL at MRC of MIDR, MPIDR and PMUSERENR. And a coprocessor the A6 has
//!   none of (0 to 9, 12 and 13), which ARMv7 leaves undefined. CP14's debug registers, some of
//!   which ARMv7 lets user code read, are not asked: no device has said;
//! - VMRS and VMSR of any register of the floating point's but FPSCR -- FPSID, MVFR0, MVFR1,
//!   FPEXC -- which user code may not touch (MVFR0 and FPEXC measured);
//! - what ARMv8 added to the 32-bit sets, in encodings ARMv7 leaves undefined: the crypto
//!   instructions (AESE, AESD, AESMC, AESIMC, SHA1*, SHA256*) and VMULL.P64, the floating point's
//!   VSEL, VMAXNM, VMINNM, VRINT and VCVT with a rounding of its own, CRC32, HLT -- and HVC and SMC,
//!   which user code has neither of;
//! - and an encoding the decoder has no name for at all.
//!
//! What the lowering put off as floating point or NEON it has no arm for yet (`VFP_TODO`,
//! `NEON_TODO`, where ARMv8's VSEL and VRINT come out) is asked the same of its word. Anything else
//! the lowering did not take is the stop it was. The word is read where the record's
//! instruction is: an ARM instruction's four bytes, a Thumb instruction's first halfword above its
//! second (or alone, where there is one).

use ios32_ir::Op;

/// SIGILL, as Darwin numbers it.
pub const SIGILL: u32 = 4;
/// SIGTRAP.
pub const SIGTRAP: u32 = 5;

/// The words of ARM's UDF that the kernel takes for a debugger's breakpoint.
const ARM_TRAPS: [u32; 2] = [0xE7FF_DEFE, 0xE7FF_DEFF];
/// And Thumb's.
const THUMB_TRAPS: [u32; 2] = [0xDEFE, 0xDEFF];

/// The signal an instruction raises on an iPhone 5 where the interpreter stops at it, or nought
/// where it is a stop of this side's own: `op` is the record's opcode, `named` the decoder's number
/// for the instruction (nought for an encoding it has no name for; only read of a record the
/// lowering did not take), `word` the instruction as above, `thumb` its set and `size` its bytes.
pub fn raised(op: Option<Op>, named: u32, word: u32, thumb: bool, size: u8) -> u32 {
    match op {
        Some(Op::Bkpt) => SIGTRAP,
        Some(Op::Udf) => {
            let traps = if thumb { &THUMB_TRAPS } else { &ARM_TRAPS };
            if traps.contains(&word) { SIGTRAP } else { SIGILL }
        }
        Some(Op::Unsupported) if named == 0 || not_an_a6s(word, thumb, size) => SIGILL,
        // The floating point and NEON the lowering put off: ARMv8's VSEL, VMAXNM and VRINT come out
        // so, and are no more the A6's than what it did not take.
        Some(Op::VfpTodo | Op::NeonTodo) if not_an_a6s(word, thumb, size) => SIGILL,
        _ => 0,
    }
}

/// Whether an instruction the lowering did not take is one an iPhone 5 does not have: see the
/// module's list.
pub fn not_an_a6s(word: u32, thumb: bool, size: u8) -> bool {
    if !thumb {
        return arm(word);
    }
    if size != 4 {
        // HLT, among the reversals (`1011 1010 10 imm6`), which ARMv7 leaves undefined.
        return word & 0xFFC0 == 0xBA80;
    }
    // Thumb's NEON and coprocessor spaces are ARM's, laid out again: read as the ARM word with the
    // same fields, they answer what ARM's would.
    if word & 0xEF00_0000 == 0xEF00_0000 {
        // NEON's data processing, `111U 1111`: ARM's `1111 001U`.
        return arm(0xF200_0000 | ((word >> 4) & 0x0100_0000) | (word & 0x00FF_FFFF));
    }
    if word & 0xFF10_0000 == 0xF900_0000 {
        // NEON's loads and stores, `1111 1001 xxx0`: ARM's `1111 0100 xxx0`.
        return arm(0xF400_0000 | (word & 0x00FF_FFFF));
    }
    if word & 0xEC00_0000 == 0xEC00_0000 {
        // The coprocessors', `111x 11xx`, where bit 28 is what ARM's unconditional space is.
        let cond = if word & 0x1000_0000 != 0 { 0xF000_0000 } else { 0xE000_0000 };
        return arm(cond | (word & 0x0FFF_FFFF));
    }
    // CRC32 and CRC32C (`1111 1010 110x Rn 1111 Rd 10 sz Rm`).
    if word & 0xFFE0_F0C0 == 0xFAC0_F080 {
        return true;
    }
    // SMC and HVC (`1111 0111 111x imm4 1000 ...`), and DCPS (`1111 0111 1000 1111 1000 0000 0000
    // 00xx`).
    word & 0xFFE0_F000 == 0xF7E0_8000 || word & 0xFFFF_FFFC == 0xF78F_8000
}

/// The same of an ARM word, or of a Thumb one read as the ARM word.
fn arm(a: u32) -> bool {
    let unconditional = a >> 28 == 0xF;
    // The coprocessors: LDC, STC, MCRR and MRRC (`110x`), CDP, MCR and MRC (`1110`), and the
    // unconditional forms of each.
    if a & 0x0E00_0000 == 0x0C00_0000 || a & 0x0F00_0000 == 0x0E00_0000 {
        return match (a >> 8) & 0xF {
            10 | 11 => floating_point(a, unconditional),
            // CP14, whose debug registers ARMv7 may let user code read: not asked of any device.
            14 => false,
            _ => true,
        };
    }
    if unconditional {
        return a & 0xFE00_0000 == 0xF200_0000 && neon(a);
    }
    // The miscellaneous instructions (`0001 0xx0 ... 0xxx`): CRC32 (op2 100), HLT, HVC and SMC
    // (op2 111 but BKPT), ERET (op2 110), none of which ARMv7's user code has.
    if a & 0x0F90_0080 == 0x0100_0000 {
        let op = (a >> 21) & 3;
        return match (a >> 4) & 7 {
            0b100 => true,
            0b110 => op == 0b11,
            0b111 => op != 0b01,
            _ => false,
        };
    }
    false
}

/// A coprocessor instruction of the floating point's (CP10 and CP11) the lowering did not take.
fn floating_point(a: u32, unconditional: bool) -> bool {
    // ARMv7 has none in the unconditional space; ARMv8 put VSEL, VMAXNM, VMINNM, VRINTA/N/P/M and
    // VCVTA/N/P/M there.
    if unconditional {
        return true;
    }
    // VMRS and VMSR (`1110 111L reg Rt 1010 xxx1`) of a register but FPSCR, which is 1.
    if a & 0x0FE0_0F10 == 0x0EE0_0A10 {
        return (a >> 16) & 0xF != 1;
    }
    // The data processing of the "other" kind (`1110 1x11 opc2 Vd 101 sz opc3 M 0 Vm`, opc3 x1):
    // VRINTR and VRINTZ (opc2 0110), VRINTX (0111, opc3 01), and VCVTB and VCVTT of a double (001x
    // with sz), which ARMv7 leaves undefined.
    if a & 0x0FB0_0E50 == 0x0EB0_0A40 {
        let (opc2, opc3, double) = ((a >> 16) & 0xF, (a >> 6) & 3, a & 0x100 != 0);
        return opc2 == 0b0110 || (opc2 == 0b0111 && opc3 == 0b01) || (opc2 & 0b1110 == 0b0010 && double);
    }
    false
}

/// NEON's data processing (`1111 001U`), where ARMv7 leaves undefined what ARMv8 and its first
/// extensions use.
fn neon(a: u32) -> bool {
    let u = a & 0x0100_0000 != 0;
    let (a_field, b_bit) = ((a >> 8) & 0xF, a & 0x10 != 0);
    let c = (a >> 20) & 3;
    if a & 0x0080_0000 == 0 {
        // Three registers of the same length.
        return match (a_field, b_bit, u) {
            // SHA1C, SHA1P, SHA1M, SHA1SU0, SHA256H, SHA256H2, SHA256SU1.
            (0b1100, false, _) => true,
            // VQRDMLAH and VQRDMLSH.
            (0b1011 | 0b1100, true, true) => true,
            // VMAXNM and VMINNM.
            (0b1111, true, true) => true,
            // The compares of floats ARMv7 does not have.
            (0b1110, false, false) => c & 2 != 0,
            (0b1110, true, false) => true,
            // The floating point of halves, which ARMv7's NEON has no size for.
            (0b1101..=0b1111, _, _) | (0b1100, true, false) => c & 1 != 0,
            _ => false,
        };
    }
    if a & 0x10 != 0 {
        // A shift or a modified immediate: nothing ARMv8 added.
        return false;
    }
    if c != 0b11 {
        return if a & 0x40 == 0 {
            // Three registers of different lengths: VMULL.P64, the polynomial product of size 10.
            a_field == 0b1110 && !u && c == 0b10
        } else {
            // Two registers and a scalar: VQRDMLAH and VQRDMLSH (1110, 1111).
            a_field >= 0b1110
        };
    }
    if !u || a & 0x800 != 0 {
        // VEXT, VTBL, VTBX and VDUP of a scalar.
        return false;
    }
    // Two registers, miscellaneous: what ARMv7 defines of each A, and nothing else.
    let b = (a >> 6) & 0x1F;
    match (a >> 16) & 3 {
        // VREV, VPADDL, VCLS, VCLZ, VCNT, VMVN, VPADAL, VQABS, VQNEG; AESE, AESD, AESMC and AESIMC
        // are 011xx, and 0011x is nothing.
        0b00 => b >> 1 == 0b0011 || b >> 2 == 0b011,
        // The compares with nought, VABS and VNEG; SHA1H is x101x.
        0b01 => (b >> 1) & 7 == 0b101,
        // VSWP, VTRN, VUZP, VZIP, VMOVN, VQMOVUN, VQMOVN, VSHLL and the two VCVT of halves; SHA1SU1,
        // SHA256SU0 and the VRINT are what else there is.
        0b10 => !(b >> 1 <= 0b0011 || matches!(b, 0b01000 | 0b01001 | 0b01010 | 0b01011 | 0b01100 | 0b11000 | 0b11100)),
        // VRECPE, VRSQRTE and VCVT between floats and integers; VCVTA/N/P/M are 00xxx.
        _ => !(b & 0b11000 == 0b10000 || b >> 3 == 0b11),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A Thumb instruction of two halfwords, as [`raised`] reads one.
    fn t32(first: u16, second: u16) -> u32 {
        (u32::from(first) << 16) | u32::from(second)
    }

    #[test]
    fn udf_is_sigill_and_the_debuggers_words_and_bkpt_are_sigtrap() {
        assert_eq!(raised(Some(Op::Udf), 0, 0xE7F0_00F0, false, 4), SIGILL);
        assert_eq!(raised(Some(Op::Udf), 0, 0xE7FF_DEFE, false, 4), SIGTRAP);
        assert_eq!(raised(Some(Op::Udf), 0, 0xE7FF_DEFF, false, 4), SIGTRAP);
        assert_eq!(raised(Some(Op::Udf), 0, 0xDE00, true, 2), SIGILL);
        assert_eq!(raised(Some(Op::Udf), 0, 0xDEFE, true, 2), SIGTRAP);
        assert_eq!(raised(Some(Op::Udf), 0, t32(0xF7F0, 0xA000), true, 4), SIGILL);
        assert_eq!(raised(Some(Op::Bkpt), 0, 0xE120_0070, false, 4), SIGTRAP);
        assert_eq!(raised(Some(Op::Bkpt), 0, 0xBE00, true, 2), SIGTRAP);
        // A record of anything else raises nothing here, whatever its word.
        assert_eq!(raised(Some(Op::Add), 0, 0xE7F0_00F0, false, 4), 0);
        assert_eq!(raised(None, 0, 0xE7F0_00F0, false, 4), 0);
    }

    /// What the lowering did not take and an iPhone 5 has not either: SIGILL.
    #[test]
    fn what_the_a6_does_not_have_is_sigill() {
        // (word, Thumb, size), each something capstone names.
        let not = [
            (0xEE10_0F10, false, 4),        // mrc p15, 0, r0, c0, c0, 0 (MIDR)
            (0xEE10_0FB0, false, 4),        // mrc p15, 0, r0, c0, c0, 5 (MPIDR)
            (0xEE19_0F1E, false, 4),        // mrc p15, 0, r0, c9, c14, 0 (PMUSERENR)
            (0xEC51_0F1E, false, 4),        // mrrc p15, 1, r0, r1, c14 (CNTVCT)
            (0xEE01_0F10, false, 4),        // mcr p15, 0, r0, c1, c0, 0 (SCTLR)
            (0xEEF7_0A10, false, 4),        // vmrs r0, mvfr0
            (0xEEF8_0A10, false, 4),        // vmrs r0, fpexc
            (0xEEF0_0A10, false, 4),        // vmrs r0, fpsid
            (0xEEF6_0A10, false, 4),        // vmrs r0, mvfr1
            (0xEEE8_0A10, false, 4),        // vmsr fpexc, r0
            (0xF3B0_0302, false, 4),        // aese.8 q0, q1
            (0xF3B0_0342, false, 4),        // aesd.8 q0, q1
            (0xF3B0_0382, false, 4),        // aesmc.8 q0, q1
            (0xF3B9_02C2, false, 4),        // sha1h.32 q0, q1
            (0xF3BA_0382, false, 4),        // sha1su1.32 q0, q1
            (0xF3BA_03C2, false, 4),        // sha256su0.32 q0, q1
            (0xF202_0C44, false, 4),        // sha1c.32 q0, q1, q2
            (0xF302_0C44, false, 4),        // sha256h.32 q0, q1, q2
            (0xF2A1_0E02, false, 4),        // vmull.p64 q0, d1, d2
            (0xF302_0F14, false, 4),        // vmaxnm.f32 d0, d2, d4
            (0xF3BA_0500, false, 4),        // vrinta.f32 d0, d0
            (0xF3BB_0000, false, 4),        // vcvta.s32.f32 d0, d0
            (0xFE00_0A00, false, 4),        // vseleq.f32 s0, s0, s0
            (0xFE80_0A00, false, 4),        // vmaxnm.f32 s0, s0, s0
            (0xFEB8_0A40, false, 4),        // vrinta.f32 s0, s0
            (0xEEB6_0A40, false, 4),        // vrintr.f32 s0, s0
            (0xEEB6_0AC0, false, 4),        // vrintz.f32 s0, s0
            (0xEEB7_0A40, false, 4),        // vrintx.f32 s0, s0
            (0xEEB2_0B40, false, 4),        // vcvtb.f64.f16 d0, s0
            (0xE101_0042, false, 4),        // crc32b r0, r1, r2
            (0xE101_0242, false, 4),        // crc32cb r0, r1, r2
            (0xE100_0070, false, 4),        // hlt #0
            (0xE140_0070, false, 4),        // hvc #0
            (0xE160_0070, false, 4),        // smc #0
            (0xE160_006E, false, 4),        // eret
            (0xEE00_0000, false, 4),        // cdp p0, ...
            (t32(0xEE10, 0x0F10), true, 4), // mrc p15, 0, r0, c0, c0, 0
            (t32(0xEEF7, 0x0A10), true, 4), // vmrs r0, mvfr0
            (t32(0xFFB0, 0x0302), true, 4), // aese.8 q0, q1
            (t32(0xFFB9, 0x02C2), true, 4), // sha1h.32 q0, q1
            (t32(0xEFA1, 0x0E02), true, 4), // vmull.p64 q0, d1, d2
            (t32(0xFE00, 0x0A00), true, 4), // vseleq.f32 s0, s0, s0
            (t32(0xFAC1, 0xF082), true, 4), // crc32b r0, r1, r2
            (t32(0xF7F0, 0x8000), true, 4), // smc #0
            (t32(0xF7E0, 0x8000), true, 4), // hvc #0
            (t32(0xF78F, 0x8001), true, 4), // dcps1
            (t32(0xFAD1, 0xF082), true, 4), // crc32cb r0, r1, r2
            (0xBA80, true, 2),              // hlt #0
        ];
        for (word, thumb, size) in not {
            assert!(not_an_a6s(word, thumb, size), "{word:#010x} (thumb {thumb})");
            assert_eq!(raised(Some(Op::Unsupported), 1, word, thumb, size), SIGILL, "{word:#010x}");
        }
        // And whatever no decoder names, by its number.
        assert_eq!(raised(Some(Op::Unsupported), 0, 0xE7F0_00F0, false, 4), SIGILL);
        // What the lowering put off as floating point is asked of its word: ARMv8's VSEL and
        // VRINTR are SIGILL, VFP's own VMOV the stop.
        assert_eq!(raised(Some(Op::VfpTodo), 438, 0xFE00_0A00, false, 4), SIGILL);
        assert_eq!(raised(Some(Op::VfpTodo), 427, 0xEEB6_0A40, false, 4), SIGILL);
        assert_eq!(raised(Some(Op::VfpTodo), 1, 0xEEB0_0A40, false, 4), 0);
        assert_eq!(raised(Some(Op::NeonTodo), 1, 0xF221_0111, false, 4), 0);
    }

    /// What the A6 runs, which a record the lowering did not take may still be: the stop, and no
    /// signal.
    #[test]
    fn what_the_a6_has_raises_nothing() {
        let has = [
            (0xE320_F003, false, 4),        // wfi
            (0xE320_F000, false, 4),        // nop
            (0xEE10_0E10, false, 4),        // mrc p14, 0, r0, c0, c0, 0
            (0xEEF1_0A10, false, 4),        // vmrs r0, fpscr
            (0xEEE1_0A10, false, 4),        // vmsr fpscr, r0
            (0xEEB0_0A40, false, 4),        // vmov.f32 s0, s0
            (0xEEB7_0AC0, false, 4),        // vcvt.f64.f32 d0, s0
            (0xEEB2_0A40, false, 4),        // vcvtb.f32.f16 s0, s0
            (0xEEB3_0A40, false, 4),        // vcvtb.f16.f32 s0, s0
            (0xED90_0B00, false, 4),        // vldr d0, [r0]
            (0xEC51_0B10, false, 4),        // vmov r0, r1, d0
            (0xF221_0111, false, 4),        // vorr d0, d1, d1
            (0xF201_0E02, false, 4),        // vceq.f32 d0, d1, d2
            (0xF301_0E02, false, 4),        // vcge.f32 d0, d1, d2
            (0xF321_0E02, false, 4),        // vcgt.f32 d0, d1, d2
            (0xF301_0E12, false, 4),        // vacge.f32 d0, d1, d2
            (0xF201_0C12, false, 4),        // vfma.f32 d0, d1, d2
            (0xF201_0F12, false, 4),        // vrecps.f32 d0, d1, d2
            (0xF201_0F02, false, 4),        // vmax.f32 d0, d1, d2
            (0xF301_0D12, false, 4),        // vmul.f32 d0, d1, d2
            (0xF281_0E02, false, 4),        // vmull.p8 q0, d1, d2
            (0xF3B0_0000, false, 4),        // vrev64.8 d0, d0
            (0xF3B0_0500, false, 4),        // vcnt.8 d0, d0
            (0xF3B9_0300, false, 4),        // vabs.s32 d0, d0
            (0xF3B2_0200, false, 4),        // vmovn.i16 d0, q0
            (0xF3B6_0600, false, 4),        // vcvt.f16.f32 d0, q0
            (0xF3B6_0700, false, 4),        // vcvt.f32.f16 q0, d0
            (0xF3BB_0400, false, 4),        // vrecpe.u32 d0, d0
            (0xF3BB_0600, false, 4),        // vcvt.f32.s32 d0, d0
            (0xF2B1_0302, false, 4),        // vext.8 d0, d1, d2, #3
            (0xF4A0_0C0F, false, 4),        // vld1.8 {d0[]}, [r0]
            (0xE710_F110, false, 4),        // sdiv r0, r0, r1
            (0xE190_0F9F, false, 4),        // ldrex r0, [r0]
            (0xE12F_FF1E, false, 4),        // bx lr
            (0xE10F_0000, false, 4),        // mrs r0, apsr
            (t32(0xEF21, 0x0111), true, 4), // vorr d0, d1, d1
            (t32(0xFB90, 0xF0F1), true, 4), // sdiv r0, r0, r1
            (0xBA00, true, 2),              // rev r0, r0
            (0xBAC0, true, 2),              // revsh r0, r0
            (0xBF00, true, 2),              // nop
        ];
        for (word, thumb, size) in has {
            assert!(!not_an_a6s(word, thumb, size), "{word:#010x} (thumb {thumb})");
            assert_eq!(raised(Some(Op::Unsupported), 1, word, thumb, size), 0, "{word:#010x}");
        }
    }
}
