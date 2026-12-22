//! Stand-ins: host code that answers for a guest function, and answers here, inside the loop.
//!
//! What a stand-in is and why it may exist is told in `core/include/ios32/standins.h`, which keeps the
//! numbers (`StandinId`) and the lists the image builders match functions by. Four of the five are
//! answered here: the Haar cascade's node walk, the bilinear row resample, a culling test of a box
//! against planes and a hash table's lookup of an int key. Each needs nothing but the registers and
//! guest memory, so the loop that arrives at
//! the function's entry answers it and goes on, where it used to stop, hand the arrival to the C++
//! (`rustArrive`), have the C++ run it and come back. The fourth, stb_image's inflate, returns a block
//! of the guest's own heap, which is the bridge's and C++ (`GuestHeap`); an arrival at it is still the
//! host's, and its counts are kept here with the others ([`counted`]).
//!
//! What each promises is the guest function's answer to the bit, so the arithmetic is the guest's:
//! single precision, each product rounded before the sum it goes into (armv7's VMLA rounds twice;
//! Rust never contracts a multiply and an add into one, and nothing here asks it to), integer work
//! in 32 bits that wraps and truncates. A read goes through the listed loads of the `memory` module,
//! so a wild pointer faults where the guest's own copy would have and comes back as a fault; a
//! write is reported to a memory watch first, as `GuestMemory::write` reports one.
//!
//! The process's state of the stand-ins is here too: whether they are on (`IOS32_NO_STANDINS`), the
//! heap the session published, how many an image asked for, and how many calls each answered.

use core::ffi::{c_char, c_void};
use core::ptr;
use core::sync::atomic::{AtomicPtr, AtomicU32, AtomicU64, Ordering};
use std::sync::OnceLock;

use crate::Interpreter;
use crate::floating_point;
use crate::memory;
pub use crate::memory::Fault;
use crate::state::Cpu;

/// `StandinId::StbiZlibDecodeMallocGuesssize`: the C++'s, for the guest's heap.
pub const STBI_ZLIB_DECODE: u32 = 1;
/// `StandinId::IcvEvalHidHaarClassifier`.
pub const HAAR_EVAL: u32 = 2;
/// `StandinId::BilinearRowResample`.
pub const ROW_RESAMPLE: u32 = 3;
/// `StandinId::IntersectAabbPlaneBounds`.
pub const PLANE_BOUNDS: u32 = 4;
/// `StandinId::DenseHashFindInt`.
pub const HASH_FIND: u32 = 5;

/// How many numbers the counts have room for: `StandinId` is a byte's worth and five are used.
const IDS: usize = 8;

static CALLS: [AtomicU64; IDS] = [const { AtomicU64::new(0) }; IDS];
static BYTES: [AtomicU64; IDS] = [const { AtomicU64::new(0) }; IDS];
static REGISTERED: AtomicU32 = AtomicU32::new(0);
static HEAP: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());

/// How many calls stand-in `id` has answered.
pub fn calls(id: u32) -> u64 {
    CALLS.get(id as usize).map_or(0, |c| c.load(Ordering::Relaxed))
}

/// How many bytes stand-in `id` has made: the inflate's output, the cascade's nodes, the resample's
/// rows.
pub fn bytes(id: u32) -> u64 {
    BYTES.get(id as usize).map_or(0, |c| c.load(Ordering::Relaxed))
}

/// One call of stand-in `id` answered, which made `made` of what it counts.
pub fn counted(id: u32, made: u64) {
    if let (Some(c), Some(b)) = (CALLS.get(id as usize), BYTES.get(id as usize)) {
        c.fetch_add(1, Ordering::Relaxed);
        b.fetch_add(made, Ordering::Relaxed);
    }
}

fn added(id: u32, made: u64) {
    if let Some(b) = BYTES.get(id as usize) {
        b.fetch_add(made, Ordering::Relaxed);
    }
}

/// `n` more stand-ins an interpreter took from its images.
pub fn note_registered(n: u32) {
    REGISTERED.fetch_add(n, Ordering::Relaxed);
}

/// How many stand-ins interpreters have taken: printed whenever it is not nought, nought calls
/// answered included, because nought is the answer that matters.
pub fn registered() -> u32 {
    REGISTERED.load(Ordering::Relaxed)
}

/// The guest heap the session published, the one its malloc uses: a `GuestHeap*`, which only the
/// C++ reads. Null when there is no session, and then no stand-in runs: the guest's own function
/// does, as before any of this existed.
pub fn heap() -> *mut c_void {
    HEAP.load(Ordering::Acquire)
}

/// Publishes the session's heap, or takes it away with null.
pub fn set_heap(heap: *mut c_void) {
    HEAP.store(heap, Ordering::Release);
}

unsafe extern "C" {
    fn getenv(name: *const c_char) -> *const c_char;
    fn strtoull(s: *const c_char, end: *mut *mut c_char, base: i32) -> u64;
}

/// The environment's word for `name`, read as C reads it.
fn environment(name: &core::ffi::CStr) -> Option<&'static core::ffi::CStr> {
    // SAFETY: a NUL-terminated name; what getenv answers is null or the environment's own string,
    // which nothing here changes or frees.
    let v = unsafe { getenv(name.as_ptr()) };
    // SAFETY: not null, so a NUL-terminated string of the environment's.
    (!v.is_null()).then(|| unsafe { core::ffi::CStr::from_ptr(v) })
}

/// Whether stand-ins are on: `IOS32_NO_STANDINS` set to anything but `0` turns them all off, so that
/// one binary runs both ways. Read once, at the first question.
pub fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| environment(c"IOS32_NO_STANDINS").is_none_or(|v| v.to_bytes() == b"0"))
}

/// What one answered call is charged against the slice, as a compiled body is: `IOS32_CHARGE`, read
/// by `strtoull` as `kCompiledStepCharge` in `core/src/interpreter.cpp` reads it, or 400.
pub fn charge() -> u64 {
    static CHARGE: OnceLock<u64> = OnceLock::new();
    *CHARGE.get_or_init(|| match environment(c"IOS32_CHARGE") {
        // SAFETY: a NUL-terminated string, and a null end pointer, which strtoull allows.
        Some(v) => unsafe { strtoull(v.as_ptr(), ptr::null_mut(), 10) },
        None => 400,
    })
}

/// Where a stand-in's writes are reported: the memory watch's bounds, and its report. A write the
/// watch covers is told before it is made, as `GuestMemory::write` tells it.
pub struct Watch {
    pub lo: *const u32,
    pub hi: *const u32,
    pub stored: Option<unsafe extern "C" fn(addr: u32, size: u32, value: u64)>,
}

impl Watch {
    /// One word stored, reported first if the watch covers it.
    ///
    /// # Safety
    ///
    /// `base` is a guest window's base; `lo` and `hi` point at the process's watch bounds.
    #[inline(always)]
    unsafe fn store(&self, base: *mut u8, addr: u32, value: u32) -> Result<(), Fault> {
        // SAFETY: the process's watch bounds, alive for the process; a racing write is a word.
        let (lo, hi) = unsafe { (self.lo.read_volatile(), self.hi.read_volatile()) };
        if addr >= lo
            && addr < hi
            && let Some(stored) = self.stored
        {
            // SAFETY: the host's report, which takes no state.
            unsafe { stored(addr, 4, u64::from(value)) };
        }
        // SAFETY: by the contract above.
        unsafe { memory::st32(base, addr, value) }
    }
}

/// Runs stand-in `id` against `cpu` over the window at `base`, as the guest function would leave
/// them: its arguments in r0-r3 and its answer in r0, and the rest of the registers as the guest's
/// own code leaves them -- untouched, for the cascade and the resample. The pc is left at the
/// address the function returns to, which is lr as the call found it, and the caller makes the
/// return from there: lr itself is the function's to leave, and the plane test leaves a pointer of
/// its own in it. `Ok(true)` answered, and counted; `Ok(false)` declined, with nothing written --
/// this host has no such stand-in here, there is no session, or the stand-in will not answer this
/// call -- and the guest's own function is to run; a fault, with the registers untouched and
/// whatever the resample had written of its row, the plane test of its two pushed words or the hash
/// lookup of its stack words and its iterator, before it.
///
/// # Safety
///
/// `base` is a guest window's base (see the `memory` module), and the process's fault handler is the
/// one that knows the listed accesses. The watch's pointers are the process's bounds.
pub unsafe fn answer(id: u32, cpu: &mut Cpu, base: *mut u8, watch: &Watch) -> Result<bool, Fault> {
    if heap().is_null() {
        return Ok(false);
    }
    // SAFETY: by the contract above, handed on.
    let answered = unsafe { run(id, cpu, base, watch)? };
    if answered && let Some(c) = CALLS.get(id as usize) {
        c.fetch_add(1, Ordering::Relaxed);
    }
    Ok(answered)
}

/// [`answer`] with no session asked about and nothing counted: what a test holds to the guest's
/// answers.
///
/// # Safety
///
/// As [`answer`].
pub unsafe fn run(id: u32, cpu: &mut Cpu, base: *mut u8, watch: &Watch) -> Result<bool, Fault> {
    // A stand-in is the guest's function, and one written as the language's own float
    // arithmetic answers under the guest's mode: put in, where the run has not yet.
    crate::fp_mode::live_if_pending(&mut cpu.fpscr);
    let back = cpu.r[14];
    // SAFETY: by the contract above, handed on.
    let answered = unsafe {
        match id {
            HAAR_EVAL => haar(cpu, base)?,
            ROW_RESAMPLE => resample(cpu, base, watch)?,
            PLANE_BOUNDS => plane_bounds(cpu, base, watch)?,
            HASH_FIND => hash_find(cpu, base, watch)?,
            _ => false,
        }
    };
    if answered {
        cpu.r[15] = back;
    }
    Ok(answered)
}

