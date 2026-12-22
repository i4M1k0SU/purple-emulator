//! A mnemonic, read: which instruction capstone's text names, of the ones the integer lowering
//! takes.
//!
//! capstone numbers its instructions, and the lowering goes by the text all the same -- the
//! reference does, and a number does not say `adcs` from `adc`. A mnemonic is a stem, then an `s`
//! for the S bit, then a condition, then whatever capstone puts after a dot: `addseq.w`. Only the
//! stem says what the instruction is, and it has to be found without a list of what may follow it
//! being enough: `mls` ends in `ls`, which is a condition, and `teq` in `eq`. So a suffix comes off
//! only where what is left is a stem that is known.

use ios32_ir::Op;

/// The four ways a block move steps: the mode a record of `LDM` or `STM` keeps beside its list,
/// `ios32::IrLdmMode`.
#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum BlockMode {
    IncrementAfter,
    IncrementBefore,
    DecrementAfter,
    DecrementBefore,
}

/// A barrier, as a record of `BARRIER` numbers it.
#[repr(u8)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Barrier {
    Dmb,
    Dsb,
    Isb,
}

/// Whether an access reads memory or writes it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Access {
    Load,
    Store,
}

/// What a stem says the instruction is: the opcode its record has, and the shape its operands
/// are read in. One variant a shape, so the stems that share a reading share an arm.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Form {
    /// `rd = rn <op> operand2`, in three operands or in two. `reads_carry` for the three whose
    /// S bit capstone misreports.
    Arithmetic {
        op: Op,
        reads_carry: bool,
    },
    /// `mov` and `mvn`: `rd = operand2`.
    Move(Op),
    /// `cmp`, `cmn`, `tst`, `teq`: flags of `rn <op> operand2`.
    Compare(Op),
    /// `movw` and `movt`: sixteen bits into a half of rd.
    MoveHalf(Op),
    /// `lsl`, `lsr`, `asr`, `ror`.
    Shift(Op),
    /// `rrx`, the one shift with no amount.
    RotateWithCarry,
    /// `clz`, `rev` and the like: `rd = f(rm)`.
    Unary(Op),
    /// The extensions, with an addend or without, from a rotated register.
    Extend(Op),
    /// `mul`, `sdiv`, `udiv`: rd, rn, rm.
    Multiply(Op),
    /// `mla`, `mls`: rd, rn, rm and the addend in rs.
    MultiplyAccumulate(Op),
    /// `umull` and the like: the low word in rd, the high in rs, then rn and rm.
    MultiplyLong(Op),
    /// The DSP multiplies of three registers, all of which must be core registers.
    MultiplyHalves(Op),
    /// The DSP multiply-accumulates of four: rd, rn, rm and the addend in rs.
    MultiplyHalvesAccumulate(Op),
    /// The sixty-four-bit halfword multiply-accumulates: low, high, rn, rm.
    MultiplyHalvesLong(Op),
    /// `ssat` and `usat`: rd, a width, rm shifted.
    Saturate(Op),
    /// `ssat16` and `usat16`: rd, a width, rm, each halfword clamped. The record is SSAT's or
    /// USAT's with bit 0 of `extra` set.
    SaturateHalves(Op),
    /// `pkhbt` and `pkhtb`: rd, rn, rm shifted.
    Pack(Op),
    /// ARMv6's parallel adds and subtracts, all one opcode: the kind times eight plus the
    /// operation, in the record's immediate.
    Parallel(u8),
    /// `sel` and `usad8`: rd, rn, rm with nothing else to say.
    ThreeRegisters(Op),
    /// `usada8`: `usad8` with an accumulator in rs.
    SumOfDifferencesAccumulate,
    /// `qadd` and its kin, written `rd, rm, rn`.
    SaturatingArithmetic(Op),
    /// `udf` and capstone's `trap`.
    Undefined,
    /// `adr`: an address, resolved where the image is built.
    Address,
    /// `ubfx` and `sbfx`.
    BitfieldExtract(Op),
    BitfieldInsert,
    BitfieldClear,
    /// A load or a store of one register, or with `pair` of two.
    Memory {
        op: Op,
        access: Access,
        pair: bool,
    },
    /// Half of an exclusive pair, with `pair` for the doubleword ones.
    Exclusive {
        op: Op,
        access: Access,
        pair: bool,
    },
    ClearExclusive,
    /// `swp` and `swpb`.
    Swap(Op),
    Push,
    Pop,
    /// `ldm` and `stm` in each of their four directions.
    Block {
        access: Access,
        mode: BlockMode,
    },
    /// `b` and `bl`, to an address.
    Branch(Op),
    /// `blx`, to an address or through a register.
    BranchLinkExchange,
    /// `bx`.
    BranchExchange,
    /// `cbz` and `cbnz`.
    CompareBranch(Op),
    /// `tbb` and `tbh`.
    TableBranch(Op),
    /// `it` and every spelling of it: the conditions are already in the instructions it covers.
    IfThen,
    /// `nop` and `yield`.
    Nothing,
    Barrier(Barrier),
    /// `mcr` and `mcr2`: of which the barriers and the cache maintenance are taken.
    CoprocessorWrite,
    /// `mrc`: of which the read of the thread register is taken.
    CoprocessorRead,
    /// `mrs`.
    StatusRead,
    /// `msr`.
    StatusWrite,
    /// `pld` and `pldw`.
    Preload,
    /// `svc` and `bkpt`: an opcode and the number after it.
    Call(Op),
}

