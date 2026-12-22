//! capstone's operand text, read into values.
//!
//! What capstone says of an operand it mostly says in its detail -- the kind, the register, the
//! immediate -- and a few things it says only in the text it prints: the lane of
//! `vmul.f32 q8, q9, d0[1]` and of `vmov.32 d0[1], r4`, and the empty brackets of
//! `vld1.32 {d0[], d1[]}, [r0]`, which make a load of one element broadcast to every lane and are
//! reported in the detail exactly as the plain `{d0, d1}` is. So the text is read, once, into
//! what it says: each operand a value -- a register with its number and its subscript, a list of
//! them, an immediate as capstone prints one, a shift, a memory operand with its alignment and its
//! write-back -- and a lowering asks those values and never the bytes.
//!
//! The C++ asked the bytes: `trailingLane`, `leadingDLane` and `braceSubscripts` of its
//! lowering, each a scan for brackets, kept in the tests below. [`OperandText`] answers the same three
//! questions from the values, and the tests hold the two to each other over every instruction of
//! the floating point and NEON that capstone decodes out of a few hundred thousand random words
//! in each set, which is where a scan and a reading could part.

use crate::capstone::ShiftKind;

/// What C's `isspace` takes for white space: `\v` too, which Rust's `is_ascii_whitespace` does not.
const fn is_space(byte: u8) -> bool {
    matches!(byte, b' ' | b'\t' | b'\n' | 0x0B | 0x0C | b'\r')
}

/// `text` without white space at either end.
fn trim(mut text: &[u8]) -> &[u8] {
    while let [first, rest @ ..] = text
        && is_space(*first)
    {
        text = rest;
    }
    while let [rest @ .., last] = text
        && is_space(*last)
    {
        text = rest;
    }
    text
}

/// The digits at the head of `text` and what follows them.
fn split_digits(text: &[u8]) -> (&[u8], &[u8]) {
    let end = text.iter().position(|b| !b.is_ascii_digit()).unwrap_or(text.len());
    text.split_at_checked(end).unwrap_or((text, &[]))
}

/// A run of decimal digits as C's `v = v * 10 + digit` makes it in an unsigned int: wrapping, so
/// that a number too long for thirty-two bits is the number the C++ reads and not a refusal.
fn decimal(digits: &[u8]) -> u32 {
    digits.iter().fold(0u32, |v, d| v.wrapping_mul(10).wrapping_add(u32::from(d.wrapping_sub(b'0'))))
}

/// `text` if it is all decimal digits and at least one.
fn whole_number(text: &[u8]) -> Option<u32> {
    (!text.is_empty() && text.iter().all(u8::is_ascii_digit)).then(|| decimal(text))
}

/// A register by the name capstone prints for it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum RegName<'t> {
    /// r0 to r15, under any of the names capstone may give them: `r9`, `sb`, `sp`, `pc`.
    Core(u8),
    /// `s` and a number.
    Single(u32),
    /// `d` and a number.
    Double(u32),
    /// `q` and a number.
    Quad(u32),
    /// Any other name: `fpscr`, `apsr_nzcv`, `mvfr0`, `p15`, `c7`.
    Named(&'t [u8]),
}

impl<'t> RegName<'t> {
    fn read(name: &'t [u8]) -> RegName<'t> {
        let numbered = |file: u8| match name.split_first() {
            Some((&letter, digits)) if letter == file => whole_number(digits),
            Some(_) | None => None,
        };
        if let Some(n) = numbered(b'r').and_then(|n| u8::try_from(n).ok()).filter(|&n| n < 16) {
            return RegName::Core(n);
        }
        match name {
            b"sb" => RegName::Core(9),
            b"sl" => RegName::Core(10),
            b"fp" => RegName::Core(11),
            b"ip" => RegName::Core(12),
            b"sp" => RegName::Core(13),
            b"lr" => RegName::Core(14),
            b"pc" => RegName::Core(15),
            _ => numbered(b's')
                .map(RegName::Single)
                .or_else(|| numbered(b'd').map(RegName::Double))
                .or_else(|| numbered(b'q').map(RegName::Quad))
                .unwrap_or(RegName::Named(name)),
        }
    }
}

/// What follows a register's name in brackets.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Subscript {
    /// Nothing does: the whole register.
    Whole,
    /// `d0[]`: one element, put in every lane.
    EveryLane,
    /// `d0[1]`: the one lane.
    Lane(u32),
}

