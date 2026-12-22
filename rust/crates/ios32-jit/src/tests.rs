//! The encoder against words an assembler gives, and the emitter against blocks the C++ emitter made.
//!
//! What holds the emitter to the C++ one over an image is `m32run-jit --jit-diff`; these are the
//! same question on a few blocks, with the C++'s words written out, so that the crate says by
//! itself when it has moved.

use ios32_ir::opcodes::COUNT;
use ios32_ir::{Flags, Op, Record};

use super::a64::{
    A64, Access, Cond, Count, D_OFFSET, EXCL_VALID_OFFSET, FLAGS_OFFSET, FP_FLAGS_OFFSET, FPSCR_OFFSET, Field, Flag,
    FloatOne, FloatThree, FloatTwo, Half, Invert, Lanes, Logic, Narrow, NarrowShift, Permute, Precision, Reverse,
    SetFlags, Shift, Shifted, Sum, Unary, V, VectorInt, VectorOne, VectorSign, VectorTwo, WANT_OFFSET, Widen, X,
    d_offset, fp_flag_offset, s_offset,
};
use super::cache::{self, Guest, HOMES, Homes, SAVED};
use super::emit::Flags as FlagsAre;
use super::*;

const AL: u8 = 14;
const NE: u8 = 1;
const NO_SHIFT: u8 = 0xFF;

fn record(op: Op) -> Record {
    Record {
        op: op as u16,
        cond: AL,
        flags: Flags::from_bits(0),
        rd: 0,
        rn: 0,
        rm: 0,
        rs: 0,
        imm: 0,
        shift_type: NO_SHIFT,
        shift_amt: 0,
        size: 4,
        extra: 0,
    }
}

/// Records laid out from 0x1000, four bytes each: one straight line.
struct Run(Vec<Record>);

impl Run {
    /// The line from `pc`: nothing where no record begins there.
    fn line(&self, pc: u32) -> impl Iterator<Item = Record> + Clone + '_ {
        let from =
            pc.checked_sub(0x1000).filter(|offset| offset % 4 == 0).map_or(usize::MAX, |offset| offset as usize / 4);
        self.0.iter().copied().skip(from)
    }
}

fn block_at(run: &Run, pc: u32) -> (Emitted, Vec<u32>) {
    let mut emitter = Emitter::new();
    let emitted = emitter.block(run.line(pc), pc, 0, Turns::Asked);
    (emitted, emitter.words().to_vec())
}

fn mutated_block_at(run: &Run, pc: u32, mutation: Mutation) -> (Emitted, Vec<u32>) {
    let mut emitter = Emitter::mutated_by(Some(mutation));
    let emitted = emitter.block(run.line(pc), pc, 0, Turns::Asked);
    (emitted, emitter.words().to_vec())
}

/// The same two, of a block that may go round inside itself: made as the loop has one made
/// where a branch to its first record is an arrival the loop takes itself.
fn round_at(run: &Run, pc: u32) -> (Emitted, Vec<u32>) {
    let mut emitter = Emitter::new();
    let emitted = emitter.block(run.line(pc), pc, 0, Turns::Inside);
    (emitted, emitter.words().to_vec())
}

fn mutated_round_at(run: &Run, pc: u32, mutation: Mutation) -> (Emitted, Vec<u32>) {
    let mut emitter = Emitter::mutated_by(Some(mutation));
    let emitted = emitter.block(run.line(pc), pc, 0, Turns::Inside);
    (emitted, emitter.words().to_vec())
}

fn x(n: u8) -> X {
    X::pool(n)
}

/// A register of the float cache's, `v<n>`: a block hands them out from `v16` up, a record's
/// operands in the order it reads them and then what it computes.
fn v(n: u8) -> V {
    V::pool(n)
}

fn bx_lr() -> Record {
    Record { rm: 14, ..record(Op::Bx) }
}

fn cmp_r0_r1() -> Record {
    Record { rn: 0, rm: 1, flags: Flags::REG_OPERAND, ..record(Op::Cmp) }
}

/// `add r0, lr, r1, rrx`: refused, once lr has been read, for the rotation through the carry.
fn rotated_sum() -> Record {
    Record { rd: 0, rn: 14, rm: 1, flags: Flags::REG_OPERAND, shift_type: 4, ..record(Op::Add) }
}

#[test]
fn each_form_is_the_word_an_assembler_gives() {
    // By their numbers: which register a block keeps what in is not this test's.
    let (w0, w1, w2, w3, w5, w19, w20) = (x(0), x(1), x(2), x(3), x(5), x(19), x(20));
    assert_eq!([X::CPU, X::LEFT, X::BASE, X::S0, X::S1, X::S2], [w0, w1, w2, w3, x(4), w5]);
    let no = SetFlags::No;
    let cases: [(A64, u32, &str); 88] = [
        (A64::mov(w0, w1), 0x2A01_03E0, "mov w0, w1"),
        (A64::MovZ { rd: w5, imm16: 0x1234, half: Half::Low }, 0x5282_4685, "movz w5, #0x1234"),
        (A64::MovZ { rd: w5, imm16: 0x1234, half: Half::High }, 0x52A2_4685, "movz w5, #0x1234, lsl #16"),
        (A64::MovK { rd: w5, imm16: 0xFFFF, half: Half::High }, 0x72BF_FFE5, "movk w5, #0xffff, lsl #16"),
        (
            A64::SumImm { op: Sum::Add, flags: no, rd: w0, rn: w1, imm12: 4, lsl12: false },
            0x1100_1020,
            "add w0, w1, #4",
        ),
        (
            A64::SumImm { op: Sum::Sub, flags: SetFlags::Yes, rd: w0, rn: w1, imm12: 3, lsl12: true },
            0x7140_0C20,
            "subs w0, w1, #3, lsl #12",
        ),
        (
            A64::SumReg {
                op: Sum::Add,
                flags: no,
                rd: w0,
                rn: w1,
                rm: w2,
                shift: Shifted { kind: Shift::Lsl, amount: 2 },
            },
            0x0B02_0820,
            "add w0, w1, w2, lsl #2",
        ),
        (
            A64::SumReg { op: Sum::Sub, flags: SetFlags::Yes, rd: X::ZR, rn: w1, rm: w2, shift: Shifted::NONE },
            0x6B02_003F,
            "cmp w1, w2",
        ),
        (A64::SumCarry { op: Sum::Add, flags: SetFlags::Yes, rd: w0, rn: w1, rm: w2 }, 0x3A02_0020, "adcs w0, w1, w2"),
        (A64::SumCarry { op: Sum::Sub, flags: no, rd: w0, rn: w1, rm: w2 }, 0x5A02_0020, "sbc w0, w1, w2"),
        (
            A64::Logical {
                op: Logic::And,
                invert: Invert::Yes,
                rd: w0,
                rn: w1,
                rm: w2,
                shift: Shifted { kind: Shift::Lsr, amount: 6 },
            },
            0x0A62_1820,
            "bic w0, w1, w2, lsr #6",
        ),
        (
            A64::Logical { op: Logic::Eor, invert: Invert::No, rd: w0, rn: w1, rm: w2, shift: Shifted::NONE },
            0x4A02_0020,
            "eor w0, w1, w2",
        ),
        (A64::Tst { rn: w1, rm: w1 }, 0x6A01_003F, "tst w1, w1"),
        (A64::MulAdd { op: Sum::Add, rd: w0, rn: w1, rm: w2, ra: X::ZR }, 0x1B02_7C20, "mul w0, w1, w2"),
        (A64::MulAdd { op: Sum::Sub, rd: w0, rn: w1, rm: w2, ra: w3 }, 0x1B02_8C20, "msub w0, w1, w2, w3"),
        (A64::Div { signed: true, rd: w0, rn: w1, rm: w2 }, 0x1AC2_0C20, "sdiv w0, w1, w2"),
        (A64::Div { signed: false, rd: w0, rn: w1, rm: w2 }, 0x1AC2_0820, "udiv w0, w1, w2"),
        (A64::Unary { op: Unary::Clz, rd: w0, rn: w1 }, 0x5AC0_1020, "clz w0, w1"),
        (A64::Unary { op: Unary::Rev, rd: w0, rn: w1 }, 0x5AC0_0820, "rev w0, w1"),
        (A64::Unary { op: Unary::Rev16, rd: w0, rn: w1 }, 0x5AC0_0420, "rev16 w0, w1"),
        (A64::lsl(w0, w1, 3), 0x531D_7020, "lsl w0, w1, #3"),
        (A64::lsr(w0, w1, 30), 0x531E_7C20, "lsr w0, w1, #30"),
        (A64::asr(w0, w1, 31), 0x131F_7C20, "asr w0, w1, #31"),
        (A64::ror(w0, w1, 8), 0x1381_2020, "ror w0, w1, #8"),
        (A64::ShiftBy { kind: Shift::Lsl, rd: x(8), rn: x(9), rm: w3 }, 0x1AC3_2128, "lsl w8, w9, w3"),
        (A64::ShiftBy { kind: Shift::Lsr, rd: x(8), rn: x(9), rm: w3 }, 0x1AC3_2528, "lsr w8, w9, w3"),
        (A64::ShiftBy { kind: Shift::Asr, rd: x(8), rn: x(9), rm: w3 }, 0x1AC3_2928, "asr w8, w9, w3"),
        (A64::ShiftBy { kind: Shift::Ror, rd: x(8), rn: x(9), rm: x(10) }, 0x1ACA_2D28, "ror w8, w9, w10"),
        (A64::extend(Field::Unsigned, w3, x(10), 8), 0x5300_1D43, "uxtb w3, w10"),
        (
            A64::Logical {
                op: Logic::And,
                invert: Invert::No,
                rd: x(8),
                rn: x(8),
                rm: x(4),
                shift: Shifted { kind: Shift::Asr, amount: 31 },
            },
            0x0A84_7D08,
            "and w8, w8, w4, asr #31",
        ),
        (
            A64::Logical {
                op: Logic::Orr,
                invert: Invert::Yes,
                rd: w3,
                rn: w3,
                rm: x(4),
                shift: Shifted { kind: Shift::Asr, amount: 31 },
            },
            0x2AA4_7C63,
            "orn w3, w3, w4, asr #31",
        ),
        (A64::ubfiz(w3, w3, 28, 4), 0x5304_0C63, "ubfiz w3, w3, #28, #4"),
        (A64::bfi(w0, X::ZR, 0, 1), 0x3300_03E0, "bfi w0, wzr, #0, #1"),
        (A64::extend(Field::Signed, w0, w1, 8), 0x1300_1C20, "sxtb w0, w1"),
        (A64::extend(Field::Unsigned, w0, w1, 16), 0x5300_3C20, "uxth w0, w1"),
        (A64::Guest { access: Access::Ldrsh, rt: w5, addr: w3 }, 0x78E3_4845, "ldrsh w5, [x2, w3, uxtw]"),
        (A64::BranchIf { cond: Cond::Eq, words: 6 }, 0x5400_00C0, "b.eq .+24"),
        (A64::BranchIfZero { rt: x(4), words: 9 }, 0x3400_0124, "cbz w4, .+36"),
        (A64::HostNull { rt: x(4) }, 0x3940_0084, "ldrb w4, [x4]"),
        // What a block counts itself in: registers of sixty-four bits, and words of the state
        // that are counts.
        (A64::LoadCount { rt: w3, count: Count::Steps }, 0xF940_F403, "ldr x3, [x0, #488]"),
        (A64::StoreCount { rt: w1, count: Count::TurnsFrom }, 0xF901_2C01, "str x1, [x0, #600]"),
        (A64::LoadCount { rt: x(4), count: Count::Turns }, 0xF941_8804, "ldr x4, [x0, #784]"),
        (A64::StoreCount { rt: x(4), count: Count::TurnsCut }, 0xF901_8C04, "str x4, [x0, #792]"),
        (A64::CountImm { op: Sum::Add, rd: w3, rn: w3, imm12: 6 }, 0x9100_1863, "add x3, x3, #6"),
        (A64::CountImm { op: Sum::Sub, rd: w1, rn: w1, imm12: 193 }, 0xD103_0421, "sub x1, x1, #193"),
        (A64::CountReg { op: Sum::Sub, rd: w3, rn: w3, rm: w1 }, 0xCB01_0063, "sub x3, x3, x1"),
        (A64::CountReg { op: Sum::Add, rd: x(4), rn: x(4), rm: w3 }, 0x8B03_0084, "add x4, x4, x3"),
        (A64::LeaveIfNegative { rt: x(4), words: -3 }, 0xB7FF_FFA4, "tbnz x4, #63, .-12"),
        (A64::LeaveIfNegative { rt: w1, words: 2 }, 0xB7F8_0041, "tbnz x1, #63, .+8"),
        (A64::B { words: 1 }, 0x1400_0001, "b .+4"),
        (A64::B { words: -18 }, 0x17FF_FFEE, "b .-72"),
        (A64::BranchIfNotZero { rt: x(5), words: 9 }, 0x3500_0125, "cbnz w5, .+36"),
        (A64::BranchIfNotZero { rt: x(4), words: -7 }, 0x35FF_FF24, "cbnz w4, .-28"),
        (A64::LoadLiteral { rt: w3, words: 10 }, 0x5800_0143, "ldr x3, .+40"),
        (A64::LoadLiteral { rt: x(4), words: 256 }, 0x5800_2004, "ldr x4, .+1024"),
        (A64::MoveWhole { rd: w0, rm: w3 }, 0xAA03_03E0, "mov x0, x3"),
        (A64::MarkSeeWay { rd: w0 }, 0xB25E_0000, "orr x0, x0, #0x400000000"),
        (A64::AddAtomic { rs: x(5), rn: x(4) }, 0xF825_0085, "ldadd x5, x5, [x4]"),
        (A64::StoreByte { rt: X::ZR, offset: 520 }, 0x3908_201F, "strb wzr, [x0, #520]"),
        (A64::LoadCount { rt: x(4), count: Count::Linked }, 0xF941_9C04, "ldr x4, [x0, #824]"),
        (A64::StoreCount { rt: x(4), count: Count::Linked }, 0xF901_9C04, "str x4, [x0, #824]"),
        (A64::CountImm { op: Sum::Sub, rd: x(4), rn: w1, imm12: 5 }, 0xD100_1424, "sub x4, x1, #5"),
        (A64::StoreCount { rt: x(5), count: Count::TurnsFrom }, 0xF901_2C05, "str x5, [x0, #600]"),
        (A64::Cset { rd: w2, cond: Cond::Mi }, 0x1A9F_57E2, "cset w2, mi"),
        (A64::MarkByValue { rd: w0 }, 0xB260_0000, "orr x0, x0, #0x100000000"),
        (A64::MarkByValue { rd: w3 }, 0xB260_0063, "orr x3, x3, #0x100000000"),
        (A64::Ret, 0xD65F_03C0, "ret"),
        // What a block makes of a guest's barrier, and of its CLREX.
        (A64::DmbIsh, 0xD503_3BBF, "dmb ish"),
        (A64::StoreByte { rt: X::ZR, offset: 404 }, 0x3906_501F, "strb wzr, [x0, #404]"),
        // What a way out by a register's value asks the table of arrivals with.
        (A64::LoadAt { rt: X::P0, rn: X::P0, offset: 0 }, 0xF940_02D6, "ldr x22, [x22]"),
        (A64::LoadAt { rt: x(5), rn: X::P0, offset: 8 }, 0xF940_06C5, "ldr x5, [x22, #8]"),
        (A64::LoadAt { rt: x(5), rn: w0, offset: 440 }, 0xF940_DC05, "ldr x5, [x0, #440]"),
        (A64::AndHalved { rd: x(5), rn: x(5), rm: x(4) }, 0x8A44_04A5, "and x5, x5, x4, lsr #1"),
        (A64::AddScaled { rd: X::P0, rn: X::P0, rm: x(5) }, 0x8B05_0ED6, "add x22, x22, x5, lsl #3"),
        (A64::BranchIfNought { rt: X::P0, words: 14 }, 0xB400_01D6, "cbz x22, .+56"),
        (A64::EorWhole { rd: x(5), rn: x(5), rm: x(4) }, 0xCA04_00A5, "eor x5, x5, x4"),
        (A64::BranchIfSome { rt: x(5), words: 10 }, 0xB500_0145, "cbnz x5, .+40"),
        (A64::BranchTo { rn: x(4) }, 0xD61F_0080, "br x4"),
        (A64::MarkProbed { rd: w3 }, 0xB25D_0063, "orr x3, x3, #0x800000000"),
        (A64::MarkHit { rd: w3 }, 0xB25C_0063, "orr x3, x3, #0x1000000000"),
        (A64::LoadCount { rt: x(4), count: Count::Probed }, 0xF941_A404, "ldr x4, [x0, #840]"),
        (A64::StoreCount { rt: x(4), count: Count::Probed }, 0xF901_A404, "str x4, [x0, #840]"),
        // What the loop's entry into a block loads the guest's registers by, and the way back
        // stores them by, and pushes and pops the callee-saved homes by.
        (A64::LoadRegPair { rt: x(6), rt2: x(7), guest: Guest::new(0).unwrap() }, 0x2940_1C06, "ldp w6, w7, [x0]"),
        (
            A64::LoadRegPair { rt: x(19), rt2: x(20), guest: Guest::new(12).unwrap() },
            0x2946_5013,
            "ldp w19, w20, [x0, #48]",
        ),
        (A64::StoreRegPair { rt: x(6), rt2: x(7), guest: Guest::new(0).unwrap() }, 0x2900_1C06, "stp w6, w7, [x0]"),
        (
            A64::StoreRegPair { rt: x(19), rt2: x(20), guest: Guest::new(12).unwrap() },
            0x2906_5013,
            "stp w19, w20, [x0, #48]",
        ),
        (A64::PushPair { a: x(21), b: X::P0 }, 0xA9BF_5BF5, "stp x21, x22, [sp, #-16]!"),
        (A64::PopPair { a: x(21), b: X::P0 }, 0xA8C1_5BF5, "ldp x21, x22, [sp], #16"),
    ];
    for (form, word, text) in cases {
        assert_eq!(form.encode(), word, "{text}: {form:?}");
    }
    assert_eq!(A64::CountDiv { rd: w3, rn: w3, rm: x(4) }.encode(), 0x9AC4_0863, "udiv x3, x3, x4");
    assert_eq!(A64::CountMul { rd: w3, rn: w3, rm: x(4) }.encode(), 0x9B04_7C63, "mul x3, x3, x4");
    // The counts are where the forms name them, those of the tally among them; and where
    // the records of the cached image begin.
    assert_eq!(Count::ALL.map(Count::offset), [488, 496, 600, 784, 792, 824, 840]);
    assert_eq!(crate::a64::CODE_OFFSET, 440);
    // The state, and the stack.
    let lr = Guest::LR;
    assert_eq!(A64::LoadReg { rt: w5, guest: lr }.encode(), 0xB940_3805, "ldr w5, [x0, #56]");
    assert_eq!(A64::StoreReg { rt: w5, guest: lr }.encode(), 0xB900_3805, "str w5, [x0, #56]");
    assert_eq!(A64::LoadFlags { rt: w2 }.encode(), 0xB940_8002, "ldr w2, [x0, #128]");
    assert_eq!(A64::StoreFlag { rt: w2, flag: Flag::N }.encode(), 0x3902_0002, "strb w2, [x0, #128]");
    assert_eq!(A64::StoreFlag { rt: w2, flag: Flag::V }.encode(), 0x3902_0C02, "strb w2, [x0, #131]");
    assert_eq!(A64::MrsNzcv { rt: w2 }.encode(), 0xD53B_4202, "mrs x2, nzcv");
    assert_eq!(A64::MsrNzcv { rt: w3 }.encode(), 0xD51B_4203, "msr nzcv, x3");
    assert_eq!(A64::PushPair { a: w19, b: w20 }.encode(), 0xA9BF_53F3, "stp x19, x20, [sp, #-16]!");
    assert_eq!(A64::PopPair { a: w19, b: w20 }.encode(), 0xA8C1_53F3, "ldp x19, x20, [sp], #16");
    assert_eq!(A64::Push { a: w19 }.encode(), 0xF81F_0FF3, "str x19, [sp, #-16]!");
    assert_eq!(A64::Pop { a: w19 }.encode(), 0xF841_07F3, "ldr x19, [sp], #16");
}

#[test]
fn each_floating_point_form_is_the_word_an_assembler_gives() {
    let (w2, w3, w4, w5) = (x(2), x(3), x(4), x(5));
    let (v0, v1, v2) = (V::F0, V::F1, V::F2);
    let (single, double) = (Precision::Single, Precision::Double);
    // The state as the forms name it: d0 at 136, FPSCR's flags at 392, FPSCR at 420.
    assert_eq!((D_OFFSET, FP_FLAGS_OFFSET, FPSCR_OFFSET, FLAGS_OFFSET), (136, 392, 420, 128));
    assert_eq!((s_offset(0), s_offset(1), s_offset(31), s_offset(0xFF)), (136, 140, 260, 260));
    assert_eq!((d_offset(0), d_offset(1), d_offset(31), d_offset(0xFF)), (136, 144, 384, 384));
    assert_eq!((fp_flag_offset(Flag::N), fp_flag_offset(Flag::V)), (392, 395));
    let two = |op, size, rd, rn, rm| A64::FloatTwo { op, size, rd, rn, rm };
    let three = |op, size| A64::FloatThree { op, size, rd: v0, rn: v0, rm: v1, ra: v2 };
    let one = |op, size| A64::FloatOne { op, size, rd: v0, rn: v1 };
    let cases: [(A64, u32, &str); 49] = [
        (A64::LoadFloat { size: single, rt: v0, offset: 136 }, 0xBD40_8800, "ldr s0, [x0, #136]"),
        (A64::LoadFloat { size: single, rt: v1, offset: 260 }, 0xBD41_0401, "ldr s1, [x0, #260]"),
        (A64::LoadFloat { size: double, rt: v2, offset: 136 }, 0xFD40_4402, "ldr d2, [x0, #136]"),
        (A64::LoadFloat { size: double, rt: v1, offset: 384 }, 0xFD40_C001, "ldr d1, [x0, #384]"),
        (A64::StoreFloat { size: single, rt: v0, offset: 140 }, 0xBD00_8C00, "str s0, [x0, #140]"),
        (A64::StoreFloat { size: double, rt: v2, offset: 144 }, 0xFD00_4802, "str d2, [x0, #144]"),
        (A64::LoadWord { rt: w2, offset: 392 }, 0xB941_8802, "ldr w2, [x0, #392]"),
        (A64::LoadWord { rt: w5, offset: 420 }, 0xB941_A405, "ldr w5, [x0, #420]"),
        (A64::StoreWord { rt: w3, offset: 128 }, 0xB900_8003, "str w3, [x0, #128]"),
        (A64::StoreWord { rt: X::ZR, offset: 136 }, 0xB900_881F, "str wzr, [x0, #136]"),
        (A64::StoreByte { rt: w2, offset: 392 }, 0x3906_2002, "strb w2, [x0, #392]"),
        (A64::StoreByte { rt: w2, offset: 395 }, 0x3906_2C02, "strb w2, [x0, #395]"),
        (A64::GuestFloat { load: true, size: single, rt: v0, addr: w2 }, 0xBC62_4840, "ldr s0, [x2, w2, uxtw]"),
        (A64::GuestFloat { load: true, size: double, rt: v1, addr: w3 }, 0xFC63_4841, "ldr d1, [x2, w3, uxtw]"),
        (A64::GuestFloat { load: false, size: single, rt: v2, addr: w2 }, 0xBC22_4842, "str s2, [x2, w2, uxtw]"),
        (A64::GuestFloat { load: false, size: double, rt: v0, addr: w4 }, 0xFC24_4840, "str d0, [x2, w4, uxtw]"),
        (two(FloatTwo::Add, single, v0, v1, v2), 0x1E22_2820, "fadd s0, s1, s2"),
        (two(FloatTwo::Add, double, v0, v1, v2), 0x1E62_2820, "fadd d0, d1, d2"),
        (two(FloatTwo::Sub, single, v2, v0, v1), 0x1E21_3802, "fsub s2, s0, s1"),
        (two(FloatTwo::Sub, double, v2, v0, v1), 0x1E61_3802, "fsub d2, d0, d1"),
        (two(FloatTwo::Mul, single, v0, v0, v1), 0x1E21_0800, "fmul s0, s0, s1"),
        (two(FloatTwo::Mul, double, v1, v2, v0), 0x1E60_0841, "fmul d1, d2, d0"),
        (two(FloatTwo::Nmul, single, v0, v1, v0), 0x1E20_8820, "fnmul s0, s1, s0"),
        (two(FloatTwo::Nmul, double, v0, v1, v0), 0x1E60_8820, "fnmul d0, d1, d0"),
        (two(FloatTwo::Div, single, v0, v0, v1), 0x1E21_1800, "fdiv s0, s0, s1"),
        (two(FloatTwo::Div, double, v0, v0, v1), 0x1E61_1800, "fdiv d0, d0, d1"),
        (three(FloatThree::Madd, single), 0x1F01_0800, "fmadd s0, s0, s1, s2"),
        (three(FloatThree::Madd, double), 0x1F41_0800, "fmadd d0, d0, d1, d2"),
        (three(FloatThree::Msub, single), 0x1F01_8800, "fmsub s0, s0, s1, s2"),
        (three(FloatThree::Msub, double), 0x1F41_8800, "fmsub d0, d0, d1, d2"),
        (three(FloatThree::Nmadd, single), 0x1F21_0800, "fnmadd s0, s0, s1, s2"),
        (three(FloatThree::Nmadd, double), 0x1F61_0800, "fnmadd d0, d0, d1, d2"),
        (three(FloatThree::Nmsub, single), 0x1F21_8800, "fnmsub s0, s0, s1, s2"),
        (three(FloatThree::Nmsub, double), 0x1F61_8800, "fnmsub d0, d0, d1, d2"),
        (one(FloatOne::Neg, single), 0x1E21_4020, "fneg s0, s1"),
        (one(FloatOne::Neg, double), 0x1E61_4020, "fneg d0, d1"),
        (one(FloatOne::Abs, single), 0x1E20_C020, "fabs s0, s1"),
        (one(FloatOne::Abs, double), 0x1E60_C020, "fabs d0, d1"),
        (one(FloatOne::Sqrt, single), 0x1E21_C020, "fsqrt s0, s1"),
        (one(FloatOne::Sqrt, double), 0x1E61_C020, "fsqrt d0, d1"),
        (A64::FloatConvert { to: double, rd: v0, rn: v1 }, 0x1E22_C020, "fcvt d0, s1"),
        (A64::FloatConvert { to: single, rd: v0, rn: v1 }, 0x1E62_4020, "fcvt s0, d1"),
        (A64::FloatFromWord { signed: true, rd: v0, rn: w2 }, 0x1E62_0040, "scvtf d0, w2"),
        (A64::FloatFromWord { signed: false, rd: v1, rn: w3 }, 0x1E63_0061, "ucvtf d1, w3"),
        (A64::FloatToWord { signed: true, rd: w2, rn: v0 }, 0x1E78_0002, "fcvtzs w2, d0"),
        (A64::FloatToWord { signed: false, rd: w3, rn: v1 }, 0x1E79_0023, "fcvtzu w3, d1"),
        (A64::FloatCompare { size: single, rn: v0, rm: v1 }, 0x1E21_2000, "fcmp s0, s1"),
        (A64::FloatCompare { size: double, rn: v0, rm: v1 }, 0x1E61_2000, "fcmp d0, d1"),
        (A64::AnswerNotEntered, 0xD2C0_0060, "movz x0, #3, lsl #32"),
    ];
    for (form, word, text) in cases {
        assert_eq!(form.encode(), word, "{text}: {form:?}");
    }
    assert_eq!(A64::FloatCompareZero { size: single, rn: v1 }.encode(), 0x1E20_2028, "fcmp s1, #0.0");
    assert_eq!(A64::FloatCompareZero { size: double, rn: v2 }.encode(), 0x1E60_2048, "fcmp d2, #0.0");
    assert_eq!(A64::FloatCompareSignalling { size: single, rn: v1, rm: v2 }.encode(), 0x1E22_2030, "fcmpe s1, s2");
    assert_eq!(A64::FloatCompareZeroSignalling { size: double, rn: v1 }.encode(), 0x1E60_2038, "fcmpe d1, #0.0");
    // What a block answers that was not entered is both marks and no address.
    assert_eq!(u64::from(3u8) << 32, BY_VALUE | NOT_ENTERED);
}

#[test]
fn a_condition_and_its_opposite_are_neighbours() {
    let all = [
        Cond::Eq,
        Cond::Ne,
        Cond::Cs,
        Cond::Cc,
        Cond::Mi,
        Cond::Pl,
        Cond::Vs,
        Cond::Vc,
        Cond::Hi,
        Cond::Ls,
        Cond::Ge,
        Cond::Lt,
        Cond::Gt,
        Cond::Le,
    ];
    for (number, cond) in all.into_iter().enumerate() {
        assert_eq!(cond as usize, number);
        assert_eq!(cond.inverted() as usize, number ^ 1);
        assert_eq!(cond.inverted().inverted(), cond);
    }
}

/// `ldr r0, [r1] ; X ; str r0, [r2] ; bx lr`: what a guest's barrier orders, the load before it
/// and the store after.
fn between_a_load_and_a_store(between: Record) -> Run {
    Run(vec![
        Record { rd: 0, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldr) },
        between,
        Record { rd: 0, rn: 2, flags: Flags::PREINDEX, ..record(Op::Str) },
        bx_lr(),
    ])
}

/// A block's words and where its two guest accesses are among them.
fn with_its_accesses(run: &Run, mutation: Option<Mutation>) -> (Vec<u32>, Vec<usize>) {
    let mut emitter = Emitter::mutated_by(mutation);
    let emitted = emitter.block(run.line(0x1000), 0x1000, 0, Turns::Asked);
    assert_eq!(emitted.records, 4, "the four are one block");
    let accesses = emitter.accesses().iter().map(|line| usize::from(line.word)).collect();
    (emitter.words().to_vec(), accesses)
}

