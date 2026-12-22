//! What the emitter makes of each opcode: the one list.
//!
//! [`form`] is the only match on an opcode in the crate and it has no arm for "the rest": the
//! hundred and forty-four opcodes the emitter takes each name the shape they are emitted in, and the
//! hundred and forty-one it leaves to the interpreter are named too, a family an arm ([`Family`]).
//! An opcode added to `ir_opcodes.def` does not build until it is put in one or the other. What the
//! coverage reports ask -- [`implemented`] -- is read off the same list, so there is no second
//! one to keep in step with it.

use ios32_ir::Op;

use crate::a64::{Access, FloatOne, Logic, Shift, Unary, VectorSign};

/// The eight sums: what is added to what, and what is kept of it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Arith {
    Add,
    Sub,
    Rsb,
    Cmp,
    Cmn,
    Adc,
    Sbc,
    Rsc,
}

impl Arith {
    /// Whether the result goes to a register; a comparison keeps the flags alone.
    pub const fn writes(self) -> bool {
        match self {
            Arith::Cmp | Arith::Cmn => false,
            Arith::Add | Arith::Sub | Arith::Rsb | Arith::Adc | Arith::Sbc | Arith::Rsc => true,
        }
    }

    /// Whether the carry is an operand.
    pub const fn carry_in(self) -> bool {
        match self {
            Arith::Adc | Arith::Sbc | Arith::Rsc => true,
            Arith::Add | Arith::Sub | Arith::Rsb | Arith::Cmp | Arith::Cmn => false,
        }
    }

    pub const fn subtracts(self) -> bool {
        match self {
            Arith::Sub | Arith::Sbc | Arith::Rsb | Arith::Rsc | Arith::Cmp => true,
            Arith::Add | Arith::Adc | Arith::Cmn => false,
        }
    }

    /// Whether operand two is what is subtracted from, and rn what is subtracted.
    pub const fn reversed(self) -> bool {
        match self {
            Arith::Rsb | Arith::Rsc => true,
            Arith::Add | Arith::Sub | Arith::Cmp | Arith::Cmn | Arith::Adc | Arith::Sbc => false,
        }
    }
}

/// A multiply, and what its product is added to or taken from.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Multiply {
    Mul,
    Mla,
    Mls,
}

/// How much of a register an extension keeps.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Width {
    Byte,
    Half,
}

/// The six moves between core registers and float registers, by what goes where.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum CoreMove {
    /// A single, as bits, to a core register.
    SingleToCore,
    CoreToSingle,
    /// A double to two core registers, the low word to the first.
    DoubleToCores,
    CoresToDouble,
    /// Two core registers to a single and the one after it.
    CoresToSingles,
    SinglesToCores,
}

/// The thirteen arithmetic instructions of scalar VFP.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FloatArith {
    Add,
    Sub,
    Mul,
    Nmul,
    Div,
    /// The four that round the product and then the sum.
    Mla,
    Mls,
    Nmla,
    Nmls,
    /// And the four that round once.
    Fma,
    Fms,
    Fnma,
    Fnms,
}

impl FloatArith {
    /// Whether the destination is an operand too.
    pub const fn accumulates(self) -> bool {
        match self {
            FloatArith::Add | FloatArith::Sub | FloatArith::Mul | FloatArith::Nmul | FloatArith::Div => false,
            FloatArith::Mla
            | FloatArith::Mls
            | FloatArith::Nmla
            | FloatArith::Nmls
            | FloatArith::Fma
            | FloatArith::Fms
            | FloatArith::Fnma
            | FloatArith::Fnms => true,
        }
    }

    /// Whether FPSCR's length makes the instruction several: every one but the fused four
    /// (`ios32_interpreter`'s `Vfp::steps_under_a_length`).
    pub const fn steps_under_a_length(self) -> bool {
        match self {
            FloatArith::Add
            | FloatArith::Sub
            | FloatArith::Mul
            | FloatArith::Nmul
            | FloatArith::Div
            | FloatArith::Mla
            | FloatArith::Mls
            | FloatArith::Nmla
            | FloatArith::Nmls => true,
            FloatArith::Fma | FloatArith::Fms | FloatArith::Fnma | FloatArith::Fnms => false,
        }
    }
}

/// NEON's arithmetic on a whole register: on singles, each a host instruction or two with its
/// operands where the interpreter has them; on integer lanes, the five that are one host
/// instruction however a lane is read.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VectorArith {
    Add,
    Sub,
    Mul,
    /// The accumulator plus the product, the product rounded first.
    Mla,
    Mls,
    /// And rounded once.
    Fma,
    Fms,
    /// The second operand unless the first is less, or greater: a compare and a select.
    Min,
    Max,
}