/// A register as the text names it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Register<'t> {
    pub name: RegName<'t>,
    pub subscript: Subscript,
}

impl<'t> Register<'t> {
    /// A name of letters, digits and underscores that begins with a letter, and its subscript if
    /// it has one; and what follows.
    fn read(text: &'t [u8]) -> Option<(Register<'t>, &'t [u8])> {
        let end = text.iter().position(|b| !(b.is_ascii_alphanumeric() || *b == b'_')).unwrap_or(text.len());
        let (name, rest) = text.split_at_checked(end)?;
        if !name.first()?.is_ascii_alphabetic() {
            return None;
        }
        let (subscript, rest) = match rest {
            [b'[', inside @ ..] => {
                let (digits, after) = split_digits(inside);
                let [b']', after @ ..] = after else { return None };
                (if digits.is_empty() { Subscript::EveryLane } else { Subscript::Lane(decimal(digits)) }, after)
            }
            _ => (Subscript::Whole, rest),
        };
        Some((Register { name: RegName::read(name), subscript }, rest))
    }
}

/// An immediate as capstone prints one after its `#`.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Immediate {
    /// `#8`, `#-8`, `#0x80`, `#0xff00ff00ff00ff00`.
    Integer(i128),
    /// `#1.000000e+00`, `#-1.500000e+00`.
    Float(f64),
}

impl Immediate {
    fn read(text: &[u8]) -> Option<Immediate> {
        let (negative, magnitude) = match text {
            [b'-', rest @ ..] => (true, rest),
            _ => (false, text),
        };
        let signed = |value: u64| {
            let value = i128::from(value);
            if negative { value.wrapping_neg() } else { value }
        };
        if let [b'0', b'x', hex @ ..] = magnitude {
            let digits = core::str::from_utf8(hex).ok().filter(|h| !h.is_empty() && !h.starts_with('+'))?;
            return u64::from_str_radix(digits, 16).ok().map(|v| Immediate::Integer(signed(v)));
        }
        let (digits, rest) = split_digits(magnitude);
        if digits.is_empty() {
            return None;
        }
        if rest.is_empty() {
            let number = core::str::from_utf8(digits).ok()?;
            return number.parse::<u64>().ok().map(|v| Immediate::Integer(signed(v)));
        }
        // A float: digits, a point, digits, an exponent. Read by the standard library's parser,
        // which rounds as a C `strtod` does.
        if !rest.iter().all(|b| b.is_ascii_digit() || matches!(b, b'.' | b'e' | b'E' | b'+' | b'-')) {
            return None;
        }
        core::str::from_utf8(text).ok()?.parse::<f64>().ok().map(Immediate::Float)
    }
}

/// How far an operand is shifted, where the text says.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ShiftBy<'t> {
    Immediate(u32),
    Register(RegName<'t>),
    /// `rrx`, which has none.
    Nothing,
}

/// `lsl #3`, `asr r2`, `rrx`: a shift capstone prints as an operand of its own or inside a memory
/// operand.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Shift<'t> {
    pub kind: ShiftKind,
    pub by: ShiftBy<'t>,
}

impl<'t> Shift<'t> {
    fn read(text: &'t [u8]) -> Option<Shift<'t>> {
        if text == b"rrx" {
            return Some(Shift { kind: ShiftKind::Rrx, by: ShiftBy::Nothing });
        }
        let (word, rest) = text.split_at_checked(3)?;
        let kind = match word {
            b"lsl" => ShiftKind::Lsl,
            b"lsr" => ShiftKind::Lsr,
            b"asr" => ShiftKind::Asr,
            b"ror" => ShiftKind::Ror,
            _ => return None,
        };
        let [b' ', amount @ ..] = rest else { return None };
        let by = match amount {
            [b'#', number @ ..] => match Immediate::read(number)? {
                Immediate::Integer(n) => ShiftBy::Immediate(u32::try_from(n).ok()?),
                Immediate::Float(_) => return None,
            },
            _ => match Register::read(amount)? {
                (Register { name, subscript: Subscript::Whole }, []) => ShiftBy::Register(name),
                (Register { .. }, _) => return None,
            },
        };
        Some(Shift { kind, by })
    }
}

/// What a memory operand adds to its base.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Offset<'t> {
    Nothing,
    /// `[r0, #8]`, `[pc, #-8]`.
    Immediate(Immediate),
    /// `[r0, r1]`, `[r0, -r1, lsl #2]`.
    Register {
        name: RegName<'t>,
        subtracted: bool,
        shift: Option<Shift<'t>>,
    },
}