impl Form {
    /// The form a stem names, or nothing for bytes that are no stem the integer lowering knows.
    /// The reference's `_KNOWN_STEMS` and its tables of opcodes, as one table.
    pub fn named(stem: &[u8]) -> Option<Form> {
        use Access::{Load, Store};
        use BlockMode::{DecrementAfter, DecrementBefore, IncrementAfter, IncrementBefore};
        let arithmetic = |op| Form::Arithmetic { op, reads_carry: false };
        let with_carry = |op| Form::Arithmetic { op, reads_carry: true };
        let memory = |op, access, pair| Form::Memory { op, access, pair };
        let exclusive = |op, access, pair| Form::Exclusive { op, access, pair };
        let block = |access, mode| Form::Block { access, mode };
        Some(match stem {
            b"add" | b"addw" => arithmetic(Op::Add),
            b"adc" => with_carry(Op::Adc),
            b"sub" | b"subw" => arithmetic(Op::Sub),
            b"sbc" => with_carry(Op::Sbc),
            b"rsb" => arithmetic(Op::Rsb),
            b"rsc" => with_carry(Op::Rsc),
            b"and" => arithmetic(Op::And),
            b"orr" => arithmetic(Op::Orr),
            b"eor" => arithmetic(Op::Eor),
            b"bic" => arithmetic(Op::Bic),
            b"orn" => arithmetic(Op::Orn),
            b"mov" => Form::Move(Op::Mov),
            b"mvn" => Form::Move(Op::Mvn),
            b"cmp" => Form::Compare(Op::Cmp),
            b"cmn" => Form::Compare(Op::Cmn),
            b"tst" => Form::Compare(Op::Tst),
            b"teq" => Form::Compare(Op::Teq),
            b"movw" => Form::MoveHalf(Op::Movw),
            b"movt" => Form::MoveHalf(Op::Movt),
            b"lsl" => Form::Shift(Op::Lsl),
            b"lsr" => Form::Shift(Op::Lsr),
            b"asr" => Form::Shift(Op::Asr),
            b"ror" => Form::Shift(Op::Ror),
            b"rrx" => Form::RotateWithCarry,
            b"clz" => Form::Unary(Op::Clz),
            b"rev" => Form::Unary(Op::Rev),
            b"rev16" => Form::Unary(Op::Rev16),
            b"revsh" => Form::Unary(Op::Revsh),
            b"rbit" => Form::Unary(Op::Rbit),
            b"uxtb" => Form::Extend(Op::Uxtb),
            b"uxth" => Form::Extend(Op::Uxth),
            b"sxtb" => Form::Extend(Op::Sxtb),
            b"sxth" => Form::Extend(Op::Sxth),
            b"uxtab" => Form::Extend(Op::Uxtab),
            b"uxtah" => Form::Extend(Op::Uxtah),
            b"sxtab" => Form::Extend(Op::Sxtab),
            b"sxtah" => Form::Extend(Op::Sxtah),
            b"uxtb16" => Form::Extend(Op::Uxtb16),
            b"sxtb16" => Form::Extend(Op::Sxtb16),
            b"uxtab16" => Form::Extend(Op::Uxtab16),
            b"sxtab16" => Form::Extend(Op::Sxtab16),
            b"mul" => Form::Multiply(Op::Mul),
            b"sdiv" => Form::Multiply(Op::Sdiv),
            b"udiv" => Form::Multiply(Op::Udiv),
            b"mla" => Form::MultiplyAccumulate(Op::Mla),
            b"mls" => Form::MultiplyAccumulate(Op::Mls),
            b"umull" => Form::MultiplyLong(Op::Umull),
            b"smull" => Form::MultiplyLong(Op::Smull),
            b"umlal" => Form::MultiplyLong(Op::Umlal),
            b"smlal" => Form::MultiplyLong(Op::Smlal),
            b"umaal" => Form::MultiplyLong(Op::Umaal),
            b"smulbb" => Form::MultiplyHalves(Op::Smulbb),
            b"smulbt" => Form::MultiplyHalves(Op::Smulbt),
            b"smultb" => Form::MultiplyHalves(Op::Smultb),
            b"smultt" => Form::MultiplyHalves(Op::Smultt),
            b"smmul" => Form::MultiplyHalves(Op::Smmul),
            b"smmulr" => Form::MultiplyHalves(Op::Smmulr),
            b"smulwb" => Form::MultiplyHalves(Op::Smulwb),
            b"smulwt" => Form::MultiplyHalves(Op::Smulwt),
            b"smuad" => Form::MultiplyHalves(Op::Smuad),
            b"smuadx" => Form::MultiplyHalves(Op::Smuadx),
            b"smusd" => Form::MultiplyHalves(Op::Smusd),
            b"smusdx" => Form::MultiplyHalves(Op::Smusdx),
            b"smmla" => Form::MultiplyHalvesAccumulate(Op::Smmla),
            b"smlabb" => Form::MultiplyHalvesAccumulate(Op::Smlabb),
            b"smmls" => Form::MultiplyHalvesAccumulate(Op::Smmls),
            b"smmlar" => Form::MultiplyHalvesAccumulate(Op::Smmlar),
            b"smmlsr" => Form::MultiplyHalvesAccumulate(Op::Smmlsr),
            b"smlabt" => Form::MultiplyHalvesAccumulate(Op::Smlabt),
            b"smlatb" => Form::MultiplyHalvesAccumulate(Op::Smlatb),
            b"smlatt" => Form::MultiplyHalvesAccumulate(Op::Smlatt),
            b"smlawb" => Form::MultiplyHalvesAccumulate(Op::Smlawb),
            b"smlawt" => Form::MultiplyHalvesAccumulate(Op::Smlawt),
            b"smlad" => Form::MultiplyHalvesAccumulate(Op::Smlad),
            b"smladx" => Form::MultiplyHalvesAccumulate(Op::Smladx),
            b"smlsd" => Form::MultiplyHalvesAccumulate(Op::Smlsd),
            b"smlsdx" => Form::MultiplyHalvesAccumulate(Op::Smlsdx),
            b"smlalbb" => Form::MultiplyHalvesLong(Op::Smlalbb),
            b"smlalbt" => Form::MultiplyHalvesLong(Op::Smlalbt),
            b"smlaltb" => Form::MultiplyHalvesLong(Op::Smlaltb),
            b"smlaltt" => Form::MultiplyHalvesLong(Op::Smlaltt),
            b"smlald" => Form::MultiplyHalvesLong(Op::Smlald),
            b"smlaldx" => Form::MultiplyHalvesLong(Op::Smlaldx),
            b"smlsld" => Form::MultiplyHalvesLong(Op::Smlsld),
            b"smlsldx" => Form::MultiplyHalvesLong(Op::Smlsldx),
            b"ssat" => Form::Saturate(Op::Ssat),
            b"usat" => Form::Saturate(Op::Usat),
            b"ssat16" => Form::SaturateHalves(Op::Ssat),
            b"usat16" => Form::SaturateHalves(Op::Usat),
            b"pkhbt" => Form::Pack(Op::Pkhbt),
            b"pkhtb" => Form::Pack(Op::Pkhtb),
            b"sadd16" => Form::Parallel(0),
            b"sasx" => Form::Parallel(1),
            b"ssax" => Form::Parallel(2),
            b"ssub16" => Form::Parallel(3),
            b"sadd8" => Form::Parallel(4),
            b"ssub8" => Form::Parallel(5),
            b"qadd16" => Form::Parallel(8),
            b"qasx" => Form::Parallel(9),
            b"qsax" => Form::Parallel(10),
            b"qsub16" => Form::Parallel(11),
            b"qadd8" => Form::Parallel(12),
            b"qsub8" => Form::Parallel(13),
            b"shadd16" => Form::Parallel(16),
            b"shasx" => Form::Parallel(17),
            b"shsax" => Form::Parallel(18),
            b"shsub16" => Form::Parallel(19),
            b"shadd8" => Form::Parallel(20),
            b"shsub8" => Form::Parallel(21),
            b"uadd16" => Form::Parallel(24),
            b"uasx" => Form::Parallel(25),
            b"usax" => Form::Parallel(26),
            b"usub16" => Form::Parallel(27),
            b"uadd8" => Form::Parallel(28),
            b"usub8" => Form::Parallel(29),
            b"uqadd16" => Form::Parallel(32),
            b"uqasx" => Form::Parallel(33),
            b"uqsax" => Form::Parallel(34),
            b"uqsub16" => Form::Parallel(35),
            b"uqadd8" => Form::Parallel(36),
            b"uqsub8" => Form::Parallel(37),
            b"uhadd16" => Form::Parallel(40),
            b"uhasx" => Form::Parallel(41),
            b"uhsax" => Form::Parallel(42),
            b"uhsub16" => Form::Parallel(43),
            b"uhadd8" => Form::Parallel(44),
            b"uhsub8" => Form::Parallel(45),
            b"sel" => Form::ThreeRegisters(Op::Sel),
            b"usad8" => Form::ThreeRegisters(Op::Usad8),
            b"usada8" => Form::SumOfDifferencesAccumulate,
            b"qadd" => Form::SaturatingArithmetic(Op::Qadd),
            b"qsub" => Form::SaturatingArithmetic(Op::Qsub),
            b"qdadd" => Form::SaturatingArithmetic(Op::Qdadd),
            b"qdsub" => Form::SaturatingArithmetic(Op::Qdsub),
            b"trap" | b"udf" => Form::Undefined,
            b"adr" => Form::Address,
            b"ubfx" => Form::BitfieldExtract(Op::Ubfx),
            b"sbfx" => Form::BitfieldExtract(Op::Sbfx),
            b"bfi" => Form::BitfieldInsert,
            b"bfc" => Form::BitfieldClear,
            b"ldr" => memory(Op::Ldr, Load, false),
            b"ldrb" => memory(Op::Ldrb, Load, false),
            b"ldrh" => memory(Op::Ldrh, Load, false),
            b"ldrsb" => memory(Op::Ldrsb, Load, false),
            b"ldrsh" => memory(Op::Ldrsh, Load, false),
            b"ldrd" => memory(Op::Ldrd, Load, true),
            b"str" => memory(Op::Str, Store, false),
            b"strb" => memory(Op::Strb, Store, false),
            b"strh" => memory(Op::Strh, Store, false),
            b"strd" => memory(Op::Strd, Store, true),
            b"ldrex" => exclusive(Op::Ldrex, Load, false),
            b"ldrexb" => exclusive(Op::Ldrexb, Load, false),
            b"ldrexh" => exclusive(Op::Ldrexh, Load, false),
            b"ldrexd" => exclusive(Op::Ldrexd, Load, true),
            b"strex" => exclusive(Op::Strex, Store, false),
            b"strexb" => exclusive(Op::Strexb, Store, false),
            b"strexh" => exclusive(Op::Strexh, Store, false),
            b"strexd" => exclusive(Op::Strexd, Store, true),
            b"clrex" => Form::ClearExclusive,
            b"swp" => Form::Swap(Op::Swp),
            b"swpb" => Form::Swap(Op::Swpb),
            b"push" => Form::Push,
            b"pop" => Form::Pop,
            // The bare `ldm` and `stm` are the increment-after ones.
            b"ldm" | b"ldmia" => block(Load, IncrementAfter),
            b"ldmib" => block(Load, IncrementBefore),
            b"ldmda" => block(Load, DecrementAfter),
            b"ldmdb" => block(Load, DecrementBefore),
            b"stm" | b"stmia" => block(Store, IncrementAfter),
            b"stmib" => block(Store, IncrementBefore),
            b"stmda" => block(Store, DecrementAfter),
            b"stmdb" => block(Store, DecrementBefore),
            b"b" => Form::Branch(Op::B),
            b"bl" => Form::Branch(Op::Bl),
            b"blx" => Form::BranchLinkExchange,
            b"bx" => Form::BranchExchange,
            b"cbz" => Form::CompareBranch(Op::Cbz),
            b"cbnz" => Form::CompareBranch(Op::Cbnz),
            b"tbb" => Form::TableBranch(Op::Tbb),
            b"tbh" => Form::TableBranch(Op::Tbh),
            b"it" => Form::IfThen,
            b"nop" | b"yield" => Form::Nothing,
            b"dmb" => Form::Barrier(Barrier::Dmb),
            b"dsb" => Form::Barrier(Barrier::Dsb),
            b"isb" => Form::Barrier(Barrier::Isb),
            b"mcr" | b"mcr2" => Form::CoprocessorWrite,
            b"mrc" => Form::CoprocessorRead,
            b"mrs" => Form::StatusRead,
            b"msr" => Form::StatusWrite,
            b"pld" | b"pldw" => Form::Preload,
            b"svc" => Form::Call(Op::Svc),
            b"bkpt" => Form::Call(Op::Bkpt),
            _ => return None,
        })
    }
}

