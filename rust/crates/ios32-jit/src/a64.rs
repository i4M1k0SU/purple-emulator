//! The arm64 instructions a block is made of, and the one place each becomes a word.
//!
//! Only the forms the emitter reaches for, spelled out and not assembled: an assembler that
//! parses text would price the parser, and what the JIT measures is emission. A form is a variant
//! of [`A64`] with its operands as types, and [`A64::encode`] is the only arithmetic on a word in
//! the crate. What the architecture calls an alias is a function here that answers the form it
//! is an alias of -- [`A64::mov`], [`A64::lsl`], [`A64::bfi`] -- so a site says what it means and
//! the encoding is still in one place.

use core::mem::{offset_of, size_of};

use ios32_interpreter::{Cpu, Interpreter, Tally};

use crate::cache::Guest;

/// A host register, by its number. Thirty-one is the zero register in every form here that takes
/// one; the stack pointer is named by the four forms that push and pop, and by nothing else.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct X(u8);

impl X {
    /// `x0`: the state both engines share, and the next guest pc as a block returns.
    pub const CPU: X = X(0);
    /// `x1`: what is left of the slice, in instructions, as a block is handed it and as it
    /// hands it back less what it ran. It is the one register of sixty-four bits a block
    /// counts in; while a block goes round inside itself it holds what will be left after
    /// the turn under way.
    pub const LEFT: X = X(1);
    /// `x2`: the host address of the guest's address nought.
    pub const BASE: X = X(2);
    /// The three a block computes in. None outlives the instruction that set it but the two a
    /// terminator parks its operands in.
    pub const S0: X = X(3);
    pub const S1: X = X(4);
    pub const S2: X = X(5);
    /// One more that a block computes in on its way out by a register's value, where it asks
    /// the table of arrivals and goes on into the block it finds with the guest's registers
    /// in their homes: callee-saved, so pushed with the last three homes by the loop's entry
    /// into a block ([`crate::cache::SAVED`]).
    pub const P0: X = X(22);
    /// The zero register.
    pub const ZR: X = X(31);

    /// A register a guest register lives in: one of [`crate::cache::HOMES`], or one pushed
    /// beside them.
    pub(crate) const fn pool(number: u8) -> X {
        X(number)
    }

    /// The register's number: which of the host's it is.
    pub const fn number(self) -> u8 {
        self.0
    }

    const fn bits(self) -> u32 {
        self.0 as u32
    }
}

/// A host floating-point register, by its number. `v0` to `v3` are what a record a block does
/// not keep floats for computes in, and none of them outlives the record that set it; the
/// fourth is there for one such record alone. The others a block uses are the float cache's
/// ([`crate::floats::POOL`]): `v4` to `v7` and `v16` to `v31`, which the caller of a block
/// keeps nothing in either. `v8` to `v15` are the caller's.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct V(u8);

impl V {
    pub const F0: V = V(0);
    pub const F1: V = V(1);
    pub const F2: V = V(2);
    pub const F3: V = V(3);

    /// The four, in order.
    pub const ALL: [V; 4] = [V::F0, V::F1, V::F2, V::F3];

    /// A register of the float cache's: see [`crate::floats::POOL`].
    pub(crate) const fn pool(number: u8) -> V {
        V(number)
    }

    /// The register's number: which of the host's it is.
    pub const fn number(self) -> u8 {
        self.0
    }

    const fn bits(self) -> u32 {
        self.0 as u32
    }
}

/// Which of the two precisions a floating-point form is of.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Precision {
    Single,
    Double,
}

impl Precision {
    /// How many bytes a value of it is.
    pub const fn bytes(self) -> u32 {
        match self {
            Precision::Single => 4,
            Precision::Double => 8,
        }
    }

    /// The power of two that is: what a load or a store scales its offset by.
    const fn scale(self) -> u32 {
        match self {
            Precision::Single => 2,
            Precision::Double => 3,
        }
    }

    /// Bit 22, which is the double's in every form of two or three registers.
    const fn bit(self) -> u32 {
        match self {
            Precision::Single => 0,
            Precision::Double => 1 << 22,
        }
    }
}

/// The floating-point instructions of two operands, the first named first.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FloatTwo {
    Add,
    Sub,
    Mul,
    /// The product, negated.
    Nmul,
    Div,
}

/// Those of three, each rounded once: with `rn` and `rm` multiplied and `ra` what the product
/// is added to or taken from, `ra + rn * rm`, `ra - rn * rm`, `-ra - rn * rm` and
/// `rn * rm - ra`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FloatThree {
    Madd,
    Msub,
    Nmadd,
    Nmsub,
}

/// And of one. The first two turn or clear the sign bit and nothing else, whatever the rest
/// is.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FloatOne {
    Neg,
    Abs,
    Sqrt,
}

/// How wide the lanes of a vector form are: the arrangement it is spelled with, on the whole
/// host register.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Lanes {
    /// `.16b`.
    B,
    /// `.8h`.
    H,
    /// `.4s`.
    S,
    /// `.2d`.
    D,
}

impl Lanes {
    /// The size field, bits 22 and 23 of the forms that have one.
    const fn size(self) -> u32 {
        match self {
            Lanes::B => 0,
            Lanes::H => 1,
            Lanes::S => 2,
            Lanes::D => 3,
        }
    }

    /// How many bytes a lane is.
    pub const fn bytes(self) -> u32 {
        1 << self.size()
    }

    /// How many lanes of this width a D register has.
    pub const fn in_d(self) -> u32 {
        match self {
            Lanes::B => 8,
            Lanes::H => 4,
            Lanes::S => 2,
            Lanes::D => 1,
        }
    }
}

/// The vector instructions of two operands that have one arrangement: the floats' on four
/// singles, and the bits' on sixteen bytes. `rn` is the first operand, whose NaN the host
/// answers before `rm`'s.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VectorTwo {
    Fadd,
    Fsub,
    Fmul,
    /// All ones in a lane where `rn` is greater than `rm`, and nought where it is not or
    /// either is a NaN.
    Fcmgt,
    /// The greater of each pair, as ARM's FPMax: a NaN either side the NaN, +0 of the zeros.
    Fmax,
    /// The lesser, as ARM's FPMin.
    Fmin,
    /// `rd` plus `rn` times `rm`, rounded once.
    Fmla,
    /// `rd` less `rn` times `rm`, rounded once.
    Fmls,
    And,
    Orr,
    Eor,
    /// `rn` and not `rm`.
    Bic,
    /// Each bit `rn`'s where `rd` has it set and `rm`'s where it has not.
    Bsl,
}

/// Those on integer lanes of a width: the same bits however a lane is read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VectorInt {
    Add,
    Sub,
    /// No lanes of sixty-four bits.
    Mul,
    /// `rd` plus `rn` times `rm`; no lanes of sixty-four bits.
    Mla,
    /// `rd` less `rn` times `rm`; likewise.
    Mls,
    /// The two halved, a half rounded up, taken a bit wider than the lane: unsigned lanes. No
    /// lanes of sixty-four bits.
    Urhadd,
    /// And signed ones.
    Srhadd,
}

/// The vector instructions of one operand on four singles: the sign turned or cleared, and
/// the conversions between singles and words -- to a word toward nought, saturated, a NaN
/// nought; to the nearest single.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VectorOne {
    Fneg,
    Fabs,
    Fcvtzs,
    Fcvtzu,
    Scvtf,
    Ucvtf,
}

/// And on integer lanes of a width: the most negative lane is its own negation and its own
/// absolute value.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VectorSign {
    Neg,
    Abs,
}

/// The permutes of two registers, each the one instruction that makes one of a guest permute's
/// two registers: on a D register's arrangement or a Q register's, which for a permute are not
/// the same thing.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Permute {
    /// The even lanes of `rn` and then of `rm`, read as one run: VUZP's first register.
    Uzp1,
    /// The odd lanes: VUZP's second.
    Uzp2,
    /// The low halves of `rn` and `rm`, a lane of each by turns: VZIP's first register.
    Zip1,
    /// The high halves: VZIP's second.
    Zip2,
    /// The even lanes of `rn`, each with the even lane of `rm` after it: VTRN's first register.
    Trn1,
    /// The odd lanes: VTRN's second.
    Trn2,
}

