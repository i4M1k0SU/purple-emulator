//! capstone, as the lowering reads it: the one place of this crate that is `unsafe`.
//!
//! The lowering does not decode ARM. It reads what capstone 5.0.9 says of an encoding -- the
//! instruction's number, its text, and the operands capstone lists -- and an image is byte for
//! byte what it is because of that release's answers, the wrong ones included. So this is a
//! hand-written binding to the capstone the executable already links (built from
//! `third_party/capstone` into `build/third_party/`; on Linux, where the checks link pip's,
//! `build.rs`), and not a crate that would bring a second
//! copy of it: the functions that are called, and of each structure the fields that are read.
//!
//! A C structure read at the wrong offset is not an error anybody is told of, so the numbers are
//! held three ways. [`LAYOUT`] is every size, offset and enumerator this file relies on, each
//! asserted here against the Rust declaration that uses it; `core/src/lower/capstone_abi.h`
//! has the same list, each asserted against capstone's own headers where the lowering's doors are
//! compiled;
//! and `m32run --lower-format` prints the two side by side. [`Decoder::open`] refuses a capstone
//! that does not say it is 5.0 -- the patch level is not something `cs_version` answers.
//!
//! Nothing past this file sees a pointer. A decode is a [`Run`], which owns capstone's array and
//! frees it; an [`Instruction`] borrows its text from the run as byte slices; and an operand is
//! read out into an [`Operand`], an owned value whose kind is an enum.

#![allow(unsafe_code)]

use core::ffi::{c_int, c_void};
use core::fmt;
use core::marker::PhantomData;
use core::mem::{align_of, offset_of, size_of};
use core::ptr::NonNull;

/// The structures of `capstone/capstone.h` and `capstone/arm.h`, as far as they are read. A field
/// nothing reads is still declared where it decides the offset of one that is.
mod raw {
    /// `cs_insn`.
    #[repr(C)]
    pub struct Instruction {
        pub id: u32,
        pub address: u64,
        pub size: u16,
        pub bytes: [u8; 24],
        pub mnemonic: [u8; MNEMONIC_SIZE],
        pub op_str: [u8; OP_STR_SIZE],
        pub detail: *const Detail,
    }

    pub const MNEMONIC_SIZE: usize = 32;
    pub const OP_STR_SIZE: usize = 160;

    /// `cs_detail`: the registers read and written and the groups, which nothing here asks for,
    /// and then the architecture's part.
    #[repr(C)]
    pub struct Detail {
        pub head: [u8; 96],
        pub arm: Arm,
    }

    /// `cs_arm`. A C `bool` is declared as the byte it is: a value of it is whatever capstone
    /// wrote, and is asked whether it is zero.
    #[repr(C)]
    pub struct Arm {
        pub usermode: u8,
        pub vector_size: i32,
        pub vector_data: i32,
        pub cps_mode: i32,
        pub cps_flag: i32,
        pub cc: u32,
        pub update_flags: u8,
        pub writeback: u8,
        pub post_index: u8,
        pub mem_barrier: i32,
        pub op_count: u8,
        pub operands: [Op; OPERANDS],
    }

    pub const OPERANDS: usize = 36;

    /// `cs_arm_op`.
    #[repr(C)]
    pub struct Op {
        pub vector_index: i32,
        pub shift_type: u32,
        pub shift_value: u32,
        pub kind: u32,
        pub value: Value,
        pub subtracted: u8,
        pub access: u8,
        pub neon_lane: i8,
    }

    /// The union of `cs_arm_op`: a register, an immediate, a double or an `arm_op_mem`. Declared
    /// as the words it spans, each by the name `arm_op_mem` gives it, so that reading a member is
    /// arithmetic and not a claim about which one capstone wrote.
    #[repr(C, align(8))]
    pub struct Value {
        /// `reg`, `imm` and `mem.base`, and the low half of `fp`.
        pub word: [u8; 4],
        /// `mem.index`, and the high half of `fp`.
        pub index: [u8; 4],
        pub scale: [u8; 4],
        pub disp: [u8; 4],
        pub lshift: [u8; 4],
        pub rest: [u8; 4],
    }

    impl Value {
        pub const fn word(&self) -> i32 {
            i32::from_ne_bytes(self.word)
        }

        /// `fp`, as its bits.
        pub const fn fp_bits(&self) -> u64 {
            let ([a, b, c, d], [e, f, g, h]) = (self.word, self.index);
            u64::from_ne_bytes([a, b, c, d, e, f, g, h])
        }

        pub const fn mem_index(&self) -> i32 {
            i32::from_ne_bytes(self.index)
        }

        pub const fn mem_scale(&self) -> i32 {
            i32::from_ne_bytes(self.scale)
        }

        pub const fn mem_disp(&self) -> i32 {
            i32::from_ne_bytes(self.disp)
        }
    }
}

/// `csh`: a handle is a number the size of a pointer.
type Handle = usize;

#[cfg_attr(all(test, target_vendor = "apple"), link(name = "capstone", kind = "static"))]
unsafe extern "C" {
    fn cs_version(major: *mut c_int, minor: *mut c_int) -> u32;
    fn cs_open(arch: c_int, mode: c_int, handle: *mut Handle) -> c_int;
    fn cs_option(handle: Handle, option: c_int, value: usize) -> c_int;
    fn cs_disasm(
        handle: Handle,
        code: *const u8,
        code_size: usize,
        address: u64,
        count: usize,
        instruction: *mut *mut raw::Instruction,
    ) -> usize;
    fn cs_free(instruction: *mut raw::Instruction, count: usize);
    fn cs_close(handle: *mut Handle) -> c_int;
    fn cs_reg_name(handle: Handle, reg: u32) -> *const core::ffi::c_char;
}

const CS_ARCH_ARM: c_int = 0;
const CS_MODE_ARM: c_int = 0;
const CS_MODE_THUMB: c_int = 16;
const CS_OPT_DETAIL: c_int = 2;
const CS_OPT_SKIPDATA: c_int = 5;
const CS_OPT_ON: usize = 3;
const CS_ERR_OK: c_int = 0;
/// The release the lowering was written against, as far as `cs_version` says it.
const CS_API_MAJOR: c_int = 5;
const CS_API_MINOR: c_int = 0;

/// Defines [`LAYOUT`]: each number this file relies on, by the name the header gives it, and
/// asserted against the declaration here that uses it.
macro_rules! held {
    ($($name:ident = $number:literal, $here:expr;)+) => {
        $(const _: () = assert!($here as i64 == $number, concat!("capstone: ", stringify!($name)));)+

        /// Every size, offset and enumerator of capstone's that this file relies on, in the
        /// order `IOS32_CAPSTONE_LAYOUT` of `core/src/lower/capstone_abi.h` lists them.
        pub const LAYOUT: [(&str, u32); [$(stringify!($name)),+].len()] = [$((stringify!($name), $number),)+];
    };
}

