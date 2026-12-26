//! The map of binaries made here, small enough to say what the answer is.
//!
//! What holds the map to what the C++ it was written from built is its record
//! (`m32run --lower-diff frozen-image`, `tests/frozen/lower.txt`); and the code map's checks of
//! the suite build their binaries with the Python and with m32run. These are the walk's rules
//! where a binary of a few instructions shows each.

use ios32_macho::{MH_MAGIC, MachO};

use super::sweep::may_add_the_pc;
use super::walk::detail;
use super::{Decoders, Reader, Refusal, Stats, build};
use crate::capstone::{InstructionId, Mode, OpenError, Reg};

fn w(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn name16(out: &mut Vec<u8>, name: &str) {
    let mut field = [0u8; 16];
    field[..name.len()].copy_from_slice(name.as_bytes());
    out.extend_from_slice(&field);
}

/// Where the code goes: __TEXT maps the file from its start at 0x1000, and __text is the code at
/// file offset 0x100.
const TEXT: u32 = 0x1100;

/// A thin ARM binary whose __text is `code` at [`TEXT`], entered at `entry` (its low bit the set).
fn binary(code: &[u8], entry: u32) -> Vec<u8> {
    let size = code.len() as u32;
    let mut commands = Vec::new();
    // LC_SEGMENT __TEXT with __text.
    w(&mut commands, 0x1);
    w(&mut commands, 56 + 68);
    name16(&mut commands, "__TEXT");
    for v in [0x1000, 0x1000, 0, 0x100 + size, 5, 5, 1, 0] {
        w(&mut commands, v);
    }
    name16(&mut commands, "__text");
    name16(&mut commands, "__TEXT");
    for v in [TEXT, size, 0x100, 2, 0, 0, 0x8000_0400, 0, 0] {
        w(&mut commands, v);
    }
    // LC_UNIXTHREAD: ARM_THREAD_STATE, r0 to r15 and cpsr, the pc the entry.
    w(&mut commands, 0x5);
    w(&mut commands, 16 + 17 * 4);
    w(&mut commands, 1);
    w(&mut commands, 17);
    for r in 0..17 {
        w(&mut commands, if r == 15 { entry } else { 0 });
    }
    let mut out = Vec::new();
    for v in [MH_MAGIC, 12, 9, 2, 2, commands.len() as u32, 0] {
        w(&mut out, v);
    }
    out.extend_from_slice(&commands);
    out.resize(0x100, 0);
    out.extend_from_slice(code);
    out
}

fn words(code: &[u32]) -> Vec<u8> {
    code.iter().flat_map(|w| w.to_le_bytes()).collect()
}

fn halves(code: &[u16]) -> Vec<u8> {
    code.iter().flat_map(|h| h.to_le_bytes()).collect()
}

#[test]
fn the_walk_follows_a_call_and_takes_the_word_past_a_pool_for_code() {
    let file = binary(
        &words(&[
            0xE92D_4010, // 0x1100 push {r4, lr}
            0xE59F_0004, // 0x1104 ldr r0, [pc, #4] -> 0x1110
            0xEB00_0002, // 0x1108 bl 0x1118
            0xE8BD_8010, // 0x110c pop {r4, pc}
            0x1234_5678, // 0x1110 the pool
            0xE12F_FF1E, // 0x1114 bx lr: named by nothing but the pool in front of it
            0xE3A0_0001, // 0x1118 mov r0, #1
            0xE12F_FF1E, // 0x111c bx lr
        ]),
        TEXT,
    );
    let mo = MachO::parse(&file).expect("a binary");
    let decoders = Decoders::open().expect("decoders");
    let map = build(&mo, &decoders, None, crate::Mutation::None).expect("a map");
    let walked: Vec<u32> = map.addresses().filter(|&a| !map.is_unverified(a)).collect();
    assert_eq!(walked, [0x1100, 0x1104, 0x1108, 0x110C, 0x1114, 0x1118, 0x111C]);
    // The pool is the sweep's: it decodes, and nothing else said it was not code.
    assert_eq!(map.addresses().filter(|&a| map.is_unverified(a)).collect::<Vec<_>>(), [0x1110]);
    assert_eq!(
        *map.stats(),
        Stats { instructions: 8, verified: 7, code_bytes: 28, unverified: 1, literal_words: 1, ..Stats::default() }
    );
    assert_eq!((map.lo(), map.hi(), map.set_at(0x1118), map.record_size(0x1118)), (0x1000, 0x2000, Mode::Arm, 4));
    // The record of the load is the literal it reads, resolved.
    let reader = Reader::new(&mo, &decoders);
    let load = map.lowered(&reader, 0x1104, crate::Mutation::None).expect("a record");
    assert_eq!({ load.imm }, 0x1110);
    assert!(map.lowered(&reader, 0x1102, crate::Mutation::None).is_none());
}

#[test]
fn the_records_and_the_pc_map_come_out_of_one_pass_over_the_map() {
    let file = binary(
        &words(&[
            0xE92D_4010,
            0xE59F_0004,
            0xEB00_0002,
            0xE8BD_8010,
            0x1234_5678,
            0xE12F_FF1E,
            0xE3A0_0001,
            0xE12F_FF1E,
        ]),
        TEXT,
    );
    let mo = MachO::parse(&file).expect("a binary");
    let code = crate::code::lower_code(&mo, None, crate::Mutation::None).expect("the code");
    let slot = |addr: u32| code.pcmap[((addr - 0x1000) / 2) as usize];
    assert_eq!((code.records.len(), code.pcmap.len()), (8, 0x801));
    assert_eq!((slot(0x1100), slot(0x1102), slot(0x1110), slot(0x111C)), (0, ios32_ir::NO_RECORD, 4, 7));
    // The pool is the sweep's, and its record says so; the walk's do not.
    assert_eq!((code.records[4].cond & 0x80, code.records[5].cond & 0x80), (0x80, 0));
}

/// Words as likely to be anything, the same ones every time.
fn noise(count: usize) -> impl Iterator<Item = u32> {
    let mut x = 0x2545_F491_u32;
    std::iter::repeat_with(move || {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        x
    })
    .take(count)
}

#[test]
fn the_records_are_the_same_however_many_threads_make_them() {
    // Functions of `add rX, rY, #n` with a word of noise here and there, which the sweep reads as
    // it can.
    let mut code = Vec::new();
    for (i, word) in noise(900).enumerate() {
        w(
            &mut code,
            match i % 64 {
                0..60 => 0xE280_0000 | word & 0x0007_7FFF,
                60 => 0xE12F_FF1E,
                _ => word,
            },
        );
    }
    let file = binary(&code, TEXT);
    let mo = MachO::parse(&file).expect("a binary");
    let decoders = Decoders::open().expect("decoders");
    let map = build(&mo, &decoders, None, crate::Mutation::None).expect("a map");
    let made = |shares| {
        let (records, pcmap) =
            crate::code::records(&map, &mo, &decoders, shares, None, crate::Mutation::None).expect("the records");
        (records.into_iter().map(ios32_ir::Record::to_bytes).collect::<Vec<_>>(), pcmap)
    };
    let one = made(1);
    assert!(one.0.len() > 800, "{}", one.0.len());
    for shares in [2, 3, 4, 7] {
        assert!(made(shares) == one, "{shares} shares");
        let spans = map.cut(shares);
        assert_eq!((spans.len(), spans[0].start, spans[shares - 1].end), (shares, map.lo(), map.hi()));
        assert!(spans.windows(2).all(|two| two[0].end == two[1].start && (two[0].end - map.lo()).is_multiple_of(64)));
        let held: Vec<_> = spans.into_iter().map(|span| map.addresses_in(span).count()).collect();
        assert_eq!(held.iter().sum::<usize>(), map.addresses().count());
        assert!(held.iter().all(|&n| n > 0 && n <= one.0.len() / shares + 64), "{held:?}");
    }
}

#[test]
fn no_word_that_adds_the_pc_is_passed_over() {
    let decoders = Decoders::open().expect("decoders");
    // What `pc_relative_bound` goes on to ask of the decode.
    let adds = |set: Mode, word: u32| {
        let run = decoders.of(set).decode(&word.to_le_bytes(), 0x1000, 0);
        run.get(0).is_some_and(|add| {
            let ops = detail(&add).operands;
            let pc = ops.get(1).and_then(|op| op.as_reg()) == Some(Reg::PC);
            let rest =
                if set == Mode::Thumb { ops.len() == 2 } else { ops.get(2).is_some_and(|op| op.as_reg().is_some()) };
            add.id == InstructionId::ADD && pc && rest
        })
    };
    let mut found = [0; 2];
    let mut ask = |set: Mode, word: u32| {
        if adds(set, word) {
            assert!(may_add_the_pc(set, word), "{word:#010x}");
            found[usize::from(set == Mode::Arm)] += 1;
        }
    };
    // Every halfword; every head of a word with some of what can follow it.
    for half in 0..=0xFFFF_u32 {
        ask(Mode::Thumb, 0xBF00_0000 | half);
        for low in [0x0000, 0x1001, 0x2182, 0x3213, 0xF00F] {
            ask(Mode::Arm, half << 16 | low);
        }
    }
    for word in noise(200_000) {
        ask(Mode::Thumb, word);
        ask(Mode::Arm, word);
    }
    // Sixteen registers in Thumb; fifteen conditions, with and without the S, in ARM at least.
    assert!(found[0] >= 15 && found[1] >= 15 * 2 * 4, "{found:?}");
}

#[test]
fn an_address_an_it_block_covers_is_read_with_its_condition() {
    let file = binary(
        &halves(&[
            0xB510, // 0x1100 push {r4, lr}
            0x2801, // 0x1102 cmp r0, #1
            0xBF08, // 0x1104 it eq
            0x2005, // 0x1106 moveq r0, #5
            0xBD10, // 0x1108 pop {r4, pc}
            0xBF00, // 0x110a nop
        ]),
        TEXT | 1,
    );
    let mo = MachO::parse(&file).expect("a binary");
    let decoders = Decoders::open().expect("decoders");
    let map = build(&mo, &decoders, None, crate::Mutation::None).expect("a map");
    let reader = Reader::new(&mo, &decoders);
    let covered = map.recorded(&reader, 0x1106).expect("a decode");
    assert_eq!(covered.instruction().mnemonic(), b"moveq");
    assert_eq!((map.stats().it_blocks, map.set_at(0x1106), map.record_size(0x1106)), (1, Mode::Thumb, 2));
    // The nop behind the return is the sweep's.
    assert!(map.is_unverified(0x110A) && !map.is_unverified(0x1108));
}

#[test]
fn a_refusal_is_in_the_cxx_builds_words() {
    assert_eq!(Refusal::WillNotDecode(0x1C).to_string(), "instruction at 0x1c will not decode");
    assert_eq!(Refusal::WillNotDecode(0).to_string(), "instruction at 0 will not decode");
    assert_eq!(Refusal::OutOfMemory.to_string(), "out of memory building image");
    assert_eq!(Refusal::Decoder(OpenError::Open(3)).to_string(), "could not open the disassembler");
    assert!(
        Refusal::Decoder(OpenError::Version { major: 4, minor: 0 })
            .to_string()
            .starts_with("the capstone linked is 4.0")
    );
    // An error as std has them, and the decoder's own the reason behind one that would not open.
    let refused: Box<dyn std::error::Error> = Box::new(Refusal::Decoder(OpenError::Open(3)));
    let why = refused.source().map(ToString::to_string);
    assert_eq!(why.as_deref(), Some("capstone would not open an ARM decoder (cs_err 3)"));
    assert!(std::error::Error::source(&Refusal::OutOfMemory).is_none());
}

#[test]
fn a_window_no_memory_can_hold_is_a_refusal_and_not_an_abort() {
    let refused = super::Bits::new(0, u64::MAX).map_err(Refusal::from);
    assert_eq!(refused.err(), Some(Refusal::OutOfMemory));
}
