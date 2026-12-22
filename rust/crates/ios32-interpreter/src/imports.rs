//! Imports the loop answers itself, and the one body each has.
//!
//! An import whose whole answer is the guest's registers and memory -- libm, the OSAtomic family,
//! the C string functions that write, the libgcc helpers the C++ loop's own table lacked,
//! `std::string::compare`, the time of day -- is answered here and nowhere else. The loop answers
//! it where it arrives at the import's stub or trap ([`in_loop`]), and asks the host nothing: the
//! stub's pointer is read here, the trap's import found in the table its bridge handed over, the
//! answer made, counted where the C++ counts the imports it answers, and the return made. Every
//! other way to the import reaches the same function: the C++ loop of the debug facilities asks
//! [`take_trap`] (`ios32_import_take`), and the bridge, for the call the loop leaves it -- the first
//! of an interpreter, every `kFastTrapRun`-th, one the loop declined, one compiled code or a probe
//! makes -- asks [`answer`] in the bridge's way (`ios32_import_answer`). The arms of
//! `LibcBridge::call` that answered these are deleted; what they answered on a corpus of inputs is
//! `import_cases.txt`, which the tests below hold this to.
//!
//! What "as the bridge answered" takes: the registers its `ret32`, `retf`, `retd` and `ret64` wrote
//! and no others; libm's answers from the host's own libm functions, called by name, so that a
//! transcendental's last bit is the C++'s (nothing fuses a multiply into an add) -- but where an
//! iPhone's libm was seen to answer otherwise, at its edges, which [`libm`] answers as the device
//! did and the record's lines for them say; a guest pointer bounded by the region it starts in
//! (`region_end`, the C++'s `GuestMemory::regionEnd`), a null or unmapped string read as empty and
//! one with no terminator in its region read to the region's end, as `gview` reads one; and a
//! refusal where the bridge refused, with its words. In the loop a refusal is a decline -- the
//! bridge is asked, and refuses -- and so is anything that writes while a memory watch is armed,
//! which the bridge reports.
//!
//! The answers that need the bridge's own state -- the context's identity, its TSD array, the
//! errno cell -- are not here: their one body is the bridge's, called by the C++ loop without a
//! stop (`Interpreter::fastImport`).

use core::ffi::{c_int, c_void};
use core::ptr;
use core::sync::atomic::{Ordering, fence};

use crate::branch::{WANT_ARM, WANT_BY_VALUE, WANT_THUMB};
use crate::memory::{self, Fault};
use crate::run::{TRAP_BASE, TRAP_SPAN};
use crate::state::{Cpu, Interpreter, RegionEnd};

mod correctly_rounded;
mod libm;

/// How many traps in a row the loop may answer before it stops anyway: `kFastTrapRun`, which is
/// `IOS32_FAST_TRAP_RUN` in `core/include/ios32/rust/interpreter.h`. The stop is the bridge's, so
/// that its pump keeps its cadence.
pub const FAST_TRAP_RUN: u32 = 4096;

/// How far apart two imports' traps are: `kTrapStride`.
const TRAP_STRIDE: u32 = 4;

/// How far a guest string is read, as `kGuestStringCap` bounds it in `LibcBridge::call`.
const STRING_CAP: u32 = 16 << 20;

/// The guest's address space, past which a range is out of the window.
const SPACE: u64 = 1 << 32;

/// The kinds, a byte an import: nought for one this side does not answer. The numbers are this
/// side's own and say nothing to the C++, which asks by name ([`kind_of`]) and hands the number
/// back.
pub mod kind {
    pub const NONE: u8 = 0;
    // libm, singles in r0 and a single back in r0.
    pub const SINF: u8 = 1;
    pub const COSF: u8 = 2;
    pub const TANF: u8 = 3;
    pub const ASINF: u8 = 4;
    pub const ACOSF: u8 = 5;
    pub const ATANF: u8 = 6;
    pub const EXPF: u8 = 7;
    pub const EXP2F: u8 = 8;
    pub const LOGF: u8 = 9;
    pub const LOG2F: u8 = 10;
    pub const SQRTF: u8 = 11;
    pub const FABSF: u8 = 12;
    pub const FLOORF: u8 = 13;
    pub const CEILF: u8 = 14;
    pub const ROUNDF: u8 = 15;
    pub const TRUNCF: u8 = 16;
    pub const LOG10F: u8 = 17;
    pub const FMAXF: u8 = 18;
    pub const FMINF: u8 = 19;
    pub const FMODF: u8 = 20;
    pub const HYPOTF: u8 = 21;
    pub const ATAN2F: u8 = 22;
    pub const POWF: u8 = 23;
    pub const LROUNDF: u8 = 24;
    pub const LLROUNDF: u8 = 25;
    pub const MODFF: u8 = 26;
    // Doubles in r0:r1 (and r2:r3), a double back in r0:r1.
    pub const SIN: u8 = 30;
    pub const COS: u8 = 31;
    pub const TAN: u8 = 32;
    pub const FLOOR: u8 = 33;
    pub const CEIL: u8 = 34;
    pub const ROUND: u8 = 35;
    pub const FABS: u8 = 36;
    pub const SQRT: u8 = 37;
    pub const LOG: u8 = 38;
    pub const EXP: u8 = 39;
    pub const EXP2: u8 = 40;
    pub const ASIN: u8 = 41;
    pub const ACOS: u8 = 42;
    pub const ATAN: u8 = 43;
    pub const SINH: u8 = 44;
    pub const COSH: u8 = 45;
    pub const TANH: u8 = 46;
    pub const LOG10: u8 = 47;
    pub const LOG2: u8 = 48;
    pub const TRUNC: u8 = 49;
    pub const RINT: u8 = 50;
    pub const CBRT: u8 = 51;
    pub const FMAX: u8 = 52;
    pub const FMIN: u8 = 53;
    pub const FDIM: u8 = 54;
    pub const COPYSIGN: u8 = 55;
    pub const POW: u8 = 56;
    pub const FMOD: u8 = 57;
    pub const HYPOT: u8 = 58;
    pub const ATAN2: u8 = 59;
    pub const LDEXP: u8 = 60;
    pub const LROUND: u8 = 61;
    pub const LLROUND: u8 = 62;
    pub const MODF: u8 = 63;
    // Integers.
    pub const ABS: u8 = 70;
    pub const LLABS: u8 = 71;
    pub const DIV: u8 = 72;
    // The compiler's helpers the C++ loop's table did not have.
    pub const FIX_DF_DI: u8 = 80;
    pub const FIX_SF_DI: u8 = 81;
    pub const FIX_UNS_SF_DI: u8 = 82;
    pub const FLOAT_DI_SF: u8 = 83;
    pub const FLOAT_UNDI_SF: u8 = 84;
    pub const CMP_DI2: u8 = 85;
    pub const UCMP_DI2: u8 = 86;
    pub const DIVMOD_SI4: u8 = 87;
    pub const UDIVMOD_SI4: u8 = 88;
    // libm the generated bridges answered under the host's FPCR, until the device's answers said
    // otherwise of each (`imports::libm`): singles, then doubles, then the two that write.
    pub const CBRTF: u8 = 89;
    pub const TANHF: u8 = 90;
    pub const COSHF: u8 = 91;
    pub const LRINT: u8 = 92;
    pub const LLRINT: u8 = 93;
    pub const ERF: u8 = 94;
    pub const LOG1P: u8 = 95;
    pub const LGAMMA: u8 = 96;
    pub const TGAMMA: u8 = 97;
    pub const FREXPF: u8 = 98;
    pub const FREXP: u8 = 99;
    // OSAtomic, on a word, a byte and a doubleword of the guest's.
    pub const ADD32: u8 = 100;
    pub const INC32: u8 = 101;
    pub const DEC32: u8 = 102;
    pub const OR32: u8 = 103;
    pub const AND32: u8 = 104;
    pub const XOR32: u8 = 105;
    pub const OR32_ORIG: u8 = 106;
    pub const AND32_ORIG: u8 = 107;
    pub const XOR32_ORIG: u8 = 108;
    pub const CAS32: u8 = 109;
    pub const TEST_AND_SET: u8 = 110;
    pub const TEST_AND_CLEAR: u8 = 111;
    pub const MEMORY_BARRIER: u8 = 112;
    pub const ADD64: u8 = 113;
    pub const INC64: u8 = 114;
    pub const DEC64: u8 = 115;
    pub const CAS64: u8 = 116;
    // A Barrier form is its plain form's kind and this: 170 to 186. See `answer`.
    pub const BARRIER: u8 = 70;
    pub const FIRST_BARRIER: u8 = ADD32 + BARRIER;
    pub const LAST_BARRIER: u8 = CAS64 + BARRIER;
    // The C strings and memory.
    pub const STRCPY: u8 = 130;
    pub const STRNCPY: u8 = 131;
    pub const STRCAT: u8 = 132;
    pub const STRNCAT: u8 = 133;
    pub const STRCHR: u8 = 134;
    pub const STRRCHR: u8 = 135;
    pub const STRSTR: u8 = 136;
    pub const STRCASECMP: u8 = 137;
    pub const STRNCASECMP: u8 = 138;
    pub const MEMCHR: u8 = 139;
    pub const MEMSET_PATTERN4: u8 = 140;
    pub const MEMSET_PATTERN8: u8 = 141;
    pub const MEMSET_PATTERN16: u8 = 142;
    // libstdc++'s std::string, against another and against a C string.
    pub const SS_COMPARE_SS: u8 = 150;
    pub const SS_COMPARE_CS: u8 = 151;
    // The host's clock.
    pub const GETTIMEOFDAY: u8 = 160;
}

