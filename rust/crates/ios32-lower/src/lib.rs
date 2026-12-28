//! The lowering: what capstone says of an ARM or Thumb encoding, made into the sixteen-byte record
//! an image holds and the interpreter runs.
//!
//! `tools/m32/ir.py` and `tools/m32/disassembler.py` are the reference it is held to, byte for byte. It
//! moved here a slice at a time from the C++ that stood in `core/src/lower/` (`ir.cpp`,
//! `disasm.cpp`), which is deleted; what the two answered alike is `tests/frozen/lower.txt`. What
//! is here:
//!
//! - the reading of capstone ([`capstone`]): the binding to the decoder the executable already
//!   links, which is the one file here that calls C and the one that may, and the instruction,
//!   its text and its operands as values;
//! - the integer instructions (the `mnemonic` and `integer` modules): a mnemonic read into the
//!   form it names, and each form's operands read into a record ([`lower_instruction`], [`lower_run`]);
//! - the operand text ([`text`]): what capstone says only in the text it prints -- a lane, the
//!   empty brackets of a broadcast -- read once into values, for the forms that ask;
//! - the floating point and NEON (the `float`, `vfp` and `neon` modules): the stems of both, the
//!   datatypes after them, the scalar forms, the vector forms, and the record of an instruction
//!   neither takes, with what the forms that refused it left in it;
//! - the code map ([`map`]): which addresses of a binary are instructions and in which set, read
//!   from the view of the Mach-O reader of `ios32-macho`;
//! - a binary's code as an image holds it ([`code`]): the map, the record of every address it
//!   recorded and the pc map, made in one call.
//!
//! Every instruction is lowered here, and the code map built: there is no other lowering.
//!
//! A record and its opcode are `ios32-ir`'s. What this crate lowers to is an `Op` of that crate and
//! never a number, and no match on an enum here has an arm for "the rest".

#![deny(clippy::wildcard_enum_match_arm)]
#![deny(unsafe_code)]
#![cfg_attr(
    not(test),
    deny(
        clippy::indexing_slicing,
        clippy::arithmetic_side_effects,
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable
    )
)]

pub mod capstone;
pub mod code;
mod float;
mod integer;
pub mod map;
mod mnemonic;
mod neon;
pub mod record;
pub mod text;
mod vfp;

#[cfg(test)]
mod tests;

use ios32_ir::{Op, Record};

use capstone::{Decoder, Instruction, Mode, OpenError, Unnamed};

/// A fault committed on purpose, for `m32run --lower-diff --mutate`: each is a mistake this
/// lowering once made in another language or could make in this one, and the differential has to
/// say so of every one. [`Mutation::None`] is the lowering.
#[repr(u32)]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mutation {
    None,
    /// capstone's word is taken for the S bit of `adc`, `sbc` and `rsc`.
    AdcFlags,
    /// A Thumb literal load is resolved from the pc as it is, not aligned to a word.
    LiteralAlign,
    /// `subw rd, pc, #imm`, the backward `adr`, is left a subtraction.
    BackwardAdr,
    /// A subtracted index register is told by the scale alone.
    IndexSign,
    /// The two halves of a rotated immediate are not made one operand.
    RotatedImm,
    /// The record of an `it` keeps the condition capstone gave it.
    ItCond,
    /// A record that is not taken does not carry capstone's number for the instruction.
    UnsupportedId,
    /// `mov rd, pc, lsl #n` is tidied: the shift the reference leaves in the record is cleared.
    Leak,
    /// A block move's mask has a bit for each register's place in the list, not its number.
    LdmMask,
    /// A record that is not taken does not say it was read as Thumb.
    ThumbFlag,
    /// A lane subscript is read as nought: what the lane capstone does not report comes to if it
    /// is not read from the text.
    Lane,
    /// The deprecated `fldmiax` and its kin are not said to step the base a word further.
    FldmxWord,
    /// A conversion to or from fixed point loses its fraction bits.
    VcvtFraction,
    /// The empty brackets of `vld1.32 {d0[], d1[]}` are not read: a broadcast is loaded as whole
    /// registers.
    Broadcast,
    /// The immediate of `vext` is kept in lanes, not made bytes.
    VextBytes,
    /// The constant of `vmvn` is moved as capstone prints it, not as the encoding inverts it.
    VmvnConstant,
    /// A structure list's stride is taken as one.
    Stride,
    /// `vmrs r0, fpscr` is lowered as the move of the four flags.
    VmrsCore,
    /// A post-index register of a structure load is not taken as a write-back: capstone's word is.
    PostIndex,
    /// The record of what no form takes is made from nothing, and not from what the forms that
    /// refused it left: the tidy one.
    TodoLeak,
    /// The record of what no form takes says the scalar floating point's whatever it was.
    TodoKind,
    // The code map's.
    /// The sweep records an address without saying it is the sweep's.
    UnverifiedDropped,
    /// A record the sweep made takes its halfword of the pc map from one control flow reached.
    SweepWinsSlot,
    /// A tbb or tbh table is taken an entry longer than its bound says.
    TableLength,
    /// The descent records an `it` without naming what it covers.
    ItCoverLost,
    /// The word a pc-relative load reads is not marked a constant.
    LiteralUnmarked,
    /// The sweep's IT block is not cut before a `push {..., lr}`.
    PrologueInIt,
    /// What an `adr` takes the address of is not noted, and may be taken for a pool's exit.
    AdrUnnoted,
    /// An ARM table believes its bounds check where it measures shorter.
    GuardOverSpan,
    /// gcc's switch helpers are known by their names alone, not by their code.
    HelperByName,
    /// The descent walks into a listed function in the other set.
    StartsIgnored,
    /// The word past a pool is its exit whether or not it decodes in the pool's set.
    PoolExitUndecoded,
    /// A swept load takes the block of a walked `it` that code runs straight into.
    SweptLoadBelieved,
}

