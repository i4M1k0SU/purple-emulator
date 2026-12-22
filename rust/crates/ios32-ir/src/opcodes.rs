//! The opcodes of a lowered record, in the order `core/include/ios32/ir_opcodes.def` gives them.
//!
//! That file is the list: the C++ makes its enum of it by including it, and [`Op`] is the same
//! list written out, held to it when the crate is compiled. Each opcode here is a name in Rust's
//! spelling beside the file's own, and a constant walks the file's text against both -- every
//! `IR_OP` line has to be the next name, and every name has to be its variant's with the
//! underscores taken out -- so an opcode added there and not here does not build, and neither
//! does one added here.
//!
//! A record carries its opcode as a number, and a number is not an [`Op`] until
//! [`Op::from_u16`] has said so. That is the one place a record's opcode is read, and a number
//! past the end of the list is no opcode at all.

/// Defines [`Op`], and the names of its variants in both spellings.
macro_rules! ops {
    ($($variant:ident = $name:literal,)+) => {
        /// One opcode of a lowered record: `ios32::IrOp`.
        #[repr(u16)]
        #[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Debug)]
        pub enum Op {
            $($variant,)+
        }

        /// Every opcode's name as the file has it, at its number.
        pub const NAMES: [&str; COUNT] = [$($name,)+];

        /// Every opcode's name as [`Op`] has it, at its number.
        const VARIANTS: [&str; COUNT] = [$(stringify!($variant),)+];

        impl Op {
            /// The opcode a record's number names, or `None` for a number past the end of the
            /// list, which no lowering writes.
            ///
            /// Not `inline(always)`: the compiler has to make one comparison of this before it
            /// is part of the loop. Put into the loop as written, a comparison an opcode, it was
            /// threaded into the dispatch behind it, and the loop came out twice the size and a
            /// quarter slower.
            #[inline]
            pub const fn from_u16(raw: u16) -> Option<Op> {
                // Past the end first: with the number known to be below the count, the
                // comparisons below are one with the last, which the compiler makes nothing of.
                // Without it they came out as three ranges, five comparisons on the way to
                // every record's dispatch (`docs/architecture.md`, "The straight line, counted
                // at its ends").
                if raw as usize >= COUNT {
                    return None;
                }
                $(if raw == Op::$variant as u16 {
                    return Some(Op::$variant);
                })+
                None
            }
        }
    };
}

