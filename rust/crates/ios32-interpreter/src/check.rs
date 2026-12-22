//! What the observed instantiation does that the plain one does not: tell of each store, and
//! commit a mistake on request.
//!
//! With `CHECK` true every store is told of before it is made -- written down in the
//! [`Check`](crate::Check) the state names, which is how `m32run --interpreter-diff` knows where an
//! instruction stored, and reported to the host where the process's memory watch covers its
//! address, which is `IOS32_MWATCH`'s line -- and the loop commits the one mistake a `Check`
//! names. With `CHECK` false none of it compiles to anything: a slice no debug facility is armed
//! for runs that instantiation, and a store that finds a watch armed after all is handed to the
//! host, which runs it through this one (`transfer::stores_are_ours`).

use crate::state::{CHECK_STORES, Interpreter};

/// A mistake the checked instantiation makes when told to, so that the differential can be seen
/// to catch it: `IOS32_MUTATE_*` of the header, in its order and by its numbers. The number is
/// compared with `Check::mutate`, which the harness writes, and is nowhere else.
#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub(crate) enum Mutation {
    /// ASR by 32 or more leaves the carry alone.
    AsrCarry = 1,
    /// A Thumb byte-pattern constant is a rotated one.
    ThumbPattern,
    /// HI holds on C alone.
    CondHi,
    /// RSC borrows nothing.
    RscCarry,
    /// A decrement-before block starts a word high.
    LdmDb,
    /// A Thumb call leaves an even return address.
    ThumbLr,
    /// Where the answers are the iPhone's (`ios32_ir::answers`), an STREX fails unless the
    /// address and the width are the LDREX's, as execute()'s monitor; where they are execute()'s,
    /// STREXB succeeds on a word's reservation.
    StrexWidth,
    /// UMLAL forgets the accumulator's high word.
    UmlalHigh,
    /// SXTAH and its kin ignore the rotation.
    ExtendRotate,
    /// r15 reads eight ahead in Thumb.
    ThumbPc,
    /// A fused branch not taken skips a record.
    FusedFall,
    /// STRB stores the whole register.
    StrbWide,
    /// A post-indexed load forgets its writeback.
    Writeback,
    /// VADD takes its operands the other way round.
    VaddOrder,
    /// VMLA sums in the other order from the answers': d plus the product, as its source reads and
    /// ARM's order, where the answers are the records' (`ios32_ir::answers`), and the product plus d
    /// where they are the iPhone's.
    VmlaOrder,
    /// VMLA rounds once, as VFMA does.
    VmlaFused,
    /// VNMLA is -(d + p): an exact cancellation is -0.
    VnmlaSign,
    /// An unordered compare leaves V clear.
    VcmpUnordered,
    /// VCVTR rounds to nearest whatever FPSCR says.
    VcvtrMode,
    /// A NaN converts to the most negative integer.
    VcvtNan,
    /// A single moved between registers is quieted.
    VmovQuiet,
    /// The deprecated block moves forget their extra word.
    FldmxWord,
    /// A short vector runs on into the next bank.
    VectorWrap,
    /// A double's signed fixed-point result is not sign-extended.
    FixExtend,
    /// A float lane's sum takes its operands the other way round.
    VnAddOrder,
    /// A vector VMLA rounds once, as VFMA does.
    VnMlaFused,
    /// A saturating add or subtract wraps.
    VnQaddWrap,
    /// A rounding shift right adds no half.
    VnRshrTruncates,
    /// VRECPE answers the next entry of its table.
    VnRecpeTable,
    /// VMOVN keeps the high half of each lane.
    VnNarrowHalf,
    /// A by-scalar operand is the lane beside the one named.
    VnScalarLane,
    /// A vector load or store moves its base a register too far.
    VnLoadWriteback,
    /// A rounding halving add reads its lanes with the other sign.
    VnRhaddSigned,
    /// VZIP and VUZP write each register the other's lanes.
    VnZipHalves,
    /// VADDL and VADDW widen their lanes with the other sign.
    VnWidenSign,
    /// VRSHRN forgets its amount.
    VnRshrnAmount,
}

/// Whether the checked instantiation has been told to commit `kind`.
#[inline(always)]
pub(crate) fn mutated<const CHECK: bool>(cx: &Interpreter, kind: Mutation) -> bool {
    // SAFETY: `check` is null or the harness's own `Check`, alive for the call it was hung on.
    CHECK && unsafe { cx.check.as_ref() }.is_some_and(|c| c.mutate == kind as u32)
}

/// Tells of one store, before it is made: `size` bytes of `value` at `addr`.
///
/// The watch is asked as `GuestMemory::write` asks it -- of the address the store begins at, and
/// of nothing else -- so a store is reported exactly where the C++ reported one, and in the order
/// it is made in.
#[inline(always)]
pub(crate) fn note_store<const CHECK: bool>(cx: &mut Interpreter, addr: u32, size: u32, value: u64) {
    if !CHECK {
        return;
    }
    // SAFETY: `check` is null or the harness's own `Check`, which nothing else touches during a
    // step.
    if let Some(check) = unsafe { cx.check.as_mut() } {
        if let Some(slot) = check.store.get_mut(check.stores as usize) {
            *slot = [addr, size];
        }
        check.stores = check.stores.saturating_add(1);
        const _: () = assert!(CHECK_STORES == 40);
    }
    // SAFETY: the pointers are to the process's watch bounds, set when the interpreter was made
    // and alive for the process; a racing write of one by the thread that arms a watch is a word.
    let (lo, hi) = unsafe { (cx.mwatch_lo.read_volatile(), cx.mwatch_hi.read_volatile()) };
    if addr >= lo && addr < hi {
        // SAFETY: `host` is null or the interpreter's callbacks, and `stored` takes no state: it
        // is the host's report and nothing else.
        if let Some(host) = unsafe { cx.host.as_ref() } {
            // SAFETY: as above.
            unsafe { (host.stored)(addr, size, value) };
        }
    }
}
