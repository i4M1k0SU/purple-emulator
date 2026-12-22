//! The vector registers: what a NEON record says of its operands, and an operand's bits as lanes.
//!
//! The guest's sixty-four-bit D registers are the register file's `d`, and a Q register is two of
//! them in a row, named by the first. A record's `extra` says how wide an operand is, how wide
//! its lanes are and what kind of number a lane holds; those are [`Width`], [`Lane`] and [`Kind`]
//! here, so that a width is never taken for a lane size or a count of bytes for a count of bits.
//!
//! An operand is handled in one of two shapes. [`Bits`] is its bytes as one integer, least
//! significant lane first, whose lanes are read out as numbers wide enough that no intermediate
//! overflows -- a saturation, a rounding and a widening are then the arithmetic the architecture
//! describes and nothing cleverer. [`V`] is the host's own vector register, for the instructions
//! the host has (see the `simd` module). Both are read from and written to the register file by
//! the methods at the end; a Q operand named by the last D register has no second half, and those
//! methods answer [`Leave::Unmade`] for it, as for every operand no lowering makes.

use core::num::Wrapping;

use crate::execute::{Leave, Ran};
use crate::simd::{self, V};
use crate::state::Cpu;

/// A number wide enough for any lane and anything one instruction makes of two of them, with the
/// arithmetic that cannot trap.
pub(crate) type Num = Wrapping<i128>;

/// A D register, or the Q register that is it and the next.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Width {
    D,
    Q,
}

impl Width {
    /// Bit 0 of a NEON record's `extra`.
    pub(crate) const fn of(extra: u8) -> Width {
        if extra & 1 != 0 { Width::Q } else { Width::D }
    }

    pub(crate) const fn bits(self) -> u32 {
        match self {
            Width::D => 64,
            Width::Q => 128,
        }
    }
}

/// How wide a lane is.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Lane {
    B,
    H,
    W,
    X,
}

impl Lane {
    pub(crate) const fn bits(self) -> u32 {
        match self {
            Lane::B => 8,
            Lane::H => 16,
            Lane::W => 32,
            Lane::X => 64,
        }
    }

    pub(crate) const fn bytes(self) -> u32 {
        self.bits() >> 3
    }

    /// How many lanes this wide there are in `bits` bits.
    pub(crate) const fn lanes_in(self, bits: u32) -> u32 {
        match self {
            Lane::B => bits >> 3,
            Lane::H => bits >> 4,
            Lane::W => bits >> 5,
            Lane::X => bits >> 6,
        }
    }

    pub(crate) const fn mask(self) -> u64 {
        match self {
            Lane::B => 0xFF,
            Lane::H => 0xFFFF,
            Lane::W => 0xFFFF_FFFF,
            Lane::X => u64::MAX,
        }
    }

    /// The lane twice as wide, which a widening instruction writes and a narrowing one reads.
    pub(crate) const fn doubled(self) -> Option<Lane> {
        match self {
            Lane::B => Some(Lane::H),
            Lane::H => Some(Lane::W),
            Lane::W => Some(Lane::X),
            Lane::X => None,
        }
    }

    pub(crate) const fn halved(self) -> Option<Lane> {
        match self {
            Lane::B => None,
            Lane::H => Some(Lane::B),
            Lane::W => Some(Lane::H),
            Lane::X => Some(Lane::W),
        }
    }

    /// One lane's bits repeated across a doubleword: every broadcast is this.
    pub(crate) const fn spread(self, v: u64) -> u64 {
        match self {
            Lane::B => (v & 0xFF).wrapping_mul(0x0101_0101_0101_0101),
            Lane::H => (v & 0xFFFF).wrapping_mul(0x0001_0001_0001_0001),
            Lane::W => (v & 0xFFFF_FFFF).wrapping_mul(0x0000_0001_0000_0001),
            Lane::X => v,
        }
    }

    pub(crate) const fn unsigned(self) -> Read {
        Read { lane: self, signed: false }
    }

    pub(crate) const fn signed(self) -> Read {
        Read { lane: self, signed: true }
    }
}

/// What a lane holds, as the assembler's datatype said: `.i`, `.s`, `.u` or `.f`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    Int,
    Signed,
    Unsigned,
    Float,
}

