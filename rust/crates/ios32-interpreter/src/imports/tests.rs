// Four checks hold what the host's libm answers to what Apple's answered -- the bridge's record of a
// Mac's, and an iPhone's -- and those are Apple's only; on Linux what only they use is built unused.
#![cfg_attr(not(target_vendor = "apple"), expect(dead_code, reason = "the helpers of the four checks of Apple's libm"))]

use core::sync::atomic::{AtomicBool, AtomicU64};

use super::*;
use crate::state::{ImportTable, StubSection};

/// The window a test runs in: a buffer standing where `m32run --import-cases` put its scratch, so
/// that the addresses in the record are its own.
const AT: u32 = 0xB300_0000;
const SPAN: u32 = 0x4000;
const PAST: u32 = AT + SPAN;
const SP: u32 = AT + 0x3000;

/// What `LibcBridge::call` answered, written by `m32run --import-cases write` before its arms were
/// deleted. See `core/host/m32run/probe_importcases.cpp` for the cases and the line.
const CASES: &str = include_str!("../import_cases.txt");

/// The registers a case does not set, as the probe's `kMarker`.
const MARKER: [u32; 5] = [0xA0A0_A0A0, 0xA1A1_A1A1, 0xA2A2_A2A2, 0xA3A3_A3A3, 0xA4A4_A4A4];

struct Window {
    bytes: Vec<u8>,
}

impl Window {
    fn new() -> Window {
        Window { bytes: layout() }
    }
    fn base(&mut self) -> *mut u8 {
        self.bytes.as_mut_ptr().wrapping_sub(AT as usize)
    }
    fn put(&mut self, at: u32, v: u32) {
        let i = (at - AT) as usize;
        self.bytes[i..i + 4].copy_from_slice(&v.to_le_bytes());
    }
    fn get(&self, at: u32) -> u32 {
        let i = (at - AT) as usize;
        u32::from_le_bytes(self.bytes[i..i + 4].try_into().unwrap())
    }
}

/// The probe's `layout`, byte for byte.
fn layout() -> Vec<u8> {
    let mut m = vec![0u8; SPAN as usize];
    let mut seed: u64 = 0x9E37_79B9_7F4A_7C15;
    for byte in &mut m {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        *byte = (seed >> 56) as u8;
    }
    let mut put = |at: u32, s: &[u8]| {
        let i = (at - AT) as usize;
        m[i..i + s.len()].copy_from_slice(s);
    };
    put(AT + 0x100, b"libSystem/CoreFoundation/32\0");
    put(AT + 0x140, b"libSystem/CoreFoundation/64\0");
    put(AT + 0x180, b"\0");
    put(AT + 0x1c0, b"Hello, World! hello\0");
    put(AT + 0x200, b"World\0");
    put(AT + 0x240, b"abc\0def\0");
    put(AT + 0x280, b"HELLO, WORLD! HELLO\0");
    put(PAST - 5, b"tail!");
    put(AT + 0x1000, b"prefix-\0");
    put(PAST - 13, b"end\0");
    let (reps, objs, cells) = (AT + 0x1800, AT + 0x1c00, AT + 0x2000);
    let words: [&[u8]; 6] = [b"apple", b"apples", b"app\0le", b"banana", b"", b"apple"];
    for (k, s) in words.iter().enumerate() {
        let rep = reps + k as u32 * 0x40;
        let n = s.len() as u32;
        put(rep, &n.to_le_bytes());
        put(rep + 4, &n.to_le_bytes());
        put(rep + 8, &0u32.to_le_bytes());
        put(rep + 12, s);
        put(rep + 12 + n, b"\0");
        put(objs + k as u32 * 4, &(rep + 12).to_le_bytes());
    }
    put(objs + 6 * 4, &0x10u32.to_le_bytes());
    put(objs + 7 * 4, &(PAST + 0x100).to_le_bytes());
    put(reps + 6 * 0x40, &0x1000_0000u32.to_le_bytes());
    put(objs + 8 * 4, &(reps + 6 * 0x40 + 12).to_le_bytes());
    for (at, v) in [
        (0, 5u32),
        (4, 0xFFFF_FFFF),
        (8, 0x8000_0000),
        (12, 0x0F0F_00F0),
        (16, 0xFFFF_FFFF),
        (20, 1),
        (28, 0xFFFF_FFFE),
        (32, 0),
    ] {
        put(cells + at, &v.to_le_bytes());
    }
    let pattern: Vec<u8> = (0x10..0x20).collect();
    put(AT + 0x2100, &pattern);
    m
}

