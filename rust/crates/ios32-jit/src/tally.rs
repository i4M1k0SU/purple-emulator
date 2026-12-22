//! Why an instruction of a JIT's slice was the interpreter's, and the sum of what a session's
//! interpreters counted.
//!
//! A JIT is a session's, and every thread of the session is in it at once. What a slice did --
//! how many blocks it entered and how it came to each, how often the interpreter walked for it
//! and what it walked -- is counted where no other thread writes: in the state the slice runs
//! over, `ios32_interpreter::Tally`, by the thread that runs it. An interpreter hands what it
//! has counted to its JIT when it ends, and one that lives long now and then ([`Sums::take`]);
//! what the JIT says of itself is the sum.
//!
//! An instruction that did not run inside a block was walked by the interpreter's own loop,
//! and each has one [`Cause`]. The first eight are of the record: what the emitter would not
//! take of it, by what would have to be built for it to. They are read off the one list of
//! opcodes ([`crate::form`]) and the reason the emitter gave. The last six are of the walk,
//! whatever the records were.

use core::sync::atomic::{AtomicU64, Ordering};

use ios32_interpreter::{TALLY_WALKED, Tally};
use ios32_ir::{Op, Record};

use crate::emit::Refused;
use crate::form::{Family, Form, form};

/// Why an instruction was walked by the interpreter and did not run inside a block.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u8)]
pub enum Cause {
    /// The pc where a register is read or written, in a form the emitter does not take.
    Pc,
    /// Another form of an opcode the emitter takes: a computed pc under a condition, an operand
    /// rotated through the carry, a narrow load of the pc, a block move of nothing or with its
    /// base in its list.
    Form,
    /// A VFP load, store or move: VLDR, VSTR, VLDM, VSTM, VMOV.
    VfpMove,
    /// VFP arithmetic, a compare, a conversion, and the status register.
    VfpArithmetic,
    /// The NEON a compiler writes for scalars and its loads and stores, where the emitter does
    /// not take the record: lanes or operands the host has no one instruction for -- a minimum
    /// of integer lanes, a product of sixty-four-bit ones -- one element loaded or stored,
    /// and structures of several.
    Neon,
    /// Every other NEON opcode.
    NeonRest,
    /// A bit field, a doubleword load or store, a long multiply: a transfer of two registers that
    /// are no pair, and a record of the four the emitter takes that is walked all the same.
    Fields,
    /// Any other opcode the emitter leaves to the interpreter.
    Rest,
    /// The end of a slice: what was left of it was shorter than the block it ended in.
    SliceEnd,
    /// A record nobody had verified, which the interpreter verifies on its way past.
    Unverified,
    /// The rest of a slice with a memory watch armed.
    Watch,
    /// The record a fault inside a block was put back to.
    Fault,
    /// A block the code buffer had no room for.
    NoRoom,
    /// A block that was not entered: it holds floating-point arithmetic, and FPSCR had a
    /// length or a stride set, under which one such instruction is several; or it holds NEON's
    /// float arithmetic, and FPSCR's mode was not ARMv7's standard value, which that runs under.
    NotEntered,
}

/// How many of the causes are of a record: the first of [`Cause::ALL`].
pub const OF_A_RECORD: usize = 8;

impl Cause {
    /// Every cause, at its number: where `Tally::walked` counts it.
    pub const ALL: [Cause; TALLY_WALKED] = [
        Cause::Pc,
        Cause::Form,
        Cause::VfpMove,
        Cause::VfpArithmetic,
        Cause::Neon,
        Cause::NeonRest,
        Cause::Fields,
        Cause::Rest,
        Cause::SliceEnd,
        Cause::Unverified,
        Cause::Watch,
        Cause::Fault,
        Cause::NoRoom,
        Cause::NotEntered,
    ];

