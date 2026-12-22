//! The C ABI of the lowering: `core/include/ios32/rust/lower.h`.
//!
//! Two things have moved. The reading of capstone, which is here made answerable to the C++ that
//! reads the same structures through capstone's own headers: the numbers the binding relies on,
//! the version of the capstone this library is linked with and what a decoder says to another, and
//! a decode written out flat, field by field, for `m32run` to hold against the `cs_insn` it gets
//! for the same bytes. And the lowering: one decoded instruction to a record, and a run of bytes to
//! records, every instruction of them lowered here -- the integer set, the scalar floating point,
//! NEON, and what none of them takes. And a binary's code as an image holds it -- the code map, the
//! records and the pc map -- of a binary the Rust Mach-O reader opened.
//!
//! The library calls capstone and does not contain it. `cs_*` are undefined here and resolved by
//! whatever links this -- m32run and the app both link the capstone the C++ lowering used -- so
//! there is one decoder in a process and not two. Only this crate's own test binary names the
//! library to link.

use core::ffi::c_void;
use core::ptr;
use core::slice;

use ios32_ir::Record;
use ios32_lower::Mutation;
use ios32_lower::capstone::{self, Decoder, Instruction, LAYOUT, Mode, Operand, OperandKind, Unnamed};
use ios32_lower::code::LoweredCode;
use ios32_lower::map::{self, Refusal, Stage, Stats};
use ios32_macho::MachO;

use crate::macho::{Ios32Macho, Ios32MachoBytes, handle};

// Nothing is declared in it: it is here for the name of the library, which a test binary needs and
// the static library must not carry. The search path is ios32-lower's build script's (on Linux, both).
#[cfg(all(test, target_vendor = "apple"))]
#[link(name = "capstone", kind = "static")]
unsafe extern "C" {}

/// Writes as much of `text` as `cap` has room for and says how long the whole of it is.
///
/// # Safety
///
/// `out` is null or names `cap` bytes that can be written.
unsafe fn say(text: &[u8], out: *mut u8, cap: usize) -> usize {
    if !out.is_null() && cap != 0 {
        let n = text.len().min(cap);
        // SAFETY: `out` is not null, so by the contract above it names `cap` writable bytes, of
        // which the first `n` are written; `text` is a live slice at least `n` long and is not the
        // caller's buffer.
        unsafe { ptr::copy_nonoverlapping(text.as_ptr(), out, n) };
    }
    text.len()
}

/// How many numbers of capstone's the binding relies on: sizes, offsets and enumerators.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_lower_layout_count() -> usize {
    LAYOUT.len()
}

/// The number at `at` as this library was built with it, and its name written to `name` as far as
/// `cap` goes with the name's whole length in `*name_len`. Nought, and no name, past the end.
///
/// # Safety
///
/// `name` is null or names `cap` bytes that can be written, and `name_len` is null or points at
/// room for a length.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_layout(at: usize, name: *mut u8, cap: usize, name_len: *mut usize) -> u32 {
    let (text, number) = LAYOUT.get(at).copied().unwrap_or(("", 0));
    // SAFETY: the contract above is `say`'s.
    let len = unsafe { say(text.as_bytes(), name, cap) };
    if !name_len.is_null() {
        // SAFETY: not null, so by the contract above room for a length.
        unsafe { name_len.write(len) };
    }
    number
}

/// The version of the capstone this library is linked with, as `cs_version` packs it: the major
/// number in the second byte and the minor in the first.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_lower_capstone_version() -> u32 {
    let (major, minor) = capstone::linked_version();
    (major.cast_unsigned() << 8) | (minor.cast_unsigned() & 0xFF)
}

/// What a decoder says to a capstone of this version: nought if it would open, or the length of
/// its refusal, of which as much as fits is written to `why`.
///
/// # Safety
///
/// `why` is null or names `cap` bytes that can be written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_capstone_refusal(major: i32, minor: i32, why: *mut u8, cap: usize) -> usize {
    match capstone::check_version((major, minor)) {
        Ok(()) => 0,
        // SAFETY: the contract above is `say`'s.
        Err(refusal) => unsafe { say(refusal.to_string().as_bytes(), why, cap) },
    }
}