/// A condition as a mnemonic's last two letters. Fourteen conditions in sixteen spellings, and
/// `al` is not among them: nothing is written `addal`.
fn is_condition(suffix: [u8; 2]) -> bool {
    matches!(
        &suffix,
        b"eq"
            | b"ne"
            | b"cs"
            | b"hs"
            | b"cc"
            | b"lo"
            | b"mi"
            | b"pl"
            | b"vs"
            | b"vc"
            | b"hi"
            | b"ls"
            | b"ge"
            | b"lt"
            | b"gt"
            | b"le"
    )
}

/// `it`, `itt`, `ite`, `ittt` ... `iteee`: an `it` and up to three more thens and elses.
fn is_if_then(head: &[u8]) -> bool {
    match head {
        [b'i', b't', rest @ ..] => rest.len() <= 3 && rest.iter().all(|c| matches!(c, b't' | b'e')),
        _ => false,
    }
}

/// `name` without a final `s`, if it has one.
fn without_s(name: &[u8]) -> Option<&[u8]> {
    match name {
        [rest @ .., b's'] => Some(rest),
        _ => None,
    }
}

/// `name` without a final condition, if it has one.
pub fn without_condition(name: &[u8]) -> Option<&[u8]> {
    let (rest, suffix) = name.split_last_chunk::<2>()?;
    is_condition(*suffix).then_some(rest)
}