fn fnv(bytes: &[u8]) -> u32 {
    bytes.iter().fold(2_166_136_261u32, |h, &b| (h ^ u32::from(b)).wrapping_mul(16_777_619))
}

/// `GuestMemory::regionEnd` of the test's window: its end inside it, and an address itself outside.
unsafe extern "C" fn region_end(_: *const c_void, addr: u32) -> u32 {
    if (AT..PAST).contains(&addr) { PAST } else { addr }
}

static NO_WATCH: u32 = 0;

fn env(base: *mut u8) -> Env {
    Env {
        base,
        memory: ptr::null(),
        region_end: Some(region_end),
        watch_lo: &raw const NO_WATCH,
        watch_hi: &raw const NO_WATCH,
        stored: None,
    }
}

fn cpu() -> Box<Cpu> {
    // SAFETY: a Cpu is plain numbers, for which every bit pattern is a value.
    Box::new(unsafe { core::mem::zeroed() })
}

/// One line of the record: the name, the registers and stack word in, and the rest as written.
struct Case<'a> {
    name: &'a str,
    input: [u32; 5],
    line: &'a str,
}

fn cases() -> Vec<Case<'static>> {
    CASES
        .lines()
        .filter(|l| !l.starts_with('#') && !l.is_empty())
        .map(|line| {
            let words: Vec<&str> = line.split(' ').collect();
            assert_eq!((words.len(), words[6]), (13, ":"), "{line}");
            let mut input = [0u32; 5];
            for k in 0..5 {
                input[k] = if words[1 + k] == "-" { MARKER[k] } else { u32::from_str_radix(words[1 + k], 16).unwrap() };
            }
            Case { name: words[0], input, line }
        })
        .collect()
}

/// A case run here, by `asker`, as the probe runs one through the bridge, and the line it makes --
/// or none, where the loop declined.
fn run(case: &Case, asker: Asker) -> Option<String> {
    let mut w = Window::new();
    w.put(SP, case.input[4]);
    let before = fnv(&w.bytes);
    let mut cpu = cpu();
    cpu.r[..4].copy_from_slice(&case.input[..4]);
    cpu.r[13] = SP;
    cpu.r[14] = 0xFFFF_0000;
    let (name, kind) = find(case.name.as_bytes()).unwrap_or_else(|| panic!("{} is not in the table", case.name));
    let base = w.base();
    // SAFETY: the window is the test's buffer, and the corpus asks for nothing outside it but what
    // the region's end says is not there.
    let answer = unsafe { answer(kind, name, &mut cpu, &env(base), asker) };
    if answer == Answer::Declined {
        return None;
    }
    let after = fnv(&w.bytes);
    let mut text = case.name.to_string();
    for k in 0..5 {
        if case.input[k] == MARKER[k] {
            text.push_str(" -");
        } else {
            text.push_str(&format!(" {:x}", case.input[k]));
        }
    }
    text.push_str(if answer == Answer::Done { " : ok" } else { " : no" });
    for k in 0..4 {
        if cpu.r[k] == case.input[k] {
            text.push_str(" =");
        } else {
            text.push_str(&format!(" {:x}", cpu.r[k]));
        }
    }
    if after == before {
        text.push_str(" =");
    } else {
        text.push_str(&format!(" {after:x}"));
    }
    Some(text)
}

// Apple's only: the record is what the bridge answered on a Mac, of whose libm the answers are.
#[cfg(target_vendor = "apple")]
#[test]
fn every_case_is_answered_as_the_bridge_answered_it() {
    let cases = cases();
    assert!(cases.len() > 3000, "{} cases", cases.len());
    let differ: Vec<String> = cases
        .iter()
        .filter_map(|c| {
            let got = run(c, Asker::Bridge).unwrap_or_else(|| format!("{} declined", c.name));
            (got != c.line).then(|| format!("{got}\n   was {}", c.line))
        })
        .collect();
    assert!(differ.is_empty(), "{} of {}:\n{}", differ.len(), cases.len(), differ[..differ.len().min(12)].join("\n"));
}

