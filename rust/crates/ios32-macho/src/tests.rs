//! The reader against binaries made here, a field at a time.
//!
//! What held this reader to the C++ it was written from was `m32run --macho-diff`, over real binaries
//! and damaged ones, and what both answered is the record `m32run --macho-frozen` holds it to. These
//! are the sentences and the arithmetic, where a binary small enough to read in a test says what the
//! answer is.

use super::*;

fn w(out: &mut Vec<u8>, v: u32) {
    out.extend_from_slice(&v.to_le_bytes());
}

fn name16(out: &mut Vec<u8>, name: &str) {
    let mut field = [0u8; 16];
    field[..name.len()].copy_from_slice(name.as_bytes());
    out.extend_from_slice(&field);
}

/// A thin 32-bit ARM Mach-O: a header, the commands given, and whatever follows them.
fn thin(subtype: u32, flags: u32, commands: &[Vec<u8>], tail: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    w(&mut out, MH_MAGIC);
    w(&mut out, CPU_TYPE_ARM as u32);
    w(&mut out, subtype);
    w(&mut out, 2);
    w(&mut out, commands.len() as u32);
    w(&mut out, commands.iter().map(Vec::len).sum::<usize>() as u32);
    w(&mut out, flags);
    for c in commands {
        out.extend_from_slice(c);
    }
    out.extend_from_slice(tail);
    out
}

fn command(cmd: u32, body: &[u32]) -> Vec<u8> {
    let mut out = Vec::new();
    w(&mut out, cmd);
    w(&mut out, 8 + body.len() as u32 * 4);
    for &v in body {
        w(&mut out, v);
    }
    out
}

/// (sectname, addr, size, offset, flags, reserved1)
type Sect<'s> = (&'s str, u32, u32, u32, u32, u32);

fn segment(name: &str, vmaddr: u32, vmsize: u32, fileoff: u32, filesize: u32, sects: &[Sect]) -> Vec<u8> {
    let mut out = Vec::new();
    w(&mut out, LC_SEGMENT);
    w(&mut out, 56 + sects.len() as u32 * 68);
    name16(&mut out, name);
    for v in [vmaddr, vmsize, fileoff, filesize, 7, 5, sects.len() as u32, 0] {
        w(&mut out, v);
    }
    for &(sectname, addr, size, offset, flags, reserved1) in sects {
        name16(&mut out, sectname);
        name16(&mut out, name);
        for v in [addr, size, offset, 2, 0, 0, flags, reserved1, 0] {
            w(&mut out, v);
        }
    }
    out
}

fn refusal(file: &[u8]) -> (String, bool) {
    let e = MachO::parse(file).expect_err("the file is refused");
    (e.text().to_owned(), matches!(e, Error::Guarded(_)))
}

fn fat(slices: &[(i32, u32, Vec<u8>)]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&FAT_MAGIC.to_be_bytes());
    out.extend_from_slice(&(slices.len() as u32).to_be_bytes());
    let mut at = 8 + slices.len() * 20;
    for (cpu, sub, body) in slices {
        for v in [*cpu as u32, *sub, at as u32, body.len() as u32, 0] {
            out.extend_from_slice(&v.to_be_bytes());
        }
        at += body.len();
    }
    for (_, _, body) in slices {
        out.extend_from_slice(body);
    }
    out
}

#[test]
fn a_zero_is_written_without_a_prefix_as_printf_writes_it() {
    assert_eq!(hex(0), "0");
    assert_eq!(hex(0x1c), "0x1c");
    assert_eq!(hex(u64::MAX), "0xffffffffffffffff");
}