/// A datatype capstone appends to a mnemonic of the floating point or NEON after a dot: the `f32`
/// of `vadd.f32`, the two of `vcvt.f32.s32`, the `8` of `vtbl.8`. Those the lowering asks about by
/// name, and every other spelling as one.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Datatype {
    I8,
    I16,
    I32,
    I64,
    S8,
    S16,
    S32,
    S64,
    U8,
    U16,
    U32,
    U64,
    F16,
    F32,
    F64,
    /// `.8`, `.16`, `.32` and `.64`: a width and nothing else.
    Bits8,
    Bits16,
    Bits32,
    Bits64,
    /// `.p8`, `.f16` in some places, and whatever else capstone writes.
    Other,
}

impl Datatype {
    fn read(field: &[u8]) -> Datatype {
        match field {
            b"i8" => Datatype::I8,
            b"i16" => Datatype::I16,
            b"i32" => Datatype::I32,
            b"i64" => Datatype::I64,
            b"s8" => Datatype::S8,
            b"s16" => Datatype::S16,
            b"s32" => Datatype::S32,
            b"s64" => Datatype::S64,
            b"u8" => Datatype::U8,
            b"u16" => Datatype::U16,
            b"u32" => Datatype::U32,
            b"u64" => Datatype::U64,
            b"f16" => Datatype::F16,
            b"f32" => Datatype::F32,
            b"f64" => Datatype::F64,
            b"8" => Datatype::Bits8,
            b"16" => Datatype::Bits16,
            b"32" => Datatype::Bits32,
            b"64" => Datatype::Bits64,
            _ => Datatype::Other,
        }
    }
}