// Apple's only: the record is what the bridge answered on a Mac, of whose libm the answers are.
#[cfg(target_vendor = "apple")]
#[test]
fn the_loop_answers_what_the_bridge_answered_or_leaves_it_to_the_bridge() {
    let mut declined_answers = Vec::new();
    for c in cases() {
        match run(&c, Asker::Loop) {
            Some(got) => assert_eq!(got, c.line, "the loop answered otherwise"),
            None => {
                if c.line.contains(" : ok ") {
                    declined_answers.push(c.name);
                }
            }
        }
    }
    // What the loop leaves the bridge that the bridge answers: only a doubleword cell an exclusive
    // pair cannot reach.
    declined_answers.sort_unstable();
    declined_answers.dedup();
    let doubles = [
        "_OSAtomicAdd64",
        "_OSAtomicAdd64Barrier",
        "_OSAtomicCompareAndSwap64",
        "_OSAtomicCompareAndSwap64Barrier",
        "_OSAtomicDecrement64",
        "_OSAtomicDecrement64Barrier",
        "_OSAtomicIncrement64",
        "_OSAtomicIncrement64Barrier",
    ];
    assert!(declined_answers.iter().all(|n| doubles.contains(n)), "{declined_answers:?}");
}

#[test]
fn every_name_of_the_table_is_in_the_record_and_every_name_of_the_record_in_the_table() {
    let recorded: std::collections::BTreeSet<&str> = cases().iter().map(|c| c.name).collect();
    let named: std::collections::BTreeSet<&str> = NAMES.iter().map(|&(n, _)| n).collect();
    assert_eq!(named.len(), NAMES.len(), "a name twice in the table");
    assert_eq!(named.difference(&recorded).collect::<Vec<_>>(), Vec::<&&str>::new());
    assert_eq!(recorded.difference(&named).collect::<Vec<_>>(), Vec::<&&str>::new());
    assert!(NAMES.iter().all(|&(_, k)| k != kind::NONE));
}

#[test]
fn a_barrier_form_is_its_plain_forms_kind_and_no_plain_form_is_one() {
    let barriers = kind::FIRST_BARRIER..=kind::LAST_BARRIER;
    for &(name, k) in NAMES {
        match name.strip_suffix("Barrier").filter(|_| name != "_OSMemoryBarrier") {
            Some(plain) => {
                let p = kind_of(plain.as_bytes());
                assert!((kind::ADD32..=kind::CAS64).contains(&p), "{plain}");
                assert_eq!(k, p + kind::BARRIER, "{name}");
            }
            None => assert!(!barriers.contains(&k), "{name}"),
        }
    }
}

/// The string routines' eight-at-a-time paths against a byte at a time, from each alignment and
/// for each length about a doubleword's, overlapping each way.
#[test]
fn the_string_routines_answer_as_a_byte_at_a_time_would() {
    let fresh = layout();
    let mut w = Window::new();
    let base = w.base();
    let at = |a: u32| (a - AT) as usize;
    for p in AT + 0x100..AT + 0x118 {
        for n in 0..40u32 {
            for c in [0u8, fresh[at(p) + n as usize / 2], 0x55] {
                let want = (p..p + n).find(|&a| fresh[at(a)] == c);
                // SAFETY: the test's window, and a run inside it.
                assert_eq!(unsafe { find_byte(base, p, n, c) }.ok(), Some(want), "{p:#x} {n} {c}");
            }
        }
    }
    for (d, s) in [(0x1000, 0x1003), (0x1003, 0x1000), (0x1000, 0x1011), (0x1011, 0x1000), (0x1000, 0x1200)] {
        for n in 0..40u32 {
            w.bytes.copy_from_slice(&fresh);
            let mut want = fresh.clone();
            want.copy_within(s..s + n as usize, d);
            // SAFETY: as above.
            unsafe { move_bytes(base, AT + d as u32, AT + s as u32, n) }.unwrap();
            assert!(w.bytes == want, "{d:#x} {s:#x} {n}");
        }
    }
    let mut pattern = [0u8; 16];
    pattern.copy_from_slice(&fresh[0x40..0x50]);
    for width in [4u32, 8, 16] {
        for d in 0x1000..0x1009usize {
            for n in 0..40usize {
                w.bytes.copy_from_slice(&fresh);
                let mut want = fresh.clone();
                for i in 0..n {
                    want[d + i] = pattern[i % width as usize];
                }
                // SAFETY: as above.
                unsafe { fill(base, AT + d as u32, n as u32, &pattern, width) }.unwrap();
                assert!(w.bytes == want, "{width} {d:#x} {n}");
            }
        }
    }
    w.bytes.copy_from_slice(&fresh);
    w.bytes[0x1100..0x1140].copy_from_slice(&fresh[0x1000..0x1040]);
    for i in 0..0x40usize {
        w.bytes[0x1100 + i] ^= 0x80;
        for n in [i, i + 1, 0x40] {
            let want = fresh[0x1000..0x1000 + n]
                .iter()
                .zip(&w.bytes[0x1100..0x1100 + n])
                .find(|(a, b)| a != b)
                .map_or(0, |(&a, &b)| i32::from(a) - i32::from(b));
            // SAFETY: as above.
            assert_eq!(unsafe { order(base, AT + 0x1000, AT + 0x1100, n as u32) }.unwrap(), want, "{i} {n}");
        }
        w.bytes[0x1100 + i] ^= 0x80;
    }
}