#[test]
fn a_file_that_is_no_32_bit_mach_o_is_refused_in_the_importers_words() {
    assert_eq!(refusal(&[0; 27]), ("file too small to be Mach-O".into(), false));
    assert_eq!(refusal(&[0; 28]).0, "not a little-endian 32-bit Mach-O (magic=0)");
    let mut sixty_four = vec![0u8; 32];
    sixty_four[..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    sixty_four[4..8].copy_from_slice(&0x0100_000Cu32.to_le_bytes());
    assert_eq!(
        refusal(&sixty_four).0,
        "this is a 64-bit Mach-O (arm64); Purple Emulator runs armv6, armv7 and armv7s apps only"
    );
    sixty_four[4..8].copy_from_slice(&0x0100_0012u32.to_le_bytes());
    sixty_four[8..12].copy_from_slice(&0x8000_0002u32.to_le_bytes());
    assert_eq!(
        refusal(&sixty_four).0,
        "this is a 64-bit Mach-O (cpu16777234.-2147483646); Purple Emulator runs armv6, armv7 and armv7s apps only"
    );
}

#[test]
fn a_command_cut_short_names_where_the_read_ran_out() {
    let mut file = thin(9, 0, &[command(LC_SYMTAB, &[0, 0, 0, 0])], &[]);
    file.truncate(28 + 8 + 6);
    // Within the command, as the C++ counts it: the command's own window, clamped to the file.
    assert_eq!(refusal(&file).0, "read past end of file at 0xc");
    file.truncate(28 + 2);
    assert_eq!(refusal(&file).0, "read past end of file at 0x1c");
    let uuid = thin(9, 0, &[command(LC_UUID, &[1, 2, 3])], &[]);
    assert_eq!(refusal(&uuid).0, "truncated LC_UUID");
}

#[test]
fn the_fields_of_a_thin_image_are_read_off_its_commands() {
    let mut dylib = command(LC_LOAD_DYLIB, &[24, 0, 0, 0]);
    dylib.extend_from_slice(b"/usr/lib/libSystem.B.dylib\0\0");
    let whole = dylib.len() as u32;
    dylib[4..8].copy_from_slice(&whole.to_le_bytes());
    let mut thread = vec![0u32; 2 + 17];
    thread[2 + 15] = 0x2f00;
    let commands = [
        segment("__PAGEZERO", 0, 0x1000, 0, 0, &[]),
        segment("__TEXT", 0x1000, 0x1000, 0, 0x400, &[("__text", 0x1200, 0x40, 0x200, 0x8000_0400, 0)]),
        dylib,
        command(LC_UUID, &[0x0403_0201, 0x0807_0605, 0x0c0b_0a09, 0x100f_0e0d]),
        command(LC_VERSION_MIN_IPHONEOS, &[0x0004_0301, 0x0006_0100]),
        command(LC_ENCRYPTION_INFO, &[0x1000, 0x1000, 1]),
        command(LC_UNIXTHREAD, &thread),
    ];
    let mut file = thin(0x0100_0009, 0x85, &commands, &[]);
    file.resize(0x400, 0);
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!(mo.arch(), "armv7");
    assert_eq!((mo.filetype, mo.ncmds, mo.flags), (2, 7, 0x85));
    assert_eq!(mo.segments.len(), 2);
    assert_eq!(mo.segments[1].segname, b"__TEXT");
    assert_eq!((mo.segments[1].vmaddr, mo.segments[1].filesize, mo.segments[1].initprot), (0x1000, 0x400, 5));
    assert_eq!(mo.sections.len(), 1);
    assert_eq!((mo.sections[0].sectname, mo.sections[0].segname), (&b"__text"[..], &b"__TEXT"[..]));
    assert_eq!((mo.sections[0].addr, mo.sections[0].offset, mo.sections[0].align), (0x1200, 0x200, 2));
    assert_eq!(mo.dylibs, [&b"/usr/lib/libSystem.B.dylib"[..]]);
    assert_eq!(mo.uuid, Some([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]));
    assert_eq!(mo.encryption, Some(Encryption { cryptid: 1 }));
    assert_eq!((mo.symtab, mo.dysymtab, mo.dyld_info), (None, None, None));
    assert_eq!((mo.function_starts_table, mo.data_in_code_table), (None, None));
    assert_eq!((mo.min_os.as_str(), mo.sdk.as_str()), ("4.3.1", "6.1.0"));
    assert!(mo.is_encrypted());
    assert_eq!(mo.entry, 0x2f00);
    assert_eq!(mo.function_starts_source.name(), "none");
    assert!(mo.fat_archs.is_empty() && mo.slice_note.is_none() && mo.install_name.is_none());
    assert_eq!(mo.data.as_ptr(), file.as_ptr());

    // The words at an address: the file's where the segment has them, nought past its payload,
    // nothing where no segment maps it or only __PAGEZERO does.
    assert_eq!(mo.read_u32(0x1000), Ok(MH_MAGIC));
    assert_eq!(mo.read_u32(0x1800), Ok(0));
    assert_eq!(mo.read_u32(0x800), Err(Unmapped(0x800)));
    assert_eq!(mo.read_u32(0x2000), Err(Unmapped(0x2000)));
}

#[test]
fn an_lc_main_entry_is_an_offset_from_the_segment_that_maps_the_header() {
    let commands = [
        segment("__PAGEZERO", 0, 0x4000, 0, 0, &[]),
        segment("__TEXT", 0x4000, 0x1000, 0, 0x100, &[]),
        command(LC_MAIN, &[0x0b51, 0, 0, 0]),
    ];
    let mo_file = thin(9, 0, &commands, &[]);
    assert_eq!(MachO::parse(&mo_file).expect("it reads").entry, 0x4b51);
}

#[test]
fn a_name_that_runs_past_its_command_is_read_to_its_nul_and_one_past_the_file_is_refused() {
    let mut id = command(LC_ID_DYLIB, &[24, 0, 0, 0]);
    id.extend_from_slice(b"@exe");
    id[4..8].copy_from_slice(&28u32.to_le_bytes());
    let file = thin(9, 0, &[id.clone()], b"cutable_path/lib.dylib\0");
    assert_eq!(MachO::parse(&file).expect("it reads").install_name, Some(&b"@executable_path/lib.dylib"[..]));
    let open = thin(9, 0, &[id], b"cutable");
    assert_eq!(refusal(&open).0, "unterminated string at 0x34");
}

#[test]
fn the_best_slice_that_can_be_used_is_the_one_read() {
    let v6 = thin(6, 0, &[segment("__TEXT", 0x1000, 0x1000, 0, 0, &[])], &[]);
    let v7 = thin(9, 0, &[segment("__TEXT", 0x2000, 0x1000, 0, 0, &[])], &[]);
    let v7s = thin(11, 0, &[segment("__TEXT", 0x3000, 0x1000, 0, 0, &[])], &[]);
    // armv7s, then armv7, then armv6, whatever order the container lists them in.
    let all = fat(&[(CPU_TYPE_ARM, 6, v6.clone()), (CPU_TYPE_ARM, 9, v7.clone()), (CPU_TYPE_ARM, 11, v7s.clone())]);
    let mo = MachO::parse(&all).expect("it reads");
    assert_eq!((mo.arch().as_str(), mo.segments[0].vmaddr), ("armv7s", 0x3000));
    assert_eq!(mo.fat_archs, ["armv6", "armv7", "armv7s"]);
    assert!(mo.slice_note.is_none());
    let both = fat(&[(CPU_TYPE_ARM, 11, v7s.clone()), (CPU_TYPE_ARM, 9, v7.clone())]);
    assert_eq!(MachO::parse(&both).expect("it reads").arch(), "armv7s");
    let older = fat(&[(CPU_TYPE_ARM, 6, v6.clone()), (CPU_TYPE_ARM, 9, v7.clone())]);
    assert_eq!(MachO::parse(&older).expect("it reads").arch(), "armv7");
    let oldest = fat(&[(CPU_TYPE_ARM, 6, v6.clone()), (CPU_TYPE_ARM, 11, v7s)]);
    assert_eq!(MachO::parse(&oldest).expect("it reads").arch(), "armv7s");

    // The slice the container calls armv7 is cut short; the armv6 beside it is the app.
    let cut = fat(&[(CPU_TYPE_ARM, 9, v7[..40].to_vec()), (CPU_TYPE_ARM, 6, v6.clone())]);
    let mo = MachO::parse(&cut).expect("it reads");
    assert_eq!(mo.arch(), "armv6");
    assert_eq!(
        mo.slice_note.as_deref(),
        Some("the armv7 slice cannot be read (name field past end of file); the armv6 slice is used")
    );

    // A slice still encrypted is passed over, and taken when there is no other so that the refusal
    // can name it.
    let locked = thin(9, 0, &[command(LC_ENCRYPTION_INFO, &[0, 0, 1])], &[]);
    let passed = fat(&[(CPU_TYPE_ARM, 9, locked.clone()), (CPU_TYPE_ARM, 6, v6)]);
    let mo = MachO::parse(&passed).expect("it reads");
    assert_eq!(mo.slice_note.as_deref(), Some("the armv7 slice is still encrypted; the armv6 slice is used"));
    let alone = fat(&[(CPU_TYPE_ARM, 9, locked)]);
    let mo = MachO::parse(&alone).expect("it reads");
    assert!(mo.is_encrypted() && mo.slice_note.is_none());
    assert_eq!(mo.fat_archs, ["armv7"]);
}

#[test]
fn a_universal_binary_with_nothing_to_read_says_what_it_holds() {
    let none = fat(&[(0x0100_000C, 0, vec![0; 32]), (0x0100_0007, 3, vec![0; 32])]);
    assert_eq!(
        refusal(&none).0,
        "no 32-bit ARM slice in this universal binary (it holds arm64, x86_64); Purple Emulator runs armv6, armv7 and \
         armv7s apps only"
    );
    let mut past = fat(&[(CPU_TYPE_ARM, 9, vec![0; 64])]);
    past.truncate(60);
    assert_eq!(refusal(&past).0, "fat slice armv7 runs past the file");
    let short = fat(&[(CPU_TYPE_ARM, 9, vec![0; 8])]);
    assert_eq!(refusal(&short).0, "file too small to be Mach-O");
}

#[test]
fn a_slice_that_is_its_own_container_is_refused_and_not_followed() {
    // One slice, the whole file: the C++ reads it by calling itself, for as long as it has stack.
    let mut own = Vec::new();
    for v in [FAT_MAGIC, 1, CPU_TYPE_ARM as u32, 9, 0, 48, 0] {
        own.extend_from_slice(&v.to_be_bytes());
    }
    own.resize(48, 0);
    assert_eq!(refusal(&own), ("a slice of this universal binary is itself a universal binary".into(), true));
}

#[test]
fn a_command_of_no_size_is_read_once_however_many_the_header_says_follow() {
    // A command the reader has no use for, of no size, under a count of thousands of millions: the
    // C++ reads it that many times and each time learns nothing. Once is the same answer.
    let unknown = command(0x7f, &[]);
    let mut file = thin(9, 0, &[segment("__TEXT", 0x1000, 0x1000, 0, 0, &[]), unknown], &[]);
    file[16..20].copy_from_slice(&0xFFFF_FFF0u32.to_le_bytes());
    let at = 28 + 56 + 4;
    file[at..at + 4].copy_from_slice(&0u32.to_le_bytes());
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!((mo.ncmds, mo.segments.len()), (0xFFFF_FFF0, 1));
    // One the reader does read is refused the first time, where its body is not there.
    file[at - 4..at].copy_from_slice(&LC_SYMTAB.to_le_bytes());
    assert_eq!(refusal(&file).0, "read past end of file at 0x8");
}

#[test]
fn the_variable_length_integers_are_read_as_dyld_reads_them() {
    let bytes = [0xe5, 0x8e, 0x26, 0x7f, 0x80, 0x7f];
    let mut c = Cursor::new(View(&bytes));
    assert_eq!(c.uleb128().expect("a value"), 624_485);
    assert_eq!(c.sleb128().expect("a value"), -1);
    assert_eq!(c.sleb128().expect("a value"), -128);
    assert_eq!((c.pos(), c.at_end()), (6, true));
    assert_eq!(c.uleb128().expect_err("the end").text(), "read past end of file at 0x6");
    let long = [0x80u8; 11];
    assert_eq!(Cursor::new(View(&long)).uleb128().expect_err("too long").text(), "oversized ULEB128");
    assert_eq!(Cursor::new(View(&long)).sleb128().expect_err("too long").text(), "oversized SLEB128");
    // Ten bytes are a value, the tenth keeping its lowest bit.
    let ten = [0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7f];
    assert_eq!(Cursor::new(View(&ten)).uleb128().expect("a value"), 1 << 63);
    // A place within a window is counted from the window's start, in a refusal too.
    let mut at = Cursor::at(View(&bytes[..4]), 3);
    assert_eq!(at.u8().expect("a byte"), 0x7f);
    assert_eq!(at.u16().expect_err("the end").text(), "read past end of file at 0x4");
}

#[test]
fn a_label_of_the_trie_runs_to_its_nul_or_to_the_end() {
    let mut c = Cursor::new(View(b"_a\0_bc"));
    assert_eq!(c.to_nul(), b"_a");
    assert_eq!(c.pos(), 3);
    assert_eq!(c.to_nul(), b"_bc");
    assert_eq!((c.pos(), c.at_end()), (6, true));
    assert_eq!(c.to_nul(), b"");
    c.skip(10);
    assert_eq!((c.to_nul(), c.pos()), (&b""[..], 16));
}

/// An image with LC_DYLD_INFO whose five streams are the bytes given, after two segments.
fn with_dyld_info(rebase: &[u8], bind: &[u8], weak: &[u8], lazy: &[u8], export: &[u8]) -> Vec<u8> {
    let streams = [rebase, bind, weak, lazy, export];
    let head = 28 + 56 * 2 + 48;
    let mut words = Vec::new();
    let mut at = head;
    for s in streams {
        words.push(at as u32);
        words.push(s.len() as u32);
        at += s.len();
    }
    let commands = [
        segment("__TEXT", 0x1000, 0x1000, 0, 0x100, &[]),
        segment("__DATA", 0x2000, 0x1000, 0, at as u32, &[]),
        command(LC_DYLD_INFO_ONLY, &words),
    ];
    let mut file = thin(9, 0, &commands, &[]);
    assert_eq!(file.len(), head);
    for s in streams {
        file.extend_from_slice(s);
    }
    // Room for the addresses the streams name: a stream that names more than the file has bytes is
    // refused, and these name a few dozen.
    file.resize(file.len() + 64, 0);
    file
}

#[test]
fn the_rebase_stream_is_followed_opcode_by_opcode() {
    // type 1; segment 1 offset 0x10; one; three more; skip 8 then one; two skipping 4; add 0x100; one.
    let stream = [0x11, 0x21, 0x10, 0x51, 0x53, 0x42, 0x51, 0x82, 0x02, 0x04, 0x31, 0x80, 0x02, 0x71, 0x04, 0x00, 0x51];
    let file = with_dyld_info(&stream, &[], &[], &[], &[]);
    let mo = MachO::parse(&file).expect("it reads");
    let got: Vec<u32> = mo.rebases().expect("rebases").iter().map(|r| r.address).collect();
    assert_eq!(got, [0x2010, 0x2014, 0x2018, 0x201c, 0x2028, 0x202c, 0x2034, 0x213c]);
    assert!(mo.rebases().expect("rebases").iter().all(|r| r.kind == 1));

    let bad = with_dyld_info(&[0x90], &[], &[], &[], &[]);
    assert_eq!(MachO::parse(&bad).expect("it reads").rebases().expect_err("refused").text(), "bad rebase opcode 0x90");
    let seg = with_dyld_info(&[0x25, 0x00, 0x50], &[], &[], &[], &[]);
    assert_eq!(MachO::parse(&seg).expect("it reads").rebases().expect_err("refused").text(), "rebase names segment 5");
    // 2^63 times: refused here, and made one by one by the C++ until there is no memory left.
    let many = with_dyld_info(
        &[0x21, 0x00, 0x60, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01],
        &[],
        &[],
        &[],
        &[],
    );
    let e = MachO::parse(&many).expect("it reads").rebases().expect_err("refused");
    assert_eq!(e, Error::Guarded("the rebase stream names more addresses than the file has bytes".into()));
}

#[test]
fn the_three_bind_streams_are_read_in_order_with_what_each_says_of_its_binds() {
    // ordinal 2, _a (weak import), segment 1 offset 8, addend -4, bind; _b ordinal -2, bind + skip 4.
    let bind = [0x12, 0x41, b'_', b'a', 0, 0x71, 0x08, 0x60, 0x7c, 0x90, 0x3e, 0x40, b'_', b'b', 0, 0xb1, 0x00];
    let weak = [0x40, b'_', b'w', 0, 0x71, 0x40, 0x90];
    // A lazy stream ends each entry with DONE and goes on.
    let lazy = [
        0x71, 0x80, 0x01, 0x11, 0x40, b'_', b'l', 0, 0x90, 0x00, 0x71, 0x84, 0x01, 0x20, 0x90, 0x02, 0x40, b'_', b'm',
        0, 0x90, 0x00,
    ];
    let file = with_dyld_info(&[], &bind, &weak, &lazy, &[]);
    let mo = MachO::parse(&file).expect("it reads");
    let binds = mo.binds().expect("binds");
    type Said<'s> = (u32, &'s [u8], i32, i64, u32, BindKind);
    let said: Vec<Said> =
        binds.iter().map(|b| (b.address, b.symbol, i32::from(b.library_ordinal), b.addend, b.flags, b.kind)).collect();
    assert_eq!(
        said,
        [
            (0x2008, &b"_a"[..], 2, -4, 1, BindKind::Regular),
            (0x200c, &b"_b"[..], -2, -4, 0, BindKind::Regular),
            (0x2040, &b"_w"[..], 0, 0, 0, BindKind::Weak),
            (0x2080, &b"_l"[..], 1, 0, 0, BindKind::Lazy),
            (0x2084, &b"_m"[..], 0x110, 0, 0, BindKind::Lazy),
        ]
    );
    assert!(binds.iter().all(|b| b.bind_type == BIND_TYPE_POINTER && b.definition.is_none()));

    let bad = with_dyld_info(&[], &[0xd0], &[], &[], &[]);
    assert_eq!(MachO::parse(&bad).expect("it reads").binds().expect_err("refused").text(), "bad bind opcode 0xd0");
    let seg = with_dyld_info(&[], &[], &[0x79, 0x00, 0x90], &[], &[]);
    assert_eq!(MachO::parse(&seg).expect("it reads").binds().expect_err("refused").text(), "bind names segment 9");
    let open = with_dyld_info(&[], &[], &[], &[0x40, b'_', b'x'], &[]);
    assert_eq!(
        MachO::parse(&open).expect("it reads").binds().expect_err("refused").text(),
        "unterminated string at 0x1"
    );
    // 2^32 times. The binds are read as the binary is opened, for the Objective-C metadata's sake,
    // so it is the open that refuses.
    let many = with_dyld_info(&[], &[0x71, 0x00, 0xc0, 0xff, 0xff, 0xff, 0xff, 0x0f, 0x00], &[], &[], &[]);
    assert_eq!(refusal(&many), ("the bind stream names more addresses than the file has bytes".into(), true));
}