/// The stand-in of the function at `pc`, if the interpreter has one there and this side answers it.
/// Answers it: `Some(Ok(()))` with r0 the answer and the pc the address the function returns to,
/// thumb bit and all, with nothing yet done about the return, `Some(Err)`
/// for a fault, and `None` for every other arrival -- no stand-in there, one that is the C++'s, or one
/// that declined -- which the host is then asked about, as it always was.
///
/// # Safety
///
/// As [`answer`], of `cx`'s window and its watch; and `cx.standins` has `cx.standin_count` entries.
#[cold]
#[inline(never)]
pub(crate) unsafe fn in_loop(cx: &mut Interpreter, pc: u32) -> Option<Result<(), Fault>> {
    let even = pc & !1;
    let mut id = 0;
    let mut k = 0;
    while k < cx.standin_count {
        // SAFETY: k < standin_count.
        let s = unsafe { *cx.standins.add(k as usize) };
        if s.addr == even {
            id = s.id;
            break;
        }
        k = k.wrapping_add(1);
    }
    if id != HAAR_EVAL && id != ROW_RESAMPLE && id != PLANE_BOUNDS && id != HASH_FIND {
        return None;
    }
    // SAFETY: `host` is null or the interpreter's callbacks.
    let stored = unsafe { cx.host.as_ref() }.map(|h| h.stored);
    let watch = Watch { lo: cx.mwatch_lo, hi: cx.mwatch_hi, stored };
    let base = cx.base;
    // SAFETY: the caller's contract.
    match unsafe { answer(id, &mut cx.cpu, base, &watch) } {
        Ok(true) => Some(Ok(())),
        Ok(false) => None,
        Err(fault) => Some(Err(fault)),
    }
}

// ---------------------------------------------------------------- the cascade
//
// One node walk of one Haar classifier: OpenCV's Viola-Jones cascade, as one vendored copy of it
// compiled (see `StandinId::IcvEvalHidHaarClassifier`). Read off its instructions:
//
//     idx = 0
//     do {
//         node = classifier->node + idx        // 76 bytes each
//         acc  = w0 * (float)(a0 - a1 - a2 + a3)
//         acc += w1 * (float)(b0 - b1 - b2 + b3)
//         if (rect2.p0) acc += w2 * (float)(c0 - c1 - c2 + c3)
//         sq = acc * acc; if (acc < 0) sq = -sq
//         idx = sq < node->threshold * vnf ? node->left : node->right
//     } while (idx > 0)
//     return classifier->alpha[-idx]
//
// Each aN is a word of the integral image, read through one of four corner pointers the node
// carries, at the same offset. It is pure -- it writes r0 and nothing else, at the very end -- so
// declining is safe at any point, and it is single precision all the way: the sums are converted
// with vcvt.f32.s32 and the weights, the square and the threshold product are single.

/// The function's bytes, and their FNV-1a: `kHaarEvalBytes` and `kHaarEvalHash` of
/// `core/include/ios32/standins.h`, which a test holds these to. The name chooses the candidate and
/// the code proves its offsets are the ones read here.
pub const HAAR_EVAL_BYTES: u32 = 0x14c;
pub const HAAR_EVAL_HASH: u64 = 0x61af_2d6d_679a_3080;
const NODE_STRIDE: u32 = 76;
/// Corner pointers at +0, +4, +8, +12 and the weight at +16, three times over.
const RECT: [u32; 3] = [0, 20, 40];
const WEIGHT: u32 = 16;
const THRESHOLD: u32 = 64;
const LEFT: u32 = 68;
const RIGHT: u32 = 72;
/// A tree, so the walk ends; a malformed one is declined rather than walked for ever.
const MAX_DEPTH: u64 = 256;

/// The one address proven to be the function this side read, and the one proven not to be.
static HAAR_OK: AtomicU32 = AtomicU32::new(0);
static HAAR_BAD: AtomicU32 = AtomicU32::new(0);

/// FNV-1a over bytes: `ios32_image::writer::code_hash`, which the image builders match functions by.
pub fn code_hash(code: &[u8]) -> u64 {
    code.iter().fold(0xcbf2_9ce4_8422_2325, |h, &b| (h ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3))
}

/// Whether the code at `entry` is the build of the cascade this side read: hashed at the first call
/// at an address, and the answer kept. A function that cannot be read whole is not.
///
/// # Safety
///
/// As [`answer`].
unsafe fn haar_code_is_ours(base: *mut u8, entry: u32) -> bool {
    if entry == 0 {
        return false;
    }
    if HAAR_OK.load(Ordering::Relaxed) == entry {
        return true;
    }
    if HAAR_BAD.load(Ordering::Relaxed) == entry {
        return false;
    }
    let mut code = [0u8; HAAR_EVAL_BYTES as usize];
    let mut reachable = true;
    for (at, byte) in (entry..).zip(code.iter_mut()) {
        // SAFETY: by the contract above; a byte that cannot be read is a fault answered, not a jump.
        match unsafe { memory::ld8(base, at) } {
            Ok(b) => *byte = b,
            Err(Fault) => {
                reachable = false;
                break;
            }
        }
    }
    let h = if reachable { code_hash(&code) } else { 0 };
    let ours = reachable && h == HAAR_EVAL_HASH;
    (if ours { &HAAR_OK } else { &HAAR_BAD }).store(entry, Ordering::Relaxed);
    // The hash is printed on a mismatch and not only the verdict: a build this side has not read is
    // a thing somebody may want to go and read, and the number is what a new constant would be.
    if ours {
        eprintln!(
            "ios32: standin: icvEvalHidHaarClassifier at {entry:#x} is the build this side read; the cascade runs here"
        );
    } else {
        let what = if reachable { "a build this side has not read" } else { "not all mapped" };
        eprintln!(
            "ios32: standin: icvEvalHidHaarClassifier at {entry:#x} is {what} ({h:016x}, wanted {HAAR_EVAL_HASH:016x}); the guest's own copy runs, exactly as before"
        );
    }
    ours
}

/// p0 - p1 - p2 + p3, each read at the same offset into the integral image, in 32 bits.
///
/// # Safety
///
/// As [`answer`].
#[inline(always)]
unsafe fn rect_sum(base: *mut u8, rect: u32, off: u32) -> Result<i32, Fault> {
    // SAFETY: by the contract above, for each read.
    unsafe {
        let p0 = memory::ld32(base, rect)?;
        let p1 = memory::ld32(base, rect.wrapping_add(4))?;
        let p2 = memory::ld32(base, rect.wrapping_add(8))?;
        let p3 = memory::ld32(base, rect.wrapping_add(12))?;
        let step = off.wrapping_mul(4);
        let a = memory::ld32(base, p0.wrapping_add(step))? as i32;
        let b = memory::ld32(base, p1.wrapping_add(step))? as i32;
        let c = memory::ld32(base, p2.wrapping_add(step))? as i32;
        let d = memory::ld32(base, p3.wrapping_add(step))? as i32;
        Ok(a.wrapping_sub(b).wrapping_sub(c).wrapping_add(d))
    }
}

/// A single at `at`.
///
/// # Safety
///
/// As [`answer`].
#[inline(always)]
unsafe fn single(base: *mut u8, at: u32) -> Result<f32, Fault> {
    // SAFETY: by the contract above.
    Ok(f32::from_bits(unsafe { memory::ld32(base, at)? }))
}

/// The weight of a rectangle times its sum, the product rounded to a single as VMUL rounds it.
///
/// # Safety
///
/// As [`answer`].
#[inline(always)]
unsafe fn weighted(base: *mut u8, rect: u32, off: u32) -> Result<f32, Fault> {
    // SAFETY: by the contract above; the weight is read before the sum, as the C++ read it.
    unsafe {
        let w = single(base, rect.wrapping_add(WEIGHT))?;
        Ok(w * rect_sum(base, rect, off)? as f32)
    }
}

/// The cascade, for the build `cpu.r[15]` was proven to be. Declines with nothing written.
///
/// # Safety
///
/// As [`answer`].
unsafe fn haar(cpu: &mut Cpu, base: *mut u8) -> Result<bool, Fault> {
    // SAFETY: by the contract above.
    if !unsafe { haar_code_is_ours(base, cpu.r[15]) } {
        return Ok(false);
    }
    // SAFETY: by the contract above.
    unsafe { haar_walk(cpu, base) }
}

/// The walk itself, with the code taken as proven: what a test holds to the C++'s answers.
///
/// # Safety
///
/// As [`answer`].
pub unsafe fn haar_walk(cpu: &mut Cpu, base: *mut u8) -> Result<bool, Fault> {
    let classifier = cpu.r[0];
    if classifier == 0 {
        return Ok(false);
    }
    let vnf = f32::from_bits(cpu.r[1]);
    let off = cpu.r[2];
    // SAFETY: by the contract above, for every read of the walk.
    unsafe {
        let nodes = memory::ld32(base, classifier.wrapping_add(4))?;
        let mut idx: i32 = 0;
        let mut depth = 0u64;
        while depth < MAX_DEPTH {
            let node = nodes.wrapping_add((idx as u32).wrapping_mul(NODE_STRIDE));
            // Two roundings an accumulation, the product's and the sum's: see the module's head.
            let mut acc = weighted(base, node.wrapping_add(RECT[0]), off)?;
            acc += weighted(base, node.wrapping_add(RECT[1]), off)?;
            // The third rectangle is optional, and its absence is a null first corner: the guest's
            // own copy branches on exactly this word.
            if memory::ld32(base, node.wrapping_add(RECT[2]))? != 0 {
                acc += weighted(base, node.wrapping_add(RECT[2]), off)?;
            }
            // sign(acc) * acc^2 against threshold * vnf. NaN compares false and takes the right
            // child, as the guest's vcmpe/bpl pair does.
            let mut sq = acc * acc;
            if acc < 0.0 {
                sq = -sq;
            }
            let t = single(base, node.wrapping_add(THRESHOLD))? * vnf;
            idx = memory::ld32(base, node.wrapping_add(if sq < t { LEFT } else { RIGHT }))? as i32;
            if idx <= 0 {
                let alpha = memory::ld32(base, classifier.wrapping_add(8))?;
                cpu.r[0] = memory::ld32(base, alpha.wrapping_add((idx.wrapping_neg() as u32).wrapping_mul(4)))?;
                added(HAAR_EVAL, depth.wrapping_add(1));
                return Ok(true);
            }
            depth = depth.wrapping_add(1);
        }
    }
    // A tree that did not end. Nothing has been written.
    static SAID: AtomicU32 = AtomicU32::new(0);
    if SAID.fetch_add(1, Ordering::Relaxed) < 4 {
        eprintln!(
            "ios32: standin: icvEvalHidHaarClassifier walked {MAX_DEPTH} nodes without reaching a leaf; the guest's own copy runs this call"
        );
    }
    Ok(false)
}