/// Every name this side answers, and its kind: the one table of them. `LibcBridge` sends a name it
/// finds here to [`answer`] and has no arm of its own for it.
pub const NAMES: &[(&str, u8)] = &[
    ("_sinf", kind::SINF),
    ("_cosf", kind::COSF),
    ("_tanf", kind::TANF),
    ("_asinf", kind::ASINF),
    ("_acosf", kind::ACOSF),
    ("_atanf", kind::ATANF),
    ("_expf", kind::EXPF),
    ("_exp2f", kind::EXP2F),
    ("_logf", kind::LOGF),
    ("_log2f", kind::LOG2F),
    ("_sqrtf", kind::SQRTF),
    ("_fabsf", kind::FABSF),
    ("_floorf", kind::FLOORF),
    ("_ceilf", kind::CEILF),
    ("_roundf", kind::ROUNDF),
    ("_truncf", kind::TRUNCF),
    ("_log10f", kind::LOG10F),
    ("_fmaxf", kind::FMAXF),
    ("_fminf", kind::FMINF),
    ("_fmodf", kind::FMODF),
    ("_hypotf", kind::HYPOTF),
    ("_atan2f", kind::ATAN2F),
    ("_powf", kind::POWF),
    ("_lroundf", kind::LROUNDF),
    ("_llroundf", kind::LLROUNDF),
    ("_modff", kind::MODFF),
    ("_cbrtf", kind::CBRTF),
    ("_tanhf", kind::TANHF),
    ("_coshf", kind::COSHF),
    ("_frexpf", kind::FREXPF),
    ("_sin", kind::SIN),
    ("_cos", kind::COS),
    ("_tan", kind::TAN),
    ("_floor", kind::FLOOR),
    ("_ceil", kind::CEIL),
    ("_round", kind::ROUND),
    ("_fabs", kind::FABS),
    ("_sqrt", kind::SQRT),
    ("_log", kind::LOG),
    ("_exp", kind::EXP),
    ("_exp2", kind::EXP2),
    ("_asin", kind::ASIN),
    ("_acos", kind::ACOS),
    ("_atan", kind::ATAN),
    ("_sinh", kind::SINH),
    ("_cosh", kind::COSH),
    ("_tanh", kind::TANH),
    ("_log10", kind::LOG10),
    ("_log2", kind::LOG2),
    ("_trunc", kind::TRUNC),
    ("_rint", kind::RINT),
    // The device's nearbyint is its rint, the inexact flag and all.
    ("_nearbyint", kind::RINT),
    ("_cbrt", kind::CBRT),
    ("_fmax", kind::FMAX),
    ("_fmin", kind::FMIN),
    ("_fdim", kind::FDIM),
    ("_copysign", kind::COPYSIGN),
    ("_pow", kind::POW),
    ("_fmod", kind::FMOD),
    ("_hypot", kind::HYPOT),
    ("_atan2", kind::ATAN2),
    ("_ldexp", kind::LDEXP),
    ("_lround", kind::LROUND),
    ("_llround", kind::LLROUND),
    ("_modf", kind::MODF),
    ("_frexp", kind::FREXP),
    ("_lrint", kind::LRINT),
    ("_llrint", kind::LLRINT),
    ("_erf", kind::ERF),
    ("_log1p", kind::LOG1P),
    ("_lgamma", kind::LGAMMA),
    ("_tgamma", kind::TGAMMA),
    ("_abs", kind::ABS),
    ("_labs", kind::ABS),
    ("_llabs", kind::LLABS),
    ("_imaxabs", kind::LLABS),
    ("_div", kind::DIV),
    ("_ldiv", kind::DIV),
    ("___fixdfdi", kind::FIX_DF_DI),
    ("___fixsfdi", kind::FIX_SF_DI),
    ("___fixunssfdi", kind::FIX_UNS_SF_DI),
    ("___floatdisf", kind::FLOAT_DI_SF),
    ("___floatundisf", kind::FLOAT_UNDI_SF),
    ("___cmpdi2", kind::CMP_DI2),
    ("___ucmpdi2", kind::UCMP_DI2),
    ("___divmodsi4", kind::DIVMOD_SI4),
    ("___udivmodsi4", kind::UDIVMOD_SI4),
    ("_OSAtomicAdd32", kind::ADD32),
    ("_OSAtomicAdd32Barrier", kind::ADD32 + kind::BARRIER),
    ("_OSAtomicIncrement32", kind::INC32),
    ("_OSAtomicIncrement32Barrier", kind::INC32 + kind::BARRIER),
    ("_OSAtomicDecrement32", kind::DEC32),
    ("_OSAtomicDecrement32Barrier", kind::DEC32 + kind::BARRIER),
    ("_OSAtomicOr32", kind::OR32),
    ("_OSAtomicOr32Barrier", kind::OR32 + kind::BARRIER),
    ("_OSAtomicAnd32", kind::AND32),
    ("_OSAtomicAnd32Barrier", kind::AND32 + kind::BARRIER),
    ("_OSAtomicXor32", kind::XOR32),
    ("_OSAtomicXor32Barrier", kind::XOR32 + kind::BARRIER),
    ("_OSAtomicOr32Orig", kind::OR32_ORIG),
    ("_OSAtomicOr32OrigBarrier", kind::OR32_ORIG + kind::BARRIER),
    ("_OSAtomicAnd32Orig", kind::AND32_ORIG),
    ("_OSAtomicAnd32OrigBarrier", kind::AND32_ORIG + kind::BARRIER),
    ("_OSAtomicXor32Orig", kind::XOR32_ORIG),
    ("_OSAtomicXor32OrigBarrier", kind::XOR32_ORIG + kind::BARRIER),
    ("_OSAtomicCompareAndSwap32", kind::CAS32),
    ("_OSAtomicCompareAndSwap32Barrier", kind::CAS32 + kind::BARRIER),
    ("_OSAtomicCompareAndSwapInt", kind::CAS32),
    ("_OSAtomicCompareAndSwapIntBarrier", kind::CAS32 + kind::BARRIER),
    ("_OSAtomicCompareAndSwapLong", kind::CAS32),
    ("_OSAtomicCompareAndSwapLongBarrier", kind::CAS32 + kind::BARRIER),
    ("_OSAtomicCompareAndSwapPtr", kind::CAS32),
    ("_OSAtomicCompareAndSwapPtrBarrier", kind::CAS32 + kind::BARRIER),
    ("_OSAtomicTestAndSet", kind::TEST_AND_SET),
    ("_OSAtomicTestAndSetBarrier", kind::TEST_AND_SET + kind::BARRIER),
    ("_OSAtomicTestAndClear", kind::TEST_AND_CLEAR),
    ("_OSAtomicTestAndClearBarrier", kind::TEST_AND_CLEAR + kind::BARRIER),
    ("_OSMemoryBarrier", kind::MEMORY_BARRIER),
    ("_OSAtomicAdd64", kind::ADD64),
    ("_OSAtomicAdd64Barrier", kind::ADD64 + kind::BARRIER),
    ("_OSAtomicIncrement64", kind::INC64),
    ("_OSAtomicIncrement64Barrier", kind::INC64 + kind::BARRIER),
    ("_OSAtomicDecrement64", kind::DEC64),
    ("_OSAtomicDecrement64Barrier", kind::DEC64 + kind::BARRIER),
    ("_OSAtomicCompareAndSwap64", kind::CAS64),
    ("_OSAtomicCompareAndSwap64Barrier", kind::CAS64 + kind::BARRIER),
    ("_strcpy", kind::STRCPY),
    ("___strcpy_chk", kind::STRCPY),
    ("_strncpy", kind::STRNCPY),
    ("___strncpy_chk", kind::STRNCPY),
    ("_strcat", kind::STRCAT),
    ("___strcat_chk", kind::STRCAT),
    ("_strncat", kind::STRNCAT),
    ("___strncat_chk", kind::STRNCAT),
    ("_strchr", kind::STRCHR),
    ("_strrchr", kind::STRRCHR),
    ("_strstr", kind::STRSTR),
    ("_strcasecmp", kind::STRCASECMP),
    ("_strncasecmp", kind::STRNCASECMP),
    ("_memchr", kind::MEMCHR),
    ("_memset_pattern4", kind::MEMSET_PATTERN4),
    ("_memset_pattern8", kind::MEMSET_PATTERN8),
    ("_memset_pattern16", kind::MEMSET_PATTERN16),
    ("__ZNKSs7compareERKSs", kind::SS_COMPARE_SS),
    ("__ZNKSs7compareEPKc", kind::SS_COMPARE_CS),
    ("_gettimeofday", kind::GETTIMEOFDAY),
];

/// The import `name` -- the symbol as the image spells it, underscore and all -- as the table has
/// it, and its kind; none for a name this side does not answer.
pub fn find(name: &[u8]) -> Option<(&'static str, u8)> {
    NAMES.iter().find(|(n, _)| n.as_bytes() == name).copied()
}

/// The kind of the import `name`, or [`kind::NONE`].
pub fn kind_of(name: &[u8]) -> u8 {
    find(name).map_or(kind::NONE, |(_, k)| k)
}

/// Whether an import of `kind` writes guest memory, and so is the bridge's to answer while a memory
/// watch is armed.
const fn writes(kind: u8) -> bool {
    matches!(
        kind,
        kind::MODF
            | kind::MODFF
            | kind::FREXP
            | kind::FREXPF
            | kind::DIV
            | kind::DIVMOD_SI4
            | kind::UDIVMOD_SI4
            | kind::ADD32..=kind::TEST_AND_CLEAR
            | kind::ADD64..=kind::CAS64
            | kind::STRCPY..=kind::STRNCAT
            | kind::MEMSET_PATTERN4..=kind::MEMSET_PATTERN16
            | kind::GETTIMEOFDAY
    )
}

#[repr(C)]
struct Timeval {
    sec: i64,
    usec: i32,
}