#[test]
fn the_export_trie_gives_its_names_sorted_and_a_trie_with_a_loop_is_refused() {
    let trie = [
        0x00, 0x02, b'_', b'b', 0, 10, b'_', b'a', 0, 14, // the root: no symbol, "_b" at 10, "_a" at 14
        0x02, 0x00, 0x20, 0x00, // "_b": flags 0, address 0x20, no children
        0x02, 0x00, 0x10, 0x01, b'x', 0, 21, // "_a": address 0x10, and "x" at 21
        0x02, 0x08, 0x01, 0x00, // "_ax": a re-export, which publishes no address of this image
    ];
    let file = with_dyld_info(&[], &[], &[], &[], &trie);
    let mo = MachO::parse(&file).expect("it reads");
    let exports = mo.exports().expect("exports");
    let got: Vec<(&[u8], u32)> = exports.iter().collect();
    assert_eq!(got, [(&b"_a"[..], 0x10), (&b"_b"[..], 0x20)]);

    // A child that is its own parent.
    let looped = [0x00, 0x01, b'a', 0, 0x00];
    let e =
        MachO::parse(&with_dyld_info(&[], &[], &[], &[], &looped)).expect("it reads").exports().expect_err("refused");
    assert_eq!(e, Error::Guarded("export trie does not end".into()));
}