impl VectorArith {
    /// Whether the destination is an operand too.
    pub const fn accumulates(self) -> bool {
        match self {
            VectorArith::Add | VectorArith::Sub | VectorArith::Mul | VectorArith::Min | VectorArith::Max => false,
            VectorArith::Mla | VectorArith::Mls | VectorArith::Fma | VectorArith::Fms => true,
        }
    }
}

/// NEON's operations on a register's bits, whatever its lanes, and the move.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VectorBits {
    Mov,
    And,
    Orr,
    Eor,
    Bic,
}

/// NEON's permutes of two registers, and of one: the lanes moved and none changed.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Permutation {
    /// VUZP: the even lanes of the two read as one run to the first, the odd to the second.
    Unzip,
    /// VZIP: the two interleaved, the first half to the first register.
    Zip,
    /// VTRN: two-by-two blocks transposed.
    Transpose,
    /// VREV16, VREV32, VREV64: the lanes of each container in the opposite order.
    Reverse,
    /// VSWP: the two registers exchanged.
    Swap,
}

/// The widening forms of D registers into a Q register of lanes twice as wide.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Widening {
    /// VADDL: two D registers' lanes, widened, added.
    AddLong,
    /// VADDW: a Q register's wide lanes plus a D register's, widened.
    AddWide,
    /// VMULL, VMLAL and VMLSL: the product, fresh, added to the destination, or taken from it.
    Multiply,
    MultiplyAdd,
    MultiplySub,
}

/// The narrowing forms of a Q register of wide lanes into a D register.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Narrowing {
    /// VRSHRN: a rounding shift, cut.
    Rounded,
    /// VQMOVN, VQMOVUN, VQRSHRN, VQRSHRUN: clamped, after a rounding shift where `shifted`.
    Saturating { shifted: bool },
}

/// What a NEON record spreads to every lane of a register.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Spread {
    /// VMOV of an immediate: a pattern known when the block is made.
    Immediate,
    /// VDUP from a core register.
    Core,
    /// VDUP from one lane.
    Lane,
}

/// The opcodes the emitter leaves to the interpreter, by what it would take to build them: each
/// family is one piece of work, and the instructions the interpreter walks for a JIT are counted
/// by them.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Family {
    /// What is left of the scalar floating point: the conversions to and from fixed point and
    /// between a single and a half, and FPSCR read into a core register or written from one.
    VfpArithmetic,
    /// What is left of the NEON a compiler writes for scalars, and of its loads and stores: one
    /// element to or from a lane or loaded into every lane.
    Neon,
    /// Every other NEON opcode.
    NeonRest,
    /// Everything else.
    Rest,
}