// ------------------------------------------------------------- the row resample
//
// One scanline of a bilinear resample in 16.16 fixed point (see `StandinId::BilinearRowResample`):
//
//     void resample_row(const Format* f, Params* p)
//
//     Format (r0), four channels, each (lo, in, mask), laid out 1, 0, 3, 2:
//         +0x00 lo1 in1 mask1   +0x0c lo0 in0 mask0   +0x18 lo3 in3 mask3   +0x24 lo2 in2 mask2
//     Params (r1): +0x00 dst  +0x04 row0  +0x08 row1  +0x0c count  +0x10 x  +0x14 dx  +0x18 fy
//
//     for (; count; --count, x += dx) {
//         ix = x >> 16; fx = x & 0xffff;
//         for each channel c, in the order 0, 1, 2, 3:
//             a, b = chan(row0[ix]), chan(row0[ix+1]); d, e = chan(row1[ix]), chan(row1[ix+1])
//             top = (b*fx + a*(0x10000-fx)) >> 16
//             bot = (e*fx + d*(0x10000-fx)) >> 16
//             v   = (fy*bot + (0x10000-fy)*top) >> 16
//             out |= ((v >> lo) << in) & mask
//         *dst++ = out;
//     }
//
// where chan(px) = uxtb((px >> in) << lo). Every product fits in 32 bits, and the arithmetic is
// 32-bit and truncating throughout; a shift by 32 or more is taken modulo 32, as the host's
// register shift takes it and the C++ this was written from compiled to. Nothing is written back
// into the caller's struct: the guest keeps the counters in stack slots.

/// A row longer than this is no scanline, and is declined.
const MAX_PIXELS: u32 = 1 << 20;

#[inline(always)]
fn channel(px: u32, sh_in: u32, lo: u32) -> u32 {
    u32::from(px.wrapping_shr(sh_in).wrapping_shl(lo) as u8)
}

/// The resample. Declines, with nothing written, only on arguments the guest's own copy would have
/// faulted on, or a count that is no row.
///
/// # Safety
///
/// As [`answer`].
pub unsafe fn resample(cpu: &mut Cpu, base: *mut u8, watch: &Watch) -> Result<bool, Fault> {
    let (fmt, par) = (cpu.r[0], cpu.r[1]);
    if fmt == 0 || par == 0 {
        return Ok(false);
    }
    // SAFETY: by the contract above, for every access.
    unsafe {
        let rd = |at: u32| memory::ld32(base, at);
        let mut count = rd(par.wrapping_add(0x0c))?;
        if count == 0 {
            return Ok(true);
        }
        if count > MAX_PIXELS {
            return Ok(false);
        }
        // (lo, in, mask), in the order the guest reads them, which is not the order they are laid
        // out in.
        let mut chan = [[0u32; 3]; 4];
        for (c, at) in chan.iter_mut().zip([0x0c, 0x00, 0x24, 0x18]) {
            for (field, k) in c.iter_mut().zip(0u32..) {
                *field = rd(fmt.wrapping_add(at).wrapping_add(k.wrapping_mul(4)))?;
            }
        }
        let mut dst = rd(par)?;
        let row0 = rd(par.wrapping_add(0x04))?;
        let row1 = rd(par.wrapping_add(0x08))?;
        let mut x = rd(par.wrapping_add(0x10))?;
        let dx = rd(par.wrapping_add(0x14))?;
        let fy = rd(par.wrapping_add(0x18))?;
        let ny = 0x10000u32.wrapping_sub(fy);
        while count != 0 {
            let off = (x & 0xffff_0000) >> 14;
            let fx = x & 0xffff;
            let nx = 0x10000u32.wrapping_sub(fx);
            let p00 = rd(row0.wrapping_add(off))?;
            let p01 = rd(row0.wrapping_add(off).wrapping_add(4))?;
            let p10 = rd(row1.wrapping_add(off))?;
            let p11 = rd(row1.wrapping_add(off).wrapping_add(4))?;
            let mut out = 0u32;
            for [lo, sh_in, mask] in chan {
                let top =
                    channel(p01, sh_in, lo).wrapping_mul(fx).wrapping_add(channel(p00, sh_in, lo).wrapping_mul(nx))
                        >> 16;
                let bot =
                    channel(p11, sh_in, lo).wrapping_mul(fx).wrapping_add(channel(p10, sh_in, lo).wrapping_mul(nx))
                        >> 16;
                let v = fy.wrapping_mul(bot).wrapping_add(ny.wrapping_mul(top)) >> 16;
                out |= v.wrapping_shr(lo).wrapping_shl(sh_in) & mask;
            }
            watch.store(base, dst, out)?;
            dst = dst.wrapping_add(4);
            x = x.wrapping_add(dx);
            count = count.wrapping_sub(1);
        }
    }
    added(ROW_RESAMPLE, 1);
    Ok(true)
}

// ----------------------------------------------------------------- the plane test
//
// Whether a box lies inside every one of a run of planes (see `StandinId::IntersectAabbPlaneBounds`):
//
//     bool IntersectAABBPlaneBounds(const AABB& box, const Plane* p, int count)
//
//     box (r0): centre x y z, then extents x y z          p (r1): normal x y z, distance; 16 bytes
//
//     for (i = 0; i < count; ++i, ++p) {
//         dist = ((n.x * c.x + n.y * c.y) + n.z * c.z) + p.d
//         rad  = (e.x * |n.x| + e.y * |n.y|) + e.z * |n.z|
//         if (dist + rad < 0) return false;
//     }
//     return true;
//
// One build's instructions, which are ARM and do the arithmetic of singles with NEON on D registers:
// two lanes each, the upper one whatever the register held before, which the products and sums
// carry along beside the answer. So what is here is those instructions one by one over d0-d6, the
// upper lanes included. Each lane of a product or a sum is the host's scalar instruction for it,
// with its operands where the guest's instruction has them: the loop's NEON is the host's vector
// instruction, which does to each lane what the scalar one does to its one -- the same FPCR, the
// same NaN chosen of two -- so a NaN, a denormal and a nought's sign come out as the loop's do, and
// the lanes stay in the host's registers. |n| is a VCMPE with nought and a VNEG of the whole
// register when it is below: a NaN and -0 keep their signs, and the upper lane is negated with the
// lower. Nothing is written but the two words the function pushes; what a caller can read after it
// -- r0, r1, r3, r12, lr (a pointer into the planes, which the function does not put back), the
// flags of the CPU and of FPSCR, d0-d6 -- is left as the guest's code leaves it, and the arguments
// are read where the guest reads them, the box's six singles again for every plane.

/// More planes than this is no culling, and is declined: the guest's own copy runs it, in slices.
const MAX_PLANES: i32 = 1 << 20;

/// d0-d6 as two lanes each: `lo[k]` is s(2k) and `hi[k]` s(2k+1).
struct Lanes {
    lo: [f32; 7],
    hi: [f32; 7],
}

impl Lanes {
    /// Lane `k` of `lanes`: always one of the seven, the numbers being the instructions' own.
    #[inline(always)]
    fn of(lanes: &[f32; 7], k: usize) -> f32 {
        lanes.get(k).copied().unwrap_or(0.0)
    }

    #[inline(always)]
    fn put(lanes: &mut [f32; 7], k: usize, v: f32) {
        if let Some(lane) = lanes.get_mut(k) {
            *lane = v;
        }
    }

    /// VMUL.F32 Dd, Dn, Dm.
    #[inline(always)]
    fn vmul(&mut self, d: usize, n: usize, m: usize) {
        let lo = floating_point::mul32(Self::of(&self.lo, n), Self::of(&self.lo, m));
        Self::put(&mut self.lo, d, lo);
        let hi = floating_point::mul32(Self::of(&self.hi, n), Self::of(&self.hi, m));
        Self::put(&mut self.hi, d, hi);
    }

    /// VADD.F32 Dd, Dn, Dm.
    #[inline(always)]
    fn vadd(&mut self, d: usize, n: usize, m: usize) {
        let lo = floating_point::add32(Self::of(&self.lo, n), Self::of(&self.lo, m));
        Self::put(&mut self.lo, d, lo);
        let hi = floating_point::add32(Self::of(&self.hi, n), Self::of(&self.hi, m));
        Self::put(&mut self.hi, d, hi);
    }

    /// VNEG.F32 Dd, Dd: both signs turned, whatever the rest is.
    #[inline(always)]
    fn vneg(&mut self, d: usize) {
        let lo = f32::from_bits(Self::of(&self.lo, d).to_bits() ^ 0x8000_0000);
        Self::put(&mut self.lo, d, lo);
        let hi = f32::from_bits(Self::of(&self.hi, d).to_bits() ^ 0x8000_0000);
        Self::put(&mut self.hi, d, hi);
    }

    /// VCMPE.F32 of Dd's lower lane with nought, as FPSCR's N, Z, C and V: widened to a double and
    /// compared as `vfp::fp_compare` compares, unordered being C and V.
    #[inline(always)]
    fn vcmpe_zero(&self, d: usize) -> [bool; 4] {
        match floating_point::widen(Self::of(&self.lo, d)).partial_cmp(&0.0) {
            None => [false, false, true, true],
            Some(core::cmp::Ordering::Equal) => [false, true, true, false],
            Some(core::cmp::Ordering::Less) => [true, false, false, false],
            Some(core::cmp::Ordering::Greater) => [false, false, true, false],
        }
    }
}