/// A classic image: no LC_DYLD_INFO, a symbol table, an indirect table and external relocations.
fn classic(flags: u32) -> Vec<u8> {
    // Laid out after the commands: nlists, strings, indirect entries, relocations, then __DATA.
    let head = 28 + (56 + 68) + (56 + 68 * 2) + 24 + 80;
    let strings = b"\0_ext\0_here\0_weak\0";
    let symoff = head;
    let stroff = symoff + 4 * 12;
    let indoff = stroff + strings.len() + 2;
    let reloff = indoff + 3 * 4;
    let dataoff = reloff + 3 * 8;
    let mut dysymtab = [0u32; 18];
    dysymtab[12] = indoff as u32;
    dysymtab[13] = 3;
    dysymtab[14] = reloff as u32;
    dysymtab[15] = 3;
    let commands = [
        segment("__TEXT", 0x1000, 0x1000, 0, 0x100, &[("__text", 0x1100, 0x100, 0x100, 0x8000_0400, 0)]),
        segment(
            "__DATA",
            0x2000,
            0x1000,
            dataoff as u32,
            0x20,
            &[
                ("__nl_symbol_ptr", 0x2000, 8, dataoff as u32, S_NON_LAZY_SYMBOL_POINTERS, 0),
                ("__la_symbol_ptr", 0x2008, 4, dataoff as u32 + 8, S_LAZY_SYMBOL_POINTERS, 2),
            ],
        ),
        command(LC_SYMTAB, &[symoff as u32, 4, stroff as u32, strings.len() as u32]),
        command(LC_DYSYMTAB, &dysymtab),
    ];
    let mut file = thin(6, flags | MH_TWOLEVEL, &commands, &[]);
    assert_eq!(file.len(), head);
    // _ext: undefined, external, weak reference, library 3. _here: external Thumb in section 1.
    // _weak: external weak definition in section 1. The fourth has no name and is defined here.
    for (strx, n_type, n_sect, n_desc, value) in [
        (1u32, 0x01u8, 0u8, 0x0340u16, 0u32),
        (6, 0x0f, 1, 0x0008, 0x1120),
        (12, 0x0f, 1, 0x0080, 0x1140),
        (0, 0x0f, 1, 0, 0x1160),
    ] {
        w(&mut file, strx);
        file.extend_from_slice(&[n_type, n_sect]);
        file.extend_from_slice(&n_desc.to_le_bytes());
        w(&mut file, value);
    }
    file.extend_from_slice(strings);
    file.extend_from_slice(&[0, 0]);
    // A local pointer, an import, and the lazy pointer's import.
    for v in [INDIRECT_SYMBOL_LOCAL, 0, 0] {
        w(&mut file, v);
    }
    // External relocations against _here, _weak and the nameless one, at 0x200c, 0x2010, 0x2014.
    for (addr, sym) in [(0x200cu32, 1u32), (0x2010, 2), (0x2014, 3)] {
        w(&mut file, addr);
        w(&mut file, sym | (1 << 27) | (2 << 25) | (2 << 28));
    }
    assert_eq!(file.len(), dataoff);
    // The slots: a Thumb function in __text behind the local pointer, nought, the helper, then what
    // each relocation's slot holds.
    for v in [0x1181u32, 0, 0x1100, 0x1121 + 8, 0x1140 + 12, 4] {
        w(&mut file, v);
    }
    file.resize(dataoff + 0x20, 0);
    file
}