ops! {
    Unsupported = "UNSUPPORTED",
    Nop = "NOP",
    Mov = "MOV",
    Mvn = "MVN",
    Add = "ADD",
    Adc = "ADC",
    Sub = "SUB",
    Sbc = "SBC",
    Rsb = "RSB",
    Rsc = "RSC",
    And = "AND",
    Orr = "ORR",
    Eor = "EOR",
    Bic = "BIC",
    Orn = "ORN",
    Cmp = "CMP",
    Cmn = "CMN",
    Tst = "TST",
    Teq = "TEQ",
    Movw = "MOVW",
    Movt = "MOVT",
    Lsl = "LSL",
    Lsr = "LSR",
    Asr = "ASR",
    Ror = "ROR",
    Rrx = "RRX",
    Mul = "MUL",
    Mla = "MLA",
    Mls = "MLS",
    Umull = "UMULL",
    Smull = "SMULL",
    Umlal = "UMLAL",
    Smlal = "SMLAL",
    Sdiv = "SDIV",
    Udiv = "UDIV",
    Smulbb = "SMULBB",
    Smulbt = "SMULBT",
    Smultb = "SMULTB",
    Smultt = "SMULTT",
    Smmul = "SMMUL",
    Smmla = "SMMLA",
    Smlabb = "SMLABB",
    Pkhbt = "PKHBT",
    Clz = "CLZ",
    Rev = "REV",
    Rev16 = "REV16",
    Revsh = "REVSH",
    Rbit = "RBIT",
    Ubfx = "UBFX",
    Sbfx = "SBFX",
    Bfi = "BFI",
    Bfc = "BFC",
    Uxtb = "UXTB",
    Uxth = "UXTH",
    Sxtb = "SXTB",
    Sxth = "SXTH",
    Uxtab = "UXTAB",
    Uxtah = "UXTAH",
    Sxtab = "SXTAB",
    Sxtah = "SXTAH",
    Uxtb16 = "UXTB16",
    Sxtb16 = "SXTB16",
    Uxtab16 = "UXTAB16",
    Sxtab16 = "SXTAB16",
    Ldr = "LDR",
    Ldrb = "LDRB",
    Ldrh = "LDRH",
    Ldrsb = "LDRSB",
    Ldrsh = "LDRSH",
    Ldrd = "LDRD",
    Str = "STR",
    Strb = "STRB",
    Strh = "STRH",
    Strd = "STRD",
    Ldm = "LDM",
    Stm = "STM",
    Ldrex = "LDREX",
    Ldrexb = "LDREXB",
    Ldrexh = "LDREXH",
    Strex = "STREX",
    Strexb = "STREXB",
    Strexh = "STREXH",
    Clrex = "CLREX",
    B = "B",
    Bl = "BL",
    BlxImm = "BLX_IMM",
    Bx = "BX",
    BlxReg = "BLX_REG",
    Cbz = "CBZ",
    Cbnz = "CBNZ",
    Tbb = "TBB",
    Tbh = "TBH",
    Svc = "SVC",
    Bkpt = "BKPT",
    Udf = "UDF",
    Barrier = "BARRIER",
    Pld = "PLD",
    Mrs = "MRS",
    Msr = "MSR",
    Vldr = "VLDR",
    Vstr = "VSTR",
    Vldm = "VLDM",
    Vstm = "VSTM",
    VmovReg = "VMOV_REG",
    VmovImm = "VMOV_IMM",
    VmovSToCore = "VMOV_S_TO_CORE",
    VmovCoreToS = "VMOV_CORE_TO_S",
    VmovDToCores = "VMOV_D_TO_CORES",
    VmovCoresToD = "VMOV_CORES_TO_D",
    Vadd = "VADD",
    Vsub = "VSUB",
    Vmul = "VMUL",
    Vnmul = "VNMUL",
    Vdiv = "VDIV",
    Vneg = "VNEG",
    Vabs = "VABS",
    Vsqrt = "VSQRT",
    Vmla = "VMLA",
    Vmls = "VMLS",
    Vnmla = "VNMLA",
    Vnmls = "VNMLS",
    Vfma = "VFMA",
    Vfms = "VFMS",
    Vfnma = "VFNMA",
    Vfnms = "VFNMS",
    Vcvt = "VCVT",
    Vcmp = "VCMP",
    Vmrs = "VMRS",
    VnAdd = "VN_ADD",
    VnSub = "VN_SUB",
    VnMul = "VN_MUL",
    VnMla = "VN_MLA",
    VnMls = "VN_MLS",
    VnAnd = "VN_AND",
    VnOrr = "VN_ORR",
    VnEor = "VN_EOR",
    VnBic = "VN_BIC",
    VnMvn = "VN_MVN",
    VnBsl = "VN_BSL",
    VnMin = "VN_MIN",
    VnMax = "VN_MAX",
    VnRhadd = "VN_RHADD",
    VnAddl = "VN_ADDL",
    VnPadd = "VN_PADD",
    VnNeg = "VN_NEG",
    VnAbs = "VN_ABS",
    VnCmp = "VN_CMP",
    VnMovi = "VN_MOVI",
    VnMov = "VN_MOV",
    VnDup = "VN_DUP",
    VnDupLane = "VN_DUP_LANE",
    VnQmovn = "VN_QMOVN",
    VnMovn = "VN_MOVN",
    VnRshr = "VN_RSHR",
    VnRshrn = "VN_RSHRN",
    VnUzp = "VN_UZP",
    VnZip = "VN_ZIP",
    VnTrn = "VN_TRN",
    VnExt = "VN_EXT",
    VnRev = "VN_REV",
    VnAddw = "VN_ADDW",
    VnRecpe = "VN_RECPE",
    VnRecps = "VN_RECPS",
    VnRsqrte = "VN_RSQRTE",
    VnRsqrts = "VN_RSQRTS",
    VnToCore = "VN_TO_CORE",
    VnFromCore = "VN_FROM_CORE",
    VnLd1Dup = "VN_LD1_DUP",
    VnCvt = "VN_CVT",
    VnLd1 = "VN_LD1",
    VnSt1 = "VN_ST1",
    VfpTodo = "VFP_TODO",
    NeonTodo = "NEON_TODO",
    VnSwp = "VN_SWP",
    VnLd1Lane = "VN_LD1_LANE",
    VnSt1Lane = "VN_ST1_LANE",
    VnMull = "VN_MULL",
    VnMlal = "VN_MLAL",
    VnMlsl = "VN_MLSL",
    VnOrrImm = "VN_ORR_IMM",
    VnBicImm = "VN_BIC_IMM",
    VnQrshrn = "VN_QRSHRN",
    VnQadd = "VN_QADD",
    VnQsub = "VN_QSUB",
    VnTst = "VN_TST",
    VnShr = "VN_SHR",
    VnLdn = "VN_LDN",
    VnStn = "VN_STN",
    VnShl = "VN_SHL",
    VnShlReg = "VN_SHL_REG",
    VnSra = "VN_SRA",
    VnShrn = "VN_SHRN",
    VnShll = "VN_SHLL",
    VnMovl = "VN_MOVL",
    VnSubl = "VN_SUBL",
    VnSubw = "VN_SUBW",
    VnAddhn = "VN_ADDHN",
    VnPaddl = "VN_PADDL",
    VnPadal = "VN_PADAL",
    VnPmax = "VN_PMAX",
    VnPmin = "VN_PMIN",
    VnAbd = "VN_ABD",
    VnOrn = "VN_ORN",
    VnBit = "VN_BIT",
    VnBif = "VN_BIF",
    VnSli = "VN_SLI",
    VnSri = "VN_SRI",
    VnTbl = "VN_TBL",
    VnTbx = "VN_TBX",
    VnCvtFix = "VN_CVT_FIX",
    VnFma = "VN_FMA",
    VnFms = "VN_FMS",
    VmrsCore = "VMRS_CORE",
    Vmsr = "VMSR",
    VmovCoresToSs = "VMOV_CORES_TO_SS",
    VmovSsToCores = "VMOV_SS_TO_CORES",
    Swp = "SWP",
    Swpb = "SWPB",
    VnHadd = "VN_HADD",
    VnHsub = "VN_HSUB",
    VnQshrn = "VN_QSHRN",
    VnRsra = "VN_RSRA",
    VnRshlReg = "VN_RSHL_REG",
    VnQshl = "VN_QSHL",
    VnQshlReg = "VN_QSHL_REG",
    VnQdmulh = "VN_QDMULH",
    VnQrdmulh = "VN_QRDMULH",
    VnQdmull = "VN_QDMULL",
    VnQdmlal = "VN_QDMLAL",
    VnQdmlsl = "VN_QDMLSL",
    VnAbdl = "VN_ABDL",
    VnAbal = "VN_ABAL",
    VnAba = "VN_ABA",
    VnClz = "VN_CLZ",
    VnCls = "VN_CLS",
    VnCnt = "VN_CNT",
    VnQabs = "VN_QABS",
    VnQneg = "VN_QNEG",
    VnCvtF16 = "VN_CVT_F16",
    VnLdnLane = "VN_LDN_LANE",
    VnStnLane = "VN_STN_LANE",
    VnLdnDup = "VN_LDN_DUP",
    Smmls = "SMMLS",
    Smmulr = "SMMULR",
    Smmlar = "SMMLAR",
    Smmlsr = "SMMLSR",
    Smlabt = "SMLABT",
    Smlatb = "SMLATB",
    Smlatt = "SMLATT",
    Ldrexd = "LDREXD",
    Strexd = "STREXD",
    MrcTpidruro = "MRC_TPIDRURO",
    Ssat = "SSAT",
    Usat = "USAT",
    Pkhtb = "PKHTB",
    Umaal = "UMAAL",
    Parallel = "PARALLEL",
    Sel = "SEL",
    Usad8 = "USAD8",
    Usada8 = "USADA8",
    Qadd = "QADD",
    Qsub = "QSUB",
    Qdadd = "QDADD",
    Qdsub = "QDSUB",
    VcvtFix = "VCVT_FIX",
    Smulwb = "SMULWB",
    Smulwt = "SMULWT",
    Smlawb = "SMLAWB",
    Smlawt = "SMLAWT",
    Smuad = "SMUAD",
    Smuadx = "SMUADX",
    Smusd = "SMUSD",
    Smusdx = "SMUSDX",
    Smlad = "SMLAD",
    Smladx = "SMLADX",
    Smlsd = "SMLSD",
    Smlsdx = "SMLSDX",
    Smlalbb = "SMLALBB",
    Smlalbt = "SMLALBT",
    Smlaltb = "SMLALTB",
    Smlaltt = "SMLALTT",
    Smlald = "SMLALD",
    Smlaldx = "SMLALDX",
    Smlsld = "SMLSLD",
    Smlsldx = "SMLSLDX",
    VcvtF16 = "VCVT_F16",
    VnQrshlReg = "VN_QRSHL_REG",
    MrcTpidrurw = "MRC_TPIDRURW",
    McrTpidrurw = "MCR_TPIDRURW",
}