/// The lanes of each container of sixty-four, thirty-two or sixteen bits in the opposite order.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Reverse {
    In64,
    In32,
    In16,
}

/// The widening forms: the lanes of the low halves of `rn` and `rm` -- or of `rm` alone, beside
/// the wide lanes of `rn` -- each widened with its sign or without, into lanes twice as wide.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Widen {
    Uaddl,
    Saddl,
    /// A wide lane of `rn` plus a narrow one of `rm`.
    Uaddw,
    Saddw,
    Umull,
    Smull,
    /// `rd` plus the product.
    Umlal,
    Smlal,
    /// `rd` less the product.
    Umlsl,
    Smlsl,
}

/// The narrowing forms of a register of wide lanes, into the low half of the destination with
/// nought above it: cut, or clamped to the narrow lane signed, unsigned, or from signed to
/// unsigned.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Narrow {
    Xtn,
    Sqxtn,
    Uqxtn,
    Sqxtun,
}

/// The same after a shift right by an amount of at most the narrow lane's width, with half a
/// unit of what is kept added first where they round: the rounding shift, cut or clamped.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum NarrowShift {
    Shrn,
    Sqshrn,
    Uqshrn,
    Sqshrun,
}

/// A condition, in the encoding arm64 and ARM share. AL and NV are not here: an instruction under
/// either runs always and is under no condition.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum Cond {
    Eq,
    Ne,
    Cs,
    Cc,
    Mi,
    Pl,
    Vs,
    Vc,
    Hi,
    Ls,
    Ge,
    Lt,
    Gt,
    Le,
}

impl Cond {
    /// The condition that holds exactly when this one does not: the neighbour in the encoding.
    pub const fn inverted(self) -> Cond {
        match self {
            Cond::Eq => Cond::Ne,
            Cond::Ne => Cond::Eq,
            Cond::Cs => Cond::Cc,
            Cond::Cc => Cond::Cs,
            Cond::Mi => Cond::Pl,
            Cond::Pl => Cond::Mi,
            Cond::Vs => Cond::Vc,
            Cond::Vc => Cond::Vs,
            Cond::Hi => Cond::Ls,
            Cond::Ls => Cond::Hi,
            Cond::Ge => Cond::Lt,
            Cond::Lt => Cond::Ge,
            Cond::Gt => Cond::Le,
            Cond::Le => Cond::Gt,
        }
    }

    const fn bits(self) -> u32 {
        self as u32
    }
}

/// A shift folded into the instruction that consumes its operand.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum Shift {
    Lsl,
    Lsr,
    Asr,
    Ror,
}

/// An operand register's shift: the kind and the amount, nought to thirty-one.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Shifted {
    pub kind: Shift,
    pub amount: u8,
}

impl Shifted {
    /// The operand as it is.
    pub const NONE: Shifted = Shifted { kind: Shift::Lsl, amount: 0 };

    const fn bits(self) -> u32 {
        ((self.kind as u32) << 22) | (((self.amount & 63) as u32) << 10)
    }
}

/// Add or subtract, of every form that is one or the other.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Sum {
    Add,
    Sub,
}

/// Whether an instruction leaves its result's flags in NZCV.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum SetFlags {
    No,
    Yes,
}

/// The three bitwise operations. With its operand inverted each is another: BIC, ORN, EON.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Logic {
    And,
    Orr,
    Eor,
}

/// Whether a bitwise operation's second operand is inverted first.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Invert {
    No,
    Yes,
}

/// The three bitfield moves every shift and extension is one of.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Field {
    /// UBFM: the field, zero above it.
    Unsigned,
    /// SBFM: the field, its top bit above it.
    Signed,
    /// BFM: the field, the destination's own bits around it.
    Insert,
}

/// Which half of a word a wide move writes.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Half {
    Low,
    High,
}

/// One operand, one result.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Unary {
    Clz,
    Rev,
    Rev16,
}

/// A guest load or store: the width, and for a load what fills the word above it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Access {
    Ldr,
    Ldrb,
    Ldrh,
    Ldrsb,
    Ldrsh,
    Str,
    Strb,
    Strh,
}

impl Access {
    pub const fn is_load(self) -> bool {
        match self {
            Access::Ldr | Access::Ldrb | Access::Ldrh | Access::Ldrsb | Access::Ldrsh => true,
            Access::Str | Access::Strb | Access::Strh => false,
        }
    }
}

/// One of the guest's four flags, each a byte of the shared state.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Flag {
    N,
    Z,
    C,
    V,
}

/// Where the guest's flags are in the state both engines share: four bytes that are one aligned
/// word, N lowest. The interpreter's `Cpu` and the C++'s `RecompilerCpu` are held to this where the
/// library is made and where it is linked.
pub const FLAGS_OFFSET: u32 = 128;

/// Where the guest's D registers are in the state, eight bytes each; an S register is half of
/// one, the even ones the low halves. Where FPSCR's four flags are, bytes that are one aligned
/// word as the core's are, N lowest; and where the rest of FPSCR is.
pub const D_OFFSET: u32 = offset_of!(Cpu, d) as u32;
pub const FP_FLAGS_OFFSET: u32 = offset_of!(Cpu, fp_n) as u32;
pub const FPSCR_OFFSET: u32 = offset_of!(Cpu, fpscr) as u32;

const _: () = assert!(
    D_OFFSET.is_multiple_of(8)
        && FP_FLAGS_OFFSET.is_multiple_of(4)
        && FPSCR_OFFSET.is_multiple_of(4)
        && offset_of!(Cpu, fp_z) as u32 == FP_FLAGS_OFFSET + 1
        && offset_of!(Cpu, fp_c) as u32 == FP_FLAGS_OFFSET + 2
        && offset_of!(Cpu, fp_v) as u32 == FP_FLAGS_OFFSET + 3
        // Every offset a form scales is within its twelve bits.
        && (size_of::<Cpu>() as u32) < 4096,
    "the float registers and FPSCR's flags are where a block reads them as words"
);

/// Where the state keeps where the records of its cached image begin, sixty-four bits: what
/// says which image an interpreter is in, to a block that asks the table of arrivals.
pub const CODE_OFFSET: u32 = offset_of!(Interpreter, code) as u32;

/// Where the state keeps the instruction set the last branch named, a byte: nought once an
/// arrival has taken it.
pub const WANT_OFFSET: u32 = offset_of!(Interpreter, want_mode) as u32;

const _: () = assert!(WANT_OFFSET < 4096, "a byte's offset is twelve bits");

/// Where the state keeps whether the reservation an LDREX made stands, a byte of the guest's
/// `Cpu` beside where it was made, at what width and what was read there: the interpreter's
/// LDREX sets it and its STREX asks it, and CLREX, the interpreter's and a block's
/// ([`crate::form::Form::ClearExclusive`]), makes it nought. Within the twelve bits a store of
/// a byte scales by one, as every offset of the `Cpu` is (above).
pub const EXCL_VALID_OFFSET: u32 = offset_of!(Cpu, excl_valid) as u32;

/// Where a guest S register is in the state: `ios32_interpreter`'s `Cpu::s`, which masks the
/// number a record gives to five bits.
pub const fn s_offset(number: u8) -> u32 {
    D_OFFSET.wrapping_add(((number & 31) as u32) << 2)
}

/// And a D register: `Cpu::d`.
pub const fn d_offset(number: u8) -> u32 {
    D_OFFSET.wrapping_add(((number & 31) as u32) << 3)
}

/// Where one of FPSCR's four flags is.
pub const fn fp_flag_offset(flag: Flag) -> u32 {
    match flag {
        Flag::N => FP_FLAGS_OFFSET,
        Flag::Z => FP_FLAGS_OFFSET + 1,
        Flag::C => FP_FLAGS_OFFSET + 2,
        Flag::V => FP_FLAGS_OFFSET + 3,
    }
}