#[test]
fn a_classic_image_binds_through_its_indirect_table_and_its_relocations() {
    let file = classic(0);
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!(mo.symbols.len(), 4);
    assert_eq!(mo.indirect_symbols, [INDIRECT_SYMBOL_LOCAL, 0, 0]);
    // Three symbols in a code section, and the local pointer's target, which is Thumb.
    assert_eq!(mo.function_starts, [0x1120, 0x1140, 0x1160, 0x1180]);
    assert_eq!(mo.thumb_functions, [0x1120, 0x1180]);
    assert_eq!(mo.function_starts_source.name(), "LC_SYMTAB + local pointers");

    let binds = mo.binds().expect("binds");
    type Said<'s> = (u32, &'s [u8], i32, i64, u32, BindKind, Option<u32>);
    let said: Vec<Said> = binds
        .iter()
        .map(|b| {
            let ordinal = i32::from(b.library_ordinal);
            (b.address, b.symbol, ordinal, b.addend, b.flags, b.kind, b.definition)
        })
        .collect();
    assert_eq!(
        said,
        [
            (0x2004, &b"_ext"[..], 3, 0, 1, BindKind::Regular, None),
            (0x2008, &b"_ext"[..], 3, 0, 1, BindKind::Lazy, None),
            (0x200c, &b"_here"[..], 0, 0x1129, 0, BindKind::Regular, Some(0x1121)),
            (0x2010, &b"_weak"[..], 0, 0x114c, 0, BindKind::Regular, Some(0x1140)),
            (0x2014, &b""[..], 0, 4, 0, BindKind::Regular, Some(0x1160)),
        ]
    );
    assert_eq!(mo.prebinding_fixes().expect("a count"), 0);

    // Before the trie, the symbol table is where an image publishes: by name, from its first segment.
    let exports = mo.exports().expect("exports");
    let got: Vec<(&[u8], u32)> = exports.iter().collect();
    assert_eq!(got, [(&b"_here"[..], 0x121), (&b"_weak"[..], 0x140)]);
    assert!(mo.rebases().expect("rebases").is_empty());
}

