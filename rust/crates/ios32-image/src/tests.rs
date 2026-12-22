//! The image's computing parts against inputs made here.
//!
//! What holds these to the C++ they were written from is an image built both ways and compared byte
//! for byte, and `m32run --load-diff`. These are the sentences and the arithmetic.

#[test]
fn the_lists_of_stand_ins_are_the_headers() {
    use crate::writer::{STANDIN_CODES, STANDIN_NAMES};
    let h = include_str!("../../../../core/include/ios32/standins.h");
    let id = |name: &str| -> u32 {
        let at = h.find(&format!("    {name} = ")).unwrap() + name.len() + 7;
        h[at..at + h[at..].find(',').unwrap()].parse().unwrap()
    };
    let names: Vec<(String, u32)> = h
        .split("kStandinNames[] = {")
        .nth(1)
        .unwrap()
        .split("};")
        .next()
        .unwrap()
        .split('{')
        .skip(1)
        .map(|e| {
            let symbol = e.split('"').nth(1).unwrap().to_string();
            let named = e.split("StandinId::").nth(1).unwrap().split('}').next().unwrap();
            (symbol, id(named))
        })
        .collect();
    let ours: Vec<(String, u32)> =
        STANDIN_NAMES.iter().map(|n| (String::from_utf8(n.symbol.to_vec()).unwrap(), n.id)).collect();
    assert_eq!(ours, names);
    let codes = h.split("kStandinCodes[] = {").nth(1).unwrap().split("};").next().unwrap();
    let ours: Vec<String> = STANDIN_CODES
        .iter()
        .map(|c| {
            let named = [
                "None",
                "StbiZlibDecodeMallocGuesssize",
                "IcvEvalHidHaarClassifier",
                "BilinearRowResample",
                "IntersectAabbPlaneBounds",
                "DenseHashFindInt",
            ][c.id as usize];
            format!("{{{:#x}ull, {:#x}, StandinId::{named}}}", c.hash, c.size)
        })
        .collect();
    assert_eq!(codes.matches("StandinId::").count(), ours.len());
    assert!(ours.iter().all(|c| codes.contains(c.as_str())), "{ours:?} against {codes}");
}

use ios32_ir::{Flags, NO_RECORD, Op, Record};
use ios32_macho::{LibraryOrdinal, MachO};

use super::launcher::*;
use super::writer::*;
use super::*;