/// The datatypes after a mnemonic's stem, in order: how many there are, and the first four,
/// which is more than ARM ever spells -- the reference keeps four and counts the rest.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Datatypes {
    count: usize,
    first: [Datatype; Datatypes::KEPT],
}

impl Datatypes {
    const KEPT: usize = 4;

    fn read(text: &[u8]) -> Datatypes {
        let mut out = Datatypes { count: 0, first: [Datatype::Other; Datatypes::KEPT] };
        for field in text.split(|&c| c == b'.').skip(1) {
            if let Some(slot) = out.first.get_mut(out.count) {
                *slot = Datatype::read(field);
            }
            out.count = out.count.saturating_add(1);
        }
        out
    }

    /// How many there are: `vcvt.f32.s32` has two.
    pub const fn count(&self) -> usize {
        self.count
    }

    /// The datatype at `at`, if there is one there and it is among the four kept.
    pub fn get(&self, at: usize) -> Option<Datatype> {
        if at < self.count { self.first.get(at).copied() } else { None }
    }

    /// Whether `which` is among them.
    pub fn has(&self, which: Datatype) -> bool {
        self.first.iter().take(self.count).any(|&d| d == which)
    }
}

/// A mnemonic as capstone printed it.
#[derive(Clone, Copy, Debug)]
pub struct Mnemonic<'a> {
    /// What comes before the first dot: capstone appends the width and the data types after one.
    head: &'a [u8],
    /// The whole of it.
    text: &'a [u8],
}

