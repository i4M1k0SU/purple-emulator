//! One lowered record, and its flags.

use core::mem::{offset_of, size_of};
use core::ops::BitOr;

use crate::opcodes::Op;

/// `kNoRecord`: a slot of a pc map that no record sits at.
pub const NO_RECORD: u32 = 0xFFFF_FFFF;
/// `kRegPC`: the program counter, as a record names a register.
pub const REG_PC: u8 = 15;

/// A record's flags: `ios32::IrFlags`.
///
/// A byte of the record and nothing else, so a record is the same sixteen bytes; what a bit means is
/// asked by name.
#[repr(transparent)]
#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct Flags(u8);

impl Flags {
    /// The S bit: the instruction updates NZCV.
    pub const SETFLAGS: Flags = Flags(1 << 0);
    /// The computed address is written back to rn.
    pub const WRITEBACK: Flags = Flags(1 << 1);
    /// The offset is applied before the access.
    pub const PREINDEX: Flags = Flags(1 << 2);
    /// The offset is subtracted, not added.
    pub const SUBTRACT: Flags = Flags(1 << 3);
    /// Operand 2, or the offset, is rm and not imm.
    pub const REG_OPERAND: Flags = Flags(1 << 4);
    /// The shift amount comes from rs.
    pub const SHIFT_BY_REG: Flags = Flags(1 << 5);
    /// A pc-relative form resolved when the image was built: imm is the address, and rn is not read.
    pub const ABSOLUTE: Flags = Flags(1 << 6);
    /// The record is a Thumb instruction's.
    pub const THUMB: Flags = Flags(1 << 7);

    /// The flags a byte of a record holds. Every byte is some flags: there are eight.
    #[inline(always)]
    pub const fn from_bits(bits: u8) -> Flags {
        Flags(bits)
    }

    /// The byte a record holds for these.
    #[inline(always)]
    pub const fn bits(self) -> u8 {
        self.0
    }

    /// Whether any flag of `of` is among these.
    #[inline(always)]
    pub const fn has(self, of: Flags) -> bool {
        self.0 & of.0 != 0
    }

    #[inline(always)]
    pub const fn sets_flags(self) -> bool {
        self.has(Flags::SETFLAGS)
    }

    #[inline(always)]
    pub const fn writeback(self) -> bool {
        self.has(Flags::WRITEBACK)
    }

    #[inline(always)]
    pub const fn preindex(self) -> bool {
        self.has(Flags::PREINDEX)
    }

    #[inline(always)]
    pub const fn subtract(self) -> bool {
        self.has(Flags::SUBTRACT)
    }

    #[inline(always)]
    pub const fn reg_operand(self) -> bool {
        self.has(Flags::REG_OPERAND)
    }

    #[inline(always)]
    pub const fn shift_by_reg(self) -> bool {
        self.has(Flags::SHIFT_BY_REG)
    }

    #[inline(always)]
    pub const fn absolute(self) -> bool {
        self.has(Flags::ABSOLUTE)
    }

    #[inline(always)]
    pub const fn thumb(self) -> bool {
        self.has(Flags::THUMB)
    }
}

impl BitOr for Flags {
    type Output = Flags;

    fn bitor(self, other: Flags) -> Flags {
        Flags(self.0 | other.0)
    }
}

/// One lowered record: `ios32::Record`, sixteen bytes with no padding and no alignment, as the C++
/// packs it and as an image holds it.
#[repr(C, packed)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Record {
    /// The opcode's number. It is an [`Op`] once [`Record::opcode`] has said so.
    pub op: u16,
    pub cond: u8,
    pub flags: Flags,
    pub rd: u8,
    pub rn: u8,
    pub rm: u8,
    pub rs: u8,
    pub imm: u32,
    pub shift_type: u8,
    pub shift_amt: u8,
    /// How many bytes the instruction is in the guest: two or four.
    pub size: u8,
    pub extra: u8,
}

const _: () = assert!(size_of::<Record>() == 16);
const _: () = assert!(align_of::<Record>() == 1);
const _: () = assert!(offset_of!(Record, flags) == 3);
const _: () = assert!(offset_of!(Record, imm) == 8);
const _: () = assert!(offset_of!(Record, extra) == 15);

impl Record {
    /// How many bytes a record is, in an image and in memory.
    pub const SIZE: usize = size_of::<Record>();

    /// The record sixteen bytes of an image are. An image is a file, and nothing says a damaged one
    /// keeps its records where a word can be loaded from: this reads bytes.
    pub const fn from_bytes(bytes: &[u8; Record::SIZE]) -> Record {
        let &[op0, op1, cond, flags, rd, rn, rm, rs, imm0, imm1, imm2, imm3, shift_type, shift_amt, size, extra] =
            bytes;
        Record {
            op: u16::from_le_bytes([op0, op1]),
            cond,
            flags: Flags(flags),
            rd,
            rn,
            rm,
            rs,
            imm: u32::from_le_bytes([imm0, imm1, imm2, imm3]),
            shift_type,
            shift_amt,
            size,
            extra,
        }
    }