held! {
    sizeof_csh = 8, size_of::<Handle>();
    sizeof_cs_insn = 248, size_of::<raw::Instruction>();
    alignof_cs_insn = 8, align_of::<raw::Instruction>();
    cs_insn_id = 0, offset_of!(raw::Instruction, id);
    cs_insn_address = 8, offset_of!(raw::Instruction, address);
    cs_insn_size = 16, offset_of!(raw::Instruction, size);
    cs_insn_mnemonic = 42, offset_of!(raw::Instruction, mnemonic);
    sizeof_mnemonic = 32, raw::MNEMONIC_SIZE;
    cs_insn_op_str = 74, offset_of!(raw::Instruction, op_str);
    sizeof_op_str = 160, raw::OP_STR_SIZE;
    cs_insn_detail = 240, offset_of!(raw::Instruction, detail);
    sizeof_cs_detail = 1864, size_of::<raw::Detail>();
    cs_detail_arm = 96, offset_of!(raw::Detail, arm);
    sizeof_cs_arm = 1768, size_of::<raw::Arm>();
    cs_arm_cc = 20, offset_of!(raw::Arm, cc);
    cs_arm_update_flags = 24, offset_of!(raw::Arm, update_flags);
    cs_arm_writeback = 25, offset_of!(raw::Arm, writeback);
    cs_arm_op_count = 32, offset_of!(raw::Arm, op_count);
    cs_arm_operands = 40, offset_of!(raw::Arm, operands);
    operands_len = 36, raw::OPERANDS;
    sizeof_cs_arm_op = 48, size_of::<raw::Op>();
    cs_arm_op_shift_type = 4, offset_of!(raw::Op, shift_type);
    cs_arm_op_shift_value = 8, offset_of!(raw::Op, shift_value);
    cs_arm_op_type = 12, offset_of!(raw::Op, kind);
    cs_arm_op_reg = 16, offset_of!(raw::Op, value.word);
    cs_arm_op_imm = 16, offset_of!(raw::Op, value.word);
    cs_arm_op_fp = 16, offset_of!(raw::Op, value);
    cs_arm_op_mem_base = 16, offset_of!(raw::Op, value.word);
    cs_arm_op_mem_index = 20, offset_of!(raw::Op, value.index);
    cs_arm_op_mem_scale = 24, offset_of!(raw::Op, value.scale);
    cs_arm_op_mem_disp = 28, offset_of!(raw::Op, value.disp);
    sizeof_arm_op_mem = 20, offset_of!(raw::Value, rest);
    cs_arm_op_subtracted = 40, offset_of!(raw::Op, subtracted);
    CS_ARCH_ARM = 0, CS_ARCH_ARM;
    CS_MODE_ARM = 0, CS_MODE_ARM;
    CS_MODE_THUMB = 16, CS_MODE_THUMB;
    CS_OPT_DETAIL = 2, CS_OPT_DETAIL;
    CS_OPT_SKIPDATA = 5, CS_OPT_SKIPDATA;
    CS_OPT_ON = 3, CS_OPT_ON;
    CS_ERR_OK = 0, CS_ERR_OK;
    CS_API_MAJOR = 5, CS_API_MAJOR;
    CS_API_MINOR = 0, CS_API_MINOR;
    ARM_OP_INVALID = 0, kind::INVALID;
    ARM_OP_REG = 1, kind::REG;
    ARM_OP_IMM = 2, kind::IMM;
    ARM_OP_MEM = 3, kind::MEM;
    ARM_OP_FP = 4, kind::FP;
    ARM_OP_CIMM = 64, kind::CIMM;
    ARM_OP_PIMM = 65, kind::PIMM;
    ARM_OP_SETEND = 66, kind::SETEND;
    ARM_OP_SYSREG = 67, kind::SYSREG;
    ARM_SFT_INVALID = 0, shifter::INVALID;
    ARM_SFT_ASR = 1, shifter::ASR;
    ARM_SFT_LSL = 2, shifter::LSL;
    ARM_SFT_LSR = 3, shifter::LSR;
    ARM_SFT_ROR = 4, shifter::ROR;
    ARM_SFT_RRX = 5, shifter::RRX;
    ARM_SFT_ASR_REG = 6, shifter::ASR + shifter::BY_REGISTER;
    ARM_SFT_LSL_REG = 7, shifter::LSL + shifter::BY_REGISTER;
    ARM_SFT_LSR_REG = 8, shifter::LSR + shifter::BY_REGISTER;
    ARM_SFT_ROR_REG = 9, shifter::ROR + shifter::BY_REGISTER;
    ARM_SFT_RRX_REG = 10, shifter::RRX + shifter::BY_REGISTER;
    ARM_CC_INVALID = 0, ConditionCode::INVALID.0;
    ARM_CC_EQ = 1, ConditionCode::EQ.0;
    ARM_CC_HS = 3, ConditionCode::HS.0;
    ARM_CC_LO = 4, ConditionCode::LO.0;
    ARM_CC_HI = 9, ConditionCode::HI.0;
    ARM_CC_LS = 10, ConditionCode::LS.0;
    ARM_CC_AL = 15, ConditionCode::AL.0;
    ARM_REG_INVALID = 0, Reg::INVALID.0;
    ARM_REG_APSR = 1, Reg::APSR.0;
    ARM_REG_FPSCR = 6, Reg::FPSCR.0;
    ARM_REG_LR = 10, Reg::LR.0;
    ARM_REG_PC = 11, Reg::PC.0;
    ARM_REG_SP = 12, Reg::SP.0;
    ARM_REG_D0 = 14, Reg::D0.0;
    ARM_REG_D31 = 45, Reg::D31.0;
    ARM_REG_Q0 = 50, Reg::Q0.0;
    ARM_REG_Q15 = 65, Reg::Q15.0;
    ARM_REG_R0 = 66, Reg::R0.0;
    ARM_REG_R12 = 78, Reg::R12.0;
    ARM_REG_S0 = 79, Reg::S0.0;
    ARM_REG_S31 = 110, Reg::S31.0;
    ARM_SYSREG_APSR_G = 257, SysReg::APSR_G.0;
    ARM_SYSREG_APSR_NZCVQ = 258, SysReg::APSR_NZCVQ.0;
    ARM_SYSREG_APSR_NZCVQG = 259, SysReg::APSR_NZCVQG.0;
    ARM_INS_ADD = 2, InstructionId::ADD.0;
    ARM_INS_B = 11, InstructionId::B.0;
    ARM_INS_BL = 16, InstructionId::BL.0;
    ARM_INS_BLX = 17, InstructionId::BLX.0;
    ARM_INS_BX = 19, InstructionId::BX.0;
    ARM_INS_BXJ = 20, InstructionId::BXJ.0;
    ARM_INS_CBNZ = 22, InstructionId::CBNZ.0;
    ARM_INS_CBZ = 23, InstructionId::CBZ.0;
    ARM_INS_IT = 67, InstructionId::IT.0;
    ARM_INS_LDM = 79, InstructionId::LDM.0;
    ARM_INS_LDR = 83, InstructionId::LDR.0;
    ARM_INS_LDRD = 86, InstructionId::LDRD.0;
    ARM_INS_MOV = 106, InstructionId::MOV.0;
    ARM_INS_POP = 127, InstructionId::POP.0;
    ARM_INS_PUSH = 128, InstructionId::PUSH.0;
    ARM_INS_TBB = 263, InstructionId::TBB.0;
    ARM_INS_TBH = 264, InstructionId::TBH.0;
    ARM_INS_TRAP = 266, InstructionId::TRAP.0;
    ARM_INS_UDF = 277, InstructionId::UDF.0;
    ARM_INS_VLDR = 363, InstructionId::VLDR.0;
}

