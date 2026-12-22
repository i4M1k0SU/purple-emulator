//! The layout of the shared state in numbers, and this side held to them.
//!
//! `state` says the header's structs again in Rust, and no compiler reads one from the other. So
//! both are compiled against one list, `core/include/ios32/rust/interpreter_layout.def`: a line a
//! struct's size, and a line a field's offset and size. The header includes it under macros that
//! make each line a `static_assert`; this module reads it as text while the crate is compiled and
//! holds it, line for line and in order, to [`LAID`], which is made of `size_of` and `offset_of`
//! over the structs of `state` and lists every field they have. A layout changed on one side
//! alone does not compile on that side, and the list changed to match does not compile on the
//! other: a tree that builds is one layout.

use core::mem::{offset_of, size_of};

use crate::state::{Check, Cpu, Host, ImportTable, Interpreter, Standin, StubSection, Tally};

/// The list, as the header includes it.
const DEF: &str = include_str!("../../../../core/include/ios32/rust/interpreter_layout.def");

/// One line of the list as this side has it: a struct's size, or a field's offset and size.
struct Laid {
    /// The struct, by the header's name for it.
    of: &'static str,
    /// The field, by the header's name for it; none for the struct itself.
    field: Option<&'static str>,
    offset: usize,
    size: usize,
}

/// How many bytes a field is, by a function that borrows it: nothing is called.
const fn size_of_field<T, F>(_: fn(&T) -> &F) -> usize {
    size_of::<F>()
}

/// [`LAID`] of the structs and fields named, each field by its own name or, after `as`, by the
/// header's where that is no name Rust allows; and for each struct a pattern with every field in
/// it, so that a field the list leaves out is one the pattern does not cover.
macro_rules! laid {
    ($( $name:literal = $ty:ident { $( $field:ident $( as $c:literal )? ),+ $(,)? } )+) => {
        const LAID: &[Laid] = &[
            $(
                Laid { of: $name, field: None, offset: 0, size: size_of::<$ty>() },
                $( Laid {
                    of: $name,
                    field: Some(laid!(@name $field $( $c )?)),
                    offset: offset_of!($ty, $field),
                    size: size_of_field(|s: &$ty| &s.$field),
                }, )+
            )+
        ];
        $( const _: fn($ty) = |s| {
            let $ty { $( $field: _ ),+ } = s;
        }; )+
    };
    (@name $field:ident) => { stringify!($field) };
    (@name $field:ident $c:literal) => { $c };
}

laid! {
    "Ios32Cpu" = Cpu {
        r, n, z, c, v, d, fp_n as "fn", fp_z as "fz", fp_c as "fc", fp_v as "fv", excl_addr, excl_val, excl_valid,
        excl_size, halted, fuel, resume_pc, entry_pc, fpscr, excl_val_hi, ge,
    }
    "Ios32Interpreter" = Interpreter {
        cpu, base, code, pcmap, linear, pcmap_base, pcmap_count, code_count, slide, stub_lo, stub_span, steps,
        fused_pairs, stop_pc, stop_import, fault_addr, stop, want_mode, last_was_call, took_backward, run_flags,
        standin_count, standin_range, standins, mwatch_lo, mwatch_hi, null_page_faults, tls_base, host, stop_record,
        check, turns_from, tally, jit_seen, imports, stub_sections, stub_section_count, fast_traps, fast_answered,
        region_memory, region_end, arrive_host,
    }
    "Ios32Tally" = Tally {
        open, from, slices, steps, arrived, fell, walks, walks_arrived, walked, turns, turns_cut, host_arrivals,
        imports_answered, import_stops, linked, tabled, probed, probes_missed, missed, found_behind,
    }
    "Ios32InterpreterHost" = Host { arrive, host_op, unverified, stored }
    "Ios32Standin" = Standin { addr, id }
    "Ios32InterpreterCheck" = Check { mutate, stores, store }
    "Ios32StubSection" = StubSection { lo, hi, stride, count, ptrs }
    "Ios32ImportTable" = ImportTable { kind, count, reserved, counting, hits }
}

/// What a line of the list says, once read.
struct Line<'a> {
    of: &'a [u8],
    field: Option<&'a [u8]>,
    offset: usize,
    size: usize,
}