impl Flag {
    /// The flag's byte of the state.
    const fn offset(self) -> u32 {
        match self {
            Flag::N => FLAGS_OFFSET,
            Flag::Z => FLAGS_OFFSET | 1,
            Flag::C => FLAGS_OFFSET | 2,
            Flag::V => FLAGS_OFFSET | 3,
        }
    }
}

const _: () = assert!(FLAGS_OFFSET.is_multiple_of(4), "the four flag bytes are one word, which the reload reads");

/// One of the counts of the state a block keeps in its own words, each a word of sixty-four
/// bits: the instructions run and the compares answered with their branch; what was left of
/// the slice when a block that goes round inside itself was entered; and of such a block, in
/// the state's tally, the turns it took after its first and how often it left for its own
/// first record with less left than a turn.
///
/// `TurnsFrom` is a block's own word of the state, and has a second use that is no count: a
/// block that leaves by a register's value says there which of its ways out that was, where
/// the loop has to know (`emit::SEE_WAY`). The block has read what it kept there by then.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Count {
    Steps,
    FusedPairs,
    TurnsFrom,
    Turns,
    TurnsCut,
    /// In the state's tally, the blocks entered by a link: from another block's way out, with
    /// no arrival between.
    Linked,
    /// In the state's tally, the ways out by a register's value that found a block in the
    /// table of arrivals and went on into it.
    Probed,
}

impl Count {
    /// Every one of them.
    pub const ALL: [Count; 7] = [
        Count::Steps,
        Count::FusedPairs,
        Count::TurnsFrom,
        Count::Turns,
        Count::TurnsCut,
        Count::Linked,
        Count::Probed,
    ];

    /// Where it is in the state.
    pub const fn offset(self) -> u32 {
        (match self {
            Count::Steps => offset_of!(Interpreter, steps),
            Count::FusedPairs => offset_of!(Interpreter, fused_pairs),
            Count::TurnsFrom => offset_of!(Interpreter, turns_from),
            Count::Turns => offset_of!(Interpreter, tally).wrapping_add(offset_of!(Tally, turns)),
            Count::TurnsCut => offset_of!(Interpreter, tally).wrapping_add(offset_of!(Tally, turns_cut)),
            Count::Linked => offset_of!(Interpreter, tally).wrapping_add(offset_of!(Tally, linked)),
            Count::Probed => offset_of!(Interpreter, tally).wrapping_add(offset_of!(Tally, probed)),
        }) as u32
    }
}

const _: () = assert!(
    Count::Steps.offset().is_multiple_of(8)
        && Count::FusedPairs.offset().is_multiple_of(8)
        && Count::TurnsFrom.offset().is_multiple_of(8)
        && Count::Turns.offset().is_multiple_of(8)
        && Count::TurnsCut.offset().is_multiple_of(8)
        && Count::Linked.offset().is_multiple_of(8)
        && Count::Probed.offset().is_multiple_of(8)
        && CODE_OFFSET.is_multiple_of(8)
        // Every offset the scaled form reaches is within its twelve bits of eight bytes.
        && size_of::<Interpreter>() < 4096 * 8,
    "the counts a block keeps are words of sixty-four bits where a block reads them as that"
);