/// `arm_op_type`, as numbers: what [`OperandKind`] is made of.
mod kind {
    pub const INVALID: u32 = 0;
    pub const REG: u32 = 1;
    pub const IMM: u32 = 2;
    pub const MEM: u32 = 3;
    pub const FP: u32 = 4;
    pub const CIMM: u32 = 64;
    pub const PIMM: u32 = 65;
    pub const SETEND: u32 = 66;
    pub const SYSREG: u32 = 67;
}

/// `arm_shifter`, as numbers: the five kinds, and the same five again five further on for an
/// amount that is a register.
mod shifter {
    pub const INVALID: u32 = 0;
    pub const ASR: u32 = 1;
    pub const LSL: u32 = 2;
    pub const LSR: u32 = 3;
    pub const ROR: u32 = 4;
    pub const RRX: u32 = 5;
    pub const BY_REGISTER: u32 = 5;
}

// ---------------------------------------------------------------- what is read

/// `arm_insn`: capstone's number for an instruction. A record the lowering does not take carries
/// it, so every number is kept; the names are the ones something asks about.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct InstructionId(pub u32);

impl InstructionId {
    /// What capstone's filler for an encoding with no name has: no instruction, and no detail.
    pub const UNNAMED: InstructionId = InstructionId(0);
    pub const ADD: InstructionId = InstructionId(2);
    pub const B: InstructionId = InstructionId(11);
    pub const BL: InstructionId = InstructionId(16);
    pub const BLX: InstructionId = InstructionId(17);
    pub const BX: InstructionId = InstructionId(19);
    pub const BXJ: InstructionId = InstructionId(20);
    pub const CBNZ: InstructionId = InstructionId(22);
    pub const CBZ: InstructionId = InstructionId(23);
    pub const IT: InstructionId = InstructionId(67);
    pub const LDM: InstructionId = InstructionId(79);
    pub const LDR: InstructionId = InstructionId(83);
    pub const LDRD: InstructionId = InstructionId(86);
    pub const MOV: InstructionId = InstructionId(106);
    pub const POP: InstructionId = InstructionId(127);
    pub const PUSH: InstructionId = InstructionId(128);
    pub const TBB: InstructionId = InstructionId(263);
    pub const TBH: InstructionId = InstructionId(264);
    pub const TRAP: InstructionId = InstructionId(266);
    pub const UDF: InstructionId = InstructionId(277);
    pub const VLDR: InstructionId = InstructionId(363);
}

/// `arm_cc`: nought for an instruction with no condition field, then the sixteen conditions from
/// one. Kept as capstone's number, because the lowering's rule for it is about the number.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct ConditionCode(pub u32);

impl ConditionCode {
    pub const INVALID: ConditionCode = ConditionCode(0);
    pub const EQ: ConditionCode = ConditionCode(1);
    pub const HS: ConditionCode = ConditionCode(3);
    pub const LO: ConditionCode = ConditionCode(4);
    pub const HI: ConditionCode = ConditionCode(9);
    pub const LS: ConditionCode = ConditionCode(10);
    pub const AL: ConditionCode = ConditionCode(15);
}

/// One of r0 to r15, by its number.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
pub struct CoreReg(u8);

impl CoreReg {
    pub const SP: CoreReg = CoreReg(13);
    pub const LR: CoreReg = CoreReg(14);
    pub const PC: CoreReg = CoreReg(15);

    /// r0 to r15 by number, and nothing for a number past them.
    pub const fn new(number: u8) -> Option<CoreReg> {
        if number < 16 { Some(CoreReg(number)) } else { None }
    }

    pub const fn number(self) -> u8 {
        self.0
    }
}

/// What a register is, of the kinds the lowering tells apart.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum RegClass {
    Core(CoreReg),
    /// s0 to s31.
    Single(u8),
    /// d0 to d31.
    Double(u8),
    /// q0 to q15.
    Quad(u8),
    /// A register of another kind, or a number that is no register's.
    Other,
}

/// `arm_reg`: capstone's number for a register, as an operand holds it.
///
/// A number and not an enum of registers, because it is also what the lowering reads out of an
/// operand that is not a register at all: see [`Operand::word`].
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Reg(i32);

impl Reg {
    pub const INVALID: Reg = Reg(0);
    pub const APSR: Reg = Reg(1);
    pub const FPSCR: Reg = Reg(6);
    pub const LR: Reg = Reg(10);
    pub const PC: Reg = Reg(11);
    pub const SP: Reg = Reg(12);
    pub const D0: Reg = Reg(14);
    pub const D31: Reg = Reg(45);
    pub const Q0: Reg = Reg(50);
    pub const Q15: Reg = Reg(65);
    pub const R0: Reg = Reg(66);
    pub const R12: Reg = Reg(78);
    pub const S0: Reg = Reg(79);
    pub const S31: Reg = Reg(110);

    /// The register a number is, whatever the number.
    pub const fn from_number(number: i32) -> Reg {
        Reg(number)
    }

    pub const fn number(self) -> i32 {
        self.0
    }

    /// Whether this is no register: `ARM_REG_INVALID`, which a memory operand has for an index
    /// it does not have.
    pub const fn is_none(self) -> bool {
        self.0 == Reg::INVALID.0
    }