impl<'a> Mnemonic<'a> {
    pub fn of(text: &'a [u8]) -> Mnemonic<'a> {
        Mnemonic { head: text.split(|&c| c == b'.').next().unwrap_or(text), text }
    }

    /// What comes before the first dot.
    pub const fn head(&self) -> &'a [u8] {
        self.head
    }

    /// The datatypes after the dots.
    pub fn datatypes(&self) -> Datatypes {
        Datatypes::read(self.text)
    }

    /// Whether this is the floating point's or NEON's to lower: every one of their mnemonics
    /// begins `v`, but for the deprecated block moves, `fldmiax` and its three kin.
    pub fn is_float(&self) -> bool {
        matches!(self.head.first(), Some(b'v' | b'f'))
    }

    /// The form the stem names: `addseq` is `add`, and `mls` is not `m` with a condition.
    ///
    /// In the reference's order. The whole of it first; then with a condition taken off, and
    /// with the `s` before that condition taken off too; then with a final `s` taken off. At most
    /// one condition can match, so there is one of each to try.
    pub fn form(&self) -> Option<Form> {
        if is_if_then(self.head) {
            return Some(Form::IfThen);
        }
        Form::named(self.head)
            .or_else(|| {
                let bare = without_condition(self.head)?;
                Form::named(bare).or_else(|| Form::named(without_s(bare)?))
            })
            .or_else(|| Form::named(without_s(self.head)?))
    }