impl Mutation {
    /// Every mutation with the name `--mutate` takes for it, at its number less one.
    pub const ALL: [(Mutation, &str); 33] = [
        (Mutation::AdcFlags, "adc-flags"),
        (Mutation::LiteralAlign, "literal-align"),
        (Mutation::BackwardAdr, "backward-adr"),
        (Mutation::IndexSign, "index-sign"),
        (Mutation::RotatedImm, "rotated-imm"),
        (Mutation::ItCond, "it-cond"),
        (Mutation::UnsupportedId, "unsupported-id"),
        (Mutation::Leak, "leak"),
        (Mutation::LdmMask, "ldm-mask"),
        (Mutation::ThumbFlag, "thumb-flag"),
        (Mutation::Lane, "lane"),
        (Mutation::FldmxWord, "fldmx-word"),
        (Mutation::VcvtFraction, "vcvt-fraction"),
        (Mutation::Broadcast, "broadcast"),
        (Mutation::VextBytes, "vext-bytes"),
        (Mutation::VmvnConstant, "vmvn-constant"),
        (Mutation::Stride, "stride"),
        (Mutation::VmrsCore, "vmrs-core"),
        (Mutation::PostIndex, "post-index"),
        (Mutation::TodoLeak, "todo-leak"),
        (Mutation::TodoKind, "todo-kind"),
        (Mutation::UnverifiedDropped, "unverified-dropped"),
        (Mutation::SweepWinsSlot, "sweep-wins-slot"),
        (Mutation::TableLength, "table-length"),
        (Mutation::ItCoverLost, "it-cover-lost"),
        (Mutation::LiteralUnmarked, "literal-unmarked"),
        (Mutation::PrologueInIt, "prologue-in-it"),
        (Mutation::AdrUnnoted, "adr-unnoted"),
        (Mutation::GuardOverSpan, "guard-over-span"),
        (Mutation::HelperByName, "helper-by-name"),
        (Mutation::StartsIgnored, "starts-ignored"),
        (Mutation::PoolExitUndecoded, "pool-exit-undecoded"),
        (Mutation::SweptLoadBelieved, "swept-load-believed"),
    ];