#[test]
fn a_classic_images_last_two_ordinals_are_no_librarys() {
    use LibraryOrdinal::{FlatLookup, MainExecutable};
    let mut file = classic(0);
    let head = MachO::parse(&file).expect("it reads").symtab.expect("a symbol table").symbols.offset as usize;
    let mut first = |n_desc: u16, flags: u32| {
        file[head + 6..head + 8].copy_from_slice(&n_desc.to_le_bytes());
        file[24..28].copy_from_slice(&flags.to_le_bytes());
        MachO::parse(&file).expect("it reads").binds().expect("binds")[0].library_ordinal
    };
    assert_eq!(first(0xFD00, MH_TWOLEVEL), LibraryOrdinal::from(253));
    assert_eq!(first(0xFE00, MH_TWOLEVEL), FlatLookup);
    assert_eq!(first(0xFF00, MH_TWOLEVEL), MainExecutable);
    // One that was linked flat names none.
    assert_eq!((first(0x0300, 0), first(0, 0)), (FlatLookup, FlatLookup));
}

#[test]
fn a_classic_library_says_which_of_its_pointers_are_into_itself() {
    let mut file = classic(0);
    let mo = MachO::parse(&file).expect("it reads");
    // The pointer the indirect table calls local.
    assert_eq!(mo.classic_rebases().expect("rebases"), [0x2000]);
    // With local relocations: a pointer in section 1; the local pointer again, which is one all the
    // same; a scattered one at 0x201c; and what is no pointer of the library's -- two bytes, an
    // absolute one, a scattered half of an address.
    let at = file.len() as u32;
    let relocations = [
        (0x2018u32, 1u32 | (2 << 25)),
        (0x2000, 1 | (2 << 25)),
        (0x8000_0000 | (2 << 28) | 0x201c, 0x1100),
        (0x2010, 1 | (1 << 25)),
        (0x2014, 2 << 25),
        (0x8000_0000 | (2 << 28) | (4 << 24) | 0x2010, 0x1100),
    ];
    for (addr, info) in relocations {
        w(&mut file, addr);
        w(&mut file, info);
    }
    // locreloff and nlocrel are the last two words of LC_DYSYMTAB, the last command.
    let end = 28 + (56 + 68) + (56 + 68 * 2) + 24 + 80;
    file[end - 8..end - 4].copy_from_slice(&at.to_le_bytes());
    file[end - 4..end].copy_from_slice(&(relocations.len() as u32).to_le_bytes());
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!(mo.classic_rebases().expect("rebases"), [0x2000, 0x2018, 0x201c]);
    // One with a rebase stream says it there.
    let streamed = with_dyld_info(&[0x00], &[], &[], &[], &[]);
    assert!(MachO::parse(&streamed).expect("it reads").classic_rebases().expect("rebases").is_empty());
}