    /// Whether an `s` follows a stem of three letters: `adcs`, `adcshs`. How the S bit of `adc`,
    /// `sbc` and `rsc` is read, since no condition begins with `s`.
    pub fn has_s_after_three(&self) -> bool {
        self.head.get(3) == Some(&b's')
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn form(text: &str) -> Option<Form> {
        Mnemonic::of(text.as_bytes()).form()
    }

    #[test]
    fn a_suffix_comes_off_only_where_a_stem_is_left() {
        let add = Some(Form::Arithmetic { op: Op::Add, reads_carry: false });
        for text in ["add", "adds", "addeq", "addseq", "addseq.w", "add.w", "addw", "addweq"] {
            assert_eq!(form(text), add, "{text}");
        }
        assert_eq!(form("mls"), Some(Form::MultiplyAccumulate(Op::Mls)));
        assert_eq!(form("mlsls"), Some(Form::MultiplyAccumulate(Op::Mls)));
        assert_eq!(form("teq"), Some(Form::Compare(Op::Teq)));
        assert_eq!(form("teqeq"), Some(Form::Compare(Op::Teq)));
        assert_eq!(form("bls"), Some(Form::Branch(Op::B)));
        assert_eq!(form("blls"), Some(Form::Branch(Op::Bl)));
        assert_eq!(form("bleq"), Some(Form::Branch(Op::Bl)));
        assert_eq!(form("ble"), Some(Form::Branch(Op::B)));
        assert_eq!(form("blxeq"), Some(Form::BranchLinkExchange));
        assert_eq!(form("muls"), Some(Form::Multiply(Op::Mul)));
        assert_eq!(form("sxtab16eq"), Some(Form::Extend(Op::Sxtab16)));
        assert_eq!(form("svclo"), Some(Form::Call(Op::Svc)));
        assert_eq!(form("movs"), Some(Form::Move(Op::Mov)));
        assert_eq!(form("addal"), None);
        assert_eq!(form("frob"), None);
        assert_eq!(form(""), None);
        assert_eq!(form("s"), None);
        assert_eq!(form("eq"), None);
    }

    #[test]
    fn every_spelling_of_it_is_it() {
        for text in ["it", "itt", "ite", "ittt", "itee", "itttt", "iteee", "itete"] {
            assert_eq!(form(text), Some(Form::IfThen), "{text}");
        }
        for text in ["ittttt", "itx", "i", "ti"] {
            assert_eq!(form(text), None, "{text}");
        }
    }

    #[test]
    fn the_float_and_vector_mnemonics_are_told_by_their_first_letter() {
        for text in ["vadd.f32", "vldr", "fldmiax", "fstmdbxeq", "vmrs"] {
            assert!(Mnemonic::of(text.as_bytes()).is_float(), "{text}");
        }
        for text in ["add", "bfc", "", "mvn"] {
            assert!(!Mnemonic::of(text.as_bytes()).is_float(), "{text}");
        }
    }

    #[test]
    fn the_s_of_a_carry_reader_is_its_fourth_letter() {
        for (text, s) in [("adc", false), ("adcs", true), ("adchs", false), ("adcshs", true), ("sbcs.w", true)] {
            assert_eq!(Mnemonic::of(text.as_bytes()).has_s_after_three(), s, "{text}");
        }
    }

    #[test]
    fn the_datatypes_are_every_field_after_a_dot_and_four_are_kept() {
        let dt = Mnemonic::of(b"vcvt.f32.s32").datatypes();
        assert_eq!((dt.count(), dt.get(0), dt.get(1), dt.get(2)), (2, Some(Datatype::F32), Some(Datatype::S32), None));
        assert!(dt.has(Datatype::S32) && !dt.has(Datatype::F64));
        let none = Mnemonic::of(b"vmov").datatypes();
        assert_eq!((none.count(), none.get(0), none.has(Datatype::Other)), (0, None, false));
        let many = Mnemonic::of(b"v.8.16.32.64.f64.f64").datatypes();
        assert_eq!(
            (many.count(), many.get(3), many.get(4), many.has(Datatype::F64)),
            (6, Some(Datatype::Bits64), None, false)
        );
        let odd = Mnemonic::of(b"vmull.p8").datatypes();
        assert_eq!(odd.get(0), Some(Datatype::Other));
        assert_eq!(Mnemonic::of(b"vld1eq.64").head(), b"vld1eq");
    }

    #[test]
    fn a_block_moves_mode_is_the_records_number() {
        assert_eq!(
            [
                BlockMode::IncrementAfter as u8,
                BlockMode::IncrementBefore as u8,
                BlockMode::DecrementAfter as u8,
                BlockMode::DecrementBefore as u8
            ],
            [0, 1, 2, 3]
        );
        assert_eq!([Barrier::Dmb as u8, Barrier::Dsb as u8, Barrier::Isb as u8], [0, 1, 2]);
    }
}