#[test]
fn the_cap_is_the_hosts() {
    let header = include_str!("../../../../../core/include/ios32/rust/interpreter.h");
    assert!(
        header.contains(&format!("IOS32_FAST_TRAP_RUN = {FAST_TRAP_RUN},")),
        "IOS32_FAST_TRAP_RUN is not {FAST_TRAP_RUN}"
    );
}

#[test]
fn the_time_of_day_is_the_hosts_and_goes_where_the_guest_said() {
    let mut w = Window::new();
    let base = w.base();
    let mut cpu = cpu();
    cpu.r[0] = AT + 0x2230;
    // SAFETY: the test's window, and a pointer into it.
    assert_eq!(unsafe { answer(kind::GETTIMEOFDAY, "_gettimeofday", &mut cpu, &env(base), Asker::Loop) }, Answer::Done);
    let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as u32;
    assert_eq!(cpu.r[0], 0);
    assert!(secs.wrapping_sub(w.get(AT + 0x2230)) < 5, "{secs} and {}", w.get(AT + 0x2230));
    assert!(w.get(AT + 0x2234) < 1_000_000);
}

#[test]
fn a_write_under_a_watch_is_left_to_the_bridge_and_a_read_is_not() {
    let watch_lo = AT;
    let watch_hi = PAST;
    let mut w = Window::new();
    let base = w.base();
    let mut e = env(base);
    e.watch_lo = &raw const watch_lo;
    e.watch_hi = &raw const watch_hi;
    let mut cpu = cpu();
    cpu.r[..2].copy_from_slice(&[AT + 0x1000, AT + 0x100]);
    // SAFETY: the test's window, and pointers into it.
    assert_eq!(unsafe { answer(kind::STRCPY, "_strcpy", &mut cpu, &e, Asker::Loop) }, Answer::Declined);
    assert_eq!(cpu.r[0], AT + 0x1000, "nothing written");
    // SAFETY: as above.
    assert_eq!(unsafe { answer(kind::STRCHR, "_strchr", &mut cpu, &e, Asker::Loop) }, Answer::Done);
    cpu.r[..2].copy_from_slice(&[1, AT + 0x2000]);
    // SAFETY: as above.
    assert_eq!(unsafe { answer(kind::ADD32, "_OSAtomicAdd32", &mut cpu, &e, Asker::Loop) }, Answer::Declined);
    // The bridge answers it, and tells the watch.
    static SAID: AtomicU64 = AtomicU64::new(0);
    unsafe extern "C" fn stored(addr: u32, size: u32, value: u64) {
        assert_eq!((addr, size), (AT + 0x2000, 4));
        SAID.store(value, core::sync::atomic::Ordering::Relaxed);
    }
    e.stored = Some(stored);
    // SAFETY: as above.
    assert_eq!(unsafe { answer(kind::ADD32, "_OSAtomicAdd32", &mut cpu, &e, Asker::Bridge) }, Answer::Done);
    assert_eq!((cpu.r[0], w.get(AT + 0x2000), SAID.load(core::sync::atomic::Ordering::Relaxed)), (6, 6, 6));
}

#[test]
fn a_refusal_is_said_in_the_bridges_words() {
    let lr = 0x0000_4321;
    assert_eq!(
        Refusal::Unmapped { what: "_OSAtomicAdd32", addr: 0, len: 4 }.words(lr),
        "_OSAtomicAdd32: 0 + 4 is not mapped guest memory (called from 0x4320)"
    );
    assert_eq!(
        Refusal::NoRoom { what: "strcpy", dst: 0xb3003ff3 }.words(lr),
        "strcpy: destination 0xb3003ff3 has no room"
    );
}

/// An interpreter of the test's: the window, a table of four imports, and one section of four-byte
/// stubs, the first of which loads the pointer at `PTR`.
struct Loop {
    cx: Box<Interpreter>,
    _window: Window,
    _table: Box<ImportTable>,
    _kinds: Vec<u8>,
    _ptrs: Vec<u32>,
    _sections: Vec<StubSection>,
    hits: Box<[AtomicU64; 4]>,
    _counting: Box<AtomicBool>,
}