#[test]
fn a_barrier_of_each_kind_is_a_host_barrier_between_the_load_and_the_store() {
    let dmb = A64::DmbIsh.encode();
    assert_eq!(dmb, 0xD503_3BBF);
    assert_eq!((form(Op::Barrier), form(Op::Clrex)), (Form::Fence, Form::ClearExclusive));
    // DMB, DSB and ISB, by the lowering's numbers -- and the barriers ARMv6 wrote to CP15, which
    // it lowers to the same three records -- with no condition, and under one, as an ARMv6
    // `mcrne` is.
    for which in 0..3u8 {
        for cond in [AL, NE] {
            let run = between_a_load_and_a_store(Record { extra: which, cond, ..record(Op::Barrier) });
            let (words, accesses) = with_its_accesses(&run, None);
            let at: Vec<usize> = (0..words.len()).filter(|&i| words[i] == dmb).collect();
            let [load, store] = accesses[..] else { panic!("two accesses: {accesses:?}") };
            assert!(
                at.len() == 1 && load < at[0] && at[0] < store,
                "barrier {which} under {cond}: {at:?} between {load} and {store}"
            );
            if cond == NE {
                // Over the barrier where the condition fails, as over any record's body.
                assert_eq!(words[at[0] - 1], A64::BranchIf { cond: Cond::Eq, words: 2 }.encode());
            }
            // The mistake: no word of it, which is what the emitter made of a barrier before.
            let (dropped, _) = with_its_accesses(&run, Some(Mutation::BarrierDropped));
            assert!(!dropped.contains(&dmb) && dropped.len() < words.len(), "barrier {which} under {cond}");
        }
    }
}

#[test]
fn a_barrier_alone_is_a_word_where_a_nop_is_none() {
    let dmb = A64::DmbIsh.encode();
    let barrier = Run(vec![record(Op::Barrier), bx_lr()]);
    let nop = Run(vec![record(Op::Nop), bx_lr()]);
    let (made, words) = block_at(&barrier, 0x1000);
    let (_, nothing) = block_at(&nop, 0x1000);
    assert_eq!(made.records, 2);
    assert_eq!((words.iter().filter(|&&w| w == dmb).count(), nothing.contains(&dmb)), (1, false));
    assert_eq!(words.len(), nothing.len() + 1);
    // And with the mistake, the barrier's block is the NOP's, word for word.
    assert_eq!(mutated_block_at(&barrier, 0x1000, Mutation::BarrierDropped).1, nothing);
    assert_eq!(mutated_block_at(&nop, 0x1000, Mutation::BarrierDropped).1, nothing);
}

#[test]
fn a_clear_of_the_reservation_is_a_store_of_nought_to_its_byte_of_the_state() {
    // Where the interpreter's LDREX sets it and its STREX asks it: `Cpu::excl_valid`.
    assert_eq!(EXCL_VALID_OFFSET, core::mem::offset_of!(ios32_interpreter::Cpu, excl_valid) as u32);
    let clear = A64::StoreByte { rt: X::ZR, offset: EXCL_VALID_OFFSET }.encode();
    assert_eq!((EXCL_VALID_OFFSET, clear), (404, 0x3906_501F), "strb wzr, [x0, #404]");
    let run = between_a_load_and_a_store(record(Op::Clrex));
    let (words, accesses) = with_its_accesses(&run, None);
    let at: Vec<usize> = (0..words.len()).filter(|&i| words[i] == clear).collect();
    let [load, store] = accesses[..] else { panic!("two accesses: {accesses:?}") };
    assert!(at.len() == 1 && load < at[0] && at[0] < store, "{at:?} between {load} and {store}");
    assert!(!words.contains(&A64::DmbIsh.encode()), "a clear is no barrier");
}

#[test]
fn the_emitter_takes_a_hundred_and_forty_four_opcodes_and_names_the_rest() {
    let all: Vec<Op> = (0..COUNT as u16).filter_map(Op::from_u16).collect();
    assert_eq!(all.len(), COUNT);
    let taken: Vec<Op> = all.iter().copied().filter(|&op| implemented(op)).collect();
    assert_eq!((taken.len(), COUNT - taken.len()), (144, 145));
    // The table branches are a block's since unit 7k.
    assert_eq!((form(Op::Tbb), form(Op::Tbh)), (Form::Table { half: false }, Form::Table { half: true }));
    // Of the NEON a compiler writes for scalars and of its loads and stores three are left: one
    // element to or from a lane or into every lane.
    let left = [Op::VnLd1Dup, Op::VnLd1Lane, Op::VnSt1Lane];
    assert!(left.iter().all(|&op| form(op) == Form::Interpreter(Family::Neon)));
    assert_eq!(all.iter().filter(|&&op| form(op) == Form::Interpreter(Family::Neon)).count(), left.len());
    assert_eq!(all.iter().filter(|&&op| form(op) == Form::Interpreter(Family::NeonRest)).count(), 64);
    // Of the rest of NEON, unit 7j took what a guest on the phone was counted walking for.
    let census = [
        Op::VnRhadd,
        Op::VnUzp,
        Op::VnZip,
        Op::VnTrn,
        Op::VnRev,
        Op::VnSwp,
        Op::VnAddl,
        Op::VnAddw,
        Op::VnMull,
        Op::VnMlal,
        Op::VnMlsl,
        Op::VnRshrn,
        Op::VnQmovn,
        Op::VnQrshrn,
        Op::VnRshr,
        Op::VnLdn,
        Op::VnStn,
    ];
    assert!(census.iter().all(|&op| implemented(op)));
    // Of the scalar floating point five are left: fixed point, FPSCR as a word either way, a
    // half in one half of a single, and what no lowering takes.
    let left = [Op::VcvtFix, Op::VmrsCore, Op::Vmsr, Op::VfpTodo, Op::VcvtF16];
    assert!(left.iter().all(|&op| form(op) == Form::Interpreter(Family::VfpArithmetic)));
    let floats = all.iter().filter(|&&op| form(op) == Form::Interpreter(Family::VfpArithmetic)).count();
    assert_eq!(floats, left.len());
    assert!(all.iter().all(|&op| implemented(op) != matches!(form(op), Form::Interpreter(_))));
    // A record of one the interpreter keeps is no block, and the reason is that.
    let (emitted, words) = block_at(&Run(vec![record(Op::Umaal), bx_lr()]), 0x1000);
    assert_eq!((emitted.records, words.len()), (0, 0));
    assert_eq!(emitted.declined, Some((Op::Umaal as u16, Refused::NotMine)));
    // And a number that is no opcode's is not one the emitter guesses at.
    let (emitted, _) = block_at(&Run(vec![Record { op: 0x7FFF, ..record(Op::Nop) }]), 0x1000);
    assert_eq!(emitted.declined, Some((0x7FFF, Refused::NotAnOpcode)));
}

#[test]
fn every_guest_register_has_a_home_of_its_own_and_the_pc_has_none() {
    let homes: Vec<X> = Guest::all().map(|guest| Homes.home(guest)).collect();
    assert_eq!(homes, HOMES);
    // Twelve that cost nothing, from x6: what is left of the slice has x1, and the three a
    // block computes in are x3 to x5. The last three are callee-saved, pushed with x22.
    assert_eq!((homes[0], homes[11], homes[12], homes[14]), (x(6), x(17), x(19), x(21)));
    assert_eq!(SAVED, [x(19), x(20), x(21), x(22)]);
    for (i, home) in homes.iter().enumerate() {
        assert!(!homes[..i].contains(home), "{home:?} is one register's alone");
        assert!(![X::CPU, X::LEFT, X::BASE, X::S0, X::S1, X::S2, X::P0].contains(home));
    }
    assert_eq!((Homes::of(13), Homes::of(15)), (Ok(x(20)), Err(Refused::Pc)));
    assert_eq!((Homes.written(), cache::ALL), (0x7FFF, 0x7FFF));
    assert_eq!(Guest::new(15), None);
    assert_eq!(Guest::new(200), None);
}

// The blocks below were the C++ emitter's words for the same records, taken while it stood
// (the `jit/cases/` lines of `tests/frozen/jit.txt` hold what this one makes of each). They are
// this emitter's since the guest's registers and flags go from block to block in the host's:
// in front, the word the way in by a link leaves by (`b` to the way back), the loop's entry --
// two pushes, the fifteen registers into their homes from x6 (`ldp w6, w7, [x0]` ...), the
// flags into NZCV, and a branch past -- and the way in by a link; then the records, the
// block's count of itself (`ldr x3, [x0, #488]`, `add`, `str`, `sub x1, x1, #n`), its ways out,
// each a branch to the way back where no link is written over it, and the way back: the
// registers stored, the flags a byte each, the pops, `mov x0, x3` and `ret`.

#[test]
fn a_flag_setting_and_after_a_compare_keeps_c_and_v() {
    let ands = Record { rd: 2, rn: 3, rm: 4, flags: Flags::REG_OPERAND | Flags::SETFLAGS, ..record(Op::And) };
    let (emitted, words) = block_at(&Run(vec![cmp_r0_r1(), ands, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.loads, emitted.stores, emitted.declined), (3, 8, 8, None));
    assert_eq!(
        words,
        [
            0x14000028, 0xa9bf53f3, 0xa9bf5bf5, 0x29401c06, 0x29412408, 0x29422c0a, 0x2943340c, 0x29443c0e, 0x29454410,
            0x29465013, 0xb9403815, 0xb9408003, 0x531d7064, 0x2a431884, 0x2a433c84, 0x2a436084, 0x53040c84, 0xd51b4204,
            0x14000006, 0xd1000c24, 0xb7fffd84, 0xf9419c04, 0x91000484, 0xf9019c04, 0x6b0700df, 0x0a0a0128, 0xd53b4203,
            0x6a08011f, 0xd53b4204, 0x531e7c84, 0x33020483, 0xd51b4203, 0x2a1503e4, 0xf940f403, 0x91000c63, 0xf900f403,
            0xd1000c21, 0x2a0403e3, 0xb2600063, 0x14000001, 0x29001c06, 0x29012408, 0x29022c0a, 0x2903340c, 0x29043c0e,
            0x29054410, 0x29065013, 0xb9003815, 0x1a9f57e4, 0x39020004, 0x1a9f17e4, 0x39020404, 0x1a9f37e4, 0x39020804,
            0x1a9f77e4, 0x39020c04, 0xa8c15bf5, 0xa8c153f3, 0xaa0303e0, 0xd65f03c0
        ]
    );
}

#[test]
fn a_block_load_decrement_before_starts_below_the_base() {
    let ldm = Record { rn: 0, imm: 0x000E, extra: 3, ..record(Op::Ldm) };
    let (emitted, words) = block_at(&Run(vec![ldm, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.loads, emitted.stores), (2, 8, 8));
    assert_eq!(
        words,
        [
            0x14000026, 0xa9bf53f3, 0xa9bf5bf5, 0x29401c06, 0x29412408, 0x29422c0a, 0x2943340c, 0x29443c0e, 0x29454410,
            0x29465013, 0xb9403815, 0xb9408003, 0x531d7064, 0x2a431884, 0x2a433c84, 0x2a436084, 0x53040c84, 0xd51b4204,
            0x14000006, 0xd1000824, 0xb7fffd84, 0xf9419c04, 0x91000484, 0xf9019c04, 0x510030c3, 0xb8634847, 0x11001063,
            0xb8634848, 0x11001063, 0xb8634849, 0x2a1503e4, 0xf940f403, 0x91000863, 0xf900f403, 0xd1000821, 0x2a0403e3,
            0xb2600063, 0x14000001, 0x29001c06, 0x29012408, 0x29022c0a, 0x2903340c, 0x29043c0e, 0x29054410, 0x29065013,
            0xb9003815, 0x1a9f57e4, 0x39020004, 0x1a9f17e4, 0x39020404, 0x1a9f37e4, 0x39020804, 0x1a9f77e4, 0x39020c04,
            0xa8c15bf5, 0xa8c153f3, 0xaa0303e0, 0xd65f03c0
        ]
    );
}

#[test]
fn a_block_that_uses_every_guest_register_finds_each_in_its_home_and_the_loop_pushes_and_pops_the_last_three() {
    let mut records: Vec<Record> = (0..15).map(|r| Record { rd: r, rn: r, imm: 1, ..record(Op::Add) }).collect();
    records.push(bx_lr());
    let (emitted, words) = block_at(&Run(records), 0x1000);
    assert_eq!((emitted.records, emitted.loads, emitted.stores), (16, 8, 8));
    // The word the way in by a link leaves by; the eighteen of the loop's entry and the five of
    // the way in by a link; fifteen adds, each of a register in its home and nothing else;
    // the word that parks lr, the four of the count, the three of the destination; and the
    // twenty of the way back to the loop.
    let (entry, linked) = (usize::from(emitted.layout.entry), usize::from(emitted.layout.linked));
    assert_eq!((entry, linked, words.len()), (1, 19, 1 + 18 + 5 + 15 + 1 + 4 + 3 + 20));
    assert_eq!(
        words[entry..entry + 10],
        [
            0xa9bf53f3, 0xa9bf5bf5, 0x29401c06, 0x29412408, 0x29422c0a, 0x2943340c, 0x29443c0e, 0x29454410, 0x29465013,
            0xb9403815
        ],
        "stp x19, x20, [sp, #-16]! ; stp x21, x22, [sp, #-16]! ; ldp w6, w7, [x0] ... ldr w21, [x0, #56]"
    );
    let adds: Vec<u32> = (0..15)
        .map(|r| {
            let home = Homes.home(guest(r));
            A64::SumImm { op: Sum::Add, flags: SetFlags::No, rd: home, rn: home, imm12: 1, lsl12: false }.encode()
        })
        .collect();
    assert_eq!(words[linked + 5..linked + 20], adds);
    // What the loop's entry pushed is popped on the way back to it, after every register is
    // stored, and by nothing else: a way out may go on to another block's words, which find
    // the registers where this block left them.
    assert_eq!(
        words[words.len() - 20..],
        [
            0x29001c06, 0x29012408, 0x29022c0a, 0x2903340c, 0x29043c0e, 0x29054410, 0x29065013, 0xb9003815, 0x1a9f57e4,
            0x39020004, 0x1a9f17e4, 0x39020404, 0x1a9f37e4, 0x39020804, 0x1a9f77e4, 0x39020c04, 0xa8c15bf5, 0xa8c153f3,
            0xaa0303e0, 0xd65f03c0
        ],
        "stp w6, w7, [x0] ... str w21, [x0, #56] ; the flags, a byte each ; ldp x21, x22, [sp], #16 ; \
         ldp x19, x20, [sp], #16 ; mov x0, x3 ; ret"
    );
    let pops = [0xa8c15bf5, 0xa8c153f3];
    assert_eq!(words.iter().filter(|word| pops.contains(word)).count(), 2);
}

#[test]
fn a_pop_of_the_pc_under_a_condition_falls_through_when_it_does_not_fire() {
    let pop = Record { cond: NE, rn: 13, imm: 0x8080, flags: Flags::WRITEBACK, ..record(Op::Ldm) };
    let (emitted, words) = block_at(&Run(vec![cmp_r0_r1(), pop, bx_lr()]), 0x1004);
    assert_eq!((emitted.records, emitted.loads, emitted.stores), (1, 8, 8));
    assert_eq!(
        words,
        [
            0x1400002e, 0xa9bf53f3, 0xa9bf5bf5, 0x29401c06, 0x29412408, 0x29422c0a, 0x2943340c, 0x29443c0e, 0x29454410,
            0x29465013, 0xb9403815, 0xb9408003, 0x531d7064, 0x2a431884, 0x2a433c84, 0x2a436084, 0x53040c84, 0xd51b4204,
            0x14000006, 0xd1000424, 0xb7fffd84, 0xf9419c04, 0x91000484, 0xf9019c04, 0x540000c0, 0x2a1403e3, 0xb863484d,
            0x11001063, 0xb8634845, 0x11002294, 0x2a0503e4, 0x1a9f07e5, 0xf940f403, 0x91000463, 0xf900f403, 0xd1000421,
            0x35000085, 0x580003a3, 0x14000001, 0x14000007, 0x58000385, 0xf9012c05, 0x2a0403e3, 0xb2600063, 0xb25e0063,
            0x14000001, 0x29001c06, 0x29012408, 0x29022c0a, 0x2903340c, 0x29043c0e, 0x29054410, 0x29065013, 0xb9003815,
            0x1a9f57e4, 0x39020004, 0x1a9f17e4, 0x39020404, 0x1a9f37e4, 0x39020804, 0x1a9f77e4, 0x39020c04, 0xa8c15bf5,
            0xa8c153f3, 0xaa0303e0, 0xd65f03c0, 0x00001008, 0x00000000, 0x00000000, 0x00000000
        ]
    );
}

#[test]
fn a_conditional_branch_chooses_between_two_addresses() {
    let bne = Record { cond: NE, imm: 0x2000, ..record(Op::B) };
    let (emitted, words) = block_at(&Run(vec![cmp_r0_r1(), bne]), 0x1004);
    assert_eq!((emitted.records, emitted.loads, emitted.stores), (1, 8, 8));
    assert_eq!(
        words,
        [
            0x14000026, 0xa9bf53f3, 0xa9bf5bf5, 0x29401c06, 0x29412408, 0x29422c0a, 0x2943340c, 0x29443c0e, 0x29454410,
            0x29465013, 0xb9403815, 0xb9408003, 0x531d7064, 0x2a431884, 0x2a433c84, 0x2a436084, 0x53040c84, 0xd51b4204,
            0x14000006, 0xd1000424, 0xb7fffd84, 0xf9419c04, 0x91000484, 0xf9019c04, 0x1a9f07e5, 0xf940f403, 0x91000463,
            0xf900f403, 0xd1000421, 0x350000a5, 0x3908201f, 0x58000363, 0x14000001, 0x14000005, 0x3908201f, 0x58000323,
            0x14000001, 0x14000001, 0x29001c06, 0x29012408, 0x29022c0a, 0x2903340c, 0x29043c0e, 0x29054410, 0x29065013,
            0xb9003815, 0x1a9f57e4, 0x39020004, 0x1a9f17e4, 0x39020404, 0x1a9f37e4, 0x39020804, 0x1a9f77e4, 0x39020c04,
            0xa8c15bf5, 0xa8c153f3, 0xaa0303e0, 0xd65f03c0, 0x00001008, 0x00000000, 0x00002000, 0x00000000
        ]
    );
}

/// A block's words as they would be if its way out were a fall into the record after it, and
/// not a branch: without the word that clears the state's note of the set a branch names, and
/// with the first word's branch to the way back, which is behind that word, one word shorter.
fn falling(words: &[u32]) -> Vec<u32> {
    let note = A64::StoreByte { rt: X::ZR, offset: WANT_OFFSET }.encode();
    let mut fallen: Vec<u32> = words.iter().copied().filter(|&word| word != note).collect();
    let gone = u32::try_from(words.len() - fallen.len()).unwrap();
    if let Some(first) = fallen.first_mut() {
        *first -= gone;
    }
    fallen
}

#[test]
fn a_refused_record_leaves_the_block_as_if_it_were_not_there() {
    // Twelve adds, and then one that reads a thirteenth register before its operand turns out
    // to be rotated through the carry; and a compare of floats, which parks the guest's flags,
    // before a refused record.
    let mut taken: Vec<Record> = (0..12).map(|r| Record { rd: r, rn: r, imm: 1, ..record(Op::Add) }).collect();
    let alone = block_at(&Run(taken.clone()), 0x1000);
    taken.push(rotated_sum());
    let refused = block_at(&Run(taken.clone()), 0x1000);
    assert_eq!(refused.0.declined, Some((Op::Add as u16, Refused::Shift)));
    // But for the way out: the block alone leaves by a branch, and this one falls into the
    // record that was refused.
    assert_eq!((refused.0.records, refused.0.loads, &refused.1), (12, 8, &falling(&alone.1)));
    let compared = vec![double(Op::Vcmp, 0, 2, 17), rotated_sum()];
    let (emitted, words) = block_at(&Run(compared), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (1, Some((Op::Add as u16, Refused::Shift))));
    // The refused record's words are gone, and the flags are put back where the block ends.
    let back = A64::MsrNzcv { rt: X::S2 }.encode();
    assert_eq!(words.iter().filter(|&&word| word == back).count(), 1, "{words:x?}");
}

#[test]
fn a_block_ends_at_a_record_nobody_has_arrived_at_and_at_its_limit() {
    let add = Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) };
    let (emitted, _) = block_at(&Run(vec![add, Record { cond: AL | 0x80, ..add }, add]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (1, None));
    let long = Run(vec![add; 200]);
    assert_eq!(block_at(&long, 0x1000).0.records, MAX_RECORDS);
    assert_eq!(mutated_block_at(&long, 0x1000, Mutation::MaxRecords).0.records, MAX_RECORDS + 1);
    // Nothing at the address: no block and nothing declined.
    let (emitted, words) = block_at(&long, 0x0FFC);
    assert_eq!((emitted.records, emitted.declined, words.len()), (0, None, 0));
}

#[test]
fn a_block_never_ends_between_a_compare_and_the_conditional_branch_after_it() {
    // The interpreter answers the two as one step, and asks nothing between them: not whether
    // the slice is spent, and not whether anybody has arrived at the branch.
    let add = Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) };
    let bne = Record { cond: NE, imm: 0x2000, ..record(Op::B) };
    let mut line = vec![add; MAX_RECORDS as usize - 1];
    line.extend([cmp_r0_r1(), bne, add]);
    let (emitted, _) = block_at(&Run(line.clone()), 0x1000);
    assert_eq!((emitted.records, emitted.shape.pairs), (MAX_RECORDS + 1, 1), "one past the limit, for the pair");
    line[MAX_RECORDS as usize].cond |= 0x80;
    let (emitted, _) = block_at(&Run(line.clone()), 0x1000);
    assert_eq!((emitted.records, emitted.shape.pairs), (MAX_RECORDS + 1, 1), "an unverified branch is its half too");
    // A branch that is not conditional is no half of a pair, nor is one after a compare under a
    // condition: the block ends at its limit.
    line[MAX_RECORDS as usize].cond = AL;
    assert_eq!(block_at(&Run(line.clone()), 0x1000).0.records, MAX_RECORDS);
    line[MAX_RECORDS as usize].cond = NE;
    line[MAX_RECORDS as usize - 1].cond = NE;
    assert_eq!(block_at(&Run(line), 0x1000).0.records, MAX_RECORDS);
    // And short of the limit a block ends before a record nobody has verified, but for that half.
    let (emitted, _) = block_at(&Run(vec![cmp_r0_r1(), Record { cond: NE | 0x80, ..bne }]), 0x1000);
    assert_eq!((emitted.records, emitted.shape.pairs, emitted.shape.falls), (2, 1, false));
    let (emitted, _) = block_at(&Run(vec![add, Record { cond: NE | 0x80, ..bne }]), 0x1000);
    assert_eq!((emitted.records, emitted.shape.pairs, emitted.shape.falls), (1, 0, true));
}

#[test]
fn a_block_says_how_far_it_goes_and_what_its_last_record_names() {
    use ios32_interpreter::Set;
    let add = Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) };
    let thumb = |rec: Record| Record { flags: rec.flags | Flags::THUMB, size: 2, ..rec };
    let shape = |line: Vec<Record>| block_at(&Run(line), 0x1000).0.shape;
    // Two adds and a long multiply the emitter declines: eight bytes, and the line goes on.
    let s = shape(vec![add, add, record(Op::Umull)]);
    assert_eq!((s.bytes, s.pairs, s.falls, s.set, s.names), (8, 0, true, Set::Arm, None));
    // The line's last record: nothing is fallen into after it.
    let s = shape(vec![add, add]);
    assert_eq!((s.bytes, s.falls), (8, false));
    // `blx` to an address names the other set, from either; `bl` and `b` name none.
    let blx = Record { imm: 0x2000, ..record(Op::BlxImm) };
    assert_eq!(shape(vec![blx]).names, Some(Set::Thumb));
    assert_eq!(shape(vec![thumb(blx)]).names, Some(Set::Arm));
    assert_eq!(shape(vec![Record { imm: 0x2000, ..record(Op::Bl) }]).names, None);
    assert_eq!(shape(vec![thumb(Record { imm: 0x2000, ..record(Op::B) })]).set, Set::Thumb);
    // A Thumb `mov pc, r1` stays in Thumb and says so; the ARM one goes by the value, as `bx`
    // does, and the block hands that back marked.
    let mov_pc = Record { rd: 15, rm: 1, flags: Flags::REG_OPERAND, ..record(Op::Mov) };
    //
    // What a register held is always marked as that. Where its bit 0 is no set -- the Thumb
    // one -- the block clears the bit, says which way out it left by in its own word of the
    // state, and marks the value for that too: the loop reads there that it is an address.
    let mark = A64::MarkByValue { rd: X::S0 }.encode();
    let see = A64::MarkSeeWay { rd: X::S0 }.encode();
    let said = A64::StoreCount { rt: X::S2, count: Count::TurnsFrom }.encode();
    let clear = A64::bfi(X::S0, X::ZR, 0, 1).encode();
    let (emitted, words) = block_at(&Run(vec![thumb(mov_pc)]), 0x1000);
    assert_eq!((emitted.shape.names, emitted.shape.bytes), (Some(Set::Thumb), 2));
    assert!(words.contains(&clear) && words.contains(&mark) && words.contains(&see) && words.contains(&said));
    let [Some(Leave { how, branch, .. }), None] = emitted.layout.leaves else { panic!("one way out") };
    assert_eq!((how, branch), (Leaves::Value { interworks: false }, None));
    for by_value in [mov_pc, bx_lr()] {
        let (emitted, words) = block_at(&Run(vec![by_value]), 0x1000);
        assert_eq!(emitted.shape.names, None);
        assert!(words.contains(&mark) && !words.contains(&clear));
        // Nothing more for the loop to know: the value is the whole of it.
        assert!(!words.contains(&see) && !words.contains(&said));
        assert_eq!(emitted.layout.leaves, [None, None]);
    }
    // But where the line goes on past the block -- a return under a condition -- a value that
    // is the address after it is fallen into, and the loop has to know the block for that.
    let bxne = Record { cond: NE, ..bx_lr() };
    let (emitted, words) = block_at(&Run(vec![bxne, add]), 0x1000);
    assert!(emitted.shape.falls && words.contains(&mark) && words.contains(&see) && words.contains(&said));
    let [Some(falls), Some(value)] = emitted.layout.leaves else { panic!("two ways out") };
    assert_eq!(falls.how, Leaves::To { next: 0x1004, falls: true });
    assert_eq!((value.how, value.branch), (Leaves::Value { interworks: true }, None));
}

#[test]
fn the_slide_is_added_wherever_a_record_holds_an_address_of_the_image() {
    const SLIDE: u32 = 0x0123_4000;
    let slid = |rec: Record, slide: u32| {
        let mut emitter = Emitter::new();
        let emitted = emitter.block([rec].into_iter(), 0x1000, slide, Turns::Asked);
        assert_eq!(emitted.records, 1, "{rec:?}");
        emitter.words().to_vec()
    };
    let absolute = Flags::ABSOLUTE;
    // A branch's target, a call's, a compare-and-branch's, a literal's address and an address
    // the lowering folded into a move: with the image moved, the words are those of the same
    // record with the address moved.
    let holds_an_address = [
        Record { imm: 0x2000, ..record(Op::B) },
        Record { cond: NE, imm: 0x2000, ..record(Op::B) },
        Record { imm: 0x2000, ..record(Op::Bl) },
        Record { imm: 0x2001, ..record(Op::BlxImm) },
        Record { rn: 2, imm: 0x2000, ..record(Op::Cbz) },
        Record { rn: 2, imm: 0x2000, ..record(Op::Cbnz) },
        Record { rd: 3, imm: 0x2000, flags: absolute, ..record(Op::Ldr) },
        Record { rd: 3, imm: 0x2000, flags: absolute, ..record(Op::Strb) },
        Record { rd: 3, imm: 0x2000, flags: absolute, ..record(Op::Mov) },
        Record { rd: 3, imm: 0x2000, flags: absolute | Flags::SETFLAGS, ..record(Op::Mov) },
    ];
    for rec in holds_an_address {
        let moved = Record { imm: rec.imm.wrapping_add(SLIDE), ..rec };
        assert_eq!(slid(rec, SLIDE), slid(moved, 0), "{rec:?}");
        assert_ne!(slid(rec, SLIDE), slid(rec, 0), "{rec:?}");
    }
    // What is no address is left alone: a constant, an offset from a register, a return address.
    let holds_none = [
        Record { rd: 3, imm: 0x2000, ..record(Op::Mov) },
        Record { rd: 3, rn: 1, imm: 0x20, flags: Flags::PREINDEX, ..record(Op::Ldr) },
        Record { rd: 3, rn: 1, imm: 0x2000, ..record(Op::Add) },
        bx_lr(),
    ];
    for rec in holds_none {
        assert_eq!(slid(rec, SLIDE), slid(rec, 0), "{rec:?}");
    }
    // An address moved through a register -- which no lowering writes, and the interpreter
    // slides all the same -- is the move and then the sum.
    let through = Record { rd: 3, rm: 1, flags: absolute | Flags::REG_OPERAND, ..record(Op::Mov) };
    assert_eq!(slid(through, SLIDE).len(), slid(through, 0).len() + 3, "movz, movk, add");
}