/// The shape an opcode is emitted in.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Form {
    /// Not the emitter's: the block ends before it and the interpreter runs it.
    Interpreter(Family),
    /// No words at all.
    Nothing,
    /// A guest's DMB, DSB and ISB, and the barriers ARMv6 wrote to CP15 (`mcr p15, 0, rt, c7,
    /// c10, 5`, `c10, 4` and `c5, 4`), which the lowering makes the same record: `dmb ish`
    /// ([`crate::a64::A64::DmbIsh`]). A session's threads run its blocks at once, on host
    /// threads of their own, and the host orders memory weakly; what a guest orders it orders
    /// with these -- the data stored, a barrier, the pointer that publishes it stored; the
    /// pointer loaded, a barrier, the data loaded -- and a block that made no word of them,
    /// as it did until 2026-12-13, lost that order.
    Fence,
    /// CLREX: the reservation an LDREX made let go, its byte of the state made nought
    /// ([`crate::a64::EXCL_VALID_OFFSET`]), as the interpreter's CLREX makes it.
    ClearExclusive,
    /// `mov`, and `mvn` with its operand inverted.
    Move {
        invert: bool,
    },
    /// `movw`: sixteen bits, the top half zero.
    MoveWide,
    /// `movt`: the top half, the low kept.
    MoveTop,
    /// `and`, `orr`, `eor`, and `bic` and `orn` with operand two inverted.
    Logic {
        op: Logic,
        invert: bool,
    },
    /// `tst` and `teq`: the flags of an AND or an EOR that is kept nowhere.
    Test {
        op: Logic,
    },
    Arith(Arith),
    /// A shift by a constant, as an instruction of its own.
    Shift(Shift),
    Multiply(Multiply),
    Divide {
        signed: bool,
    },
    /// The extensions: a byte or a halfword, zero or its sign above it, and whether rn is added.
    Extend {
        signed: bool,
        width: Width,
        accumulate: bool,
    },
    Unary(Unary),
    Memory(Access),
    /// `ldm` and `stm`.
    Multi {
        load: bool,
    },
    /// `b`, conditional or not.
    Branch,
    /// `bl` and `blx` to an address; the second goes to the other instruction set.
    Call {
        exchange: bool,
    },
    /// `bx`, and `blx` through a register, which links.
    Exchange {
        link: bool,
    },
    /// `cbz` and `cbnz`.
    CompareBranch {
        nonzero: bool,
    },
    /// UBFX and SBFX: a field of a register, with nought or its top bit above it.
    Extract {
        signed: bool,
    },
    /// BFI and BFC: a field of a register written, with another's low bits or with nought, and
    /// the rest of it kept.
    Insert {
        clear: bool,
    },
    /// LDRD and STRD: two registers, two guest accesses.
    Pair {
        load: bool,
    },
    /// UMULL, SMULL, UMLAL and SMLAL: sixty-four bits of product into two registers, and
    /// whether what the two held is added.
    Long {
        signed: bool,
        accumulate: bool,
    },
    /// VLDR and VSTR: one float register, a guest access.
    FloatMemory {
        load: bool,
    },
    /// VLDM and VSTM: a run of them.
    FloatMulti {
        load: bool,
    },
    FloatCore(CoreMove),
    /// VMOV between float registers, and of a constant.
    FloatMove {
        immediate: bool,
    },
    FloatArith(FloatArith),
    /// VNEG, VABS and VSQRT.
    FloatUnary(FloatOne),
    /// VCVT between the precisions, and to and from an integer.
    FloatConvert,
    /// VCMP and VCMPE, into FPSCR's flags.
    FloatCompare,
    /// VMRS APSR_nzcv: FPSCR's flags into the guest's.
    FloatFlags,
    /// NEON's VADD, VSUB, VMUL, VMLA, VMLS, VFMA, VFMS, VMIN and VMAX on a whole register.
    VectorArith(VectorArith),
    /// VAND, VORR, VEOR, VBIC and the move between registers.
    VectorBits(VectorBits),
    /// VNEG and VABS of every lane.
    VectorSign(VectorSign),
    /// VCVT between lanes of singles and of words.
    VectorConvert,
    /// VLD1 and VST1 of whole registers: a guest access a register.
    VectorMemory {
        load: bool,
    },
    /// VMOV of an immediate and the two VDUPs.
    VectorSpread(Spread),
    /// One lane to a core register.
    LaneToCore,
    /// A core register to one lane, the rest of the register kept.
    CoreToLane,
    /// VRHADD of integer lanes.
    VectorHalving,
    /// The permutes.
    VectorPermute(Permutation),
    /// VADDL, VADDW and the widening multiplies.
    VectorWiden(Widening),
    /// VRSHRN and the saturating narrows.
    VectorNarrow(Narrowing),
    /// VRSHR: a rounding shift right by an immediate.
    VectorRoundingShift,
    /// VLD2 to VLD4 and VST2 to VST4 of whole registers, each element to a register of its own:
    /// structures of two the block takes, a guest access eight bytes.
    VectorStructures {
        load: bool,
    },
    /// TBB and TBH: a byte or a halfword of a table in memory, twice which past the record's
    /// pc is where the guest goes.
    Table {
        half: bool,
    },
}

impl Form {
    /// Whether the record's own condition goes into how the block leaves and not into a skip
    /// over its words: the five branches. `cbz` is not one of them; it has no condition to carry.
    pub const fn carries_its_condition(self) -> bool {
        match self {
            Form::Branch | Form::Call { .. } | Form::Exchange { .. } => true,
            Form::Interpreter(_)
            | Form::Nothing
            | Form::Fence
            | Form::ClearExclusive
            | Form::Move { .. }
            | Form::MoveWide
            | Form::MoveTop
            | Form::Logic { .. }
            | Form::Test { .. }
            | Form::Arith(_)
            | Form::Shift(_)
            | Form::Multiply(_)
            | Form::Divide { .. }
            | Form::Extend { .. }
            | Form::Unary(_)
            | Form::Memory(_)
            | Form::Multi { .. }
            | Form::CompareBranch { .. }
            | Form::Extract { .. }
            | Form::Insert { .. }
            | Form::Pair { .. }
            | Form::Long { .. }
            | Form::FloatMemory { .. }
            | Form::FloatMulti { .. }
            | Form::FloatCore(_)
            | Form::FloatMove { .. }
            | Form::FloatArith(_)
            | Form::FloatUnary(_)
            | Form::FloatConvert
            | Form::FloatCompare
            | Form::FloatFlags
            | Form::VectorArith(_)
            | Form::VectorBits(_)
            | Form::VectorSign(_)
            | Form::VectorConvert
            | Form::VectorMemory { .. }
            | Form::VectorSpread(_)
            | Form::LaneToCore
            | Form::CoreToLane
            | Form::VectorHalving
            | Form::VectorPermute(_)
            | Form::VectorWiden(_)
            | Form::VectorNarrow(_)
            | Form::VectorRoundingShift
            | Form::VectorStructures { .. }
            | Form::Table { .. } => false,
        }
    }