const STUBS: u32 = AT + 0x3900;
const PTR: u32 = AT + 0x3800;

fn a_loop(kind: u8) -> Loop {
    let mut window = Window::new();
    let kinds = vec![kind::NONE, kind, kind::NONE, kind::NONE];
    let hits: Box<[AtomicU64; 4]> = Box::new([const { AtomicU64::new(0) }; 4]);
    let counting = Box::new(AtomicBool::new(true));
    let table = Box::new(ImportTable {
        kind: kinds.as_ptr(),
        count: 4,
        reserved: 0,
        counting: &raw const *counting,
        hits: hits.as_ptr(),
    });
    let ptrs = vec![PTR, 0, 0, 0];
    let sections = vec![StubSection { lo: STUBS, hi: STUBS + 16, stride: 4, count: 4, ptrs: ptrs.as_ptr() }];
    // The pointer the stub loads names import 1's trap.
    window.put(PTR, TRAP_BASE + 4);
    // SAFETY: an Interpreter is numbers and pointers, for which nought is a value.
    let mut cx: Box<Interpreter> = Box::new(unsafe { core::mem::zeroed() });
    cx.base = window.base();
    cx.stub_lo = STUBS;
    cx.stub_span = 16;
    cx.imports = &raw const *table;
    cx.stub_sections = sections.as_ptr();
    cx.stub_section_count = 1;
    cx.region_end = Some(region_end);
    cx.mwatch_lo = &raw const NO_WATCH;
    cx.mwatch_hi = &raw const NO_WATCH;
    Loop {
        cx,
        _window: window,
        _table: table,
        _kinds: kinds,
        _ptrs: ptrs,
        _sections: sections,
        hits,
        _counting: counting,
    }
}

#[test]
fn a_call_through_a_stub_is_answered_counted_and_returned_from_in_the_loop() {
    let mut l = a_loop(kind::FLOOR);
    let cx = &mut *l.cx;
    cx.cpu.r[0] = 2.75f64.to_bits() as u32;
    cx.cpu.r[1] = (2.75f64.to_bits() >> 32) as u32;
    cx.cpu.r[14] = 0x1235;
    cx.want_mode = WANT_THUMB;
    cx.last_was_call = 1;
    // SAFETY: the test's interpreter, whole.
    assert_eq!(unsafe { in_loop(cx, STUBS, 100) }, Some(2), "the stub and the trap, a step each");
    assert_eq!(f64::from_bits(u64::from(cx.cpu.r[0]) | (u64::from(cx.cpu.r[1]) << 32)), 2.0);
    assert_eq!((cx.cpu.r[15], cx.want_mode, cx.last_was_call, cx.took_backward), (0x1234, 0, 0, 0));
    assert_eq!((cx.fast_traps, cx.fast_answered, cx.tally.imports_answered), (1, 1, 1));
    assert_eq!(l.hits[1].load(core::sync::atomic::Ordering::Relaxed), 1);
}

#[test]
fn the_loop_leaves_the_bridge_its_turn_and_what_is_not_its_own() {
    let mut l = a_loop(kind::FLOOR);
    let cx = &mut *l.cx;
    cx.cpu.r[14] = 0x2000;
    // Every kFastTrapRun-th is the bridge's: the stub is taken, the trap left.
    cx.fast_traps = FAST_TRAP_RUN;
    // SAFETY: the test's interpreter, whole.
    assert_eq!(unsafe { in_loop(cx, STUBS, 100) }, Some(1));
    assert_eq!((cx.cpu.r[15], cx.want_mode), (TRAP_BASE + 4, WANT_ARM | WANT_BY_VALUE));
    // SAFETY: as above.
    assert_eq!(unsafe { in_loop(cx, TRAP_BASE + 4, 100) }, None, "and at the trap, the host's");
    assert_eq!(cx.fast_answered, 0);
    cx.fast_traps = 0;
    // An import this side does not answer, and a stub with no pointer, and a slice too short.
    // SAFETY: as above.
    unsafe {
        assert_eq!(in_loop(cx, TRAP_BASE + 8, 100), None);
        assert_eq!(in_loop(cx, STUBS + 4, 100), None);
        assert_eq!(in_loop(cx, STUBS + 2, 100), None);
        assert_eq!(in_loop(cx, TRAP_BASE + 4, 2), None);
        assert_eq!(in_loop(cx, TRAP_BASE + 4, 100), Some(1));
    }
    assert_eq!(cx.cpu.r[15], 0x2000);
}