/// One operand, flat: `Ios32LowerOperand`. The numbers are capstone's own, made again from the
/// values the binding read them into.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct FlatOperand {
    kind: u32,
    /// `reg`, `imm` and `mem.base`, which are one place.
    word: i32,
    index: i32,
    scale: i32,
    disp: i32,
    shift_kind: u32,
    shift_value: u32,
    subtracted: u32,
    /// The double of a floating-point operand, as its bits; nought for any other.
    fp_bits: u64,
}

/// One decoded instruction, flat: `Ios32LowerDecoded`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct FlatInstruction {
    id: u32,
    size: u32,
    address: u64,
    has_detail: u32,
    cc: u32,
    update_flags: u32,
    writeback: u32,
    op_count: u32,
    mnemonic_len: u32,
    op_str_len: u32,
    reserved: u32,
    mnemonic: [u8; 32],
    op_str: [u8; 160],
    ops: [FlatOperand; 36],
}

const _: () = assert!(size_of::<FlatOperand>() == 40);
const _: () = assert!(size_of::<FlatInstruction>() == 48 + 32 + 160 + 36 * 40);

/// `text` at the head of a field of zeros, cut to the field, and how long it was.
fn field<const N: usize>(text: &[u8]) -> ([u8; N], u32) {
    let mut out = [0u8; N];
    for (to, from) in out.iter_mut().zip(text) {
        *to = *from;
    }
    (out, u32::try_from(text.len()).unwrap_or(u32::MAX))
}

fn flat_operand(op: Operand) -> FlatOperand {
    let (shift_kind, shift_value) = op.shift.as_capstone();
    let mut flat = FlatOperand {
        kind: op.capstone_kind(),
        word: op.word(),
        shift_kind,
        shift_value,
        subtracted: u32::from(op.subtracted),
        ..FlatOperand::default()
    };
    match op.kind {
        OperandKind::Mem(mem) => {
            flat.index = mem.index.number();
            flat.scale = mem.scale;
            flat.disp = mem.disp;
        }
        OperandKind::Fp(value) => flat.fp_bits = value.to_bits(),
        OperandKind::Invalid { .. }
        | OperandKind::Reg(_)
        | OperandKind::Imm(_)
        | OperandKind::CImm(_)
        | OperandKind::PImm(_)
        | OperandKind::SetEnd(_)
        | OperandKind::SysReg(_)
        | OperandKind::Unknown { .. } => {}
    }
    flat
}

fn flat(instruction: &Instruction<'_>) -> FlatInstruction {
    let (mnemonic, mnemonic_len) = field(instruction.mnemonic());
    let (op_str, op_str_len) = field(instruction.op_str());
    let mut out = FlatInstruction {
        id: instruction.id.0,
        size: u32::from(instruction.size),
        address: instruction.address,
        has_detail: u32::from(instruction.detail.is_some()),
        cc: 0,
        update_flags: 0,
        writeback: 0,
        op_count: 0,
        mnemonic_len,
        op_str_len,
        reserved: 0,
        mnemonic,
        op_str,
        ops: [FlatOperand::default(); 36],
    };
    if let Some(detail) = instruction.detail {
        out.cc = detail.cc.0;
        out.update_flags = u32::from(detail.update_flags);
        out.writeback = u32::from(detail.writeback);
        out.op_count = u32::try_from(detail.operands.len()).unwrap_or(u32::MAX);
        for (to, op) in out.ops.iter_mut().zip(detail.operands.iter()) {
            *to = flat_operand(op);
        }
    }
    out
}

/// What `ios32_lower_decode` answers when no decoder would open.
pub const DECODE_REFUSED: usize = usize::MAX;