#[test]
fn every_mutation_of_the_emitter_changes_some_block() {
    let ret = bx_lr();
    let reg = Flags::REG_OPERAND;
    let blocks: Vec<Vec<Record>> = vec![
        vec![cmp_r0_r1(), Record { rd: 2, rn: 3, rm: 4, flags: reg | Flags::SETFLAGS, ..record(Op::And) }, ret],
        vec![Record { rd: 0, rn: 1, imm: 0xFF00_0000, flags: Flags::SETFLAGS, ..record(Op::And) }, ret],
        vec![Record { rd: 0, rn: 1, rm: 2, flags: reg, ..record(Op::Add) }, ret],
        vec![cmp_r0_r1(), Record { cond: NE, rd: 2, rm: 3, flags: reg, ..record(Op::Mov) }, ret],
        vec![Record { imm: 0x2000, ..record(Op::B) }],
        vec![cmp_r0_r1(), Record { cond: NE, imm: 0x2000, ..record(Op::B) }],
        vec![cmp_r0_r1(), Record { cond: NE, rn: 13, imm: 0x8080, flags: Flags::WRITEBACK, ..record(Op::Ldm) }, ret],
        vec![Record { rm: 3, ..record(Op::BlxReg) }],
        vec![Record { imm: 0x2000, flags: Flags::THUMB, ..record(Op::Bl) }],
        vec![Record { rd: 0, rn: 1, rm: 2, flags: reg, shift_type: 1, ..record(Op::Add) }, ret],
        vec![Record { rd: 0, rn: 1, rm: 2, flags: reg, shift_type: 2, ..record(Op::Orr) }, ret],
        vec![Record { rn: 0, imm: 0x000E, extra: 3, ..record(Op::Ldm) }, ret],
        vec![Record { rd: 0, rn: 1, imm: 0x3000, ..record(Op::Add) }, ret],
        vec![Record { rd: 0, rn: 1, imm: 8, flags: Flags::PREINDEX | Flags::SUBTRACT, ..record(Op::Ldr) }, ret],
        (0..12).map(|r| Record { rd: r, rn: r, imm: 1, ..record(Op::Add) }).chain([rotated_sum()]).collect(),
        vec![Record { rd: 0, rn: 0, rm: 15, flags: reg | Flags::THUMB, size: 2, ..record(Op::Add) }, ret],
        (0..15).map(|r| Record { rd: r, rn: r, imm: 1, ..record(Op::Add) }).chain([ret]).collect(),
        vec![Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) }; 200],
        vec![double(Op::Vadd, 5, 2, 17), ret],
        vec![double(Op::Vmla, 5, 2, 17), ret],
        vec![double(Op::Vcmp, 0, 2, 17), ret],
        vec![neon(Op::VnAdd, 4, 0, 18, true, 2, FLOAT), ret],
        vec![neon(Op::VnMla, 5, 2, 9, false, 2, FLOAT), ret],
        vec![neon(Op::VnMax, 5, 2, 9, false, 2, FLOAT), ret],
        // A block that goes round: an add, a compare and a branch on it back to the add.
        vec![
            Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) },
            cmp_r0_r1(),
            Record { cond: NE, imm: 0x1000, ..record(Op::B) },
        ],
        vec![Record { rd: 0, rm: 1, rs: 2, flags: Flags::SHIFT_BY_REG, ..record(Op::Lsl) }, ret],
        vec![Record { rd: 0, rs: 1, rn: 0, flags: Flags::PREINDEX, ..record(Op::Ldrd) }, ret],
        vec![cmp_r0_r1(), Record { cond: NE, imm: 0x2000, ..record(Op::Bl) }],
        vec![Record { rd: 0, rs: 1, rn: 2, rm: 3, ..record(Op::Umull) }, ret],
        vec![Record { rd: 0, rm: 0, shift_amt: 11, flags: Flags::SETFLAGS, ..record(Op::Lsr) }, ret],
        vec![
            Record {
                rd: 0,
                rn: 1,
                rm: 2,
                flags: Flags::REG_OPERAND | Flags::SETFLAGS,
                shift_type: 1,
                shift_amt: 4,
                ..record(Op::And)
            },
            ret,
        ],
        vec![
            Record { rd: 0, rn: 1, rm: 2, flags: Flags::REG_OPERAND, shift_type: 3, shift_amt: 27, ..record(Op::Add) },
            ret,
        ],
        vec![Record { rn: 15, rm: 2, flags: Flags::THUMB, ..record(Op::Tbh) }],
        vec![neon(Op::VnRhadd, 5, 2, 9, false, 0, UNSIGNED), ret],
        vec![neon(Op::VnZip, 4, 4, 6, true, 0, INT), ret],
        vec![neon(Op::VnAddl, 4, 2, 3, false, 0, UNSIGNED), ret],
        vec![Record { imm: 2, ..neon(Op::VnRshrn, 5, 0, 4, false, 0, INT) }, ret],
        vec![
            Record {
                rn: 1,
                rm: 0xFF,
                rs: 2,
                imm: 8,
                shift_type: 2,
                shift_amt: 4,
                ..neon(Op::VnLdn, 0, 1, 0, false, 2, INT)
            },
            ret,
        ],
        // A sum into d4 the float cache keeps, a permute that writes d4 behind it, and a sum
        // that reads d4.
        vec![
            neon(Op::VnAdd, 4, 0, 1, false, 2, FLOAT),
            neon(Op::VnZip, 4, 4, 6, false, 0, INT),
            neon(Op::VnAdd, 5, 4, 4, false, 2, FLOAT),
            ret,
        ],
        // A sum into d4 under a condition, and one that reads it.
        vec![
            cmp_r0_r1(),
            Record { cond: NE, ..neon(Op::VnAdd, 4, 0, 1, false, 2, FLOAT) },
            neon(Op::VnAdd, 5, 4, 4, false, 2, FLOAT),
            ret,
        ],
        // A barrier of each kind between loads and stores, the last under a condition, as the
        // differential's case of them is.
        {
            let load = Record { rd: 0, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldr) };
            let store = Record { rd: 0, rn: 2, flags: Flags::PREINDEX, ..record(Op::Str) };
            let barrier = |extra: u8, cond: u8| Record { extra, cond, ..record(Op::Barrier) };
            vec![load, barrier(0, AL), store, barrier(1, AL), load, barrier(2, NE), store, ret]
        },
    ];
    // A block's words, and its lines: a mistake may be in where a fault is put back to alone.
    let made = |run: &Run, pc: u32, mutation: Option<Mutation>| {
        let mut emitter = Emitter::mutated_by(mutation);
        let emitted = emitter.block(run.line(pc), pc, 0, Turns::Inside);
        (emitted, emitter.words().to_vec(), emitter.accesses().to_vec())
    };
    for &mutation in Mutation::ALL {
        let changed = blocks.iter().any(|records| {
            let run = Run(records.clone());
            (0..records.len() as u32).any(|i| {
                let pc = 0x1000 + 4 * i;
                made(&run, pc, None) != made(&run, pc, Some(mutation))
            })
        });
        let the_loops = matches!(
            mutation,
            Mutation::CacheTag
                | Mutation::Entries
                | Mutation::TurnFault
                | Mutation::LinkStandin
                | Mutation::LinkKept
                | Mutation::TurnStandin
                | Mutation::ProbeStandin
                | Mutation::ProbeKept
                | Mutation::CacheKept
        );
        assert_eq!(changed, !the_loops, "{}", mutation.name());
        // The one of the turn is of a block that goes round, and of no other.
        if mutation == Mutation::TurnLeft {
            let leaves = blocks.iter().any(|records| {
                let run = Run(records.clone());
                (0..records.len() as u32).any(|i| {
                    let pc = 0x1000 + 4 * i;
                    block_at(&run, pc) != mutated_block_at(&run, pc, mutation)
                })
            });
            assert!(!leaves, "{}", mutation.name());
        }
    }
}

#[test]
fn a_block_whose_last_record_branches_to_its_first_goes_round_inside_itself() {
    let add = Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) };
    let bne = Record { cond: NE, imm: 0x1000, ..record(Op::B) };
    let left = |op, by| A64::CountImm { op, rd: X::LEFT, rn: X::LEFT, imm12: by };
    let load = |rt, count| A64::LoadCount { rt, count };
    let sum = |op, rd, rm| A64::CountReg { op, rd, rn: rd, rm };
    let flags_brought = [A64::LoadFlags { rt: X::S0 }, A64::lsl(X::S1, X::S0, 3)];
    // In front of everything, the word the way in by a link leaves by, the eighteen of the
    // loop's entry -- two pushes, eight loads, the seven words of the flags and a branch past
    // the way in by a link -- and the five of that.
    let (entry, linked, joined) = (1, 19, 24);

    // add r0, r0, #1 ; cmp r0, r1 ; bne <the add>. Where the arrival at the add is somebody's
    // to answer the block leaves at its end like any other, and counts its three records and
    // its one pair on the way.
    let run = Run(vec![add, cmp_r0_r1(), bne]);
    let (emitted, words) = block_at(&run, 0x1000);
    assert_eq!((emitted.records, emitted.shape.pairs, emitted.round), (3, 1, None));
    assert!(has(
        &words,
        &[
            load(X::S0, Count::Steps),
            A64::CountImm { op: Sum::Add, rd: X::S0, rn: X::S0, imm12: 3 },
            A64::StoreCount { rt: X::S0, count: Count::Steps },
            load(X::S0, Count::FusedPairs),
            A64::CountImm { op: Sum::Add, rd: X::S0, rn: X::S0, imm12: 1 },
            A64::StoreCount { rt: X::S0, count: Count::FusedPairs },
            left(Sum::Sub, 3),
        ]
    ));
    assert!(!has(&words, &[A64::StoreCount { rt: X::LEFT, count: Count::TurnsFrom }]));

    // Where it is the loop's own, the block goes round. In front of the first turn, where the
    // two entries have come together: what is left goes to the state, and the register becomes
    // what will be left after the turn. The flags are in the host's already, where the branch
    // leaves them for the turn after.
    let (emitted, words) = round_at(&run, 0x1000);
    let Round { top, back, undone } = emitted.round.expect("it goes round");
    let (top, back, undone) = (usize::from(top), usize::from(back), usize::from(undone));
    assert_eq!((emitted.records, emitted.shape.pairs, emitted.loads), (3, 1, 8));
    let head: Vec<u32> = [A64::StoreCount { rt: X::LEFT, count: Count::TurnsFrom }, left(Sum::Sub, 3)]
        .iter()
        .map(|word| word.encode())
        .collect();
    assert_eq!((usize::from(emitted.layout.entry), usize::from(emitted.layout.linked)), (entry, linked));
    assert_eq!(words[joined..joined + head.len()], head, "where the two entries come together");
    assert_eq!(top, joined + 2);
    assert_eq!(words[entry + 10..entry + 12], flags_brought.map(|word| word.encode()), "by the loop's entry");
    // A turn: the three records, with no word that reads the state's flags or writes them;
    // then the branch's own condition, what is left less a turn, over the branch if that is
    // less than nought, and the branch back, which is a `b` and nothing else. Four words
    // over the body.
    let turn = &words[top..=back];
    let flag_word = |word: &u32| *word & 0xFFFF_F000 == 0x3902_0000 || *word == flags_brought[0].encode();
    assert!(!turn.iter().any(flag_word), "{turn:x?}");
    assert_eq!(turn.len(), 2 + 4, "add ; cmp -- and the turn");
    assert_eq!(
        turn[2..],
        [
            A64::BranchIf { cond: Cond::Eq, words: 8 }.encode(),
            left(Sum::Sub, 3).encode(),
            A64::LeaveIfNegative { rt: X::LEFT, words: 2 }.encode(),
            A64::B { words: -5 }.encode(),
        ]
    );
    // Less left than a turn: that is counted, what is left is put back as it was, and the
    // block leaves for its own first record. Where the turn is undone the branch back goes
    // to the putting back, and nothing is counted of that. Either way out the block counts
    // what its turns ran: the instructions are what was left as it was entered less what is
    // left, the turns those by three, and the pairs the turns'.
    assert_eq!(undone, back + 4, "past the count of a turn cut short");
    let out = [
        load(X::S0, Count::TurnsCut),
        A64::CountImm { op: Sum::Add, rd: X::S0, rn: X::S0, imm12: 1 },
        A64::StoreCount { rt: X::S0, count: Count::TurnsCut },
        left(Sum::Add, 3),
        load(X::S0, Count::TurnsFrom),
        sum(Sum::Sub, X::S0, X::LEFT),
        load(X::S1, Count::Steps),
        sum(Sum::Add, X::S1, X::S0),
        A64::StoreCount { rt: X::S1, count: Count::Steps },
        A64::MovZ { rd: X::S1, imm16: 3, half: Half::Low },
        A64::CountDiv { rd: X::S0, rn: X::S0, rm: X::S1 },
        load(X::S1, Count::Turns),
        sum(Sum::Add, X::S1, X::S0),
        A64::CountImm { op: Sum::Sub, rd: X::S1, rn: X::S1, imm12: 1 },
        A64::StoreCount { rt: X::S1, count: Count::Turns },
        load(X::S1, Count::FusedPairs),
        sum(Sum::Add, X::S1, X::S0),
        A64::StoreCount { rt: X::S1, count: Count::FusedPairs },
    ];
    assert_eq!(words[back + 1..back + 1 + out.len()], out.map(|word| word.encode()));
    // And then the block's end as it always was, the branch's condition read again: no
    // count of a block that leaves at its end.
    assert!(!has(&words[back + 1..], &[left(Sum::Sub, 3)]));
    assert!(has(&words[back..], &[A64::Cset { rd: X::S2, cond: Cond::Ne }]));

    // The mistakes: a turn counted one instruction short; and the loop's entry that brings no
    // flags, whose first turn reads the host's as the loop left them.
    let (_, short) = mutated_round_at(&run, 0x1000, Mutation::TurnLeft);
    assert!(has(&short, &[A64::StoreCount { rt: X::LEFT, count: Count::TurnsFrom }, left(Sum::Sub, 2)]));
    let (_, unbrought) = mutated_round_at(&run, 0x1000, Mutation::EntryFlags);
    assert!(!has(&unbrought, &flags_brought), "nothing brings the flags");
    // movne r2, r3 ; cmp r0, r1 ; bne <the move>: the move asks the flags, which every turn
    // finds in the host's, the first where the loop's entry put them and the others where the
    // branch before left them.
    let movne = Record { cond: NE, rd: 2, rm: 3, flags: Flags::REG_OPERAND, ..record(Op::Mov) };
    let asks = Run(vec![movne, cmp_r0_r1(), bne]);
    let (right, words) = round_at(&asks, 0x1000);
    let Round { top, back, .. } = right.round.expect("it goes round");
    assert!(!words[usize::from(top)..usize::from(back)].iter().any(flag_word));

    // A branch back with no flag in it: the turn is three words.
    let b = Record { imm: 0x1000, ..record(Op::B) };
    let (emitted, words) = round_at(&Run(vec![add, b]), 0x1000);
    let Round { top, back, .. } = emitted.round.expect("it goes round");
    assert_eq!(
        (usize::from(top), back - top),
        (joined + 2, 3),
        "the two entries, the two words in front; an add, what is left and whether it is enough"
    );
    assert_eq!(words[usize::from(back)], A64::B { words: -3 }.encode());
    // A function that calls itself goes round too, with lr written each turn.
    let bl = Record { imm: 0x1000, ..record(Op::Bl) };
    assert!(round_at(&Run(vec![add, bl]), 0x1000).0.round.is_some());
    // What does not: a branch to another address, a block begun past the branch's target, a
    // branch into the other instruction set, and a branch by a register.
    let elsewhere = Record { imm: 0x2000, ..record(Op::B) };
    let blx = Record { imm: 0x1000, ..record(Op::BlxImm) };
    assert_eq!(round_at(&Run(vec![add, elsewhere]), 0x1000).0.round, None);
    assert_eq!(round_at(&run, 0x1004).0.round, None);
    assert_eq!(round_at(&Run(vec![add, blx]), 0x1000).0.round, None);
    assert_eq!(round_at(&Run(vec![add, bx_lr()]), 0x1000).0.round, None);
    // And what a block is to the loop is the same whether or not it goes round.
    assert_eq!(round_at(&run, 0x1000).0.shape, block_at(&run, 0x1000).0.shape);
}

#[test]
fn the_lines_of_a_block_that_goes_round_say_what_every_turn_begins_with() {
    // ldr r2, [r1], #4 ; add r3, r3, r2 ; subs r0, r0, #1 ; bne <the load>. The flags are
    // the host's from the first record on -- the branch leaves them there, and the loop's
    // entry and a link bring them there -- so the load's line says so, whether or not the
    // block goes round; and every register is in its home, in every turn.
    let ldr = Record { rd: 2, rn: 1, imm: 4, flags: Flags::WRITEBACK, ..record(Op::Ldr) };
    let add = Record { rd: 3, rn: 3, rm: 2, flags: Flags::REG_OPERAND, ..record(Op::Add) };
    let subs = Record { rd: 0, rn: 0, imm: 1, flags: Flags::SETFLAGS, ..record(Op::Sub) };
    let bne = Record { cond: NE, imm: 0x1000, ..record(Op::B) };
    let run = Run(vec![ldr, add, subs, bne]);
    let line = |turns| {
        let mut emitter = Emitter::new();
        let emitted = emitter.block(run.line(0x1000), 0x1000, 0, turns);
        let lines = emitter.accesses().to_vec();
        let word = emitter.words()[usize::from(lines[0].word)];
        (emitted, lines, word, emitter.homes())
    };
    let (leaves, lines, word, _) = line(Turns::Asked);
    assert_eq!((leaves.round, lines.len(), lines[0].flags, lines[0].written), (None, 1, FlagsAre::InHost, 0x7FFF));
    assert_eq!(word & 0xFFE0_FC00, A64::Guest { access: Access::Ldr, rt: X::ZR, addr: X::ZR }.encode() & 0xFFE0_FC00);
    let (round, lines, again, homes) = line(Turns::Inside);
    let Round { top, back, .. } = round.round.expect("it goes round");
    assert_eq!((lines.len(), lines[0].flags, lines[0].before, lines[0].bytes), (1, FlagsAre::InHost, 0, 0));
    assert!(top < lines[0].word && lines[0].word < back, "the access is a word of the turn");
    assert_eq!(again, word, "and the same word");
    // The line says every register is in its home, which a later turn has as the first does.
    assert_eq!((lines[0].written, homes.written()), (0x7FFF, 0x7FFF));
}

#[test]
fn the_mutations_are_the_headers_in_its_order() {
    let header = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../core/include/ios32/jit.h"))
        .expect("core/include/ios32/jit.h");
    let named: Vec<&str> = header
        .lines()
        .filter_map(|line| line.trim_start().strip_prefix("X("))
        .filter_map(|rest| rest.split('"').nth(1))
        .collect();
    let ours: Vec<&str> = Mutation::ALL.iter().map(|m| m.name()).collect();
    assert_eq!(named, ours);
    for (index, &mutation) in Mutation::ALL.iter().enumerate() {
        assert_eq!(mutation as usize, index);
        assert_eq!(Mutation::from_number(index as u32 + 1), Some(mutation));
    }
    assert_eq!(Mutation::from_number(0), None);
    assert_eq!(Mutation::from_number(Mutation::ALL.len() as u32 + 1), None);
}

#[test]
fn every_reason_for_a_refusal_is_at_its_number_and_says_something() {
    for (number, reason) in Refused::ALL.into_iter().enumerate() {
        assert_eq!(reason as usize, number);
        assert!(!reason.text().is_empty());
    }
}

#[test]
fn a_record_that_reads_the_pc_reads_the_number_the_interpreter_leaves_there() {
    let reg = Flags::REG_OPERAND;
    let thumb = Flags::THUMB;
    let movz = |rd: X, imm16: u16| A64::MovZ { rd, imm16, half: Half::Low }.encode();
    let whole = |rec: Record, pc: u32| {
        let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), pc);
        assert_eq!((emitted.records, emitted.declined), (2, None), "{rec:?}");
        words
    };
    // add r0, pc, r1 in ARM at 0x1000: eight ahead, in the second scratch register, added to
    // r1's home.
    let words = whole(Record { rd: 0, rn: 15, rm: 1, flags: reg, ..record(Op::Add) }, 0x1000);
    assert!(words.contains(&movz(X::S1, 0x1008)), "{words:x?}");
    assert!(
        words.contains(
            &A64::SumReg { op: Sum::Add, flags: SetFlags::No, rd: x(6), rn: X::S1, rm: x(7), shift: Shifted::NONE }
                .encode()
        )
    );
    // add r0, pc in Thumb: four ahead, and as operand two in the first.
    let add_pc = Record { rd: 0, rn: 0, rm: 15, flags: reg | thumb, size: 2, ..record(Op::Add) };
    let words = whole(add_pc, 0x1000);
    assert!(words.contains(&movz(X::S0, 0x1004)), "{words:x?}");
    // The mistake: eight ahead in Thumb too. An ARM record is what it was.
    let mistaken = mutated_block_at(&Run(vec![add_pc, bx_lr()]), 0x1000, Mutation::ThumbPc).1;
    assert!(mistaken.contains(&movz(X::S0, 0x1008)) && !mistaken.contains(&movz(X::S0, 0x1004)));
    let arm = Run(vec![Record { rd: 0, rn: 15, rm: 1, flags: reg, ..record(Op::Add) }, bx_lr()]);
    assert_eq!(mutated_block_at(&arm, 0x1000, Mutation::ThumbPc), block_at(&arm, 0x1000));
    // mov r0, pc; and, r0, pc, r1 and tst pc, r1, where the pc is rn; lsl r0, pc, #2.
    assert!(whole(Record { rd: 0, rm: 15, flags: reg, ..record(Op::Mov) }, 0x1000).contains(&movz(X::S0, 0x1008)));
    assert!(
        whole(Record { rd: 0, rn: 15, rm: 1, flags: reg, ..record(Op::And) }, 0x1000).contains(&movz(X::S1, 0x1008))
    );
    assert!(whole(Record { rn: 15, rm: 1, flags: reg, ..record(Op::Tst) }, 0x1000).contains(&movz(X::S1, 0x1008)));
    assert!(whole(Record { rd: 0, rm: 15, shift_amt: 2, ..record(Op::Lsl) }, 0x1000).contains(&movz(X::S0, 0x1008)));
    // adc r0, pc, r1: the flags are the host's from the block's first word -- brought there by
    // the loop's entry, through both scratch registers -- and the pc is put in one after that,
    // with nothing bringing them again.
    let words = whole(Record { rd: 0, rn: 15, rm: 1, flags: reg, ..record(Op::Adc) }, 0x1000);
    let flags = A64::MsrNzcv { rt: X::S1 }.encode();
    let pc = words.iter().position(|&word| word == movz(X::S1, 0x1008)).expect("the pc");
    assert!(words[..pc].contains(&flags) && !words[pc..].contains(&flags));
    // The block is made at the address its records run at: an image moved reads the pc where
    // it is, and the slide is not added a second time.
    let mut emitter = Emitter::new();
    emitter.block([add_pc, bx_lr()].into_iter(), 0x0012_5000, 0x0012_4000, Turns::Asked);
    assert!(emitter.words().windows(2).any(|pair| pair
        == [
            A64::MovZ { rd: X::S0, imm16: 0x5004, half: Half::Low }.encode(),
            A64::MovK { rd: X::S0, imm16: 0x0012, half: Half::High }.encode()
        ]));
}