    /// The cause, for a report: it ends "N were ...".
    pub const fn text(self) -> &'static str {
        match self {
            Cause::Pc => "the pc where no form takes it",
            Cause::Form => "another form of an opcode the emitter takes",
            Cause::VfpMove => "a VFP load, store or move",
            Cause::VfpArithmetic => "VFP arithmetic, a compare or a conversion",
            Cause::Neon => "NEON arithmetic on whole registers, a load, a store or a duplicate",
            Cause::NeonRest => "other NEON",
            Cause::Fields => "a bit field, a doubleword transfer or a long multiply",
            Cause::Rest => "another opcode the emitter leaves",
            Cause::SliceEnd => "the end of a slice inside a block",
            Cause::Unverified => "a record nobody had verified",
            Cause::Watch => "a memory watch armed",
            Cause::Fault => "a fault inside a block, run again",
            Cause::NoRoom => "a block the code buffer had no room for",
            Cause::NotEntered => "a block not entered, with FPSCR's length or stride set or its mode not iOS's default",
        }
    }

    /// Where `Tally::walked` counts it.
    pub const fn number(self) -> usize {
        self as usize
    }

    /// Why the record the emitter declined a block at is the interpreter's: by the reason it
    /// gave, and for an opcode it takes no form of, by the opcode. `op` is `None` for a number
    /// that names no opcode.
    pub(crate) const fn of(op: Option<Op>, why: Refused) -> Cause {
        match why {
            Refused::Pc => Cause::Pc,
            Refused::NotMine => Cause::of_opcode(op),
            Refused::NotAnOpcode => Cause::Rest,
            Refused::FpscrRounding => Cause::VfpArithmetic,
            // Of NEON, by the opcode's: the forms of the NEON a compiler writes for scalars and
            // their loads, or the rest.
            Refused::Vector => Cause::of_opcode(op),
            Refused::Pair => Cause::Fields,
            Refused::Pool
            | Refused::PredicatedPcWrite
            | Refused::Shift
            | Refused::PredicatedExit
            | Refused::NarrowPcLoad
            | Refused::EmptyList
            | Refused::StoredPc
            | Refused::WritebackInList => Cause::Form,
        }
    }

    /// Why a record of an opcode is the interpreter's where nothing else is known of it: the
    /// family of an opcode the emitter leaves, and a form of one it takes.
    pub(crate) const fn of_opcode(op: Option<Op>) -> Cause {
        let Some(op) = op else { return Cause::Rest };
        match form(op) {
            Form::Interpreter(family) => match family {
                Family::VfpArithmetic => Cause::VfpArithmetic,
                Family::Neon => Cause::Neon,
                Family::NeonRest => Cause::NeonRest,
                Family::Rest => Cause::Rest,
            },
            Form::Nothing
            | Form::Fence
            | Form::ClearExclusive
            | Form::Move { .. }
            | Form::MoveWide
            | Form::MoveTop
            | Form::Logic { .. }
            | Form::Test { .. }
            | Form::Arith(_)
            | Form::Shift(_)
            | Form::Multiply(_)
            | Form::Divide { .. }
            | Form::Extend { .. }
            | Form::Unary(_)
            | Form::Memory(_)
            | Form::Multi { .. }
            | Form::Branch
            | Form::Call { .. }
            | Form::Exchange { .. }
            | Form::CompareBranch { .. } => Cause::Form,
            // A bit field, a transfer of two words or a long multiply the emitter takes, walked
            // all the same: under the cause they were walked under before it took them.
            Form::Extract { .. } | Form::Insert { .. } | Form::Pair { .. } | Form::Long { .. } => Cause::Fields,
            // A table branch, likewise: under "another opcode the emitter leaves".
            Form::Table { .. } => Cause::Rest,
            // A record of floating point the emitter takes, walked all the same: under the
            // causes they were walked under before it took them.
            Form::FloatMemory { .. } | Form::FloatMulti { .. } | Form::FloatCore(_) | Form::FloatMove { .. } => {
                Cause::VfpMove
            }
            Form::FloatArith(_) | Form::FloatUnary(_) | Form::FloatConvert | Form::FloatCompare | Form::FloatFlags => {
                Cause::VfpArithmetic
            }
            // And a record of NEON the emitter takes, likewise.
            Form::VectorArith(_)
            | Form::VectorBits(_)
            | Form::VectorSign(_)
            | Form::VectorConvert
            | Form::VectorMemory { .. }
            | Form::VectorSpread(_)
            | Form::LaneToCore
            | Form::CoreToLane => Cause::Neon,
            // And the rest of NEON the emitter takes since unit 7j, under "other NEON" as
            // before, so that a phone's line before and after says the same of the same record.
            Form::VectorHalving
            | Form::VectorPermute(_)
            | Form::VectorWiden(_)
            | Form::VectorNarrow(_)
            | Form::VectorRoundingShift
            | Form::VectorStructures { .. } => Cause::NeonRest,
        }
    }

    /// The same of a record walked after the one a walk began at.
    pub(crate) fn of_walked(rec: &Record) -> Cause {
        Cause::of_opcode(rec.opcode())
    }
}