/// Decodes `len` bytes as the code at `address` in one session, as `cs_disasm` does, and writes
/// what the binding read of each instruction to `out`: up to `max` of them. `filler` asks for
/// capstone's stand-in at an encoding with no name. Answers how many, or `IOS32_LOWER_DECODE_REFUSED`
/// if no decoder would open.
///
/// # Safety
///
/// `bytes` names `len` readable bytes and `out` room for `max` instructions that overlap none of
/// them; either may be null where its count is nought.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_decode(
    bytes: *const u8,
    len: usize,
    address: u64,
    thumb: u32,
    filler: u32,
    out: *mut FlatInstruction,
    max: usize,
) -> usize {
    if max == 0 || out.is_null() {
        return 0;
    }
    // SAFETY: by the contract above `len` readable bytes, unless there are none.
    let bytes = if bytes.is_null() || len == 0 { &[][..] } else { unsafe { slice::from_raw_parts(bytes, len) } };
    let mode = if thumb != 0 { Mode::Thumb } else { Mode::Arm };
    let unnamed = if filler != 0 { Unnamed::IsFiller } else { Unnamed::Stops };
    let Ok(decoder) = Decoder::open(mode, unnamed) else { return DECODE_REFUSED };
    let run = decoder.decode(bytes, address, max);
    let mut written = 0usize;
    for instruction in run.iter().take(max) {
        // SAFETY: `written` is below `max`, and by the contract above `out` has room for `max`
        // instructions; nothing is read from there.
        unsafe { out.add(written).write(flat(&instruction)) };
        written = written.saturating_add(1);
    }
    written
}

fn mode(thumb: u32) -> Mode {
    if thumb != 0 { Mode::Thumb } else { Mode::Arm }
}

/// One call of `ios32_lower_run`, as it crossed the ABI.
struct RunCall {
    bytes: *const u8,
    len: usize,
    address: u32,
    thumb: u32,
    out: *mut Record,
    max: usize,
}

/// # Safety
///
/// As `ios32_lower_run`, of the call's fields.
unsafe fn lower_many(call: RunCall, mutation: Mutation) -> usize {
    let RunCall { bytes, len, address, thumb, out, max } = call;
    if out.is_null() {
        return 0;
    }
    // SAFETY: by the contract `len` readable bytes, unless there are none.
    let bytes = if bytes.is_null() || len == 0 { &[][..] } else { unsafe { slice::from_raw_parts(bytes, len) } };
    let mut written = 0usize;
    let lowered = ios32_lower::lower_run(bytes, address, mode(thumb), max, mutation, |_instruction, record| {
        if written >= max {
            return;
        }
        // SAFETY: `written` is below `max`, and by the contract `out` has room for `max` records,
        // which have no alignment.
        unsafe { out.add(written).write(record) };
        written = written.saturating_add(1);
    });
    // A capstone no decoder opens on lowers nothing, as a handle that would not open lowers nothing
    // in the C++.
    lowered.map_or(0, |_| written)
}

/// `lowerRun`: `len` bytes decoded as the code at `address` in one session, and up to `max`
/// instructions of it lowered into `out`, stopping at the first encoding capstone cannot name.
/// Answers how many.
///
/// # Safety
///
/// `bytes` names `len` readable bytes and `out` room for `max` records that overlap none of them;
/// either may be null where its count is nought.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_run(
    bytes: *const u8,
    len: usize,
    address: u32,
    thumb: u32,
    out: *mut Record,
    max: usize,
) -> usize {
    // SAFETY: the contract above.
    unsafe { lower_many(RunCall { bytes, len, address, thumb, out, max }, mutation()) }
}

/// The same with a fault committed: the instantiation `m32run --lower-diff --mutate` runs.
///
/// # Safety
///
/// As `ios32_lower_run`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_run_checked(
    bytes: *const u8,
    len: usize,
    address: u32,
    thumb: u32,
    mutate: u32,
    out: *mut Record,
    max: usize,
) -> usize {
    // SAFETY: the contract above.
    unsafe { lower_many(RunCall { bytes, len, address, thumb, out, max }, Mutation::from_number(mutate)) }
}

// ---- the code: the map, the records and the pc map ----

/// The fault the lowering commits, for the whole process: `ios32_lower_set_mutation`. Nought, which
/// is none, but where `m32run --lower-diff --mutate` asked for one.
static MUTATION: core::sync::atomic::AtomicU32 = core::sync::atomic::AtomicU32::new(0);

/// The fault asked for, as the lowering takes it.
pub(crate) fn mutation() -> Mutation {
    Mutation::from_number(MUTATION.load(core::sync::atomic::Ordering::Relaxed))
}