#[test]
fn a_bx_of_the_pc_under_a_condition_brings_the_flags_before_it_reads_the_pc() {
    // bxne pc at 0x1000: the block's end asks the host's flags, and gathering them takes both
    // low scratch registers -- so they are gathered first, by the loop's entry where every
    // block brings them, and the pc is put in the first after.
    let at = |words: &[u32], word: A64| words.iter().position(|&w| w == word.encode()).expect("the word");
    let (emitted, words) = block_at(&Run(vec![Record { cond: NE, rm: 15, ..record(Op::Bx) }]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (1, None));
    let pc = A64::MovZ { rd: X::S0, imm16: 0x1008, half: Half::Low };
    assert!(at(&words, A64::MsrNzcv { rt: X::S1 }) < at(&words, pc), "{words:x?}");
    // And nothing touches the first scratch register between the pc and the block's end,
    // which parks it in the second.
    let parked = at(&words, A64::mov(X::S1, X::S0));
    assert!(words.get(at(&words, pc) + 1..parked).is_some_and(<[u32]>::is_empty), "{words:x?}");
    // bxne lr likewise: the flags are gathered once, by the loop's entry.
    let (_, words) = block_at(&Run(vec![Record { cond: NE, ..bx_lr() }]), 0x1000);
    assert_eq!(words.iter().filter(|&&w| w == A64::MsrNzcv { rt: X::S1 }.encode()).count(), 1);
}

#[test]
fn a_shift_by_a_register_takes_the_low_byte_of_the_amount_and_asks_no_flag() {
    let by = Flags::SHIFT_BY_REG;
    let reg = Flags::REG_OPERAND;
    let whole = |rec: Record| {
        let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        assert_eq!((emitted.records, emitted.declined), (2, None), "{rec:?}");
        words
    };
    let shift_by = |kind, rd, rn, rm| A64::ShiftBy { kind, rd, rn, rm };
    let low_byte = |rd, rs| A64::extend(Field::Unsigned, rd, rs, 8);
    let less_32 = |r| A64::SumImm { op: Sum::Sub, flags: SetFlags::No, rd: r, rn: r, imm12: 32, lsl12: false };
    let sign = Shifted { kind: Shift::Asr, amount: 31 };
    let kept = |rd, by| A64::Logical { op: Logic::And, invert: Invert::No, rd, rn: rd, rm: by, shift: sign };
    let all_or_none = |r| A64::Logical { op: Logic::Orr, invert: Invert::Yes, rd: r, rn: X::ZR, rm: r, shift: sign };
    // lsl r0, r1, r2 and lsr: the host's shift, by the amount's low five bits, and nothing of
    // it kept where the low byte less thirty-two is not negative. r1 is x7, r2 x8, r0 x6.
    for (op, kind) in [(Op::Lsl, Shift::Lsl), (Op::Lsr, Shift::Lsr)] {
        let words = whole(Record { rd: 0, rm: 1, rs: 2, flags: by, ..record(op) });
        let run = [low_byte(X::S0, x(8)), shift_by(kind, x(6), x(7), X::S0), less_32(X::S0), kept(x(6), X::S0)];
        assert!(has(&words, &run), "{op:?}: {words:x?}");
        // No flag is asked or touched by the record: the words that bring the flags are the
        // loop's entry's, in front of the way in by a link.
        let flags = [A64::MrsNzcv { rt: X::S0 }.encode(), A64::MsrNzcv { rt: X::S1 }.encode()];
        assert!(words[19..].iter().all(|word| !flags.contains(word)), "{op:?}: {words:x?}");
    }
    // asr: the host's, and one more by thirty-one where the amount is thirty-two or over.
    let words = whole(Record { rd: 0, rm: 1, rs: 2, flags: by, ..record(Op::Asr) });
    let run = [
        low_byte(X::S0, x(8)),
        shift_by(Shift::Asr, x(6), x(7), X::S0),
        less_32(X::S0),
        all_or_none(X::S0),
        shift_by(Shift::Asr, x(6), x(6), X::S0),
    ];
    assert!(has(&words, &run), "{words:x?}");
    // ror: the host's own, whatever is above the amount's five bits.
    let words = whole(Record { rd: 0, rm: 1, rs: 2, flags: by, ..record(Op::Ror) });
    assert!(has(&words, &[shift_by(Shift::Ror, x(6), x(7), x(8))]));
    assert!(!words.contains(&low_byte(X::S0, x(8)).encode()));
    // lsl r0, r1, r0: the amount is read before the destination is written, which is the
    // register it is in.
    let words = whole(Record { rd: 0, rm: 1, rs: 0, flags: by, ..record(Op::Lsl) });
    let run = [low_byte(X::S0, x(6)), shift_by(Shift::Lsl, x(6), x(7), X::S0), less_32(X::S0), kept(x(6), X::S0)];
    assert!(has(&words, &run), "{words:x?}");
    // As operand two -- and r0, r1, r2, lsl r3 -- the value is made in the first scratch
    // register through the third, and the and takes it with no shift of its own. r1 is x7,
    // r2 x8, r3 x9 and r0 x6.
    let and = Record { rd: 0, rn: 1, rm: 2, rs: 3, flags: reg | by, shift_type: 0, ..record(Op::And) };
    let words = whole(and);
    let run = [
        low_byte(X::S2, x(9)),
        shift_by(Shift::Lsl, X::S0, x(8), X::S2),
        less_32(X::S2),
        kept(X::S0, X::S2),
        A64::Logical { op: Logic::And, invert: Invert::No, rd: x(6), rn: x(7), rm: X::S0, shift: Shifted::NONE },
    ];
    assert!(has(&words, &run), "{words:x?}");
    // adds r0, r1, r2, asr r3, whose flags are the sum's and not the shifter's.
    let adds = Record { op: Op::Add as u16, flags: reg | by | Flags::SETFLAGS, shift_type: 2, ..and };
    let words = whole(adds);
    let sum = A64::SumReg { op: Sum::Add, flags: SetFlags::Yes, rd: x(6), rn: x(7), rm: X::S0, shift: Shifted::NONE };
    assert!(has(&words, &[shift_by(Shift::Asr, X::S0, X::S0, X::S2), sum]), "{words:x?}");
    // The mistake: the host's shift and no more, of each of the three that are no rotation.
    for op in [Op::Lsl, Op::Lsr, Op::Asr] {
        let rec = Record { rd: 0, rm: 1, rs: 2, flags: by, ..record(op) };
        let (_, right) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        let (_, mistaken) = mutated_block_at(&Run(vec![rec, bx_lr()]), 0x1000, Mutation::ShiftWraps);
        assert!(mistaken.len() < right.len() && !mistaken.contains(&less_32(X::S0).encode()), "{op:?}");
    }
    let ror = Run(vec![Record { rd: 0, rm: 1, rs: 2, flags: by, ..record(Op::Ror) }, bx_lr()]);
    assert_eq!(mutated_block_at(&ror, 0x1000, Mutation::ShiftWraps), block_at(&ror, 0x1000));
    // What is left to the interpreter: the pc as the value or the amount; a rotate through the
    // carry; and an offset, which the interpreter shifts by a constant alone.
    let refused = |rec: Record, why: Refused| {
        let (emitted, _) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        assert_eq!(emitted.declined, Some((rec.op, why)), "{rec:?}");
    };
    refused(Record { rd: 0, rm: 15, rs: 2, flags: by, ..record(Op::Lsl) }, Refused::Pc);
    refused(Record { rd: 0, rm: 1, rs: 15, flags: by, ..record(Op::Lsl) }, Refused::Pc);
    refused(Record { rs: 15, ..and }, Refused::Pc);
    refused(Record { shift_type: 4, ..and }, Refused::Shift);
    let offset =
        Record { rd: 0, rn: 1, rm: 2, rs: 3, flags: reg | by | Flags::PREINDEX, shift_type: 0, ..record(Op::Ldr) };
    refused(offset, Refused::Shift);
}

#[test]
fn the_forms_of_the_shifters_carry_are_the_words_an_assembler_gives() {
    let (w4, w5) = (X::S1, X::S2);
    let (x3, x4, x5, x6) = (X::S0, X::S1, X::S2, x(6));
    assert_eq!(A64::ShiftBy64 { kind: Shift::Lsl, rd: x4, rn: x5, rm: x3 }.encode(), 0x9AC3_20A4, "lsl x4, x5, x3");
    assert_eq!(A64::ShiftBy64 { kind: Shift::Lsr, rd: x4, rn: x4, rm: x3 }.encode(), 0x9AC3_2484, "lsr x4, x4, x3");
    assert_eq!(A64::ShiftBy64 { kind: Shift::Asr, rd: x4, rn: x4, rm: x3 }.encode(), 0x9AC3_2884, "asr x4, x4, x3");
    let ubfx = A64::Bitfield64 { kind: Field::Unsigned, rd: x5, rn: x4, immr: 32, imms: 32 };
    assert_eq!(ubfx.encode(), 0xD360_8085, "ubfx x5, x4, #32, #1");
    let sbfiz = A64::Bitfield64 { kind: Field::Signed, rd: x5, rn: x6, immr: 63, imms: 31 };
    assert_eq!(sbfiz.encode(), 0x937F_7CC5, "sbfiz x5, x6, #1, #32");
    assert_eq!(A64::Orr64 { rd: x4, rn: x4, rm: x6, by: 1 }.encode(), 0xAA06_0484, "orr x4, x4, x6, lsl #1");
    assert_eq!(A64::Orr64 { rd: x4, rn: x4, rm: x5, by: 0 }.encode(), 0xAA05_0084, "orr x4, x4, x5");
    assert_eq!(FLAGS_OFFSET, 128);
    assert_eq!(A64::LoadFlag { rt: X::pool(2), flag: Flag::C }.encode(), 0x3942_0802, "ldrb w2, [x0, #130]");
    assert_eq!(A64::StoreFlag { rt: X::ZR, flag: Flag::C }.encode(), 0x3902_081F, "strb wzr, [x0, #130]");
    let ubfx_w = A64::Bitfield { kind: Field::Unsigned, rd: w5, rn: x6, immr: 10, imms: 10 };
    assert_eq!(ubfx_w.encode(), 0x530A_28C5, "ubfx w5, w6, #10, #1");
    assert_eq!(A64::bfi(X::S0, w5, 29, 1).encode(), 0x3303_00A3, "bfi w3, w5, #29, #1");
    assert_eq!(A64::bfi(X::S0, X::ZR, 29, 1).encode(), 0x3303_03E3, "bfc w3, #29, #1");
    assert_eq!(A64::MovZ { rd: w4, imm16: 1, half: Half::Low }.encode(), 0x5280_0024, "mov w4, #1");
}

#[test]
fn a_shift_with_the_flags_takes_c_from_the_last_bit_shifted_out() {
    let thumb = Flags::THUMB;
    let with = Flags::SETFLAGS;
    let block = |recs: Vec<Record>| {
        let (emitted, words) = block_at(&Run(recs.clone()), 0x1000);
        assert_eq!((emitted.records as usize, emitted.declined), (recs.len(), None), "{recs:?}");
        words
    };
    let bit = |rn, bit| A64::Bitfield { kind: Field::Unsigned, rd: X::S2, rn, immr: bit, imms: bit };
    // C goes into the host's NZCV with N and Z, as bit 29 of what is put back there.
    let carry_stored = A64::bfi(X::S0, X::S2, 29, 1);
    // lsrs r0, r0, #11, as Thumb writes it: bit 10 into the third scratch register before r0 is
    // written, then N and Z of the word shifted the host's way, V kept, and the bit as C. r0 is
    // x6.
    let lsrs = Record { rd: 0, rm: 0, shift_amt: 11, flags: thumb | with, ..record(Op::Lsr) };
    let words = block(vec![lsrs, bx_lr()]);
    let flags = [
        A64::MrsNzcv { rt: X::S0 },
        A64::Tst { rn: x(6), rm: x(6) },
        A64::MrsNzcv { rt: X::S1 },
        A64::lsr(X::S1, X::S1, 30),
        A64::bfi(X::S0, X::S1, 30, 2),
        carry_stored,
        A64::MsrNzcv { rt: X::S0 },
    ];
    assert!(has(&words, &[bit(x(6), 10), A64::lsr(x(6), x(6), 11)]), "{words:x?}");
    assert!(has(&words, &flags), "{words:x?}");
    // The amounts: a shift left by one takes bit 31, a shift right by nought is by thirty-two
    // and takes bit 31, an arithmetic one likewise; a shift left by nought leaves C, and so does
    // a rotation by nought; a logical shift past thirty-two leaves nought of the word and C nought.
    for (op, amount, taken) in [
        (Op::Lsl, 1, Some(31)),
        (Op::Lsr, 0, Some(31)),
        (Op::Asr, 0, Some(31)),
        (Op::Ror, 33, Some(0)),
        (Op::Lsl, 32, Some(0)),
    ] {
        let rec = Record { rd: 0, rm: 1, shift_amt: amount, flags: with, ..record(op) };
        let words = block(vec![rec, bx_lr()]);
        let taken = taken.map(|b| bit(x(7), b));
        assert!(taken.is_none_or(|t| words.contains(&t.encode())), "{op:?} #{amount}: {words:x?}");
    }
    for (op, amount) in [(Op::Lsl, 0), (Op::Ror, 0)] {
        let words = block(vec![Record { rd: 0, rm: 1, shift_amt: amount, flags: with, ..record(op) }, bx_lr()]);
        assert!(!words.iter().any(|&w| w == carry_stored.encode()), "{op:?} #{amount}: {words:x?}");
    }
    let past = block(vec![Record { rd: 0, rm: 1, shift_amt: 40, flags: with, ..record(Op::Lsr) }, bx_lr()]);
    assert!(past.contains(&A64::bfi(X::S0, X::ZR, 29, 1).encode()), "{past:x?}");
    // After a compare it is the same: the flags are the host's from a block's first word.
    let words = block(vec![cmp_r0_r1(), lsrs, bx_lr()]);
    assert!(has(&words, &flags), "{words:x?}");
    // lsls r0, r1, r2 by a register: C as it is, by a cset, and the word beside it, shifted by
    // the low byte of r2, bit 32 of that, and nought from sixty-four on -- all before r0 is
    // written. r1 is x7, r2 x8 and r0 x6.
    let by = Record { rd: 0, rm: 1, rs: 2, flags: with | Flags::SHIFT_BY_REG, ..record(Op::Lsl) };
    let words = block(vec![by, bx_lr()]);
    let less_64 = A64::SumImm { op: Sum::Sub, flags: SetFlags::No, rd: X::S0, rn: X::S0, imm12: 64, lsl12: false };
    let sign = Shifted { kind: Shift::Asr, amount: 31 };
    let run = [
        A64::Cset { rd: X::S1, cond: Cond::Cs },
        A64::extend(Field::Unsigned, X::S0, x(8), 8),
        A64::JoinHalves { rd: X::S1, low: x(7), high: X::S1 },
        A64::ShiftBy64 { kind: Shift::Lsl, rd: X::S1, rn: X::S1, rm: X::S0 },
        A64::Bitfield64 { kind: Field::Unsigned, rd: X::S2, rn: X::S1, immr: 32, imms: 32 },
        less_64,
        A64::Logical { op: Logic::And, invert: Invert::No, rd: X::S2, rn: X::S2, rm: X::S0, shift: sign },
        A64::extend(Field::Unsigned, X::S0, x(8), 8),
        A64::ShiftBy { kind: Shift::Lsl, rd: x(6), rn: x(7), rm: X::S0 },
    ];
    assert!(has(&words, &run), "{words:x?}");
    // ...and after a compare likewise.
    let words = block(vec![cmp_r0_r1(), Record { rd: 2, rm: 1, rs: 3, ..by }, bx_lr()]);
    assert!(words.contains(&A64::Cset { rd: X::S1, cond: Cond::Cs }.encode()), "{words:x?}");
    // asrs by a register: the sign above the word, and sixty-three for an amount of sixty-four or more.
    let words = block(vec![Record { op: Op::Asr as u16, ..by }, bx_lr()]);
    let run = [
        A64::Bitfield64 { kind: Field::Signed, rd: X::S2, rn: x(7), immr: 63, imms: 31 },
        A64::Orr64 { rd: X::S1, rn: X::S1, rm: X::S2, by: 0 },
        A64::SumImm { op: Sum::Sub, flags: SetFlags::No, rd: X::S2, rn: X::S0, imm12: 64, lsl12: false },
        A64::Logical { op: Logic::Orr, invert: Invert::Yes, rd: X::S2, rn: X::ZR, rm: X::S2, shift: sign },
        A64::Logical {
            op: Logic::Orr,
            invert: Invert::No,
            rd: X::S0,
            rn: X::S0,
            rm: X::S2,
            shift: Shifted { kind: Shift::Lsr, amount: 26 },
        },
        A64::ShiftBy64 { kind: Shift::Asr, rd: X::S1, rn: X::S1, rm: X::S0 },
    ];
    assert!(has(&words, &run), "{words:x?}");
    // rors by a register: the top bit of the word rotated, but by nought C as it was.
    let words = block(vec![Record { op: Op::Ror as u16, ..by }, bx_lr()]);
    let run = [A64::ShiftBy { kind: Shift::Ror, rd: X::S2, rn: x(7), rm: x(8) }, A64::lsr(X::S2, X::S2, 31)];
    assert!(has(&words, &run), "{words:x?}");
    // The mistake: C left as it was, by a constant and by a register.
    for rec in [lsrs, by] {
        let (_, mistaken) = mutated_block_at(&Run(vec![rec, bx_lr()]), 0x1000, Mutation::ShiftCarry);
        assert!(!mistaken.contains(&carry_stored.encode()), "{rec:?}: {mistaken:x?}");
        assert_ne!(mistaken, block(vec![rec, bx_lr()]));
    }
}

#[test]
fn a_logical_operation_or_a_test_with_the_flags_takes_c_from_its_shifter() {
    let reg = Flags::REG_OPERAND;
    let with = Flags::SETFLAGS;
    let block = |recs: Vec<Record>| {
        let (emitted, words) = block_at(&Run(recs.clone()), 0x1000);
        assert_eq!((emitted.records as usize, emitted.declined), (recs.len(), None), "{recs:?}");
        words
    };
    // C goes into the host's NZCV with N and Z, as bit 29 of what is put back there.
    let carry_stored = A64::bfi(X::S0, X::S2, 29, 1);
    // ands r0, r1, r2, lsr #4: bit 3 of r2 into the third scratch register, the and with its shift
    // folded, and then the flags with that bit as C. r2 is x8, r1 x7, r0 x6: their homes.
    let ands = Record { rd: 0, rn: 1, rm: 2, flags: reg | with, shift_type: 1, shift_amt: 4, ..record(Op::And) };
    let words = block(vec![ands, bx_lr()]);
    let run = [
        A64::Bitfield { kind: Field::Unsigned, rd: X::S2, rn: x(8), immr: 3, imms: 3 },
        A64::Logical {
            op: Logic::And,
            invert: Invert::No,
            rd: x(6),
            rn: x(7),
            rm: x(8),
            shift: Shifted { kind: Shift::Lsr, amount: 4 },
        },
    ];
    assert!(has(&words, &run) && words.contains(&carry_stored.encode()), "{words:x?}");
    // tst r1, #0x80000000, a rotated constant: C is its bit 31, a one, and the test's result is
    // in the second scratch register, the third being the carry's.
    let tst = Record { rn: 1, imm: 0x8000_0000, ..record(Op::Tst) };
    let words = block(vec![tst, bx_lr()]);
    let one = [A64::MovZ { rd: X::S1, imm16: 1, half: Half::Low }, A64::bfi(X::S0, X::S1, 29, 1)];
    assert!(has(&words, &one), "{words:x?}");
    // ...and of one that is no rotation C is left.
    let words = block(vec![Record { imm: 0xFF, ..tst }, bx_lr()]);
    assert!(!words.iter().any(|&w| A64::bfi(X::S0, X::S1, 29, 1).encode() == w), "{words:x?}");
    // tst r1, r2, lsl r3: the carry by the register, and the value made through the second
    // scratch register.
    let by = Record { rn: 1, rm: 2, rs: 3, flags: reg | Flags::SHIFT_BY_REG, shift_type: 0, ..record(Op::Tst) };
    let words = block(vec![by, bx_lr()]);
    assert!(words.contains(&A64::ShiftBy64 { kind: Shift::Lsl, rd: X::S1, rn: X::S1, rm: X::S0 }.encode()));
    assert!(words.contains(&A64::ShiftBy { kind: Shift::Lsl, rd: X::S0, rn: x(8), rm: X::S1 }.encode()), "{words:x?}");
    // The mistakes: a shifted register's carry left, and a rotated constant's.
    let (_, mistaken) = mutated_block_at(&Run(vec![ands, bx_lr()]), 0x1000, Mutation::LogicCarry);
    assert!(!mistaken.contains(&carry_stored.encode()), "{mistaken:x?}");
    let (_, mistaken) = mutated_block_at(&Run(vec![tst, bx_lr()]), 0x1000, Mutation::RotatedImm);
    assert!(!has(&mistaken, &one), "{mistaken:x?}");
    // add r0, r1, r2, ror #27: the rotation made first, and the sum of it; the mistake leaves it out.
    let add = Record { rd: 0, rn: 1, rm: 2, flags: reg, shift_type: 3, shift_amt: 27, ..record(Op::Add) };
    let words = block(vec![add, bx_lr()]);
    let sum = A64::SumReg { op: Sum::Add, flags: SetFlags::No, rd: x(6), rn: x(7), rm: X::S0, shift: Shifted::NONE };
    assert!(has(&words, &[A64::ror(X::S0, x(8), 27), sum]), "{words:x?}");
    let (_, mistaken) = mutated_block_at(&Run(vec![add, bx_lr()]), 0x1000, Mutation::SumRotation);
    assert!(!mistaken.contains(&A64::ror(X::S0, x(8), 27).encode()), "{mistaken:x?}");
}

#[test]
fn a_table_branch_loads_its_entry_and_leaves_by_twice_it_past_the_pc() {
    let thumb = Flags::THUMB;
    // tbh [pc, r2, lsl #1] at 0x1000: the table after the record, the entry a halfword access with a
    // line, and the guest goes to 0x1004 and twice the entry past that, by the value, as an
    // address: no set named, no bit marked. r2 is x8.
    let tbh = Record { rn: 15, rm: 2, flags: thumb, ..record(Op::Tbh) };
    let (emitted, words) = block_at(&Run(vec![tbh]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (1, None));
    let add = |rd, rn, rm, amount| A64::SumReg {
        op: Sum::Add,
        flags: SetFlags::No,
        rd,
        rn,
        rm,
        shift: Shifted { kind: Shift::Lsl, amount },
    };
    let run = [
        A64::MovZ { rd: X::S0, imm16: 0x1004, half: Half::Low },
        add(X::S1, X::S0, x(8), 1),
        A64::Guest { access: Access::Ldrh, rt: X::S2, addr: X::S1 },
        A64::MovZ { rd: X::S0, imm16: 0x1004, half: Half::Low },
        add(X::S2, X::S0, X::S2, 1),
    ];
    assert!(has(&words, &run), "{words:x?}");
    let mut emitter = Emitter::new();
    emitter.block(Run(vec![tbh]).line(0x1000), 0x1000, 0, Turns::Asked);
    assert_eq!(emitter.accesses().len(), 1);
    // tbb [r1, r2]: a byte at the register's address and the index, not scaled.
    let tbb = Record { rn: 1, rm: 2, flags: thumb, ..record(Op::Tbb) };
    let (emitted, words) = block_at(&Run(vec![tbb]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (1, None));
    let byte = [add(X::S1, x(7), x(8), 0), A64::Guest { access: Access::Ldrb, rt: X::S2, addr: X::S1 }];
    assert!(has(&words, &byte), "{words:x?}");
    // Under a condition it is the interpreter's, as every way out by a value the block does not take
    // whole; and the pc as the index.
    let (emitted, _) = block_at(&Run(vec![Record { cond: NE, ..tbh }]), 0x1000);
    assert_eq!(emitted.declined, Some((Op::Tbh as u16, Refused::PredicatedExit)));
    let (emitted, _) = block_at(&Run(vec![Record { rm: 15, ..tbh }]), 0x1000);
    assert_eq!(emitted.declined, Some((Op::Tbh as u16, Refused::Pc)));
    // The mistake: the entry not doubled.
    let (_, mistaken) = mutated_block_at(&Run(vec![tbh]), 0x1000, Mutation::TableEntry);
    assert!(!has(&mistaken, &run) && mistaken.contains(&add(X::S2, X::S0, X::S2, 0).encode()), "{mistaken:x?}");
}

/// The block of `rec` and a return, which the emitter takes both of.
fn with_a_return(rec: Record) -> Vec<u32> {
    let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (2, None), "{rec:?}");
    words
}

/// That the emitter takes nothing of `rec`, and why.
fn refused_for(rec: Record, why: Refused) {
    let (emitted, _) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
    assert_eq!(emitted.declined, Some((rec.op, why)), "{rec:?}");
}

#[test]
fn a_bit_field_is_one_host_instruction_and_a_field_no_encoding_names_is_what_the_interpreter_makes_of_it() {
    let field = |op, rd, rm, lsb: u32, width: u32| Record { rd, rm, imm: lsb | (width << 8), ..record(op) };
    let bits = |kind, rd, rn, immr, imms| A64::Bitfield { kind, rd, rn, immr, imms };
    assert_eq!(bits(Field::Unsigned, x(8), x(9), 4, 10).encode(), 0x5304_2928, "ubfx w8, w9, #4, #7");
    assert_eq!(bits(Field::Signed, x(8), x(9), 4, 10).encode(), 0x1304_2928, "sbfx w8, w9, #4, #7");
    assert_eq!(A64::bfi(x(8), x(9), 4, 7).encode(), 0x331C_1928, "bfi w8, w9, #4, #7");
    assert_eq!(A64::bfi(x(8), X::ZR, 3, 5).encode(), 0x331D_13E8, "bfc w8, #3, #5");
    // ubfx r0, r1, #4, #7 and sbfx: r1 is x7 and r0 x6, their homes.
    let words = with_a_return(field(Op::Ubfx, 0, 1, 4, 7));
    assert!(words.contains(&bits(Field::Unsigned, x(6), x(7), 4, 10).encode()), "{words:x?}");
    let words = with_a_return(field(Op::Sbfx, 0, 1, 4, 7));
    assert!(words.contains(&bits(Field::Signed, x(6), x(7), 4, 10).encode()), "{words:x?}");
    // The field that ends at bit 31, and the whole register.
    assert!(with_a_return(field(Op::Ubfx, 0, 1, 31, 1)).contains(&A64::lsr(x(6), x(7), 31).encode()));
    assert!(with_a_return(field(Op::Sbfx, 0, 1, 31, 1)).contains(&A64::asr(x(6), x(7), 31).encode()));
    assert!(with_a_return(field(Op::Ubfx, 0, 1, 0, 32)).contains(&bits(Field::Unsigned, x(6), x(7), 0, 31).encode()));
    // bfi r0, r1, #4, #7: the bits around the field are r0's own, which its home has.
    let words = with_a_return(field(Op::Bfi, 0, 1, 4, 7));
    assert!(words.contains(&A64::bfi(x(6), x(7), 4, 7).encode()), "{words:x?}");
    assert!(with_a_return(field(Op::Bfi, 0, 1, 31, 1)).contains(&A64::bfi(x(6), x(7), 31, 1).encode()));
    assert!(with_a_return(field(Op::Bfi, 0, 1, 0, 32)).contains(&A64::bfi(x(6), x(7), 0, 32).encode()));
    // bfc r0, #3, #5: nought goes in, and no register but r0 is read.
    let words = with_a_return(field(Op::Bfc, 0, 15, 3, 5));
    assert!(words.contains(&A64::bfi(x(6), X::ZR, 3, 5).encode()), "{words:x?}");
    // A field of no bits, and one past bit 31: an extract answers nought, and an insert writes
    // nothing at all -- its block is a nop's.
    let nop = block_at(&Run(vec![record(Op::Nop), bx_lr()]), 0x1000).1;
    for (lsb, width) in [(0, 0), (5, 0), (31, 2), (16, 17), (0, 33), (32, 1), (40, 1), (255, 255)] {
        for op in [Op::Ubfx, Op::Sbfx] {
            let words = with_a_return(field(op, 0, 1, lsb, width));
            assert!(words.contains(&A64::mov(x(6), X::ZR).encode()), "{op:?} {lsb} {width}: {words:x?}");
        }
        for op in [Op::Bfi, Op::Bfc] {
            assert_eq!(with_a_return(field(op, 0, 1, lsb, width)), nop, "{op:?} {lsb} {width}");
        }
    }
    // The pc is no register of a field.
    refused_for(field(Op::Ubfx, 15, 1, 0, 8), Refused::Pc);
    refused_for(field(Op::Sbfx, 0, 15, 0, 8), Refused::Pc);
    refused_for(field(Op::Bfi, 0, 15, 0, 8), Refused::Pc);
    refused_for(field(Op::Bfc, 15, 15, 0, 8), Refused::Pc);
}

#[test]
fn a_transfer_of_two_words_is_two_accesses_with_the_records_line_and_keeps_what_a_second_run_reads() {
    let pre = Flags::PREINDEX;
    let pair = |op, first: u8, rn, imm, flags| Record { rd: first, rs: first + 1, rn, imm, flags, ..record(op) };
    let load = |rt, addr| A64::Guest { access: Access::Ldr, rt, addr };
    let store = |rt, addr| A64::Guest { access: Access::Str, rt, addr };
    let plus = |rd, rn, imm12| A64::SumImm { op: Sum::Add, flags: SetFlags::No, rd, rn, imm12, lsl12: false };
    // add r0, r0, #1 ; ldrd r4, r5, [r1, #8] ; strd r4, r5, [r1], #8 ; bx lr
    let add = Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) };
    let ldrd = pair(Op::Ldrd, 4, 1, 8, pre);
    let strd = pair(Op::Strd, 4, 1, 8, Flags::WRITEBACK);
    let (words, lines, homes) = block_and_lines(&Run(vec![add, ldrd, strd, bx_lr()]), 0x1000);
    // r0 is x6, r1 x7, r4 x10 and r5 x11: their homes.
    assert_eq!([0, 1, 4, 5].map(|r| homes.home(guest(r))), [x(6), x(7), x(10), x(11)]);
    // Four accesses, two a record: the second four bytes on, at an address made before the
    // first, in the third scratch register.
    let made: Vec<u32> = lines.iter().map(|line| words[usize::from(line.word)]).collect();
    assert_eq!(
        made,
        [load(x(10), X::S0), load(x(11), X::S2), store(x(10), x(7)), store(x(11), X::S2)].map(A64::encode),
        "{words:x?}"
    );
    assert!(has(&words, &[plus(X::S0, x(7), 8), plus(X::S2, X::S0, 4), load(x(10), X::S0), load(x(11), X::S2)]));
    // Both lines of a record say what the record began with: its place, every register in
    // its home, and the flags in the host's.
    let places: Vec<(u8, u16, u16, FlagsAre)> =
        lines.iter().map(|line| (line.before, line.bytes, line.written, line.flags)).collect();
    let (first, second) = ((1, 4, 0x7FFF, FlagsAre::InHost), (2, 8, 0x7FFF, FlagsAre::InHost));
    assert_eq!(places, [first, first, second, second]);
    // The base is written back after both accesses of the store.
    let at = |word: A64| words.iter().position(|&w| w == word.encode()).expect("the word");
    assert!(at(A64::mov(x(7), X::S1)) > at(store(x(11), X::S2)));
    // The mistake of the line: the second access of each says it is the record after's.
    let mut emitter = Emitter::mutated_by(Some(Mutation::PairSecond));
    emitter.block(Run(vec![add, ldrd, strd, bx_lr()]).line(0x1000), 0x1000, 0, Turns::Asked);
    let mistaken: Vec<(u8, u16)> = emitter.accesses().iter().map(|line| (line.before, line.bytes)).collect();
    assert_eq!((emitter.words(), mistaken), (&words[..], vec![(1, 4), (2, 8), (2, 8), (3, 12)]));

    // ldrd r0, r1, [r0]: the first word loaded is the base's, and a fault at the second
    // access is run again from the base. It waits in a scratch register until both are in.
    let own_base = pair(Op::Ldrd, 0, 0, 0, pre);
    let words = with_a_return(own_base);
    assert!(has(&words, &[plus(X::S2, x(6), 4), load(X::S1, x(6)), load(x(7), X::S2), A64::mov(x(6), X::S1)]));
    // The mistake: straight into the base.
    let mistaken = mutated_block_at(&Run(vec![own_base, bx_lr()]), 0x1000, Mutation::PairBase).1;
    assert!(has(&mistaken, &[plus(X::S2, x(6), 4), load(x(6), x(6)), load(x(7), X::S2)]), "{mistaken:x?}");
    // ldrd r0, r1, [r1]: the base is the second, which is loaded last, and nothing waits.
    let words = with_a_return(pair(Op::Ldrd, 0, 1, 0, pre));
    assert!(has(&words, &[plus(X::S2, x(7), 4), load(x(6), x(7)), load(x(7), X::S2)]), "{words:x?}");
    // ldrd r2, r3, [r1, r2]: the index is the first, and waits likewise.
    let indexed = Record { rm: 2, flags: pre | Flags::REG_OPERAND, ..pair(Op::Ldrd, 2, 1, 0, pre) };
    let words = with_a_return(indexed);
    assert!(has(&words, &[load(X::S1, X::S0), load(x(9), X::S2), A64::mov(x(8), X::S1)]), "{words:x?}");
    // ldrd r2, r3, [r1], r2: the base's new value is in the second scratch register by then,
    // so the word waits in the first; and the base is written last of all.
    let post = Record { rm: 2, ..pair(Op::Ldrd, 2, 1, 0, Flags::WRITEBACK | Flags::REG_OPERAND) };
    let words = with_a_return(post);
    let run = [load(X::S0, x(7)), load(x(9), X::S2), A64::mov(x(8), X::S0), A64::mov(x(7), X::S1)];
    assert!(has(&words, &run), "{words:x?}");

    // Where the null page faults, the question is asked of the first address and no other.
    let (words, lines) = guarded_block_and_lines(&Run(vec![ldrd, bx_lr()]), 0x1000, 0);
    let asks = A64::lsr(X::S2, X::S0, 12).encode();
    assert_eq!(words.iter().filter(|&&word| word == asks).count(), 1);
    assert_eq!(lines.len(), 3, "two accesses, and the guard's way out");
    let (_, lines) = guarded_block_and_lines(&Run(vec![strd, bx_lr()]), 0x1000, 0);
    assert_eq!(lines.len(), 2, "a store has no guard");

    // What is the interpreter's. A pair ARM has no word for: an odd first register, a second
    // that is not the one after it. Thumb's two are any two -- but one register loaded twice.
    refused_for(Record { rd: 1, rs: 2, ..ldrd }, Refused::Pair);
    refused_for(Record { rd: 4, rs: 6, ..strd }, Refused::Pair);
    let thumb = Record { rd: 1, rs: 4, flags: pre | Flags::THUMB, ..ldrd };
    let words = with_a_return(thumb);
    assert_eq!(words.iter().filter(|&&word| word & 0xFFE0_FC00 == load(x(0), x(0)).encode() & 0xFFE0_FC00).count(), 2);
    refused_for(Record { rd: 5, rs: 5, ..thumb }, Refused::Pair);
    with_a_return(Record { op: Op::Strd as u16, rd: 5, rs: 5, ..thumb });
    // A load that writes back to a base it loads, which no lowering makes; the pc as either
    // register or as a base written back; and an offset shifted by a register.
    refused_for(pair(Op::Ldrd, 4, 4, 8, pre | Flags::WRITEBACK), Refused::WritebackInList);
    refused_for(pair(Op::Ldrd, 4, 5, 8, pre | Flags::WRITEBACK), Refused::WritebackInList);
    with_a_return(pair(Op::Strd, 4, 4, 8, pre | Flags::WRITEBACK));
    refused_for(pair(Op::Ldrd, 14, 1, 0, pre), Refused::Pc);
    refused_for(pair(Op::Strd, 14, 1, 0, pre), Refused::Pc);
    refused_for(pair(Op::Strd, 4, 15, 8, pre | Flags::WRITEBACK), Refused::Pc);
    let by_register = Flags::REG_OPERAND | Flags::SHIFT_BY_REG | pre;
    refused_for(Record { rm: 2, rs: 5, shift_type: 0, ..pair(Op::Ldrd, 4, 1, 0, by_register) }, Refused::Shift);
}