    /// How far a number is into a run of registers capstone numbers together.
    fn within(self, first: Reg, last: Reg) -> Option<u8> {
        if (first.0..=last.0).contains(&self.0) { u8::try_from(self.0.wrapping_sub(first.0)).ok() } else { None }
    }

    pub fn class(self) -> RegClass {
        if let Some(n) = self.within(Reg::S0, Reg::S31) {
            RegClass::Single(n)
        } else if let Some(n) = self.within(Reg::D0, Reg::D31) {
            RegClass::Double(n)
        } else if let Some(n) = self.within(Reg::Q0, Reg::Q15) {
            RegClass::Quad(n)
        } else if let Some(core) = self.core() {
            RegClass::Core(core)
        } else {
            RegClass::Other
        }
    }

    /// r0 to r15, which capstone numbers as r0 to r12 in a row and the other three apart.
    pub fn core(self) -> Option<CoreReg> {
        if let Some(n) = self.within(Reg::R0, Reg::R12) {
            Some(CoreReg(n))
        } else if self == Reg::SP {
            Some(CoreReg::SP)
        } else if self == Reg::LR {
            Some(CoreReg::LR)
        } else if self == Reg::PC {
            Some(CoreReg::PC)
        } else {
            None
        }
    }
}

/// `arm_sysreg`, where an `msr` names the fields it writes.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct SysReg(pub i32);

impl SysReg {
    pub const APSR_G: SysReg = SysReg(257);
    pub const APSR_NZCVQ: SysReg = SysReg(258);
    pub const APSR_NZCVQG: SysReg = SysReg(259);
}

/// The five shifts.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ShiftKind {
    Asr,
    Lsl,
    Lsr,
    Ror,
    Rrx,
}

/// What an operand is shifted by.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ShiftAmount {
    Immediate(u32),
    Register(Reg),
}

/// `cs_arm_op::shift`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Shift {
    /// `ARM_SFT_INVALID`: the operand is not shifted.
    None,
    By {
        kind: ShiftKind,
        amount: ShiftAmount,
    },
    /// A number `arm_shifter` has no name for, with the value beside it. capstone 5.0 writes none.
    Unknown {
        number: u32,
        value: u32,
    },
}

impl Shift {
    fn read(number: u32, value: u32) -> Shift {
        let by_register = number > shifter::BY_REGISTER;
        let kind = match if by_register { number.wrapping_sub(shifter::BY_REGISTER) } else { number } {
            shifter::INVALID if !by_register => return Shift::None,
            shifter::ASR => ShiftKind::Asr,
            shifter::LSL => ShiftKind::Lsl,
            shifter::LSR => ShiftKind::Lsr,
            shifter::ROR => ShiftKind::Ror,
            shifter::RRX => ShiftKind::Rrx,
            _ => return Shift::Unknown { number, value },
        };
        // A register's number is an `int` in every other place capstone keeps one, and unsigned
        // in this one.
        let amount =
            if by_register { ShiftAmount::Register(Reg(value.cast_signed())) } else { ShiftAmount::Immediate(value) };
        Shift::By { kind, amount }
    }

    /// `(shift.type, shift.value)` as capstone had them.
    pub const fn as_capstone(self) -> (u32, u32) {
        match self {
            Shift::None => (shifter::INVALID, 0),
            Shift::Unknown { number, value } => (number, value),
            Shift::By { kind, amount } => {
                let number = match kind {
                    ShiftKind::Asr => shifter::ASR,
                    ShiftKind::Lsl => shifter::LSL,
                    ShiftKind::Lsr => shifter::LSR,
                    ShiftKind::Ror => shifter::ROR,
                    ShiftKind::Rrx => shifter::RRX,
                };
                match amount {
                    ShiftAmount::Immediate(value) => (number, value),
                    ShiftAmount::Register(reg) => (number.wrapping_add(shifter::BY_REGISTER), reg.0.cast_unsigned()),
                }
            }
        }
    }
}

/// `arm_op_mem`, without the left shift nothing reads.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Mem {
    pub base: Reg,
    /// [`Reg::INVALID`] where there is none.
    pub index: Reg,
    pub scale: i32,
    pub disp: i32,
}

/// What an operand is: `cs_arm_op::type` and the member of the union that goes with it.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum OperandKind {
    Invalid {
        word: i32,
    },
    Reg(Reg),
    Imm(i32),
    Mem(Mem),
    Fp(f64),
    /// A coprocessor register, `c7`.
    CImm(i32),
    /// A coprocessor, `p15`.
    PImm(i32),
    SetEnd(i32),
    SysReg(SysReg),
    /// A type `arm_op_type` has no name for. capstone 5.0 writes none.
    Unknown {
        kind: u32,
        word: i32,
    },
}

/// One operand of an instruction, read out of capstone's structure.
#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Operand {
    pub kind: OperandKind,
    pub shift: Shift,
    /// The operand is taken away and not added: `-r1`, and a post-index `#-8`.
    pub subtracted: bool,
}

impl Operand {
    /// An immediate with no shift, added: what stands for the two halves of a rotated constant
    /// once they are one number.
    pub const fn immediate(value: i32) -> Operand {
        Operand { kind: OperandKind::Imm(value), shift: Shift::None, subtracted: false }
    }

    fn read(op: &raw::Op) -> Operand {
        let word = op.value.word();
        let kind = match op.kind {
            kind::INVALID => OperandKind::Invalid { word },
            kind::REG => OperandKind::Reg(Reg(word)),
            kind::IMM => OperandKind::Imm(word),
            kind::MEM => OperandKind::Mem(Mem {
                base: Reg(word),
                index: Reg(op.value.mem_index()),
                scale: op.value.mem_scale(),
                disp: op.value.mem_disp(),
            }),
            kind::FP => OperandKind::Fp(f64::from_bits(op.value.fp_bits())),
            kind::CIMM => OperandKind::CImm(word),
            kind::PIMM => OperandKind::PImm(word),
            kind::SETEND => OperandKind::SetEnd(word),
            kind::SYSREG => OperandKind::SysReg(SysReg(word)),
            other => OperandKind::Unknown { kind: other, word },
        };
        Operand { kind, shift: Shift::read(op.shift_type, op.shift_value), subtracted: op.subtracted != 0 }
    }