/// How many there are: `OP_COUNT`.
pub const COUNT: usize = 289;

impl Op {
    /// The opcode's name, as `ir_opcodes.def` spells it.
    pub fn name(self) -> &'static str {
        NAMES.get(self as usize).copied().unwrap_or("")
    }
}

const DEF: &[u8] = include_bytes!("../../../../core/include/ios32/ir_opcodes.def");

/// Whether `DEF` from `at` reads `IR_OP(`, then `name`, then `)`. Run by the compiler alone.
#[allow(clippy::indexing_slicing, clippy::arithmetic_side_effects)]
const fn names_at(at: usize, name: &[u8]) -> bool {
    const HEAD: &[u8] = b"IR_OP(";
    let mut i = 0;
    while i < HEAD.len() {
        if at + i >= DEF.len() || DEF[at + i] != HEAD[i] {
            return false;
        }
        i += 1;
    }
    let mut j = 0;
    while j < name.len() {
        if at + i + j >= DEF.len() || DEF[at + i + j] != name[j] {
            return false;
        }
        j += 1;
    }
    at + i + j < DEF.len() && DEF[at + i + j] == b')'
}

/// Whether a variant's name is the file's with the underscores out and the case let be: `VnAdd`
/// for `VN_ADD`. Run by the compiler alone.
#[allow(clippy::indexing_slicing, clippy::arithmetic_side_effects)]
const fn spells(variant: &[u8], name: &[u8]) -> bool {
    let (mut i, mut j) = (0, 0);
    while j < name.len() {
        if name[j] == b'_' {
            j += 1;
            continue;
        }
        if i >= variant.len() || !variant[i].eq_ignore_ascii_case(&name[j]) {
            return false;
        }
        i += 1;
        j += 1;
    }
    i == variant.len()
}