    /// The sixteen bytes an image holds for the record.
    pub const fn to_bytes(self) -> [u8; Record::SIZE] {
        let [op0, op1] = self.op.to_le_bytes();
        let [imm0, imm1, imm2, imm3] = self.imm.to_le_bytes();
        let Record { cond, flags, rd, rn, rm, rs, shift_type, shift_amt, size, extra, .. } = self;
        [op0, op1, cond, flags.0, rd, rn, rm, rs, imm0, imm1, imm2, imm3, shift_type, shift_amt, size, extra]
    }

    /// The record's opcode: the one place its number is read as one. `None` for a number that
    /// names no opcode, which no lowering writes and nothing runs.
    #[inline(always)]
    pub const fn opcode(&self) -> Option<Op> {
        Op::from_u16(self.op)
    }

    /// The opcode's number as it lies in the record, for a report that prints it as the C++
    /// printed it. Nothing decides anything by it: that is [`Record::opcode`].
    #[inline(always)]
    pub const fn opcode_number(&self) -> u16 {
        self.op
    }

    /// Whether the guest may be in the other instruction set after this record: a `bx` or `blx`, a
    /// load of the pc, a pop into it, an ARM data-processing write to it. `ios32::recordInterworks`.
    ///
    /// The record after one is never the straight-line continuation of it, even where the address
    /// is the next one -- the ARM-to-Thumb veneer `add ip, pc, #1; bx ip` branches to exactly that
    /// address, in the other set.
    ///
    /// Two rules of the architecture are in it. A word loaded into the pc names its set by bit 0,
    /// in ARM and in Thumb alike (ARMv7's LoadWritePC). A data-processing result written to it
    /// does so in ARM alone (ALUWritePC).
    pub const fn interworks(&self) -> bool {
        // ALUWritePC: in Thumb, `add pc, r0` and `mov pc, r1` stay in Thumb.
        let arm_write_to_pc = self.rd == REG_PC && !self.flags.thumb();
        // A number that names no opcode is answered as the C++ answers one it has no case for.
        let Some(op) = self.opcode() else { return arm_write_to_pc };
        match op {
            Op::Bx | Op::BlxReg | Op::BlxImm => true,
            // LoadWritePC, in either set: `pop {..., pc}`, and `ldr pc, [...]`, which is how Thumb-2
            // pops the pc alone and how a veneer leaves.
            Op::Ldm => self.imm & (1 << REG_PC) != 0,
            Op::Ldr => self.rd == REG_PC,
            // A branch that names its target stays in its set, and what a store's rd names is what
            // is stored.
            Op::B
            | Op::Bl
            | Op::Cbz
            | Op::Cbnz
            | Op::Tbb
            | Op::Tbh
            | Op::Str
            | Op::Strb
            | Op::Strh
            | Op::Strd
            | Op::Stm => false,
            // Data processing: the write the rule above is about.
            Op::Mov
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
            | Op::Orn => arm_write_to_pc,
            // Every other record is asked the same, as the C++'s `default:` asks it: these are the
            // integer set's, where rd is a core register a record of ARM could name the pc with.
            Op::Unsupported
            | Op::Nop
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
            | Op::Ldrb
            | Op::Ldrh
            | Op::Ldrsb
            | Op::Ldrsh
            | Op::Ldrd
            | Op::Ldrex
            | Op::Ldrexb
            | Op::Ldrexh
            | Op::Strex
            | Op::Strexb
            | Op::Strexh
            | Op::Clrex
            | Op::Svc
            | Op::Bkpt
            | Op::Udf
            | Op::Barrier
            | Op::Pld
            | Op::Mrs
            | Op::Msr
            | Op::Swp
            | Op::Swpb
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
            | Op::MrcTpidrurw
            | Op::McrTpidrurw => arm_write_to_pc,
            // The scalar floating point's, where rd is as often a register of its own file: an
            // ARM record that writes s15 or d15 is taken for a write to the pc, which costs it its
            // place on the straight line and nothing else.
            Op::Vldr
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
            | Op::VfpTodo
            | Op::VmrsCore
            | Op::Vmsr
            | Op::VmovCoresToSs
            | Op::VmovSsToCores
            | Op::VcvtFix
            | Op::VcvtF16 => arm_write_to_pc,
            // And NEON's, likewise.
            Op::VnAdd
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
            | Op::VnQrshlReg => arm_write_to_pc,
        }
    }
}