    /// Whether FPSCR's length and stride make the record several instructions: the moves
    /// between float registers, the three of one operand and the arithmetic that is not fused.
    /// A block that holds one asks FPSCR before its first word, and is not entered where
    /// either is set.
    pub const fn steps_under_a_length(self) -> bool {
        match self {
            Form::FloatMove { .. } | Form::FloatUnary(_) => true,
            Form::FloatArith(arith) => arith.steps_under_a_length(),
            Form::Interpreter(_)
            | Form::Nothing
            | Form::Fence
            | Form::ClearExclusive
            | Form::Move { .. }
            | Form::MoveWide
            | Form::MoveTop
            | Form::Logic { .. }
            | Form::Test { .. }
            | Form::Arith(_)
            | Form::Shift(_)
            | Form::Multiply(_)
            | Form::Divide { .. }
            | Form::Extend { .. }
            | Form::Unary(_)
            | Form::Memory(_)
            | Form::Multi { .. }
            | Form::Branch
            | Form::Call { .. }
            | Form::Exchange { .. }
            | Form::CompareBranch { .. }
            | Form::Extract { .. }
            | Form::Insert { .. }
            | Form::Pair { .. }
            | Form::Long { .. }
            | Form::FloatMemory { .. }
            | Form::FloatMulti { .. }
            | Form::FloatCore(_)
            | Form::FloatConvert
            | Form::FloatCompare
            | Form::FloatFlags
            | Form::VectorArith(_)
            | Form::VectorBits(_)
            | Form::VectorSign(_)
            | Form::VectorConvert
            | Form::VectorMemory { .. }
            | Form::VectorSpread(_)
            | Form::LaneToCore
            | Form::CoreToLane
            | Form::VectorHalving
            | Form::VectorPermute(_)
            | Form::VectorWiden(_)
            | Form::VectorNarrow(_)
            | Form::VectorRoundingShift
            | Form::VectorStructures { .. }
            | Form::Table { .. } => false,
        }
    }

    /// What the record is to the float cache (`crate::floats`): whether it touches a guest
    /// float register, and where it writes one, whether the emitter keeps the cache for it.
    pub const fn floats(self) -> FloatUse {
        match self {
            Form::FloatMemory { .. }
            | Form::FloatMulti { .. }
            | Form::FloatCore(_)
            | Form::FloatMove { .. }
            | Form::FloatArith(_)
            | Form::FloatUnary(_)
            | Form::FloatConvert
            | Form::FloatCompare
            | Form::VectorArith(_)
            | Form::VectorBits(_)
            | Form::VectorSign(_)
            | Form::VectorConvert
            | Form::VectorMemory { .. }
            | Form::VectorSpread(_)
            | Form::LaneToCore
            | Form::CoreToLane => FloatUse::Followed,
            // A store of structures reads its registers from the state, which has them.
            Form::VectorStructures { load: false } => FloatUse::Reads,
            Form::VectorHalving
            | Form::VectorPermute(_)
            | Form::VectorWiden(_)
            | Form::VectorNarrow(_)
            | Form::VectorRoundingShift
            | Form::VectorStructures { load: true } => FloatUse::Behind,
            Form::Interpreter(_)
            | Form::Nothing
            | Form::Fence
            | Form::ClearExclusive
            | Form::Move { .. }
            | Form::MoveWide
            | Form::MoveTop
            | Form::Logic { .. }
            | Form::Test { .. }
            | Form::Arith(_)
            | Form::Shift(_)
            | Form::Multiply(_)
            | Form::Divide { .. }
            | Form::Extend { .. }
            | Form::Unary(_)
            | Form::Memory(_)
            | Form::Multi { .. }
            | Form::Branch
            | Form::Call { .. }
            | Form::Exchange { .. }
            | Form::CompareBranch { .. }
            | Form::Extract { .. }
            | Form::Insert { .. }
            | Form::Pair { .. }
            | Form::Long { .. }
            | Form::FloatFlags
            | Form::Table { .. } => FloatUse::None,
        }
    }
}

/// What a record is to the float cache.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FloatUse {
    /// It touches no guest float register.
    None,
    /// It reads them, from the state, and writes none.
    Reads,
    /// The emitter keeps the cache for it: what it reads it takes from the cache where the
    /// cache has it, and what it writes is in the cache after it.
    Followed,
    /// It writes float registers the cache is not told of: after it the cache knows nothing.
    Behind,
}