/// Has every lowering of the process -- `ios32_lower_run`, `ios32_lower_code`, `ios32_image_build` --
/// commit the fault numbered `mutate` (`ios32_lower_mutation` names them), or none with nought: what
/// `m32run --lower-diff --mutate` and `--interpreter-diff` ask, so that a fault shows where the lowering
/// is reached from anywhere.
#[unsafe(no_mangle)]
pub extern "C" fn ios32_lower_set_mutation(mutate: u32) {
    MUTATION.store(mutate, core::sync::atomic::Ordering::Relaxed);
}

/// What became of a build of a binary's code: `IOS32_LOWER_CODE_OK` and the two after it, by their
/// numbers.
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Ios32LowerStatus {
    Ok = 0,
    /// Refused, in the words `error` holds.
    Refused = 1,
    /// A table the binary's numbers ask for could not be had: "out of memory building image".
    OutOfMemory = 2,
}

// The numbers core/include/ios32/rust/lower.h gives the names, each held here; core/src/lower/image.cpp
// holds the header's side.
const _: () = assert!(
    Ios32LowerStatus::Ok as u32 == 0
        && Ios32LowerStatus::Refused as u32 == 1
        && Ios32LowerStatus::OutOfMemory as u32 == 2
);

impl From<&Refusal> for Ios32LowerStatus {
    fn from(refusal: &Refusal) -> Self {
        match refusal {
            Refusal::OutOfMemory => Ios32LowerStatus::OutOfMemory,
            Refusal::Decoder(_) | Refusal::WillNotDecode(_) => Ios32LowerStatus::Refused,
        }
    }
}

/// What the walk counted: `Ios32LowerStats`, `lower::CodeStats` of the C++, field for field.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct Ios32LowerStats {
    instructions: u32,
    verified: u32,
    code_bytes: u32,
    unverified: u32,
    undefined: u32,
    it_blocks: u32,
    mode_conflicts: u32,
    jump_tables: u32,
    unresolved_tables: u32,
    absent_tables: u32,
    literal_words: u32,
}

impl From<&Stats> for Ios32LowerStats {
    fn from(s: &Stats) -> Self {
        Ios32LowerStats {
            instructions: s.instructions,
            verified: s.verified,
            code_bytes: s.code_bytes,
            unverified: s.unverified,
            undefined: s.undefined,
            it_blocks: s.it_blocks,
            mode_conflicts: s.mode_conflicts,
            jump_tables: s.jump_tables,
            unresolved_tables: s.unresolved_tables,
            absent_tables: s.absent_tables,
            literal_words: s.literal_words,
        }
    }
}

/// A bitmap's words: `Ios32LowerWords`.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Ios32LowerWords {
    words: *const u64,
    count: usize,
}

impl Ios32LowerWords {
    const NONE: Self = Self { words: ptr::null(), count: 0 };

    fn of(bits: &map::Bits) -> Self {
        Self { words: bits.words().as_ptr(), count: bits.words().len() }
    }
}

/// What a build of a binary's code says: `Ios32LowerCodeView`. Everything but `status` and `error`
/// is nought for code that was not made.
#[repr(C)]
pub struct Ios32LowerCodeView {
    pub status: Ios32LowerStatus,
    error: Ios32MachoBytes,
    lo: u32,
    hi: u32,
    code: Ios32LowerWords,
    thumb: Ios32LowerWords,
    size4: Ios32LowerWords,
    unverified: Ios32LowerWords,
    stats: Ios32LowerStats,
    records: *const Record,
    record_count: usize,
    pcmap: *const u32,
    pcmap_count: usize,
}

/// Where a build has got to, told to C: the stage's name and how far into it.
pub type Ios32LowerProgress = unsafe extern "C" fn(ctx: *mut c_void, stage: *const u8, stage_len: usize, done: f32);

/// A callback and its context, as a build is told of how far it has got.
struct Told {
    tell: Ios32LowerProgress,
    ctx: *mut c_void,
}

impl map::Progress for Told {
    fn update(&mut self, stage: Stage, done: f32) {
        let name = stage.name();
        // SAFETY: by the contract of the call that was handed it, `tell` may be called with `ctx` for
        // the length of the call, with a name it does not keep, and does not unwind.
        unsafe { (self.tell)(self.ctx, name.as_ptr(), name.len(), done) };
    }
}