/// The first five bits of a NEON record's `extra`: `ios32::neonExtra`.
#[derive(Clone, Copy)]
pub(crate) struct Form {
    pub width: Width,
    pub lane: Lane,
    pub kind: Kind,
}

impl Form {
    /// The bits of `extra` that say what a lane is, and what they hold for singles.
    pub(crate) const LANE_AND_KIND: u8 = 0b1_1110;
    pub(crate) const SINGLES: u8 = (2 << 1) | (3 << 3);

    pub(crate) const fn of(extra: u8) -> Form {
        Form {
            width: Width::of(extra),
            lane: match (extra >> 1) & 3 {
                0 => Lane::B,
                1 => Lane::H,
                2 => Lane::W,
                3.. => Lane::X,
            },
            kind: match (extra >> 3) & 3 {
                0 => Kind::Int,
                1 => Kind::Signed,
                2 => Kind::Unsigned,
                3.. => Kind::Float,
            },
        }
    }

    /// How the lanes are read as numbers: with their sign where the datatype named one.
    pub(crate) const fn read(self) -> Read {
        Read { lane: self.lane, signed: matches!(self.kind, Kind::Signed) }
    }

    /// How many lanes the operand has.
    pub(crate) const fn lanes(self) -> u32 {
        self.lane.lanes_in(self.width.bits())
    }

    /// Whether the lanes are singles: the only float lanes there are.
    pub(crate) const fn is_f32(self) -> bool {
        matches!((self.kind, self.lane), (Kind::Float, Lane::W))
    }
}

/// How a lane's bits are read as a number.
#[derive(Clone, Copy)]
pub(crate) struct Read {
    pub lane: Lane,
    pub signed: bool,
}

impl Read {
    /// A lane's bits as the number they are.
    pub(crate) fn number(self, raw: u64) -> Num {
        Wrapping(match (self.signed, self.lane) {
            (false, _) => i128::from(raw),
            (true, Lane::B) => i128::from(raw as u8 as i8),
            (true, Lane::H) => i128::from(raw as u16 as i16),
            (true, Lane::W) => i128::from(raw as u32 as i32),
            (true, Lane::X) => i128::from(raw as i64),
        })
    }

    /// The nearest number a lane read this way can hold.
    pub(crate) fn saturate(self, v: Num) -> Num {
        let bits = self.lane.bits();
        let (lo, hi) = if self.signed {
            let top = 1i128.wrapping_shl(bits.wrapping_sub(1));
            (top.wrapping_neg(), top.wrapping_sub(1))
        } else {
            (0, 1i128.wrapping_shl(bits).wrapping_sub(1))
        };
        Wrapping(v.0.clamp(lo, hi))
    }

    /// The same, with `clamped` set where the number did not fit: what sets FPSCR.QC.
    pub(crate) fn saturate_noting(self, v: Num, clamped: &core::cell::Cell<bool>) -> Num {
        let r = self.saturate(v);
        if r != v {
            clamped.set(true);
        }
        r
    }

    /// The same lanes read twice as wide.
    pub(crate) fn doubled(self) -> Option<Read> {
        Some(Read { lane: self.lane.doubled()?, signed: self.signed })
    }
}

/// An operand's bytes as one integer, least significant lane first. A D operand is the low half.
#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct Bits(pub u128);

impl Bits {
    /// Lane `i` as bits, or nought past the end.
    pub(crate) fn raw(self, i: u32, lane: Lane) -> u64 {
        match i.checked_mul(lane.bits()) {
            Some(at) if at < 128 => self.0.wrapping_shr(at) as u64 & lane.mask(),
            _ => 0,
        }
    }

    /// Lane `i` as a number.
    pub(crate) fn lane(self, i: u32, read: Read) -> Num {
        read.number(self.raw(i, read.lane))
    }

    /// The first `count` lanes, as numbers.
    pub(crate) fn lanes(self, count: u32, read: Read) -> impl Iterator<Item = Num> + Clone {
        (0..count).map(move |i| self.lane(i, read))
    }