/// Does `op` take a reservation: LDREX, LDREXB, LDREXH or LDREXD. What follows one up to the
/// record that ends it is walked with it (`Jit::compile`).
pub const fn reserves(op: Op) -> bool {
    matches!(op, Op::Ldrex | Op::Ldrexb | Op::Ldrexh | Op::Ldrexd)
}

/// Does `op` end the reservation an exclusive load took: STREX of any width, or CLREX.
pub const fn ends_a_reservation(op: Op) -> bool {
    matches!(op, Op::Strex | Op::Strexb | Op::Strexh | Op::Strexd | Op::Clrex)
}

/// The form of an opcode.
pub const fn form(op: Op) -> Form {
    match op {
        Op::Nop | Op::Pld => Form::Nothing,
        // DMB, DSB and ISB, and the three CP15 writes of ARMv6 the lowering makes the same record:
        // a barrier of the host's (`Form::Fence`).
        Op::Barrier => Form::Fence,
        // The reservation is the state's, where the interpreter's LDREX and STREX keep it (they are
        // the interpreter's: a STREX is a compare-and-swap), and CLREX is its byte made nought,
        // which a block stores as the interpreter's arm does.
        Op::Clrex => Form::ClearExclusive,
        Op::Mov => Form::Move { invert: false },
        Op::Mvn => Form::Move { invert: true },
        Op::Movw => Form::MoveWide,
        Op::Movt => Form::MoveTop,
        Op::And => Form::Logic { op: Logic::And, invert: false },
        Op::Orr => Form::Logic { op: Logic::Orr, invert: false },
        Op::Eor => Form::Logic { op: Logic::Eor, invert: false },
        Op::Bic => Form::Logic { op: Logic::And, invert: true },
        Op::Orn => Form::Logic { op: Logic::Orr, invert: true },
        Op::Tst => Form::Test { op: Logic::And },
        Op::Teq => Form::Test { op: Logic::Eor },
        Op::Add => Form::Arith(Arith::Add),
        Op::Sub => Form::Arith(Arith::Sub),
        Op::Rsb => Form::Arith(Arith::Rsb),
        Op::Cmp => Form::Arith(Arith::Cmp),
        Op::Cmn => Form::Arith(Arith::Cmn),
        Op::Adc => Form::Arith(Arith::Adc),
        Op::Sbc => Form::Arith(Arith::Sbc),
        Op::Rsc => Form::Arith(Arith::Rsc),
        Op::Lsl => Form::Shift(Shift::Lsl),
        Op::Lsr => Form::Shift(Shift::Lsr),
        Op::Asr => Form::Shift(Shift::Asr),
        Op::Ror => Form::Shift(Shift::Ror),
        Op::Mul => Form::Multiply(Multiply::Mul),
        Op::Mla => Form::Multiply(Multiply::Mla),
        Op::Mls => Form::Multiply(Multiply::Mls),
        Op::Sdiv => Form::Divide { signed: true },
        Op::Udiv => Form::Divide { signed: false },
        Op::Uxtb => Form::Extend { signed: false, width: Width::Byte, accumulate: false },
        Op::Uxth => Form::Extend { signed: false, width: Width::Half, accumulate: false },
        Op::Sxtb => Form::Extend { signed: true, width: Width::Byte, accumulate: false },
        Op::Sxth => Form::Extend { signed: true, width: Width::Half, accumulate: false },
        Op::Uxtab => Form::Extend { signed: false, width: Width::Byte, accumulate: true },
        Op::Uxtah => Form::Extend { signed: false, width: Width::Half, accumulate: true },
        Op::Sxtab => Form::Extend { signed: true, width: Width::Byte, accumulate: true },
        Op::Sxtah => Form::Extend { signed: true, width: Width::Half, accumulate: true },
        Op::Clz => Form::Unary(Unary::Clz),
        Op::Rev => Form::Unary(Unary::Rev),
        Op::Rev16 => Form::Unary(Unary::Rev16),
        Op::Ldr => Form::Memory(Access::Ldr),
        Op::Ldrb => Form::Memory(Access::Ldrb),
        Op::Ldrh => Form::Memory(Access::Ldrh),
        Op::Ldrsb => Form::Memory(Access::Ldrsb),
        Op::Ldrsh => Form::Memory(Access::Ldrsh),
        Op::Str => Form::Memory(Access::Str),
        Op::Strb => Form::Memory(Access::Strb),
        Op::Strh => Form::Memory(Access::Strh),
        Op::Ldm => Form::Multi { load: true },
        Op::Stm => Form::Multi { load: false },
        Op::B => Form::Branch,
        Op::Bl => Form::Call { exchange: false },
        Op::BlxImm => Form::Call { exchange: true },
        Op::Bx => Form::Exchange { link: false },
        Op::BlxReg => Form::Exchange { link: true },
        Op::Cbz => Form::CompareBranch { nonzero: false },
        Op::Cbnz => Form::CompareBranch { nonzero: true },
        Op::Ubfx => Form::Extract { signed: false },
        Op::Sbfx => Form::Extract { signed: true },
        Op::Bfi => Form::Insert { clear: false },
        Op::Bfc => Form::Insert { clear: true },
        Op::Ldrd => Form::Pair { load: true },
        Op::Strd => Form::Pair { load: false },
        Op::Tbb => Form::Table { half: false },
        Op::Tbh => Form::Table { half: true },
        Op::Umull => Form::Long { signed: false, accumulate: false },
        Op::Smull => Form::Long { signed: true, accumulate: false },
        Op::Umlal => Form::Long { signed: false, accumulate: true },
        Op::Smlal => Form::Long { signed: true, accumulate: true },
        // The scalar floating point, in the host's own instructions and the interpreter's
        // operand order; its registers are written to the state record by record, and read
        // from the float cache's registers where a record before in the block left them.
        Op::Vldr => Form::FloatMemory { load: true },
        Op::Vstr => Form::FloatMemory { load: false },
        Op::Vldm => Form::FloatMulti { load: true },
        Op::Vstm => Form::FloatMulti { load: false },
        Op::VmovSToCore => Form::FloatCore(CoreMove::SingleToCore),
        Op::VmovCoreToS => Form::FloatCore(CoreMove::CoreToSingle),
        Op::VmovDToCores => Form::FloatCore(CoreMove::DoubleToCores),
        Op::VmovCoresToD => Form::FloatCore(CoreMove::CoresToDouble),
        Op::VmovCoresToSs => Form::FloatCore(CoreMove::CoresToSingles),
        Op::VmovSsToCores => Form::FloatCore(CoreMove::SinglesToCores),
        Op::VmovReg => Form::FloatMove { immediate: false },
        Op::VmovImm => Form::FloatMove { immediate: true },
        Op::Vadd => Form::FloatArith(FloatArith::Add),
        Op::Vsub => Form::FloatArith(FloatArith::Sub),
        Op::Vmul => Form::FloatArith(FloatArith::Mul),
        Op::Vnmul => Form::FloatArith(FloatArith::Nmul),
        Op::Vdiv => Form::FloatArith(FloatArith::Div),
        Op::Vmla => Form::FloatArith(FloatArith::Mla),
        Op::Vmls => Form::FloatArith(FloatArith::Mls),
        Op::Vnmla => Form::FloatArith(FloatArith::Nmla),
        Op::Vnmls => Form::FloatArith(FloatArith::Nmls),
        Op::Vfma => Form::FloatArith(FloatArith::Fma),
        Op::Vfms => Form::FloatArith(FloatArith::Fms),
        Op::Vfnma => Form::FloatArith(FloatArith::Fnma),
        Op::Vfnms => Form::FloatArith(FloatArith::Fnms),
        Op::Vneg => Form::FloatUnary(FloatOne::Neg),
        Op::Vabs => Form::FloatUnary(FloatOne::Abs),
        Op::Vsqrt => Form::FloatUnary(FloatOne::Sqrt),
        Op::Vcvt => Form::FloatConvert,
        Op::Vcmp => Form::FloatCompare,
        Op::Vmrs => Form::FloatFlags,
        // The NEON a compiler writes for scalars, on the host's own vector registers and in the
        // interpreter's instruction order: arithmetic on a whole register of singles, and of
        // integer lanes where it is one host instruction; the bits; the sign; the conversions
        // between singles and words; whole registers to and from memory; and what is spread
        // to every lane or moved to and from one. A record of these that the host has no one
        // instruction for -- a minimum of integer lanes, a product of sixty-four-bit ones --
        // is refused where it is emitted, and is the interpreter's.
        Op::VnAdd => Form::VectorArith(VectorArith::Add),
        Op::VnSub => Form::VectorArith(VectorArith::Sub),
        Op::VnMul => Form::VectorArith(VectorArith::Mul),
        Op::VnMla => Form::VectorArith(VectorArith::Mla),
        Op::VnMls => Form::VectorArith(VectorArith::Mls),
        Op::VnFma => Form::VectorArith(VectorArith::Fma),
        Op::VnFms => Form::VectorArith(VectorArith::Fms),
        Op::VnMin => Form::VectorArith(VectorArith::Min),
        Op::VnMax => Form::VectorArith(VectorArith::Max),
        Op::VnMov => Form::VectorBits(VectorBits::Mov),
        Op::VnAnd => Form::VectorBits(VectorBits::And),
        Op::VnOrr => Form::VectorBits(VectorBits::Orr),
        Op::VnEor => Form::VectorBits(VectorBits::Eor),
        Op::VnBic => Form::VectorBits(VectorBits::Bic),
        Op::VnNeg => Form::VectorSign(VectorSign::Neg),
        Op::VnAbs => Form::VectorSign(VectorSign::Abs),
        Op::VnCvt => Form::VectorConvert,
        Op::VnLd1 => Form::VectorMemory { load: true },
        Op::VnSt1 => Form::VectorMemory { load: false },
        Op::VnMovi => Form::VectorSpread(Spread::Immediate),
        Op::VnDup => Form::VectorSpread(Spread::Core),
        Op::VnDupLane => Form::VectorSpread(Spread::Lane),
        Op::VnToCore => Form::LaneToCore,
        Op::VnFromCore => Form::CoreToLane,
        // The rest of NEON a guest on the phone was counted walking for (unit 7j): the rounding
        // halving add, the permutes, the widening and narrowing forms, the rounding shift, and
        // structures of two elements, each to a register of its own.
        Op::VnRhadd => Form::VectorHalving,
        Op::VnUzp => Form::VectorPermute(Permutation::Unzip),
        Op::VnZip => Form::VectorPermute(Permutation::Zip),
        Op::VnTrn => Form::VectorPermute(Permutation::Transpose),
        Op::VnRev => Form::VectorPermute(Permutation::Reverse),
        Op::VnSwp => Form::VectorPermute(Permutation::Swap),
        Op::VnAddl => Form::VectorWiden(Widening::AddLong),
        Op::VnAddw => Form::VectorWiden(Widening::AddWide),
        Op::VnMull => Form::VectorWiden(Widening::Multiply),
        Op::VnMlal => Form::VectorWiden(Widening::MultiplyAdd),
        Op::VnMlsl => Form::VectorWiden(Widening::MultiplySub),
        Op::VnRshrn => Form::VectorNarrow(Narrowing::Rounded),
        Op::VnQmovn => Form::VectorNarrow(Narrowing::Saturating { shifted: false }),
        Op::VnQrshrn => Form::VectorNarrow(Narrowing::Saturating { shifted: true }),
        Op::VnRshr => Form::VectorRoundingShift,
        Op::VnLdn => Form::VectorStructures { load: true },
        Op::VnStn => Form::VectorStructures { load: false },
        // ---- the interpreter's, a family an arm: what each would take to build is one piece of work,
        // and what the interpreter walks for a JIT is counted by them (`crate::tally`).
        // What is left of the scalar floating point: a conversion to or from fixed point, which
        // scales by a power of two on the way; one between a single and a half in one half of a
        // single; FPSCR as a word, read or written -- and written, its length and stride may change
        // under a block that asked about them once; and an instruction no lowering takes.
        Op::VfpTodo | Op::VmrsCore | Op::Vmsr | Op::VcvtFix | Op::VcvtF16 => Form::Interpreter(Family::VfpArithmetic),
        // What is left of NEON's loads and stores: one element to or from a lane or into every
        // lane.
        Op::VnLd1Dup | Op::VnLd1Lane | Op::VnSt1Lane => Form::Interpreter(Family::Neon),
        // The rest of NEON.
        Op::VnMvn
        | Op::VnBsl
        | Op::VnPadd
        | Op::VnCmp
        | Op::VnMovn
        | Op::VnExt
        | Op::VnRecpe
        | Op::VnRecps
        | Op::VnRsqrte
        | Op::VnRsqrts
        | Op::NeonTodo
        | Op::VnOrrImm
        | Op::VnBicImm
        | Op::VnQadd
        | Op::VnQsub
        | Op::VnTst
        | Op::VnShr
        | Op::VnShl
        | Op::VnShlReg
        | Op::VnSra
        | Op::VnShrn
        | Op::VnShll
        | Op::VnMovl
        | Op::VnSubl
        | Op::VnSubw
        | Op::VnAddhn
        | Op::VnPaddl
        | Op::VnPadal
        | Op::VnPmax
        | Op::VnPmin
        | Op::VnAbd
        | Op::VnOrn
        | Op::VnBit
        | Op::VnBif
        | Op::VnSli
        | Op::VnSri
        | Op::VnTbl
        | Op::VnTbx
        | Op::VnCvtFix
        | Op::VnHadd
        | Op::VnHsub
        | Op::VnQshrn
        | Op::VnRsra
        | Op::VnRshlReg
        | Op::VnQshl
        | Op::VnQshlReg
        | Op::VnQdmulh
        | Op::VnQrdmulh
        | Op::VnQdmull
        | Op::VnQdmlal
        | Op::VnQdmlsl
        | Op::VnAbdl
        | Op::VnAbal
        | Op::VnAba
        | Op::VnClz
        | Op::VnCls
        | Op::VnCnt
        | Op::VnQabs
        | Op::VnQneg
        | Op::VnCvtF16
        | Op::VnLdnLane
        | Op::VnStnLane
        | Op::VnLdnDup
        | Op::VnQrshlReg => Form::Interpreter(Family::NeonRest),
        // What no lowering names, and the shift that takes the carry in; the halfword,
        // word-by-halfword, most-significant-word and dual multiplies, with a Q flag a block does
        // not keep; saturation, packing, the parallel adds and what reads their GE bits; bit
        // reversal and the extensions of two bytes at once; the exclusive pairs and the swaps, with
        // a reservation the interpreter keeps (and a block clears, for CLREX); what stops the guest,
        // and what reads or writes the status registers and the thread registers.
        Op::Unsupported
        | Op::Rrx
        | Op::Smulbb
        | Op::Smulbt
        | Op::Smultb
        | Op::Smultt
        | Op::Smmul
        | Op::Smmla
        | Op::Smlabb
        | Op::Smmls
        | Op::Smmulr
        | Op::Smmlar
        | Op::Smmlsr
        | Op::Smlabt
        | Op::Smlatb
        | Op::Smlatt
        | Op::Umaal
        | Op::Smulwb
        | Op::Smulwt
        | Op::Smlawb
        | Op::Smlawt
        | Op::Smuad
        | Op::Smuadx
        | Op::Smusd
        | Op::Smusdx
        | Op::Smlad
        | Op::Smladx
        | Op::Smlsd
        | Op::Smlsdx
        | Op::Smlalbb
        | Op::Smlalbt
        | Op::Smlaltb
        | Op::Smlaltt
        | Op::Smlald
        | Op::Smlaldx
        | Op::Smlsld
        | Op::Smlsldx
        | Op::Pkhbt
        | Op::Ssat
        | Op::Usat
        | Op::Pkhtb
        | Op::Parallel
        | Op::Sel
        | Op::Usad8
        | Op::Usada8
        | Op::Qadd
        | Op::Qsub
        | Op::Qdadd
        | Op::Qdsub
        | Op::Revsh
        | Op::Rbit
        | Op::Uxtb16
        | Op::Sxtb16
        | Op::Uxtab16
        | Op::Sxtab16
        | Op::Ldrex
        | Op::Ldrexb
        | Op::Ldrexh
        | Op::Strex
        | Op::Strexb
        | Op::Strexh
        | Op::Swp
        | Op::Swpb
        | Op::Ldrexd
        | Op::Strexd
        | Op::Svc
        | Op::Bkpt
        | Op::Udf
        | Op::Mrs
        | Op::Msr
        | Op::MrcTpidruro
        | Op::MrcTpidrurw
        | Op::McrTpidrurw => Form::Interpreter(Family::Rest),
    }
}