/// One arm64 instruction, 32-bit operands throughout but for the four that touch the stack.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum A64 {
    /// `movz`: sixteen bits into one half, the other zero.
    MovZ {
        rd: X,
        imm16: u16,
        half: Half,
    },
    /// `movk`: sixteen bits into one half, the other kept.
    MovK {
        rd: X,
        imm16: u16,
        half: Half,
    },
    /// `add`/`sub` of twelve bits, or of twelve bits shifted left by twelve.
    SumImm {
        op: Sum,
        flags: SetFlags,
        rd: X,
        rn: X,
        imm12: u16,
        lsl12: bool,
    },
    /// `add`/`sub` of a register, shifted.
    SumReg {
        op: Sum,
        flags: SetFlags,
        rd: X,
        rn: X,
        rm: X,
        shift: Shifted,
    },
    /// `adc`/`sbc`.
    SumCarry {
        op: Sum,
        flags: SetFlags,
        rd: X,
        rn: X,
        rm: X,
    },
    /// `and`/`orr`/`eor` of a register, shifted, and `bic`/`orn`/`eon` with it inverted. None sets
    /// flags: the one that does is [`A64::Tst`].
    Logical {
        op: Logic,
        invert: Invert,
        rd: X,
        rn: X,
        rm: X,
        shift: Shifted,
    },
    /// `tst`: `ands` into the zero register. N and Z of the AND; C and V cleared.
    Tst {
        rn: X,
        rm: X,
    },
    /// `madd`/`msub`: `ra` plus or minus `rn * rm`.
    MulAdd {
        op: Sum,
        rd: X,
        rn: X,
        rm: X,
        ra: X,
    },
    /// `umaddl`, `smaddl`, `umsubl`, `smsubl`: all sixty-four bits of `ra` plus or less the
    /// product of the words `rn` and `rm`, each with nought or its sign above it, into all
    /// sixty-four of `rd`.
    MulLong {
        op: Sum,
        signed: bool,
        rd: X,
        rn: X,
        rm: X,
        ra: X,
    },
    /// `orr xd, xlow, xhigh, lsl #32`: two words as one of sixty-four bits. Each register has
    /// nought above its word, as one that holds a guest's has.
    JoinHalves {
        rd: X,
        low: X,
        high: X,
    },
    /// `lsr xd, xn, #32`: the high word of sixty-four bits, with nought above it.
    HighHalf {
        rd: X,
        rn: X,
    },
    /// `sdiv`/`udiv`. A division by zero is zero, and the most negative over minus one wraps.
    Div {
        signed: bool,
        rd: X,
        rn: X,
        rm: X,
    },
    Unary {
        op: Unary,
        rd: X,
        rn: X,
    },
    /// UBFM, SBFM or BFM with `immr` and `imms` as the architecture has them.
    Bitfield {
        kind: Field,
        rd: X,
        rn: X,
        immr: u8,
        imms: u8,
    },
    /// `lslv`, `lsrv`, `asrv`, `rorv`: `rn` shifted by the low five bits of `rm`. The guest
    /// takes the low byte of its register whole, so of the three that are no rotation these
    /// are the guest's only up to thirty-one: see `emit::Emitter::shift_by_register`.
    ShiftBy {
        kind: Shift,
        rd: X,
        rn: X,
        rm: X,
    },
    /// `lslv`, `lsrv`, `asrv` of sixty-four bits: `rn` shifted by the low six bits of `rm`. What
    /// a shift with the flags by a register is asked for its carry: see
    /// `emit::Emitter::carry_by_register`.
    ShiftBy64 {
        kind: Shift,
        rd: X,
        rn: X,
        rm: X,
    },
    /// UBFM, SBFM or BFM of sixty-four bits, with `immr` and `imms` as the architecture has
    /// them: `ubfx x, x, #32, #1`, `sbfiz x, x, #1, #32`.
    Bitfield64 {
        kind: Field,
        rd: X,
        rn: X,
        immr: u8,
        imms: u8,
    },
    /// `orr xd, xn, xm, lsl #by`: all sixty-four bits.
    Orr64 {
        rd: X,
        rn: X,
        rm: X,
        by: u8,
    },
    /// `extr`: thirty-two bits out of `rn:rm`, from bit `lsb` of `rm`.
    Extract {
        rd: X,
        rn: X,
        rm: X,
        lsb: u8,
    },
    /// A guest access: `[BASE, addr, uxtw]`. The 4 GiB window at a fixed base means a guest
    /// address is an unsigned 32-bit index off it, with no bounds check and nothing to add.
    Guest {
        access: Access,
        rt: X,
        addr: X,
    },
    /// A guest register out of the shared state.
    LoadReg {
        rt: X,
        guest: Guest,
    },
    /// A guest register into it.
    StoreReg {
        rt: X,
        guest: Guest,
    },
    /// `ldp wt, wt2, [x0, #offset]`: two guest registers out of the state, `guest` and the one
    /// after it, into two host registers -- what the loop's entry into a block loads the
    /// homes by.
    LoadRegPair {
        rt: X,
        rt2: X,
        guest: Guest,
    },
    /// `stp wt, wt2, [x0, #offset]`: the two back -- what a way back to the loop stores them by.
    StoreRegPair {
        rt: X,
        rt2: X,
        guest: Guest,
    },
    /// The four flag bytes, as the one word they are.
    LoadFlags {
        rt: X,
    },
    /// One flag, a byte of nought or one, into `rt`.
    LoadFlag {
        rt: X,
        flag: Flag,
    },
    /// The low byte of `rt` into one flag.
    StoreFlag {
        rt: X,
        flag: Flag,
    },
    /// `b.cond` over `words` instructions, this one counted.
    BranchIf {
        cond: Cond,
        words: u32,
    },
    /// `cbz`: over `words` instructions, this one counted, if the low word of `rt` is nought.
    /// The one branch a block makes that asks nothing of NZCV, which may be the guest's.
    BranchIfZero {
        rt: X,
        words: u32,
    },
    /// `ldrb wt, [xt]` of a register that holds nought: a load from the host's own address
    /// nought, which nothing is ever mapped at. The word a null-page guard leaves by: see
    /// `emit::Emitter::guard_null_page`.
    HostNull {
        rt: X,
    },
    /// `cset`: one if the condition holds.
    Cset {
        rd: X,
        cond: Cond,
    },
    /// `csel`: `rn` if the condition holds and `rm` if it does not.
    Select {
        cond: Cond,
        rd: X,
        rn: X,
        rm: X,
    },
    /// `orr xd, xd, #0x1_0000_0000`: the mark of a destination a register held, above the word
    /// it is. See `emit::BY_VALUE`.
    MarkByValue {
        rd: X,
    },
    /// A word of the state, by its offset: a guest S register as bits, FPSCR, the word FPSCR's
    /// four flags are.
    LoadWord {
        rt: X,
        offset: u32,
    },
    /// And into it. The zero register stores nought.
    StoreWord {
        rt: X,
        offset: u32,
    },
    /// One byte of the state from the low byte of `rt`: one of FPSCR's flags, the set the last
    /// branch named, or whether a reservation stands ([`EXCL_VALID_OFFSET`]).
    StoreByte {
        rt: X,
        offset: u32,
    },
    /// A guest float register out of the state, as a single or a double.
    LoadFloat {
        size: Precision,
        rt: V,
        offset: u32,
    },
    /// And into it: four bytes or eight, and none beside them.
    StoreFloat {
        size: Precision,
        rt: V,
        offset: u32,
    },
    /// A guest access of a float register: `[BASE, addr, uxtw]`, as [`A64::Guest`].
    GuestFloat {
        load: bool,
        size: Precision,
        rt: V,
        addr: X,
    },
    /// `fadd`, `fsub`, `fmul`, `fnmul`, `fdiv`: `rn` is the first operand, whose NaN the host
    /// answers before `rm`'s.
    FloatTwo {
        op: FloatTwo,
        size: Precision,
        rd: V,
        rn: V,
        rm: V,
    },
    /// `fmadd`, `fmsub`, `fnmadd`, `fnmsub`.
    FloatThree {
        op: FloatThree,
        size: Precision,
        rd: V,
        rn: V,
        rm: V,
        ra: V,
    },
    /// `fneg`, `fabs`, `fsqrt`.
    FloatOne {
        op: FloatOne,
        size: Precision,
        rd: V,
        rn: V,
    },
    /// `fcvt`: `rn`, of the other precision, as a value of `to`.
    FloatConvert {
        to: Precision,
        rd: V,
        rn: V,
    },
    /// `scvtf`/`ucvtf`: a word as a double, which every word is exactly.
    FloatFromWord {
        signed: bool,
        rd: V,
        rn: X,
    },
    /// `fcvtzs`/`fcvtzu`: a double as a word, toward nought, saturated, a NaN nought.
    FloatToWord {
        signed: bool,
        rd: X,
        rn: V,
    },
    /// `fcmp`: the host's NZCV of `rn` against `rm`. Unordered is C and V.
    FloatCompare {
        size: Precision,
        rn: V,
        rm: V,
    },
    /// `fcmp` against nought.
    FloatCompareZero {
        size: Precision,
        rn: V,
    },
    /// `fcmpe`: `fcmp`, raising IOC for a quiet NaN too, as VCMPE does.
    FloatCompareSignalling {
        size: Precision,
        rn: V,
        rm: V,
    },
    /// `fcmpe` against nought.
    FloatCompareZeroSignalling {
        size: Precision,
        rn: V,
    },
    /// A guest Q register out of the state, sixteen bytes: `ldur`, whose offset is in bytes
    /// and under 256 -- the registers are eight bytes into a sixteen, so the scaled form
    /// reaches none of them. Every Q register from d0 to d14 is one this reaches.
    LoadQ {
        rt: V,
        offset: u32,
    },
    /// And into it: `stur`.
    StoreQ {
        rt: V,
        offset: u32,
    },
    /// The same of any Q register, its offset in a host register: `ldr qt, [x0, xm]`.
    LoadQAt {
        rt: V,
        offset: X,
    },
    /// `str qt, [x0, xm]`.
    StoreQAt {
        rt: V,
        offset: X,
    },
    /// The low halfword of `rt` into two bytes of the state: a lane of a guest D register.
    StoreHalf {
        rt: X,
        offset: u32,
    },
    /// A vector instruction of two operands, on four singles or on the bits.
    Vector {
        op: VectorTwo,
        rd: V,
        rn: V,
        rm: V,
    },
    /// One on integer lanes.
    VectorInt {
        op: VectorInt,
        lanes: Lanes,
        rd: V,
        rn: V,
        rm: V,
    },
    /// One of one operand, on four singles.
    VectorOne {
        op: VectorOne,
        rd: V,
        rn: V,
    },
    /// `neg` and `abs` of integer lanes.
    VectorSign {
        op: VectorSign,
        lanes: Lanes,
        rd: V,
        rn: V,
    },
    /// `dup`: the low bits of a general register in every lane. With lanes of sixty-four
    /// bits it is the register's whole sixty-four, whose upper half a block keeps nought.
    Dup {
        lanes: Lanes,
        rd: V,
        rn: X,
    },
    /// `dup`: lane `index` of `rn` in every lane.
    DupLane {
        lanes: Lanes,
        rd: V,
        rn: V,
        index: u8,
    },
    /// `mov vd.<lanes>[index], vn.<lanes>[from]`: one lane of `rn` into one of `rd`, the rest
    /// of `rd` kept.
    InsLane {
        lanes: Lanes,
        rd: V,
        index: u8,
        rn: V,
        from: u8,
    },
    /// `mov vd.<lanes>[index], wn`: the low bits of a general register into one lane, the
    /// rest kept.
    InsCore {
        lanes: Lanes,
        rd: V,
        index: u8,
        rn: X,
    },
    /// `umov wd, vn.<lanes>[index]`: one lane into a general register, nought above it.
    Umov {
        lanes: Lanes,
        rd: X,
        rn: V,
        index: u8,
    },
    /// `fmov sd, wn` and `fmov dd, xn`: a general register's bits as a float, nought above them.
    FmovFromCore {
        size: Precision,
        rd: V,
        rn: X,
    },
    /// `fmov wd, sn` and `fmov xd, dn`: a float's bits into a general register.
    FmovToCore {
        size: Precision,
        rd: X,
        rn: V,
    },
    /// `uzp1`, `zip2`, `trn1` and the rest: one of a permute's two registers, on the lanes of
    /// a D register (`.8b`, `.4h`, `.2s`) or of a Q one (`.16b` to `.2d`).
    Permute {
        op: Permute,
        lanes: Lanes,
        quad: bool,
        rd: V,
        rn: V,
        rm: V,
    },
    /// `rev64`, `rev32`, `rev16` on the whole register: no container crosses a D register's
    /// sixty-four bits.
    Reverse {
        op: Reverse,
        lanes: Lanes,
        rd: V,
        rn: V,
    },
    /// A widening form, of the low halves: `lanes` the narrow lanes.
    Widen {
        op: Widen,
        lanes: Lanes,
        rd: V,
        rn: V,
        rm: V,
    },
    /// A narrowing form into the low half: `lanes` the narrow lanes.
    Narrow {
        op: Narrow,
        lanes: Lanes,
        rd: V,
        rn: V,
    },
    /// A shift right by `shift` -- one to the narrow lane's width -- and a narrowing; with
    /// `round`, half a unit of what is kept added first (`rshrn`, `sqrshrn`, ...).
    NarrowShift {
        op: NarrowShift,
        round: bool,
        lanes: Lanes,
        shift: u8,
        rd: V,
        rn: V,
    },
    /// `srshr`, `urshr` -- and without `round`, `sshr` and `ushr` -- by `shift`, one to the
    /// lane's width, on the whole register.
    ShiftRight {
        signed: bool,
        round: bool,
        lanes: Lanes,
        shift: u8,
        rd: V,
        rn: V,
    },
    /// `movz x0, #3, lsl #32`: what a block answers that was not entered -- see
    /// `emit::NOT_ENTERED`.
    AnswerNotEntered,
    /// A count of the state, all sixty-four bits of it: `ldr xt, [x0, #offset]`.
    LoadCount {
        rt: X,
        count: Count,
    },
    /// And into it.
    StoreCount {
        rt: X,
        count: Count,
    },
    /// `add`/`sub` of twelve bits on registers of sixty-four: what a block adds to a count,
    /// and takes from what is left of the slice.
    CountImm {
        op: Sum,
        rd: X,
        rn: X,
        imm12: u16,
    },
    /// The same of a register.
    CountReg {
        op: Sum,
        rd: X,
        rn: X,
        rm: X,
    },
    /// `udiv` of sixty-four bits: how many turns so many instructions were.
    CountDiv {
        rd: X,
        rn: X,
        rm: X,
    },
    /// `mul` of sixty-four bits.
    CountMul {
        rd: X,
        rn: X,
        rm: X,
    },
    /// `tbnz xt, #63, .+words`: over `words` instructions, forward or back, where `rt` is
    /// negative. It asks nothing of NZCV: what is left of the slice is not enough.
    LeaveIfNegative {
        rt: X,
        words: i32,
    },
    /// `b .+words`: the one word of a block that is written over after the block is where it
    /// runs, and only ever with another of itself -- a way out to an address, which goes to
    /// the words after it until it is linked to the block at that address, and the turn of a
    /// block that goes round inside itself.
    B {
        words: i32,
    },
    /// `cbnz wt, .+words`.
    BranchIfNotZero {
        rt: X,
        words: i32,
    },
    /// `ldr xt, .+words`: sixty-four bits a block keeps behind its words.
    LoadLiteral {
        rt: X,
        words: u32,
    },
    /// `mov xd, xm`, all sixty-four bits.
    MoveWhole {
        rd: X,
        rm: X,
    },
    /// `orr xd, xd, #(1 << 34)`: the mark of a way out the state says more of -- see
    /// `emit::SEE_WAY`.
    MarkSeeWay {
        rd: X,
    },
    /// `ldadd xs, xs, [xn]`: adds `rs` to the sixty-four bits at `rn`, in one step no other
    /// thread comes between. What a JIT that counts what runs counts a block by, from inside
    /// the block.
    AddAtomic {
        rs: X,
        rn: X,
    },
    /// `ldr xt, [xn, #offset]`: sixty-four bits at a multiple of eight bytes from where a
    /// host register points -- the cell that names the table of arrivals, the table's mask,
    /// one of its slots, a word of what a slot names, and the state's own (`rn` the state).
    LoadAt {
        rt: X,
        rn: X,
        offset: u32,
    },
    /// `and xd, xn, xm, lsr #1`: which slot of the table an address is at -- the address by
    /// two, under the table's mask.
    AndHalved {
        rd: X,
        rn: X,
        rm: X,
    },
    /// `add xd, xn, xm, lsl #3`: where slot `rm` of the table at `rn` is, less the word the
    /// mask is.
    AddScaled {
        rd: X,
        rn: X,
        rm: X,
    },
    /// `cbz xt, .+words`: over `words` instructions, this one counted, if all sixty-four
    /// bits of `rt` are nought. A slot that shows nothing.
    BranchIfNought {
        rt: X,
        words: u32,
    },
    /// `eor xd, xn, xm`, all sixty-four bits: what a way out by a register's value tells two
    /// words apart by, where it asks the table of arrivals. Not a compare: the guest's flags
    /// are the host's there, and go on into the block it finds.
    EorWhole {
        rd: X,
        rn: X,
        rm: X,
    },
    /// `cbnz xt, .+words`: over `words` instructions, this one counted, if any of the sixty-four
    /// bits of `rt` is not nought. Two words that are not the same.
    BranchIfSome {
        rt: X,
        words: u32,
    },
    /// `br xn`: into the block a way out by a register's value found in the table of
    /// arrivals, at its entry for links.
    BranchTo {
        rn: X,
    },
    /// `orr xd, xd, #(1 << 35)`: the mark of a way out that asked the table of arrivals -- see
    /// `emit::PROBED`.
    MarkProbed {
        rd: X,
    },
    /// `orr xd, xd, #(1 << 36)`: the mark that it found a block there -- see `emit::PROBE_HIT`.
    MarkHit {
        rd: X,
    },
    MrsNzcv {
        rt: X,
    },
    MsrNzcv {
        rt: X,
    },
    /// `dmb ish`: no load or store after it is made, as the other threads of the process see
    /// it, before every one in front of it is -- what a block makes of each of a guest's DMB,
    /// DSB and ISB ([`crate::form::Form::Fence`]), and what the interpreter's `fence(SeqCst)`
    /// for them is on this host, so the two engines answer them with one instruction. Inner
    /// shareable is every core of the machine, and so every host thread the guest's threads
    /// run on. It is enough for the three as a guest in user mode uses them on its own memory:
    /// what a DSB adds to a DMB is a wait for cache and TLB maintenance, and for the
    /// instructions after it, none of which a guest here issues or can watch -- its caches
    /// are the system's to clean, through a call, and its code is the records it was lowered
    /// to, not words the host fetches -- and an ISB orders no load or store at all. Where a
    /// guest leans on one for the acquire of a load (the load, a branch on it, the ISB), a full
    /// barrier is more than that.
    DmbIsh,
    Ret,
    /// `stp a, b, [sp, #-16]!`.
    PushPair {
        a: X,
        b: X,
    },
    /// `ldp a, b, [sp], #16`.
    PopPair {
        a: X,
        b: X,
    },
    /// `str a, [sp, #-16]!`.
    Push {
        a: X,
    },
    /// `ldr a, [sp], #16`.
    Pop {
        a: X,
    },
}