#[test]
fn a_prebound_slot_is_read_as_dyld_reads_it() {
    let file = classic(MH_PREBOUND);
    let mo = MachO::parse(&file).expect("it reads");
    let addends: Vec<i64> = mo.binds().expect("binds").iter().map(|b| b.addend).collect();
    // The slot less the symbol and its Thumb bit; a weak definition's the same where the slot points
    // into its section; the slot less the symbol.
    assert_eq!(addends, [0, 0, 8, 12, 4 - 0x1160]);
    assert_eq!(mo.prebinding_fixes().expect("a count"), 3);
}

#[test]
fn function_starts_come_from_their_command_where_there_is_one() {
    let head = 28 + 56 + 16;
    let commands = [segment("__TEXT", 0x4000, 0x1000, 0, 0x100, &[]), command(LC_FUNCTION_STARTS, &[head as u32, 5])];
    let file = thin(9, 0, &commands, &[0x90, 0x01, 0x11, 0x20, 0x00]);
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!(mo.function_starts, [0x4090, 0x40a0, 0x40c0]);
    assert_eq!(mo.thumb_functions, [0x40a0, 0x40c0]);
    assert_eq!(mo.function_starts_source.name(), "LC_FUNCTION_STARTS");
}

#[test]
fn a_function_starts_command_of_no_length_is_kept_and_names_no_start() {
    let commands = [segment("__TEXT", 0x4000, 0x1000, 0, 0x100, &[]), command(LC_FUNCTION_STARTS, &[0x60, 0])];
    let file = thin(9, 0, &commands, &[]);
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!(mo.function_starts_table, Some(FileRange { offset: 0x60, size: 0 }));
    assert!(mo.function_starts.is_empty());
    assert_eq!(mo.function_starts_source.name(), "none");
}

#[test]
fn the_commands_kept_are_read_by_name_a_word_at_a_time() {
    let words: Vec<u32> = (1..=18).collect();
    let commands =
        [command(LC_DYSYMTAB, &words), command(LC_DYLD_INFO, &words[..10]), command(LC_DATA_IN_CODE, &[0x40, 0])];
    let file = thin(9, 0, &commands, &[]);
    let mo = MachO::parse(&file).expect("it reads");
    let run = |first, count| SymbolRun { first, count };
    let table = |offset, count| Table { offset, count };
    assert_eq!(
        mo.dysymtab,
        Some(Dysymtab {
            local_symbols: run(1, 2),
            defined_external_symbols: run(3, 4),
            undefined_symbols: run(5, 6),
            contents: table(7, 8),
            modules: table(9, 10),
            referenced_symbols: table(11, 12),
            indirect_symbols: table(13, 14),
            external_relocations: table(15, 16),
            local_relocations: table(17, 18),
        })
    );
    let range = |offset, size| FileRange { offset, size };
    assert_eq!(
        mo.dyld_info,
        Some(DyldInfo {
            rebase: range(1, 2),
            bind: range(3, 4),
            weak_bind: range(5, 6),
            lazy_bind: range(7, 8),
            export: range(9, 10),
        })
    );
    assert_eq!(mo.data_in_code_table, Some(range(0x40, 0)));
    assert!(mo.dice.is_empty() && mo.symtab.is_none() && mo.encryption.is_none() && !mo.is_encrypted());

    // Cut short, each is refused at the first word that is not there, by its offset in the command.
    let mut short = command(LC_DYSYMTAB, &words[..5]);
    short.extend_from_slice(&[0, 0]);
    let at = short.len() as u32;
    short[4..8].copy_from_slice(&at.to_le_bytes());
    assert_eq!(refusal(&thin(9, 0, &[short], &[])).0, "read past end of file at 0x1c");
    // An encryption command too short for its id is refused at the id, the range before it unread.
    let mut locked = command(LC_ENCRYPTION_INFO, &[0, 0]);
    locked.extend_from_slice(&[1, 0]);
    let at = locked.len() as u32;
    locked[4..8].copy_from_slice(&at.to_le_bytes());
    assert_eq!(refusal(&thin(9, 0, &[locked], &[])).0, "read past end of file at 0x10");
}