/// The plane test. Declines, with nothing written, only a count that is no culling.
///
/// # Safety
///
/// As [`answer`].
pub unsafe fn plane_bounds(cpu: &mut Cpu, base: *mut u8, watch: &Watch) -> Result<bool, Fault> {
    let (aabb, count) = (cpu.r[0], cpu.r[2] as i32);
    if count > MAX_PLANES {
        return Ok(false);
    }
    let sp = cpu.r[13];
    let mut d = Lanes { lo: [0.0; 7], hi: [0.0; 7] };
    for ((lo, hi), &whole) in d.lo.iter_mut().zip(d.hi.iter_mut()).zip(cpu.d.iter()) {
        *lo = f32::from_bits(whole as u32);
        *hi = f32::from_bits((whole >> 32) as u32);
    }
    let mut fp = [cpu.fp_n != 0, cpu.fp_z != 0, cpu.fp_c != 0, cpu.fp_v != 0];
    let mut lr = cpu.r[14];
    // r1 is the plane's third word, r3 the index, as the guest keeps them.
    let mut r1 = cpu.r[1].wrapping_add(8);
    let mut i: i32 = 0;
    let mut inside = true;
    // SAFETY: by the contract above, for every access.
    unsafe {
        // push {r7, lr}, the lower address first.
        watch.store(base, sp.wrapping_sub(8), cpu.r[7])?;
        watch.store(base, sp.wrapping_sub(4), lr)?;
        let rd = |at: u32| -> Result<f32, Fault> { Ok(f32::from_bits(memory::ld32(base, at)?)) };
        while i < count {
            let p = r1.wrapping_sub(8);
            lr = r1.wrapping_sub(4);
            d.lo[0] = rd(aabb)?; //                     vldr s0, [r12]
            d.lo[1] = rd(aabb.wrapping_add(4))?; //     vldr s2, [r12, #4]
            d.lo[6] = rd(p)?; //                        vldr s12, [r0]
            d.lo[5] = rd(lr)?; //                       vldr s10, [lr]
            d.vmul(0, 6, 0);
            d.vmul(1, 5, 1);
            d.lo[2] = rd(aabb.wrapping_add(8))?; //     vldr s4, [r12, #8]
            d.lo[3] = rd(r1)?; //                       vldr s6, [r1]
            let x = d.vcmpe_zero(6);
            d.vmul(2, 3, 2);
            d.lo[4] = rd(r1.wrapping_add(4))?; //       vldr s8, [r1, #4]
            d.vadd(0, 0, 1);
            d.vadd(0, 0, 2);
            if x[0] {
                d.vneg(6);
            }
            if d.vcmpe_zero(5)[0] {
                d.vneg(5);
            }
            if d.vcmpe_zero(3)[0] {
                d.vneg(3);
            }
            d.lo[1] = rd(aabb.wrapping_add(12))?; //    vldr s2, [r12, #12]
            d.vadd(0, 0, 4);
            d.lo[2] = rd(aabb.wrapping_add(16))?; //    vldr s4, [r12, #16]
            d.vmul(1, 1, 6);
            d.vmul(2, 2, 5);
            d.lo[4] = rd(aabb.wrapping_add(20))?; //    vldr s8, [r12, #20]
            d.vmul(3, 4, 3);
            r1 = r1.wrapping_add(16);
            d.vadd(1, 1, 2);
            d.vadd(1, 1, 3);
            d.vadd(0, 0, 1);
            // The three compares before this one set FPSCR's flags too, and this one's are what
            // is left of them.
            fp = d.vcmpe_zero(0);
            if fp[0] {
                inside = false;
                break;
            }
            i = i.wrapping_add(1);
        }
    }
    // Every access is made; now the registers. The CPU's flags are the last VMRS's where a plane
    // said no, and the loop's last `cmp r3, r2` where none did.
    let [n, z, c, v] = if inside {
        let (a, b) = (i as u32, count as u32);
        let diff = a.wrapping_sub(b);
        [diff >> 31 != 0, diff == 0, a >= b, ((a ^ b) & (a ^ diff)) >> 31 != 0]
    } else {
        fp
    };
    cpu.r[0] = u32::from(inside);
    cpu.r[1] = r1;
    cpu.r[3] = i as u32;
    cpu.r[12] = aabb;
    cpu.r[14] = lr;
    for ((whole, lo), hi) in cpu.d.iter_mut().zip(d.lo).zip(d.hi) {
        *whole = (u64::from(hi.to_bits()) << 32) | u64::from(lo.to_bits());
    }
    (cpu.n, cpu.z, cpu.c, cpu.v) = (u8::from(n), u8::from(z), u8::from(c), u8::from(v));
    (cpu.fp_n, cpu.fp_z, cpu.fp_c, cpu.fp_v) = (u8::from(fp[0]), u8::from(fp[1]), u8::from(fp[2]), u8::from(fp[3]));
    added(PLANE_BOUNDS, u64::from(i as u32).wrapping_add(u64::from(!inside)));
    Ok(true)
}

// ----------------------------------------------------------------- the hash lookup
//
// google::dense_hash_map<int, V>::find, as one build of a game engine compiled it (see
// `StandinId::DenseHashFindInt`). Three ARM functions lie end to end: find_position at the entry
// less 0x164, the iterator's advance past empty and deleted buckets at the entry less 0x64, and
// find, the one matched, which calls both with a relative BL:
//
//     void find(iterator* it, const dense_hashtable* ht, const int* key)
//
//     ht: +0x04 num_deleted  +0x08 use_deleted, a byte  +0x0c the deleted key  +0x14 the empty key
//         +0x1c the buckets  +0x20 how many  +0x24 num_elements;  a bucket is the key, then the value
//
//     if (num_elements == num_deleted) { *it = {ht, end, end}; advance(it); return; }
//     h = Jenkins' 32-bit mix of *key; probes = 0; insert = -1;
//     for (;;) {                                                       // find_position
//         h &= how_many - 1;
//         if (bucket[h].key == empty) { pair = {-1, insert == -1 ? h : insert}; break; }
//         if (use_deleted && num_deleted && bucket[h].key == deleted) { if (insert == -1) insert = h; }
//         else if (bucket[h].key == *key) { pair = {h, -1}; break; }
//         h += ++probes;
//     }
//     if (pair.first == -1) { *it = {ht, end, end}; advance(it); } else *it = {ht, &bucket[pair.first], end};
//
// with end = buckets + how_many. What the three write is the iterator, find_position's pair on
// find's stack and the words each pushes; what they leave is r0-r3, r9, r12, lr and the flags as
// their last instructions leave them -- lr the mask where a key was found, the return address into
// find where none was -- and all of it is left here as the code leaves it. Every read is made
// before anything is written, in the guest's order and under the guest's conditions, and the reads
// of the walk are pure: so a call this side could not answer to the word -- a read that faults or is
// in the null page, a read or the iterator inside the stack words the three write, a walk that does
// not end -- is declined with nothing written, and the guest's own code does whatever it does.

/// find's bytes and their FNV-1a: its `kStandinCodes` entry, which a test holds these to.
pub const HASH_FIND_BYTES: u32 = 0x8c;
pub const HASH_FIND_HASH: u64 = 0xe8a5_2d00_5b94_f00e;
/// The two functions find calls, by how far before its entry each begins, how long each is and the
/// FNV-1a of its bytes. find's BLs are relative, so its own hash says where it calls and not what;
/// these are checked at the first call at an address, as the cascade's code is.
const CALLEES: [(u32, u32, u64); 2] = [(0x164, 0x100, 0x7c1d_baf3_67a7_052c), (0x64, 0x64, 0xb489_2059_65dc_6d96)];
/// Where find_position and the advance return to in find, from its entry.
const AFTER_FIND_POSITION: u32 = 0x54;
const AFTER_ADVANCE: u32 = 0x44;
/// More probes than this is a walk that does not end -- a table with no empty bucket and not the
/// key -- or one no table makes, and is declined: the guest's own copy runs it, in slices.
const MAX_PROBES: u32 = 1 << 16;
/// The addresses the stand-in reads and writes at itself: none in the null page, where a guest
/// with a handler of its own takes a fault on purpose, and none at the top of the address space.
const LOWEST: u32 = 0x1000;
const HIGHEST: u32 = 0xFFFF_F000;

static HASH_OK: AtomicU32 = AtomicU32::new(0);
static HASH_BAD: AtomicU32 = AtomicU32::new(0);

/// The FNV-1a of `n` guest bytes at `at`, or None where one cannot be read.
///
/// # Safety
///
/// As [`answer`].
unsafe fn guest_code_hash(base: *mut u8, at: u32, n: u32) -> Option<u64> {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    for k in 0..n {
        // SAFETY: by the contract above; a byte that cannot be read is a fault answered.
        let b = unsafe { memory::ld8(base, at.wrapping_add(k)) }.ok()?;
        h = (h ^ u64::from(b)).wrapping_mul(0x0000_0100_0000_01b3);
    }
    Some(h)
}

/// Whether the code at `entry` is find as this side read it, and the two functions before it are
/// what it calls: hashed at the first call at an address, and the answer kept.
///
/// # Safety
///
/// As [`answer`].
unsafe fn hash_code_is_ours(base: *mut u8, entry: u32) -> bool {
    if !(LOWEST..HIGHEST).contains(&entry) {
        return false;
    }
    if HASH_OK.load(Ordering::Relaxed) == entry {
        return true;
    }
    if HASH_BAD.load(Ordering::Relaxed) == entry {
        return false;
    }
    // SAFETY: by the contract above, for each.
    let ours = unsafe { guest_code_hash(base, entry, HASH_FIND_BYTES) } == Some(HASH_FIND_HASH)
        && CALLEES.iter().all(|&(before, bytes, hash)| {
            // SAFETY: as above.
            entry >= before && unsafe { guest_code_hash(base, entry.wrapping_sub(before), bytes) } == Some(hash)
        });
    (if ours { &HASH_OK } else { &HASH_BAD }).store(entry, Ordering::Relaxed);
    if ours {
        eprintln!("ios32: standin: the hash lookup at {entry:#x} and the two it calls are the build this side read");
    } else {
        eprintln!(
            "ios32: standin: the hash lookup at {entry:#x} does not call the two functions this side read; the guest's own copy runs, exactly as before"
        );
    }
    ours
}

/// Whether `[a, a + an)` and `[b, b + bn)` share a byte, round the top of the address space.
#[inline(always)]
fn touches(a: u32, an: u32, b: u32, bn: u32) -> bool {
    a.wrapping_sub(b) < bn || b.wrapping_sub(a) < an
}

/// The reads of the lookup, which decline the call (None) rather than make one the guest's own
/// copy would make differently: a fault, the null page, or the stack words the call writes before
/// it reads, `[lo, lo + span)`.
struct Reads {
    base: *mut u8,
    lo: u32,
    span: u32,
}