/// `[r0]`, `[r0:0x40]!`, `[pc, #-8]`, `[r4, -r1, lsl #2]`.
#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Memory<'t> {
    pub base: RegName<'t>,
    /// The alignment a NEON structure load names after a colon, in bits as the text has it --
    /// not an offset, though capstone's detail puts it where an offset would be.
    pub align: Option<u64>,
    pub offset: Offset<'t>,
    /// A `!` after the bracket.
    pub writeback: bool,
}

impl<'t> Memory<'t> {
    /// The inside of the brackets and whether a `!` followed them.
    fn read(inside: &'t [u8], writeback: bool) -> Option<Memory<'t>> {
        let mut parts = Parts::of(inside);
        let (base, rest) = Register::read(parts.next()?)?;
        let align = match rest {
            [] => None,
            [b':', number @ ..] => match Immediate::read(number)? {
                Immediate::Integer(n) => Some(u64::try_from(n).ok()?),
                Immediate::Float(_) => return None,
            },
            _ => return None,
        };
        if base.subscript != Subscript::Whole {
            return None;
        }
        let offset = match parts.next() {
            None => Offset::Nothing,
            Some([b'#', number @ ..]) => Offset::Immediate(Immediate::read(number)?),
            Some(index) => {
                let (subtracted, index) = match index {
                    [b'-', rest @ ..] => (true, rest),
                    _ => (false, index),
                };
                let (Register { name, subscript: Subscript::Whole }, []) = Register::read(index)? else { return None };
                let shift = match parts.next() {
                    Some(shift) => Some(Shift::read(shift)?),
                    None => None,
                };
                Offset::Register { name, subtracted, shift }
            }
        };
        if parts.next().is_some() {
            return None;
        }
        Some(Memory { base: base.name, align, offset, writeback })
    }
}

/// One member of a register list: a register, or a run of them written `d0-d3`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Member<'t> {
    One(Register<'t>),
    Range(Register<'t>, Register<'t>),
}

impl<'t> Member<'t> {
    fn read(text: &'t [u8]) -> Option<Member<'t>> {
        let (first, rest) = Register::read(text)?;
        match rest {
            [] => Some(Member::One(first)),
            [b'-', last @ ..] => match Register::read(last)? {
                (last, []) => Some(Member::Range(first, last)),
                (_, _) => None,
            },
            _ => None,
        }
    }

    fn registers(self) -> impl Iterator<Item = Register<'t>> {
        let (first, second) = match self {
            Member::One(one) => (one, None),
            Member::Range(first, last) => (first, Some(last)),
        };
        core::iter::once(first).chain(second)
    }
}

/// `{d0, d1}`, `{d0[], d1[]}`, `{d16[1]}`, `{d0-d3}`: the members, read as they are asked for.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct List<'t> {
    inside: &'t [u8],
}

impl<'t> List<'t> {
    /// Each member, or `None` for one that is not a register or a run of them.
    pub fn members(self) -> impl Iterator<Item = Option<Member<'t>>> {
        Parts::of(self.inside).map(Member::read)
    }
}