// The host's own libm and libc, by name: the functions the bridge's arms called, and the C
// library's `tolower`, which its `strcasecmp` lowered each byte by.
unsafe extern "C" {
    fn sinf(x: f32) -> f32;
    fn cosf(x: f32) -> f32;
    fn tanf(x: f32) -> f32;
    fn asinf(x: f32) -> f32;
    fn acosf(x: f32) -> f32;
    fn atanf(x: f32) -> f32;
    fn expf(x: f32) -> f32;
    fn exp2f(x: f32) -> f32;
    fn logf(x: f32) -> f32;
    fn log2f(x: f32) -> f32;
    fn sqrtf(x: f32) -> f32;
    fn fabsf(x: f32) -> f32;
    fn floorf(x: f32) -> f32;
    fn ceilf(x: f32) -> f32;
    fn roundf(x: f32) -> f32;
    fn truncf(x: f32) -> f32;
    fn log10f(x: f32) -> f32;
    fn fmaxf(x: f32, y: f32) -> f32;
    fn fminf(x: f32, y: f32) -> f32;
    fn fmodf(x: f32, y: f32) -> f32;
    fn hypotf(x: f32, y: f32) -> f32;
    fn atan2f(y: f32, x: f32) -> f32;
    fn powf(x: f32, y: f32) -> f32;
    fn modff(x: f32, whole: *mut f32) -> f32;
    fn cbrtf(x: f32) -> f32;
    fn tanhf(x: f32) -> f32;
    fn coshf(x: f32) -> f32;
    fn frexpf(x: f32, exponent: *mut c_int) -> f32;
    fn sin(x: f64) -> f64;
    fn cos(x: f64) -> f64;
    fn tan(x: f64) -> f64;
    fn floor(x: f64) -> f64;
    fn ceil(x: f64) -> f64;
    fn round(x: f64) -> f64;
    fn fabs(x: f64) -> f64;
    fn sqrt(x: f64) -> f64;
    fn log(x: f64) -> f64;
    fn exp(x: f64) -> f64;
    fn exp2(x: f64) -> f64;
    fn asin(x: f64) -> f64;
    fn acos(x: f64) -> f64;
    fn sinh(x: f64) -> f64;
    fn cosh(x: f64) -> f64;
    fn tanh(x: f64) -> f64;
    fn log10(x: f64) -> f64;
    fn log2(x: f64) -> f64;
    fn trunc(x: f64) -> f64;
    fn rint(x: f64) -> f64;
    fn cbrt(x: f64) -> f64;
    fn fmax(x: f64, y: f64) -> f64;
    fn fmin(x: f64, y: f64) -> f64;
    fn fdim(x: f64, y: f64) -> f64;
    fn copysign(x: f64, y: f64) -> f64;
    fn pow(x: f64, y: f64) -> f64;
    fn fmod(x: f64, y: f64) -> f64;
    fn hypot(x: f64, y: f64) -> f64;
    fn atan2(y: f64, x: f64) -> f64;
    fn modf(x: f64, whole: *mut f64) -> f64;
    fn frexp(x: f64, exponent: *mut c_int) -> f64;
    fn erf(x: f64) -> f64;
    fn log1p(x: f64) -> f64;
    fn lgamma(x: f64) -> f64;
    fn tgamma(x: f64) -> f64;

    fn tolower(c: c_int) -> c_int;
    fn gettimeofday(tv: *mut Timeval, tz: *mut c_void) -> c_int;
}

/// Who asks: the loop, which declines what the bridge must answer -- a refusal, a write under a
/// memory watch, a doubleword cell an exclusive access cannot reach -- or the bridge, which answers
/// or refuses everything.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Asker {
    Loop,
    Bridge,
}

/// What an answer is made over: the guest's window and the C++'s question of it, the process's
/// memory watch and its report, and the caller's return address, which a refusal names.
pub struct Env {
    pub base: *mut u8,
    pub memory: *const c_void,
    pub region_end: RegionEnd,
    pub watch_lo: *const u32,
    pub watch_hi: *const u32,
    pub stored: Option<unsafe extern "C" fn(addr: u32, size: u32, value: u64)>,
}