#[test]
fn every_byte_of_a_stream_is_an_opcode_or_refused_in_the_cxx_readers_words() {
    use crate::opcodes::{BindOp, RebaseOp};
    for byte in 0..=u8::MAX {
        let rebase = RebaseOp::try_from(byte).map_err(Error::into_text);
        let bind = BindOp::try_from(byte).map_err(Error::into_text);
        assert_eq!(rebase.is_ok(), byte < 0x90, "{byte:#x}");
        assert_eq!(bind.is_ok(), byte < 0xD0, "{byte:#x}");
        if let Err(said) = rebase {
            assert_eq!(said, format!("bad rebase opcode {:#x}", byte & 0xF0));
        }
        if let Err(said) = bind {
            assert_eq!(said, format!("bad bind opcode {:#x}", byte & 0xF0));
        }
    }
    assert_eq!(RebaseOp::try_from(0x5c).ok(), Some(RebaseOp::DoRebaseImmTimes { times: 12 }));
    assert_eq!(BindOp::try_from(0x4f).ok(), Some(BindOp::SetSymbolTrailingFlagsImm { flags: 15 }));
}

#[test]
fn a_library_ordinal_is_every_i32_and_comes_back_the_same() {
    for n in [i32::MIN, -16, -15, -3, -2, -1, 0, 1, 15, 254, 255, 0xFFFF, 0x1_0000, i32::MAX] {
        assert_eq!(i32::from(LibraryOrdinal::from(n)), n);
    }
    assert_eq!(LibraryOrdinal::from(0), LibraryOrdinal::SelfImage);
    assert_eq!(LibraryOrdinal::from(-1), LibraryOrdinal::MainExecutable);
    assert_eq!(LibraryOrdinal::from(-2), LibraryOrdinal::FlatLookup);
    assert_eq!(LibraryOrdinal::from(-3), LibraryOrdinal::UnknownSpecial(-3));
    assert!(matches!(LibraryOrdinal::from(i32::MAX), LibraryOrdinal::Dylib(n) if n.get() == 0x7FFF_FFFF));
    // The special immediate is its four bits sign-extended, nought being the image itself.
    for imm in 0..16u8 {
        let was = if imm != 0 { (u32::from(imm) | 0xF0) as i32 - 0x100 } else { 0 };
        assert_eq!(i32::from(LibraryOrdinal::special(imm)), was);
    }
    // A ULEB128 is cut to 32 bits, so a number past them can come out as a special one.
    let file = with_dyld_info(&[], &[0x20, 0xff, 0xff, 0xff, 0xff, 0x0f, 0x71, 0x00, 0x90], &[], &[], &[]);
    let mo = MachO::parse(&file).expect("it reads");
    assert_eq!(mo.binds().expect("binds")[0].library_ordinal, LibraryOrdinal::MainExecutable);
}

#[test]
fn where_the_starts_came_from_is_one_of_nine_and_never_two_at_once() {
    let inferred = |symtab, objc, local_pointers| StartsSource::Inferred { symtab, objc, local_pointers };
    let names: Vec<&str> = [
        StartsSource::default(),
        inferred(true, false, false),
        inferred(false, true, false),
        inferred(true, true, false),
        inferred(false, false, true),
        inferred(true, false, true),
        inferred(false, true, true),
        inferred(true, true, true),
        StartsSource::FunctionStarts,
    ]
    .into_iter()
    .map(StartsSource::name)
    .collect();
    assert_eq!(
        names,
        [
            "none",
            "LC_SYMTAB",
            "ObjC metadata",
            "LC_SYMTAB + ObjC metadata",
            "local pointers",
            "LC_SYMTAB + local pointers",
            "ObjC metadata + local pointers",
            "LC_SYMTAB + ObjC metadata + local pointers",
            "LC_FUNCTION_STARTS",
        ]
    );
    assert_eq!(StartsSource::default(), inferred(false, false, false));
}

#[test]
fn a_universal_binary_whose_every_slice_is_refused_says_the_first_refusal() {
    let v7 = thin(9, 0, &[segment("__TEXT", 0x2000, 0x1000, 0, 0, &[])], &[]);
    let v6 = thin(6, 0, &[command(LC_UUID, &[1])], &[]);
    let both = fat(&[(CPU_TYPE_ARM, 9, v7[..40].to_vec()), (CPU_TYPE_ARM, 6, v6)]);
    assert_eq!(refusal(&both), ("name field past end of file".into(), false));
}

#[test]
fn an_error_is_its_sentence_whichever_kind_it_is() {
    let refused = Error::Refused("read past end of file at 0x10".into());
    let guarded = Error::Guarded("export trie does not end".into());
    assert_eq!((refused.to_string(), guarded.to_string()), (refused.text().to_owned(), guarded.text().to_owned()));
    let boxed: Box<dyn std::error::Error> = Box::new(guarded);
    assert_eq!(boxed.to_string(), "export trie does not end");
}