/// One operand of capstone's text.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Operand<'t> {
    /// A register, with `!` after it for a base that is written back: `vldmia r0!, {s0, s1}`.
    Register {
        register: Register<'t>,
        writeback: bool,
    },
    List(List<'t>),
    Immediate(Immediate),
    Memory(Memory<'t>),
    Shift(Shift<'t>),
    /// Text none of the above reads, as it is.
    Other(&'t [u8]),
}

impl<'t> Operand<'t> {
    fn read(text: &'t [u8]) -> Operand<'t> {
        Operand::parse(text).unwrap_or(Operand::Other(text))
    }

    fn parse(text: &'t [u8]) -> Option<Operand<'t>> {
        Some(match text {
            [b'{', rest @ ..] => {
                let close = rest.iter().position(|&b| b == b'}')?;
                let (inside, after) = rest.split_at_checked(close)?;
                match after {
                    [b'}'] => Operand::List(List { inside }),
                    _ => return None,
                }
            }
            [b'[', rest @ ..] => match rest {
                [inside @ .., b']'] => Operand::Memory(Memory::read(inside, false)?),
                [inside @ .., b']', b'!'] => Operand::Memory(Memory::read(inside, true)?),
                _ => return None,
            },
            [b'#', number @ ..] => Operand::Immediate(Immediate::read(number)?),
            _ => {
                if let Some(shift) = Shift::read(text) {
                    return Some(Operand::Shift(shift));
                }
                match Register::read(text)? {
                    (register, []) => Operand::Register { register, writeback: false },
                    (register, [b'!']) => Operand::Register { register, writeback: true },
                    (_, _) => return None,
                }
            }
        })
    }

    /// The register, and its subscript, of an operand that is one.
    pub const fn register(&self) -> Option<Register<'t>> {
        if let Operand::Register { register, .. } = *self { Some(register) } else { None }
    }
}

/// The pieces of a text between its commas, each without the white space around it. A comma
/// inside brackets or braces belongs to the operand it is in.
#[derive(Clone)]
struct Parts<'t> {
    rest: Option<&'t [u8]>,
}

impl<'t> Parts<'t> {
    fn of(text: &'t [u8]) -> Parts<'t> {
        Parts { rest: Some(text) }
    }
}

impl<'t> Iterator for Parts<'t> {
    type Item = &'t [u8];

    fn next(&mut self) -> Option<&'t [u8]> {
        let text = self.rest.take()?;
        let mut depth = 0usize;
        let comma = text.iter().position(|&b| {
            match b {
                b'[' | b'{' => depth = depth.saturating_add(1),
                b']' | b'}' => depth = depth.saturating_sub(1),
                _ => {}
            }
            b == b',' && depth == 0
        });
        let piece = match comma.and_then(|at| text.split_at_checked(at)) {
            Some((piece, [_comma, rest @ ..])) => {
                self.rest = Some(rest);
                piece
            }
            Some((_, [])) | None => text,
        };
        Some(trim(piece))
    }
}

/// The operands of a text, in order, each read into what it is.
pub fn operands(text: &[u8]) -> impl Iterator<Item = Operand<'_>> {
    let text = trim(text);
    let parts = if text.is_empty() { Parts { rest: None } } else { Parts::of(text) };
    parts.map(Operand::read)
}

/// What the subscripts inside a register list say.
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct ListSubscripts {
    /// A member is written `d0[]`: the broadcast form.
    pub every_lane: bool,
    /// The lane of the first member written with one: `{d16[1]}`. The single-lane forms have one.
    pub lane: Option<u32>,
}

/// capstone's operand text, read once: what the lowering asks of it.
#[derive(Clone, Copy, PartialEq, Debug)]
pub struct OperandText<'t> {
    first: Option<Operand<'t>>,
    last: Option<Operand<'t>>,
    list: ListSubscripts,
}

impl<'t> OperandText<'t> {
    /// The text read for what the lowering asks of it: the first operand, the last, and the first
    /// register list. The operands between are split off and not read -- a lowering asks nothing
    /// of them -- and [`operands`] reads every one where something does.
    pub fn read(text: &'t [u8]) -> OperandText<'t> {
        let text = trim(text);
        let mut pieces = if text.is_empty() { Parts { rest: None } } else { Parts::of(text) };
        let first = pieces.next().map(Operand::read);
        let mut list = if let Some(Operand::List(list)) = first { Some(list) } else { None };
        let mut last = None;
        for piece in pieces {
            last = Some(piece);
            if list.is_none()
                && piece.first() == Some(&b'{')
                && let Operand::List(read) = Operand::read(piece)
            {
                list = Some(read);
            }
        }
        // One operand is the first and the last.
        let last = last.map_or(first, |piece| Some(Operand::read(piece)));
        OperandText { first, last, list: list.map_or_else(ListSubscripts::default, subscripts_of) }
    }

    /// The lane subscript on the last operand: `d0, d1, d2[1]` is a by-scalar form, and
    /// `r0, d0[1]` reads a lane. capstone reports the register and not the lane.
    pub fn last_lane(&self) -> Option<u32> {
        match self.last.and_then(|last| last.register())?.subscript {
            Subscript::Lane(lane) => Some(lane),
            Subscript::Whole | Subscript::EveryLane => None,
        }
    }

    /// The lane subscript on the first operand when it is a double: `vmov.32 d0[1], r4`.
    pub fn first_double_lane(&self) -> Option<u32> {
        match self.first.and_then(|first| first.register())? {
            Register { name: RegName::Double(_), subscript: Subscript::Lane(lane) } => Some(lane),
            Register { .. } => None,
        }
    }

    /// What the subscripts of the first register list say.
    pub const fn list_subscripts(&self) -> ListSubscripts {
        self.list
    }
}

fn subscripts_of(list: List<'_>) -> ListSubscripts {
    let mut said = ListSubscripts::default();
    for register in list.members().flatten().flat_map(Member::registers) {
        match register.subscript {
            Subscript::Whole => {}
            Subscript::EveryLane => said.every_lane = true,
            Subscript::Lane(lane) => {
                if said.lane.is_none() {
                    said.lane = Some(lane);
                }
            }
        }
    }
    said
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capstone::{Decoder, Mode, Unnamed};

    fn read(text: &str) -> Vec<Operand<'_>> {
        operands(text.as_bytes()).collect()
    }

    fn reg(name: RegName<'_>) -> Operand<'_> {
        Operand::Register { register: Register { name, subscript: Subscript::Whole }, writeback: false }
    }

    #[test]
    fn registers_of_each_file_and_their_subscripts() {
        assert_eq!(
            read("s0, d31, q15, r12"),
            [reg(RegName::Single(0)), reg(RegName::Double(31)), reg(RegName::Quad(15)), reg(RegName::Core(12))]
        );
        assert_eq!(
            read("sp!, lr, pc, sb, ip"),
            [
                Operand::Register {
                    register: Register { name: RegName::Core(13), subscript: Subscript::Whole },
                    writeback: true
                },
                reg(RegName::Core(14)),
                reg(RegName::Core(15)),
                reg(RegName::Core(9)),
                reg(RegName::Core(12))
            ]
        );
        assert_eq!(read("apsr_nzcv, fpscr"), [reg(RegName::Named(b"apsr_nzcv")), reg(RegName::Named(b"fpscr"))]);
        assert_eq!(
            read("q8, q9, d0[1]")[2],
            Operand::Register {
                register: Register { name: RegName::Double(0), subscript: Subscript::Lane(1) },
                writeback: false
            }
        );
        assert_eq!(read("r16, d")[..], [reg(RegName::Named(b"r16")), reg(RegName::Named(b"d"))]);
    }

    #[test]
    fn lists_with_and_without_subscripts() {
        let [Operand::List(list), Operand::Memory(mem)] = read("{d0[], d1[]}, [r0:0x40]!")[..] else { panic!() };
        let members: Vec<_> = list.members().collect();
        assert_eq!(
            members,
            [
                Some(Member::One(Register { name: RegName::Double(0), subscript: Subscript::EveryLane })),
                Some(Member::One(Register { name: RegName::Double(1), subscript: Subscript::EveryLane }))
            ]
        );
        assert_eq!(mem, Memory { base: RegName::Core(0), align: Some(0x40), offset: Offset::Nothing, writeback: true });
        let [Operand::List(range)] = read("{d0-d3}")[..] else { panic!() };
        let members: Vec<_> = range.members().collect();
        assert_eq!(
            members,
            [Some(Member::Range(
                Register { name: RegName::Double(0), subscript: Subscript::Whole },
                Register { name: RegName::Double(3), subscript: Subscript::Whole }
            ))]
        );
        let text = OperandText::read(b"{d16[1], d17[1]}, [r0], r2");
        assert_eq!(text.list_subscripts(), ListSubscripts { every_lane: false, lane: Some(1) });
        assert_eq!(OperandText::read(b"{d0, d1}, [r0]").list_subscripts(), ListSubscripts::default());
    }

    #[test]
    fn immediates_as_capstone_prints_them() {
        assert_eq!(
            read("#8, #-8, #0x80, #-0x100, #0xff00ff00ff00ff00"),
            [
                Operand::Immediate(Immediate::Integer(8)),
                Operand::Immediate(Immediate::Integer(-8)),
                Operand::Immediate(Immediate::Integer(0x80)),
                Operand::Immediate(Immediate::Integer(-0x100)),
                Operand::Immediate(Immediate::Integer(0xff00_ff00_ff00_ff00))
            ]
        );
        assert_eq!(
            read("#1.000000e+00, #-1.500000e+00"),
            [Operand::Immediate(Immediate::Float(1.0)), Operand::Immediate(Immediate::Float(-1.5))]
        );
        assert_eq!(read("#x, #"), [Operand::Other(b"#x"), Operand::Other(b"#")]);
    }

    #[test]
    fn memory_operands_and_shifts() {
        assert_eq!(
            read("d0, [pc, #-8]")[1],
            Operand::Memory(Memory {
                base: RegName::Core(15),
                align: None,
                offset: Offset::Immediate(Immediate::Integer(-8)),
                writeback: false
            })
        );
        assert_eq!(
            read("r2, [r4, -r1, lsl #2]")[1],
            Operand::Memory(Memory {
                base: RegName::Core(4),
                align: None,
                offset: Offset::Register {
                    name: RegName::Core(1),
                    subtracted: true,
                    shift: Some(Shift { kind: ShiftKind::Lsl, by: ShiftBy::Immediate(2) })
                },
                writeback: false
            })
        );
        assert_eq!(
            read("r0, r1, lsl #3, ror r2, rrx")[2..],
            [
                Operand::Shift(Shift { kind: ShiftKind::Lsl, by: ShiftBy::Immediate(3) }),
                Operand::Shift(Shift { kind: ShiftKind::Ror, by: ShiftBy::Register(RegName::Core(2)) }),
                Operand::Shift(Shift { kind: ShiftKind::Rrx, by: ShiftBy::Nothing })
            ]
        );
        assert_eq!(read(""), []);
        assert_eq!(read("  "), []);
    }

    #[test]
    fn the_three_questions_the_lowering_asks() {
        let text = OperandText::read(b"r0, d0[1]");
        assert_eq!((text.last_lane(), text.first_double_lane()), (Some(1), None));
        let text = OperandText::read(b"d0[1], r4");
        assert_eq!((text.last_lane(), text.first_double_lane()), (None, Some(1)));
        let text = OperandText::read(b"q8, d2[3] ");
        assert_eq!(text.last_lane(), Some(3));
        assert_eq!(OperandText::read(b"{d16[0]}, [r0]").last_lane(), None);
        assert_eq!(OperandText::read(b"{d16[0]}, [r0]").list_subscripts().lane, Some(0));
        assert_eq!(OperandText::read(b"q0[1], r0").first_double_lane(), None);
    }

    // ---- the C++'s three scans, as they are, for the comparison below

    fn c_trailing_lane(s: &[u8]) -> Option<u32> {
        let mut n = s.len();
        while n > 0 && is_space(s[n - 1]) {
            n -= 1;
        }
        if n == 0 || s[n - 1] != b']' {
            return None;
        }
        let end = n - 1;
        let mut start = end;
        while start > 0 && s[start - 1].is_ascii_digit() {
            start -= 1;
        }
        if start == end || start == 0 || s[start - 1] != b'[' {
            return None;
        }
        Some(decimal(&s[start..end]))
    }

    fn c_leading_d_lane(s: &[u8]) -> Option<u32> {
        let at = |i: usize| s.get(i).copied().unwrap_or(0);
        let mut i = 0;
        while is_space(at(i)) {
            i += 1;
        }
        if at(i) != b'd' {
            return None;
        }
        i += 1;
        let d0 = i;
        while at(i).is_ascii_digit() {
            i += 1;
        }
        if i == d0 || at(i) != b'[' {
            return None;
        }
        i += 1;
        let l0 = i;
        let mut v = 0u32;
        while at(i).is_ascii_digit() {
            v = v.wrapping_mul(10).wrapping_add(u32::from(at(i) - b'0'));
            i += 1;
        }
        if i == l0 || at(i) != b']' {
            return None;
        }
        Some(v)
    }

    fn c_brace_subscripts(s: &[u8]) -> ListSubscripts {
        let mut out = ListSubscripts::default();
        let n = s.iter().position(|&b| b == b'}').unwrap_or(0);
        let mut i = 0;
        while i + 1 < n {
            if s[i] == b'[' {
                if s[i + 1] == b']' {
                    out.every_lane = true;
                } else if s[i + 1].is_ascii_digit() && out.lane.is_none() {
                    // `*lane_idx` is the first subscript's, and `*lane` true from then on.
                    let mut j = i + 1;
                    let mut v = 0u32;
                    while j < n && s[j].is_ascii_digit() {
                        v = v.wrapping_mul(10).wrapping_add(u32::from(s[j] - b'0'));
                        j += 1;
                    }
                    out.lane = Some(v);
                }
            }
            i += 1;
        }
        out
    }

    struct Words(u64);

    impl Words {
        fn next(&mut self) -> u32 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 >> 16) as u32
        }
    }

    /// Every instruction of the floating point and NEON capstone makes of random words in a set,
    /// with its text: how many there were, and how many of their operands the reading had no form
    /// for.
    fn each_text(set: Mode, words: usize, mut check: impl FnMut(&[u8], &[u8])) -> usize {
        let decoder = Decoder::open(set, Unnamed::IsFiller).expect("a decoder");
        let mut rng = Words(0x9E37_79B9_7F4A_7C15 ^ set as u64);
        let mut seen = 0;
        for _ in 0..words {
            let mut bytes = Vec::with_capacity(8);
            for _ in 0..2 {
                let w = rng.next();
                // Most of them in the spaces where the floating point and NEON are encoded: NEON's
                // data processing and its loads and stores, the coprocessor space VFP is in, and
                // the move of a core register into a lane, the one form with its subscript first.
                let w = match (set, rng.next() % 6) {
                    (Mode::Arm, 0) => (w & 0x01FF_FFFF) | 0xF200_0000,
                    (Mode::Arm, 1) => (w & 0x00FF_FFFF) | 0xF400_0000,
                    (Mode::Arm, 2) => (w & 0xF3FF_FFFF) | 0x0C00_0000,
                    (Mode::Arm, 3) => (w & 0xF06F_F060) | 0x0E00_0B10,
                    (Mode::Thumb, 0) => (w & 0x10FF_FFFF) | 0xEF00_0000,
                    (Mode::Thumb, 1) => (w & 0x00FF_FFFF) | 0xF900_0000,
                    (Mode::Thumb, 2) => (w & 0x13FF_FFFF) | 0xEC00_0000,
                    (Mode::Thumb, 3) => (w & 0x006F_F060) | 0xEE00_0B10,
                    _ => w,
                };
                bytes.extend(match set {
                    Mode::Arm => w.to_le_bytes(),
                    Mode::Thumb => {
                        let [a, b, c, d] = w.to_be_bytes();
                        [b, a, d, c]
                    }
                });
            }
            for instruction in decoder.decode(&bytes, 0x1000, 0).iter() {
                if matches!(instruction.mnemonic().first(), Some(b'v' | b'f')) {
                    seen += 1;
                    check(instruction.mnemonic(), instruction.op_str());
                }
            }
        }
        seen
    }

    #[test]
    fn the_reading_answers_what_the_cxxs_scans_answer_for_every_text_capstone_prints() {
        for set in [Mode::Arm, Mode::Thumb] {
            let mut others: Vec<String> = Vec::new();
            // How often each question was answered yes, so that agreeing is not agreeing on nothing.
            let mut said = [0usize; 4];
            let seen = each_text(set, 400_000, |mnemonic, op_str| {
                let text = OperandText::read(op_str);
                let what = || format!("{} {}", String::from_utf8_lossy(mnemonic), String::from_utf8_lossy(op_str));
                let list = text.list_subscripts();
                for (count, yes) in said.iter_mut().zip([
                    text.last_lane().is_some(),
                    text.first_double_lane().is_some(),
                    list.every_lane,
                    list.lane.is_some(),
                ]) {
                    *count += usize::from(yes);
                }
                assert_eq!(text.last_lane(), c_trailing_lane(op_str), "{}", what());
                assert_eq!(text.first_double_lane(), c_leading_d_lane(op_str), "{}", what());
                assert_eq!(text.list_subscripts(), c_brace_subscripts(op_str), "{}", what());
                for operand in operands(op_str) {
                    let unread = match operand {
                        Operand::Other(_) => true,
                        Operand::List(list) => list.members().any(|m| m.is_none()),
                        Operand::Register { .. } | Operand::Immediate(_) | Operand::Memory(_) | Operand::Shift(_) => {
                            false
                        }
                    };
                    if unread && others.len() < 10 {
                        others.push(what());
                    }
                }
            });
            assert!(seen > 100_000, "{set:?}: {seen}");
            assert!(said.iter().all(|&n| n > 500), "{set:?}: {said:?}");
            assert_eq!(others, Vec::<String>::new(), "{set:?}: operands the reading had no form for");
        }
    }
}