    /// Whether the fault is the code map's, which only a build of a binary's code meets: no run of
    /// code lowered while the guest runs has a map.
    pub const fn of_the_map(self) -> bool {
        match self {
            Mutation::UnverifiedDropped
            | Mutation::SweepWinsSlot
            | Mutation::TableLength
            | Mutation::ItCoverLost
            | Mutation::LiteralUnmarked
            | Mutation::PrologueInIt
            | Mutation::AdrUnnoted
            | Mutation::GuardOverSpan
            | Mutation::HelperByName
            | Mutation::StartsIgnored
            | Mutation::PoolExitUndecoded
            | Mutation::SweptLoadBelieved => true,
            Mutation::None
            | Mutation::AdcFlags
            | Mutation::LiteralAlign
            | Mutation::BackwardAdr
            | Mutation::IndexSign
            | Mutation::RotatedImm
            | Mutation::ItCond
            | Mutation::UnsupportedId
            | Mutation::Leak
            | Mutation::LdmMask
            | Mutation::ThumbFlag
            | Mutation::Lane
            | Mutation::FldmxWord
            | Mutation::VcvtFraction
            | Mutation::Broadcast
            | Mutation::VextBytes
            | Mutation::VmvnConstant
            | Mutation::Stride
            | Mutation::VmrsCore
            | Mutation::PostIndex
            | Mutation::TodoLeak
            | Mutation::TodoKind => false,
        }
    }

    /// The mutation a number names: nought is none, and so is a number past the last.
    pub fn from_number(number: u32) -> Mutation {
        usize::try_from(number)
            .ok()
            .and_then(|n| n.checked_sub(1))
            .and_then(|n| Mutation::ALL.get(n))
            .map_or(Mutation::None, |&(mutation, _)| mutation)
    }
}

/// Lowers one instruction, decoded at its own address in the set `set`, to its record.
pub fn lower_instruction(instruction: &Instruction<'_>, set: Mode, mutation: Mutation) -> Record {
    integer::lower(instruction, set, mutation)
}