/// What an iPhone 5 on iOS 9.0.2 answered for the libm this side answers: `libm_device.txt`, from
/// `tools/devprobe/cases/libc_math.m`.
const DEVICE: &str = include_str!("../libm_device.txt");

/// Where this side's answer is still not the device's: a function, the FPSCR the case ran it under,
/// and the inputs, by their place in the case's table. Each is a last bit the host's algorithm
/// rounds otherwise than the device's did, or one of the device's answers no rule here makes, as
/// the comment beside it says. Anything that answers as the device did and is listed here, or
/// answers otherwise and is not, fails.
const NOT_THE_DEVICES: &[(&str, &str, &[usize])] = &[
    // The doubles' last bit: the device's sin, cos, tan and atan were correctly rounded on every
    // input of the case but sin's [85], as these are now (imports/correctly_rounded.rs); its hypot
    // was not.
    ("sin", "launch", &[85]),
    ("sin", "FZ0DN0", &[85]),
    ("hypot", "launch", &[55]),
    ("hypot", "FZ0DN0", &[55]),
    // The device's own errors: its tgamma is out by up to 550 units in the last place, and its
    // lgamma by two.
    (
        "tgamma",
        "launch",
        &[
            21, 29, 30, 31, 35, 40, 41, 43, 46, 51, 56, 58, 59, 60, 61, 63, 66, 67, 68, 70, 71, 73, 76, 77, 81, 82, 84,
            85, 86, 89, 91,
        ],
    ),
    (
        "tgamma",
        "FZ0DN0",
        &[
            21, 29, 30, 31, 35, 40, 41, 43, 46, 51, 56, 58, 59, 60, 61, 63, 66, 67, 68, 70, 71, 73, 76, 77, 81, 82, 84,
            85, 86, 89, 91,
        ],
    ),
    ("lgamma", "launch", &[12, 13, 20, 21, 31, 35, 39, 60, 61, 78, 79, 80, 81, 87, 89]),
    ("lgamma", "FZ0DN0", &[12, 13, 20, 21, 31, 35, 39, 60, 61, 78, 79, 80, 81, 87, 89]),
    // The singles' last bit: the device's were not correctly rounded on these, and the host's are
    // (atan2f's [58] the other way round).
    ("sinf", "launch", &[5, 6, 14, 25, 26, 68, 89]),
    ("sinf", "FZ0DN0", &[5, 6, 14, 25, 26, 68, 89]),
    ("cosf", "launch", &[5, 6, 25, 26, 35, 60, 75, 80, 81]),
    ("cosf", "FZ0DN0", &[5, 6, 25, 26, 35, 60, 75, 80, 81]),
    ("asinf", "launch", &[46, 53, 56, 62, 74]),
    ("asinf", "FZ0DN0", &[46, 53, 56, 62, 74]),
    ("acosf", "launch", &[7, 29, 30, 45, 52, 54, 56, 65, 76, 83]),
    ("acosf", "FZ0DN0", &[7, 29, 30, 45, 52, 54, 56, 65, 76, 83]),
    ("atanf", "launch", &[59, 64]),
    ("atanf", "FZ0DN0", &[59, 64]),
    ("coshf", "launch", &[42]),
    ("coshf", "FZ0DN0", &[42]),
    ("tanhf", "launch", &[7, 23]),
    ("tanhf", "FZ0DN0", &[7, 23]),
    ("expf", "launch", &[78]),
    ("expf", "FZ0DN0", &[78]),
    ("logf", "launch", &[28]),
    ("logf", "FZ0DN0", &[28]),
    ("log10f", "launch", &[32]),
    ("log10f", "FZ0DN0", &[32]),
    ("atan2f", "launch", &[33, 38, 58]),
    ("atan2f", "FZ0DN0", &[33, 38, 58]),
    ("hypotf", "launch", &[35, 50, 58, 62]),
    ("hypotf", "FZ0DN0", &[35, 50, 58, 62]),
];

/// The functions of two operands, whose inputs are the case's pairs.
const PAIRED: [&str; 11] =
    ["atan2", "pow", "hypot", "fmod", "fmin", "fmax", "copysign", "atan2f", "powf", "hypotf", "fmodf"];

/// `run` under FPCR as FPSCR `mode` has it, and FPCR the test's own again after.
fn under<T>(mode: u32, run: impl FnOnce() -> T) -> T {
    let host = crate::fp_mode::fpcr();
    crate::fp_mode::set_fpcr(crate::fp_mode::mirrored(host, mode));
    let r = run();
    crate::fp_mode::set_fpcr(host);
    r
}