/// Whether the emitter takes the opcode at all: what the coverage reports count. A record of it
/// may still be refused for what it names -- the pc as a destination, a shift by a register.
pub const fn implemented(op: Op) -> bool {
    match form(op) {
        Form::Interpreter(_) => false,
        Form::Nothing
        | Form::Fence
        | Form::ClearExclusive
        | Form::Move { .. }
        | Form::MoveWide
        | Form::MoveTop
        | Form::Logic { .. }
        | Form::Test { .. }
        | Form::Arith(_)
        | Form::Shift(_)
        | Form::Multiply(_)
        | Form::Divide { .. }
        | Form::Extend { .. }
        | Form::Unary(_)
        | Form::Memory(_)
        | Form::Multi { .. }
        | Form::Branch
        | Form::Call { .. }
        | Form::Exchange { .. }
        | Form::CompareBranch { .. }
        | Form::Extract { .. }
        | Form::Insert { .. }
        | Form::Pair { .. }
        | Form::Long { .. }
        | Form::FloatMemory { .. }
        | Form::FloatMulti { .. }
        | Form::FloatCore(_)
        | Form::FloatMove { .. }
        | Form::FloatArith(_)
        | Form::FloatUnary(_)
        | Form::FloatConvert
        | Form::FloatCompare
        | Form::FloatFlags
        | Form::VectorArith(_)
        | Form::VectorBits(_)
        | Form::VectorSign(_)
        | Form::VectorConvert
        | Form::VectorMemory { .. }
        | Form::VectorSpread(_)
        | Form::LaneToCore
        | Form::CoreToLane
        | Form::VectorHalving
        | Form::VectorPermute(_)
        | Form::VectorWiden(_)
        | Form::VectorNarrow(_)
        | Form::VectorRoundingShift
        | Form::VectorStructures { .. }
        | Form::Table { .. } => true,
    }
}