/// Decodes `bytes` as the code at `address` in one session -- so that an IT block's conditions
/// reach the instructions it covers -- and lowers up to `max` instructions, stopping at the first
/// encoding capstone cannot name. Each instruction is handed to `each` with its record, in order;
/// the answer is how many there were.
///
/// This is `lowerRun` of `ios32/lower.h`, for code lowered while the guest runs. The decoder is
/// opened and closed here, so the call shares nothing with any other and may be made from any
/// thread.
pub fn lower_run(
    bytes: &[u8],
    address: u32,
    set: Mode,
    max: usize,
    mutation: Mutation,
    mut each: impl FnMut(&Instruction<'_>, Record),
) -> Result<usize, OpenError> {
    if max == 0 {
        return Ok(0);
    }
    let decoder = Decoder::open(set, Unnamed::Stops)?;
    let run = decoder.decode(bytes, u64::from(address), max);
    for instruction in run.iter() {
        each(&instruction, lower_instruction(&instruction, set, mutation));
    }
    Ok(run.len())
}

/// Whether an opcode is one the lowering here writes: every one, now that the integer set, the
/// scalar floating point, NEON and the records of what none of them takes are all lowered here.
///
/// Every opcode is still named. One added to `ir_opcodes.def` does not build until somebody says
/// which lowering writes it, and the crate's tests hold the list to what the forms can in fact
/// write.
pub const fn lowered_here(op: Op) -> bool {
    match op {
        Op::Unsupported
        | Op::Nop
        | Op::Mov
        | Op::Mvn
        | Op::Add
        | Op::Adc
        | Op::Sub
        | Op::Sbc
        | Op::Rsb
        | Op::Rsc
        | Op::And
        | Op::Orr
        | Op::Eor
        | Op::Bic
        | Op::Orn
        | Op::Cmp
        | Op::Cmn
        | Op::Tst
        | Op::Teq
        | Op::Movw
        | Op::Movt
        | Op::Lsl
        | Op::Lsr
        | Op::Asr
        | Op::Ror
        | Op::Rrx
        | Op::Mul
        | Op::Mla
        | Op::Mls
        | Op::Umull
        | Op::Smull
        | Op::Umlal
        | Op::Smlal
        | Op::Sdiv
        | Op::Udiv
        | Op::Smulbb
        | Op::Smulbt
        | Op::Smultb
        | Op::Smultt
        | Op::Smmul
        | Op::Smmla
        | Op::Smlabb
        | Op::Pkhbt
        | Op::Clz
        | Op::Rev
        | Op::Rev16
        | Op::Revsh
        | Op::Rbit
        | Op::Ubfx
        | Op::Sbfx
        | Op::Bfi
        | Op::Bfc
        | Op::Uxtb
        | Op::Uxth
        | Op::Sxtb
        | Op::Sxth
        | Op::Uxtab
        | Op::Uxtah
        | Op::Sxtab
        | Op::Sxtah
        | Op::Uxtb16
        | Op::Sxtb16
        | Op::Uxtab16
        | Op::Sxtab16
        | Op::Ldr
        | Op::Ldrb
        | Op::Ldrh
        | Op::Ldrsb
        | Op::Ldrsh
        | Op::Ldrd
        | Op::Str
        | Op::Strb
        | Op::Strh
        | Op::Strd
        | Op::Ldm
        | Op::Stm
        | Op::Ldrex
        | Op::Ldrexb
        | Op::Ldrexh
        | Op::Strex
        | Op::Strexb
        | Op::Strexh
        | Op::Clrex
        | Op::B
        | Op::Bl
        | Op::BlxImm
        | Op::Bx
        | Op::BlxReg
        | Op::Cbz
        | Op::Cbnz
        | Op::Tbb
        | Op::Tbh
        | Op::Svc
        | Op::Bkpt
        | Op::Udf
        | Op::Barrier
        | Op::Pld
        | Op::Mrs
        | Op::Msr
        | Op::Vldr
        | Op::Vstr
        | Op::Vldm
        | Op::Vstm
        | Op::VmovReg
        | Op::VmovImm
        | Op::VmovSToCore
        | Op::VmovCoreToS
        | Op::VmovDToCores
        | Op::VmovCoresToD
        | Op::Vadd
        | Op::Vsub
        | Op::Vmul
        | Op::Vnmul
        | Op::Vdiv
        | Op::Vneg
        | Op::Vabs
        | Op::Vsqrt
        | Op::Vmla
        | Op::Vmls
        | Op::Vnmla
        | Op::Vnmls
        | Op::Vfma
        | Op::Vfms
        | Op::Vfnma
        | Op::Vfnms
        | Op::Vcvt
        | Op::Vcmp
        | Op::Vmrs
        | Op::VnAdd
        | Op::VnSub
        | Op::VnMul
        | Op::VnMla
        | Op::VnMls
        | Op::VnAnd
        | Op::VnOrr
        | Op::VnEor
        | Op::VnBic
        | Op::VnMvn
        | Op::VnBsl
        | Op::VnMin
        | Op::VnMax
        | Op::VnRhadd
        | Op::VnAddl
        | Op::VnPadd
        | Op::VnNeg
        | Op::VnAbs
        | Op::VnCmp
        | Op::VnMovi
        | Op::VnMov
        | Op::VnDup
        | Op::VnDupLane
        | Op::VnQmovn
        | Op::VnMovn
        | Op::VnRshr
        | Op::VnRshrn
        | Op::VnUzp
        | Op::VnZip
        | Op::VnTrn
        | Op::VnExt
        | Op::VnRev
        | Op::VnAddw
        | Op::VnRecpe
        | Op::VnRecps
        | Op::VnRsqrte
        | Op::VnRsqrts
        | Op::VnToCore
        | Op::VnFromCore
        | Op::VnLd1Dup
        | Op::VnCvt
        | Op::VnLd1
        | Op::VnSt1
        | Op::VfpTodo
        | Op::NeonTodo
        | Op::VnSwp
        | Op::VnLd1Lane
        | Op::VnSt1Lane
        | Op::VnMull
        | Op::VnMlal
        | Op::VnMlsl
        | Op::VnOrrImm
        | Op::VnBicImm
        | Op::VnQrshrn
        | Op::VnQadd
        | Op::VnQsub
        | Op::VnTst
        | Op::VnShr
        | Op::VnLdn
        | Op::VnStn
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
        | Op::VnFma
        | Op::VnFms
        | Op::VmrsCore
        | Op::Vmsr
        | Op::VmovCoresToSs
        | Op::VmovSsToCores
        | Op::Swp
        | Op::Swpb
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
        | Op::Smmls
        | Op::Smmulr
        | Op::Smmlar
        | Op::Smmlsr
        | Op::Smlabt
        | Op::Smlatb
        | Op::Smlatt
        | Op::Ldrexd
        | Op::Strexd
        | Op::MrcTpidruro
        | Op::Ssat
        | Op::Usat
        | Op::Pkhtb
        | Op::Umaal
        | Op::Parallel
        | Op::Sel
        | Op::Usad8
        | Op::Usada8
        | Op::Qadd
        | Op::Qsub
        | Op::Qdadd
        | Op::Qdsub
        | Op::VcvtFix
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
        | Op::VcvtF16
        | Op::VnQrshlReg
        | Op::MrcTpidrurw
        | Op::McrTpidrurw => true,
    }
}
