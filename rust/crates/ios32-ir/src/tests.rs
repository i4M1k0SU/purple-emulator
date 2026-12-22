//! The record against bytes made here, and the one question it answers against the rule said again.
//!
//! What holds [`Record::interworks`] to the C++'s `recordInterworks` is `m32run --load-diff` over an
//! image that has every opcode in it, in both sets, with and without the pc named. This is the same
//! table from the inside.

use super::opcodes::COUNT;
use super::*;

fn record(op: u16, flags: Flags, rd: u8, imm: u32) -> Record {
    Record { op, cond: 14, flags, rd, rn: 0, rm: 0, rs: 0, imm, shift_type: 0xFF, shift_amt: 0, size: 4, extra: 0 }
}

#[test]
fn a_record_is_its_sixteen_bytes_field_by_field() {
    let bytes: [u8; 16] = core::array::from_fn(|i| 0xA0 + i as u8);
    let rec = Record::from_bytes(&bytes);
    let Record { op, cond, flags, rd, rn, rm, rs, imm, shift_type, shift_amt, size, extra } = rec;
    assert_eq!((op, cond, flags.bits()), (0xA1A0, 0xA2, 0xA3));
    assert_eq!((rd, rn, rm, rs), (0xA4, 0xA5, 0xA6, 0xA7));
    assert_eq!(imm, 0xABAA_A9A8);
    assert_eq!((shift_type, shift_amt, size, extra), (0xAC, 0xAD, 0xAE, 0xAF));
    assert_eq!(rec.to_bytes(), bytes);
    assert_eq!(Record::SIZE, 16);
}

#[test]
fn a_flag_is_its_bit_of_the_byte() {
    type Asks = fn(Flags) -> bool;
    let named: [(Flags, Asks); 8] = [
        (Flags::SETFLAGS, Flags::sets_flags),
        (Flags::WRITEBACK, Flags::writeback),
        (Flags::PREINDEX, Flags::preindex),
        (Flags::SUBTRACT, Flags::subtract),
        (Flags::REG_OPERAND, Flags::reg_operand),
        (Flags::SHIFT_BY_REG, Flags::shift_by_reg),
        (Flags::ABSOLUTE, Flags::absolute),
        (Flags::THUMB, Flags::thumb),
    ];
    for (bit, (flag, asks)) in named.iter().enumerate() {
        assert_eq!(flag.bits(), 1 << bit);
        for (other, (_, asks_other)) in named.iter().enumerate() {
            assert_eq!(asks_other(*flag), other == bit, "flag {bit} asked as flag {other}");
        }
        assert!(asks(Flags::from_bits(0xFF)));
        assert!(!asks(Flags::default()));
    }
    assert_eq!((Flags::THUMB | Flags::WRITEBACK).bits(), 0x82);
    assert!((Flags::THUMB | Flags::WRITEBACK).has(Flags::WRITEBACK));
    assert!(!Flags::THUMB.has(Flags::WRITEBACK));
}

/// `ios32::recordInterworks`, by the opcodes' numbers and the record's bytes.
fn the_rule(op: u16, thumb: bool, rd: u8, imm: u32) -> bool {
    let is = |list: &[Op]| list.iter().any(|&o| o as u16 == op);
    if is(&[Op::Bx, Op::BlxReg, Op::BlxImm]) {
        true
    } else if is(&[Op::Ldm]) {
        imm & 0x8000 != 0
    } else if is(&[Op::Ldr]) {
        rd == 15
    } else if is(&[Op::B, Op::Bl, Op::Cbz, Op::Cbnz, Op::Tbb, Op::Tbh, Op::Str, Op::Strb, Op::Strh, Op::Strd, Op::Stm])
    {
        false
    } else {
        rd == 15 && !thumb
    }
}

#[test]
fn every_record_interworks_exactly_where_the_rule_says() {
    // Every opcode, and two numbers that are none: one past the list, and the last there is.
    let mut asked = 0;
    for op in (0..=COUNT as u16).chain([u16::MAX]) {
        for flags in [Flags::default(), Flags::THUMB, Flags::WRITEBACK, Flags::THUMB | Flags::WRITEBACK] {
            for rd in [0, 14, 15, 0xFF] {
                for imm in [0, 0x8000, 0x4000, 0xFFFF] {
                    let rec = record(op, flags, rd, imm);
                    assert_eq!(rec.interworks(), the_rule(op, flags.thumb(), rd, imm), "{rec:?}");
                    asked += 1;
                }
            }
        }
    }
    assert_eq!(asked, (COUNT + 2) * 64);
}

#[test]
fn the_records_that_end_a_straight_line_are_the_ones_the_comment_names() {
    let arm = Flags::default();
    assert!(record(Op::Bx as u16, Flags::THUMB, 0, 0).interworks());
    assert!(record(Op::BlxImm as u16, arm, 0, 0).interworks());
    assert!(record(Op::Ldm as u16, Flags::THUMB, 0, 0x80F0).interworks());
    assert!(!record(Op::Ldm as u16, Flags::THUMB, 15, 0x00F0).interworks());
    // A load of the pc names its set by the word it loads, in Thumb as in ARM; a load of a byte
    // into it is no such thing, and in Thumb is asked nothing.
    assert!(record(Op::Ldr as u16, Flags::THUMB, 15, 0).interworks());
    assert!(record(Op::Ldr as u16, arm, 15, 0).interworks());
    assert!(!record(Op::Ldr as u16, Flags::THUMB, 14, 0x8000).interworks());
    assert!(!record(Op::Ldrb as u16, Flags::THUMB, 15, 0).interworks());
    assert!(record(Op::Add as u16, arm, 15, 0).interworks());
    assert!(!record(Op::Add as u16, Flags::THUMB, 15, 0).interworks());
    assert!(!record(Op::Str as u16, arm, 15, 0).interworks());
    assert!(!record(Op::Bl as u16, arm, 15, 0).interworks());
}