struct DeviceInputs {
    doubles: Vec<u64>,
    floats: Vec<u32>,
    pairs: Vec<(u64, u64)>,
}

fn device_inputs() -> DeviceInputs {
    let row = |what: &str| -> Vec<&str> {
        let line = DEVICE.lines().find(|l| l.starts_with(&format!("inputs {what} "))).unwrap();
        line.split(' ').skip(2).collect()
    };
    DeviceInputs {
        doubles: row("double").iter().map(|h| u64::from_str_radix(h, 16).unwrap()).collect(),
        floats: row("float").iter().map(|h| u32::from_str_radix(h, 16).unwrap()).collect(),
        pairs: row("pairs")
            .iter()
            .map(|p| {
                let (a, b) = p.split_once(':').unwrap();
                (u64::from_str_radix(a, 16).unwrap(), u64::from_str_radix(b, 16).unwrap())
            })
            .collect(),
    }
}

/// Function `name`'s answer to input `i` as the device's line writes one, run as the case ran it:
/// `like` is the device's answer, whose width says a single from a double. `w` is the window, one
/// for every case: the word at `OUT` is all a case writes, and it is written before it is read.
fn device_case(name: &str, fpscr: u32, i: usize, like: &str, inputs: &DeviceInputs, w: &mut Window) -> String {
    const OUT: u32 = AT + 0x2200;
    let symbol = format!("_{name}");
    let (name_static, kind) = find(symbol.as_bytes()).unwrap_or_else(|| panic!("{symbol} is not in the table"));
    let integer = matches!(name, "lround" | "lrint" | "llround" | "llrint");
    let single = !integer && like.split('/').next().unwrap().len() == 8;
    let base = w.base();
    let mut cpu = cpu();
    cpu.fpscr = fpscr;
    cpu.r[13] = SP;
    let x = inputs.doubles[i % inputs.doubles.len()];
    let xf = inputs.floats[i % inputs.floats.len()];
    let (a, b) = inputs.pairs[i % inputs.pairs.len()];
    let exponent = [0i32, 1, -1, 1023, -1074, 2000, -2000, 52][i % 8];
    if PAIRED.contains(&name) {
        if single {
            cpu.r[0] = (f64::from_bits(a) as f32).to_bits();
            cpu.r[1] = (f64::from_bits(b) as f32).to_bits();
        } else {
            cpu.r[..4].copy_from_slice(&[a as u32, (a >> 32) as u32, b as u32, (b >> 32) as u32]);
        }
    } else if single {
        cpu.r[0] = xf;
        cpu.r[1] = OUT;
    } else {
        cpu.r[..3].copy_from_slice(&[x as u32, (x >> 32) as u32, if name == "ldexp" { exponent as u32 } else { OUT }]);
    }
    let answered = under(fpscr, || {
        // SAFETY: the test's window, and the one pointer into it.
        unsafe { answer(kind, name_static, &mut cpu, &env(base), Asker::Loop) }
    });
    assert_eq!(answered, Answer::Done, "{name} {i}");
    let d = u64::from(cpu.r[0]) | (u64::from(cpu.r[1]) << 32);
    match name {
        "frexp" => format!("{d:016x}/{}", w.get(OUT) as i32),
        "frexpf" => format!("{:08x}/{}", cpu.r[0], w.get(OUT) as i32),
        "modf" => format!("{d:016x}/{:016x}", u64::from(w.get(OUT)) | (u64::from(w.get(OUT + 4)) << 32)),
        "modff" => format!("{:08x}/{:08x}", cpu.r[0], w.get(OUT)),
        "lround" | "lrint" => format!("{}", cpu.r[0] as i32),
        "llround" | "llrint" => format!("{}", d as i64),
        _ if single => format!("{:08x}", cpu.r[0]),
        _ => format!("{d:016x}"),
    }
}