#[test]
fn a_call_under_a_condition_writes_lr_where_it_is_made_and_leaves_as_a_branch_under_it_does() {
    let select = |cond, rd, rn, rm| A64::Select { cond, rd, rn, rm };
    assert_eq!(select(Cond::Ne, x(14), X::S0, x(14)).encode(), 0x1A8E_106E, "csel w14, w3, w14, ne");
    let movz = |rd: X, imm16: u16| A64::MovZ { rd, imm16, half: Half::Low };
    // cmp r0, r1 ; blne 0x2000. lr is x21, its home, which has what it was where the call is
    // not made, and is written from the first scratch register where it is.
    let blne = Record { cond: NE, imm: 0x2000, ..record(Op::Bl) };
    let run = Run(vec![cmp_r0_r1(), blne, bx_lr()]);
    let (emitted, words) = block_at(&run, 0x1000);
    assert_eq!((emitted.records, emitted.declined, emitted.shape.pairs), (2, None, 0));
    assert!(has(&words, &[movz(X::S0, 0x1008), select(Cond::Ne, x(21), X::S0, x(21))]), "{words:x?}");
    // Its two ways out are a branch's: the address after it, which is fallen into, and the
    // call's.
    assert_eq!(
        emitted.layout.leaves.map(|leave| leave.map(|leave| leave.how)),
        [Some(Leaves::To { next: 0x1008, falls: true }), Some(Leaves::To { next: 0x2000, falls: false })]
    );
    // The mistake: lr written whatever the condition says.
    let mistaken = mutated_block_at(&run, 0x1000, Mutation::CallLinks).1;
    assert!(mistaken.contains(&movz(x(21), 0x1008).encode()) && !mistaken.contains(&movz(X::S0, 0x1008).encode()));
    // In Thumb the address has its bit.
    let thumb = Record { flags: Flags::THUMB, ..blne };
    let (_, words) =
        block_at(&Run(vec![Record { flags: Flags::REG_OPERAND | Flags::THUMB, ..cmp_r0_r1() }, thumb]), 0x1000);
    assert!(has(&words, &[movz(X::S0, 0x1009), select(Cond::Ne, x(21), X::S0, x(21))]), "{words:x?}");
    // A call to its own first record under a condition goes round, as a branch does.
    let own = Record { cond: NE, imm: 0x1000, ..record(Op::Bl) };
    let (emitted, _) =
        round_at(&Run(vec![Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) }, cmp_r0_r1(), own]), 0x1000);
    assert!(emitted.round.is_some());

    // cmp r0, r1 ; blxne r3: what is called through is kept in the second scratch register
    // before lr is written, and the block leaves by its value where the call is made.
    let blxne = Record { cond: NE, rm: 3, ..record(Op::BlxReg) };
    let (emitted, words) = block_at(&Run(vec![cmp_r0_r1(), blxne, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (2, None));
    let run = [A64::mov(X::S1, x(9)), movz(X::S0, 0x1008), select(Cond::Ne, x(21), X::S0, x(21))];
    assert!(has(&words, &run), "{words:x?}");
    // Alone, the flags it asks are the host's from the block's first word, where the loop's
    // entry or a link left them: nothing brings them in front of the call, which would take
    // the two low scratch registers.
    let (emitted, words) = block_at(&Run(vec![blxne]), 0x1000);
    let body = &words[usize::from(emitted.layout.linked) + 5..];
    let alone = [A64::mov(X::S1, x(9)), movz(X::S0, 0x1004), select(Cond::Ne, x(21), X::S0, x(21))];
    assert!(!body.contains(&A64::MsrNzcv { rt: X::S1 }.encode()) && has(body, &alone), "{words:x?}");

    // A call to the other instruction set under a condition -- Thumb's `blx` to an ARM function
    // inside an IT block -- names that set where it is made and nowhere else: the block says
    // so, and it does not go round.
    let blxne = Record { cond: NE, imm: 0x1000, flags: Flags::THUMB, ..record(Op::BlxImm) };
    let compare = Record { flags: Flags::REG_OPERAND | Flags::THUMB, ..cmp_r0_r1() };
    let (emitted, words) = round_at(&Run(vec![compare, blxne, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.declined, emitted.round), (2, None, None));
    assert_eq!((emitted.shape.names, emitted.shape.named_where_taken), (Some(ios32_interpreter::Set::Arm), true));
    assert!(has(&words, &[movz(X::S0, 0x1009), select(Cond::Ne, x(21), X::S0, x(21))]), "{words:x?}");
    assert_eq!(
        emitted.layout.leaves.map(|leave| leave.map(|leave| leave.how)),
        [Some(Leaves::To { next: 0x1008, falls: true }), Some(Leaves::To { next: 0x1000, falls: false })]
    );
    // With no condition it names it whichever way it leaves, which is one way.
    let (emitted, _) = block_at(&Run(vec![Record { cond: AL, ..blxne }]), 0x1000);
    assert_eq!((emitted.shape.names, emitted.shape.named_where_taken), (Some(ios32_interpreter::Set::Arm), false));
    // And a call to its own set names none.
    let (emitted, _) = block_at(&Run(vec![cmp_r0_r1(), Record { cond: NE, imm: 0x2000, ..record(Op::Bl) }]), 0x1000);
    assert_eq!((emitted.shape.names, emitted.shape.named_where_taken), (None, false));
    refused_for(Record { cond: NE, rm: 15, ..record(Op::BlxReg) }, Refused::Pc);
}

#[test]
fn a_long_multiply_is_the_hosts_sixty_four_bits_and_their_two_halves() {
    let long = |op, lo, hi, rn, rm| Record { rd: lo, rs: hi, rn, rm, ..record(op) };
    let product = |signed, rn, rm, ra| A64::MulLong { op: Sum::Add, signed, rd: X::S0, rn, rm, ra };
    let high = |rd| A64::HighHalf { rd, rn: X::S0 };
    assert_eq!(product(false, x(6), x(7), X::ZR).encode(), 0x9BA7_7CC3, "umull x3, w6, w7");
    assert_eq!(product(true, x(6), x(7), X::S1).encode(), 0x9B27_10C3, "smaddl x3, w6, w7, x4");
    assert_eq!(A64::JoinHalves { rd: X::S1, low: x(8), high: x(9) }.encode(), 0xAA09_8104, "orr x4, x8, x9, lsl #32");
    assert_eq!(high(x(9)).encode(), 0xD360_FC69, "lsr x9, x3, #32");
    // umull r0, r1, r2, r3 and smull: r2 is x8, r3 x9, r0 x6 and r1 x7, their homes.
    for (op, signed) in [(Op::Umull, false), (Op::Smull, true)] {
        let words = with_a_return(long(op, 0, 1, 2, 3));
        let run = [product(signed, x(8), x(9), X::ZR), A64::mov(x(6), X::S0), high(x(7))];
        assert!(has(&words, &run), "{op:?}: {words:x?}");
    }
    // umlal and smlal: what the two held, the second above the first, is what the product is
    // added to.
    for (op, signed) in [(Op::Umlal, false), (Op::Smlal, true)] {
        let words = with_a_return(long(op, 0, 1, 2, 3));
        let run = [
            A64::JoinHalves { rd: X::S1, low: x(6), high: x(7) },
            product(signed, x(8), x(9), X::S1),
            A64::mov(x(6), X::S0),
            high(x(7)),
        ];
        assert!(has(&words, &run), "{op:?}: {words:x?}");
    }
    // umull r2, r3, r2, r3: the operands are read before either is written.
    let words = with_a_return(long(Op::Umull, 2, 3, 2, 3));
    assert!(has(&words, &[product(false, x(8), x(9), X::ZR), A64::mov(x(8), X::S0), high(x(9))]), "{words:x?}");
    // With the S bit: one word that has the high word's top bit and is nought where both
    // are, and the flags of a logical operation on it.
    let or = |rd, rn, rm, shift| A64::Logical { op: Logic::Orr, invert: Invert::No, rd, rn, rm, shift };
    let words = with_a_return(Record { flags: Flags::SETFLAGS, ..long(Op::Umull, 0, 1, 2, 3) });
    let run = [
        A64::SumReg { op: Sum::Sub, flags: SetFlags::No, rd: X::S2, rn: X::ZR, rm: x(6), shift: Shifted::NONE },
        or(X::S2, X::S2, x(6), Shifted::NONE),
        or(X::S2, x(7), X::S2, Shifted { kind: Shift::Lsr, amount: 1 }),
    ];
    assert!(has(&words, &run), "{words:x?}");
    // The mistake: the low word to the second register too.
    let run = Run(vec![long(Op::Smull, 0, 1, 2, 3), bx_lr()]);
    let mistaken = mutated_block_at(&run, 0x1000, Mutation::LongHigh).1;
    assert!(mistaken.contains(&A64::mov(x(7), X::S0).encode()) && !mistaken.contains(&high(x(7)).encode()));
    // One register for both words, and the pc as any of the four, are the interpreter's.
    refused_for(long(Op::Umull, 0, 0, 2, 3), Refused::Pair);
    refused_for(long(Op::Smlal, 4, 4, 2, 3), Refused::Pair);
    refused_for(long(Op::Umull, 0, 15, 2, 3), Refused::Pc);
    refused_for(long(Op::Umlal, 15, 1, 2, 3), Refused::Pc);
    refused_for(long(Op::Smull, 0, 1, 15, 3), Refused::Pc);
    refused_for(long(Op::Smull, 0, 1, 2, 15), Refused::Pc);
}

#[test]
fn the_pc_as_a_base_is_an_access_with_a_line_and_the_pc_stored_is_what_is_read() {
    let reg = Flags::REG_OPERAND;
    let pre = Flags::PREINDEX;
    // add r0, r0, #1 ; ldr r2, [pc, r1] ; str pc, [r1] ; ldr r3, [pc, #0x10] ; bx lr
    let add = Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) };
    let indexed = Record { rd: 2, rn: 15, rm: 1, flags: reg | pre, ..record(Op::Ldr) };
    let stored = Record { rd: 15, rn: 1, flags: pre, ..record(Op::Str) };
    let offset = Record { rd: 3, rn: 15, imm: 0x10, flags: pre, ..record(Op::Ldr) };
    let run = Run(vec![add, indexed, stored, offset, bx_lr()]);
    let (words, lines, _) = block_and_lines(&run, 0x1000);
    assert_eq!(lines.len(), 3);
    // The indexed load: the pc of 0x1004 in the register the address is made in, the index
    // added, and the access through it.
    let at = usize::from(lines[0].word);
    assert_eq!(words[at], A64::Guest { access: Access::Ldr, rt: x(8), addr: X::S0 }.encode());
    assert_eq!(words[at - 2], A64::MovZ { rd: X::S0, imm16: 0x100C, half: Half::Low }.encode());
    assert_eq!(
        (lines[0].before, lines[0].bytes, lines[0].written),
        (1, 4, 0x7FFF),
        "what a fault there is put back to"
    );
    // The store: the pc of 0x1008, as that record reads it, through the third scratch register.
    let at = usize::from(lines[1].word);
    assert_eq!(words[at], A64::Guest { access: Access::Str, rt: X::S2, addr: x(7) }.encode());
    assert_eq!(words[at - 1], A64::MovZ { rd: X::S2, imm16: 0x1010, half: Half::Low }.encode());
    // The offset: one number, the pc of 0x100c and sixteen.
    let at = usize::from(lines[2].word);
    assert_eq!(words[at - 1], A64::MovZ { rd: X::S0, imm16: 0x1024, half: Half::Low }.encode());
    // Where the null page's fault is asked for, the indexed load is guarded as any load
    // through a register is, and the load at a number outside the page is not.
    let (guarded, lines) = guarded_block_and_lines(&run, 0x1000, 0);
    assert_eq!((guarded.len(), lines.len()), (words.len() + 3, 4));
    // Subtracted, and with nothing moved before the access: the same number.
    let back = Record { rd: 3, rn: 15, imm: 0x10, flags: pre | Flags::SUBTRACT, ..record(Op::Ldr) };
    let (words, lines, _) = block_and_lines(&Run(vec![back, bx_lr()]), 0x1000);
    assert_eq!(words[usize::from(lines[0].word) - 1], A64::MovZ { rd: X::S0, imm16: 0x0FF8, half: Half::Low }.encode());
}

#[test]
fn a_sum_into_the_pc_leaves_by_its_value_as_a_move_does_and_what_is_left_of_the_pc_is_refused() {
    let reg = Flags::REG_OPERAND;
    let thumb = Flags::THUMB;
    // add pc, pc, r0, lsl #2 in ARM: a jump through a table. The block ends there, by the
    // value, marked; no flag is set and nothing is written back but what came before.
    let table = Record { rd: 15, rn: 15, rm: 0, flags: reg, shift_type: 0, shift_amt: 2, ..record(Op::Add) };
    let (emitted, words) = block_at(&Run(vec![table, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.declined, emitted.stores, emitted.shape.falls), (1, None, 8, true));
    assert_eq!(emitted.shape.names, None);
    assert!(words.contains(&A64::MarkByValue { rd: X::S0 }.encode()), "{words:x?}");
    let sum = A64::SumReg {
        op: Sum::Add,
        flags: SetFlags::No,
        rd: X::S0,
        rn: X::S1,
        rm: x(6),
        shift: Shifted { kind: Shift::Lsl, amount: 2 },
    };
    assert!(words.contains(&sum.encode()), "{words:x?}");
    // add pc, r1 in Thumb stays in Thumb: the address, bit 0 off, and the set named.
    let thumb_sum = Record { rd: 15, rn: 15, rm: 1, flags: reg | thumb, size: 2, ..record(Op::Add) };
    let (emitted, words) = block_at(&Run(vec![thumb_sum, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.shape.names), (1, Some(ios32_interpreter::Set::Thumb)));
    assert!(
        words.contains(&A64::bfi(X::S0, X::ZR, 0, 1).encode())
            && words.contains(&A64::MarkSeeWay { rd: X::S0 }.encode())
    );
    // orr pc, r1, r2 likewise; and bx pc, which is how Thumb leaves for the ARM after it.
    let (emitted, _) =
        block_at(&Run(vec![Record { rd: 15, rn: 1, rm: 2, flags: reg, ..record(Op::Orr) }, bx_lr()]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (1, None));
    let (emitted, words) = block_at(&Run(vec![Record { rm: 15, flags: thumb, size: 2, ..record(Op::Bx) }]), 0x1000);
    assert_eq!((emitted.records, emitted.declined), (1, None));
    assert!(words.contains(&A64::MovZ { rd: X::S0, imm16: 0x1004, half: Half::Low }.encode()));

    // What is left: each refused, and for what.
    let add = Record { rd: 0, rn: 0, imm: 1, ..record(Op::Add) };
    for (rec, why) in [
        // Under a condition, and with the flags.
        (Record { cond: NE, ..table }, Refused::PredicatedPcWrite),
        (Record { flags: reg | Flags::SETFLAGS, ..table }, Refused::Pc),
        (Record { rd: 15, rn: 1, rm: 2, flags: reg | Flags::SETFLAGS, ..record(Op::Eor) }, Refused::Pc),
        // Written by what is no move, sum, bitwise operation or load of a word.
        (Record { rd: 15, rm: 1, shift_amt: 2, ..record(Op::Lsl) }, Refused::Pc),
        (Record { rd: 15, rn: 1, rm: 2, ..record(Op::Mul) }, Refused::Pc),
        (Record { rd: 15, imm: 1, ..record(Op::Movw) }, Refused::Pc),
        (Record { rd: 15, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldrh) }, Refused::NarrowPcLoad),
        // Read by a multiply, an extension, a count of zeros or a compare-and-branch.
        (Record { rd: 0, rn: 15, rm: 2, ..record(Op::Mul) }, Refused::Pc),
        (Record { rd: 0, rm: 15, ..record(Op::Uxtb) }, Refused::Pc),
        (Record { rd: 0, rm: 15, ..record(Op::Clz) }, Refused::Pc),
        (Record { rn: 15, imm: 0x2000, ..record(Op::Cbz) }, Refused::Pc),
        // The base of a block move, and of an access that writes it back; called through.
        (Record { rn: 15, imm: 0b110, ..record(Op::Ldm) }, Refused::Pc),
        (Record { rd: 0, rn: 15, imm: 4, flags: Flags::PREINDEX | Flags::WRITEBACK, ..record(Op::Ldr) }, Refused::Pc),
        (Record { rd: 0, rn: 15, imm: 4, flags: Flags::WRITEBACK, ..record(Op::Ldr) }, Refused::Pc),
        (Record { rm: 15, ..record(Op::BlxReg) }, Refused::Pc),
    ] {
        // After an add, which is the block: the record leaves nothing of itself.
        let (emitted, words) = block_at(&Run(vec![add, rec, bx_lr()]), 0x1000);
        assert_eq!((emitted.records, emitted.declined), (1, Some((rec.op, why))), "{rec:?}");
        // But for the way out, which is a fall into the record refused.
        assert_eq!(words, falling(&block_at(&Run(vec![add]), 0x1000).1), "{rec:?}");
    }
}

/// The emitter's block and what it wrote beside it: the lines of its guest accesses, and where
/// each guest register lives.
fn block_and_lines(run: &Run, pc: u32) -> (Vec<u32>, Vec<AccessLine>, Homes) {
    let mut emitter = Emitter::new();
    emitter.block(run.line(pc), pc, 0, Turns::Asked);
    (emitter.words().to_vec(), emitter.accesses().to_vec(), emitter.homes())
}

fn guest(n: u8) -> Guest {
    Guest::new(n).expect("a register below the pc")
}

#[test]
fn every_guest_access_has_a_line_with_what_its_record_began_with() {
    // add r0, r1, #1 ; cmp r0, r1 ; ldr r2, [r1] ; str r0, [r1, #4]! ; strb r2, [r1] ; bx lr
    let add = Record { rd: 0, rn: 1, imm: 1, ..record(Op::Add) };
    let ldr = Record { rd: 2, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldr) };
    let str = Record { rd: 0, rn: 1, imm: 4, flags: Flags::PREINDEX | Flags::WRITEBACK, ..record(Op::Str) };
    let strb = Record { rd: 2, rn: 1, flags: Flags::PREINDEX, ..record(Op::Strb) };
    let (words, lines, homes) = block_and_lines(&Run(vec![add, cmp_r0_r1(), ldr, str, strb, bx_lr()]), 0x1000);
    // Every register in its home, touched or not: x6, x7, x8, x21 and x9.
    assert_eq!([0, 1, 2, 14, 3].map(|r| homes.home(guest(r))), [x(6), x(7), x(8), x(21), x(9)]);
    // Three accesses, in the order of the words; each is the word the line says, and the line
    // has the record's place in the block, every register in its home -- whatever block wrote
    // it, the state may have it no more -- and the flags in the host's.
    let made: Vec<u32> = lines.iter().map(|line| words[usize::from(line.word)]).collect();
    assert_eq!(
        made,
        [
            A64::Guest { access: Access::Ldr, rt: x(8), addr: x(7) }.encode(),
            A64::Guest { access: Access::Str, rt: x(6), addr: X::S0 }.encode(),
            A64::Guest { access: Access::Strb, rt: x(8), addr: x(7) }.encode(),
        ]
    );
    let places: Vec<(u8, u16, u16, FlagsAre)> =
        lines.iter().map(|line| (line.before, line.bytes, line.written, line.flags)).collect();
    assert_eq!(
        places,
        [(2, 8, 0x7FFF, FlagsAre::InHost), (3, 12, 0x7FFF, FlagsAre::InHost), (4, 16, 0x7FFF, FlagsAre::InHost)]
    );
    // No other word of the block is a guest access: every load and store that is not on a line
    // is of the state's.
    let is_guest_access = |word: u32| word & 0x3F20_0C00 == 0x3820_0800 && (word >> 5) & 31 == 2;
    let accesses: Vec<usize> = (0..words.len()).filter(|&at| is_guest_access(words[at])).collect();
    assert_eq!(accesses, lines.iter().map(|line| usize::from(line.word)).collect::<Vec<_>>());

    // The first record of a block begins the same: the registers in their homes and the flags
    // in the host's, where a block finds them whoever came to it.
    let (_, lines, _) = block_and_lines(&Run(vec![ldr, bx_lr()]), 0x1000);
    assert_eq!(
        lines.iter().map(|line| (line.before, line.bytes, line.written, line.flags)).collect::<Vec<_>>(),
        [(0, 0, 0x7FFF, FlagsAre::InHost)]
    );
}

#[test]
fn a_write_back_lands_after_the_access_it_goes_with() {
    // What a fault leaves is what the record found: the base is written after the word that
    // may fault, whichever way it is indexed.
    let post = Record { rd: 0, rn: 1, imm: 4, flags: Flags::WRITEBACK, ..record(Op::Ldr) };
    let pre = Record { rd: 0, rn: 1, imm: 4, flags: Flags::PREINDEX | Flags::WRITEBACK, ..record(Op::Str) };
    let indexed = Record {
        rd: 0,
        rn: 1,
        rm: 2,
        flags: Flags::PREINDEX | Flags::WRITEBACK | Flags::REG_OPERAND,
        ..record(Op::Ldrb)
    };
    for rec in [post, pre, indexed] {
        let (words, lines, homes) = block_and_lines(&Run(vec![rec, bx_lr()]), 0x1000);
        let base = homes.home(guest(1));
        let [line] = lines[..] else { panic!("one access: {lines:?}") };
        let written = |word: u32| word & 31 == u32::from(base.number()) && word & 0x7F20_0000 == 0x2A00_0000;
        assert_eq!(
            (0..words.len()).filter(|&at| written(words[at])).collect::<Vec<_>>(),
            [usize::from(line.word) + 1],
            "the base is moved into once, by the word after the access"
        );
    }
}

#[test]
fn a_block_load_of_its_own_base_keeps_the_base_until_the_last_word_is_in() {
    // ldm r1, {r0, r1, r2}: r1 is loaded second and there is a word to load after it. A fault
    // at that word is run again from the record's start, which reads r1 to find the words.
    let ldm = Record { rn: 1, imm: 0b0111, ..record(Op::Ldm) };
    let (words, lines, homes) = block_and_lines(&Run(vec![ldm, bx_lr()]), 0x1000);
    let base = homes.home(guest(1));
    assert_eq!(lines.len(), 3);
    let loads: Vec<u32> = lines.iter().map(|line| words[usize::from(line.word)] & 31).collect();
    let (first, last) = (homes.home(guest(0)), homes.home(guest(2)));
    assert_eq!(
        loads,
        [u32::from(first.number()), u32::from(X::S1.number()), u32::from(last.number())],
        "the base's word waits in a scratch register"
    );
    let after = usize::from(lines[2].word) + 1;
    assert_eq!(words[after], A64::mov(base, X::S1).encode(), "and is the base's once the last word is in");

    // Loaded last, it goes straight in: nothing after it can fault.
    let ldm = Record { rn: 2, imm: 0b0111, ..record(Op::Ldm) };
    let (words, lines, homes) = block_and_lines(&Run(vec![ldm, bx_lr()]), 0x1000);
    let base = homes.home(guest(2));
    assert_eq!(words[usize::from(lines[2].word)] & 31, u32::from(base.number()));
    // And a store reads its registers from their homes and writes none.
    let stm = Record { rn: 1, imm: 0b0111, ..record(Op::Stm) };
    let (words, lines, homes) = block_and_lines(&Run(vec![stm, bx_lr()]), 0x1000);
    let base = homes.home(guest(1));
    assert_eq!(words[usize::from(lines[1].word)] & 31, u32::from(base.number()));
    let moved_into = |home: X| words.iter().any(|&word| word & 0x7F20_FFFF == 0x2A00_03E0 | u32::from(home.number()));
    assert!(![0, 1, 2].iter().any(|&r| moved_into(homes.home(guest(r)))), "a block store writes no register");
}

#[test]
fn a_refused_record_leaves_no_line() {
    // A load, and then a block store with write-back to a register in its list, which the
    // emitter declines: the block is the load's alone, and so are the lines.
    let ldr = Record { rd: 0, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldr) };
    let stm = Record { rn: 1, imm: 0b0110, flags: Flags::WRITEBACK, ..record(Op::Stm) };
    let (_, alone, _) = block_and_lines(&Run(vec![ldr]), 0x1000);
    let (_, lines, _) = block_and_lines(&Run(vec![ldr, stm, bx_lr()]), 0x1000);
    assert_eq!((lines.len(), &lines), (1, &alone));
    // And a record refused part of the way through: a byte loaded into the pc, which is
    // declined once its address has been worked out.
    let mut taken: Vec<Record> = (0..13).map(|r| Record { rd: r, rn: r, imm: 1, ..record(Op::Add) }).collect();
    let before = block_and_lines(&Run(taken.clone()), 0x1000);
    taken.push(Record { rn: 13, rd: 15, flags: Flags::PREINDEX, ..record(Op::Ldrb) });
    let after = block_and_lines(&Run(taken), 0x1000);
    assert_eq!((after.1.len(), &after.0), (0, &falling(&before.0)));
}

/// The same of a block made with the null page's fault asked for.
fn guarded_block_and_lines(run: &Run, pc: u32, slide: u32) -> (Vec<u32>, Vec<AccessLine>) {
    let mut emitter = Emitter::new();
    emitter.guard_null_page(true);
    assert!(emitter.guards_null_page());
    emitter.block(run.line(pc), pc, slide, Turns::Asked);
    (emitter.words().to_vec(), emitter.accesses().to_vec())
}

#[test]
fn every_load_is_guarded_where_the_null_page_faults_and_no_store_is() {
    // add r0, r1, #1 ; cmp r0, r1 ; ldr r2, [r1] ; ldrb r3, [r1, #4]! ; str r0, [r1] ;
    // ldm r1, {r4, r5} ; ldr r6, <a literal> ; bx lr
    let add = Record { rd: 0, rn: 1, imm: 1, ..record(Op::Add) };
    let ldr = Record { rd: 2, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldr) };
    let ldrb = Record { rd: 3, rn: 1, imm: 4, flags: Flags::PREINDEX | Flags::WRITEBACK, ..record(Op::Ldrb) };
    let str = Record { rd: 0, rn: 1, flags: Flags::PREINDEX, ..record(Op::Str) };
    let ldm = Record { rn: 1, imm: 0b11_0000, flags: Flags::PREINDEX, ..record(Op::Ldm) };
    let literal = Record { rd: 6, imm: 0x2000, flags: Flags::ABSOLUTE, ..record(Op::Ldr) };
    let run = Run(vec![add, cmp_r0_r1(), ldr, ldrb, str, ldm, literal, bx_lr()]);

    // With nothing asked the block is the block it always was: no word of a guard in it.
    let (plain, plain_lines, _) = block_and_lines(&run, 0x1000);
    let is_guard = |word: u32| word & 0xFF00_001F == 0x3400_0005;
    let is_host_null = |word: u32| word == A64::HostNull { rt: X::S2 }.encode();
    assert!(!plain.iter().any(|&word| is_guard(word) || is_host_null(word)));
    assert_eq!(plain_lines.len(), 6, "two loads, a store, two words of a block load, a literal");

    let (words, lines) = guarded_block_and_lines(&run, 0x1000, 0);
    // Three guards, of the two loads of one register through a register and of the block load,
    // of its first word: two words in front of each, and a word each behind the return. The
    // store and the literal -- whose address is known, and is not in the page -- have none.
    assert_eq!(words.len(), plain.len() + 3 * 3);
    let guards: Vec<usize> = (0..words.len()).filter(|&at| is_guard(words[at])).collect();
    assert_eq!(guards.len(), 3);
    let ret = words.iter().rposition(|&word| word == A64::Ret.encode()).expect("a return");
    assert_eq!(words[ret + 1..], [A64::HostNull { rt: X::S2 }.encode(); 3], "behind the return, and nothing else");
    // The lines: the body's six in the order of their words and then the three guards', each
    // with what the load it is in front of began with.
    assert!(lines.windows(2).all(|pair| pair[0].word < pair[1].word), "in the order of the words: {lines:?}");
    let (body, tails) = lines.split_at(6);
    assert_eq!(tails.iter().map(|line| usize::from(line.word)).collect::<Vec<_>>(), [ret + 1, ret + 2, ret + 3]);
    let began = |line: &AccessLine| (line.before, line.bytes, line.written, line.flags);
    // The loads' lines are the first two of the body and the block load's first word's the fourth.
    let guarded = [&body[0], &body[1], &body[3]];
    assert_eq!(tails.iter().map(began).collect::<Vec<_>>(), guarded.iter().map(|line| began(line)).collect::<Vec<_>>());
    assert_eq!(began(&tails[0]), (2, 8, 0x7FFF, FlagsAre::InHost));
    for (guard, (load, tail)) in guards.iter().zip(guarded.iter().zip(tails)) {
        // lsr w4, <address>, #12 ; cbz w4, <its word> ; the load.
        let address = (words[usize::from(load.word)] >> 16) & 31;
        assert_eq!(words[guard - 1], A64::lsr(X::S2, X::pool(address as u8), 12).encode());
        assert_eq!(guard + 1, usize::from(load.word), "the guard is the two words in front of its load");
        let over = (words[*guard] >> 5) & 0x7_FFFF;
        assert_eq!(guard + over as usize, usize::from(tail.word), "and its branch goes to its own word");
    }
    // But for the guards the words are the plain block's, in their order -- and but for the first,
    // the branch to the way back, which is that much further on.
    let unguarded: Vec<u32> = (1..words.len())
        .filter(|&at| !(is_guard(words[at]) || guards.contains(&(at + 1)) || at > ret))
        .map(|at| words[at])
        .collect();
    assert_eq!(unguarded, plain[1..]);

    // A literal at an address in the page is asked about like any other, and one the slide
    // takes out of it is not.
    let low = Record { rd: 6, imm: 0x800, flags: Flags::ABSOLUTE, ..record(Op::Ldr) };
    let (words, lines) = guarded_block_and_lines(&Run(vec![low, bx_lr()]), 0x1000, 0);
    assert_eq!((words.iter().filter(|&&word| is_guard(word)).count(), lines.len()), (1, 2));
    let (words, lines) = guarded_block_and_lines(&Run(vec![low, bx_lr()]), 0x1000, 0x4000);
    assert_eq!((words.iter().filter(|&&word| is_guard(word)).count(), lines.len()), (0, 1));
}

#[test]
fn every_form_of_load_a_block_takes_has_one_guard_and_a_store_of_it_none() {
    // Each load a block takes besides the ten -- VLDR, VLDM, VLD1 and VLD2 of whole registers, TBB
    // and TBH -- with a guard of the lowest address it reads, one word behind the return for it
    // and a line beside, and the same record that stores none.
    let is_guard = |word: u32| word & 0xFF00_001F == 0x3400_0005;
    let none = Flags::from_bits(0);
    let vldr = Record { rd: 0, rn: 1, imm: 8, extra: 1, flags: none, ..record(Op::Vldr) };
    let vstr = Record { op: Op::Vstr as u16, ..vldr };
    let vldm = Record { rn: 1, imm: 0, shift_amt: 2, extra: 1, flags: none, ..record(Op::Vldm) };
    let vstm = Record { op: Op::Vstm as u16, ..vldm };
    let vld1 = Record { rn: 1, rm: 0xFF, imm: 0, shift_amt: 2, flags: none, ..record(Op::VnLd1) };
    let vst1 = Record { op: Op::VnSt1 as u16, ..vld1 };
    let vld2 = Record { rn: 1, rm: 0xFF, imm: 0, rs: 1, shift_type: 2, shift_amt: 2, flags: none, ..record(Op::VnLdn) };
    let vst2 = Record { op: Op::VnStn as u16, ..vld2 };
    let tbb = Record { rn: 1, rm: 2, flags: Flags::THUMB, size: 4, ..record(Op::Tbb) };
    let tbh = Record { op: Op::Tbh as u16, ..tbb };
    for (load, store) in
        [(vldr, Some(vstr)), (vldm, Some(vstm)), (vld1, Some(vst1)), (vld2, Some(vst2)), (tbb, None), (tbh, None)]
    {
        let (plain, _, _) = block_and_lines(&Run(vec![load, bx_lr()]), 0x1000);
        let (words, lines) = guarded_block_and_lines(&Run(vec![load, bx_lr()]), 0x1000, 0);
        let guards = words.iter().filter(|&&word| is_guard(word)).count();
        assert_eq!((guards, words.len()), (1, plain.len() + 3), "{:?}", load.opcode());
        let ret = words.iter().rposition(|&word| word == A64::Ret.encode()).expect("a return");
        let tail = lines.last().expect("a line");
        assert_eq!((usize::from(tail.word), lines[0].before), (ret + 1, 0), "{:?}", load.opcode());
        if let Some(store) = store {
            let (words, _) = guarded_block_and_lines(&Run(vec![store, bx_lr()]), 0x1000, 0);
            assert!(!words.iter().any(|&word| is_guard(word)), "{:?}", store.opcode());
        }
    }
}