/// Why a walk is the interpreter's, as the JIT keeps it of the record a walk begins at.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Why {
    /// Every instruction of the walk is counted for this one cause: a stretch the emitter
    /// declined whose records all have it -- one record alone, most often -- and a walk whose
    /// cause is the walk's own, whatever its records are. However far the walk goes: the
    /// branch a compare is answered with is counted with its compare.
    All(Cause),
    /// A stretch the emitter declined, of records with more than one cause between them.
    Mixed {
        /// Why the first is declined.
        first: Cause,
        /// How many records the stretch is.
        records: u32,
        /// How many of them each cause of a record has: what a walk of the whole stretch
        /// adds, in one go. As wide as the counts they are added to: adding them is eight
        /// loads, four sums and four stores of two words each.
        by_cause: [u64; OF_A_RECORD],
    },
}

impl Why {
    /// A stretch's first record, declined for `first`, before the records after it are counted.
    pub(crate) const fn declined(first: Cause) -> Why {
        Why::All(first)
    }

    /// The stretch so far and one record more, walked for `cause`, which is a record's:
    /// `records` is how many the stretch was before it.
    pub(crate) fn and(self, records: u32, cause: Cause) -> Why {
        let (first, mut by_cause) = match self {
            Why::All(all) if all == cause => return self,
            Why::All(all) => {
                let mut by_cause = [0; OF_A_RECORD];
                if let Some(n) = by_cause.get_mut(all.number()) {
                    *n = u64::from(records);
                }
                (all, by_cause)
            }
            Why::Mixed { first, by_cause, .. } => (first, by_cause),
        };
        if let Some(n) = by_cause.get_mut(cause.number()) {
            *n = n.saturating_add(1);
        }
        Why::Mixed { first, records: records.saturating_add(1), by_cause }
    }
}

/// What the interpreters of a JIT have handed in: each count of a [`Tally`] summed. On lines of
/// their own: an interpreter adds to them when it ends and now and then, and the cache in front
/// of the blocks is read on the way to every block.
#[repr(align(128))]
#[derive(Default)]
pub(crate) struct Sums {
    slices: AtomicU64,
    steps: AtomicU64,
    arrived: AtomicU64,
    fell: AtomicU64,
    walks: AtomicU64,
    walks_arrived: AtomicU64,
    walked: [AtomicU64; TALLY_WALKED],
    turns: AtomicU64,
    turns_cut: AtomicU64,
    host_arrivals: AtomicU64,
    imports_answered: AtomicU64,
    import_stops: AtomicU64,
    linked: AtomicU64,
    tabled: AtomicU64,
    probed: AtomicU64,
    probes_missed: AtomicU64,
    missed: AtomicU64,
    found_behind: AtomicU64,
}

/// What an interpreter has counted of slices that have ended is handed in at the end of a slice
/// once it is this many instructions: often enough that what a thread still holds when its
/// session ends is nothing beside what it ran, and seldom enough to be no write at all.
pub(crate) const HAND_IN: u64 = 1 << 16;