/// Whether the file's `IR_OP` lines are [`NAMES`], one for one and in order, and [`Op`]'s variants
/// those names. Run by the compiler alone.
#[allow(clippy::indexing_slicing, clippy::arithmetic_side_effects)]
const fn list_is_the_files() -> bool {
    let mut at = 0;
    let mut n = 0;
    let mut line_start = true;
    while at < DEF.len() {
        if line_start && DEF[at] == b'I' {
            if n >= COUNT || !names_at(at, NAMES[n].as_bytes()) || !spells(VARIANTS[n].as_bytes(), NAMES[n].as_bytes())
            {
                return false;
            }
            n += 1;
        }
        line_start = DEF[at] == b'\n';
        at += 1;
    }
    n == COUNT
}

const _: () = assert!(list_is_the_files(), "opcodes.rs is not core/include/ios32/ir_opcodes.def");

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_number_is_an_opcode_only_inside_the_list() {
        assert_eq!(Op::from_u16(0), Some(Op::Unsupported));
        assert_eq!(Op::from_u16(Op::VnAdd as u16), Some(Op::VnAdd));
        assert_eq!(Op::from_u16((COUNT - 1) as u16).map(Op::name), Some(NAMES[COUNT - 1]));
        assert_eq!(Op::from_u16(COUNT as u16), None);
        assert_eq!(Op::from_u16(u16::MAX), None);
    }

    #[test]
    fn every_number_in_the_list_is_its_own_opcode() {
        for raw in 0..COUNT as u16 {
            assert_eq!(Op::from_u16(raw).map(|op| op as u16), Some(raw));
        }
    }
}