#[test]
fn a_guarded_load_of_the_pc_and_one_under_a_condition_keep_their_ways_out() {
    // ldr pc, [r1] ; and ldrne r0, [r1] ; bx lr -- the guard's scratch register is the one a
    // loaded pc goes through, and a guard under a condition is inside the skip.
    let to_pc = Record { rd: 15, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldr) };
    let (words, lines) = guarded_block_and_lines(&Run(vec![to_pc]), 0x1000, 0);
    let load = usize::from(lines[0].word);
    assert_eq!(words[load], A64::Guest { access: Access::Ldr, rt: X::S2, addr: x(7) }.encode());
    assert_eq!(words[load - 2], A64::lsr(X::S2, x(7), 12).encode());
    assert_eq!(lines.len(), 2);

    let ldrne = Record { rd: 0, rn: 1, cond: NE, flags: Flags::PREINDEX, ..record(Op::Ldr) };
    let (words, lines) = guarded_block_and_lines(&Run(vec![ldrne, bx_lr()]), 0x1000, 0);
    let load = usize::from(lines[0].word);
    let skip = (0..load).rev().find(|&at| words[at] & 0xFF00_0010 == 0x5400_0000).expect("the skip");
    assert!(skip < load - 2, "the guard is under the condition with its load");
    assert_eq!(skip + ((words[skip] >> 5) & 0x7_FFFF) as usize, load + 1, "and the skip goes past both");
}

#[test]
fn a_refused_record_leaves_no_guard() {
    // A load, and then a byte loaded into the pc, which the emitter declines once its address
    // has been worked out: the block is the first load's alone, with its one guard.
    let ldr = Record { rd: 0, rn: 1, flags: Flags::PREINDEX, ..record(Op::Ldr) };
    let refused = Record { rn: 1, rd: 15, flags: Flags::PREINDEX, ..record(Op::Ldrb) };
    let alone = guarded_block_and_lines(&Run(vec![ldr]), 0x1000, 0);
    let (words, lines) = guarded_block_and_lines(&Run(vec![ldr, refused, bx_lr()]), 0x1000, 0);
    let ret = words.iter().rposition(|&word| word == A64::Ret.encode()).expect("a return");
    assert_eq!(words[ret + 1], A64::HostNull { rt: X::S2 }.encode());
    assert_eq!(words.len(), ret + 2 + 2, "one word behind the return, the first load's, and what the way out answers");
    // The lines are the load's alone: its own, and its guard's, which is one word nearer
    // where the way out is a fall and notes no branch.
    let nearer = AccessLine { word: alone.1[1].word - 1, ..alone.1[1] };
    assert_eq!((lines.len(), &lines[..]), (2, &[alone.1[0], nearer][..]));
}

// ---- the scalar floating point

/// A record of doubles: `op d<rd>, d<rn>, d<rm>`.
fn double(op: Op, rd: u8, rn: u8, rm: u8) -> Record {
    Record { rd, rn, rm, extra: 1, ..record(op) }
}

/// And of singles.
fn single(op: Op, rd: u8, rn: u8, rm: u8) -> Record {
    Record { rd, rn, rm, ..record(op) }
}

/// Whether `words` has `run` in it, one word after the other.
fn has(words: &[u32], run: &[A64]) -> bool {
    let run: Vec<u32> = run.iter().map(|word| word.encode()).collect();
    words.windows(run.len()).any(|window| window == run)
}

/// The six words a block asks FPSCR with, in front of everything: its length and stride where
/// `vectors`, and that its mode is in the host's FPCR and not pending, bit 28 of the field.
fn the_question(vectors: bool) -> [u32; 6] {
    [
        A64::LoadWord { rt: X::S0, offset: FPSCR_OFFSET },
        A64::MovZ { rd: X::S1, imm16: if vectors { 0x1037 } else { 0x1000 }, half: Half::Low },
        A64::Logical {
            op: Logic::And,
            invert: Invert::No,
            rd: X::S0,
            rn: X::S1,
            rm: X::S0,
            shift: Shifted { kind: Shift::Lsr, amount: 16 },
        },
        A64::BranchIfZero { rt: X::S0, words: 3 },
        A64::AnswerNotEntered,
        A64::Ret,
    ]
    .map(A64::encode)
}

#[test]
fn floating_point_arithmetic_is_the_hosts_instructions_in_the_interpreters_operand_order() {
    // rn, rm and what rd held are each loaded into a register of the float cache's, in that
    // order, and the result is computed into the next one, `t`.
    let (a, b) = (v(16), v(17));
    for (size, make) in [(Precision::Double, double as fn(Op, u8, u8, u8) -> Record), (Precision::Single, single)] {
        let offset = |number: u8| match size {
            Precision::Single => s_offset(number),
            Precision::Double => d_offset(number),
        };
        let load = |rt, number| A64::LoadFloat { size, rt, offset: offset(number) };
        // Each as `fp_arith32` and `fp_arith64` have it, from what rd held, `d`, into `t`.
        let two = |op, t, rn, rm| A64::FloatTwo { op, size, rd: t, rn, rm };
        let three = |op, t, d| A64::FloatThree { op, size, rd: t, rn: a, rm: b, ra: d };
        type Computed<'a> = &'a dyn Fn(V, V) -> Vec<A64>;
        let cases: [(Op, bool, Computed); 13] = [
            (Op::Vadd, false, &|_, t| vec![two(FloatTwo::Add, t, a, b)]),
            (Op::Vsub, false, &|_, t| vec![two(FloatTwo::Sub, t, a, b)]),
            (Op::Vmul, false, &|_, t| vec![two(FloatTwo::Mul, t, a, b)]),
            // ARMv7's order, an iPhone's (the answers are the iPhone's unless a probe says
            // otherwise): the negated product of rn by rm.
            (Op::Vnmul, false, &|_, t| vec![two(FloatTwo::Nmul, t, a, b)]),
            (Op::Vdiv, false, &|_, t| vec![two(FloatTwo::Div, t, a, b)]),
            // The product rounded, and then the sum with the accumulator first, each negation a
            // turn of the sign: d + p, d + -p, -d + -p, -d + p.
            (Op::Vmla, true, &|d, t| vec![two(FloatTwo::Mul, t, a, b), two(FloatTwo::Add, t, d, t)]),
            (Op::Vmls, true, &|d, t| vec![two(FloatTwo::Nmul, t, a, b), two(FloatTwo::Add, t, d, t)]),
            (Op::Vnmla, true, &|d, t| {
                vec![
                    two(FloatTwo::Nmul, t, a, b),
                    A64::FloatOne { op: FloatOne::Neg, size, rd: v(20), rn: d },
                    two(FloatTwo::Add, t, v(20), t),
                ]
            }),
            (Op::Vnmls, true, &|d, t| {
                vec![
                    two(FloatTwo::Mul, t, a, b),
                    A64::FloatOne { op: FloatOne::Neg, size, rd: v(20), rn: d },
                    two(FloatTwo::Add, t, v(20), t),
                ]
            }),
            // Rounded once.
            (Op::Vfma, true, &|d, t| vec![three(FloatThree::Madd, t, d)]),
            (Op::Vfms, true, &|d, t| vec![three(FloatThree::Msub, t, d)]),
            (Op::Vfnma, true, &|d, t| vec![three(FloatThree::Nmadd, t, d)]),
            (Op::Vfnms, true, &|d, t| vec![three(FloatThree::Nmsub, t, d)]),
        ];
        for (op, accumulates, computed) in cases {
            let (d, t) = if accumulates { (v(18), v(19)) } else { (b, v(18)) };
            let computed = computed(d, t);
            let mut expected = vec![load(a, 2), load(b, 17)];
            if accumulates {
                expected.push(load(d, 5));
            }
            expected.extend(computed.iter().copied());
            expected.push(A64::StoreFloat { size, rt: t, offset: offset(5) });
            let (emitted, words) = block_at(&Run(vec![make(op, 5, 2, 17), bx_lr()]), 0x1000);
            assert_eq!(emitted.records, 2, "{op:?}");
            assert!(has(&words, &expected), "{op:?} of {size:?}");
            // Nothing of floating point is in the block but that: no register is kept.
            let floats = words.iter().filter(|&&word| word >> 25 == 0x0F).count();
            assert_eq!(floats, computed.len(), "{op:?}");
            // And the block asks about FPSCR's length exactly where the length makes the record
            // several: every one but the fused four.
            let fused = matches!(computed[0], A64::FloatThree { .. });
            assert_eq!(emitted.asks, !fused, "{op:?}");
            let entered = &words[usize::from(emitted.layout.entry)..];
            // Whether the mode is in FPCR is asked by all of them, in the same words.
            assert!(emitted.asks_live && entered.starts_with(&the_question(!fused)), "{op:?}");
        }
    }
    // The three mistakes: a sum's operands the other way round, an accumulate rounded once, and
    // a compare whose V is never set.
    let (_, swapped) = mutated_block_at(&Run(vec![double(Op::Vadd, 5, 2, 17), bx_lr()]), 0x1000, Mutation::VaddOrder);
    let size = Precision::Double;
    assert!(has(&swapped, &[A64::FloatTwo { op: FloatTwo::Add, size, rd: v(18), rn: b, rm: a }]));
    let (_, fused) = mutated_block_at(&Run(vec![double(Op::Vmla, 5, 2, 17), bx_lr()]), 0x1000, Mutation::VmlaFused);
    assert!(has(&fused, &[A64::FloatThree { op: FloatThree::Madd, size, rd: v(19), rn: a, rm: b, ra: v(18) }]));
    let compare = Run(vec![double(Op::Vcmp, 0, 2, 17), bx_lr()]);
    let (_, right) = block_at(&compare, 0x1000);
    let (_, ordered) = mutated_block_at(&compare, 0x1000, Mutation::VcmpUnordered);
    let v = A64::StoreByte { rt: X::S0, offset: fp_flag_offset(Flag::V) };
    assert!(has(&right, &[A64::Cset { rd: X::S0, cond: Cond::Vs }, v]));
    assert!(has(&ordered, &[A64::mov(X::S0, X::ZR), v]) && !has(&ordered, &[A64::Cset { rd: X::S0, cond: Cond::Vs }]));
}

#[test]
fn the_moves_the_unaries_and_the_conversions_read_and_write_the_state() {
    let (double_size, single_size) = (Precision::Double, Precision::Single);
    let block = |rec: Record| block_at(&Run(vec![rec, bx_lr()]), 0x1000);
    // VMOV between registers is bits, of either width, loaded from the state straight into the
    // register that is the destination's from then on; and of a constant, the constant's bits.
    let (emitted, words) = block(double(Op::VmovReg, 9, 0, 3));
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: double_size, rt: v(16), offset: d_offset(3) },
            A64::StoreFloat { size: double_size, rt: v(16), offset: d_offset(9) },
        ]
    ));
    assert!(emitted.asks, "a move between float registers is several under a length");
    let (_, words) = block(Record { imm: 0x3FF0_0000, ..double(Op::VmovImm, 9, 0, 0) });
    assert!(has(
        &words,
        &[
            A64::MovZ { rd: X::S0, imm16: 0x3FF0, half: Half::High },
            A64::FmovFromCore { size: single_size, rd: v(16), rn: X::ZR },
            A64::InsCore { lanes: Lanes::S, rd: v(16), index: 1, rn: X::S0 },
            A64::StoreFloat { size: double_size, rt: v(16), offset: d_offset(9) },
        ]
    ));
    let (_, words) = block(Record { imm: 0x3F80_0000, ..single(Op::VmovImm, 9, 0, 0) });
    assert!(has(
        &words,
        &[
            A64::FmovFromCore { size: single_size, rd: v(16), rn: X::S0 },
            A64::StoreFloat { size: single_size, rt: v(16), offset: s_offset(9) },
        ]
    ));
    // The three of one operand: the host's, on the register's own width.
    for (op, host) in [(Op::Vneg, FloatOne::Neg), (Op::Vabs, FloatOne::Abs), (Op::Vsqrt, FloatOne::Sqrt)] {
        let (emitted, words) = block(single(op, 5, 0, 9));
        assert!(has(
            &words,
            &[
                A64::LoadFloat { size: single_size, rt: v(16), offset: s_offset(9) },
                A64::FloatOne { op: host, size: single_size, rd: v(17), rn: v(16) },
                A64::StoreFloat { size: single_size, rt: v(17), offset: s_offset(5) },
            ]
        ));
        assert!(emitted.asks, "{op:?}");
    }
    // The moves to and from core registers are `fmov`, `umov` and `ins` on the cache's
    // registers; none of them, and no conversion or compare, is several under a length.
    let r0 = x(6);
    let (emitted, words) = block(Record { rd: 0, rm: 9, ..record(Op::VmovSToCore) });
    assert!(
        has(
            &words,
            &[
                A64::LoadFloat { size: single_size, rt: v(16), offset: s_offset(9) },
                A64::FmovToCore { size: single_size, rd: r0, rn: v(16) },
            ]
        ) && !emitted.asks
    );
    let (_, words) = block(Record { rd: 9, rm: 0, ..record(Op::VmovCoreToS) });
    assert!(has(
        &words,
        &[
            A64::FmovFromCore { size: single_size, rd: v(16), rn: r0 },
            A64::StoreFloat { size: single_size, rt: v(16), offset: s_offset(9) },
        ]
    ));
    let (_, words) = block(Record { rd: 0, rs: 1, rm: 9, ..record(Op::VmovDToCores) });
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: double_size, rt: v(16), offset: d_offset(9) },
            A64::FmovToCore { size: single_size, rd: r0, rn: v(16) },
            A64::Umov { lanes: Lanes::S, rd: x(7), rn: v(16), index: 1 },
        ]
    ));
    let (_, words) = block(Record { rd: 9, rn: 0, rm: 1, ..record(Op::VmovCoresToD) });
    assert!(has(
        &words,
        &[
            A64::FmovFromCore { size: single_size, rd: v(16), rn: r0 },
            A64::InsCore { lanes: Lanes::S, rd: v(16), index: 1, rn: x(7) },
            A64::StoreFloat { size: double_size, rt: v(16), offset: d_offset(9) },
        ]
    ));
    // The second single of a pair wraps as the interpreter's does: s31 and then s0.
    let (_, words) = block(Record { rd: 31, rn: 0, rm: 1, ..record(Op::VmovCoresToSs) });
    assert!(has(
        &words,
        &[
            A64::FmovFromCore { size: single_size, rd: v(16), rn: r0 },
            A64::StoreFloat { size: single_size, rt: v(16), offset: s_offset(31) },
            A64::FmovFromCore { size: single_size, rd: v(17), rn: x(7) },
            A64::StoreFloat { size: single_size, rt: v(17), offset: s_offset(0) },
        ]
    ));
    let (_, words) = block(Record { rd: 0, rs: 1, rm: 30, ..record(Op::VmovSsToCores) });
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: single_size, rt: v(16), offset: s_offset(30) },
            A64::FmovToCore { size: single_size, rd: r0, rn: v(16) },
            A64::LoadFloat { size: single_size, rt: v(17), offset: s_offset(31) },
            A64::FmovToCore { size: single_size, rd: x(7), rn: v(17) },
        ]
    ));
    // A conversion goes through a double, as the interpreter's does: bits 1-2 of `extra` are
    // what it is from and bits 4-5 what it is to.
    let convert = |from: u8, to: u8| Record { rd: 5, rm: 9, extra: from << 1 | to << 4, ..record(Op::Vcvt) };
    let (single_kind, double_kind, signed, unsigned) = (0, 1, 2, 3);
    let (emitted, words) = block(convert(single_kind, signed));
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: single_size, rt: v(16), offset: s_offset(9) },
            A64::FloatConvert { to: double_size, rd: v(17), rn: v(16) },
            A64::FloatToWord { signed: true, rd: X::S0, rn: v(17) },
            A64::FmovFromCore { size: single_size, rd: v(18), rn: X::S0 },
            A64::StoreFloat { size: single_size, rt: v(18), offset: s_offset(5) },
        ]
    ));
    assert!(!emitted.asks);
    let (_, words) = block(convert(unsigned, double_kind));
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: single_size, rt: v(16), offset: s_offset(9) },
            A64::FmovToCore { size: single_size, rd: X::S0, rn: v(16) },
            A64::FloatFromWord { signed: false, rd: v(17), rn: X::S0 },
            A64::StoreFloat { size: double_size, rt: v(17), offset: d_offset(5) },
        ]
    ));
    let (_, words) = block(convert(double_kind, single_kind));
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: double_size, rt: v(16), offset: d_offset(9) },
            A64::FloatConvert { to: single_size, rd: v(17), rn: v(16) },
            A64::StoreFloat { size: single_size, rt: v(17), offset: s_offset(5) },
        ]
    ));
    // What is still refused, each with its reason and nothing left of it: a conversion that
    // rounds by FPSCR's mode, a block move that writes back to the pc, and the opcodes the
    // emitter takes no form of.
    for (rec, why) in [
        (Record { extra: convert(single_kind, signed).extra | 0x80, ..convert(0, 0) }, Refused::FpscrRounding),
        (Record { rn: 15, shift_amt: 2, flags: Flags::WRITEBACK, ..double(Op::Vldm, 0, 15, 0) }, Refused::Pc),
        (record(Op::Vmsr), Refused::NotMine),
        (record(Op::VmrsCore), Refused::NotMine),
        (record(Op::VcvtFix), Refused::NotMine),
    ] {
        let run = Run(vec![Record { rd: 1, rn: 1, imm: 1, ..record(Op::Add) }, rec, bx_lr()]);
        let (emitted, words) = block_at(&run, 0x1000);
        let (alone, alone_words) = block_at(&Run(vec![run.0[0]]), 0x1000);
        assert_eq!((emitted.records, emitted.declined), (1, Some((rec.op, why))));
        // The block is the add's alone, but for where it leaves to: a fall into the record
        // refused, and not a branch.
        assert_eq!(
            (emitted.loads, emitted.stores, emitted.asks, words.len()),
            (alone.loads, alone.stores, false, falling(&alone_words).len())
        );
    }
}

#[test]
fn a_compare_leaves_fpscrs_flags_and_the_vmrs_after_it_takes_the_hosts() {
    let compare = double(Op::Vcmp, 0, 2, 17);
    let vmrs = record(Op::Vmrs);
    let fcmp = A64::FloatCompare { size: Precision::Double, rn: v(16), rm: v(17) };
    let into_fpscr: Vec<A64> = [(Cond::Mi, Flag::N), (Cond::Eq, Flag::Z), (Cond::Cs, Flag::C), (Cond::Vs, Flag::V)]
        .into_iter()
        .flat_map(|(cond, flag)| {
            [A64::Cset { rd: X::S0, cond }, A64::StoreByte { rt: X::S0, offset: fp_flag_offset(flag) }]
        })
        .collect();
    let into_state: Vec<A64> = [(Cond::Mi, Flag::N), (Cond::Eq, Flag::Z), (Cond::Cs, Flag::C), (Cond::Vs, Flag::V)]
        .into_iter()
        .flat_map(|(cond, flag)| [A64::Cset { rd: X::S0, cond }, A64::StoreFlag { rt: X::S0, flag }])
        .collect();
    let copied =
        [A64::LoadWord { rt: X::S0, offset: FP_FLAGS_OFFSET }, A64::StoreWord { rt: X::S0, offset: FLAGS_OFFSET }];
    let count = |words: &[u32], word: A64| words.iter().filter(|&&w| w == word.encode()).count();

    let parked = A64::MrsNzcv { rt: X::S2 };
    let back = A64::MsrNzcv { rt: X::S2 };
    let gathered = [A64::LoadWord { rt: X::S0, offset: FP_FLAGS_OFFSET }, A64::lsl(X::S1, X::S0, 3)];

    // The compare: the guest's flags, which are the host's from a block's first word, parked
    // in the third scratch register; the host's compare, and its four flags a byte each; and
    // the guest's put back, here where the block ends. A compare with nought names no second
    // register.
    let (emitted, words) = block_at(&Run(vec![compare, bx_lr()]), 0x1000);
    let mut expected = vec![parked, fcmp];
    expected.extend(&into_fpscr);
    assert!(has(&words, &expected) && !emitted.asks);
    assert_eq!((count(&words, parked), count(&words, back)), (1, 1));
    assert!(!has(&words, &into_state) && !has(&words, &copied));
    let (_, words) = block_at(&Run(vec![Record { extra: 1 | 2, ..compare }, bx_lr()]), 0x1000);
    assert!(has(&words, &[A64::FloatCompareZero { size: Precision::Double, rn: v(16) }]));
    assert_eq!(count(&words, A64::LoadFloat { size: Precision::Double, rt: v(17), offset: d_offset(17) }), 0);

    // `vcmp; vmrs`: the vmrs has no word of its own, and the guest's flags are not put back.
    // The host's NZCV is the guest's from there, which the way back to the loop writes to the
    // state as it does wherever the block leaves for the loop.
    let (_, pair) = block_at(&Run(vec![compare, vmrs, bx_lr()]), 0x1000);
    assert!(has(&pair, &expected) && !pair.contains(&back.encode()));
    assert!(!has(&pair, &copied) && !has(&pair, &gathered));
    let (_, alone) = block_at(&Run(vec![compare, bx_lr()]), 0x1000);
    assert_eq!(pair.len() + 1, alone.len(), "one word fewer: the flags put back");
    // `vcmp; vmrs; bgt`: the branch reads the compare's flags.
    let bgt = Record { cond: 12, imm: 0x2000, ..record(Op::B) };
    let (emitted, words) = block_at(&Run(vec![compare, vmrs, bgt]), 0x1000);
    assert_eq!(emitted.records, 3);
    assert!(has(&words, &[A64::Cset { rd: X::S2, cond: Cond::Gt }]) && !has(&words, &gathered));

    // A vmrs that is not right after its compare gathers FPSCR's four bytes into the host's
    // NZCV, as they stand: after another record, which puts the guest's back first, or at the
    // head of a block.
    for run in [vec![vmrs, bx_lr()], vec![compare, record(Op::Nop), vmrs, bx_lr()]] {
        let (_, words) = block_at(&Run(run), 0x1000);
        assert!(has(&words, &gathered) && !has(&words, &copied));
    }
    let (_, words) = block_at(&Run(vec![compare, record(Op::Nop), vmrs, bx_lr()]), 0x1000);
    let mut put_back = expected.clone();
    put_back.push(back);
    assert!(has(&words, &put_back));
    // After a compare of core registers it is the same: the compare's flags are the guest's.
    let (_, words) = block_at(&Run(vec![cmp_r0_r1(), compare, bx_lr()]), 0x1000);
    assert!(has(&words, &put_back));
    let (_, words) = block_at(&Run(vec![cmp_r0_r1(), compare, vmrs, bx_lr()]), 0x1000);
    assert!(has(&words, &expected) && !words.contains(&back.encode()) && !has(&words, &gathered));
    // Under a condition the compare is inside the skip, and puts the flags back there: where
    // the skip is taken nothing was parked. The vmrs after it gathers FPSCR's.
    let (_, words) = block_at(&Run(vec![Record { cond: NE, ..compare }, vmrs, bx_lr()]), 0x1000);
    assert!(has(&words, &put_back) && has(&words, &gathered));
    // A refusal right after a compare puts the flags back where the block ends.
    let (emitted, words) = block_at(&Run(vec![compare, record(Op::Vmsr), vmrs]), 0x1000);
    assert_eq!((emitted.records, count(&words, back)), (1, 1));
}

#[test]
fn a_float_load_and_store_is_an_access_with_a_line_and_a_block_move_writes_back_last() {
    let is_float_access = |word: u32| word & 0x3F20_0C00 == 0x3C20_0800 && (word >> 5) & 31 == 2;
    let lines_are_the_accesses = |words: &[u32], lines: &[AccessLine]| {
        let at: Vec<u16> = (0..words.len()).filter(|&i| is_float_access(words[i])).map(|i| i as u16).collect();
        assert_eq!(lines.iter().map(|line| line.word).collect::<Vec<_>>(), at);
    };
    // `vldr d5, [r1, #16]` and `vstr s3, [r1, #-8]` after a record that writes r2.
    let wrote = Record { rd: 2, rn: 2, imm: 1, ..record(Op::Add) };
    let load = Record { rn: 1, imm: 16, ..double(Op::Vldr, 5, 1, 0) };
    let store = Record { rn: 1, imm: 8, flags: Flags::SUBTRACT, ..single(Op::Vstr, 3, 1, 0) };
    let (words, lines, homes) = block_and_lines(&Run(vec![wrote, load, store, bx_lr()]), 0x1000);
    let r1 = homes.home(guest(1));
    assert!(has(
        &words,
        &[
            A64::SumImm { op: Sum::Add, flags: SetFlags::No, rd: X::S0, rn: r1, imm12: 16, lsl12: false },
            A64::GuestFloat { load: true, size: Precision::Double, rt: v(16), addr: X::S0 },
            A64::StoreFloat { size: Precision::Double, rt: v(16), offset: d_offset(5) },
        ]
    ));
    assert!(has(
        &words,
        &[
            A64::SumImm { op: Sum::Sub, flags: SetFlags::No, rd: X::S0, rn: r1, imm12: 8, lsl12: false },
            A64::LoadFloat { size: Precision::Single, rt: v(17), offset: s_offset(3) },
            A64::GuestFloat { load: false, size: Precision::Single, rt: v(17), addr: X::S0 },
        ]
    ));
    lines_are_the_accesses(&words, &lines);
    assert_eq!(lines.len(), 2);
    // Each line says what its record began with: one record and then two before, and every
    // register in its home.
    assert_eq!(
        lines.iter().map(|l| (l.bytes, l.before, l.written)).collect::<Vec<_>>(),
        [(4, 1, 0x7FFF), (8, 2, 0x7FFF)]
    );
    // With the null page's switch on a guard goes in front of the float load, as of a core
    // register's: two words in front of it, a word behind the return with the load's line, and
    // none in front of the store.
    let (guarded, guarded_lines) = guarded_block_and_lines(&Run(vec![wrote, load, store, bx_lr()]), 0x1000, 0);
    let load_word = usize::from(guarded_lines[0].word);
    assert_eq!(guarded[load_word - 2], A64::lsr(X::S2, X::S0, 12).encode());
    assert_eq!((guarded.len(), guarded_lines.len()), (words.len() + 3, lines.len() + 1));
    let guard_line = guarded_lines.last().expect("the guard's line");
    assert_eq!((guard_line.bytes, guard_line.before), (lines[0].bytes, lines[0].before));

    // A literal is an address, with the slide, and the pc as a base the number read there.
    let literal = Record { imm: 0x4000, flags: Flags::ABSOLUTE, ..double(Op::Vldr, 5, 0xFF, 0) };
    let mut emitter = Emitter::new();
    emitter.block([literal, bx_lr()].into_iter(), 0x1000, 0x0010_0000, Turns::Asked);
    assert!(has(
        emitter.words(),
        &[
            A64::MovZ { rd: X::S0, imm16: 0x4000, half: Half::Low },
            A64::MovK { rd: X::S0, imm16: 0x0010, half: Half::High },
            A64::GuestFloat { load: true, size: Precision::Double, rt: v(16), addr: X::S0 },
        ]
    ));
    let from_pc = Record { rn: 15, imm: 8, ..double(Op::Vldr, 5, 15, 0) };
    let (_, words) = block_at(&Run(vec![from_pc, bx_lr()]), 0x1000);
    assert!(has(&words, &[A64::MovZ { rd: X::S0, imm16: 0x1008, half: Half::Low }]));

    // `vpush {d8-d10}`: three doubles from d8, from twenty-four below the base up, and the
    // base written back after the last of them. `vpop` the other way.
    let sp = 13;
    let push = Record {
        rn: sp,
        imm: 8,
        shift_amt: 3,
        flags: Flags::WRITEBACK | Flags::SUBTRACT,
        ..double(Op::Vstm, 0, sp, 0)
    };
    let pop = Record { rn: sp, imm: 8, shift_amt: 3, flags: Flags::WRITEBACK, ..double(Op::Vldm, 0, sp, 0) };
    for (rec, load, start, end) in [(push, false, -24i64, -24i64), (pop, true, 0, 24)] {
        let (words, lines, homes) = block_and_lines(&Run(vec![rec, bx_lr()]), 0x1000);
        let base = homes.home(guest(sp));
        let accesses: Vec<usize> = (0..words.len()).filter(|&i| is_float_access(words[i])).collect();
        assert_eq!(accesses.len(), 3);
        lines_are_the_accesses(&words, &lines);
        assert!(lines.iter().all(|line| (line.bytes, line.before, line.written) == (0, 0, 0x7FFF)));
        // Each register in a register of the cache's of its own, which the next does not take.
        for (i, &at) in accesses.iter().enumerate() {
            let rt = v(16 + i as u8);
            let access = A64::GuestFloat { load, size: Precision::Double, rt, addr: X::S0 };
            assert_eq!(words[at], access.encode());
            let register = d_offset(8 + i as u8);
            let beside = match load {
                true => A64::StoreFloat { size: Precision::Double, rt, offset: register },
                false => A64::LoadFloat { size: Precision::Double, rt, offset: register },
            };
            assert_eq!(words[if load { at + 1 } else { at - 1 }], beside.encode(), "d{}", 8 + i);
        }
        // The address begins at the lowest word, and the base is written after the last access.
        let op = if start < 0 { Sum::Sub } else { Sum::Add };
        let first = match start {
            0 => A64::mov(X::S0, base),
            by => A64::SumImm {
                op,
                flags: SetFlags::No,
                rd: X::S0,
                rn: base,
                imm12: by.unsigned_abs() as u16,
                lsl12: false,
            },
        };
        let first_at = words.iter().position(|&word| word == first.encode()).expect("the lowest address");
        assert!(first_at < accesses[0]);
        let op = if end < 0 { Sum::Sub } else { Sum::Add };
        let written = A64::SumImm { op, flags: SetFlags::No, rd: base, rn: base, imm12: 24, lsl12: false };
        let written_at = words.iter().rposition(|&word| word == written.encode()).expect("the write-back");
        assert!(written_at > accesses[2], "{rec:?}");
    }
    // The deprecated forms step one word further than they transfer.
    let fldmx = Record { extra: 1 | 2, ..pop };
    let (words, _, homes) = block_and_lines(&Run(vec![fldmx, bx_lr()]), 0x1000);
    let base = homes.home(guest(sp));
    assert!(has(
        &words,
        &[A64::SumImm { op: Sum::Add, flags: SetFlags::No, rd: base, rn: base, imm12: 28, lsl12: false }]
    ));
}

// ---- NEON

/// What a lane of a NEON record holds: `ios32::IrNeonKind`.
const INT: u8 = 0;
const SIGNED: u8 = 1;
const UNSIGNED: u8 = 2;
const FLOAT: u8 = 3;