impl Sums {
    /// Adds what `tally` has counted and clears it, but for the slice it has open.
    pub(crate) fn take(&self, tally: &mut Tally) {
        let Tally {
            open,
            from,
            slices,
            steps,
            arrived,
            fell,
            walks,
            walks_arrived,
            walked,
            turns,
            turns_cut,
            host_arrivals,
            imports_answered,
            import_stops,
            linked,
            tabled,
            probed,
            probes_missed,
            missed,
            found_behind,
        } = *tally;
        // A count of nought is not written.
        let add = |sum: &AtomicU64, n: u64| {
            if n != 0 {
                sum.fetch_add(n, Ordering::Relaxed);
            }
        };
        add(&self.slices, slices);
        add(&self.steps, steps);
        add(&self.arrived, arrived);
        add(&self.fell, fell);
        add(&self.walks, walks);
        add(&self.walks_arrived, walks_arrived);
        for (sum, n) in self.walked.iter().zip(walked) {
            add(sum, n);
        }
        add(&self.turns, turns);
        add(&self.turns_cut, turns_cut);
        add(&self.host_arrivals, host_arrivals);
        add(&self.imports_answered, imports_answered);
        add(&self.import_stops, import_stops);
        add(&self.linked, linked);
        add(&self.tabled, tabled);
        add(&self.probed, probed);
        add(&self.probes_missed, probes_missed);
        add(&self.missed, missed);
        add(&self.found_behind, found_behind);
        *tally = Tally { open, from, ..Tally::default() };
    }

    /// The sums, as a tally with no slice open.
    pub(crate) fn sum(&self) -> Tally {
        let read = |sum: &AtomicU64| sum.load(Ordering::Relaxed);
        let mut walked = [0; TALLY_WALKED];
        for (n, sum) in walked.iter_mut().zip(&self.walked) {
            *n = read(sum);
        }
        Tally {
            open: 0,
            from: 0,
            slices: read(&self.slices),
            steps: read(&self.steps),
            arrived: read(&self.arrived),
            fell: read(&self.fell),
            walks: read(&self.walks),
            walks_arrived: read(&self.walks_arrived),
            walked,
            turns: read(&self.turns),
            turns_cut: read(&self.turns_cut),
            host_arrivals: read(&self.host_arrivals),
            imports_answered: read(&self.imports_answered),
            import_stops: read(&self.import_stops),
            linked: read(&self.linked),
            tabled: read(&self.tabled),
            probed: read(&self.probed),
            probes_missed: read(&self.probes_missed),
            missed: read(&self.missed),
            found_behind: read(&self.found_behind),
        }
    }