    /// Lanes put side by side, each cut to the lane's width.
    pub(crate) fn collect(lane: Lane, lanes: impl IntoIterator<Item = Num>) -> Bits {
        let mut out = 0u128;
        for (i, v) in (0u32..).zip(lanes) {
            if let Some(at) = i.checked_mul(lane.bits()).filter(|at| *at < 128) {
                out |= u128::from(v.0 as u64 & lane.mask()).wrapping_shl(at);
            }
        }
        Bits(out)
    }

    /// These bits with lane `i` replaced.
    pub(crate) fn with_lane(self, i: u32, lane: Lane, v: u64) -> Bits {
        match i.checked_mul(lane.bits()) {
            Some(at) if at < 128 => {
                let mask = u128::from(lane.mask()).wrapping_shl(at);
                Bits((self.0 & !mask) | u128::from(v & lane.mask()).wrapping_shl(at))
            }
            _ => self,
        }
    }

    /// Each lane made of the same lane of `self`.
    pub(crate) fn map(self, form: Form, read: Read, f: impl Fn(Num) -> Num) -> Bits {
        Bits::collect(read.lane, self.lanes(read.lane.lanes_in(form.width.bits()), read).map(f))
    }

    /// Each lane made of the same lane of `self` and of `other`.
    pub(crate) fn zip(self, other: Bits, count: u32, read: Read, f: impl Fn(Num, Num) -> Num) -> Bits {
        Bits::collect(read.lane, self.lanes(count, read).zip(other.lanes(count, read)).map(|(a, b)| f(a, b)))
    }

    pub(crate) const fn low(self) -> u64 {
        self.0 as u64
    }

    pub(crate) const fn high(self) -> u64 {
        (self.0 >> 64) as u64
    }

    pub(crate) const fn of_halves(low: u64, high: u64) -> Bits {
        Bits((low as u128) | ((high as u128) << 64))
    }
}

/// The index of a D register a record names. An unused field holds 0xFF and is masked to the
/// last one, which nothing then reads.
fn index(r: u8) -> usize {
    usize::from(r & 31)
}

impl Cpu {
    /// One D register.
    pub(crate) fn d(&self, r: u8) -> u64 {
        self.d.get(index(r)).copied().unwrap_or(0)
    }

    pub(crate) fn set_d(&mut self, r: u8, v: u64) {
        if let Some(slot) = self.d.get_mut(index(r)) {
            *slot = v;
        }
    }

    /// The two halves of the Q register that begins at `r`.
    fn pair(&self, r: u8) -> Ran<&[u64; 2]> {
        self.d.get(index(r)..).and_then(|rest| rest.first_chunk()).ok_or(Leave::Unmade)
    }

    fn pair_mut(&mut self, r: u8) -> Ran<&mut [u64; 2]> {
        self.d.get_mut(index(r)..).and_then(|rest| rest.first_chunk_mut()).ok_or(Leave::Unmade)
    }

    /// An operand as bits.
    pub(crate) fn bits(&self, r: u8, width: Width) -> Ran<Bits> {
        Ok(match width {
            Width::D => Bits(u128::from(self.d(r))),
            Width::Q => {
                let [low, high] = *self.pair(r)?;
                Bits::of_halves(low, high)
            }
        })
    }

    pub(crate) fn set_bits(&mut self, r: u8, width: Width, v: Bits) -> Ran {
        match width {
            Width::D => self.set_d(r, v.low()),
            Width::Q => *self.pair_mut(r)? = [v.low(), v.high()],
        }
        Ok(())
    }

    /// An operand in a host register. A D operand's upper half is nought.
    pub(crate) fn vector(&self, r: u8, width: Width) -> Ran<V> {
        Ok(match width {
            Width::D => simd::load_d(self.d.get(index(r)).unwrap_or(&0)),
            Width::Q => simd::load_q(self.pair(r)?),
        })
    }

    pub(crate) fn set_vector(&mut self, r: u8, width: Width, v: V) -> Ran {
        match width {
            Width::D => {
                if let Some(slot) = self.d.get_mut(index(r)) {
                    simd::store_d(slot, v);
                }
            }
            Width::Q => simd::store_q(self.pair_mut(r)?, v),
        }
        Ok(())
    }
}