    /// The first word of the operand's value, whatever kind it is: `op.reg` and `op.imm` in C,
    /// which are one place.
    ///
    /// The reference lowering reads a register out of an operand without asking whether it is
    /// one, and an immediate likewise, and the union answers with whatever is there: the number
    /// of an immediate taken for a register's, the base of a memory operand, the low half of a
    /// double. Records made that way are in every image, so it is kept, and this is where.
    pub const fn word(&self) -> i32 {
        match self.kind {
            OperandKind::Invalid { word } | OperandKind::Unknown { word, .. } => word,
            OperandKind::Reg(reg) => reg.0,
            OperandKind::Imm(value)
            | OperandKind::CImm(value)
            | OperandKind::PImm(value)
            | OperandKind::SetEnd(value) => value,
            OperandKind::Mem(mem) => mem.base.0,
            OperandKind::Fp(value) => low_word(value.to_bits()),
            OperandKind::SysReg(reg) => reg.0,
        }
    }

    /// The register, of an operand that is one.
    pub const fn as_reg(&self) -> Option<Reg> {
        if let OperandKind::Reg(reg) = self.kind { Some(reg) } else { None }
    }

    /// The immediate, of an operand that is one.
    pub const fn as_imm(&self) -> Option<i32> {
        if let OperandKind::Imm(value) = self.kind { Some(value) } else { None }
    }

    /// The memory operand, of one.
    pub const fn as_mem(&self) -> Option<Mem> {
        if let OperandKind::Mem(mem) = self.kind { Some(mem) } else { None }
    }

    /// The number of a coprocessor register, `c7`.
    pub const fn as_coprocessor_reg(&self) -> Option<i32> {
        if let OperandKind::CImm(value) = self.kind { Some(value) } else { None }
    }

    /// The number of a coprocessor, `p15`.
    pub const fn as_coprocessor(&self) -> Option<i32> {
        if let OperandKind::PImm(value) = self.kind { Some(value) } else { None }
    }

    /// The system register, of an operand that names one.
    pub const fn as_sysreg(&self) -> Option<SysReg> {
        if let OperandKind::SysReg(reg) = self.kind { Some(reg) } else { None }
    }

    /// `cs_arm_op::type` as capstone had it.
    pub const fn capstone_kind(&self) -> u32 {
        match self.kind {
            OperandKind::Invalid { .. } => kind::INVALID,
            OperandKind::Reg(_) => kind::REG,
            OperandKind::Imm(_) => kind::IMM,
            OperandKind::Mem(_) => kind::MEM,
            OperandKind::Fp(_) => kind::FP,
            OperandKind::CImm(_) => kind::CIMM,
            OperandKind::PImm(_) => kind::PIMM,
            OperandKind::SetEnd(_) => kind::SETEND,
            OperandKind::SysReg(_) => kind::SYSREG,
            OperandKind::Unknown { kind, .. } => kind,
        }
    }
}

/// The first four bytes of a double where it lies in memory, as an `int`: its low half, on the
/// little-endian hosts this is built for.
const fn low_word(bits: u64) -> i32 {
    let [a, b, c, d, ..] = bits.to_ne_bytes();
    i32::from_ne_bytes([a, b, c, d])
}

/// The operands of one instruction: as many as capstone counted, and never more than its array
/// holds.
#[derive(Clone, Copy)]
pub struct Operands<'r>(&'r [raw::Op]);

impl<'r> Operands<'r> {
    pub const fn len(&self) -> usize {
        self.0.len()
    }

    pub const fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    pub fn get(&self, at: usize) -> Option<Operand> {
        self.0.get(at).map(Operand::read)
    }

    pub fn iter(&self) -> impl ExactSizeIterator<Item = Operand> + DoubleEndedIterator + use<'r> {
        self.0.iter().map(Operand::read)
    }
}

impl fmt::Debug for Operands<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_list().entries(self.iter()).finish()
    }
}

/// `cs_arm`, as far as it is read.
#[derive(Clone, Copy, Debug)]
pub struct Detail<'r> {
    pub cc: ConditionCode,
    /// What capstone says of the S bit. It says it of `adc`, `sbc` and `rsc` whichever way the
    /// bit went, which is the lowering's to know.
    pub update_flags: bool,
    pub writeback: bool,
    pub operands: Operands<'r>,
}

impl Detail<'static> {
    /// What an instruction with no detail says: no condition, no flags, no operands. capstone gives
    /// none to its filler for an encoding with no name, and gives every other instruction one.
    pub const NONE: Detail<'static> =
        Detail { cc: ConditionCode::INVALID, update_flags: false, writeback: false, operands: Operands(&[]) };
}

/// One decoded instruction: `cs_insn`.
#[derive(Clone, Copy)]
pub struct Instruction<'r> {
    pub id: InstructionId,
    pub address: u64,
    /// How many bytes it is.
    pub size: u16,
    /// Nothing for capstone's filler for an encoding with no name.
    pub detail: Option<Detail<'r>>,
    raw: &'r raw::Instruction,
}

impl fmt::Debug for Instruction<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Instruction")
            .field("id", &self.id)
            .field("address", &self.address)
            .field("size", &self.size)
            .field("mnemonic", &String::from_utf8_lossy(self.mnemonic()))
            .field("op_str", &String::from_utf8_lossy(self.op_str()))
            .field("detail", &self.detail)
            .finish()
    }
}

/// A C string's bytes out of the field that holds it: up to the first NUL, or all of it.
fn text(field: &[u8]) -> &[u8] {
    core::ffi::CStr::from_bytes_until_nul(field).map_or(field, core::ffi::CStr::to_bytes)
}

impl<'r> Instruction<'r> {
    fn read(raw: &'r raw::Instruction) -> Instruction<'r> {
        // SAFETY: capstone leaves `detail` null, or pointing at the `cs_detail` it allocated with
        // this instruction and frees with it -- which is not before `'r` ends, by `Run` and by
        // the contract of `from_raw`. Every bit pattern is a value of each of its fields as they
        // are declared here.
        let detail = unsafe { raw.detail.as_ref() };
        Instruction {
            id: InstructionId(raw.id),
            address: raw.address,
            size: raw.size,
            detail: detail.map(|detail| {
                let arm = &detail.arm;
                Detail {
                    cc: ConditionCode(arm.cc),
                    update_flags: arm.update_flags != 0,
                    writeback: arm.writeback != 0,
                    // capstone counts what it wrote; a count past the array would be its bug, and
                    // is read as the array.
                    operands: Operands(arm.operands.get(..usize::from(arm.op_count)).unwrap_or(&arm.operands)),
                }
            }),
            raw,
        }
    }

    /// The instruction a `cs_insn` that C decoded is.
    ///
    /// # Safety
    ///
    /// `instruction` points at a `cs_insn` that capstone 5.0 filled, from a handle with detail on, and
    /// neither it nor its detail is freed or written for as long as `'r`.
    pub unsafe fn from_raw(instruction: NonNull<c_void>) -> Instruction<'r> {
        // SAFETY: by the contract it is a live `cs_insn`, which `raw::Instruction` is the layout of.
        Instruction::read(unsafe { instruction.cast::<raw::Instruction>().as_ref() })
    }