impl Reads {
    /// # Safety
    ///
    /// As [`answer`].
    #[inline(always)]
    unsafe fn word(&self, at: u32) -> Option<u32> {
        if !(LOWEST..HIGHEST).contains(&at) || touches(at, 4, self.lo, self.span) {
            return None;
        }
        // SAFETY: by the contract above.
        unsafe { memory::ld32(self.base, at) }.ok()
    }

    /// # Safety
    ///
    /// As [`answer`].
    #[inline(always)]
    unsafe fn byte(&self, at: u32) -> Option<u8> {
        if !(LOWEST..HIGHEST).contains(&at) || touches(at, 1, self.lo, self.span) {
            return None;
        }
        // SAFETY: by the contract above.
        unsafe { memory::ld8(self.base, at) }.ok()
    }
}

/// Jenkins' 32-bit integer mix, as find_position's instructions spell it.
#[inline(always)]
fn jenkins(key: u32) -> u32 {
    let mut a = key.wrapping_add(key << 12).wrapping_add(0x7ed5_5d16);
    a = (a ^ (a >> 19)) ^ 0xc761_c23c;
    let b = a.wrapping_add(a << 5);
    a = b.wrapping_add(0xe9f8_cc1d) ^ 0xaccf_6200u32.wrapping_add(b << 9);
    a = a.wrapping_add(a << 3).wrapping_add(0xfd70_46c5);
    (a ^ (a >> 16)) ^ 0xb55a_4f09
}

/// What the walk found, and what find_position left in r9 and r12.
struct Probed {
    pair: (u32, u32),
    ip: u32,
    r9: u32,
    probes: u32,
}

/// The lookup, for the build `cpu.r[15]` was proven to be. Declines with nothing written.
///
/// # Safety
///
/// As [`answer`].
pub unsafe fn hash_find(cpu: &mut Cpu, base: *mut u8, watch: &Watch) -> Result<bool, Fault> {
    // SAFETY: by the contract above, for both.
    unsafe {
        if !hash_code_is_ours(base, cpu.r[15] & !1) {
            return Ok(false);
        }
        hash_find_walk(cpu, base, watch)
    }
}

/// The lookup itself, with the code taken as proven: what a test holds to the guest's answers. The
/// pc is find's entry, as an arrival leaves it. Declines with nothing written.
///
/// # Safety
///
/// As [`answer`].
pub unsafe fn hash_find_walk(cpu: &mut Cpu, base: *mut u8, watch: &Watch) -> Result<bool, Fault> {
    let entry = cpu.r[15] & !1;
    let (it, ht, key_at, sp) = (cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[13]);
    // find's frame: it pushes four words below sp and calls with sp eight-aligned below that, where
    // find_position pushes six and stores its pair and the advance pushes two.
    let frame = sp.wrapping_sub(24) & !7;
    let lo = frame.wrapping_sub(24);
    let span = sp.wrapping_sub(lo);
    let inside = |at: u32, n: u32| at >= LOWEST && at < HIGHEST.wrapping_sub(n);
    if !inside(lo, span) || !inside(it, 12) || touches(it, 12, lo, span) {
        return Ok(false);
    }
    let rd = Reads { base, lo, span };
    // Every read, in the guest's order.
    // SAFETY: by the contract above, for each.
    let read = unsafe {
        (|| -> Option<(u32, u32, u32, Option<Probed>)> {
            let num_deleted = rd.word(ht.wrapping_add(0x04))?;
            let num_elements = rd.word(ht.wrapping_add(0x24))?;
            if num_elements == num_deleted {
                let buckets = rd.word(ht.wrapping_add(0x1c))?;
                let n = rd.word(ht.wrapping_add(0x20))?;
                return Some((buckets, n, num_elements, None));
            }
            let key = rd.word(key_at)?;
            let empty = rd.word(ht.wrapping_add(0x14))?;
            let buckets = rd.word(ht.wrapping_add(0x1c))?;
            let n = rd.word(ht.wrapping_add(0x20))?;
            let mask = n.wrapping_sub(1);
            let mut ip = jenkins(key);
            let mut r9 = cpu.r[9];
            let mut insert = u32::MAX;
            let mut probes = 0u32;
            // Read once each, where the guest first reads them: nothing is written between.
            let mut use_deleted = None;
            let mut deleted_key = None;
            let pair = loop {
                ip &= mask;
                let k = rd.word(buckets.wrapping_add(ip << 3))?;
                if k == empty {
                    break (u32::MAX, if insert == u32::MAX { ip } else { insert });
                }
                let used = match use_deleted {
                    Some(b) => b,
                    None => *use_deleted.insert(rd.byte(ht.wrapping_add(0x08))?),
                };
                r9 = u32::from(used);
                let mut deleted = false;
                if used != 0 {
                    r9 = num_deleted;
                    if num_deleted != 0 {
                        let d = match deleted_key {
                            Some(d) => d,
                            None => *deleted_key.insert(rd.word(ht.wrapping_add(0x0c))?),
                        };
                        r9 = d;
                        deleted = d == k;
                    }
                }
                if deleted {
                    if insert == u32::MAX {
                        insert = ip;
                    }
                } else if k == key {
                    break (ip, u32::MAX);
                }
                probes = probes.wrapping_add(1);
                if probes > MAX_PROBES {
                    return None;
                }
                ip = ip.wrapping_add(probes);
            };
            Some((buckets, n, empty, Some(Probed { pair, ip, r9, probes })))
        })()
    };
    let Some((buckets, n, third, probed)) = read else {
        return Ok(false);
    };
    let end = buckets.wrapping_add(n << 3);
    let r7 = sp.wrapping_sub(8);
    let found = found_of(probed.as_ref());
    // Every write, in the guest's order.
    // SAFETY: by the contract above, for each.
    unsafe {
        // find: push {r4, r5, r7, lr}.
        watch.store(base, sp.wrapping_sub(16), cpu.r[4])?;
        watch.store(base, sp.wrapping_sub(12), cpu.r[5])?;
        watch.store(base, sp.wrapping_sub(8), cpu.r[7])?;
        watch.store(base, sp.wrapping_sub(4), cpu.r[14])?;
        if let Some(p) = &probed {
            // find_position: push {r4, r5, r6, r7, lr}, str r8, [sp, #-4]!, and its pair.
            watch.store(base, frame.wrapping_sub(20), ht)?;
            watch.store(base, frame.wrapping_sub(16), it)?;
            watch.store(base, frame.wrapping_sub(12), cpu.r[6])?;
            watch.store(base, frame.wrapping_sub(8), r7)?;
            watch.store(base, frame.wrapping_sub(4), entry.wrapping_add(AFTER_FIND_POSITION))?;
            watch.store(base, frame.wrapping_sub(24), cpu.r[8])?;
            watch.store(base, frame, p.pair.0)?;
            watch.store(base, frame.wrapping_add(4), p.pair.1)?;
        }
        watch.store(base, it, ht)?;
        match found {
            Some(first) => {
                watch.store(base, it.wrapping_add(4), buckets.wrapping_add(first << 3))?;
                watch.store(base, it.wrapping_add(8), end)?;
            }
            None => {
                watch.store(base, it.wrapping_add(4), end)?;
                watch.store(base, it.wrapping_add(8), end)?;
                // The advance: push {r7, lr}. It is at the end already, and returns.
                watch.store(base, frame.wrapping_sub(8), r7)?;
                watch.store(base, frame.wrapping_sub(4), entry.wrapping_add(AFTER_ADVANCE))?;
            }
        }
    }
    // Every access is made; now the registers.
    if let Some(p) = &probed {
        cpu.r[9] = p.r9;
        cpu.r[12] = p.ip;
    } else {
        // num_elements, which find compared and nothing after touched.
        cpu.r[12] = third;
    }
    match found {
        Some(first) => {
            // ... add r1, r0, r1, lsl #3; str; add r0, r0, r2, lsl #3: after `cmn r1, #1`.
            let sum = first.wrapping_add(1);
            cpu.r[0] = end;
            cpu.r[1] = buckets.wrapping_add(first << 3);
            cpu.r[2] = n;
            cpu.r[3] = third;
            cpu.r[14] = n.wrapping_sub(1);
            (cpu.n, cpu.z, cpu.c, cpu.v) = (
                u8::from(sum >> 31 != 0),
                u8::from(sum == 0),
                u8::from(first == u32::MAX),
                u8::from(first == 0x7fff_ffff),
            );
        }
        None => {
            // The advance's first look, at the end: `cmp r3, #8` with r3 eight.
            cpu.r[0] = it;
            cpu.r[1] = end.wrapping_neg();
            cpu.r[2] = end.wrapping_add(8);
            cpu.r[3] = 8;
            cpu.r[14] = entry.wrapping_add(AFTER_ADVANCE);
            (cpu.n, cpu.z, cpu.c, cpu.v) = (0, 1, 1, 0);
        }
    }
    added(HASH_FIND, probed.map_or(0, |p| u64::from(p.probes) + 1));
    Ok(true)
}

/// The bucket a walk found the key in, if it found it.
#[inline(always)]
fn found_of(probed: Option<&Probed>) -> Option<u32> {
    probed.map(|p| p.pair.0).filter(|&first| first != u32::MAX)
}

#[cfg(test)]
// The cases are made as the C++ that recorded them made them, `%` and all.
#[allow(clippy::manual_is_multiple_of)]
mod tests {
    use super::*;

    /// The window a test runs in: a buffer standing where the C++'s cases put their data, at
    /// 0x50060000, so that the addresses in the cases are the C++'s own.
    const AT: u32 = 0x5006_0000;
    const SPAN: usize = 0x20000;

    struct Window {
        bytes: Vec<u8>,
    }

    impl Window {
        fn new() -> Window {
            Window { bytes: vec![0u8; SPAN] }
        }
        fn base(&mut self) -> *mut u8 {
            self.bytes.as_mut_ptr().wrapping_sub(AT as usize)
        }
        fn put(&mut self, at: u32, v: u32) {
            let i = (at - AT) as usize;
            self.bytes[i..i + 4].copy_from_slice(&v.to_le_bytes());
        }
        fn get(&self, at: u32) -> u32 {
            let i = (at - AT) as usize;
            u32::from_le_bytes(self.bytes[i..i + 4].try_into().unwrap())
        }
        fn putf(&mut self, at: u32, f: f32) {
            self.put(at, f.to_bits());
        }
    }