/// Whether two runs of bytes are the same.
const fn same(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut rest = (a, b);
    while let ([x, a @ ..], [y, b @ ..]) = rest {
        if *x != *y {
            return false;
        }
        rest = (a, b);
    }
    true
}

/// `text` without the blanks it begins with.
const fn unpadded(mut text: &[u8]) -> &[u8] {
    while let [b' ', rest @ ..] = text {
        text = rest;
    }
    text
}

/// The argument `text` begins with -- up to a comma or the closing bracket -- and what follows
/// that; nothing where there is neither.
const fn argument(text: &[u8]) -> Option<(&[u8], &[u8])> {
    let text = unpadded(text);
    let mut rest = text;
    let mut taken = 0;
    while let [byte, after @ ..] = rest {
        if *byte == b',' || *byte == b')' {
            let (word, _) = text.split_at(taken);
            return Some((word, after));
        }
        taken = taken.saturating_add(1);
        rest = after;
    }
    None
}

/// A decimal number, which is all of `digits`; nothing where it is not one.
const fn number(digits: &[u8]) -> Option<usize> {
    if digits.is_empty() {
        return None;
    }
    let mut value = 0usize;
    let mut rest = digits;
    while let [digit, after @ ..] = rest {
        if !digit.is_ascii_digit() {
            return None;
        }
        value = match value.checked_mul(10) {
            Some(tens) => match tens.checked_add(digit.wrapping_sub(b'0') as usize) {
                Some(sum) => sum,
                None => return None,
            },
            None => return None,
        };
        rest = after;
    }
    Some(value)
}

/// `text` after `head`, where it begins with it.
const fn after<'a>(text: &'a [u8], head: &[u8]) -> Option<&'a [u8]> {
    if text.len() < head.len() {
        return None;
    }
    let (start, rest) = text.split_at(head.len());
    if same(start, head) { Some(rest) } else { None }
}

/// What a line of the list that begins `IOS32_LAYOUT_` says; nothing where it is neither macro
/// or is not written as the list writes one.
const fn line(text: &[u8]) -> Option<Line<'_>> {
    let (rest, is_field) = match (after(text, b"IOS32_LAYOUT_SIZE("), after(text, b"IOS32_LAYOUT_FIELD(")) {
        (Some(rest), _) => (rest, false),
        (None, Some(rest)) => (rest, true),
        (None, None) => return None,
    };
    let Some((of, rest)) = argument(rest) else { return None };
    let (field, rest) = if is_field {
        let Some((field, rest)) = argument(rest) else { return None };
        (Some(field), rest)
    } else {
        (None, rest)
    };
    let (offset, rest) = if is_field {
        let Some((offset, rest)) = argument(rest) else { return None };
        let Some(offset) = number(offset) else { return None };
        (offset, rest)
    } else {
        (0, rest)
    };
    let Some((size, _)) = argument(rest) else { return None };
    let Some(size) = number(size) else { return None };
    Some(Line { of, field, offset, size })
}

/// Whether one line of the list is one entry of this side's.
const fn agrees(said: &Line<'_>, laid: &Laid) -> bool {
    let field = match (said.field, laid.field) {
        (None, None) => true,
        (Some(said), Some(laid)) => same(said, laid.as_bytes()),
        (Some(_), None) | (None, Some(_)) => false,
    };
    field && same(said.of, laid.of.as_bytes()) && said.offset == laid.offset && said.size == laid.size
}

/// Whether `def` is `laid`: every line of it that begins `IOS32_LAYOUT_` one entry, in order, and
/// no entry without its line. Lines that begin with anything else are the reader's.
const fn list_is(def: &[u8], laid: &[Laid]) -> bool {
    let mut text = def;
    let mut entries = laid;
    let mut line_start = true;
    while let [byte, rest @ ..] = text {
        if line_start && after(text, b"IOS32_LAYOUT_").is_some() {
            let ([entry, more @ ..], Some(said)) = (entries, line(text)) else { return false };
            if !agrees(&said, entry) {
                return false;
            }
            entries = more;
        }
        line_start = *byte == b'\n';
        text = rest;
    }
    entries.is_empty()
}