fn w(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

/// A thin armv7 Mach-O with a __PAGEZERO, a __TEXT of 0x1000 at 0x4000 that maps the file, a symbol
/// table of the symbols given -- (name, n_type, n_sect, n_desc, value) -- an LC_UNIXTHREAD entering at
/// 0x4101, and `code` at file offset 0x200.
fn binary(flags: u32, symbols: &[(&str, u8, u8, u16, u32)], code: &[u8]) -> Vec<u8> {
    let mut strings = vec![0u8];
    let mut nlists = Vec::new();
    for &(name, n_type, n_sect, n_desc, value) in symbols {
        w(&mut nlists, strings.len() as u32);
        nlists.extend_from_slice(&[n_type, n_sect]);
        nlists.extend_from_slice(&n_desc.to_le_bytes());
        w(&mut nlists, value);
        strings.extend_from_slice(name.as_bytes());
        strings.push(0);
    }
    let mut out = Vec::new();
    for v in [0xFEED_FACE, 12, 9, 2, 4, 0, flags] {
        w(&mut out, v);
    }
    let name16 = |out: &mut Vec<u8>, name: &str| {
        let mut field = [0u8; 16];
        field[..name.len()].copy_from_slice(name.as_bytes());
        out.extend_from_slice(&field);
    };
    for (name, vmaddr, vmsize, filesize, nsects) in
        [("__PAGEZERO", 0u32, 0x4000u32, 0u32, 0u32), ("__TEXT", 0x4000, 0x1000, 0x1000, 1)]
    {
        w(&mut out, 1);
        w(&mut out, 56 + nsects * 68);
        name16(&mut out, name);
        for v in [vmaddr, vmsize, 0, filesize, 7, 5, nsects, 0] {
            w(&mut out, v);
        }
        if nsects != 0 {
            name16(&mut out, "__text");
            name16(&mut out, name);
            for v in [0x4200, 0x400, 0x200, 2, 0, 0, 0x8000_0400, 0, 0] {
                w(&mut out, v);
            }
        }
    }
    for v in [2, 24, 0x800, symbols.len() as u32, 0x800 + nlists.len() as u32, strings.len() as u32] {
        w(&mut out, v);
    }
    w(&mut out, 5);
    w(&mut out, 16 + 17 * 4);
    w(&mut out, 1);
    w(&mut out, 17);
    for r in 0..17 {
        w(&mut out, if r == 15 { 0x4101 } else { 0 });
    }
    assert!(out.len() <= 0x200);
    out.resize(0x200, 0);
    out.extend_from_slice(code);
    out.resize(0x800, 0);
    out.extend_from_slice(&nlists);
    out.extend_from_slice(&strings);
    out.resize(0x1000, 0);
    out
}

#[test]
fn the_format_is_the_one_the_headers_describe() {
    assert_eq!((IMAGE_VERSION, LOWERING_REVISION, HEADER_SIZE, Record::SIZE), (5, 14, 128, 16));
}

#[test]
fn a_string_is_in_the_table_once_at_the_offset_it_was_first_given() {
    let mut t = StringTable::new();
    assert_eq!(t.add(b""), 0);
    assert_eq!(t.add(b"__TEXT"), 1);
    assert_eq!(t.add(b"__text"), 8);
    assert_eq!(t.add(b"__TEXT"), 1);
    assert_eq!(t.add(b"a\0b"), 15);
    assert_eq!(t.add(b"a"), 19);
    assert_eq!(t.data(), b"\0__TEXT\0__text\0a\0b\0a\0");
}

#[test]
fn the_hash_of_a_functions_bytes_is_fnv_1a() {
    assert_eq!(code_hash(b""), 0xcbf2_9ce4_8422_2325);
    assert_eq!(code_hash(b"a"), 0xaf63_dc4c_8601_ec8c);
    assert_eq!(code_hash(b"foobar"), 0x8594_4171_f739_67e8);
}

#[test]
fn a_slot_is_found_in_the_payload_of_the_segment_that_holds_all_four_of_its_bytes() {
    let segments = [
        SegmentRecord { vmaddr: 0x1000, vmsize: 0x2000, data_off: 0, data_size: 0x100, prot: 5, name_off: 1 },
        SegmentRecord { vmaddr: 0x3000, vmsize: 0x1000, data_off: 0x100, data_size: 0x40, prot: 3, name_off: 8 },
    ];
    assert_eq!(payload_offset(&segments, 0x1000), Some(0));
    assert_eq!(payload_offset(&segments, 0x10fc), Some(0xfc));
    assert_eq!(payload_offset(&segments, 0x10fd), None);
    assert_eq!(payload_offset(&segments, 0x1100), None);
    assert_eq!(payload_offset(&segments, 0x303c), Some(0x13c));
    assert_eq!(payload_offset(&segments, 0xfff), None);
    assert_eq!(payload_offset(&[], 0x1000), None);
}

#[test]
fn a_slot_whose_end_is_past_the_last_address_is_in_no_payload_that_ends_before_it() {
    // The last page of the address space, with a payload over the first half of it. The word at
    // 0xFFFFFFFE ends at 0x1_0000_0002, which 32 bits count as 2.
    let top = |data_size| SegmentRecord {
        vmaddr: 0xFFFF_F000,
        vmsize: 0x1000,
        data_off: 0x40,
        data_size,
        prot: 3,
        name_off: 1,
    };
    assert_eq!(payload_offset(&[top(0x800)], 0xFFFF_FFFE), None);
    assert_eq!(payload_offset(&[top(0x800)], 0xFFFF_FFFC), None);
    assert_eq!(payload_offset(&[top(0x800)], 0xFFFF_F7FD), None);
    assert_eq!(payload_offset(&[top(0x800)], 0xFFFF_F7FC), Some(0x40 + 0x7FC));
    // And a payload that reaches the last address holds its last word, and no word that hangs over
    // the end: its own end is 0x1_0000_0000, which 32 bits count as 0.
    assert_eq!(payload_offset(&[top(0x1000)], 0xFFFF_FFFC), Some(0x40 + 0xFFC));
    assert_eq!(payload_offset(&[top(0x1000)], 0xFFFF_FFFD), None);
    assert_eq!(payload_offset(&[top(0x1000)], 0xFFFF_FFFE), None);
    assert_eq!(payload_offset(&[top(0x1000)], 0xFFFF_F000), Some(0x40));
}

#[test]
fn what_the_build_asks_of_a_binary() {
    let code: Vec<u8> = (0..0x40u32).map(|i| (i * 7 + 3) as u8).collect();
    let symbols = [
        ("_first", 0x0f, 1, 0x0008, 0x4200u32),
        ("_stand_in", 0x0e, 1, 0x0008, 0x4210),
        ("_stand_in", 0x0e, 1, 0, 0x4220),
        ("_last", 0x0f, 1, 0, 0x4240),
        ("_stab", 0xe4, 1, 0, 0x4230),
    ];
    let file = binary(0, &symbols, &code);
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!(vm_span(&mo), Some((0x4000, 0x5000)));
    let named = |n: i32| library_name(&mo, LibraryOrdinal::from(n)).into_owned();
    assert_eq!(named(0), b"self");
    assert_eq!(named(-1), b"main-executable");
    assert_eq!(named(-2), b"flat-namespace");
    assert_eq!(named(1), b"ordinal1");
    assert_eq!(named(-3), b"ordinal-3");
    assert_eq!(named(i32::MAX), b"ordinal2147483647");
    assert_eq!(named(i32::MIN), b"ordinal-2147483648");
    // A library the image links is named by the last component of its path.
    let linking = MachO { dylibs: vec![&b"/usr/lib/libSystem.B.dylib"[..], &b"libbare.dylib"[..]], ..MachO::default() };
    let linked = |n: i32| library_name(&linking, LibraryOrdinal::from(n)).into_owned();
    assert_eq!(
        (linked(1), linked(2), linked(3)),
        (b"libSystem.B.dylib".to_vec(), b"libbare.dylib".to_vec(), b"ordinal3".to_vec())
    );

    // By name, the first of a repeated name; and by the bytes between two starts.
    assert_eq!(mo.function_starts, [0x4200, 0x4210, 0x4220, 0x4240]);
    let names = [StandinName { symbol: b"_stand_in", id: 7 }, StandinName { symbol: b"_absent", id: 8 }];
    let codes = [
        StandinCode { hash: code_hash(&code[0x20..0x40]), size: 0x20, id: 9 },
        StandinCode { hash: code_hash(&code[..0x10]), size: 0x10, id: 10 },
        StandinCode { hash: 1, size: 0x10, id: 11 },
    ];
    assert_eq!(
        substitutions_in(&mo, &names, &codes),
        [
            StandinEntry { addr: 0x4201, id: 10 },
            StandinEntry { addr: 0x4211, id: 7 },
            StandinEntry { addr: 0x4220, id: 9 },
        ]
    );
    assert_eq!(substitution_count_for(&file, &names, &codes).expect("a count"), 3);
    assert_eq!(substitution_count_for(&file, &[], &[]).expect("a count"), 0);
    assert_eq!(
        substitution_count_for(&file[..20], &names, &codes).expect_err("refused").text(),
        "file too small to be Mach-O"
    );
    assert!(local_definitions(&mo).expect("slots").is_empty());
}

#[test]
fn an_images_header_is_of_the_executable_whose_numbers_it_has() {
    let file = binary(0, &[], &[]);
    let of = |subtype: u32, entry, vm_base, vm_size, file: &[u8]| {
        image_header_is_of(&BuiltFrom { subtype: std::num::NonZeroU32::new(subtype), entry, vm_base, vm_size }, file)
    };
    assert_eq!(of(9, 0x4100, 0x4000, 0x1000, &file), Some(true));
    // An image from before the subtype was written says none, which is of any slice.
    assert_eq!(of(0, 0x4100, 0x4000, 0x1000, &file), Some(true));
    assert_eq!(of(6, 0x4100, 0x4000, 0x1000, &file), Some(false));
    assert_eq!(of(9, 0x4102, 0x4000, 0x1000, &file), Some(false));
    assert_eq!(of(9, 0x4100, 0x8000, 0x1000, &file), Some(false));
    assert_eq!(of(9, 0x4100, 0x4000, 0x2000, &file), Some(false));
    // A file nothing can be read off says nothing either way.
    assert_eq!(of(9, 1, 2, 3, &file[..100]), None);
    assert_eq!(of(9, 1, 2, 3, &[]), None);
}

#[test]
fn only_a_binary_with_a_prebound_slice_is_read_for_its_prebinding() {
    assert_eq!(prebinding_fixes_for(&binary(0, &[], &[])), Ok(0));
    assert_eq!(prebinding_fixes_for(&binary(0x10, &[], &[])), Ok(0));
    assert_eq!(prebinding_fixes_for(&[]), Ok(0));
    assert_eq!(prebinding_fixes_for(&[0xCA, 0xFE, 0xBA, 0xBE, 0xFF, 0xFF, 0xFF, 0xFF]), Ok(0));
    // A prebound header on a file that does not parse is a refusal, which the launcher counts as none.
    let mut cut = binary(0x10, &[], &[]);
    cut.truncate(40);
    assert_eq!(prebinding_fixes_for(&cut).map_err(|e| e.into_text()), Err("name field past end of file".into()));
}

/// An image of nothing: a header whose tables are all empty and sit at its end.
fn empty_image() -> Vec<u8> {
    let mut out = MAGIC.to_vec();
    w(&mut out, IMAGE_VERSION);
    out.resize(HEADER_SIZE, 0);
    out
}

fn set(image: &mut [u8], word: usize, v: u32) {
    image[8 + word * 4..8 + word * 4 + 4].copy_from_slice(&v.to_le_bytes());
}

#[test]
fn an_image_is_refused_in_the_loaders_words_and_for_what_it_let_through() {
    assert_eq!(check(&empty_image()), Ok(()));
    assert_eq!(check(&empty_image()[..127]), Err("image truncated".into()));
    let mut image = empty_image();
    image[0] = b'X';
    assert_eq!(check(&image), Err("bad magic (not an .i32 image)".into()));
    let mut image = empty_image();
    set(&mut image, 0, 4);
    assert_eq!(check(&image), Err("image version 4, expected 5".into()));

    // n_seg and off_seg, n_code and off_code, n_pcmap and off_pcmap.
    for (count, off, n, at) in [(5, 6, 1u32, 128u32), (17, 18, 1, 120), (20, 21, 0x4000_0000, 0), (16, 15, 2, 127)] {
        let mut image = empty_image();
        set(&mut image, count, n);
        set(&mut image, off, at);
        assert_eq!(check(&image), Err("image tables out of bounds".into()), "words {count} and {off}");
    }

    // What the C++ opens and then reads past the end of: the exports, the rebases, a segment's
    // payload, a string with no end.
    for (count, off) in [(22, 23), (24, 25)] {
        let mut image = empty_image();
        set(&mut image, count, 3);
        set(&mut image, off, 120);
        assert_eq!(check(&image), Err("image tables out of bounds".into()), "words {count} and {off}");
    }
    let mut image = empty_image();
    set(&mut image, 5, 1);
    set(&mut image, 6, HEADER_SIZE as u32);
    for v in [0x1000, 0x1000, 152, 8, 5, 0] {
        w(&mut image, v);
    }
    assert_eq!(check(&image), Err("image segment payload out of bounds".into()));
    image.extend_from_slice(&[0; 8]);
    assert_eq!(check(&image), Ok(()));
    // off_str and sz_str: the eight bytes after the segment record.
    set(&mut image, 15, 152);
    set(&mut image, 16, 8);
    assert_eq!(check(&image), Ok(()));
    image[159] = b'x';
    assert_eq!(check(&image), Err("image string table is not terminated".into()));
}

fn record(op: Op, flags: Flags, rd: u8, imm: u32, size: u8) -> [u8; 16] {
    Record { op: op as u16, cond: 0, flags, rd, rn: 0, rm: 0, rs: 0, imm, shift_type: 0, shift_amt: 0, size, extra: 0 }
        .to_bytes()
}

#[test]
fn a_record_is_linear_when_the_next_one_follows_it_in_the_same_set() {
    let (arm, thumb) = (Flags::default(), Flags::THUMB);
    let records = [
        record(Op::Mov, thumb, 0, 0, 2),       // 0 at 0x1000, followed
        record(Op::Add, thumb, 1, 0, 4),       // 1 at 0x1002, a hole after it
        record(Op::Bx, thumb, 0, 0, 2),        // 2 at 0x1008: interworks
        record(Op::Mov, arm, 15, 0, 4),        // 3 at 0x100a: an ARM write to pc
        record(Op::Mov, arm, 2, 0, 4),         // 4 at 0x100e, and the next is Thumb
        record(Op::Mov, thumb, 15, 0, 2),      // 5 at 0x1012: a Thumb write to pc does not interwork
        record(Op::Ldm, thumb, 0, 1 << 15, 2), // 6 at 0x1014: a pop into pc
        record(Op::Ldm, thumb, 0, 1 << 4, 2),  // 7 at 0x1016
        record(Op::Str, thumb, 15, 0, 2),      // 8 at 0x1018: rd is what is stored
        record(Op::Nop, thumb, 0, 0, 2),       // 9 at 0x101a
        record(Op::Ldr, thumb, 15, 0, 2),      // 10 at 0x101c: a load of pc, which names its set in Thumb too
        record(Op::Ldr, thumb, 2, 0, 2),       // 11 at 0x101e: a load of anything else
        record(Op::Nop, thumb, 0, 0, 2),       // 12 at 0x1020, the last
    ];
    let code: Vec<u8> = records.iter().flatten().copied().collect();
    let places = [
        (0u32, 0u32),
        (1, 1),
        (4, 2),
        (5, 3),
        (7, 4),
        (9, 5),
        (10, 6),
        (11, 7),
        (12, 8),
        (13, 9),
        (14, 10),
        (15, 11),
        (16, 12),
    ];
    let mut pcmap = Vec::new();
    for slot in 0..17u32 {
        let idx = places.iter().find(|p| p.0 == slot).map_or(NO_RECORD, |p| p.1);
        w(&mut pcmap, idx);
    }
    // A slot that names a record the image does not have is passed over.
    w(&mut pcmap, 99);
    let mut bits = [0u8; 2];
    linear_next(&code, &pcmap, 0x1000, &mut bits);
    let linear: Vec<u32> = (0..13).filter(|i| bits[i / 8] & (1 << (i % 8)) != 0).map(|i| i as u32).collect();
    assert_eq!(linear, [0, 5, 7, 8, 9, 11]);

    // Nothing is written past the bits there is room for, and nothing is read past the records.
    let mut short = [0u8; 1];
    linear_next(&code[..40], &pcmap, 0x1000, &mut short);
    assert_eq!(short, [0b0000_0001]);
    linear_next(&code, &pcmap, 0x1000, &mut []);
}