    pub(crate) fn clear(&self) {
        let Sums {
            slices,
            steps,
            arrived,
            fell,
            walks,
            walks_arrived,
            walked,
            turns,
            turns_cut,
            host_arrivals,
            imports_answered,
            import_stops,
            linked,
            tabled,
            probed,
            probes_missed,
            missed,
            found_behind,
        } = self;
        let scalars = [
            slices,
            steps,
            arrived,
            fell,
            walks,
            walks_arrived,
            turns,
            turns_cut,
            host_arrivals,
            imports_answered,
            import_stops,
            linked,
            tabled,
            probed,
            probes_missed,
            missed,
            found_behind,
        ];
        for sum in scalars.into_iter().chain(walked) {
            sum.store(0, Ordering::Relaxed);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_cause_is_at_its_number_and_the_first_eight_are_of_a_record() {
        for (number, cause) in Cause::ALL.into_iter().enumerate() {
            assert_eq!(cause.number(), number, "{cause:?}");
            assert!(!cause.text().is_empty());
        }
        assert_eq!(Cause::ALL[OF_A_RECORD - 1], Cause::Rest);
        assert_eq!(Cause::ALL[OF_A_RECORD], Cause::SliceEnd);
        assert_eq!(Cause::ALL[TALLY_WALKED - 1], Cause::NotEntered);
        // Every opcode has a cause that is a record's, and every reason one too.
        for op in (0..=u16::MAX).filter_map(Op::from_u16) {
            assert!(Cause::of_opcode(Some(op)).number() < OF_A_RECORD, "{op:?}");
        }
        for why in Refused::ALL {
            assert!(Cause::of(Some(Op::Add), why).number() < OF_A_RECORD, "{why:?}");
        }
    }

    #[test]
    fn an_opcode_is_walked_for_what_would_have_to_be_built_to_take_it() {
        for (op, cause) in [
            (Op::Vldr, Cause::VfpMove),
            (Op::Vstm, Cause::VfpMove),
            (Op::VmovCoresToD, Cause::VfpMove),
            (Op::Vadd, Cause::VfpArithmetic),
            (Op::Vcmp, Cause::VfpArithmetic),
            (Op::Vmrs, Cause::VfpArithmetic),
            (Op::Vcvt, Cause::VfpArithmetic),
            (Op::Vnmul, Cause::VfpArithmetic),
            (Op::Vneg, Cause::VfpArithmetic),
            (Op::VcvtFix, Cause::VfpArithmetic),
            (Op::Vmsr, Cause::VfpArithmetic),
            (Op::VnMul, Cause::Neon),
            (Op::VnLd1, Cause::Neon),
            (Op::VnDup, Cause::Neon),
            (Op::VnRev, Cause::NeonRest),
            (Op::VnZip, Cause::NeonRest),
            (Op::Ubfx, Cause::Fields),
            (Op::Strd, Cause::Fields),
            (Op::Umull, Cause::Fields),
            (Op::Tbb, Cause::Rest),
            (Op::Svc, Cause::Rest),
            // An opcode the emitter takes, walked: some form of it -- but for floating point,
            // which is walked under what it was walked under before the emitter took it.
            (Op::Add, Cause::Form),
            (Op::B, Cause::Form),
        ] {
            assert_eq!(Cause::of_opcode(Some(op)), cause, "{op:?}");
            assert_eq!(Cause::of(Some(op), Refused::NotMine), cause, "{op:?}");
        }
        assert_eq!(Cause::of_opcode(None), Cause::Rest);
        assert_eq!(Cause::of(Some(Op::Add), Refused::Pc), Cause::Pc);
        assert_eq!(Cause::of(Some(Op::Lsl), Refused::Shift), Cause::Form);
        assert_eq!(Cause::of(Some(Op::Bl), Refused::PredicatedExit), Cause::Form);
        assert_eq!(Cause::of(Some(Op::Vcvt), Refused::FpscrRounding), Cause::VfpArithmetic);
        assert_eq!(Cause::of(Some(Op::Vldm), Refused::Pc), Cause::Pc);
    }

    #[test]
    fn a_stretch_counts_its_records_by_cause_once_they_have_more_than_one() {
        // Of one cause, however long: that cause, and nothing counted.
        let mut why = Why::declined(Cause::VfpMove);
        for records in 1..=3 {
            why = why.and(records, Cause::VfpMove);
            assert_eq!(why, Why::All(Cause::VfpMove));
        }
        // A second cause: the four so far, and it.
        why = why.and(4, Cause::VfpArithmetic);
        assert_eq!(why, Why::Mixed { first: Cause::VfpMove, records: 5, by_cause: [0, 0, 4, 1, 0, 0, 0, 0] });
        for records in 5..4_095 {
            why = why.and(records, Cause::Neon);
        }
        assert_eq!(why, Why::Mixed { first: Cause::VfpMove, records: 4_095, by_cause: [0, 0, 4, 1, 4_090, 0, 0, 0] });
    }

    #[test]
    fn what_is_handed_in_is_summed_and_cleared_and_a_slice_that_is_open_stays_open() {
        let sums = Sums::default();
        let mut walked = [0; TALLY_WALKED];
        walked[Cause::VfpMove.number()] = 5;
        walked[Cause::NoRoom.number()] = 1;
        let mut tally = Tally {
            open: 1,
            from: 77,
            slices: 2,
            steps: 100,
            arrived: 3,
            fell: 4,
            walks: 6,
            walks_arrived: 1,
            walked,
            turns: 10,
            turns_cut: 11,
            host_arrivals: 7,
            imports_answered: 8,
            import_stops: 9,
            linked: 12,
            tabled: 13,
            probed: 14,
            probes_missed: 15,
            missed: 16,
            found_behind: 17,
        };
        let handed = Tally { open: 0, from: 0, ..tally };
        sums.take(&mut tally);
        assert_eq!(tally, Tally { open: 1, from: 77, ..Tally::default() });
        assert_eq!(sums.sum(), handed);
        // Again: added to what is there.
        tally.fell = 2;
        tally.steps = 1;
        sums.take(&mut tally);
        assert_eq!(sums.sum(), Tally { fell: 6, steps: 101, ..handed });
        sums.clear();
        assert_eq!(sums.sum(), Tally::default());
    }
}