/// A binary's code, made: the map, the records and the pc map, and the view of them. Opaque to C.
pub struct Ios32LowerCode {
    made: Option<LoweredCode>,
    error: String,
    view: Ios32LowerCodeView,
}

/// The binary a handle holds, or the words it was refused in.
///
/// # Safety
///
/// `macho` is null or came from `ios32_macho_open`, and lives until this returns.
unsafe fn binary<'h>(macho: *const Ios32Macho) -> Result<&'h MachO<'h>, String> {
    if macho.is_null() {
        return Err("no binary".into());
    }
    // SAFETY: not null, so by the contract above a live handle of the Mach-O module's, which is
    // `handle`'s contract.
    match unsafe { handle(macho) }.parsed() {
        Ok(mo) => Ok(mo),
        Err(e) => Err(e.text().into()),
    }
}

/// # Safety
///
/// As `ios32_lower_code`.
unsafe fn lower_code(
    macho: *const Ios32Macho,
    mutation: Mutation,
    progress: Option<Ios32LowerProgress>,
    ctx: *mut c_void,
) -> *mut Ios32LowerCode {
    // SAFETY: the contract is `binary`'s.
    let made = unsafe { binary(macho) }.map_err(|why| (Ios32LowerStatus::Refused, why)).and_then(|mo| {
        let mut told = progress.map(|tell| Told { tell, ctx });
        ios32_lower::code::lower_code(mo, told.as_mut().map(|t| t as &mut dyn map::Progress), mutation)
            .map_err(|refusal| (Ios32LowerStatus::from(&refusal), refusal.to_string()))
    });
    let (status, error) = match &made {
        Ok(_) => (Ios32LowerStatus::Ok, String::new()),
        Err((status, why)) => (*status, why.clone()),
    };
    let mut out = Box::new(Ios32LowerCode {
        view: Ios32LowerCodeView {
            status,
            error: Ios32MachoBytes { ptr: ptr::null(), len: 0 },
            lo: 0,
            hi: 0,
            code: Ios32LowerWords::NONE,
            thumb: Ios32LowerWords::NONE,
            size4: Ios32LowerWords::NONE,
            unverified: Ios32LowerWords::NONE,
            stats: Ios32LowerStats::default(),
            records: ptr::null(),
            record_count: 0,
            pcmap: ptr::null(),
            pcmap_count: 0,
        },
        made: made.ok(),
        error,
    });
    out.view.error = Ios32MachoBytes { ptr: out.error.as_ptr(), len: out.error.len() };
    if let Some(code) = &out.made {
        let map = &code.map;
        out.view = Ios32LowerCodeView {
            lo: map.lo(),
            hi: map.hi(),
            code: Ios32LowerWords::of(map.code_bits()),
            thumb: Ios32LowerWords::of(map.thumb_bits()),
            size4: Ios32LowerWords::of(map.size4_bits()),
            unverified: Ios32LowerWords::of(map.unverified_bits()),
            stats: map.stats().into(),
            records: code.records.as_ptr(),
            record_count: code.records.len(),
            pcmap: code.pcmap.as_ptr(),
            pcmap_count: code.pcmap.len(),
            ..out.view
        };
    }
    Box::into_raw(out)
}

/// The code of the binary behind `macho`, made: the code map -- the walk from every seed, the
/// sweep of what it did not reach, and what each counted -- the record of every address it
/// recorded, and the pc map. `progress`, where it is not null, is told how far the build has got,
/// with `ctx`. Never null: code that was not made says why in its view.
///
/// # Safety
///
/// `macho` is null or came from `ios32_macho_open` and is not freed during the call; `progress` is
/// null or may be called with `ctx` until this returns, does not keep the name it is handed, and
/// does not unwind.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_code(
    macho: *const Ios32Macho,
    progress: Option<Ios32LowerProgress>,
    ctx: *mut c_void,
) -> *mut Ios32LowerCode {
    // SAFETY: the contract above.
    unsafe { lower_code(macho, mutation(), progress, ctx) }
}

/// The same with a fault committed: the instantiation `m32run --lower-diff --mutate` runs.
///
/// # Safety
///
/// As `ios32_lower_code`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_code_checked(
    macho: *const Ios32Macho,
    mutate: u32,
    progress: Option<Ios32LowerProgress>,
    ctx: *mut c_void,
) -> *mut Ios32LowerCode {
    // SAFETY: the contract above.
    unsafe { lower_code(macho, Mutation::from_number(mutate), progress, ctx) }
}