impl A64 {
    /// `mov rd, rm`: ORR with the zero register.
    pub const fn mov(rd: X, rm: X) -> A64 {
        A64::Logical { op: Logic::Orr, invert: Invert::No, rd, rn: X::ZR, rm, shift: Shifted::NONE }
    }

    /// `lsl rd, rn, #by`, for one to thirty-one.
    pub const fn lsl(rd: X, rn: X, by: u8) -> A64 {
        A64::Bitfield { kind: Field::Unsigned, rd, rn, immr: 32u8.wrapping_sub(by) & 31, imms: 31u8.wrapping_sub(by) }
    }

    /// `lsr rd, rn, #by`.
    pub const fn lsr(rd: X, rn: X, by: u8) -> A64 {
        A64::Bitfield { kind: Field::Unsigned, rd, rn, immr: by, imms: 31 }
    }

    /// `asr rd, rn, #by`.
    pub const fn asr(rd: X, rn: X, by: u8) -> A64 {
        A64::Bitfield { kind: Field::Signed, rd, rn, immr: by, imms: 31 }
    }

    /// `ror rd, rn, #by`: EXTR of the register with itself.
    pub const fn ror(rd: X, rn: X, by: u8) -> A64 {
        A64::Extract { rd, rn, rm: rn, lsb: by }
    }