    /// The mnemonic's bytes, up to its terminator. capstone never clears the rest of the field,
    /// and what an earlier decode left past the terminator is not part of this one.
    pub fn mnemonic(&self) -> &'r [u8] {
        text(&self.raw.mnemonic)
    }

    /// The operands as text, likewise. Lane subscripts are here and nowhere else.
    pub fn op_str(&self) -> &'r [u8] {
        text(&self.raw.op_str)
    }
}

// ---------------------------------------------------------------- decoding

/// The instruction set a decoder reads.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Arm,
    Thumb,
}

impl Mode {
    /// The set a Thumb bit names: an address's low bit, a bitmap's bit, a flag.
    pub const fn of(thumb: bool) -> Mode {
        if thumb { Mode::Thumb } else { Mode::Arm }
    }

    pub const fn is_thumb(self) -> bool {
        matches!(self, Mode::Thumb)
    }

    /// The other set, which `blx` changes to.
    pub const fn other(self) -> Mode {
        match self {
            Mode::Arm => Mode::Thumb,
            Mode::Thumb => Mode::Arm,
        }
    }

    /// How far apart instructions can start: a word in ARM, a halfword in Thumb.
    pub const fn step(self) -> u32 {
        match self {
            Mode::Arm => 4,
            Mode::Thumb => 2,
        }
    }

    /// How far ahead of an instruction the pc reads while it runs.
    pub const fn pc_ahead(self) -> u32 {
        match self {
            Mode::Arm => 8,
            Mode::Thumb => 4,
        }
    }
}

/// What a decode does at an encoding capstone has no name for.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Unnamed {
    /// The run ends there.
    Stops,
    /// capstone's `SKIPDATA`: a filler instruction with no number and no detail stands for it,
    /// and the run goes on.
    IsFiller,
}

/// Why no decoder was opened.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum OpenError {
    /// The capstone that is linked is not the release the lowering reads the answers of.
    Version { major: i32, minor: i32 },
    /// `cs_open` refused, with its error number.
    Open(i32),
    /// `cs_option` refused, with the option and its error number.
    Option { option: i32, error: i32 },
}

impl fmt::Display for OpenError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match *self {
            OpenError::Version { major, minor } => write!(
                f,
                "the capstone linked is {major}.{minor}, and the lowering reads the structures and the answers of \
                 {CS_API_MAJOR}.{CS_API_MINOR}"
            ),
            OpenError::Open(error) => write!(f, "capstone would not open an ARM decoder (cs_err {error})"),
            OpenError::Option { option, error } => {
                write!(f, "capstone would not take option {option} (cs_err {error})")
            }
        }
    }
}

impl std::error::Error for OpenError {}

/// The version of the capstone that is linked: its major and minor numbers.
pub fn linked_version() -> (i32, i32) {
    let (mut major, mut minor): (c_int, c_int) = (0, 0);
    // SAFETY: `cs_version` writes two ints through the pointers it is given, which are to two
    // ints of this frame, and reads nothing.
    unsafe { cs_version(&raw mut major, &raw mut minor) };
    (major, minor)
}

/// Whether a capstone of this version is the one the lowering was written against, and the
/// refusal [`Decoder::open`] gives if it is not.
pub fn check_version((major, minor): (i32, i32)) -> Result<(), OpenError> {
    if (major, minor) == (CS_API_MAJOR, CS_API_MINOR) { Ok(()) } else { Err(OpenError::Version { major, minor }) }
}

/// One capstone handle, with detail on: a decoder of ARM or of Thumb.
///
/// A handle is one thread's at a time -- capstone keeps the IT state of the decode in progress in
/// it -- so a decoder is neither sent nor shared.
pub struct Decoder {
    handle: Handle,
    one_thread: PhantomData<*mut ()>,
}

impl Decoder {
    /// Opens a decoder, if the capstone linked is the release this file describes.
    pub fn open(mode: Mode, unnamed: Unnamed) -> Result<Decoder, OpenError> {
        check_version(linked_version())?;
        let mut handle: Handle = 0;
        let mode = match mode {
            Mode::Arm => CS_MODE_ARM,
            Mode::Thumb => CS_MODE_THUMB,
        };
        // SAFETY: `cs_open` writes a handle through the pointer, which is to a handle of this
        // frame.
        let error = unsafe { cs_open(CS_ARCH_ARM, mode, &raw mut handle) };
        if error != CS_ERR_OK || handle == 0 {
            return Err(OpenError::Open(error));
        }
        // From here the handle is closed when the decoder is dropped, a refusal below included.
        let decoder = Decoder { handle, one_thread: PhantomData };
        decoder.turn_on(CS_OPT_DETAIL)?;
        if unnamed == Unnamed::IsFiller {
            decoder.turn_on(CS_OPT_SKIPDATA)?;
        }
        Ok(decoder)
    }

    fn turn_on(&self, option: c_int) -> Result<(), OpenError> {
        // SAFETY: the handle is open, and both options take the value `CS_OPT_ON` and no pointer.
        // (`CS_OPT_SKIPDATA_SETUP`, one further on, takes a pointer: the number is held to the
        // header's by `LAYOUT`.)
        match unsafe { cs_option(self.handle, option, CS_OPT_ON) } {
            CS_ERR_OK => Ok(()),
            error => Err(OpenError::Option { option, error }),
        }
    }

    /// Decodes `bytes` as the code at `address`, in one session: up to `max` instructions, or
    /// every one there is for a `max` of nought, stopping at the end of the bytes or at an
    /// encoding with no name unless the decoder was opened to fill those in.
    ///
    /// One session is one reading of an IT block: capstone clears its IT state when a session
    /// starts and nowhere else, so the instructions an `it` covers have its conditions only if
    /// they are decoded with it.
    pub fn decode(&self, bytes: &[u8], address: u64, max: usize) -> Run<'_> {
        let mut instructions: *mut raw::Instruction = core::ptr::null_mut();
        // SAFETY: the handle is open; `bytes` is readable for its length; and capstone writes
        // the array it allocates through the last pointer, which is to a pointer of this frame.
        let count = unsafe { cs_disasm(self.handle, bytes.as_ptr(), bytes.len(), address, max, &raw mut instructions) };
        match NonNull::new(instructions) {
            Some(instructions) => Run { instructions, count, decoder: PhantomData },
            None => Run { instructions: NonNull::dangling(), count: 0, decoder: PhantomData },
        }
    }

    /// capstone's name for a register, `d8`, or nothing for a number that is no register's.
    pub fn reg_name(&self, reg: Reg) -> Option<&[u8]> {
        // SAFETY: the handle is open, and `cs_reg_name` answers null or a string of capstone's
        // own tables, which are static.
        let name = unsafe { cs_reg_name(self.handle, reg.0.cast_unsigned()) };
        if name.is_null() {
            return None;
        }
        // SAFETY: not null, so a NUL-terminated string that is never freed or written.
        Some(unsafe { core::ffi::CStr::from_ptr(name) }.to_bytes())
    }
}