/// A NEON record: `op d<rd>, d<rn>, d<rm>`, or of the Q registers those begin, with `extra` as
/// `ios32::neonExtra` makes it of whether it is of Q registers, the lanes' size and their kind.
fn neon(op: Op, rd: u8, rn: u8, rm: u8, quad: bool, size: u8, kind: u8) -> Record {
    Record { rd, rn, rm, extra: u8::from(quad) | (size << 1) | (kind << 3), ..record(op) }
}

/// The words a NEON operand is loaded with: a D register, a Q register the unscaled form
/// reaches, and one it does not.
fn vector_loaded(quad: bool, rt: V, number: u8) -> Vec<A64> {
    let offset = d_offset(number);
    match (quad, offset < 256) {
        (false, _) => vec![A64::LoadFloat { size: Precision::Double, rt, offset }],
        (true, true) => vec![A64::LoadQ { rt, offset }],
        (true, false) => {
            vec![A64::MovZ { rd: X::S2, imm16: offset as u16, half: Half::Low }, A64::LoadQAt { rt, offset: X::S2 }]
        }
    }
}

/// And stored with.
fn vector_stored(quad: bool, rt: V, number: u8) -> Vec<A64> {
    let offset = d_offset(number);
    match (quad, offset < 256) {
        (false, _) => vec![A64::StoreFloat { size: Precision::Double, rt, offset }],
        (true, true) => vec![A64::StoreQ { rt, offset }],
        (true, false) => {
            vec![A64::MovZ { rd: X::S2, imm16: offset as u16, half: Half::Low }, A64::StoreQAt { rt, offset: X::S2 }]
        }
    }
}

#[test]
fn each_neon_form_is_the_word_an_assembler_gives() {
    let (w2, w4, w5, w6) = (x(2), x(4), x(5), x(6));
    let (v0, v1, v2, v3) = (V::F0, V::F1, V::F2, V::F3);
    assert_eq!(V::ALL, [v0, v1, v2, v3]);
    let double = Precision::Double;
    let two = |op, rd, rn, rm| A64::Vector { op, rd, rn, rm };
    let int = |op, lanes, rd| A64::VectorInt { op, lanes, rd, rn: v0, rm: v1 };
    let one = |op, rn| A64::VectorOne { op, rd: v0, rn };
    let sign = |op, lanes, rn| A64::VectorSign { op, lanes, rd: v0, rn };
    let lane = |lanes, rd, index| A64::DupLane { lanes, rd, rn: rd, index };
    let field = |kind, rd, immr, imms| A64::Bitfield { kind, rd, rn: rd, immr, imms };
    let permute = |op, lanes, quad| A64::Permute { op, lanes, quad, rd: v2, rn: v0, rm: v1 };
    let widen = |op, lanes, rd| A64::Widen { op, lanes, rd, rn: v0, rm: v1 };
    let narrow = |op, lanes| A64::Narrow { op, lanes, rd: v0, rn: v0 };
    let shrn = |op, round, lanes, shift| A64::NarrowShift { op, round, lanes, shift, rd: v0, rn: v0 };
    let shr = |signed, round, lanes, shift| A64::ShiftRight { signed, round, lanes, shift, rd: v0, rn: v0 };
    let cases: [(A64, u32, &str); 122] = [
        (A64::LoadQ { rt: v0, offset: 136 }, 0x3CC8_8000, "ldur q0, [x0, #136]"),
        (A64::LoadQ { rt: v1, offset: 248 }, 0x3CCF_8001, "ldur q1, [x0, #248]"),
        (A64::StoreQ { rt: v2, offset: 152 }, 0x3C89_8002, "stur q2, [x0, #152]"),
        (A64::LoadQAt { rt: v0, offset: w4 }, 0x3CE4_6800, "ldr q0, [x0, x4]"),
        (A64::StoreQAt { rt: v3, offset: w4 }, 0x3CA4_6803, "str q3, [x0, x4]"),
        (A64::MovZ { rd: w4, imm16: 384, half: Half::Low }, 0x5280_3004, "movz w4, #384"),
        (A64::LoadFloat { size: double, rt: v3, offset: 384 }, 0xFD40_C003, "ldr d3, [x0, #384]"),
        (A64::GuestFloat { load: true, size: double, rt: v3, addr: w2 }, 0xFC62_4843, "ldr d3, [x2, w2, uxtw]"),
        (A64::GuestFloat { load: false, size: double, rt: v3, addr: w2 }, 0xFC22_4843, "str d3, [x2, w2, uxtw]"),
        (two(VectorTwo::Fadd, v0, v0, v1), 0x4E21_D400, "fadd v0.4s, v0.4s, v1.4s"),
        (two(VectorTwo::Fsub, v0, v2, v0), 0x4EA0_D440, "fsub v0.4s, v2.4s, v0.4s"),
        (two(VectorTwo::Fmul, v0, v0, v1), 0x6E21_DC00, "fmul v0.4s, v0.4s, v1.4s"),
        (two(VectorTwo::Fcmgt, v2, v0, v1), 0x6EA1_E402, "fcmgt v2.4s, v0.4s, v1.4s"),
        (two(VectorTwo::Fcmgt, v2, v1, v0), 0x6EA0_E422, "fcmgt v2.4s, v1.4s, v0.4s"),
        (two(VectorTwo::Fmax, v2, v0, v1), 0x4E21_F402, "fmax v2.4s, v0.4s, v1.4s"),
        (two(VectorTwo::Fmin, v2, v0, v1), 0x4EA1_F402, "fmin v2.4s, v0.4s, v1.4s"),
        (two(VectorTwo::Bsl, v2, v0, v1), 0x6E61_1C02, "bsl v2.16b, v0.16b, v1.16b"),
        (two(VectorTwo::Fmla, v2, v1, v0), 0x4E20_CC22, "fmla v2.4s, v1.4s, v0.4s"),
        (two(VectorTwo::Fmls, v2, v1, v0), 0x4EA0_CC22, "fmls v2.4s, v1.4s, v0.4s"),
        (two(VectorTwo::And, v0, v0, v1), 0x4E21_1C00, "and v0.16b, v0.16b, v1.16b"),
        (two(VectorTwo::Orr, v0, v0, v1), 0x4EA1_1C00, "orr v0.16b, v0.16b, v1.16b"),
        (two(VectorTwo::Eor, v0, v0, v1), 0x6E21_1C00, "eor v0.16b, v0.16b, v1.16b"),
        (two(VectorTwo::Bic, v0, v0, v1), 0x4E61_1C00, "bic v0.16b, v0.16b, v1.16b"),
        (int(VectorInt::Add, Lanes::B, v0), 0x4E21_8400, "add v0.16b, v0.16b, v1.16b"),
        (int(VectorInt::Add, Lanes::H, v0), 0x4E61_8400, "add v0.8h, v0.8h, v1.8h"),
        (int(VectorInt::Add, Lanes::S, v0), 0x4EA1_8400, "add v0.4s, v0.4s, v1.4s"),
        (int(VectorInt::Add, Lanes::D, v0), 0x4EE1_8400, "add v0.2d, v0.2d, v1.2d"),
        (int(VectorInt::Sub, Lanes::B, v0), 0x6E21_8400, "sub v0.16b, v0.16b, v1.16b"),
        (int(VectorInt::Sub, Lanes::D, v0), 0x6EE1_8400, "sub v0.2d, v0.2d, v1.2d"),
        (int(VectorInt::Mul, Lanes::B, v0), 0x4E21_9C00, "mul v0.16b, v0.16b, v1.16b"),
        (int(VectorInt::Mul, Lanes::H, v0), 0x4E61_9C00, "mul v0.8h, v0.8h, v1.8h"),
        (int(VectorInt::Mul, Lanes::S, v0), 0x4EA1_9C00, "mul v0.4s, v0.4s, v1.4s"),
        (int(VectorInt::Mla, Lanes::B, v2), 0x4E21_9402, "mla v2.16b, v0.16b, v1.16b"),
        (int(VectorInt::Mla, Lanes::S, v2), 0x4EA1_9402, "mla v2.4s, v0.4s, v1.4s"),
        (int(VectorInt::Mls, Lanes::H, v2), 0x6E61_9402, "mls v2.8h, v0.8h, v1.8h"),
        (int(VectorInt::Mls, Lanes::S, v2), 0x6EA1_9402, "mls v2.4s, v0.4s, v1.4s"),
        (one(VectorOne::Fneg, v0), 0x6EA0_F800, "fneg v0.4s, v0.4s"),
        (one(VectorOne::Fabs, v1), 0x4EA0_F820, "fabs v0.4s, v1.4s"),
        (one(VectorOne::Fcvtzs, v0), 0x4EA1_B800, "fcvtzs v0.4s, v0.4s"),
        (one(VectorOne::Fcvtzu, v0), 0x6EA1_B800, "fcvtzu v0.4s, v0.4s"),
        (one(VectorOne::Scvtf, v0), 0x4E21_D800, "scvtf v0.4s, v0.4s"),
        (one(VectorOne::Ucvtf, v1), 0x6E21_D820, "ucvtf v0.4s, v1.4s"),
        (sign(VectorSign::Neg, Lanes::B, v0), 0x6E20_B800, "neg v0.16b, v0.16b"),
        (sign(VectorSign::Neg, Lanes::D, v1), 0x6EE0_B820, "neg v0.2d, v1.2d"),
        (sign(VectorSign::Abs, Lanes::H, v0), 0x4E60_B800, "abs v0.8h, v0.8h"),
        (sign(VectorSign::Abs, Lanes::S, v0), 0x4EA0_B800, "abs v0.4s, v0.4s"),
        (A64::Dup { lanes: Lanes::B, rd: v0, rn: w2 }, 0x4E01_0C40, "dup v0.16b, w2"),
        (A64::Dup { lanes: Lanes::H, rd: v0, rn: w5 }, 0x4E02_0CA0, "dup v0.8h, w5"),
        (A64::Dup { lanes: Lanes::S, rd: v0, rn: w2 }, 0x4E04_0C40, "dup v0.4s, w2"),
        (A64::Dup { lanes: Lanes::D, rd: v0, rn: w6 }, 0x4E08_0CC0, "dup v0.2d, x6"),
        (lane(Lanes::B, v1, 7), 0x4E0F_0421, "dup v1.16b, v1.b[7]"),
        (lane(Lanes::H, v1, 3), 0x4E0E_0421, "dup v1.8h, v1.h[3]"),
        (lane(Lanes::S, v1, 1), 0x4E0C_0421, "dup v1.4s, v1.s[1]"),
        (lane(Lanes::D, v0, 0), 0x4E08_0400, "dup v0.2d, v0.d[0]"),
        (lane(Lanes::S, v0, 0), 0x4E04_0400, "dup v0.4s, v0.s[0]"),
        (A64::StoreHalf { rt: w2, offset: 138 }, 0x7901_1402, "strh w2, [x0, #138]"),
        (A64::StoreHalf { rt: w5, offset: 390 }, 0x7903_0C05, "strh w5, [x0, #390]"),
        (A64::StoreByte { rt: w5, offset: 391 }, 0x3906_1C05, "strb w5, [x0, #391]"),
        (A64::LoadWord { rt: w5, offset: 140 }, 0xB940_8C05, "ldr w5, [x0, #140]"),
        // A lane narrower than a word, out of the word of the state it is in.
        (field(Field::Unsigned, w5, 8, 15), 0x5308_3CA5, "ubfx w5, w5, #8, #8"),
        (field(Field::Signed, w5, 24, 31), 0x1318_7CA5, "sbfx w5, w5, #24, #8"),
        (field(Field::Signed, w6, 16, 31), 0x1310_7CC6, "sbfx w6, w6, #16, #16"),
        (field(Field::Unsigned, w6, 0, 15), 0x5300_3CC6, "ubfx w6, w6, #0, #16"),
        (field(Field::Signed, w6, 8, 15), 0x1308_3CC6, "sbfx w6, w6, #8, #8"),
        // Unit 7j's: the rounding halving adds, the permutes, the reversals, the widening and
        // narrowing forms and the rounding shifts, each word an assembler's.
        (int(VectorInt::Urhadd, Lanes::B, v0), 0x6E21_1400, "urhadd v0.16b, v0.16b, v1.16b"),
        (int(VectorInt::Urhadd, Lanes::H, v0), 0x6E61_1400, "urhadd v0.8h, v0.8h, v1.8h"),
        (int(VectorInt::Srhadd, Lanes::S, v0), 0x4EA1_1400, "srhadd v0.4s, v0.4s, v1.4s"),
        (permute(Permute::Uzp1, Lanes::B, false), 0x0E01_1802, "uzp1 v2.8b, v0.8b, v1.8b"),
        (permute(Permute::Uzp2, Lanes::B, true), 0x4E01_5802, "uzp2 v2.16b, v0.16b, v1.16b"),
        (permute(Permute::Zip1, Lanes::H, false), 0x0E41_3802, "zip1 v2.4h, v0.4h, v1.4h"),
        (permute(Permute::Zip2, Lanes::H, true), 0x4E41_7802, "zip2 v2.8h, v0.8h, v1.8h"),
        (permute(Permute::Trn1, Lanes::S, false), 0x0E81_2802, "trn1 v2.2s, v0.2s, v1.2s"),
        (permute(Permute::Trn2, Lanes::S, true), 0x4E81_6802, "trn2 v2.4s, v0.4s, v1.4s"),
        (permute(Permute::Zip1, Lanes::D, true), 0x4EC1_3802, "zip1 v2.2d, v0.2d, v1.2d"),
        (permute(Permute::Uzp2, Lanes::S, false), 0x0E81_5802, "uzp2 v2.2s, v0.2s, v1.2s"),
        (A64::Reverse { op: Reverse::In64, lanes: Lanes::B, rd: v0, rn: v0 }, 0x4E20_0800, "rev64 v0.16b, v0.16b"),
        (A64::Reverse { op: Reverse::In64, lanes: Lanes::S, rd: v0, rn: v0 }, 0x4EA0_0800, "rev64 v0.4s, v0.4s"),
        (A64::Reverse { op: Reverse::In32, lanes: Lanes::H, rd: v0, rn: v0 }, 0x6E60_0800, "rev32 v0.8h, v0.8h"),
        (A64::Reverse { op: Reverse::In16, lanes: Lanes::B, rd: v0, rn: v0 }, 0x4E20_1800, "rev16 v0.16b, v0.16b"),
        (widen(Widen::Uaddl, Lanes::B, v0), 0x2E21_0000, "uaddl v0.8h, v0.8b, v1.8b"),
        (widen(Widen::Saddl, Lanes::H, v0), 0x0E61_0000, "saddl v0.4s, v0.4h, v1.4h"),
        (widen(Widen::Uaddw, Lanes::S, v0), 0x2EA1_1000, "uaddw v0.2d, v0.2d, v1.2s"),
        (widen(Widen::Saddw, Lanes::B, v0), 0x0E21_1000, "saddw v0.8h, v0.8h, v1.8b"),
        (widen(Widen::Umull, Lanes::H, v0), 0x2E61_C000, "umull v0.4s, v0.4h, v1.4h"),
        (widen(Widen::Smull, Lanes::B, v0), 0x0E21_C000, "smull v0.8h, v0.8b, v1.8b"),
        (widen(Widen::Umlal, Lanes::S, v2), 0x2EA1_8002, "umlal v2.2d, v0.2s, v1.2s"),
        (widen(Widen::Smlal, Lanes::H, v2), 0x0E61_8002, "smlal v2.4s, v0.4h, v1.4h"),
        (widen(Widen::Umlsl, Lanes::B, v2), 0x2E21_A002, "umlsl v2.8h, v0.8b, v1.8b"),
        (widen(Widen::Smlsl, Lanes::H, v2), 0x0E61_A002, "smlsl v2.4s, v0.4h, v1.4h"),
        (narrow(Narrow::Xtn, Lanes::B), 0x0E21_2800, "xtn v0.8b, v0.8h"),
        (narrow(Narrow::Sqxtn, Lanes::H), 0x0E61_4800, "sqxtn v0.4h, v0.4s"),
        (narrow(Narrow::Uqxtn, Lanes::S), 0x2EA1_4800, "uqxtn v0.2s, v0.2d"),
        (narrow(Narrow::Sqxtun, Lanes::B), 0x2E21_2800, "sqxtun v0.8b, v0.8h"),
        (shrn(NarrowShift::Shrn, true, Lanes::B, 2), 0x0F0E_8C00, "rshrn v0.8b, v0.8h, #2"),
        (shrn(NarrowShift::Shrn, false, Lanes::B, 2), 0x0F0E_8400, "shrn v0.8b, v0.8h, #2"),
        (shrn(NarrowShift::Sqshrn, true, Lanes::H, 13), 0x0F13_9C00, "sqrshrn v0.4h, v0.4s, #13"),
        (shrn(NarrowShift::Uqshrn, true, Lanes::S, 32), 0x2F20_9C00, "uqrshrn v0.2s, v0.2d, #32"),
        (shrn(NarrowShift::Sqshrun, true, Lanes::B, 8), 0x2F08_8C00, "sqrshrun v0.8b, v0.8h, #8"),
        (shrn(NarrowShift::Sqshrn, false, Lanes::H, 1), 0x0F1F_9400, "sqshrn v0.4h, v0.4s, #1"),
        (shr(true, true, Lanes::H, 6), 0x4F1A_2400, "srshr v0.8h, v0.8h, #6"),
        (shr(false, true, Lanes::H, 2), 0x6F1E_2400, "urshr v0.8h, v0.8h, #2"),
        (shr(false, true, Lanes::B, 8), 0x6F08_2400, "urshr v0.16b, v0.16b, #8"),
        (shr(true, true, Lanes::D, 64), 0x4F40_2400, "srshr v0.2d, v0.2d, #64"),
        (shr(true, false, Lanes::S, 31), 0x4F21_0400, "sshr v0.4s, v0.4s, #31"),
        (shr(false, false, Lanes::H, 2), 0x6F1E_0400, "ushr v0.8h, v0.8h, #2"),
        // The float cache's: a lane into a lane, a core register into a lane and a lane into
        // one, the bits of a core register as a float and back, and a double put together.
        (
            A64::InsLane { lanes: Lanes::S, rd: v(17), index: 0, rn: v(24), from: 0 },
            0x6E04_0711,
            "mov v17.s[0], v24.s[0]",
        ),
        (A64::InsLane { lanes: Lanes::S, rd: v(16), index: 1, rn: v3, from: 0 }, 0x6E0C_0470, "mov v16.s[1], v3.s[0]"),
        (A64::InsLane { lanes: Lanes::D, rd: v(16), index: 1, rn: v2, from: 0 }, 0x6E18_0450, "mov v16.d[1], v2.d[0]"),
        (A64::InsCore { lanes: Lanes::S, rd: v(16), index: 1, rn: X::S0 }, 0x4E0C_1C70, "mov v16.s[1], w3"),
        (A64::InsCore { lanes: Lanes::D, rd: v(5), index: 1, rn: x(7) }, 0x4E18_1CE5, "mov v5.d[1], x7"),
        (A64::Umov { lanes: Lanes::S, rd: x(7), rn: v(16), index: 1 }, 0x0E0C_3E07, "umov w7, v16.s[1]"),
        (A64::Umov { lanes: Lanes::S, rd: w6, rn: v(16), index: 0 }, 0x0E04_3E06, "umov w6, v16.s[0]"),
        (A64::Umov { lanes: Lanes::H, rd: x(7), rn: v(16), index: 3 }, 0x0E0E_3E07, "umov w7, v16.h[3]"),
        (A64::Umov { lanes: Lanes::D, rd: x(7), rn: v(16), index: 1 }, 0x4E18_3E07, "umov x7, v16.d[1]"),
        (A64::FmovFromCore { size: Precision::Single, rd: v(16), rn: w6 }, 0x1E27_00D0, "fmov s16, w6"),
        (A64::FmovFromCore { size: double, rd: v(16), rn: w6 }, 0x9E67_00D0, "fmov d16, x6"),
        (A64::FmovFromCore { size: Precision::Single, rd: v(16), rn: X::ZR }, 0x1E27_03F0, "fmov s16, wzr"),
        (A64::FmovToCore { size: Precision::Single, rd: w6, rn: v(16) }, 0x1E26_0206, "fmov w6, s16"),
        (A64::FmovToCore { size: double, rd: w6, rn: v(16) }, 0x9E66_0206, "fmov x6, d16"),
        (
            A64::Permute { op: Permute::Zip1, lanes: Lanes::S, quad: false, rd: v(18), rn: v(16), rm: v(17) },
            0x0E91_3A12,
            "zip1 v18.2s, v16.2s, v17.2s",
        ),
        (
            A64::Permute { op: Permute::Zip1, lanes: Lanes::D, quad: true, rd: v(18), rn: v(16), rm: v(17) },
            0x4ED1_3A12,
            "zip1 v18.2d, v16.2d, v17.2d",
        ),
        (A64::DupLane { lanes: Lanes::S, rd: v(18), rn: v(16), index: 1 }, 0x4E0C_0612, "dup v18.4s, v16.s[1]"),
    ];
    for (form, word, text) in cases {
        assert_eq!(form.encode(), word, "{text}: {form:?}");
    }
}

#[test]
fn neon_arithmetic_on_singles_is_the_hosts_instructions_in_the_interpreters_order() {
    // rn, rm and what rd held, each in a register of the float cache's in that order, and
    // the result in the next, `t`: each as `singles` has it. On D registers, and on Q
    // registers the unscaled load reaches (d0, d4) and one it does not (d18).
    let (n, m, d, t) = (v(16), v(17), v(18), v(19));
    let two = |op, rd, rn, rm| A64::Vector { op, rd, rn, rm };
    let copy = |from| A64::Vector { op: VectorTwo::Orr, rd: t, rn: from, rm: from };
    let cases: [(Op, Vec<A64>, V); 9] = [
        (Op::VnAdd, vec![two(VectorTwo::Fadd, d, n, m)], d),
        (Op::VnSub, vec![two(VectorTwo::Fsub, d, n, m)], d),
        (Op::VnMul, vec![two(VectorTwo::Fmul, d, n, m)], d),
        // ARM's FPMax and FPMin, the host's own, where the answers are the iPhone's (they are
        // unless a probe says otherwise).
        (Op::VnMax, vec![two(VectorTwo::Fmax, d, n, m)], d),
        (Op::VnMin, vec![two(VectorTwo::Fmin, d, n, m)], d),
        // The product rounded, and then the sum with the accumulator first.
        (Op::VnMla, vec![two(VectorTwo::Fmul, t, n, m), two(VectorTwo::Fadd, t, d, t)], t),
        (Op::VnMls, vec![two(VectorTwo::Fmul, t, n, m), two(VectorTwo::Fsub, t, d, t)], t),
        // Rounded once, the second factor first, onto a copy of the accumulator.
        (Op::VnFma, vec![copy(d), two(VectorTwo::Fmla, t, m, n)], t),
        (Op::VnFms, vec![copy(d), two(VectorTwo::Fmls, t, m, n)], t),
    ];
    for quad in [false, true] {
        for (op, host, result) in &cases {
            let rec = neon(*op, 4, 0, 18, quad, 2, FLOAT);
            let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
            assert_eq!((emitted.records, emitted.declined, emitted.asks), (2, None, false), "{op:?}");
            let accumulates = matches!(op, Op::VnMla | Op::VnMls | Op::VnFma | Op::VnFms);
            let mut expected = vector_loaded(quad, n, 0);
            expected.extend(vector_loaded(quad, m, 18));
            if accumulates {
                expected.extend(vector_loaded(quad, d, 4));
            }
            expected.extend(host.iter().copied());
            expected.extend(vector_stored(quad, *result, 4));
            assert!(has(&words, &expected), "{op:?}, quad {quad}");
            // Nothing of it is a guest register's: the words that load and store those are the
            // loop's entry's and the way back's, as of every block.
            assert_eq!((emitted.loads, emitted.stores), (8, 8), "{op:?}");
        }
    }
    // The three mistakes: a sum of singles made as a sum of words, an accumulate rounded once,
    // and a maximum that answers its first operand for a NaN.
    let mutated =
        |op, mutation| mutated_block_at(&Run(vec![neon(op, 5, 2, 9, false, 2, FLOAT), bx_lr()]), 0x1000, mutation).1;
    assert!(has(
        &mutated(Op::VnAdd, Mutation::VnLaneKind),
        &[A64::VectorInt { op: VectorInt::Add, lanes: Lanes::S, rd: d, rn: n, rm: m }]
    ));
    assert!(has(&mutated(Op::VnMla, Mutation::VnMlaFused), &[copy(d), two(VectorTwo::Fmla, t, n, m)]));
    assert!(has(
        &mutated(Op::VnMax, Mutation::VnMaxNan),
        &[two(VectorTwo::Fcmgt, d, m, n), two(VectorTwo::Bsl, d, m, n)]
    ));
    // By one lane: the D register that holds it, and that lane in every lane of a register of
    // the record's.
    let whole = neon(Op::VnMul, 4, 0, 9, true, 2, FLOAT);
    let by_lane = Record { imm: 1, extra: whole.extra | 0x20, ..whole };
    let (emitted, words) = block_at(&Run(vec![by_lane, bx_lr()]), 0x1000);
    assert_eq!(emitted.declined, None);
    assert!(has(
        &words,
        &[
            A64::LoadQ { rt: n, offset: d_offset(0) },
            A64::LoadFloat { size: Precision::Double, rt: m, offset: d_offset(9) },
            A64::DupLane { lanes: Lanes::S, rd: d, rn: m, index: 1 },
            two(VectorTwo::Fmul, t, n, d),
            A64::StoreQ { rt: t, offset: d_offset(4) },
        ]
    ));
}

#[test]
fn the_rest_of_neon_a_phone_game_walked_is_the_hosts_instructions_in_the_interpreters_order() {
    let (a, b, made) = (V::F0, V::F1, V::F2);
    let double = Precision::Double;
    let words_of = |rec: Record| {
        let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        let op = rec.op;
        assert_eq!(emitted.declined, None, "{op}");
        words
    };
    let refused = |rec: Record| block_at(&Run(vec![rec, bx_lr()]), 0x1000).0.declined;
    // A rounding halving add with the lanes' sign; none of singles or by one lane.
    let rhadd = neon(Op::VnRhadd, 5, 2, 9, true, 0, UNSIGNED);
    assert!(has(&words_of(rhadd), &[A64::VectorInt { op: VectorInt::Urhadd, lanes: Lanes::B, rd: a, rn: a, rm: b }]));
    let signed = neon(Op::VnRhadd, 5, 2, 9, false, 1, SIGNED);
    assert!(has(&words_of(signed), &[A64::VectorInt { op: VectorInt::Srhadd, lanes: Lanes::H, rd: a, rn: a, rm: b }]));
    assert_eq!(refused(neon(Op::VnRhadd, 5, 2, 9, false, 2, FLOAT)), Some((Op::VnRhadd as u16, Refused::Vector)));
    // A permute reads both registers and writes the first and then the second, on a D register's
    // lanes or a Q register's.
    let zip = neon(Op::VnZip, 4, 4, 6, false, 0, INT);
    assert!(has(
        &words_of(zip),
        &[
            A64::LoadFloat { size: double, rt: a, offset: d_offset(4) },
            A64::LoadFloat { size: double, rt: b, offset: d_offset(6) },
            A64::Permute { op: Permute::Zip1, lanes: Lanes::B, quad: false, rd: made, rn: a, rm: b },
            A64::StoreFloat { size: double, rt: made, offset: d_offset(4) },
            A64::Permute { op: Permute::Zip2, lanes: Lanes::B, quad: false, rd: made, rn: a, rm: b },
            A64::StoreFloat { size: double, rt: made, offset: d_offset(6) },
        ]
    ));
    let uzp = neon(Op::VnUzp, 8, 8, 18, true, 2, INT);
    assert!(has(
        &words_of(uzp),
        &[A64::Permute { op: Permute::Uzp2, lanes: Lanes::S, quad: true, rd: made, rn: a, rm: b }]
    ));
    // One lane of sixty-four bits a D register has, and a transpose of registers that overlap,
    // are the interpreter's, a lane at a time.
    assert_eq!(refused(neon(Op::VnZip, 4, 4, 6, false, 3, INT)), Some((Op::VnZip as u16, Refused::Vector)));
    assert_eq!(refused(neon(Op::VnTrn, 4, 4, 5, true, 1, INT)), Some((Op::VnTrn as u16, Refused::Vector)));
    // A reversal of words in each sixty-four bits; of a container one lane wide, a move.
    let rev = Record { extra: 1 | (2 << 1) | (3 << 5), ..neon(Op::VnRev, 8, 0, 18, true, 2, INT) };
    assert!(has(&words_of(rev), &[A64::Reverse { op: Reverse::In64, lanes: Lanes::S, rd: a, rn: a }]));
    let same = Record { extra: 0, ..neon(Op::VnRev, 5, 0, 17, false, 0, INT) };
    assert!(has(
        &words_of(same),
        &[
            A64::LoadFloat { size: double, rt: a, offset: d_offset(17) },
            A64::StoreFloat { size: double, rt: a, offset: d_offset(5) },
        ]
    ));
    // The widening forms of the low halves, with the lanes' sign; a multiply by one lane spread.
    let addl = neon(Op::VnAddl, 4, 2, 3, false, 0, UNSIGNED);
    assert!(has(&words_of(addl), &[A64::Widen { op: Widen::Uaddl, lanes: Lanes::B, rd: a, rn: a, rm: b }]));
    let mull = Record { extra: (1 << 1) | (SIGNED << 3) | (1 << 5), imm: 3, ..neon(Op::VnMlsl, 8, 2, 7, false, 1, 0) };
    assert!(has(
        &words_of(mull),
        &[
            A64::DupLane { lanes: Lanes::H, rd: b, rn: b, index: 3 },
            A64::LoadQ { rt: made, offset: d_offset(8) },
            A64::Widen { op: Widen::Smlsl, lanes: Lanes::H, rd: made, rn: a, rm: b },
        ]
    ));
    // A rounding narrow by an amount the one instruction has, by none, and past the narrow lane.
    let rshrn = Record { imm: 2, ..neon(Op::VnRshrn, 5, 0, 4, false, 0, INT) };
    assert!(has(
        &words_of(rshrn),
        &[A64::NarrowShift { op: NarrowShift::Shrn, round: true, lanes: Lanes::B, shift: 2, rd: a, rn: a }]
    ));
    let far = Record { imm: 12, ..rshrn };
    assert!(has(
        &words_of(far),
        &[
            A64::ShiftRight { signed: false, round: true, lanes: Lanes::H, shift: 12, rd: a, rn: a },
            A64::Narrow { op: Narrow::Xtn, lanes: Lanes::B, rd: a, rn: a },
        ]
    ));
    let qmovun = Record { imm: 2, ..neon(Op::VnQmovn, 5, 0, 4, false, 1, INT) };
    assert!(has(&words_of(qmovun), &[A64::Narrow { op: Narrow::Sqxtun, lanes: Lanes::H, rd: a, rn: a }]));
    let qrshrn = Record { imm: 13, shift_amt: 0, ..neon(Op::VnQrshrn, 5, 0, 4, false, 1, INT) };
    assert!(has(
        &words_of(qrshrn),
        &[A64::NarrowShift { op: NarrowShift::Sqshrn, round: true, lanes: Lanes::H, shift: 13, rd: a, rn: a }]
    ));
    let rshr = Record { imm: 6, ..neon(Op::VnRshr, 8, 0, 18, true, 1, SIGNED) };
    assert!(has(
        &words_of(rshr),
        &[A64::ShiftRight { signed: true, round: true, lanes: Lanes::H, shift: 6, rd: a, rn: a }]
    ));
    // Structures of two: each pass's two accesses before its two registers, a member to each.
    let ld2 =
        Record { rm: 0xFF, rs: 2, imm: 8, shift_type: 2, shift_amt: 4, ..neon(Op::VnLdn, 0, 1, 0, false, 2, INT) };
    let words = words_of(ld2);
    let uzp1 = |rd| A64::Permute { op: Permute::Uzp1, lanes: Lanes::S, quad: false, rd, rn: a, rm: b };
    let uzp2 = |rd| A64::Permute { op: Permute::Uzp2, lanes: Lanes::S, quad: false, rd, rn: a, rm: b };
    assert!(has(
        &words,
        &[
            A64::GuestFloat { load: true, size: double, rt: b, addr: X::S0 },
            uzp1(made),
            A64::StoreFloat { size: double, rt: made, offset: d_offset(9) },
            uzp2(made),
            A64::StoreFloat { size: double, rt: made, offset: d_offset(11) },
        ]
    ));
    assert_eq!(refused(Record { shift_type: 3, shift_amt: 3, ..ld2 }), Some((Op::VnLdn as u16, Refused::Vector)));
}