/// What a build says. Lives as long as the code.
///
/// # Safety
///
/// `code` came from `ios32_lower_code` and has not been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_code_view(code: *const Ios32LowerCode) -> *const Ios32LowerCodeView {
    // SAFETY: by the contract above a live Box of this module's.
    unsafe { &raw const (*code).view }
}

/// Ends a build's code. Null is allowed.
///
/// # Safety
///
/// `code` is null or came from `ios32_lower_code` and has not been freed, and nothing uses it or
/// its view after this.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_code_free(code: *mut Ios32LowerCode) {
    if !code.is_null() {
        // SAFETY: not null, so by the contract above a Box this module leaked and still owns.
        drop(unsafe { Box::from_raw(code) });
    }
}

/// The name `--mutate` takes for the fault of this number, from one: its length, with as much of
/// it as fits written to `name`. Nought past the last.
///
/// # Safety
///
/// `name` is null or names `cap` bytes that can be written.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ios32_lower_mutation(number: u32, name: *mut u8, cap: usize) -> usize {
    let text = usize::try_from(number)
        .ok()
        .and_then(|n| n.checked_sub(1))
        .and_then(|n| Mutation::ALL.get(n))
        .map_or("", |&(_, text)| text);
    // SAFETY: the contract above is `say`'s.
    unsafe { say(text.as_bytes(), name, cap) }
}

#[cfg(test)]
mod tests {
    use ios32_ir::Op;

    use super::*;

    #[test]
    fn a_run_is_lowered_every_set_in_it() {
        // add r0, r1, r2, lsl #3; vadd.i32 q8, q0, q1; vmull.p8 q0, d1, d2, which no form takes; bx lr
        let mut bytes = Vec::new();
        for word in [0xE081_0182u32, 0xF260_0842, 0xF281_0E02, 0xE12F_FF1E] {
            bytes.extend(word.to_le_bytes());
        }
        let mut out = [ios32_lower::record::blank(); 4];
        // SAFETY: sixteen bytes in, room for four records out.
        let got = unsafe { ios32_lower_run(bytes.as_ptr(), bytes.len(), 0x8000, 0, out.as_mut_ptr(), 4) };
        assert_eq!(got, 4);
        assert_eq!(
            [out[0].op, out[1].op, out[2].op, out[3].op],
            [Op::Add as u16, Op::VnAdd as u16, Op::NeonTodo as u16, Op::Bx as u16]
        );
        assert_eq!((out[0].rd, out[0].rn, out[0].rm, out[0].shift_type, out[0].shift_amt), (0, 1, 2, 0, 3));
        // SAFETY: the same, with room for one.
        let got = unsafe { ios32_lower_run(bytes.as_ptr(), bytes.len(), 0x8000, 0, out.as_mut_ptr(), 1) };
        assert_eq!(got, 1);
        // SAFETY: nothing in and nothing out.
        assert_eq!(unsafe { ios32_lower_run(ptr::null(), 0, 0, 1, out.as_mut_ptr(), 4) }, 0);
    }

    #[test]
    fn a_fault_has_a_name_by_its_number() {
        let mut name = [0u8; 32];
        // SAFETY: the buffer is 32 bytes.
        let n = unsafe { ios32_lower_mutation(1, name.as_mut_ptr(), name.len()) };
        assert_eq!(&name[..n], b"adc-flags");
        // SAFETY: null is allowed.
        assert_eq!(unsafe { ios32_lower_mutation(0, ptr::null_mut(), 0) }, 0);
        // SAFETY: null is allowed.
        assert_eq!(unsafe { ios32_lower_mutation(99, ptr::null_mut(), 0) }, 0);
    }

    #[test]
    fn the_numbers_are_listed_with_their_names() {
        assert!(ios32_lower_layout_count() > 100);
        let mut name = [0u8; 64];
        let mut len = 0usize;
        // SAFETY: the buffer is 64 bytes and the length a local.
        let number = unsafe { ios32_lower_layout(1, name.as_mut_ptr(), name.len(), &raw mut len) };
        assert_eq!((number, &name[..len]), (248, &b"sizeof_cs_insn"[..]));
        // SAFETY: null pointers are allowed.
        assert_eq!(unsafe { ios32_lower_layout(usize::MAX, ptr::null_mut(), 0, ptr::null_mut()) }, 0);
    }