impl Drop for Decoder {
    fn drop(&mut self) {
        // SAFETY: the handle was opened by `open` and is closed here and nowhere else.
        unsafe { cs_close(&raw mut self.handle) };
    }
}

/// The instructions of one decode. capstone's array is freed when this is dropped, and what an
/// [`Instruction`] borrows is borrowed from here.
pub struct Run<'d> {
    instructions: NonNull<raw::Instruction>,
    count: usize,
    decoder: PhantomData<&'d Decoder>,
}

impl Run<'_> {
    pub const fn len(&self) -> usize {
        self.count
    }

    pub const fn is_empty(&self) -> bool {
        self.count == 0
    }

    fn raw(&self) -> &[raw::Instruction] {
        // SAFETY: `cs_disasm` answered `count` for the array it allocated at `instructions`, which is
        // freed only when this is dropped; for a count of nought the pointer is dangling and
        // aligned, which an empty slice may be made of.
        unsafe { core::slice::from_raw_parts(self.instructions.as_ptr(), self.count) }
    }

    pub fn get(&self, at: usize) -> Option<Instruction<'_>> {
        self.raw().get(at).map(Instruction::read)
    }

    pub fn iter(&self) -> impl ExactSizeIterator<Item = Instruction<'_>> {
        self.raw().iter().map(Instruction::read)
    }
}

impl<'d> Run<'d> {
    /// The instruction at `at`, kept with the whole of its decode -- which is what an instruction
    /// of an IT block has to be read with -- or nothing past the end.
    pub fn hold(self, at: usize) -> Option<Held<'d>> {
        let instruction = NonNull::from(self.raw().get(at)?);
        Some(Held { run: self, instruction })
    }
}

/// One instruction of a decode, held with the decode it came out of: what the code map asks of an
/// address and reads while it decodes others.
pub struct Held<'d> {
    run: Run<'d>,
    /// Into the array `run` owns, which a move of `run` does not move.
    instruction: NonNull<raw::Instruction>,
}

impl Held<'_> {
    pub fn instruction(&self) -> Instruction<'_> {
        // SAFETY: `instruction` points at an element of the array capstone allocated for `run`, which is
        // freed only when `run` is dropped, with this; nothing writes it.
        Instruction::read(unsafe { self.instruction.as_ref() })
    }

    /// The decode it came out of.
    pub const fn run(&self) -> &Run<'_> {
        &self.run
    }
}

