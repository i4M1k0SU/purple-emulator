//! The mistakes `m32run-jit --jit-diff --mutate` has the emitter make.
//!
//! Each is a bug the C++ emitter had or one its shape invites, committed when asked so that the
//! record is shown to notice it. Only the checked instantiation (`Emitter<true>`) can commit
//! one; in the one that is measured, [`crate::Emitter::mutated`] is a constant and none of the
//! tests is compiled.
//!
//! The names and the numbers are `IOS32_JIT_MUTATIONS` of `core/include/ios32/jit.h`, in its
//! order; a test of the crate reads the header to say so. The last nine of the header's list
//! are the loop's and are not the emitter's to commit.

/// Defines [`Mutation`] and the name each has on the command line.
macro_rules! mutations {
    ($($(#[$doc:meta])* $variant:ident = $name:literal,)+) => {
        #[derive(Clone, Copy, PartialEq, Eq, Debug)]
        #[repr(u32)]
        pub enum Mutation {
            $($(#[$doc])* $variant,)+
        }

        impl Mutation {
            /// Every mutation, at its number less one.
            pub const ALL: &[Mutation] = &[$(Mutation::$variant,)+];

            /// The name `--mutate` takes.
            pub const fn name(self) -> &'static str {
                match self {
                    $(Mutation::$variant => $name,)+
                }
            }
        }
    };
}

mutations! {
    /// A logical op's N and Z without the guest's C and V put back.
    NzOnly = "nz-only",
    /// A rotated constant's carry forgotten.
    RotatedImm = "rotated-imm",
    /// A terminator's destination overwritten with the next address.
    FallthroughTerm = "fallthrough-term",
    /// `b<cc>` as a fall-through.
    CondBranchDropped = "cond-branch-dropped",
    /// A predicated write of the pc taken as unconditional.
    SkippedPc = "skipped-pc",
    /// lr written before `blx`'s target is captured.
    BlxLr = "blx-lr",
    /// LSR #0 as no shift, where it is thirty-two.
    LsrZero = "lsr-zero",
    /// ASR #0 likewise.
    AsrZero = "asr-zero",
    /// Decrement-before begun where decrement-after is.
    LdmDbStart = "ldm-db-start",
    /// The highest register at the lowest address.
    LdmOrder = "ldm-order",
    /// A register destination handed back as an address is: unmarked, its bit 0 on it.
    Bit0 = "bit0",
    /// A Thumb return address without its bit.
    ThumbLr = "thumb-lr",
    /// The destination register not parked before the write-back.
    ParkOrder = "park-order",
    /// A callee-saved pair popped the other way round.
    PairOrder = "pair-order",
    /// `cset` of the opposite condition.
    CsetInvert = "cset-invert",
    /// An immediate of 0x1000s without its shift.
    ImmShifted = "imm-shifted",
    /// A negative displacement added.
    AddconstSign = "addconst-sign",
    /// A block one record longer than the limit.
    MaxRecords = "max-records",
    /// The pc a Thumb record reads taken eight ahead, as an ARM record's is.
    ThumbPc = "thumb-pc",
    /// A sum of two floats with its operands the other way round: the other one's NaN.
    VaddOrder = "vadd-order",
    /// A product and a sum of floats rounded once, where the product is rounded first.
    VmlaFused = "vmla-fused",
    /// A compare of floats that leaves V clear when it is unordered.
    VcmpUnordered = "vcmp-unordered",
    /// A sum of single lanes made as a sum of words: the lanes of another kind.
    VnLaneKind = "vn-lane-kind",
    /// A product and a sum of single lanes rounded once, where the product is rounded first.
    VnMlaFused = "vn-mla-fused",
    /// A maximum of single lanes that answers its first operand for a NaN, where the second is answered.
    VnMaxNan = "vn-max-nan",
    /// A block that goes round taking a turn with one instruction less left than the turn runs.
    TurnLeft = "turn-left",
    /// A block entered by a link with one instruction less left of the slice than it runs.
    LinkLeft = "link-left",
    /// A shift by a register left as the host makes it, its amount taken by thirty-two: by
    /// thirty-two the value back, where the guest has nought or the sign.
    ShiftWraps = "shift-32",
    /// The first word of a load of two put straight in its register where that register is
    /// the base: a fault at the second access is run again from the word loaded.
    PairBase = "ldrd-base",
    /// The second access of a load or a store of two words given the line of the record after
    /// it: a fault there goes on past the record with its second word not moved.
    PairSecond = "ldrd-second",
    /// lr written by a call under a condition whether or not the call is made.
    CallLinks = "call-links",
    /// The second register of a long multiply given the product's low word.
    LongHigh = "long-high",
    /// A shift with the flags that leaves C as it was, where it is the last bit shifted out.
    ShiftCarry = "shift-carry",
    /// A logical operation or a test with the flags that leaves C as it was, where its operand
    /// two was shifted.
    LogicCarry = "logic-carry",
    /// A sum of a rotated register made of the register as it was.
    SumRotation = "sum-ror",
    /// A table branch that goes past the record by its entry, where it goes by twice it.
    TableEntry = "table-entry",
    /// A rounding halving add of integer lanes read with the other sign.
    VnRhaddSign = "vn-rhadd-sign",
    /// The two registers of a permute each given the other's lanes.
    VnPermuteHalves = "vn-permute-halves",
    /// A widening add or multiply whose lanes are widened with the other sign.
    VnWidenSign = "vn-widen-sign",
    /// A rounding shift or narrow that adds no half before it shifts.
    VnNarrowRound = "vn-narrow-round",
    /// The two members of a structure each loaded into or stored from the other's register.
    VnStructureMembers = "vn-structure-members",
    /// The float cache kept past a record that writes float registers it is not told of: the
    /// next record reads the value the register had before.
    FloatBehind = "float-behind",
    /// The float cache kept past a record under a condition, as if the record had run: where
    /// it did not, the next record reads the value it would have written.
    FloatSkipped = "float-skipped",
    /// The loop's entry into a block with the host's flags as the loop left them, and not the
    /// guest's from the state: a block that reads a flag before it sets one reads the loop's.
    EntryFlags = "entry-flags",
    /// The way back to the loop storing the guest's registers after it pops what the loop's
    /// entry pushed: r12, sp and lr are given what the loop had in their homes.
    LeaveOrder = "leave-order",
    /// A guest's DMB, DSB or ISB made no word, as a NOP is: what the emitter made of one until
    /// 2026-12-13, which lets the host reorder what the guest's threads ordered.
    BarrierDropped = "barrier-dropped",
    /// The block cache answered without its record compared. The loop's.
    CacheTag = "cache-tag",
    /// A block entry not counted. The loop's.
    Entries = "entries",
    /// A fault in a later turn of a block that goes round put back as one in its first: the
    /// turns before it are not counted, and the instructions they ran are counted again when
    /// the next slice runs them over. The loop's.
    TurnFault = "turn-fault",
    /// A link made where the host answered the arrival: to the block the stand-in at the
    /// address came back to, which the next time is entered with the stand-in not run. The
    /// loop's.
    LinkStandin = "link-standin",
    /// The links left as they are where what was compiled is forgotten: a thread goes on from
    /// block to block of those made before the null page's switch was thrown. The loop's.
    LinkKept = "link-kept",
    /// Whether a block may go round inside itself asked of the interpreter it is made for
    /// and of no other: one that has a stand-in at the block's first record, and came
    /// later or falls into the block, is not answered by it from the second turn on. The
    /// loop's.
    TurnStandin = "turn-standin",
    /// A door of the table of arrivals shown, or left, where the host answers the arrival
    /// for an interpreter the JIT has seen: one with a stand-in at the address is answered
    /// with the function's own block. The loop's.
    ProbeStandin = "probe-standin",
    /// The table of arrivals left as it is by the process's two switches: a thread going
    /// from block to block by what its ways out find there does not come back to the loop
    /// for a memory watch armed, and goes on among the blocks forgotten for the null page.
    /// The loop's.
    ProbeKept = "probe-kept",
    /// The cache in front of the blocks left showing what it showed where what was compiled is
    /// forgotten: the next lookup of a record finds the block made before the null page's switch
    /// was thrown, and a load from the null page in it is no fault. The loop's.
    CacheKept = "cache-kept",
}

impl Mutation {
    /// The mutation a number of the C++'s `JitMutation` is; nought is none, and so is a number
    /// past the list.
    pub fn from_number(number: u32) -> Option<Mutation> {
        let index = usize::try_from(number.checked_sub(1)?).ok()?;
        Mutation::ALL.get(index).copied()
    }
}