    #[test]
    fn the_capstone_linked_opens_and_another_is_refused_in_words() {
        assert_eq!(ios32_lower_capstone_version(), 0x500);
        let mut why = [0u8; 160];
        // SAFETY: the buffer is 160 bytes.
        let n = unsafe { ios32_lower_capstone_refusal(4, 0, why.as_mut_ptr(), why.len()) };
        assert!(String::from_utf8_lossy(&why[..n]).starts_with("the capstone linked is 4.0, "));
        // SAFETY: null is allowed.
        assert_eq!(unsafe { ios32_lower_capstone_refusal(5, 0, ptr::null_mut(), 0) }, 0);
    }

    #[test]
    fn a_decode_is_written_out_flat() {
        // ldr r1, [r6], #-8 and then add r0, r1, r2, lsl #3
        let mut bytes = 0xE416_1008u32.to_le_bytes().to_vec();
        bytes.extend(0xE081_0182u32.to_le_bytes());
        let mut out = vec![flat_zero(); 4];
        // SAFETY: eight bytes in, room for four out.
        let got = unsafe { ios32_lower_decode(bytes.as_ptr(), bytes.len(), 0x4000, 0, 0, out.as_mut_ptr(), 4) };
        assert_eq!(got, 2);
        let (load, add) = (&out[0], &out[1]);
        assert_eq!((load.size, load.address, load.has_detail, load.op_count), (4, 0x4000, 1, 3));
        assert_eq!(&load.mnemonic[..load.mnemonic_len as usize], b"ldr");
        assert_eq!((load.ops[2].kind, load.ops[2].word, load.ops[2].subtracted), (2, 8, 1));
        assert_eq!((load.ops[1].kind, load.ops[1].index, load.ops[1].disp), (3, 0, 0));
        assert_eq!(&add.op_str[..add.op_str_len as usize], b"r0, r1, r2, lsl #3");
        assert_eq!((add.ops[2].shift_kind, add.ops[2].shift_value, add.address), (2, 3, 0x4004));
        assert!(add.op_str[add.op_str_len as usize..].iter().all(|&b| b == 0));
    }

    #[test]
    fn code_of_no_binary_says_why_in_the_readers_words() {
        let junk = [0u8; 8];
        // SAFETY: eight bytes that outlive the handle, which is freed below.
        let macho = unsafe { crate::macho::ios32_macho_open(junk.as_ptr(), junk.len()) };
        for (handle, want) in [(macho.cast_const(), &b"file too small to be Mach-O"[..]), (ptr::null(), b"no binary")] {
            // SAFETY: a handle of ios32_macho_open's or null, live for the call; no progress.
            let code = unsafe { ios32_lower_code(handle, None, ptr::null_mut()) };
            // SAFETY: the code is live until it is freed below, and its view with it.
            let view = unsafe { &*ios32_lower_code_view(code) };
            // SAFETY: the error's bytes are the code's, which is live.
            let error = unsafe { slice::from_raw_parts(view.error.ptr, view.error.len) };
            assert_eq!(
                (view.status, error, view.code.count, view.record_count),
                (Ios32LowerStatus::Refused, want, 0, 0)
            );
            // SAFETY: the code came from ios32_lower_code and nothing uses it after this.
            unsafe { ios32_lower_code_free(code) };
        }
        // SAFETY: the handle came from ios32_macho_open, and nothing made of it is left.
        unsafe { crate::macho::ios32_macho_free(macho) };
    }

    fn flat_zero() -> FlatInstruction {
        FlatInstruction {
            id: 0,
            size: 0,
            address: 0,
            has_detail: 0,
            cc: 0,
            update_flags: 0,
            writeback: 0,
            op_count: 0,
            mnemonic_len: 0,
            op_str_len: 0,
            reserved: 0,
            mnemonic: [0; 32],
            op_str: [0; 160],
            ops: [FlatOperand::default(); 36],
        }
    }
}