impl Drop for Run<'_> {
    fn drop(&mut self) {
        if self.count != 0 {
            // SAFETY: the array `cs_disasm` allocated and the count it answered, freed once.
            unsafe { cs_free(self.instructions.as_ptr(), self.count) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn one(mode: Mode, bytes: &[u8], check: impl FnOnce(Instruction<'_>)) {
        let decoder = Decoder::open(mode, Unnamed::Stops).expect("a decoder");
        let run = decoder.decode(bytes, 0x1000, 1);
        check(run.get(0).expect("an instruction"));
    }

    fn operands(instruction: &Instruction<'_>) -> Vec<Operand> {
        instruction.detail.expect("detail").operands.iter().collect()
    }

    #[test]
    fn the_capstone_linked_is_the_one_described() {
        assert_eq!(linked_version(), (5, 0));
        assert_eq!(check_version((5, 0)), Ok(()));
    }

    #[test]
    fn another_capstone_is_refused_in_words() {
        let refused = check_version((4, 0)).expect_err("a refusal");
        assert_eq!(refused, OpenError::Version { major: 4, minor: 0 });
        assert_eq!(
            refused.to_string(),
            "the capstone linked is 4.0, and the lowering reads the structures and the answers of 5.0"
        );
        assert!(check_version((5, 1)).is_err() && check_version((6, 0)).is_err());
    }

    #[test]
    fn registers_and_a_shift_by_a_constant() {
        // add r0, r1, r2, lsl #3
        one(Mode::Arm, &0xE081_0182u32.to_le_bytes(), |instruction| {
            assert_eq!((instruction.id, instruction.size, instruction.address), (InstructionId::ADD, 4, 0x1000));
            assert_eq!((instruction.mnemonic(), instruction.op_str()), (&b"add"[..], &b"r0, r1, r2, lsl #3"[..]));
            let detail = instruction.detail.expect("detail");
            assert_eq!((detail.cc, detail.update_flags, detail.writeback), (ConditionCode::AL, false, false));
            let ops = operands(&instruction);
            assert_eq!(ops.len(), 3);
            let regs: Vec<_> = ops.iter().map(|op| Reg::from_number(op.word()).core().map(CoreReg::number)).collect();
            assert_eq!(regs, [Some(0), Some(1), Some(2)]);
            assert_eq!(ops[2].shift, Shift::By { kind: ShiftKind::Lsl, amount: ShiftAmount::Immediate(3) });
            assert_eq!(ops[0].shift, Shift::None);
        });
    }

    #[test]
    fn a_shift_by_a_register_names_it() {
        // movs r0, r1, asr r2, which capstone spells asrs r0, r1, r2
        one(Mode::Arm, &0xE1B0_0251u32.to_le_bytes(), |instruction| {
            let shifted = operands(&instruction).into_iter().find(|op| op.shift != Shift::None);
            if let Some(op) = shifted {
                let Shift::By { kind, amount: ShiftAmount::Register(reg) } = op.shift else { panic!("{:?}", op.shift) };
                assert_eq!((kind, reg.core().map(CoreReg::number)), (ShiftKind::Asr, Some(2)));
                assert_eq!(op.shift.as_capstone(), (6, Reg::R0.number().cast_unsigned() + 2));
            }
            assert!(instruction.detail.expect("detail").update_flags);
        });
    }

    #[test]
    fn a_memory_operand_and_a_subtracted_index() {
        // ldrb r2, [r4, -r1]
        one(Mode::Arm, &0xE754_2001u32.to_le_bytes(), |instruction| {
            let ops = operands(&instruction);
            let OperandKind::Mem(mem) = ops[1].kind else { panic!("{:?}", ops[1]) };
            assert_eq!(
                (mem.base.core().map(CoreReg::number), mem.index.core().map(CoreReg::number)),
                (Some(4), Some(1))
            );
            assert!(ops[1].subtracted || mem.scale < 0);
            assert_eq!(ops[1].word(), mem.base.number());
        });
        // ldr r1, [r6], #-8
        one(Mode::Arm, &0xE416_1008u32.to_le_bytes(), |instruction| {
            let ops = operands(&instruction);
            assert_eq!(ops.len(), 3);
            assert_eq!((ops[2].kind, ops[2].subtracted), (OperandKind::Imm(8), true));
            let OperandKind::Mem(mem) = ops[1].kind else { panic!("{:?}", ops[1]) };
            assert!(mem.index.is_none() && mem.disp == 0);
        });
    }

    #[test]
    fn a_coprocessor_access_has_its_own_kinds() {
        // mrc p15, #0, r0, c13, c0, #3
        one(Mode::Arm, &0xEE1D_0F70u32.to_le_bytes(), |instruction| {
            let kinds: Vec<_> = operands(&instruction).iter().map(Operand::capstone_kind).collect();
            assert_eq!(kinds, [65, 2, 1, 64, 64, 2]);
            assert_eq!(operands(&instruction)[3].kind, OperandKind::CImm(13));
        });
        // msr apsr_nzcvq, r0
        one(Mode::Arm, &0xE128_F000u32.to_le_bytes(), |instruction| {
            assert_eq!(operands(&instruction)[0].kind, OperandKind::SysReg(SysReg::APSR_NZCVQ));
        });
    }

    #[test]
    fn a_float_constant_is_a_double_and_its_low_word() {
        // vmov.f32 s0, #1.0
        one(Mode::Arm, &0xEEB7_0A00u32.to_le_bytes(), |instruction| {
            let ops = operands(&instruction);
            assert_eq!(ops[0].kind, OperandKind::Reg(Reg::S0));
            assert_eq!(ops[0].kind, OperandKind::Reg(Reg::from_number(79)));
            assert_eq!(Reg::S0.class(), RegClass::Single(0));
            assert_eq!(ops[1].kind, OperandKind::Fp(1.0));
            assert_eq!(ops[1].word(), 0);
        });
        assert_eq!(low_word(0x1234_5678_9ABC_DEF0), 0x9ABC_DEF0u32.cast_signed());
    }

    #[test]
    fn registers_are_classed_by_their_run() {
        assert_eq!(Reg::D31.class(), RegClass::Double(31));
        assert_eq!(Reg::Q15.class(), RegClass::Quad(15));
        assert_eq!(Reg::R12.class(), RegClass::Core(CoreReg::new(12).expect("r12")));
        assert_eq!(
            (Reg::SP.core(), Reg::LR.core(), Reg::PC.core()),
            (Some(CoreReg::SP), Some(CoreReg::LR), Some(CoreReg::PC))
        );
        for other in [Reg::APSR, Reg::FPSCR, Reg::INVALID, Reg::from_number(-1), Reg::from_number(111)] {
            assert_eq!(other.class(), RegClass::Other, "{other:?}");
        }
        assert_eq!(CoreReg::new(16), None);
    }

    #[test]
    fn an_it_block_is_read_in_one_session_or_not_at_all() {
        // ite eq; moveq r0, #1; movne r0, #0
        let bytes = [0x0C, 0xBF, 0x01, 0x20, 0x00, 0x20];
        let decoder = Decoder::open(Mode::Thumb, Unnamed::Stops).expect("a decoder");
        let run = decoder.decode(&bytes, 0x2000, 0);
        let said: Vec<_> = run.iter().map(|i| (i.id == InstructionId::IT, i.detail.expect("detail").cc)).collect();
        assert_eq!(said, [(true, ConditionCode::EQ), (false, ConditionCode::EQ), (false, ConditionCode(2))]);
        let alone = decoder.decode(bytes.get(2..).expect("the rest"), 0x2002, 0);
        assert_eq!(alone.get(0).expect("mov").detail.expect("detail").cc, ConditionCode::AL);
    }

    #[test]
    fn an_encoding_with_no_name_stops_a_run_or_is_a_filler() {
        // A permanently undefined ARM encoding of the unconditional space, then a NOP.
        let mut bytes = 0xF7FF_FFFFu32.to_le_bytes().to_vec();
        bytes.extend(0xE320_F000u32.to_le_bytes());
        let stops = Decoder::open(Mode::Arm, Unnamed::Stops).expect("a decoder");
        let filler = Decoder::open(Mode::Arm, Unnamed::IsFiller).expect("a decoder");
        let (a, b) = (stops.decode(&bytes, 0, 0), filler.decode(&bytes, 0, 0));
        if a.is_empty() {
            assert_eq!(b.len(), 2);
            let first = b.get(0).expect("the filler");
            assert_eq!(first.id, InstructionId::UNNAMED);
            assert!(first.detail.is_none());
            assert!(b.get(1).expect("the nop").detail.is_some());
        } else {
            assert_eq!(a.len(), b.len());
        }
    }

    #[test]
    fn a_register_has_capstones_name() {
        let decoder = Decoder::open(Mode::Arm, Unnamed::Stops).expect("a decoder");
        assert_eq!(decoder.reg_name(Reg::D0), Some(&b"d0"[..]));
        assert_eq!(decoder.reg_name(Reg::S31), Some(&b"s31"[..]));
        assert_eq!(decoder.reg_name(Reg::INVALID), None);
    }

    #[test]
    fn a_shift_goes_back_to_the_numbers_it_came_from() {
        for number in 0..=12u32 {
            let value = if number > 5 { 70 } else { 9 };
            let read = Shift::read(number, value);
            let back = read.as_capstone();
            assert_eq!(back, if number == 0 { (0, 0) } else { (number, value) }, "{read:?}");
        }
        assert_eq!(Shift::read(11, 4), Shift::Unknown { number: 11, value: 4 });
    }

    #[test]
    fn a_c_decode_is_read_where_it_lies() {
        let decoder = Decoder::open(Mode::Arm, Unnamed::Stops).expect("a decoder");
        let run = decoder.decode(&0xE081_0182u32.to_le_bytes(), 0x1000, 1);
        let first = run.get(0).expect("an instruction");
        let raw = NonNull::from(first.raw).cast::<c_void>();
        // SAFETY: the run is alive below, and it is capstone's own `cs_insn`.
        let again = unsafe { Instruction::from_raw(raw) };
        assert_eq!((again.id, again.mnemonic(), again.op_str()), (first.id, first.mnemonic(), first.op_str()));
        assert_eq!(operands(&again), operands(&first));
    }
}