    struct Xorshift(u64);

    impl Xorshift {
        fn next(&mut self) -> u32 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 >> 32) as u32
        }
    }

    fn cpu() -> Box<Cpu> {
        // SAFETY: a Cpu is plain numbers, for which every bit pattern is a value.
        Box::new(unsafe { core::mem::zeroed() })
    }

    static NO_WATCH: u32 = 0;
    fn unwatched() -> Watch {
        Watch { lo: &raw const NO_WATCH, hi: &raw const NO_WATCH, stored: None }
    }

    /// What `core/src/standins.cpp` answered on the cases below, made by it on a staged image that has both, in
    /// m32run before it was deleted: a line a case, the cascade's r0 and, of each resample, the
    /// count, the FNV-1a of the row's bytes and the word after the row.
    const CASES: &str = include_str!("standin_cases.txt");

    fn expected(kind: &str) -> Vec<Vec<&'static str>> {
        CASES.lines().filter(|l| l.starts_with(kind)).map(|l| l.split(' ').skip(2).collect::<Vec<_>>()).collect()
    }

    #[test]
    fn the_cascade_answers_what_the_cpp_answered() {
        const INTEGRAL: u32 = AT;
        const WORDS: u32 = 2048;
        const NODES: u32 = AT + 0x4000;
        const ALPHA: u32 = AT + 0x5000;
        const CLASSIFIER: u32 = AT + 0x6000;
        const POOL: [f32; 10] = [1.0, -1.0, 2.0, -2.0, 0.5, 0.0, -0.25, 3.0, -1.5, 0.125];
        let want = expected("haar ");
        assert_eq!(want.len(), 2000);
        let mut w = Window::new();
        let mut rng = Xorshift(0x9E37_79B9_7F4A_7C15);
        for (trial, want) in want.iter().enumerate() {
            for i in 0..WORDS {
                let r = rng.next();
                let v = if r % 8 == 0 { r as i32 } else { (r % 4096) as i32 - 2048 };
                w.put(INTEGRAL + i * 4, v as u32);
            }
            let n_nodes = 1 + rng.next() % 5;
            for k in 0..n_nodes {
                let node = NODES + k * 76;
                for r in 0..3 {
                    let rect = node + r * 20;
                    if r == 2 && rng.next() % 2 == 0 {
                        for c in 0..4 {
                            w.put(rect + c * 4, 0);
                        }
                        w.putf(rect + 16, 0.0);
                        continue;
                    }
                    for c in 0..4 {
                        let at = INTEGRAL + (rng.next() % (WORDS / 2)) * 4;
                        w.put(rect + c * 4, at);
                    }
                    w.putf(rect + 16, POOL[(rng.next() % 10) as usize]);
                }
                let zero = rng.next() % 4 == 0;
                w.putf(node + 64, if zero { 0.0 } else { ((rng.next() % 2001) as i32 - 1000) as f32 });
                let last = k + 1 >= n_nodes;
                let leaf_l = -((rng.next() % 16) as i32);
                let leaf_r = -((rng.next() % 16) as i32);
                let kid = (k + 1) as i32;
                let l = last || rng.next() % 2 != 0;
                w.put(node + 68, (if l { leaf_l } else { kid }) as u32);
                let r = last || rng.next() % 2 != 0;
                w.put(node + 72, (if r { leaf_r } else { kid }) as u32);
            }
            for i in 0..32 {
                w.putf(ALPHA + i * 4, ((rng.next() % 200) as i32 - 100) as f32 / 8.0);
            }
            w.put(CLASSIFIER, n_nodes);
            w.put(CLASSIFIER + 4, NODES);
            w.put(CLASSIFIER + 8, ALPHA);
            let off = rng.next() % (WORDS / 4);
            let mut vnf = ((rng.next() % 4001) as i32 - 2000) as f32 / 16.0;
            if rng.next() % 8 == 0 {
                vnf = 0.0;
            }
            let mut vnf = vnf.to_bits();
            if trial % 97 == 0 {
                vnf = 0x7fc0_0000;
            }
            if trial % 89 == 0 {
                vnf = 0x8000_0000;
            }
            let mut c = cpu();
            c.r[0] = CLASSIFIER;
            c.r[1] = vnf;
            c.r[2] = off;
            // SAFETY: every address the case makes is inside the window's buffer.
            let ran = unsafe { haar_walk(&mut c, w.base()) }.unwrap();
            let got = if ran { format!("{:08x}", c.r[0]) } else { "declined".to_string() };
            assert_eq!(got, want[0], "case {trial}");
        }
    }

    #[test]
    fn the_row_resample_answers_what_the_cpp_answered() {
        const FMT: u32 = AT + 0x8000;
        const PAR: u32 = AT + 0x8100;
        const ROW0: u32 = AT + 0x9000;
        const ROW1: u32 = AT + 0xA000;
        const DST: u32 = AT + 0xB000;
        const PIXELS: u32 = 1024;
        // (lo, in, mask) of channels 0..3.
        const FMTS: [[[u32; 4]; 3]; 4] = [
            [[0, 0, 0, 0], [0, 8, 16, 24], [0xff, 0xff00, 0xff0000, 0xff00_0000]],
            [[3, 2, 3, 0], [11, 5, 0, 0], [0xf800, 0x7e0, 0x1f, 0]],
            [[3, 3, 3, 7], [11, 6, 1, 0], [0xf800, 0x7c0, 0x3e, 1]],
            [[1, 5, 0, 4], [20, 12, 3, 27], [0x0ff0_0000, 0x000f_f000, 0x7f8, 0xf800_0000]],
        ];
        let want = expected("resample ");
        assert_eq!(want.len(), 500);
        let mut w = Window::new();
        let mut rng = Xorshift(0x243F_6A88_85A3_08D3);
        for (trial, want) in want.iter().enumerate() {
            let [lo, sh_in, mask] = FMTS[(rng.next() % 4) as usize];
            for (slot, ch) in [1usize, 0, 3, 2].into_iter().enumerate() {
                let at = FMT + slot as u32 * 12;
                w.put(at, lo[ch]);
                w.put(at + 4, sh_in[ch]);
                w.put(at + 8, mask[ch]);
            }
            for i in 0..PIXELS {
                let (a, b) = (rng.next(), rng.next());
                w.put(ROW0 + i * 4, a);
                w.put(ROW1 + i * 4, b);
            }
            let count = 1 + rng.next() % 200;
            let dx = 1 + rng.next() % 0x20000;
            let span = ((u64::from(dx) * u64::from(count)) >> 16) as u32;
            let ix0 = if span + 2 >= PIXELS { 0 } else { rng.next() % (PIXELS - span - 2) };
            let whole = rng.next() % 4 == 0;
            let x = (ix0 << 16) | if whole { 0 } else { rng.next() & 0xffff };
            let fy =
                if rng.next() % 5 == 0 { if rng.next() % 2 != 0 { 0 } else { 0x10000 } } else { rng.next() & 0xffff };
            for i in 0..=PIXELS {
                w.put(DST + i * 4, 0xdead_beef);
            }
            for (k, v) in [DST, ROW0, ROW1, count, x, dx, fy].into_iter().enumerate() {
                w.put(PAR + k as u32 * 4, v);
            }
            let mut c = cpu();
            c.r[0] = FMT;
            c.r[1] = PAR;
            // SAFETY: every address the case makes is inside the window's buffer.
            assert!(unsafe { resample(&mut c, w.base(), &unwatched()) }.unwrap(), "case {trial}");
            let row: Vec<u8> = (0..count).flat_map(|i| w.get(DST + i * 4).to_le_bytes()).collect();
            let got =
                [count.to_string(), format!("{:016x}", code_hash(&row)), format!("{:08x}", w.get(DST + count * 4))];
            assert_eq!(got.iter().map(String::as_str).collect::<Vec<_>>(), *want, "case {trial}");
            // And nothing written back into the caller's struct.
            assert_eq!((w.get(PAR), w.get(PAR + 0x0c), w.get(PAR + 0x10)), (DST, count, x), "case {trial}");
        }
    }

    #[test]
    fn a_resample_tells_the_watch_of_each_word_it_covers() {
        static SEEN: AtomicU32 = AtomicU32::new(0);
        unsafe extern "C" fn stored(addr: u32, size: u32, _: u64) {
            assert_eq!(size, 4);
            assert!((AT + 0xB004..AT + 0xB00C).contains(&addr));
            SEEN.fetch_add(1, Ordering::Relaxed);
        }
        let mut w = Window::new();
        let par = AT + 0x100;
        for (k, v) in [AT + 0xB000, AT + 0x1000, AT + 0x2000, 4, 0, 0x10000, 0].into_iter().enumerate() {
            w.put(par + k as u32 * 4, v);
        }
        let (lo, hi) = (AT + 0xB004, AT + 0xB00C);
        let watch = Watch { lo: &raw const lo, hi: &raw const hi, stored: Some(stored) };
        let mut c = cpu();
        c.r[0] = AT;
        c.r[1] = par;
        // SAFETY: every address is inside the window's buffer.
        assert!(unsafe { resample(&mut c, w.base(), &watch) }.unwrap());
        assert_eq!(SEEN.load(Ordering::Relaxed), 2);
    }

    #[test]
    fn a_count_that_is_no_row_and_a_null_argument_are_declined_with_nothing_written() {
        let mut w = Window::new();
        let par = AT + 0x100;
        w.put(par, AT + 0xB000);
        w.put(par + 0x0c, MAX_PIXELS + 1);
        let mut c = cpu();
        c.r[0] = AT;
        c.r[1] = par;
        // SAFETY: every address is inside the window's buffer.
        assert!(!unsafe { resample(&mut c, w.base(), &unwatched()) }.unwrap());
        assert_eq!(w.get(AT + 0xB000), 0);
        c.r[0] = 0;
        // SAFETY: as above.
        assert!(!unsafe { resample(&mut c, w.base(), &unwatched()) }.unwrap());
        let mut h = cpu();
        // SAFETY: a null classifier is declined before anything is read.
        assert!(!unsafe { haar_walk(&mut h, w.base()) }.unwrap());
    }

    #[test]
    fn code_that_hashes_otherwise_is_declined_and_the_verdict_is_kept() {
        let mut w = Window::new();
        let mut c = cpu();
        c.r[0] = AT + 0x6000;
        c.r[15] = AT + 0x1000;
        set_heap(ptr::NonNull::<u8>::dangling().as_ptr().cast());
        // SAFETY: the function's bytes and everything else are inside the window's buffer.
        assert!(!unsafe { answer(HAAR_EVAL, &mut c, w.base(), &unwatched()) }.unwrap());
        assert_eq!(HAAR_BAD.load(Ordering::Relaxed), AT + 0x1000);
        assert_eq!(c.r[0], AT + 0x6000);
        set_heap(ptr::null_mut());
    }

    /// The window the plane test's cases were made in by `m32run --planes-diff`, at its addresses.
    struct Planes {
        bytes: Vec<u8>,
    }

    impl Planes {
        const AT: u32 = 0x500A_0000;
        const BOX: u32 = Self::AT + 0x100;
        const PLANES: u32 = Self::AT + 0x1000;
        const MOST: u32 = 4000;
        const STACK: u32 = Self::AT + 0x3_F000;

        fn new() -> Planes {
            Planes { bytes: vec![0u8; 0x4_0000] }
        }
        fn base(&mut self) -> *mut u8 {
            self.bytes.as_mut_ptr().wrapping_sub(Self::AT as usize)
        }
        fn put(&mut self, at: u32, v: u32) {
            let i = (at - Self::AT) as usize;
            self.bytes[i..i + 4].copy_from_slice(&v.to_le_bytes());
        }
        fn get(&self, at: u32) -> u32 {
            let i = (at - Self::AT) as usize;
            u32::from_le_bytes(self.bytes[i..i + 4].try_into().unwrap())
        }
    }

    /// A single's bits, drawn as `probe_planesdiff.cpp` draws them.
    fn plane_value(rng: &mut Xorshift, plain: bool) -> u32 {
        let r = rng.next();
        let kind = if plain { 16 + r % 48 } else { r % 64 };
        match kind {
            0 => 0,
            1 => 0x8000_0000,
            2 => 0x7F80_0000,
            3 => 0xFF80_0000,
            4 => {
                let s = rng.next() & 0x8000_0000;
                let p = rng.next() & 0x3F_FFFF;
                s | 0x7FC0_0000 | p
            }
            5 => {
                let s = rng.next() & 0x8000_0000;
                let p = 1 + rng.next() % 0x3F_FFFF;
                s | 0x7F80_0000 | p
            }
            6 => {
                let s = rng.next() & 0x8000_0000;
                let m = rng.next() & 0x7F_FFFF;
                s | m
            }
            7 => ((((rng.next() % 17) as i32) - 8) as f32 / 2.0).to_bits(),
            8..16 => ((((rng.next() % 9) as i32) - 4) as f32).to_bits(),
            _ => {
                let s = rng.next() & 0x8000_0000;
                let e = 117 + rng.next() % 21;
                let m = rng.next() & 0x7F_FFFF;
                s | (e << 23) | m
            }
        }
    }

    /// What the record keeps of a state, as `probe_planesdiff.cpp` digests it.
    fn plane_digest(c: &Cpu, lo: u32, hi: u32) -> u64 {
        let mut bytes = Vec::new();
        for r in &c.r[..16] {
            bytes.extend_from_slice(&r.to_le_bytes());
        }
        bytes.extend_from_slice(&[c.n, c.z, c.c, c.v]);
        for d in &c.d[..8] {
            bytes.extend_from_slice(&d.to_le_bytes());
        }
        bytes.extend_from_slice(&[c.fp_n, c.fp_z, c.fp_c, c.fp_v]);
        bytes.extend_from_slice(&lo.to_le_bytes());
        bytes.extend_from_slice(&hi.to_le_bytes());
        code_hash(&bytes)
    }

    #[test]
    fn the_plane_test_leaves_what_the_guests_own_code_left() {
        const SENTINEL: u32 = 0xFFFF_0000;
        const ENTRY: u32 = 0x015A_D0D8;
        let want = expected("planes ");
        assert_eq!(want.len(), 3000);
        let mut w = Planes::new();
        let mut rng = Xorshift(0x5851_F42D_4C95_7F2D);
        let (mut inside, mut walked) = (0, 0u64);
        for (trial, want) in want.iter().enumerate() {
            let plain = trial % 3 == 0;
            let passing = trial % 4 == 1;
            let count = match rng.next() % 16 {
                0 => 0,
                1 => 1,
                2 => (-((1 + rng.next() % 5) as i32)) as u32,
                3 => 0x8000_0000 | rng.next(),
                4 => 6,
                5 => 1000 + rng.next() % 3000,
                _ => 1 + rng.next() % 64,
            };
            let box_skew = if rng.next() % 8 == 0 { 1 + rng.next() % 3 } else { 0 };
            let planes_skew = if rng.next() % 8 == 0 { 1 + rng.next() % 3 } else { 0 };
            let (aabb, planes) = (Planes::BOX + box_skew, Planes::PLANES + planes_skew);
            for k in 0..6 {
                let v = plane_value(&mut rng, plain);
                w.put(aabb + k * 4, v);
            }
            let written = if (count as i32) <= 0 { 0 } else { count.min(Planes::MOST) };
            for i in 0..written {
                for k in 0..3 {
                    let v = plane_value(&mut rng, plain);
                    w.put(planes + i * 16 + k * 4, v);
                }
                let d = if passing && rng.next() % 16 != 0 {
                    ((1000 + rng.next() % 1000) as f32).to_bits()
                } else {
                    plane_value(&mut rng, plain)
                };
                w.put(planes + i * 16 + 12, d);
            }
            let mut c = cpu();
            for r in &mut c.r[3..13] {
                *r = rng.next();
            }
            for d in &mut c.d[..8] {
                let lo = plane_value(&mut rng, false);
                let hi = plane_value(&mut rng, false);
                *d = (u64::from(hi) << 32) | u64::from(lo);
            }
            let flags = rng.next();
            let bit = |k: u32| ((flags >> k) & 1) as u8;
            (c.n, c.z, c.c, c.v) = (bit(0), bit(1), bit(2), bit(3));
            (c.fp_n, c.fp_z, c.fp_c, c.fp_v) = (bit(4), bit(5), bit(6), bit(7));
            c.r[0] = aabb;
            c.r[1] = planes;
            c.r[2] = count;
            c.r[13] = Planes::STACK;
            c.r[14] = SENTINEL;
            c.r[15] = ENTRY;
            w.put(Planes::STACK - 8, 0xDEAD_BEEF);
            w.put(Planes::STACK - 4, 0xDEAD_BEEF);
            // SAFETY: every address a case makes is inside the window's buffer.
            assert!(unsafe { run(PLANE_BOUNDS, &mut c, w.base(), &unwatched()) }.unwrap(), "case {trial}");
            let got = [
                format!("{:08x}", c.r[0]),
                format!("{:016x}", plane_digest(&c, w.get(Planes::STACK - 8), w.get(Planes::STACK - 4))),
            ];
            assert_eq!(got.iter().map(String::as_str).collect::<Vec<_>>(), *want, "case {trial}");
            inside += c.r[0];
            walked += u64::from(c.r[3]);
        }
        // The record walks long runs of planes and short ones, and says both answers.
        assert!(inside > 300 && inside < 2700, "{inside} inside");
        assert!(walked > 80_000, "{walked} planes walked");
    }

    #[test]
    fn the_plane_test_declines_a_count_that_is_no_culling_and_answers_none_at_all() {
        let mut w = Planes::new();
        let mut c = cpu();
        c.r[0] = Planes::BOX;
        c.r[1] = Planes::PLANES;
        c.r[2] = (MAX_PLANES + 1) as u32;
        c.r[13] = Planes::STACK;
        c.r[14] = 0x1234;
        c.r[15] = 0x015A_D0D8;
        // SAFETY: every address is inside the window's buffer.
        assert!(!unsafe { run(PLANE_BOUNDS, &mut c, w.base(), &unwatched()) }.unwrap());
        assert_eq!((w.get(Planes::STACK - 8), w.get(Planes::STACK - 4), c.r[15]), (0, 0, 0x015A_D0D8));
        // And none at all: the answer, with the pc at the return and lr left at entry's.
        c.r[0] = Planes::BOX;
        c.r[2] = 0;
        // SAFETY: as the first.
        assert!(unsafe { run(PLANE_BOUNDS, &mut c, w.base(), &unwatched()) }.unwrap());
        assert_eq!(
            (c.r[0], c.r[1], c.r[3], c.r[12], c.r[14], c.r[15]),
            (1, Planes::PLANES + 8, 0, Planes::BOX, 0x1234, 0x1234)
        );
        assert_eq!((c.n, c.z, c.c, c.v), (0, 1, 1, 0));
        assert_eq!((w.get(Planes::STACK - 8), w.get(Planes::STACK - 4)), (c.r[7], 0x1234));
    }

    /// The window the hash lookup's cases were made in by `m32run --hash-diff`, at its addresses.
    struct Tables {
        bytes: Vec<u8>,
    }

    impl Tables {
        const AT: u32 = 0x5010_0000;
        const HT: u32 = Self::AT + 0x100;
        const KEY: u32 = Self::AT + 0x200;
        const IT: u32 = Self::AT + 0x300;
        const BUCKETS: u32 = Self::AT + 0x1000;
        const MOST: u32 = 16384;
        const STACK: u32 = Self::AT + 0x3_F000;

        fn new() -> Tables {
            Tables { bytes: vec![0u8; 0x4_0000] }
        }
        fn base(&mut self) -> *mut u8 {
            self.bytes.as_mut_ptr().wrapping_sub(Self::AT as usize)
        }
        fn put(&mut self, at: u32, v: u32) {
            let i = (at - Self::AT) as usize;
            self.bytes[i..i + 4].copy_from_slice(&v.to_le_bytes());
        }
        fn get(&self, at: u32) -> u32 {
            let i = (at - Self::AT) as usize;
            u32::from_le_bytes(self.bytes[i..i + 4].try_into().unwrap())
        }
        fn span(&self, at: u32, n: usize) -> &[u8] {
            let i = (at - Self::AT) as usize;
            &self.bytes[i..i + n]
        }
    }

    /// One case of `probe_hashdiff.cpp`'s, made as it makes them, draw for draw: the window written,
    /// and the registers. None for a case the C++ ran with a table of no buckets but elements in it,
    /// whose walk reads wherever its hash points and is not this window's to hold; the draws are made
    /// all the same.
    fn hash_case(w: &mut Tables, rng: &mut Xorshift) -> Option<Box<Cpu>> {
        let nb = match rng.next() % 32 {
            0 => 0,
            1 => 1,
            2 | 3 => 1 + rng.next() % 300,
            4 => Tables::MOST,
            _ => 1u32 << (rng.next() % 13),
        };
        let empty = match rng.next() % 4 {
            0 => 0,
            1 => 0xFFFF_FFFF,
            2 => 0x7FFF_FFFF,
            _ => rng.next(),
        };
        let deleted = match rng.next() % 4 {
            0 => 0xFFFF_FFFE,
            1 => empty,
            2 => rng.next(),
            _ => 1,
        };
        let use_deleted = match rng.next() % 4 {
            0 => 0,
            1 => 1,
            2 => 0x80,
            _ => rng.next() & 0xFFFF_FF00,
        };
        let num_deleted = if rng.next() % 3 == 0 { 0 } else { 1 + rng.next() % 8 };
        let num_elements = if rng.next() % 10 == 0 { num_deleted } else { num_deleted + 1 + rng.next() % 1000 };
        let fill = if rng.next() % 32 == 0 { 8 } else { rng.next() % 8 };
        let buckets_skew = if rng.next() % 16 == 0 { rng.next() % 8 } else { 0 };
        let buckets = Tables::BUCKETS + buckets_skew;
        for i in 0..nb {
            w.put(buckets + i * 8, empty);
            let v = rng.next();
            w.put(buckets + i * 8 + 4, v);
        }
        for _ in 0..nb * fill / 8 {
            let k = if rng.next() % 6 == 0 {
                deleted
            } else if rng.next() % 4 == 0 {
                rng.next()
            } else {
                rng.next() % 64
            };
            let (mut h, mut probes) = (jenkins(k), 0u32);
            loop {
                h &= nb.wrapping_sub(1);
                if w.get(buckets + h * 8) == empty || probes > nb {
                    break;
                }
                probes += 1;
                h = h.wrapping_add(probes);
            }
            if probes <= nb {
                w.put(buckets + h * 8, k);
            }
        }
        let ht_skew = if rng.next() % 16 == 0 { 1 + rng.next() % 3 } else { 0 };
        let key_skew = if rng.next() % 16 == 0 { 1 + rng.next() % 3 } else { 0 };
        let it_skew = if rng.next() % 16 == 0 { 1 + rng.next() % 3 } else { 0 };
        let ht = Tables::HT + ht_skew;
        let key = match rng.next() % 8 {
            0..=3 => {
                if nb != 0 {
                    let i = rng.next() % nb;
                    w.get(buckets + i * 8)
                } else {
                    rng.next()
                }
            }
            4 => {
                if rng.next() % 2 != 0 {
                    empty
                } else {
                    deleted
                }
            }
            5 => rng.next() % 64,
            _ => rng.next(),
        };
        let w0 = rng.next();
        w.put(ht, w0);
        w.put(ht + 0x04, num_deleted);
        w.put(ht + 0x08, use_deleted);
        w.put(ht + 0x0c, deleted);
        let w10 = rng.next();
        w.put(ht + 0x10, w10);
        w.put(ht + 0x14, empty);
        let w18 = rng.next();
        w.put(ht + 0x18, w18);
        w.put(ht + 0x1c, buckets);
        w.put(ht + 0x20, nb);
        w.put(ht + 0x24, num_elements);
        w.put(Tables::KEY + key_skew, key);
        for j in 0..8 {
            w.put(Tables::IT + j * 4, 0xDEAD_BEEF);
        }
        for j in 1..=24 {
            w.put(Tables::STACK - j * 4, 0xDEAD_BEEF);
        }
        let sp = Tables::STACK - 4 * (rng.next() % 2);
        let frame = (sp - 24) & !7;
        let alias = rng.next() % 64 == 0;
        let key_at = if alias { frame - 24 + 4 * (rng.next() % 2) } else { Tables::KEY + key_skew };
        let mut c = cpu();
        for r in &mut c.r[3..13] {
            *r = rng.next();
        }
        for d in &mut c.d[..8] {
            let lo = rng.next();
            let hi = rng.next();
            *d = (u64::from(hi) << 32) | u64::from(lo);
        }
        let flags = rng.next();
        let bit = |k: u32| ((flags >> k) & 1) as u8;
        (c.n, c.z, c.c, c.v) = (bit(0), bit(1), bit(2), bit(3));
        (c.fp_n, c.fp_z, c.fp_c, c.fp_v) = (bit(4), bit(5), bit(6), bit(7));
        c.r[0] = Tables::IT + it_skew;
        c.r[1] = ht;
        c.r[2] = key_at;
        c.r[13] = sp;
        c.r[14] = 0xFFFF_0000;
        c.r[15] = 0x0144_6BD0;
        (nb != 0 || num_elements == num_deleted).then_some(c)
    }

    /// What the record keeps of a state, as `probe_hashdiff.cpp` digests it.
    fn hash_digest(c: &Cpu, w: &Tables) -> u64 {
        let mut bytes = Vec::new();
        for r in &c.r[..16] {
            bytes.extend_from_slice(&r.to_le_bytes());
        }
        bytes.extend_from_slice(&[c.n, c.z, c.c, c.v]);
        for d in &c.d[..8] {
            bytes.extend_from_slice(&d.to_le_bytes());
        }
        bytes.extend_from_slice(&[c.fp_n, c.fp_z, c.fp_c, c.fp_v]);
        bytes.extend_from_slice(w.span(Tables::IT, 16));
        bytes.extend_from_slice(w.span(Tables::STACK - 64, 64));
        code_hash(&bytes)
    }

    #[test]
    fn the_hash_lookup_leaves_what_the_guests_own_code_left() {
        let want = expected("hash ");
        assert_eq!(want.len(), 4000);
        let mut w = Tables::new();
        let mut rng = Xorshift(0x2545_F491_4F6C_DD1D);
        let (mut answered, mut declined, mut found, mut wild) = (0, 0, 0, 0);
        for (trial, want) in want.iter().enumerate() {
            // A walk that read wherever its hash pointed: mostly a fault the guest stopped on and the
            // stand-in declined, now and then a word of the image that happened to end it.
            let Some(mut c) = hash_case(&mut w, &mut rng) else {
                wild += 1;
                continue;
            };
            let regs = |c: &Cpu| (c.r, [c.n, c.z, c.c, c.v, c.fp_n, c.fp_z, c.fp_c, c.fp_v], c.d);
            let before = (w.bytes.clone(), regs(&c));
            // SAFETY: every address a case of the window's makes is inside the window's buffer.
            let ran = unsafe { hash_find_walk(&mut c, w.base(), &unwatched()) }.unwrap();
            if want[0] == "declined" {
                assert!(!ran, "case {trial}");
                assert!(w.bytes == before.0 && regs(&c) == before.1, "case {trial}: a decline wrote");
                declined += 1;
                continue;
            }
            assert!(ran, "case {trial}");
            // The return the loop makes, from the pc `run` leaves at lr as the call found it.
            c.r[15] = 0xFFFF_0000;
            assert_eq!(format!("{:016x}", hash_digest(&c, &w)), want[1], "case {trial}");
            answered += 1;
            // lr is the mask where the key was found, the return into find everywhere else.
            found += u32::from(c.r[14] != 0x0144_6C14);
        }
        // The record answers most, declines a few, and finds keys as well as not.
        assert!(
            answered > 3500 && declined > 20 && wild < 200,
            "{answered} answered, {declined} declined, {wild} wild"
        );
        assert!(found > 500, "{found} found");
    }

    #[test]
    fn a_lookup_whose_callees_are_not_the_ones_read_is_declined_and_the_verdict_is_kept() {
        // Nought at the entry and where the two it calls should be: not the code this side read.
        let mut w = Tables::new();
        let entry = Tables::AT + 0x2_0000;
        let mut c = cpu();
        c.r[0] = Tables::IT;
        c.r[1] = Tables::HT;
        c.r[2] = Tables::KEY;
        c.r[13] = Tables::STACK;
        c.r[15] = entry;
        // SAFETY: the function's bytes and the two before it are inside the window's buffer.
        assert!(!unsafe { run(HASH_FIND, &mut c, w.base(), &unwatched()) }.unwrap());
        assert_eq!(HASH_BAD.load(Ordering::Relaxed), entry);
        assert_eq!((c.r[0], c.r[15], w.get(Tables::STACK - 4)), (Tables::IT, entry, 0));
    }

    #[test]
    fn the_numbers_and_the_code_hash_are_the_headers() {
        let h = include_str!("../../../../core/include/ios32/standins.h");
        assert!(h.contains(&format!("StbiZlibDecodeMallocGuesssize = {STBI_ZLIB_DECODE},")));
        assert!(h.contains(&format!("IcvEvalHidHaarClassifier = {HAAR_EVAL},")));
        assert!(h.contains(&format!("BilinearRowResample = {ROW_RESAMPLE},")));
        assert!(h.contains(&format!("IntersectAabbPlaneBounds = {PLANE_BOUNDS},")));
        assert!(h.contains(&format!("DenseHashFindInt = {HASH_FIND},")));
        assert!(h.contains(&format!("{{{HASH_FIND_HASH:#x}ull, {HASH_FIND_BYTES:#x}, StandinId::DenseHashFindInt}},")));
        assert!(h.contains(&format!("kHaarEvalBytes = {HAAR_EVAL_BYTES:#x};")));
        assert!(h.contains(&format!("kHaarEvalHash = {HAAR_EVAL_HASH:#x}ull;")));
        // FNV-1a's own check value, of "a".
        assert_eq!(code_hash(b"a"), 0xaf63_dc4c_8601_ec8c);
    }
}