/// Why the bridge refused a call, in the words its `bail` and `bailStr` used.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Refusal {
    /// `what: ADDR + LEN is not mapped guest memory (called from LR)`.
    Unmapped { what: &'static str, addr: u32, len: u64 },
    /// `what: destination DST has no room`.
    NoRoom { what: &'static str, dst: u32 },
    /// Said as it is.
    Said(&'static str),
    /// A guest access faulted, at the address the fault handler noted: which the bridge, running
    /// without the handler, would have taken the host down on.
    Faulted { what: &'static str },
}

/// What an import came to.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Answer {
    /// Answered: the registers are the answer, and the caller makes the return.
    Done,
    /// Not answered, and nothing written: the loop's to hand to the bridge.
    Declined,
    /// Refused, with nothing written: the bridge's stop, with these words.
    Refused(Refusal),
}

impl Refusal {
    /// The words, as the C++ wrote them: `%#x` is `0` for nought and `0x...` otherwise.
    pub fn words(&self, lr: u32) -> String {
        fn hex(v: u32) -> String {
            if v == 0 { "0".to_string() } else { format!("{v:#x}") }
        }
        match *self {
            Refusal::Unmapped { what, addr, len } => {
                format!("{what}: {} + {len} is not mapped guest memory (called from {})", hex(addr), hex(lr & !1))
            }
            Refusal::NoRoom { what, dst } => format!("{what}: destination {} has no room", hex(dst)),
            Refusal::Said(words) => words.to_string(),
            Refusal::Faulted { what } => format!("{what}: a guest access faulted (called from {})", hex(lr & !1)),
        }
    }
}

impl Env {
    /// `GuestMemory::regionEnd`.
    fn region_end(&self, addr: u32) -> u32 {
        // SAFETY: the C++'s question of its own memory, which it handed over with the function.
        self.region_end.map_or(addr, |f| unsafe { f(self.memory, addr) })
    }

    /// The bridge's `range`: whether `[g, g + len)` is in the window and in one run of regions.
    fn range(&self, g: u32, len: u64) -> bool {
        if len == 0 {
            return true;
        }
        let end = u64::from(g).wrapping_add(len);
        end <= SPACE && u64::from(self.region_end(g)) >= end
    }

    /// The bridge's `room`: how many bytes from `g` to the end of its run.
    fn room(&self, g: u32) -> u32 {
        let end = self.region_end(g);
        if end > g { end.wrapping_sub(g) } else { 0 }
    }

    /// Whether the memory watch is armed at all.
    fn watching(&self) -> bool {
        // SAFETY: the process's watch bounds, alive for the process; a racing write is a word.
        !self.watch_hi.is_null() && unsafe { self.watch_hi.read_volatile() } != 0
    }

    /// A store of `size` bytes at `addr` told to the watch, as `GuestMemory::write` tells one.
    fn report(&self, addr: u32, size: u32, value: u64) {
        if self.watch_lo.is_null() || self.watch_hi.is_null() {
            return;
        }
        // SAFETY: as `watching`.
        let (lo, hi) = unsafe { (self.watch_lo.read_volatile(), self.watch_hi.read_volatile()) };
        if addr >= lo
            && addr < hi
            && let Some(stored) = self.stored
        {
            // SAFETY: the host's report, which takes no state.
            unsafe { stored(addr, size, value) };
        }
    }

    /// A word written as `GuestMemory::write` writes one: told to the watch, then stored.
    ///
    /// # Safety
    ///
    /// `base` is a guest window's base and the fault handler knows the listed accesses.
    unsafe fn write32(&self, addr: u32, v: u32) -> Result<(), Fault> {
        self.report(addr, 4, u64::from(v));
        // SAFETY: by the contract above.
        unsafe { memory::st32(self.base, addr, v) }
    }
}

/// A guest string as the bridge's `gview` reads one: where it starts, and how many bytes come
/// before its terminator. Null, unmapped or the empty string: none. With no terminator inside its
/// region and the cap: as many as there are to the region's end or the cap, past which it reads as
/// ended -- what the C++'s copy of such a string, with a terminator of its own, held.
///
/// Nothing of it is copied and nothing is held. Each byte is read where it lies, when it is wanted,
/// by a listed access ([`memory`]), and every write the string answers make is one too. So a page
/// that will not be read, or written, is a [`Fault`] that comes back by an ordinary return through
/// every frame, and a refusal, whichever path asked: the loop's, which runs with the C++'s pad
/// armed, so that a fault anywhere else would jump to the pad over these frames and stop the guest
/// with a memory fault; and the bridge's, which runs without it, so that a fault anywhere else
/// would take the host down. And it is why no frame an answer makes holds anything with a
/// destructor (the copy an unended string was read into, `malloc`ed and freed on drop, was one):
/// a jump to the pad -- which only a fault outside the listed accesses, a fault of this side's own
/// and not the guest's, still makes -- runs no destructor, and a frame with one that it jumps over
/// is undefined.
#[derive(Clone, Copy)]
struct Str {
    at: u32,
    len: u32,
}

impl Str {
    /// The string at `g`.
    ///
    /// # Safety
    ///
    /// `env.base` is a guest window's base, and the process's fault handler knows the listed
    /// accesses.
    unsafe fn of(env: &Env, g: u32) -> Result<Str, Fault> {
        let end = if g == 0 { 0 } else { env.region_end(g) };
        if end <= g {
            return Ok(Str { at: g, len: 0 });
        }
        let cap = end.wrapping_sub(g).min(STRING_CAP);
        // SAFETY: by the contract above.
        let ends = unsafe { find_byte(env.base, g, cap, 0) }?;
        Ok(Str { at: g, len: ends.map_or(cap, |at| at.wrapping_sub(g)) })
    }

    /// Byte `i`, and nought from the terminator on.
    ///
    /// # Safety
    ///
    /// As [`Str::of`].
    unsafe fn byte(self, base: *mut u8, i: u32) -> Result<u8, Fault> {
        if i >= self.len {
            return Ok(0);
        }
        // SAFETY: by the contract above.
        unsafe { memory::ld8(base, self.at.wrapping_add(i)) }
    }
}

/// The first address in `[p, p + n)` that holds `c`: a byte at a time to an eight-aligned address,
/// then eight at a time while a whole aligned doubleword is inside the run -- one never crosses a
/// page, so none is read that a byte at a time would not have reached -- and a byte at a time from
/// the doubleword that holds it, or to the end.
///
/// # Safety
///
/// `base` is a guest window's base, and the process's fault handler knows the listed accesses.
unsafe fn find_byte(base: *mut u8, p: u32, n: u32, c: u8) -> Result<Option<u32>, Fault> {
    const ONES: u64 = 0x0101_0101_0101_0101;
    let end = u64::from(p).wrapping_add(u64::from(n));
    let mut at = u64::from(p);
    while at < end && at & 7 != 0 {
        // SAFETY: by the contract above.
        if unsafe { memory::ld8(base, at as u32) }? == c {
            return Ok(Some(at as u32));
        }
        at = at.wrapping_add(1);
    }
    let all = ONES.wrapping_mul(u64::from(c));
    while at.wrapping_add(8) <= end {
        // SAFETY: as above.
        let w = unsafe { memory::ld64(base, at as u32) }? ^ all;
        // Some byte of `w` is nought: `c` is in the doubleword.
        if w.wrapping_sub(ONES) & !w & (ONES << 7) != 0 {
            break;
        }
        at = at.wrapping_add(8);
    }
    while at < end {
        // SAFETY: as above.
        if unsafe { memory::ld8(base, at as u32) }? == c {
            return Ok(Some(at as u32));
        }
        at = at.wrapping_add(1);
    }
    Ok(None)
}

/// `n` bytes from `src` to `dst` as `memmove` moves them, the two runs overlapping or not: eight at
/// a time and then one at a time, forwards where the destination is below the source and backwards
/// where it is above, so that no byte is written before it has been read. A fault partway leaves
/// what was moved moved.
///
/// # Safety
///
/// As [`find_byte`].
unsafe fn move_bytes(base: *mut u8, dst: u32, src: u32, n: u32) -> Result<(), Fault> {
    let (d, s, n) = (u64::from(dst), u64::from(src), u64::from(n));
    if n == 0 || d == s {
        return Ok(());
    }
    // SAFETY: by the contract above, for every access below.
    unsafe {
        if d < s || d >= s.wrapping_add(n) {
            let mut i = 0u64;
            while i.wrapping_add(8) <= n {
                let w = memory::ld64(base, s.wrapping_add(i) as u32)?;
                memory::st64(base, d.wrapping_add(i) as u32, w)?;
                i = i.wrapping_add(8);
            }
            while i < n {
                let b = memory::ld8(base, s.wrapping_add(i) as u32)?;
                memory::st8(base, d.wrapping_add(i) as u32, b)?;
                i = i.wrapping_add(1);
            }
        } else {
            let mut i = n;
            while i >= 8 {
                i = i.wrapping_sub(8);
                let w = memory::ld64(base, s.wrapping_add(i) as u32)?;
                memory::st64(base, d.wrapping_add(i) as u32, w)?;
            }
            while i > 0 {
                i = i.wrapping_sub(1);
                let b = memory::ld8(base, s.wrapping_add(i) as u32)?;
                memory::st8(base, d.wrapping_add(i) as u32, b)?;
            }
        }
    }
    Ok(())
}

/// `n` bytes from `dst` written with the first `width` bytes of `pattern` over and over, the
/// pattern's first byte at `dst`: eight at a time and then one at a time. A width is four, eight or
/// sixteen, so the doubleword at an offset that is a multiple of eight is one of two. A fault
/// partway leaves what was written written.
///
/// # Safety
///
/// As [`find_byte`].
unsafe fn fill(base: *mut u8, dst: u32, n: u32, pattern: &[u8; 16], width: u32) -> Result<(), Fault> {
    let byte = |i: u64| -> u8 {
        let k = i.checked_rem(u64::from(width)).unwrap_or(0);
        pattern.get(k as usize).copied().unwrap_or(0)
    };
    let word = |from: u64| -> u64 {
        let mut w = [0u8; 8];
        let mut k = 0u64;
        for slot in &mut w {
            *slot = byte(from.wrapping_add(k));
            k = k.wrapping_add(1);
        }
        u64::from_le_bytes(w)
    };
    let words = [word(0), word(8)];
    let (d, n) = (u64::from(dst), u64::from(n));
    let mut i = 0u64;
    // SAFETY: by the contract above, for every access below.
    unsafe {
        while i.wrapping_add(8) <= n {
            let w = words.get(((i >> 3) & 1) as usize).copied().unwrap_or(0);
            memory::st64(base, d.wrapping_add(i) as u32, w)?;
            i = i.wrapping_add(8);
        }
        while i < n {
            memory::st8(base, d.wrapping_add(i) as u32, byte(i))?;
            i = i.wrapping_add(1);
        }
    }
    Ok(())
}

/// `memcmp` of `n` bytes at `x` and at `y`: the difference of the first two bytes that differ, as
/// unsigned bytes, or nought. Eight at a time where the two doublewords are the same, and then a
/// byte at a time.
///
/// # Safety
///
/// As [`find_byte`].
unsafe fn order(base: *mut u8, x: u32, y: u32, n: u32) -> Result<i32, Fault> {
    let (x, y, n) = (u64::from(x), u64::from(y), u64::from(n));
    let mut i = 0u64;
    // SAFETY: by the contract above, for every access below.
    unsafe {
        while i.wrapping_add(8) <= n
            && memory::ld64(base, x.wrapping_add(i) as u32)? == memory::ld64(base, y.wrapping_add(i) as u32)?
        {
            i = i.wrapping_add(8);
        }
        while i < n {
            let a = memory::ld8(base, x.wrapping_add(i) as u32)?;
            let b = memory::ld8(base, y.wrapping_add(i) as u32)?;
            if a != b {
                return Ok(i32::from(a).wrapping_sub(i32::from(b)));
            }
            i = i.wrapping_add(1);
        }
    }
    Ok(0)
}

/// `strcasecmp`, and `strncasecmp` with a bound: each byte lowered by the host's own `tolower`, so
/// that the locale it answers in is the one the C library's did, and the difference of the first two
/// lowered bytes that differ.
///
/// # Safety
///
/// As [`Str::of`].
unsafe fn order_folded(base: *mut u8, x: Str, y: Str, bound: Option<u32>) -> Result<i32, Fault> {
    let mut i = 0u32;
    loop {
        if bound.is_some_and(|n| i >= n) {
            return Ok(0);
        }
        // SAFETY: by the contract above, and the host's `tolower`, which reads its argument and the
        // locale.
        let (a, b) = unsafe { (x.byte(base, i)?, y.byte(base, i)?) };
        // SAFETY: as above.
        let (la, lb) = unsafe { (tolower(c_int::from(a)), tolower(c_int::from(b))) };
        if la != lb {
            return Ok(la.wrapping_sub(lb));
        }
        if a == 0 {
            return Ok(0);
        }
        i = i.wrapping_add(1);
    }
}

/// The first place `needle` is in `hay`, as `strstr` finds it: `hay` itself for an empty needle.
///
/// # Safety
///
/// As [`Str::of`].
unsafe fn search(base: *mut u8, hay: Str, needle: Str) -> Result<Option<u32>, Fault> {
    if needle.len == 0 {
        return Ok(Some(hay.at));
    }
    if needle.len > hay.len {
        return Ok(None);
    }
    // SAFETY: by the contract above.
    let first = unsafe { needle.byte(base, 0) }?;
    let last = hay.at.wrapping_add(hay.len.wrapping_sub(needle.len));
    let mut from = hay.at;
    while from <= last {
        // SAFETY: as above; inside the hay.
        let Some(at) = unsafe { find_byte(base, from, last.wrapping_sub(from).wrapping_add(1), first) }? else {
            return Ok(None);
        };
        // SAFETY: as above; both runs are inside their strings.
        if unsafe { order(base, at.wrapping_add(1), needle.at.wrapping_add(1), needle.len.wrapping_sub(1)) }? == 0 {
            return Ok(Some(at));
        }
        if at == last {
            return Ok(None);
        }
        from = at.wrapping_add(1);
    }
    Ok(None)
}

/// A single argument: register `k`.
fn f32_at(cpu: &Cpu, k: usize) -> f32 {
    f32::from_bits(cpu.r.get(k).copied().unwrap_or(0))
}

/// A pair of registers from `k`, low word first: a double or a 64-bit integer.
fn u64_at(cpu: &Cpu, k: usize) -> u64 {
    let lo = cpu.r.get(k).copied().unwrap_or(0);
    let hi = cpu.r.get(k.wrapping_add(1)).copied().unwrap_or(0);
    u64::from(lo) | (u64::from(hi) << 32)
}

fn f64_at(cpu: &Cpu, k: usize) -> f64 {
    f64::from_bits(u64_at(cpu, k))
}

/// `ret64` and `retd`: r0 and r1.
fn put64(cpu: &mut Cpu, v: u64) {
    cpu.r[0] = v as u32;
    cpu.r[1] = (v >> 32) as u32;
}

fn putd(cpu: &mut Cpu, v: f64) {
    put64(cpu, v.to_bits());
}

/// `retf`: r0 alone.
fn putf(cpu: &mut Cpu, v: f32) {
    cpu.r[0] = v.to_bits();
}

/// `lround` and its kin as the C++ answered them: FCVTAS, to the nearest with a half away from
/// nought, saturated, and a NaN nought -- which is `round` and Rust's saturating conversion. A single
/// widens to a double exactly, and rounds the same.
fn round_away(v: f64) -> i64 {
    v.round() as i64
}

/// A double to a signed 64-bit integer as iOS's `___fixdfdi` and `___fixsfdi` answer one: the
/// magnitude converted unsigned and the sign put back, in two's complement. compiler-rt's for a
/// target with a floating-point unit is `a < 0 ? -__fixunsdfdi(-a) : __fixunsdfdi(a)`, and the
/// unsigned half is two VCVTs of the high and low words, each of which saturates -- so a NaN is
/// nought, a magnitude of 2^64 or more is all ones, and nothing saturates at the signed range's
/// ends: 2^63 is 0x8000000000000000, +inf is -1 and -inf is 1 (an iPhone 5 on iOS 9.0.2,
/// `tools/devprobe/cases/libc_helpers.m`, `libc.helper.convert.*`). A single widens to a double
/// exactly, and the float helper converts the double.
fn to_i64(v: f64) -> i64 {
    // Rust's `as u64` saturates as the two VCVTs do: a NaN and anything not above nought is nought,
    // and 2^64 or more is all ones.
    if v < 0.0 { (-v as u64).wrapping_neg() as i64 } else { v as u64 as i64 }
}

/// Answers import `kind` against `cpu`, over `env`: its arguments where the ABI puts them, its answer
/// in the registers the bridge's arm wrote, and nothing done about the return. `name` is the
/// import's own spelling, which a refusal names where the bridge's did.
///
/// # Safety
///
/// `env.base` is a guest window's base, the process's fault handler knows the listed accesses
/// (`memory`), and what `env.region_end` says is mapped is mapped.
pub unsafe fn answer(kind: u8, name: &'static str, cpu: &mut Cpu, env: &Env, asker: Asker) -> Answer {
    // A Barrier form: its plain form's answer between two full fences, which is what Apple's
    // Barrier forms are -- a `dmb ish` before the exclusive pair and one after it -- and what the
    // name promises the caller. The exclusive pair alone (LDAXR/STLXR) is acquire and release on the
    // word it changes, and lets a store made before it pass a load made after it: a flag raised with
    // OSAtomicIncrement32Barrier and the other side's flag read with a plain load, Dekker's way, on
    // two guest threads -- each on a host thread of its own, at once -- could then both read
    // nought. `fence(SeqCst)` is `dmb ish`. The plain forms promise no order at all, and keep the
    // acquire and release the pair gives them; OSMemoryBarrier is a fence alone.
    if (kind::FIRST_BARRIER..=kind::LAST_BARRIER).contains(&kind) {
        fence(Ordering::SeqCst);
        // SAFETY: by the contract above, handed on.
        let answered = unsafe { answer(kind.wrapping_sub(kind::BARRIER), name, cpu, env, asker) };
        fence(Ordering::SeqCst);
        return answered;
    }
    if asker == Asker::Loop && writes(kind) && env.watching() {
        return Answer::Declined;
    }
    // libm and libgcc's float helpers answer under the caller's FPSCR, as the device's did: the
    // guest's mode into the host's FPCR, where a run has not put it in yet (`fp_mode::live`).
    // Whatever is not known to be integers alone does. The mark is asked first: it is one bit,
    // and clear for every import of a run after the first that made a float.
    if crate::fp_mode::pending(cpu.fpscr) && !integers_alone(kind) {
        crate::fp_mode::live(&mut cpu.fpscr);
    }
    // SAFETY: by the contract above, handed on.
    let answered = unsafe { answer_unchecked(kind, name, cpu, env, asker) };
    match answered {
        Answer::Refused(_) if asker == Asker::Loop => Answer::Declined,
        Answer::Refused(refusal) => Answer::Refused(refusal),
        Answer::Done => Answer::Done,
        Answer::Declined => Answer::Declined,
    }
}

/// Whether an import's answer is made with no float instruction of the host's: the integer
/// helpers, OSAtomic, the C strings and memory, `std::string`'s compares and the clock. libm
/// and the helpers that convert between a float and a doubleword are not, nor is a kind this
/// does not name. A bit a kind, in four words made where this is compiled: the question is
/// asked of every import a run answers before its first float.
#[inline(always)]
fn integers_alone(kind: u8) -> bool {
    const fn named(kind: u8) -> bool {
        matches!(
            kind,
            kind::ABS..=kind::DIV
                | kind::CMP_DI2..=kind::UDIVMOD_SI4
                | kind::ADD32..=kind::CAS64
                | kind::STRCPY..=kind::MEMSET_PATTERN16
                | kind::SS_COMPARE_SS
                | kind::SS_COMPARE_CS
                | kind::GETTIMEOFDAY
        )
    }
    // The sixty-four kinds from `first`, a bit each.
    const fn quarter(first: u8) -> u64 {
        let mut bits = 0u64;
        let mut i = 0u8;
        while i < 64 {
            if named(first.wrapping_add(i)) {
                bits |= 1u64.wrapping_shl(i as u32);
            }
            i = i.wrapping_add(1);
        }
        bits
    }
    const QUARTERS: (u64, u64, u64, u64) = (quarter(0), quarter(64), quarter(128), quarter(192));
    let bits = match kind >> 6 {
        0 => QUARTERS.0,
        1 => QUARTERS.1,
        2 => QUARTERS.2,
        _ => QUARTERS.3,
    };
    bits.wrapping_shr(u32::from(kind & 63)) & 1 != 0
}

/// [`answer`], with nothing asked first.
///
/// # Safety
///
/// As [`answer`].
#[allow(clippy::too_many_lines)]
unsafe fn answer_unchecked(kind: u8, name: &'static str, cpu: &mut Cpu, env: &Env, asker: Asker) -> Answer {
    let r0 = cpu.r[0];
    let r1 = cpu.r[1];
    let r2 = cpu.r[2];
    // SAFETY: the host's libm, which reads its arguments and nothing else.
    unsafe {
        match kind {
            kind::SINF => putf(cpu, sinf(f32_at(cpu, 0))),
            kind::COSF => putf(cpu, cosf(f32_at(cpu, 0))),
            kind::TANF => putf(cpu, tanf(f32_at(cpu, 0))),
            // Where the device's libm answers otherwise: see `imports::libm`.
            kind::ASINF => putf(cpu, libm::asinf(f32_at(cpu, 0), asinf)),
            kind::ACOSF => putf(cpu, libm::acosf(f32_at(cpu, 0), acosf)),
            kind::ATANF => putf(cpu, libm::atanf(f32_at(cpu, 0), atanf)),
            kind::EXPF => putf(cpu, expf(f32_at(cpu, 0))),
            kind::EXP2F => putf(cpu, libm::exp2f(f32_at(cpu, 0), exp2f)),
            kind::LOGF => putf(cpu, logf(libm::flush32(f32_at(cpu, 0)))),
            kind::LOG2F => putf(cpu, log2f(libm::flush32(f32_at(cpu, 0)))),
            kind::SQRTF => putf(cpu, sqrtf(f32_at(cpu, 0))),
            kind::FABSF => putf(cpu, fabsf(f32_at(cpu, 0))),
            kind::FLOORF => putf(cpu, floorf(f32_at(cpu, 0))),
            kind::CEILF => putf(cpu, ceilf(f32_at(cpu, 0))),
            kind::ROUNDF => putf(cpu, roundf(f32_at(cpu, 0))),
            kind::TRUNCF => putf(cpu, truncf(f32_at(cpu, 0))),
            kind::LOG10F => putf(cpu, log10f(libm::flush32(f32_at(cpu, 0)))),
            kind::FMAXF => putf(cpu, fmaxf(f32_at(cpu, 0), f32_at(cpu, 1))),
            kind::FMINF => putf(cpu, fminf(f32_at(cpu, 0), f32_at(cpu, 1))),
            kind::FMODF => putf(cpu, fmodf(f32_at(cpu, 0), f32_at(cpu, 1))),
            kind::HYPOTF => putf(cpu, hypotf(f32_at(cpu, 0), f32_at(cpu, 1))),
            kind::ATAN2F => putf(cpu, libm::atan2f(f32_at(cpu, 0), f32_at(cpu, 1), atan2, atan2f)),
            kind::POWF => {
                let (x, y) = (f32_at(cpu, 0), f32_at(cpu, 1));
                if libm::powf_invalid(x, y) {
                    cpu.r[0] = libm::POWF_INVALID;
                } else {
                    putf(cpu, powf(x, y));
                }
            }
            kind::CBRTF => putf(cpu, cbrtf(libm::flush32(f32_at(cpu, 0)))),
            kind::TANHF => putf(cpu, libm::tanhf(f32_at(cpu, 0), tanhf)),
            kind::COSHF => putf(cpu, libm::coshf(f32_at(cpu, 0), coshf)),
            // `long` is the guest's 32 bits; `long long` its 64. Not libm's: the C++ was compiled to
            // the one instruction (FCVTAS), which rounds half away and saturates, NaN to nought, where
            // the library answers a NaN with the most negative. The record says which.
            kind::LROUNDF => cpu.r[0] = round_away(f64::from(f32_at(cpu, 0))) as u32,
            kind::LLROUNDF => put64(cpu, round_away(f64::from(f32_at(cpu, 0))) as u64),
            kind::SIN => putd(cpu, libm::trigonometric(f64_at(cpu, 0), cpu.fpscr, correctly_rounded::sin, sin)),
            kind::COS => putd(cpu, libm::trigonometric(f64_at(cpu, 0), cpu.fpscr, correctly_rounded::cos, cos)),
            kind::TAN => putd(cpu, libm::trigonometric(f64_at(cpu, 0), cpu.fpscr, correctly_rounded::tan, tan)),
            kind::FLOOR => putd(cpu, floor(f64_at(cpu, 0))),
            kind::CEIL => putd(cpu, ceil(libm::flush64(f64_at(cpu, 0)))),
            kind::ROUND => putd(cpu, round(f64_at(cpu, 0))),
            kind::FABS => putd(cpu, fabs(f64_at(cpu, 0))),
            kind::SQRT => putd(cpu, sqrt(f64_at(cpu, 0))),
            kind::LOG => putd(cpu, log(f64_at(cpu, 0))),
            kind::EXP => putd(cpu, exp(f64_at(cpu, 0))),
            kind::EXP2 => putd(cpu, exp2(f64_at(cpu, 0))),
            kind::ASIN => putd(cpu, asin(f64_at(cpu, 0))),
            kind::ACOS => putd(cpu, acos(f64_at(cpu, 0))),
            kind::ATAN => putd(cpu, libm::atan_rounded(f64_at(cpu, 0), cpu.fpscr)),
            kind::SINH => putd(cpu, sinh(f64_at(cpu, 0))),
            kind::COSH => putd(cpu, cosh(f64_at(cpu, 0))),
            kind::TANH => putd(cpu, tanh(f64_at(cpu, 0))),
            kind::LOG10 => putd(cpu, log10(f64_at(cpu, 0))),
            kind::LOG2 => putd(cpu, log2(f64_at(cpu, 0))),
            kind::TRUNC => putd(cpu, trunc(f64_at(cpu, 0))),
            kind::RINT => putd(cpu, rint(f64_at(cpu, 0))),
            kind::CBRT => putd(cpu, cbrt(f64_at(cpu, 0))),
            kind::FMAX => {
                let (x, y) = (f64_at(cpu, 0), f64_at(cpu, 2));
                putd(cpu, libm::chosen(x, y, false, fmax(x, y)));
            }
            kind::FMIN => {
                let (x, y) = (f64_at(cpu, 0), f64_at(cpu, 2));
                putd(cpu, libm::chosen(x, y, true, fmin(x, y)));
            }
            kind::FDIM => putd(cpu, fdim(f64_at(cpu, 0), f64_at(cpu, 2))),
            kind::COPYSIGN => putd(cpu, copysign(f64_at(cpu, 0), f64_at(cpu, 2))),
            kind::POW => putd(cpu, pow(libm::flush64(f64_at(cpu, 0)), f64_at(cpu, 2))),
            kind::FMOD => {
                let (x, y) = (f64_at(cpu, 0), f64_at(cpu, 2));
                if libm::fmod_invalid(x, y) {
                    put64(cpu, libm::FMOD_INVALID);
                } else {
                    putd(cpu, fmod(x, y));
                }
            }
            kind::HYPOT => putd(cpu, hypot(f64_at(cpu, 0), f64_at(cpu, 2))),
            kind::ATAN2 => putd(cpu, atan2(libm::flush64(f64_at(cpu, 0)), libm::flush64(f64_at(cpu, 2)))),
            kind::LDEXP => putd(cpu, libm::scaled(f64_at(cpu, 0), r2 as i32)),
            // Not FCVTAS to 64 bits cut to the low word, as the C++'s was: see `libm::lround`.
            kind::LROUND => cpu.r[0] = libm::lround(f64_at(cpu, 0)) as u32,
            kind::LLROUND => put64(cpu, round_away(f64_at(cpu, 0)) as u64),
            kind::LRINT => cpu.r[0] = libm::lrint(f64_at(cpu, 0), cpu.fpscr) as u32,
            kind::LLRINT => put64(cpu, libm::llrint(f64_at(cpu, 0), cpu.fpscr) as u64),
            kind::ERF => putd(cpu, erf(f64_at(cpu, 0))),
            kind::LOG1P => putd(cpu, log1p(f64_at(cpu, 0))),
            kind::LGAMMA => {
                let x = f64_at(cpu, 0);
                putd(cpu, if libm::lgamma_minus_zero(x) { f64::NEG_INFINITY } else { lgamma(x) });
            }
            kind::TGAMMA => putd(cpu, tgamma(f64_at(cpu, 0))),
            _ => return answer_memory(kind, name, cpu, env, asker, [r0, r1, r2]),
        }
    }
    Answer::Done
}

/// The rest of [`answer`]: the imports that touch guest memory or answer in integers.
///
/// # Safety
///
/// As [`answer`].
#[allow(clippy::too_many_lines)]
unsafe fn answer_memory(kind: u8, name: &'static str, cpu: &mut Cpu, env: &Env, asker: Asker, a: [u32; 3]) -> Answer {
    let [r0, r1, r2] = a;
    let base = env.base;
    let faulted = Answer::Refused(Refusal::Faulted { what: name });
    match kind {
        // The integral part through the pointer, as two words, and the fraction back. Written where
        // the pointer is not null, unbounded as the bridge wrote it: a store that faults is refused.
        kind::MODF => {
            let x = f64_at(cpu, 0);
            let mut whole = 0.0f64;
            // A denormal is its own fraction where FZ would flush it (`libm`).
            let frac = match libm::modf_denormal(x) {
                Some((frac, zero)) => {
                    whole = zero;
                    frac
                }
                // SAFETY: the host's libm, writing into a local.
                None => unsafe { modf(x, &mut whole) },
            };
            if r2 != 0 {
                let bits = whole.to_bits();
                // SAFETY: by the contract above.
                if unsafe {
                    env.write32(r2, bits as u32).and_then(|()| env.write32(r2.wrapping_add(4), (bits >> 32) as u32))
                }
                .is_err()
                {
                    return faulted;
                }
            }
            putd(cpu, frac);
        }
        kind::MODFF => {
            let x = f32_at(cpu, 0);
            let mut whole = 0.0f32;
            let frac = match libm::modff_denormal(x) {
                Some((frac, zero)) => {
                    whole = zero;
                    frac
                }
                // SAFETY: as above.
                None => unsafe { modff(x, &mut whole) },
            };
            // SAFETY: by the contract above.
            if r1 != 0 && unsafe { env.write32(r1, whole.to_bits()) }.is_err() {
                return faulted;
            }
            putf(cpu, frac);
        }
        // The exponent through the pointer, as a word, where it is not null; a denormal is a
        // nought, and its exponent nought (`libm`).
        kind::FREXP => {
            let mut exponent: c_int = 0;
            // SAFETY: the host's libm, writing into a local.
            let fraction = unsafe { frexp(libm::flush64(f64_at(cpu, 0)), &mut exponent) };
            // SAFETY: by the contract above.
            if r2 != 0 && unsafe { env.write32(r2, exponent as u32) }.is_err() {
                return faulted;
            }
            putd(cpu, fraction);
        }
        kind::FREXPF => {
            let mut exponent: c_int = 0;
            // SAFETY: as above.
            let fraction = unsafe { frexpf(libm::flush32(f32_at(cpu, 0)), &mut exponent) };
            // SAFETY: by the contract above.
            if r1 != 0 && unsafe { env.write32(r1, exponent as u32) }.is_err() {
                return faulted;
            }
            putf(cpu, fraction);
        }
        // Not the host's abs(): the guest's own wraps at the most negative.
        kind::ABS => cpu.r[0] = (r0 as i32).wrapping_abs() as u32,
        kind::LLABS => put64(cpu, (u64_at(cpu, 0) as i64).wrapping_abs() as u64),
        // div_t into the caller's frame at r0, the two arguments after it; zeroes for a divide by
        // zero, and INT_MIN over -1 wraps. Dropped where it would not fit.
        //
        // A struct of two words does not come back in registers: the caller makes room in its own
        // frame and passes it first. The bridge's arm once answered in r0 and r1, where no caller
        // looks, and so read the result's address as the numerator and left the caller's div_t as
        // its stack held it. Mono builds the deadline of every timed wait out of two of these, and
        // a deadline decades away kept -applicationWillTerminate: waiting on a thread already gone
        // until the goodbye's budget ran out (`ObjCBridge::reportGoingAwayOverrun`).
        kind::DIV => {
            let (x, y) = (r1 as i32, r2 as i32);
            let wraps = y == -1 && x == i32::MIN;
            let q = if y == 0 {
                0
            } else if wraps {
                i32::MIN
            } else {
                x.checked_div(y).unwrap_or(0)
            };
            let r = if y == 0 || wraps { 0 } else { x.checked_rem(y).unwrap_or(0) };
            if r0 != 0 && u64::from(env.region_end(r0)) >= u64::from(r0).wrapping_add(8) {
                // SAFETY: by the contract above; the eight bytes are mapped.
                if unsafe { env.write32(r0, q as u32).and_then(|()| env.write32(r0.wrapping_add(4), r as u32)) }
                    .is_err()
                {
                    return faulted;
                }
            }
            cpu.r[0] = r0;
        }
        kind::FIX_DF_DI => put64(cpu, to_i64(f64_at(cpu, 0)) as u64),
        kind::FIX_SF_DI => put64(cpu, to_i64(f64::from(f32_at(cpu, 0))) as u64),
        kind::FIX_UNS_SF_DI => put64(cpu, f32_at(cpu, 0) as u64),
        kind::FLOAT_DI_SF => putf(cpu, u64_at(cpu, 0) as i64 as f32),
        kind::FLOAT_UNDI_SF => putf(cpu, u64_at(cpu, 0) as f32),
        // Nought, one or two: gcc's three-way compare, which the caller takes one from.
        kind::CMP_DI2 | kind::UCMP_DI2 => {
            let (x, y) = (u64_at(cpu, 0), u64_at(cpu, 2));
            let order = if kind == kind::UCMP_DI2 { x.cmp(&y) } else { (x as i64).cmp(&(y as i64)) };
            cpu.r[0] = match order {
                core::cmp::Ordering::Less => 0,
                core::cmp::Ordering::Equal => 1,
                core::cmp::Ordering::Greater => 2,
            };
        }
        // The quotient back and the remainder through the pointer, where it fits. INT_MIN over -1 is
        // INT_MIN remainder nought, as `___divsi3` answers it and as iOS's `___divmodsi4` does: it
        // divides by `___divsi3` and makes the remainder `a - q * b`, which wraps to nought (an
        // iPhone 5 on iOS 9.0.2, `libc.helper.divide.s32:-2147483648,-1`).
        //
        // A divisor of nought is a quotient of nought and no remainder written at all: the device's
        // routine tests the divisor first and returns nought (the run of traps,
        // `libc.helper.__divmodsi4:7,0`, whose remainder kept the 0x5a5a5a5a it was given).
        kind::DIVMOD_SI4 | kind::UDIVMOD_SI4 => {
            if r1 == 0 {
                cpu.r[0] = 0;
                return Answer::Done;
            }
            let (q, rem) = if kind == kind::DIVMOD_SI4 {
                let (x, y) = (r0 as i32, r1 as i32);
                // The divisor is not nought here, so the one quotient that has none is
                // i32::MIN / -1, which wraps to i32::MIN with nothing left over.
                let q = x.checked_div(y).unwrap_or(i32::MIN);
                (q as u32, x.checked_rem(y).unwrap_or(0) as u32)
            } else {
                (r0.checked_div(r1).unwrap_or(0), r0.checked_rem(r1).unwrap_or(0))
            };
            // SAFETY: by the contract above; the word is mapped.
            if r2 != 0 && env.range(r2, 4) && unsafe { env.write32(r2, rem) }.is_err() {
                return faulted;
            }
            cpu.r[0] = q;
        }
        kind::ADD32..=kind::XOR32_ORIG => {
            let (cell, operand) = if kind == kind::INC32 || kind == kind::DEC32 { (r0, 0) } else { (r1, r0) };
            if !env.range(cell, 4) {
                return Answer::Refused(Refusal::Unmapped { what: name, addr: cell, len: 4 });
            }
            let step = |v: u32| match kind {
                kind::ADD32 => v.wrapping_add(operand),
                kind::INC32 => v.wrapping_add(1),
                kind::DEC32 => v.wrapping_sub(1),
                kind::OR32 | kind::OR32_ORIG => v | operand,
                kind::AND32 | kind::AND32_ORIG => v & operand,
                _ => v ^ operand,
            };
            // A read, the operation and a compare-and-swap, again where another thread changed the
            // word between: what the bridge's `rmw` is.
            let (was, now) = loop {
                // SAFETY: by the contract above; the word is mapped.
                let Ok(was) = (unsafe { memory::ld32(base, cell) }) else { return faulted };
                let now = step(was);
                // SAFETY: as above.
                match unsafe { memory::cas32(base, cell, was, now) } {
                    Ok(true) => break (was, now),
                    Ok(false) => {}
                    Err(Fault) => return faulted,
                }
            };
            env.report(cell, 4, u64::from(now));
            let orig = matches!(kind, kind::OR32_ORIG | kind::AND32_ORIG | kind::XOR32_ORIG);
            cpu.r[0] = if orig { was } else { now };
        }
        kind::CAS32 => {
            if !env.range(r2, 4) {
                return Answer::Refused(Refusal::Unmapped { what: name, addr: r2, len: 4 });
            }
            // SAFETY: by the contract above; the word is mapped.
            match unsafe { memory::cas32(base, r2, r0, r1) } {
                Ok(true) => {
                    env.report(r2, 4, u64::from(r1));
                    cpu.r[0] = 1;
                }
                Ok(false) => cpu.r[0] = 0,
                Err(Fault) => return faulted,
            }
        }
        // The bit numbered from the high end of the byte, the byte by dividing by eight.
        kind::TEST_AND_SET | kind::TEST_AND_CLEAR => {
            let at = r1.wrapping_add(r0 / 8);
            if !env.range(at, 1) {
                return Answer::Refused(Refusal::Unmapped { what: name, addr: at, len: 1 });
            }
            let mask = 0x80u8 >> (r0 & 7);
            let was = loop {
                // SAFETY: by the contract above; the byte is mapped.
                let Ok(was) = (unsafe { memory::ld8(base, at) }) else { return faulted };
                let now = if kind == kind::TEST_AND_SET { was | mask } else { was & !mask };
                // SAFETY: as above.
                match unsafe { memory::cas8(base, at, was, now) } {
                    Ok(true) => {
                        env.report(at, 1, u64::from(now));
                        break was;
                    }
                    Ok(false) => {}
                    Err(Fault) => return faulted,
                }
            };
            cpu.r[0] = u32::from(was & mask != 0);
        }
        kind::MEMORY_BARRIER => {
            fence(Ordering::SeqCst);
            cpu.r[0] = 0;
        }
        kind::ADD64 | kind::INC64 | kind::DEC64 => {
            let (cell, amount) = match kind {
                kind::ADD64 => (r2, u64_at(cpu, 0)),
                kind::INC64 => (r0, 1),
                _ => (r0, u64::MAX),
            };
            let what = if kind == kind::ADD64 { "OSAtomicAdd64" } else { "OSAtomicIncrement64" };
            if !env.range(cell, 8) {
                return Answer::Refused(Refusal::Unmapped { what, addr: cell, len: 8 });
            }
            // SAFETY: by the contract above; the doubleword is mapped.
            let now = match unsafe { add64(env, cell, amount, asker) } {
                Ok(Some(now)) => now,
                Ok(None) => return Answer::Declined,
                Err(Fault) => return faulted,
            };
            put64(cpu, now);
        }
        // (old, new, address): the two in r0:r1 and r2:r3, the address on the stack. A cell that is
        // not there is a swap that did not happen.
        kind::CAS64 => {
            // SAFETY: by the contract above; the stack word is read as the guest's own code reads it.
            let Ok(cell) = (unsafe { memory::ld32(base, cpu.r[13]) }) else { return faulted };
            if !env.range(cell, 8) {
                cpu.r[0] = 0;
                return Answer::Done;
            }
            let (expect, want) = (u64_at(cpu, 0), u64_at(cpu, 2));
            // SAFETY: by the contract above; the doubleword is mapped.
            let swapped = match unsafe { cas64(env, cell, expect, want, asker) } {
                Ok(Some(swapped)) => swapped,
                Ok(None) => return Answer::Declined,
                Err(Fault) => return faulted,
            };
            cpu.r[0] = u32::from(swapped);
        }
        // SAFETY: by the contract above, handed on.
        kind::STRCPY..=kind::MEMSET_PATTERN16 => return unsafe { answer_string(kind, name, cpu, env, [r0, r1, r2]) },
        // SAFETY: as above.
        kind::SS_COMPARE_SS | kind::SS_COMPARE_CS => return unsafe { compare(kind, cpu, env, r0, r1) },
        // The host's clock, two words of it where the guest gave somewhere to put them, unbounded as
        // the bridge wrote them; the zone ignored.
        kind::GETTIMEOFDAY => {
            let mut now = Timeval { sec: 0, usec: 0 };
            // SAFETY: the host's clock, into a local.
            unsafe { gettimeofday(&mut now, ptr::null_mut()) };
            if r0 != 0 {
                // SAFETY: by the contract above.
                if unsafe {
                    env.write32(r0, now.sec as u32).and_then(|()| env.write32(r0.wrapping_add(4), now.usec as u32))
                }
                .is_err()
                {
                    return faulted;
                }
            }
            cpu.r[0] = 0;
        }
        _ => return Answer::Declined,
    }
    Answer::Done
}

/// A doubleword at `cell` moved by `amount`, and what it came to. Atomically where the cell is
/// eight-aligned, which an exclusive pair needs; otherwise, a read and a write as the bridge made
/// them, which is the bridge's to make -- under its lock -- so the loop declines (`None`).
///
/// # Safety
///
/// As [`answer`], and the eight bytes at `cell` are mapped.
unsafe fn add64(env: &Env, cell: u32, amount: u64, asker: Asker) -> Result<Option<u64>, Fault> {
    let base = env.base;
    if cell & 7 != 0 {
        if asker == Asker::Loop {
            return Ok(None);
        }
        // SAFETY: by the contract above.
        let now = unsafe { memory::ld64(base, cell) }?.wrapping_add(amount);
        env.report(cell, 8, now);
        // SAFETY: as above.
        unsafe { memory::st64(base, cell, now) }?;
        return Ok(Some(now));
    }
    loop {
        // SAFETY: as above; aligned for the exclusive pair.
        let was = unsafe { memory::ld64(base, cell) }?;
        let now = was.wrapping_add(amount);
        // SAFETY: as above.
        if unsafe { memory::cas64(base, cell, was, now) }? {
            env.report(cell, 8, now);
            return Ok(Some(now));
        }
    }
}

/// `want` put at `cell` if it holds `expect`, and whether it was: as [`add64`] makes it.
///
/// # Safety
///
/// As [`add64`].
unsafe fn cas64(env: &Env, cell: u32, expect: u64, want: u64, asker: Asker) -> Result<Option<bool>, Fault> {
    let base = env.base;
    if cell & 7 != 0 {
        if asker == Asker::Loop {
            return Ok(None);
        }
        // SAFETY: by the contract above.
        let same = unsafe { memory::ld64(base, cell) }? == expect;
        if same {
            env.report(cell, 8, want);
            // SAFETY: as above.
            unsafe { memory::st64(base, cell, want) }?;
        }
        return Ok(Some(same));
    }
    // SAFETY: as above; aligned for the exclusive pair.
    let swapped = unsafe { memory::cas64(base, cell, expect, want) }?;
    if swapped {
        env.report(cell, 8, want);
    }
    Ok(Some(swapped))
}

/// The C strings and the patterns: [`answer`]'s, read and written through the listed accesses where
/// the bridge read and wrote them through the host's address, after the same room was found.
///
/// # Safety
///
/// As [`answer`].
unsafe fn answer_string(kind: u8, name: &'static str, cpu: &mut Cpu, env: &Env, a: [u32; 3]) -> Answer {
    // SAFETY: by the contract above, handed on.
    match unsafe { strings(kind, name, cpu, env, a) } {
        Ok(answer) => answer,
        Err(Fault) => Answer::Refused(Refusal::Faulted { what: name }),
    }
}

/// [`answer_string`], with a fault the `Err` it came back as.
///
/// # Safety
///
/// As [`answer`].
#[allow(clippy::too_many_lines)]
unsafe fn strings(kind: u8, name: &'static str, cpu: &mut Cpu, env: &Env, a: [u32; 3]) -> Result<Answer, Fault> {
    let [r0, r1, r2] = a;
    let base = env.base;
    // SAFETY: by the contract above, for every block below: a string is read inside its region, a
    // write is made where the room for it was found first, and every access is listed.
    unsafe {
        match kind {
            kind::STRCPY => {
                let src = Str::of(env, r1)?;
                if env.room(r0) <= src.len {
                    return Ok(Answer::Refused(Refusal::NoRoom { what: "strcpy", dst: r0 }));
                }
                move_bytes(base, r0, src.at, src.len)?;
                memory::st8(base, r0.wrapping_add(src.len), 0)?;
                cpu.r[0] = r0;
            }
            kind::STRNCPY => {
                let src = Str::of(env, r1)?;
                if env.room(r0) < r2 {
                    return Ok(Answer::Refused(Refusal::NoRoom { what: "strncpy", dst: r0 }));
                }
                let k = src.len.min(r2);
                move_bytes(base, r0, src.at, k)?;
                fill(base, r0.wrapping_add(k), r2.wrapping_sub(k), &[0; 16], 8)?;
                cpu.r[0] = r0;
            }
            kind::STRCAT | kind::STRNCAT => {
                let dst = Str::of(env, r0)?;
                let src = Str::of(env, r1)?;
                let take = if kind == kind::STRNCAT { src.len.min(r2) } else { src.len };
                if u64::from(env.room(r0)) <= u64::from(dst.len).wrapping_add(u64::from(take)) {
                    let what = if kind == kind::STRNCAT { "strncat" } else { "strcat" };
                    return Ok(Answer::Refused(Refusal::NoRoom { what, dst: r0 }));
                }
                let to = r0.wrapping_add(dst.len);
                move_bytes(base, to, src.at, take)?;
                memory::st8(base, to.wrapping_add(take), 0)?;
                cpu.r[0] = r0;
            }
            // `c` as a char: the terminator is found where it ends the string; any other byte, last
            // or first.
            kind::STRCHR | kind::STRRCHR => {
                let s = Str::of(env, r0)?;
                let c = r1 as u8;
                let found = if c == 0 {
                    Some(s.at.wrapping_add(s.len))
                } else if kind == kind::STRCHR {
                    find_byte(base, s.at, s.len, c)?
                } else {
                    let (mut last, mut from) = (None, s.at);
                    let end = s.at.wrapping_add(s.len);
                    while let Some(at) = find_byte(base, from, end.wrapping_sub(from), c)? {
                        last = Some(at);
                        from = at.wrapping_add(1);
                    }
                    last
                };
                cpu.r[0] = found.unwrap_or(0);
            }
            kind::STRSTR => {
                let hay = Str::of(env, r0)?;
                let needle = Str::of(env, r1)?;
                cpu.r[0] = search(base, hay, needle)?.unwrap_or(0);
            }
            kind::STRCASECMP | kind::STRNCASECMP => {
                let x = Str::of(env, r0)?;
                let y = Str::of(env, r1)?;
                let bound = (kind == kind::STRNCASECMP).then_some(r2);
                cpu.r[0] = order_folded(base, x, y, bound)? as u32;
            }
            // A length longer than the memory means "until it is found": the search runs over what
            // is mapped first, and only a byte not found there is the overrun it was.
            kind::MEMCHR => {
                let (p, c, n) = (r0, r1 as u8, r2);
                let end = env.region_end(p);
                if end > p && n > end.wrapping_sub(p) {
                    let span = end.wrapping_sub(p);
                    if env.range(p, u64::from(span))
                        && let Some(at) = find_byte(base, p, span, c)?
                    {
                        cpu.r[0] = at;
                        return Ok(Answer::Done);
                    }
                }
                if !env.range(p, u64::from(n)) {
                    return Ok(Answer::Refused(Refusal::Unmapped { what: "memchr", addr: p, len: u64::from(n) }));
                }
                cpu.r[0] = find_byte(base, p, n, c)?.unwrap_or(0);
            }
            // Nothing back. memset_pattern16 is the arm that asks for the pattern's sixteen bytes
            // even for a length of nought, and names the last range it found wanting; the other two
            // answer a length of nought at once. The pattern is read whole before anything is
            // written, as the library reads it into registers: a pattern the fill overlaps is the
            // one it was.
            kind::MEMSET_PATTERN4 | kind::MEMSET_PATTERN8 | kind::MEMSET_PATTERN16 => {
                let (dst, pattern, len) = (r0, r1, r2);
                let width: u32 = match kind {
                    kind::MEMSET_PATTERN4 => 4,
                    kind::MEMSET_PATTERN8 => 8,
                    _ => 16,
                };
                if kind == kind::MEMSET_PATTERN16 {
                    let mut bad = None;
                    if !env.range(dst, u64::from(len)) {
                        bad = Some((dst, u64::from(len)));
                    }
                    if !env.range(pattern, 16) {
                        bad = Some((pattern, 16));
                    }
                    if let Some((addr, len)) = bad {
                        return Ok(Answer::Refused(Refusal::Unmapped { what: "memset_pattern16", addr, len }));
                    }
                } else {
                    if len == 0 {
                        return Ok(Answer::Done);
                    }
                    if !env.range(dst, u64::from(len)) {
                        return Ok(Answer::Refused(Refusal::Unmapped { what: name, addr: dst, len: u64::from(len) }));
                    }
                    if !env.range(pattern, u64::from(width)) {
                        return Ok(Answer::Refused(Refusal::Unmapped {
                            what: name,
                            addr: pattern,
                            len: u64::from(width),
                        }));
                    }
                }
                let mut p = [0u8; 16];
                let mut k = 0u32;
                for slot in p.iter_mut().take(width as usize) {
                    *slot = memory::ld8(base, pattern.wrapping_add(k))?;
                    k = k.wrapping_add(1);
                }
                fill(base, dst, len, &p, width)?;
            }
            _ => return Ok(Answer::Declined),
        }
    }
    Ok(Answer::Done)
}

/// libstdc++'s `std::string::compare`, against another std::string or a C string: over the shorter
/// of the two lengths, and then by length, so an embedded NUL is a character like any other.
/// What comes back is memcmp's answer or the difference of the lengths, as libstdc++'s.
///
/// # Safety
///
/// As [`answer`].
unsafe fn compare(kind: u8, cpu: &mut Cpu, env: &Env, this: u32, other: u32) -> Answer {
    // The word an object holds, or nought where the object is not mapped.
    let word = |at: u32| -> Option<u32> {
        if at != 0 && u64::from(env.region_end(at)) >= u64::from(at).wrapping_add(4) {
            // SAFETY: by the contract above; the word is mapped.
            unsafe { memory::ld32(env.base, at) }.ok()
        } else {
            Some(0)
        }
    };
    // The characters' address and length, from the header in front of them, or nought.
    let read = |object: u32| -> Option<(u32, u32)> {
        let data = word(object)?;
        if data < 12 || env.region_end(data.wrapping_sub(12)) < data {
            return Some((0, 0));
        }
        // SAFETY: as above; the header is mapped.
        let n = unsafe { memory::ld32(env.base, data.wrapping_sub(12)) }.ok()?;
        if u64::from(env.region_end(data)) < u64::from(data).wrapping_add(u64::from(n)) {
            return Some((0, 0));
        }
        Some((data, n))
    };
    let faulted = Answer::Refused(Refusal::Faulted { what: "std::string::compare" });
    let Some((x, mine)) = read(this) else { return faulted };
    let (y, theirs) = if kind == kind::SS_COMPARE_CS {
        // SAFETY: by the contract above.
        let Ok(right) = (unsafe { Str::of(env, other) }) else { return faulted };
        (other, right.len)
    } else {
        let Some((y, theirs)) = read(other) else { return faulted };
        (y, theirs)
    };
    if x == 0 || y == 0 {
        return Answer::Refused(Refusal::Said("std::string::compare on a string that is not mapped"));
    }
    // SAFETY: by the contract above; both runs are mapped, by the header's length and by the
    // string's.
    let Ok(r) = (unsafe { order(env.base, x, y, mine.min(theirs)) }) else { return faulted };
    cpu.r[0] = if r != 0 { r as u32 } else { mine.wrapping_sub(theirs) };
    Answer::Done
}

/// The interworking a pointer names: bit 0 is the instruction set, read as a value.
const fn mode_of_target(target: u32) -> u8 {
    (if target & 1 != 0 { WANT_THUMB } else { WANT_ARM }) | WANT_BY_VALUE
}

/// What the loop did at a trap it was asked about.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Taken {
    /// No import this side answers: the C++'s table's, or the stop.
    NotOurs,
    /// One this side answers, declined: the bridge's, by the stop.
    Declined,
    /// Answered, counted, and the return made.
    Answered,
}

/// The trap at `pc`, if its import is one this side answers and this call is the loop's: answered,
/// counted where `Interpreter::fastImport` counts -- the traps owed to the bridge, those answered for
/// the life of the interpreter, the JIT's tally and `IOS32_SYMHIST`'s -- and the return made as the
/// bridge makes it: the pc from lr, nothing named of the set, neither classification true. Declined
/// where it is the bridge's turn, every [`FAST_TRAP_RUN`]-th, or the answer is the bridge's.
///
/// # Safety
///
/// `cx` is an interpreter whose table, when there is one, is its bridge's and as long as it says,
/// and whose window, watch and question of its memory are as [`answer`] needs.
pub unsafe fn take_trap(cx: &mut Interpreter, pc: u32) -> Taken {
    if cx.imports.is_null() || pc.wrapping_sub(TRAP_BASE) >= TRAP_SPAN {
        return Taken::NotOurs;
    }
    // SAFETY: the bridge's table, by the contract above.
    let table = unsafe { &*cx.imports };
    let index = pc.wrapping_sub(TRAP_BASE) / TRAP_STRIDE;
    if index >= table.count || table.kind.is_null() {
        return Taken::NotOurs;
    }
    // SAFETY: index < count. A late import's byte is written whole while this may read it.
    let kind = unsafe { table.kind.add(index as usize).read_volatile() };
    if kind == kind::NONE {
        return Taken::NotOurs;
    }
    if cx.fast_traps >= FAST_TRAP_RUN {
        return Taken::Declined;
    }
    let stored = if cx.host.is_null() {
        None
    } else {
        // SAFETY: the interpreter's callbacks.
        Some(unsafe { (*cx.host).stored })
    };
    let env = Env {
        base: cx.base,
        memory: cx.region_memory,
        region_end: cx.region_end,
        watch_lo: cx.mwatch_lo,
        watch_hi: cx.mwatch_hi,
        stored,
    };
    // No name: a refusal of the loop's is a decline, whose words nobody reads -- the bridge refuses
    // in its own. (Finding one was a walk of the table a call, as long as some answers themselves.)
    // SAFETY: by the contract above.
    if unsafe { answer(kind, "", &mut cx.cpu, &env, Asker::Loop) } != Answer::Done {
        return Taken::Declined;
    }
    cx.fast_traps = cx.fast_traps.wrapping_add(1);
    cx.fast_answered = cx.fast_answered.wrapping_add(1);
    cx.tally.imports_answered = cx.tally.imports_answered.wrapping_add(1);
    // SAFETY: the bridge's switch and its array, as long as the table.
    unsafe {
        if !table.counting.is_null() && (*table.counting).load(Ordering::Relaxed) && !table.hits.is_null() {
            (*table.hits.add(index as usize)).fetch_add(1, Ordering::Relaxed);
        }
    }
    cx.cpu.r[15] = cx.cpu.r[14] & !1;
    cx.want_mode = 0;
    cx.last_was_call = 0;
    cx.took_backward = 0;
    Taken::Answered
}

/// The pointer the stub at `pc` loads, and how many instructions it is, if `pc` is the start of a
/// stub of one of the interpreter's sections that has one.
///
/// # Safety
///
/// `cx.stub_sections` has `cx.stub_section_count` sections, each with `count` pointers.
unsafe fn stub_at(cx: &Interpreter, pc: u32) -> Option<(u32, u32)> {
    let mut k = 0;
    while k < cx.stub_section_count {
        // SAFETY: k < stub_section_count.
        let s = unsafe { &*cx.stub_sections.add(k as usize) };
        k = k.wrapping_add(1);
        if pc < s.lo || pc >= s.hi {
            continue;
        }
        // Relative to the section, not to zero, as `Interpreter::stubPointerFor` reckons it.
        let off = pc.wrapping_sub(s.lo);
        let (Some(i), Some(0)) = (off.checked_div(s.stride), off.checked_rem(s.stride)) else {
            return None;
        };
        if i >= s.count {
            return None;
        }
        // SAFETY: i < count.
        let ptr = unsafe { s.ptrs.add(i as usize).read() };
        let instructions = if s.stride == 16 { 3 } else { s.stride / 4 };
        return (ptr != 0).then_some((ptr, instructions));
    }
    None
}

/// An arrival the loop does not land on by itself, if it is an import's: a stub taken -- the pointer
/// read and become the pc, as `Interpreter::takeStub` takes one -- and a trap answered here
/// ([`take_trap`]). `Some` with what that charged the slice, a step each, and the pc where the loop
/// goes on: the return address of an import answered, or where the stub's pointer led. `None`
/// for every other arrival, and for a trap this side does not answer or declined, which are the
/// host's (`Interpreter::rustArrive`), as they were.
///
/// # Safety
///
/// As [`take_trap`]; and `cx.stub_sections` is as [`stub_at`] needs.
#[inline(never)]
pub(crate) unsafe fn in_loop(cx: &mut Interpreter, pc: u32, left: u64) -> Option<u64> {
    // A slice with less in it than a stub, a trap and the instruction after is the host's to end.
    if left < 3 || cx.imports.is_null() {
        return None;
    }
    let mut charged = 0u64;
    let mut at = pc;
    if at.wrapping_sub(cx.stub_lo) < cx.stub_span {
        // SAFETY: by the contract above.
        let (ptr, instructions) = unsafe { stub_at(cx, at) }?;
        // The value, not a cached target: a guest that rebinds a symbol writes this word. A read
        // that faults is the host's to take, as it takes it.
        // SAFETY: the interpreter's window; the access is listed.
        let target = unsafe { memory::ld32(cx.base, ptr) }.ok()?;
        cx.cpu.r[15] = target;
        // And ip, which the two indirect forms leave holding the pointer's address.
        if instructions > 1 {
            cx.cpu.r[12] = ptr;
        }
        cx.want_mode = mode_of_target(target);
        cx.last_was_call = 0;
        cx.took_backward = 0;
        charged = 1;
        at = target;
        if at.wrapping_sub(TRAP_BASE) >= TRAP_SPAN || at.wrapping_sub(cx.stub_lo) < cx.stub_span {
            return Some(charged);
        }
    }
    // SAFETY: by the contract above.
    match unsafe { take_trap(cx, at) } {
        Taken::Answered => Some(charged.wrapping_add(1)),
        Taken::NotOurs | Taken::Declined if charged != 0 => Some(charged),
        Taken::NotOurs | Taken::Declined => None,
    }
}

#[cfg(test)]
mod tests;