#[test]
fn neon_on_integer_lanes_is_taken_where_it_is_one_host_instruction() {
    // rn and rm, and what rd held where it accumulates, then the result: an accumulation onto
    // a copy of the accumulator.
    let (n, m, d, t) = (v(16), v(17), v(18), v(19));
    for (size, lanes) in [(0, Lanes::B), (1, Lanes::H), (2, Lanes::S), (3, Lanes::D)] {
        for kind in [INT, SIGNED, UNSIGNED] {
            for (op, host, result) in [
                (Op::VnAdd, VectorInt::Add, d),
                (Op::VnSub, VectorInt::Sub, d),
                (Op::VnMul, VectorInt::Mul, d),
                (Op::VnMla, VectorInt::Mla, t),
                (Op::VnMls, VectorInt::Mls, t),
            ] {
                let rec = neon(op, 5, 2, 9, false, size, kind);
                let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
                // The host has no product of sixty-four-bit lanes.
                if lanes == Lanes::D && host != VectorInt::Add && host != VectorInt::Sub {
                    assert_eq!((emitted.records, emitted.declined), (0, Some((rec.op, Refused::Vector))), "{op:?}");
                    continue;
                }
                assert_eq!(emitted.declined, None, "{op:?} of {lanes:?}");
                assert!(has(
                    &words,
                    &[
                        A64::VectorInt { op: host, lanes, rd: result, rn: n, rm: m },
                        A64::StoreFloat { size: Precision::Double, rt: result, offset: d_offset(5) },
                    ]
                ));
                if result == t {
                    assert!(has(&words, &[A64::Vector { op: VectorTwo::Orr, rd: t, rn: d, rm: d }]), "{op:?}");
                }
            }
            // A minimum and a maximum are by how a lane is read, and the fused pair has no
            // integer encoding: the interpreter's.
            for op in [Op::VnMin, Op::VnMax, Op::VnFma, Op::VnFms] {
                let rec = neon(op, 5, 2, 9, false, size, kind);
                let (emitted, _) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
                assert_eq!(emitted.declined, Some((rec.op, Refused::Vector)), "{op:?}");
            }
            for (op, host) in [(Op::VnNeg, VectorSign::Neg), (Op::VnAbs, VectorSign::Abs)] {
                let rec = neon(op, 5, 0, 9, true, size, kind);
                let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
                assert_eq!(emitted.declined, None);
                assert!(has(
                    &words,
                    &[
                        A64::LoadQ { rt: n, offset: d_offset(9) },
                        A64::VectorSign { op: host, lanes, rd: m, rn: n },
                        A64::StoreQ { rt: m, offset: d_offset(5) },
                    ]
                ));
            }
        }
    }
    // Float lanes that are not singles are no lanes at all; a Q operand named by the last D
    // register has no second half; and a lane past the end of a D register is no lane.
    let whole = neon(Op::VnMul, 5, 2, 9, false, 2, FLOAT);
    for rec in [
        neon(Op::VnAdd, 5, 2, 9, false, 1, FLOAT),
        neon(Op::VnNeg, 5, 0, 9, false, 3, FLOAT),
        neon(Op::VnAdd, 4, 31, 8, true, 2, FLOAT),
        neon(Op::VnAdd, 4, 0, 31, true, 2, FLOAT),
        neon(Op::VnAdd, 31, 0, 8, true, 2, FLOAT),
        neon(Op::VnMov, 31, 0, 8, true, 2, INT),
        neon(Op::VnAnd, 4, 31, 8, true, 0, INT),
        Record { imm: 2, extra: whole.extra | 0x20, ..whole },
    ] {
        let run = Run(vec![Record { rd: 1, rn: 1, imm: 1, ..record(Op::Add) }, rec, bx_lr()]);
        let (emitted, words) = block_at(&run, 0x1000);
        let (alone, alone_words) = block_at(&Run(vec![run.0[0]]), 0x1000);
        assert_eq!((emitted.records, emitted.declined), (1, Some((rec.op, Refused::Vector))), "{rec:?}");
        // The block is the add's alone, falling into the record refused.
        assert_eq!(
            (emitted.loads, emitted.stores, words.len()),
            (alone.loads, alone.stores, falling(&alone_words).len())
        );
    }
    // A D operand named by the last register is whole.
    let (emitted, _) = block_at(&Run(vec![neon(Op::VnAdd, 31, 31, 31, false, 2, FLOAT), bx_lr()]), 0x1000);
    assert_eq!(emitted.declined, None);
}

#[test]
fn the_bits_the_sign_and_the_conversions_of_neon_read_and_write_the_state() {
    let (n, m, t) = (v(16), v(17), v(18));
    for quad in [false, true] {
        for (op, host) in [
            (Op::VnAnd, VectorTwo::And),
            (Op::VnOrr, VectorTwo::Orr),
            (Op::VnEor, VectorTwo::Eor),
            (Op::VnBic, VectorTwo::Bic),
        ] {
            // Whatever the lanes are said to be.
            for (size, kind) in [(0, INT), (2, FLOAT), (3, UNSIGNED)] {
                let (emitted, words) = block_at(&Run(vec![neon(op, 4, 0, 18, quad, size, kind), bx_lr()]), 0x1000);
                assert_eq!(emitted.declined, None);
                let mut expected = vector_loaded(quad, n, 0);
                expected.extend(vector_loaded(quad, m, 18));
                expected.push(A64::Vector { op: host, rd: t, rn: n, rm: m });
                expected.extend(vector_stored(quad, t, 4));
                assert!(has(&words, &expected), "{op:?}");
            }
        }
        // The move reads rm alone, whatever rn names, into the register that is the
        // destination's from then on.
        let (emitted, words) = block_at(&Run(vec![neon(Op::VnMov, 4, 0xFF, 18, quad, 0, INT), bx_lr()]), 0x1000);
        assert_eq!(emitted.declined, None);
        let mut expected = vector_loaded(quad, n, 18);
        expected.extend(vector_stored(quad, n, 4));
        assert!(has(&words, &expected));
        // Of singles the sign is a bit.
        for (op, host) in [(Op::VnNeg, VectorOne::Fneg), (Op::VnAbs, VectorOne::Fabs)] {
            let (_, words) = block_at(&Run(vec![neon(op, 4, 0, 18, quad, 2, FLOAT), bx_lr()]), 0x1000);
            let mut expected = vector_loaded(quad, n, 18);
            expected.push(A64::VectorOne { op: host, rd: m, rn: n });
            expected.extend(vector_stored(quad, m, 4));
            assert!(has(&words, &expected), "{op:?}");
        }
        // A conversion's kinds are bits 1-2 and 4-5 of `extra`, as the scalar one's: a single
        // is 0, a signed word 2 and an unsigned one 3.
        let convert = |from: u8, to: u8| Record {
            rd: 4,
            rm: 18,
            extra: u8::from(quad) | (from << 1) | (to << 4),
            ..record(Op::VnCvt)
        };
        for (from, to, host) in
            [(0, 2, VectorOne::Fcvtzs), (0, 3, VectorOne::Fcvtzu), (2, 0, VectorOne::Scvtf), (3, 0, VectorOne::Ucvtf)]
        {
            let (emitted, words) = block_at(&Run(vec![convert(from, to), bx_lr()]), 0x1000);
            assert_eq!(emitted.declined, None);
            let mut expected = vector_loaded(quad, n, 18);
            expected.push(A64::VectorOne { op: host, rd: m, rn: n });
            expected.extend(vector_stored(quad, m, 4));
            assert!(has(&words, &expected), "{from} to {to}");
        }
        // Every other pair is no conversion NEON has.
        for (from, to) in [(0, 0), (0, 1), (1, 0), (1, 2), (2, 2), (2, 3), (3, 1), (3, 3)] {
            let rec = convert(from, to);
            let (emitted, _) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
            assert_eq!(emitted.declined, Some((rec.op, Refused::Vector)), "{from} to {to}");
        }
    }
}

#[test]
fn a_neon_load_reads_every_register_before_it_writes_any_and_each_is_an_access_with_a_line() {
    let is_float_access = |word: u32| word & 0x3F20_0C00 == 0x3C20_0800 && (word >> 5) & 31 == 2;
    let step = |rn, by: u16| A64::SumImm { op: Sum::Add, flags: SetFlags::No, rd: X::S0, rn, imm12: by, lsl12: false };
    let double = Precision::Double;
    // `vld1.64 {d30, d31, d0}, [r1]` after a record that writes r2: a list that runs off d31
    // goes on from d0.
    let wrote = Record { rd: 2, rn: 2, imm: 1, ..record(Op::Add) };
    let load = Record { imm: 30, shift_amt: 3, ..neon(Op::VnLd1, 0, 1, 0xFF, false, 3, INT) };
    let (words, lines, homes) = block_and_lines(&Run(vec![wrote, load, bx_lr()]), 0x1000);
    let r1 = homes.home(guest(1));
    assert!(has(
        &words,
        &[
            A64::GuestFloat { load: true, size: double, rt: v(16), addr: r1 },
            step(r1, 8),
            A64::GuestFloat { load: true, size: double, rt: v(17), addr: X::S0 },
            step(r1, 16),
            A64::GuestFloat { load: true, size: double, rt: v(18), addr: X::S0 },
            A64::StoreFloat { size: double, rt: v(16), offset: d_offset(30) },
            A64::StoreFloat { size: double, rt: v(17), offset: d_offset(31) },
            A64::StoreFloat { size: double, rt: v(18), offset: d_offset(0) },
        ]
    ));
    let accesses: Vec<u16> = (0..words.len()).filter(|&i| is_float_access(words[i])).map(|i| i as u16).collect();
    assert_eq!(lines.iter().map(|line| line.word).collect::<Vec<_>>(), accesses);
    // Each line says what the record began with: one record before it, and every register in
    // its home.
    assert_eq!(lines.iter().map(|l| (l.bytes, l.before, l.written)).collect::<Vec<_>>(), [(4, 1, 0x7FFF); 3]);
    // With the null page's switch on one guard goes in front of it, of the base, the lowest
    // address it reads: two words in front of the first access, and a word behind the return
    // with the record's line.
    let (guarded, guarded_lines) = guarded_block_and_lines(&Run(vec![wrote, load, bx_lr()]), 0x1000, 0);
    let first = usize::from(guarded_lines[0].word);
    assert_eq!(guarded[first - 2], A64::lsr(X::S2, r1, 12).encode());
    assert_eq!((guarded.len(), guarded_lines.len()), (words.len() + 3, lines.len() + 1));

    // Four registers are the most, each in a host register of its own.
    let four = Record { imm: 8, shift_amt: 4, ..load };
    let (words, lines, _) = block_and_lines(&Run(vec![four, bx_lr()]), 0x1000);
    assert_eq!(lines.len(), 4);
    assert!(has(
        &words,
        &[
            A64::GuestFloat { load: true, size: double, rt: v(19), addr: X::S0 },
            A64::StoreFloat { size: double, rt: v(16), offset: d_offset(8) },
        ]
    ));

    // The base moved past what was transferred, and moved by a register, which is not the
    // same thing: after the last access, and with the register read before the base is
    // written.
    let past = Record { flags: Flags::WRITEBACK, ..load };
    let by = Record { rm: 3, flags: Flags::WRITEBACK, ..load };
    let itself = Record { rm: 1, flags: Flags::WRITEBACK, ..load };
    for (rec, index) in [(past, None), (by, Some(3)), (itself, Some(1))] {
        let (words, _, homes) = block_and_lines(&Run(vec![rec, bx_lr()]), 0x1000);
        let base = homes.home(guest(1));
        let written = match index {
            None => A64::SumImm { op: Sum::Add, flags: SetFlags::No, rd: base, rn: base, imm12: 24, lsl12: false },
            Some(index) => A64::SumReg {
                op: Sum::Add,
                flags: SetFlags::No,
                rd: base,
                rn: base,
                rm: homes.home(guest(index)),
                shift: Shifted::NONE,
            },
        };
        let written_at = words.iter().rposition(|&word| word == written.encode()).expect("the write-back");
        let last = (0..words.len()).rfind(|&i| is_float_access(words[i])).expect("an access");
        assert!(written_at > last, "{rec:?}");
    }

    // A store stores as it goes: each register out of the state, into a register of the
    // cache's of its own, and into memory.
    let store = Record { imm: 30, shift_amt: 2, flags: Flags::WRITEBACK, ..neon(Op::VnSt1, 0, 1, 0xFF, false, 2, INT) };
    let (words, lines, homes) = block_and_lines(&Run(vec![store, bx_lr()]), 0x1000);
    let r1 = homes.home(guest(1));
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: double, rt: v(16), offset: d_offset(30) },
            A64::GuestFloat { load: false, size: double, rt: v(16), addr: r1 },
            step(r1, 8),
            A64::LoadFloat { size: double, rt: v(17), offset: d_offset(31) },
            A64::GuestFloat { load: false, size: double, rt: v(17), addr: X::S0 },
            A64::SumImm { op: Sum::Add, flags: SetFlags::No, rd: r1, rn: r1, imm12: 16, lsl12: false },
        ]
    ));
    assert_eq!(lines.len(), 2);

    // What is refused: no registers, more than a load has, a first register that is none, and
    // the pc as a base.
    for (rec, why) in [
        (Record { shift_amt: 0, ..load }, Refused::Vector),
        (Record { shift_amt: 5, ..load }, Refused::Vector),
        (Record { imm: 32, ..load }, Refused::Vector),
        (Record { rn: 15, ..load }, Refused::Pc),
        (Record { rn: 15, ..store }, Refused::Pc),
    ] {
        let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        assert_eq!((emitted.records, emitted.declined, words.len()), (0, Some((rec.op, why)), 0), "{rec:?}");
    }
}

#[test]
fn what_neon_spreads_to_every_lane_and_a_lane_to_and_from_a_core_register() {
    let value = v(16);
    let double = Precision::Double;
    // VMOV of an immediate: a pattern of thirty-two bits known when the block is made, in
    // every word -- a byte four times, a halfword twice, and for lanes of sixty-four bits the
    // word twice.
    for (size, imm, pattern) in [
        (0, 0xAB, 0xABAB_ABABu32),
        (1, 0x1234, 0x1234_1234),
        (2, 0x3F80_0000, 0x3F80_0000),
        (3, 0xFF00_FF00, 0xFF00_FF00),
    ] {
        let rec = Record { imm, ..neon(Op::VnMovi, 5, 0xFF, 0xFF, false, size, INT) };
        let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        assert_eq!(emitted.declined, None);
        let (low, high) = (pattern as u16, (pattern >> 16) as u16);
        let mut expected = match low {
            0 => vec![A64::MovZ { rd: X::S0, imm16: high, half: Half::High }],
            low => vec![
                A64::MovZ { rd: X::S0, imm16: low, half: Half::Low },
                A64::MovK { rd: X::S0, imm16: high, half: Half::High },
            ],
        };
        expected.push(A64::Dup { lanes: Lanes::S, rd: value, rn: X::S0 });
        expected.push(A64::StoreFloat { size: double, rt: value, offset: d_offset(5) });
        assert!(has(&words, &expected), "size {size}");
    }
    // VDUP from a core register, on a Q register the unscaled store does not reach.
    for (size, lanes) in [(0, Lanes::B), (1, Lanes::H), (2, Lanes::S), (3, Lanes::D)] {
        let rec = neon(Op::VnDup, 18, 0xFF, 3, true, size, INT);
        let mut emitter = Emitter::new();
        let emitted = emitter.block([rec, bx_lr()].into_iter(), 0x1000, 0, Turns::Asked);
        assert_eq!(emitted.declined, None);
        let r3 = emitter.homes().home(guest(3));
        assert!(has(
            emitter.words(),
            &[
                A64::Dup { lanes, rd: value, rn: r3 },
                A64::MovZ { rd: X::S2, imm16: d_offset(18) as u16, half: Half::Low },
                A64::StoreQAt { rt: value, offset: X::S2 },
            ]
        ));
    }
    // And from one lane of a D register.
    let rec = Record { imm: 1, ..neon(Op::VnDupLane, 5, 0xFF, 9, false, 2, INT) };
    let (_, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: double, rt: v(17), offset: d_offset(9) },
            A64::DupLane { lanes: Lanes::S, rd: value, rn: v(17), index: 1 },
            A64::StoreFloat { size: double, rt: value, offset: d_offset(5) },
        ]
    ));

    // A lane to a core register: a word from the cache's register, and a lane narrower than a
    // word from the word of the state it is in, its bits, signed where the record says so.
    let to_core = |size, kind, index| Record { imm: index, ..neon(Op::VnToCore, 0, 0xFF, 9, false, size, kind) };
    for (rec, word, field) in [
        (to_core(0, SIGNED, 5), 4, Some((Field::Signed, 8, 15))),
        (to_core(0, UNSIGNED, 3), 0, Some((Field::Unsigned, 24, 31))),
        (to_core(1, UNSIGNED, 3), 4, Some((Field::Unsigned, 16, 31))),
        (to_core(1, SIGNED, 0), 0, Some((Field::Signed, 0, 15))),
        (to_core(2, INT, 1), 4, None),
        (to_core(3, INT, 0), 0, None),
    ] {
        let mut emitter = Emitter::new();
        let emitted = emitter.block([rec, bx_lr()].into_iter(), 0x1000, 0, Turns::Asked);
        assert_eq!(emitted.declined, None);
        let r0 = emitter.homes().home(guest(0));
        let expected = match field {
            Some((kind, immr, imms)) => vec![
                A64::LoadWord { rt: r0, offset: d_offset(9) + word },
                A64::Bitfield { kind, rd: r0, rn: r0, immr, imms },
            ],
            None => vec![
                A64::LoadFloat { size: double, rt: value, offset: d_offset(9) },
                A64::Umov { lanes: Lanes::S, rd: r0, rn: value, index: (word / 4) as u8 },
            ],
        };
        assert!(has(emitter.words(), &expected), "{rec:?}");
        assert_eq!(r0, x(6), "into r0's home, which the way back to the loop stores");
    }
    // A core register to a lane: the lane's bytes of the state and no others.
    let from_core = |size, index| Record { imm: index, ..neon(Op::VnFromCore, 9, 0xFF, 3, false, size, INT) };
    for (rec, size) in [(from_core(0, 7), 0), (from_core(1, 2), 1), (from_core(2, 1), 2), (from_core(3, 0), 3)] {
        let mut emitter = Emitter::new();
        let emitted = emitter.block([rec, bx_lr()].into_iter(), 0x1000, 0, Turns::Asked);
        assert_eq!(emitted.declined, None);
        let r3 = emitter.homes().home(guest(3));
        let d9 = d_offset(9);
        let expected = match size {
            0 => vec![A64::StoreByte { rt: r3, offset: d9 + 7 }],
            1 => vec![A64::StoreHalf { rt: r3, offset: d9 + 4 }],
            2 => vec![A64::StoreWord { rt: r3, offset: d9 + 4 }],
            _ => vec![A64::StoreWord { rt: r3, offset: d9 }, A64::StoreWord { rt: X::ZR, offset: d9 + 4 }],
        };
        assert!(has(emitter.words(), &expected), "{rec:?}");
    }
    // A lane past the end of a D register is no lane, and a Q register named by the last D
    // has no second half.
    for rec in [
        to_core(0, INT, 8),
        to_core(2, INT, 2),
        to_core(3, INT, 1),
        from_core(1, 4),
        Record { imm: 2, ..neon(Op::VnDupLane, 5, 0xFF, 9, false, 2, INT) },
        neon(Op::VnDup, 31, 0xFF, 3, true, 0, INT),
        neon(Op::VnMovi, 31, 0xFF, 0xFF, true, 0, INT),
    ] {
        let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        assert_eq!(
            (emitted.records, emitted.declined, words.len()),
            (0, Some((rec.op, Refused::Vector)), 0),
            "{rec:?}"
        );
    }
}

// ---- the float cache

#[test]
fn a_float_a_record_wrote_is_read_by_the_next_from_its_register_and_the_state_has_it_too() {
    let single = Precision::Single;
    let double = Precision::Double;
    let fmul = |rd, rn, rm| A64::Vector { op: VectorTwo::Fmul, rd, rn, rm };
    let zip = |rd, rn, rm| A64::Permute { op: Permute::Zip1, lanes: Lanes::S, quad: false, rd, rn, rm };
    // `vldr s0, [r1]`, `vldr s8, [r1, #4]`, `vmul.f32 d16, d0, d4`, `vmul.f32 d17, d0, d4`: a
    // compiler's NEON for scalars. Each single is stored to the state and kept in its register;
    // the first product puts each double together of the single it has and the other half
    // read from the state, which was not just stored, and the second product reads nothing.
    let load = |rd, imm| Record { rn: 1, imm, ..single_record(Op::Vldr, rd) };
    let run = Run(vec![
        load(0, 0),
        load(8, 4),
        neon(Op::VnMul, 16, 0, 4, false, 2, FLOAT),
        neon(Op::VnMul, 17, 0, 4, false, 2, FLOAT),
        bx_lr(),
    ]);
    let (emitted, words) = block_at(&run, 0x1000);
    assert_eq!((emitted.records, emitted.declined), (5, None));
    assert!(has(
        &words,
        &[
            A64::LoadFloat { size: single, rt: v(18), offset: s_offset(1) },
            zip(v(18), v(16), v(18)),
            A64::LoadFloat { size: single, rt: v(19), offset: s_offset(9) },
            zip(v(19), v(17), v(19)),
            fmul(v(20), v(18), v(19)),
            A64::StoreFloat { size: double, rt: v(20), offset: d_offset(16) },
            fmul(v(21), v(18), v(19)),
            A64::StoreFloat { size: double, rt: v(21), offset: d_offset(17) },
        ]
    ));
    let loads = |words: &[u32], size, offset| {
        words.iter().filter(|&&w| (0..32).any(|n| w == A64::LoadFloat { size, rt: v(n), offset }.encode())).count()
    };
    assert_eq!((loads(&words, double, d_offset(0)), loads(&words, single, s_offset(0))), (0, 0));
    // A single written into a double the cache has goes into its lane as well as into the
    // state: `vadd.f32 s1, s2, s3` after the products, and the product of d0 again.
    let mut more = run.0.clone();
    more.insert(4, single_record(Op::Vadd, 1));
    more.insert(5, neon(Op::VnMul, 18, 0, 4, false, 2, FLOAT));
    let (_, words) = block_at(&Run(more), 0x1000);
    assert!(has(
        &words,
        &[
            A64::StoreFloat { size: single, rt: v(24), offset: s_offset(1) },
            A64::InsLane { lanes: Lanes::S, rd: v(18), index: 1, rn: v(24), from: 0 },
            fmul(v(25), v(18), v(19)),
        ]
    ));
    // A record the cache is not told of that writes floats, and a record under a condition,
    // each leave it knowing what the state has and no more: after `vzip.8 d0, d4` between the
    // two products the second reads both doubles from the state into registers of the cache's
    // again, and so after `vaddne`.
    for between in [neon(Op::VnZip, 0, 0, 4, false, 0, INT), Record { cond: NE, ..single_record(Op::Vadd, 1) }] {
        let mut after = run.0.clone();
        after.insert(3, between);
        let (emitted, words) = block_at(&Run(after), 0x1000);
        assert_eq!(emitted.records, 6);
        let reloaded = words
            .iter()
            .filter(|&&w| {
                [d_offset(0), d_offset(4)].iter().any(|&offset| {
                    crate::floats::POOL.iter().any(|&n| w == A64::LoadFloat { size: double, rt: v(n), offset }.encode())
                })
            })
            .count();
        assert_eq!(reloaded, 2, "{between:?}");
    }
    // None of the registers the cache hands out is one the caller of a block keeps -- the low
    // halves of v8 to v15 -- or one of the four a record it is not told of computes in.
    assert!(crate::floats::POOL.iter().all(|&n| !(8..16).contains(&n) && !(0..4).contains(&n)));
}

/// A record of singles that names one register, `op s<rd>, s<rd + 1>, s<rd + 2>`.
fn single_record(op: Op, rd: u8) -> Record {
    Record { rd, rn: rd.wrapping_add(1), rm: rd.wrapping_add(2), ..record(op) }
}

#[test]
fn a_block_with_neons_float_arithmetic_asks_fpscrs_mode_and_one_of_scalar_floats_does_not() {
    // NEON's float arithmetic is ARMv7's standard value's whatever FPSCR says, and FPCR has that
    // only while the mode is the one iOS starts a thread with: the loop's entry asks FPSCR's
    // length, stride and mode at once, and answers that the block was not entered unless they
    // are nought, nought and the standard value.
    let question = [
        A64::LoadWord { rt: X::S0, offset: FPSCR_OFFSET },
        A64::MovZ { rd: X::S1, imm16: 0x13F7, half: Half::Low },
        A64::Logical {
            op: Logic::And,
            invert: Invert::No,
            rd: X::S0,
            rn: X::S1,
            rm: X::S0,
            shift: Shifted { kind: Shift::Lsr, amount: 16 },
        },
        A64::CountImm { op: Sum::Sub, rd: X::S0, rn: X::S0, imm12: 0x300 },
        A64::BranchIfZero { rt: X::S0, words: 3 },
        A64::AnswerNotEntered,
        A64::Ret,
    ];
    for rec in [neon(Op::VnAdd, 0, 1, 2, false, 2, FLOAT), neon(Op::VnMul, 0, 2, 4, true, 2, FLOAT)] {
        let (emitted, words) = block_at(&Run(vec![rec, bx_lr()]), 0x1000);
        let op = rec.op;
        assert!(emitted.asks_mode && !emitted.asks && has(&words, &question), "{op}");
    }
    // A block that holds both asks the one question, which has the length and the stride in it.
    let (emitted, words) =
        block_at(&Run(vec![single(Op::Vadd, 5, 2, 9), neon(Op::VnAdd, 0, 1, 2, false, 2, FLOAT), bx_lr()]), 0x1000);
    assert!(emitted.asks_mode && emitted.asks && has(&words, &question));
    assert_eq!(words.iter().filter(|&&w| w == A64::AnswerNotEntered.encode()).count(), 1);
    // Integer lanes, and scalar floats alone, ask nothing of the mode.
    for run in [
        Run(vec![neon(Op::VnAdd, 0, 1, 2, false, 2, INT), bx_lr()]),
        Run(vec![single(Op::Vadd, 5, 2, 9), bx_lr()]),
        Run(vec![neon(Op::VnAnd, 0, 1, 2, true, 3, INT), bx_lr()]),
    ] {
        let (emitted, words) = block_at(&run, 0x1000);
        assert!(!emitted.asks_mode && !has(&words, &question[3..4]));
    }
    // The mode is put in the host's FPCR where a run first needs it, and a block that holds
    // anything FPCR answers is not entered while it is pending: bit 28 of the field, in the same
    // question -- with NEON's float arithmetic the word above, with scalar arithmetic the length
    // and the stride, and where the block asked nothing, a compare or a fused product, alone.
    let asks = |mask: u16| {
        [
            A64::LoadWord { rt: X::S0, offset: FPSCR_OFFSET },
            A64::MovZ { rd: X::S1, imm16: mask, half: Half::Low },
            A64::Logical {
                op: Logic::And,
                invert: Invert::No,
                rd: X::S0,
                rn: X::S1,
                rm: X::S0,
                shift: Shifted { kind: Shift::Lsr, amount: 16 },
            },
            A64::BranchIfZero { rt: X::S0, words: 3 },
            A64::AnswerNotEntered,
            A64::Ret,
        ]
    };
    let (emitted, words) = block_at(&Run(vec![single(Op::Vadd, 5, 2, 9), bx_lr()]), 0x1000);
    assert!(emitted.asks && emitted.asks_live && has(&words, &asks(0x1037)));
    for op in [Op::Vcmp, Op::Vfma] {
        let (emitted, words) = block_at(&Run(vec![single(op, 5, 2, 9), bx_lr()]), 0x1000);
        assert!(!emitted.asks && emitted.asks_live && has(&words, &asks(0x1000)), "{op:?}");
    }
    // A move between float registers is several under a length and nothing under FPCR; integer
    // lanes are neither.
    let (emitted, words) = block_at(&Run(vec![single(Op::VmovReg, 5, 2, 9), bx_lr()]), 0x1000);
    assert!(emitted.asks && !emitted.asks_live && has(&words, &asks(0x37)));
    let (emitted, _) = block_at(&Run(vec![neon(Op::VnAdd, 0, 1, 2, false, 2, INT), bx_lr()]), 0x1000);
    assert!(!emitted.asks && !emitted.asks_live);
}