// Apple's only: the answers are the host libm's, held to the device's; glibc's last bits and NaNs differ.
#[cfg(target_vendor = "apple")]
#[test]
fn libm_answers_as_the_iphone_did_but_where_its_last_bit_is_its_own() {
    let inputs = device_inputs();
    let mut w = Window::new();
    let mut launch: std::collections::HashMap<&str, Vec<&str>> = std::collections::HashMap::new();
    let mut differ: Vec<(String, String, usize, String, String)> = Vec::new();
    let mut lines = 0;
    for line in
        DEVICE.lines().filter(|l| !l.starts_with('#') && !l.starts_with("inputs ") && !l.starts_with("rounding "))
    {
        let words: Vec<&str> = line.split(' ').collect();
        let (name, mode) = (words[0], words[1]);
        let want: Vec<String> = if mode == "launch" {
            launch.insert(name, words[2..].to_vec());
            words[2..].iter().map(|s| s.to_string()).collect()
        } else {
            assert_eq!(words[2], "~", "{line}");
            let mut v: Vec<String> = launch[name].iter().map(|s| s.to_string()).collect();
            for change in &words[3..] {
                let (at, value) = change.split_once('=').unwrap();
                v[at.parse::<usize>().unwrap()] = value.to_string();
            }
            v
        };
        let fpscr = if mode == "launch" { 0x0300_0000 } else { 0 };
        for (i, want_i) in want.iter().enumerate() {
            let got = device_case(name, fpscr, i, want_i, &inputs, &mut w);
            if got != *want_i {
                differ.push((name.to_string(), mode.to_string(), i, got, want_i.clone()));
            }
        }
        lines += 1;
    }
    assert!(lines > 120, "{lines} lines");
    let listed: Vec<(String, String, usize)> = NOT_THE_DEVICES
        .iter()
        .flat_map(|&(name, mode, at)| at.iter().map(move |&i| (name.to_string(), mode.to_string(), i)))
        .collect();
    let unlisted: Vec<String> = differ
        .iter()
        .filter(|(n, m, i, _, _)| !listed.contains(&(n.clone(), m.clone(), *i)))
        .map(|(n, m, i, got, want)| format!("{n} {m} [{i}]: {got}, the device's {want}"))
        .collect();
    let answered: Vec<String> = listed
        .iter()
        .filter(|(n, m, i)| !differ.iter().any(|(dn, dm, di, _, _)| dn == n && dm == m && di == i))
        .map(|(n, m, i)| format!("{n} {m} [{i}]"))
        .collect();
    assert!(unlisted.is_empty(), "{} answered otherwise than the device:\n{}", unlisted.len(), unlisted.join("\n"));
    assert!(answered.is_empty(), "listed and answered as the device did:\n{}", answered.join("\n"));
}

// Apple's only: what the host's rint raises is held to the device's, and glibc's raises otherwise.
#[cfg(target_vendor = "apple")]
#[test]
fn the_rounding_functions_round_and_raise_as_the_iphone_did_under_each_mode() {
    let modes = ["RN", "RP", "RM", "RZ"];
    let values: [u64; 16] = [
        0x3fe0000000000000,
        0x3ff8000000000000,
        0x4004000000000000,
        0xbfe0000000000000,
        0xbff8000000000000,
        0x4003ffffffffffff,
        0x430c6bf526340001,
        0x41dfffffffe00000,
        0x41e0000000000000,
        0xc1e0000000100000,
        0x43e0000000000000,
        0x7ff8000000000000,
        0x7ff0000000000000,
        0x8000000000000000,
        0x3fdfffffffffffff,
        0x4330000000000001,
    ];
    let mut rows = 0;
    for line in DEVICE.lines().filter(|l| l.starts_with("rounding ")) {
        let words: Vec<&str> = line.split(' ').collect();
        let (name, mode) = (words[1], words[2]);
        let m = modes.iter().position(|&s| s == mode).unwrap() as u32;
        let fpscr = 0x0300_0000 | (m << 22);
        let symbol = format!("_{name}");
        let (name_static, kind) = find(symbol.as_bytes()).unwrap();
        let got: Vec<String> = values
            .iter()
            .map(|&x| {
                let mut w = Window::new();
                let base = w.base();
                let mut cpu = cpu();
                cpu.fpscr = fpscr;
                cpu.r[..2].copy_from_slice(&[x as u32, (x >> 32) as u32]);
                let flags = under(fpscr, || {
                    crate::fp_mode::set_fpsr(0);
                    // SAFETY: the test's window; no pointer is read.
                    assert_eq!(unsafe { answer(kind, name_static, &mut cpu, &env(base), Asker::Loop) }, Answer::Done);
                    crate::fp_mode::raised()
                });
                let d = u64::from(cpu.r[0]) | (u64::from(cpu.r[1]) << 32);
                let value = match name {
                    "lrint" | "lround" => format!("{}", cpu.r[0] as i32),
                    "llrint" | "llround" => format!("{}", d as i64),
                    _ => format!("{d:016x}"),
                };
                format!("{value}/0x{flags:08x}")
            })
            .collect();
        assert_eq!(got, words[3..].to_vec(), "{name} under {mode}");
        rows += 1;
    }
    assert_eq!(rows, 24, "rint, nearbyint, lrint, llrint, round and lround under four modes");
}