    /// `ubfiz`: the low `width` bits of `rn` at bit `lsb`, zero around them.
    pub const fn ubfiz(rd: X, rn: X, lsb: u8, width: u8) -> A64 {
        A64::Bitfield { kind: Field::Unsigned, rd, rn, immr: 32u8.wrapping_sub(lsb) & 31, imms: width.wrapping_sub(1) }
    }

    /// `bfi`: the low `width` bits of `rn` at bit `lsb` of `rd`, the rest of `rd` kept.
    pub const fn bfi(rd: X, rn: X, lsb: u8, width: u8) -> A64 {
        A64::Bitfield { kind: Field::Insert, rd, rn, immr: 32u8.wrapping_sub(lsb) & 31, imms: width.wrapping_sub(1) }
    }

    /// `uxtb`/`uxth`/`sxtb`/`sxth`: the low `bits` of `rn`, zero or its sign above.
    pub const fn extend(kind: Field, rd: X, rn: X, bits: u8) -> A64 {
        A64::Bitfield { kind, rd, rn, immr: 0, imms: bits.wrapping_sub(1) }
    }

    /// The word.
    pub const fn encode(self) -> u32 {
        const fn d(r: X) -> u32 {
            r.bits()
        }
        const fn n(r: X) -> u32 {
            r.bits() << 5
        }
        const fn a(r: X) -> u32 {
            r.bits() << 10
        }
        const fn m(r: X) -> u32 {
            r.bits() << 16
        }
        const fn half(h: Half) -> u32 {
            match h {
                Half::Low => 0,
                Half::High => 1 << 21,
            }
        }
        /// Bit 30 subtracts and bit 29 sets flags, in the three sums alike.
        const fn sum(op: Sum, flags: SetFlags) -> u32 {
            (match op {
                Sum::Add => 0,
                Sum::Sub => 1 << 30,
            }) | (match flags {
                SetFlags::No => 0,
                SetFlags::Yes => 1 << 29,
            })
        }
        const SP: u32 = 31 << 5;
        match self {
            A64::MovZ { rd, imm16, half: h } => 0x5280_0000 | half(h) | ((imm16 as u32) << 5) | d(rd),
            A64::MovK { rd, imm16, half: h } => 0x7280_0000 | half(h) | ((imm16 as u32) << 5) | d(rd),
            A64::SumImm { op, flags, rd, rn, imm12, lsl12 } => {
                0x1100_0000 | sum(op, flags) | ((lsl12 as u32) << 22) | (((imm12 & 0xFFF) as u32) << 10) | n(rn) | d(rd)
            }
            A64::SumReg { op, flags, rd, rn, rm, shift } => {
                0x0B00_0000 | sum(op, flags) | shift.bits() | m(rm) | n(rn) | d(rd)
            }
            A64::SumCarry { op, flags, rd, rn, rm } => 0x1A00_0000 | sum(op, flags) | m(rm) | n(rn) | d(rd),
            A64::Logical { op, invert, rd, rn, rm, shift } => {
                (match op {
                    Logic::And => 0x0A00_0000,
                    Logic::Orr => 0x2A00_0000,
                    Logic::Eor => 0x4A00_0000,
                }) | (match invert {
                    Invert::No => 0,
                    Invert::Yes => 1 << 21,
                }) | shift.bits()
                    | m(rm)
                    | n(rn)
                    | d(rd)
            }
            A64::Tst { rn, rm } => 0x6A00_0000 | m(rm) | n(rn) | d(X::ZR),
            A64::MulAdd { op, rd, rn, rm, ra } => {
                0x1B00_0000
                    | (match op {
                        Sum::Add => 0,
                        Sum::Sub => 0x8000,
                    })
                    | m(rm)
                    | a(ra)
                    | n(rn)
                    | d(rd)
            }
            A64::MulLong { op, signed, rd, rn, rm, ra } => {
                (if signed { 0x9B20_0000 } else { 0x9BA0_0000 })
                    | (match op {
                        Sum::Add => 0,
                        Sum::Sub => 0x8000,
                    })
                    | m(rm)
                    | a(ra)
                    | n(rn)
                    | d(rd)
            }
            A64::JoinHalves { rd, low, high } => 0xAA00_8000 | m(high) | n(low) | d(rd),
            A64::HighHalf { rd, rn } => 0xD360_FC00 | n(rn) | d(rd),
            A64::Div { signed, rd, rn, rm } => (if signed { 0x1AC0_0C00 } else { 0x1AC0_0800 }) | m(rm) | n(rn) | d(rd),
            A64::Unary { op, rd, rn } => {
                (match op {
                    Unary::Clz => 0x5AC0_1000,
                    Unary::Rev => 0x5AC0_0800,
                    Unary::Rev16 => 0x5AC0_0400,
                }) | n(rn)
                    | d(rd)
            }
            A64::Bitfield { kind, rd, rn, immr, imms } => {
                (match kind {
                    Field::Unsigned => 0x5300_0000,
                    Field::Signed => 0x1300_0000,
                    Field::Insert => 0x3300_0000,
                }) | (((immr & 63) as u32) << 16)
                    | (((imms & 63) as u32) << 10)
                    | n(rn)
                    | d(rd)
            }
            // The four are in the order of the shifts, from bit 10.
            A64::ShiftBy { kind, rd, rn, rm } => 0x1AC0_2000 | ((kind as u32) << 10) | m(rm) | n(rn) | d(rd),
            A64::ShiftBy64 { kind, rd, rn, rm } => 0x9AC0_2000 | ((kind as u32) << 10) | m(rm) | n(rn) | d(rd),
            A64::Bitfield64 { kind, rd, rn, immr, imms } => {
                (match kind {
                    Field::Unsigned => 0xD340_0000,
                    Field::Signed => 0x9340_0000,
                    Field::Insert => 0xB340_0000,
                }) | (((immr & 63) as u32) << 16)
                    | (((imms & 63) as u32) << 10)
                    | n(rn)
                    | d(rd)
            }
            A64::Orr64 { rd, rn, rm, by } => 0xAA00_0000 | m(rm) | (((by & 63) as u32) << 10) | n(rn) | d(rd),
            A64::Extract { rd, rn, rm, lsb } => 0x1380_0000 | m(rm) | (((lsb & 63) as u32) << 10) | n(rn) | d(rd),
            A64::Guest { access, rt, addr } => {
                (match access {
                    Access::Ldr => 0xB860_4800,
                    Access::Str => 0xB820_4800,
                    Access::Ldrb => 0x3860_4800,
                    Access::Strb => 0x3820_4800,
                    Access::Ldrh => 0x7860_4800,
                    Access::Strh => 0x7820_4800,
                    Access::Ldrsb => 0x38E0_4800,
                    Access::Ldrsh => 0x78E0_4800,
                }) | m(addr)
                    | n(X::BASE)
                    | d(rt)
            }
            // A register is a word of the state and its number is its index: the scaled offset.
            A64::LoadReg { rt, guest } => 0xB940_0000 | ((guest.number() as u32) << 10) | n(X::CPU) | d(rt),
            A64::StoreReg { rt, guest } => 0xB900_0000 | ((guest.number() as u32) << 10) | n(X::CPU) | d(rt),
            A64::LoadRegPair { rt, rt2, guest } => {
                0x2940_0000 | ((guest.number() as u32) << 15) | a(rt2) | n(X::CPU) | d(rt)
            }
            A64::StoreRegPair { rt, rt2, guest } => {
                0x2900_0000 | ((guest.number() as u32) << 15) | a(rt2) | n(X::CPU) | d(rt)
            }
            A64::LoadFlags { rt } => 0xB940_0000 | ((FLAGS_OFFSET / 4) << 10) | n(X::CPU) | d(rt),
            // A byte store's offset is unscaled.
            A64::LoadFlag { rt, flag } => 0x3940_0000 | (flag.offset() << 10) | n(X::CPU) | d(rt),
            A64::StoreFlag { rt, flag } => 0x3900_0000 | (flag.offset() << 10) | n(X::CPU) | d(rt),
            A64::BranchIf { cond, words } => 0x5400_0000 | ((words & 0x7_FFFF) << 5) | cond.bits(),
            A64::BranchIfZero { rt, words } => 0x3400_0000 | ((words & 0x7_FFFF) << 5) | d(rt),
            A64::HostNull { rt } => 0x3940_0000 | n(rt) | d(rt),
            // CSET is CSINC of the zero register under the opposite condition.
            A64::Cset { rd, cond } => 0x1A9F_07E0 | (cond.inverted().bits() << 12) | d(rd),
            A64::Select { cond, rd, rn, rm } => 0x1A80_0000 | m(rm) | (cond.bits() << 12) | n(rn) | d(rd),
            A64::MarkByValue { rd } => 0xB260_0000 | n(rd) | d(rd),
            // A word's offset is scaled by four, a byte's by one, a double's by eight.
            A64::LoadWord { rt, offset } => 0xB940_0000 | ((offset / 4) << 10) | n(X::CPU) | d(rt),
            A64::StoreWord { rt, offset } => 0xB900_0000 | ((offset / 4) << 10) | n(X::CPU) | d(rt),
            A64::StoreByte { rt, offset } => 0x3900_0000 | (offset << 10) | n(X::CPU) | d(rt),
            A64::LoadFloat { size, rt, offset } => {
                (match size {
                    Precision::Single => 0xBD40_0000,
                    Precision::Double => 0xFD40_0000,
                }) | ((offset >> size.scale()) << 10)
                    | n(X::CPU)
                    | rt.bits()
            }
            A64::StoreFloat { size, rt, offset } => {
                (match size {
                    Precision::Single => 0xBD00_0000,
                    Precision::Double => 0xFD00_0000,
                }) | ((offset >> size.scale()) << 10)
                    | n(X::CPU)
                    | rt.bits()
            }
            A64::GuestFloat { load, size, rt, addr } => {
                (match (load, size) {
                    (true, Precision::Single) => 0xBC60_4800,
                    (true, Precision::Double) => 0xFC60_4800,
                    (false, Precision::Single) => 0xBC20_4800,
                    (false, Precision::Double) => 0xFC20_4800,
                }) | m(addr)
                    | n(X::BASE)
                    | rt.bits()
            }
            A64::FloatTwo { op, size, rd, rn, rm } => {
                (match op {
                    FloatTwo::Add => 0x1E20_2800,
                    FloatTwo::Sub => 0x1E20_3800,
                    FloatTwo::Mul => 0x1E20_0800,
                    FloatTwo::Nmul => 0x1E20_8800,
                    FloatTwo::Div => 0x1E20_1800,
                }) | size.bit()
                    | (rm.bits() << 16)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::FloatThree { op, size, rd, rn, rm, ra } => {
                (match op {
                    FloatThree::Madd => 0x1F00_0000,
                    FloatThree::Msub => 0x1F00_8000,
                    FloatThree::Nmadd => 0x1F20_0000,
                    FloatThree::Nmsub => 0x1F20_8000,
                }) | size.bit()
                    | (rm.bits() << 16)
                    | (ra.bits() << 10)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::FloatOne { op, size, rd, rn } => {
                (match op {
                    FloatOne::Neg => 0x1E21_4000,
                    FloatOne::Abs => 0x1E20_C000,
                    FloatOne::Sqrt => 0x1E21_C000,
                }) | size.bit()
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::FloatConvert { to, rd, rn } => {
                (match to {
                    Precision::Double => 0x1E22_C000,
                    Precision::Single => 0x1E62_4000,
                }) | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::FloatFromWord { signed, rd, rn } => {
                (if signed { 0x1E62_0000 } else { 0x1E63_0000 }) | n(rn) | rd.bits()
            }
            A64::FloatToWord { signed, rd, rn } => {
                (if signed { 0x1E78_0000 } else { 0x1E79_0000 }) | (rn.bits() << 5) | d(rd)
            }
            A64::FloatCompare { size, rn, rm } => 0x1E20_2000 | size.bit() | (rm.bits() << 16) | (rn.bits() << 5),
            A64::FloatCompareZero { size, rn } => 0x1E20_2008 | size.bit() | (rn.bits() << 5),
            A64::FloatCompareSignalling { size, rn, rm } => {
                0x1E20_2010 | size.bit() | (rm.bits() << 16) | (rn.bits() << 5)
            }
            A64::FloatCompareZeroSignalling { size, rn } => 0x1E20_2018 | size.bit() | (rn.bits() << 5),
            // An unscaled offset is nine bits, signed; what is given is under 256.
            A64::LoadQ { rt, offset } => 0x3CC0_0000 | ((offset & 0xFF) << 12) | n(X::CPU) | rt.bits(),
            A64::StoreQ { rt, offset } => 0x3C80_0000 | ((offset & 0xFF) << 12) | n(X::CPU) | rt.bits(),
            A64::LoadQAt { rt, offset } => 0x3CE0_6800 | m(offset) | n(X::CPU) | rt.bits(),
            A64::StoreQAt { rt, offset } => 0x3CA0_6800 | m(offset) | n(X::CPU) | rt.bits(),
            A64::StoreHalf { rt, offset } => 0x7900_0000 | ((offset / 2) << 10) | n(X::CPU) | d(rt),
            A64::Vector { op, rd, rn, rm } => {
                (match op {
                    VectorTwo::Fadd => 0x4E20_D400,
                    VectorTwo::Fsub => 0x4EA0_D400,
                    VectorTwo::Fmul => 0x6E20_DC00,
                    VectorTwo::Fcmgt => 0x6EA0_E400,
                    VectorTwo::Fmax => 0x4E20_F400,
                    VectorTwo::Fmin => 0x4EA0_F400,
                    VectorTwo::Fmla => 0x4E20_CC00,
                    VectorTwo::Fmls => 0x4EA0_CC00,
                    VectorTwo::And => 0x4E20_1C00,
                    VectorTwo::Orr => 0x4EA0_1C00,
                    VectorTwo::Eor => 0x6E20_1C00,
                    VectorTwo::Bic => 0x4E60_1C00,
                    VectorTwo::Bsl => 0x6E60_1C00,
                }) | (rm.bits() << 16)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::VectorInt { op, lanes, rd, rn, rm } => {
                (match op {
                    VectorInt::Add => 0x4E20_8400,
                    VectorInt::Sub => 0x6E20_8400,
                    VectorInt::Mul => 0x4E20_9C00,
                    VectorInt::Mla => 0x4E20_9400,
                    VectorInt::Mls => 0x6E20_9400,
                    VectorInt::Urhadd => 0x6E20_1400,
                    VectorInt::Srhadd => 0x4E20_1400,
                }) | (lanes.size() << 22)
                    | (rm.bits() << 16)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::VectorOne { op, rd, rn } => {
                (match op {
                    VectorOne::Fneg => 0x6EA0_F800,
                    VectorOne::Fabs => 0x4EA0_F800,
                    VectorOne::Fcvtzs => 0x4EA1_B800,
                    VectorOne::Fcvtzu => 0x6EA1_B800,
                    VectorOne::Scvtf => 0x4E21_D800,
                    VectorOne::Ucvtf => 0x6E21_D800,
                }) | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::VectorSign { op, lanes, rd, rn } => {
                (match op {
                    VectorSign::Neg => 0x6E20_B800,
                    VectorSign::Abs => 0x4E20_B800,
                }) | (lanes.size() << 22)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            // The lane's width is the lowest set bit of five, and a lane's index what is
            // above it.
            A64::Dup { lanes, rd, rn } => 0x4E00_0C00 | (lanes.bytes() << 16) | n(rn) | rd.bits(),
            A64::DupLane { lanes, rd, rn, index } => {
                let imm5 = (((index as u32) << lanes.size() << 1) | lanes.bytes()) & 31;
                0x4E00_0400 | (imm5 << 16) | (rn.bits() << 5) | rd.bits()
            }
            // imm5 says the lane's width by its lowest bit set and the lane above it, imm4
            // the lane it is taken from, by the same width.
            A64::InsLane { lanes, rd, index, rn, from } => {
                let imm5 = (((index as u32) << lanes.size() << 1) | lanes.bytes()) & 31;
                let imm4 = ((from as u32) << lanes.size()) & 15;
                0x6E00_0400 | (imm5 << 16) | (imm4 << 11) | (rn.bits() << 5) | rd.bits()
            }
            A64::InsCore { lanes, rd, index, rn } => {
                let imm5 = (((index as u32) << lanes.size() << 1) | lanes.bytes()) & 31;
                0x4E00_1C00 | (imm5 << 16) | n(rn) | rd.bits()
            }
            // Of a lane of sixty-four bits it is `mov xd`, the form with Q set.
            A64::Umov { lanes, rd, rn, index } => {
                let imm5 = (((index as u32) << lanes.size() << 1) | lanes.bytes()) & 31;
                let quad = match lanes {
                    Lanes::B | Lanes::H | Lanes::S => 0,
                    Lanes::D => 1 << 30,
                };
                0x0E00_3C00 | quad | (imm5 << 16) | (rn.bits() << 5) | d(rd)
            }
            A64::FmovFromCore { size, rd, rn } => {
                (match size {
                    Precision::Single => 0x1E27_0000,
                    Precision::Double => 0x9E67_0000,
                }) | n(rn)
                    | rd.bits()
            }
            A64::FmovToCore { size, rd, rn } => {
                (match size {
                    Precision::Single => 0x1E26_0000,
                    Precision::Double => 0x9E66_0000,
                }) | (rn.bits() << 5)
                    | d(rd)
            }
            A64::Permute { op, lanes, quad, rd, rn, rm } => {
                let opcode = match op {
                    Permute::Uzp1 => 1,
                    Permute::Trn1 => 2,
                    Permute::Zip1 => 3,
                    Permute::Uzp2 => 5,
                    Permute::Trn2 => 6,
                    Permute::Zip2 => 7,
                };
                0x0E00_0800
                    | ((quad as u32) << 30)
                    | (lanes.size() << 22)
                    | (rm.bits() << 16)
                    | (opcode << 12)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::Reverse { op, lanes, rd, rn } => {
                (match op {
                    Reverse::In64 => 0x4E20_0800,
                    Reverse::In32 => 0x6E20_0800,
                    Reverse::In16 => 0x4E20_1800,
                }) | (lanes.size() << 22)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::Widen { op, lanes, rd, rn, rm } => {
                (match op {
                    Widen::Uaddl => 0x2E20_0000,
                    Widen::Saddl => 0x0E20_0000,
                    Widen::Uaddw => 0x2E20_1000,
                    Widen::Saddw => 0x0E20_1000,
                    Widen::Umull => 0x2E20_C000,
                    Widen::Smull => 0x0E20_C000,
                    Widen::Umlal => 0x2E20_8000,
                    Widen::Smlal => 0x0E20_8000,
                    Widen::Umlsl => 0x2E20_A000,
                    Widen::Smlsl => 0x0E20_A000,
                }) | (lanes.size() << 22)
                    | (rm.bits() << 16)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::Narrow { op, lanes, rd, rn } => {
                (match op {
                    Narrow::Xtn => 0x0E21_2800,
                    Narrow::Sqxtn => 0x0E21_4800,
                    Narrow::Uqxtn => 0x2E21_4800,
                    Narrow::Sqxtun => 0x2E21_2800,
                }) | (lanes.size() << 22)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            // immh:immb is twice the narrow lane's width less the amount, which says the
            // width by its highest bit.
            A64::NarrowShift { op, round, lanes, shift, rd, rn } => {
                (match op {
                    NarrowShift::Shrn => 0x0F00_8400,
                    NarrowShift::Sqshrn => 0x0F00_9400,
                    NarrowShift::Uqshrn => 0x2F00_9400,
                    NarrowShift::Sqshrun => 0x2F00_8400,
                }) | ((round as u32) << 11)
                    | ((((16u32 << lanes.size()).wrapping_sub(shift as u32)) & 0x7F) << 16)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::ShiftRight { signed, round, lanes, shift, rd, rn } => {
                (if signed { 0x4F00_0400 } else { 0x6F00_0400 })
                    | ((round as u32) << 13)
                    | ((((16u32 << lanes.size()).wrapping_sub(shift as u32)) & 0x7F) << 16)
                    | (rn.bits() << 5)
                    | rd.bits()
            }
            A64::AnswerNotEntered => 0xD2C0_0060,
            A64::LoadCount { rt, count } => 0xF940_0000 | ((count.offset() / 8) << 10) | n(X::CPU) | d(rt),
            A64::StoreCount { rt, count } => 0xF900_0000 | ((count.offset() / 8) << 10) | n(X::CPU) | d(rt),
            A64::CountImm { op, rd, rn, imm12 } => {
                (1 << 31) | 0x1100_0000 | sum(op, SetFlags::No) | (((imm12 & 0xFFF) as u32) << 10) | n(rn) | d(rd)
            }
            A64::CountReg { op, rd, rn, rm } => (1 << 31) | 0x0B00_0000 | sum(op, SetFlags::No) | m(rm) | n(rn) | d(rd),
            A64::CountDiv { rd, rn, rm } => 0x9AC0_0800 | m(rm) | n(rn) | d(rd),
            A64::CountMul { rd, rn, rm } => 0x9B00_7C00 | m(rm) | n(rn) | d(rd),
            A64::LeaveIfNegative { rt, words } => 0xB7F8_0000 | (((words as u32) & 0x3FFF) << 5) | d(rt),
            A64::B { words } => 0x1400_0000 | ((words as u32) & 0x03FF_FFFF),
            A64::BranchIfNotZero { rt, words } => 0x3500_0000 | (((words as u32) & 0x7_FFFF) << 5) | d(rt),
            A64::LoadLiteral { rt, words } => 0x5800_0000 | ((words & 0x7_FFFF) << 5) | d(rt),
            A64::MoveWhole { rd, rm } => 0xAA00_03E0 | m(rm) | d(rd),
            A64::MarkSeeWay { rd } => 0xB25E_0000 | n(rd) | d(rd),
            A64::LoadAt { rt, rn: at, offset } => 0xF940_0000 | ((offset / 8) << 10) | n(at) | d(rt),
            A64::AndHalved { rd, rn: of, rm } => 0x8A40_0400 | m(rm) | n(of) | d(rd),
            A64::AddScaled { rd, rn: to, rm } => 0x8B00_0C00 | m(rm) | n(to) | d(rd),
            A64::BranchIfNought { rt, words } => 0xB400_0000 | ((words & 0x7_FFFF) << 5) | d(rt),
            A64::EorWhole { rd, rn: left, rm } => 0xCA00_0000 | m(rm) | n(left) | d(rd),
            A64::BranchIfSome { rt, words } => 0xB500_0000 | ((words & 0x7_FFFF) << 5) | d(rt),
            A64::BranchTo { rn: to } => 0xD61F_0000 | n(to),
            A64::MarkProbed { rd } => 0xB25D_0000 | n(rd) | d(rd),
            A64::MarkHit { rd } => 0xB25C_0000 | n(rd) | d(rd),
            A64::AddAtomic { rs, rn: at } => 0xF820_0000 | m(rs) | n(at) | d(rs),
            A64::MrsNzcv { rt } => 0xD53B_4200 | d(rt),
            A64::MsrNzcv { rt } => 0xD51B_4200 | d(rt),
            A64::DmbIsh => 0xD503_3BBF,
            A64::Ret => 0xD65F_03C0,
            // Sixteen bytes a push, so the stack stays aligned with one register or two: the
            // pair's offset is in eights (-2, +2) and the single's in bytes (-16, +16).
            A64::PushPair { a: first, b } => 0xA980_0000 | (0x7E << 15) | a(b) | SP | d(first),
            A64::PopPair { a: first, b } => 0xA8C0_0000 | (2 << 15) | a(b) | SP | d(first),
            A64::Push { a: only } => 0xF800_0C00 | (0x1F0 << 12) | SP | d(only),
            A64::Pop { a: only } => 0xF840_0400 | (16 << 12) | SP | d(only),
        }
    }
}