const _: () = assert!(
    list_is(DEF.as_bytes(), LAID),
    "the structs of state.rs are not laid out as core/include/ios32/rust/interpreter_layout.def says"
);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_list_is_every_struct_and_field_the_two_sides_share() {
        assert!(list_is(DEF.as_bytes(), LAID));
        assert_eq!(DEF.lines().filter(|l| l.starts_with("IOS32_LAYOUT_")).count(), LAID.len());
        assert_eq!(LAID.len(), 8 + 21 + 42 + 20 + 4 + 2 + 3 + 5 + 5);
    }

    #[test]
    fn a_list_that_says_otherwise_is_not_this_layout() {
        let moved = DEF.replace(
            "IOS32_LAYOUT_FIELD(Ios32Interpreter, mwatch_lo, 544, 8)",
            "IOS32_LAYOUT_FIELD(Ios32Interpreter, mwatch_lo, 548, 8)",
        );
        let resized =
            DEF.replace("IOS32_LAYOUT_SIZE(Ios32Interpreter, 936)", "IOS32_LAYOUT_SIZE(Ios32Interpreter, 944)");
        let renamed = DEF.replace("(Ios32Cpu, fpscr, ", "(Ios32Cpu, fpsr, ");
        let narrowed =
            DEF.replace("IOS32_LAYOUT_FIELD(Ios32Cpu, d, 136, 256)", "IOS32_LAYOUT_FIELD(Ios32Cpu, d, 136, 128)");
        let shorter = DEF.replace("IOS32_LAYOUT_FIELD(Ios32InterpreterHost, stored, 24, 8)\n", "");
        let longer = format!("{DEF}IOS32_LAYOUT_FIELD(Ios32InterpreterCheck, more, 328, 8)\n");
        let swapped = DEF.replace(
            "IOS32_LAYOUT_FIELD(Ios32Cpu, n, 128, 1)\nIOS32_LAYOUT_FIELD(Ios32Cpu, z, 129, 1)\n",
            "IOS32_LAYOUT_FIELD(Ios32Cpu, z, 129, 1)\nIOS32_LAYOUT_FIELD(Ios32Cpu, n, 128, 1)\n",
        );
        let unread = DEF.replace("IOS32_LAYOUT_SIZE(Ios32Cpu, 432)", "IOS32_LAYOUT_SIZE(Ios32Cpu, 0x1b0)");
        let other = DEF.replace("IOS32_LAYOUT_SIZE(Ios32Cpu, 432)", "IOS32_LAYOUT_ALIGN(Ios32Cpu, 8)");
        for (what, text) in [
            ("a field moved", &moved),
            ("a struct resized", &resized),
            ("a field renamed", &renamed),
            ("a field narrowed", &narrowed),
            ("a line gone", &shorter),
            ("a line more", &longer),
            ("two lines the other way round", &swapped),
            ("a number that is not decimal", &unread),
            ("a macro the list does not have", &other),
        ] {
            assert_ne!(text.as_str(), DEF, "{what}: the list was not changed");
            assert!(!list_is(text.as_bytes(), LAID), "{what}");
        }
    }

    #[test]
    fn a_line_is_read_as_the_list_writes_it() {
        let size = line(b"IOS32_LAYOUT_SIZE(Ios32Cpu, 432)\n").expect("a size");
        assert_eq!((size.of, size.field, size.offset, size.size), (&b"Ios32Cpu"[..], None, 0, 432));
        let field = line(b"IOS32_LAYOUT_FIELD(Ios32Interpreter,  base,432, 8)").expect("a field");
        assert_eq!((field.of, field.field, field.offset), (&b"Ios32Interpreter"[..], Some(&b"base"[..]), 432));
        assert!(line(b"IOS32_LAYOUT_FIELD(Ios32Interpreter, base, 432)").is_none(), "a field without its size");
        assert!(line(b"IOS32_LAYOUT_SIZE(Ios32Cpu, )").is_none(), "no number");
        assert!(line(b"IOS32_LAYOUT_SIZE(Ios32Cpu, 432").is_none(), "no closing bracket");
        assert_eq!(number(b"99999999999999999999999999"), None, "a number past a usize");
    }
}
