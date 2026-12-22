//! The emitter: the records from an address on, in; one block's words, out.
//!
//! A block is its body -- the records' words -- with two entries in front of it and one end
//! behind it, however control arrives there: the block's count of itself, its ways out, one for
//! each address it can leave for, and the way back to the loop, which they share.
//!
//! The guest's registers and flags are the host's from block to block, and not a block's
//! alone: each guest register lives in a host register of its own, the same in every block
//! (`crate::cache`), and the guest's flags in the host's NZCV. The loop's entry into a block
//! pushes the three callee-saved homes, loads every register into its home and brings the
//! flags; the way back to the loop stores every register, writes the flags a byte each and
//! pops; and a block that goes on into another -- by a link, by what the table of arrivals
//! shows, or round itself -- does none of that. So the body neither loads nor writes back a
//! register, and the two ends of a block between blocks are its count, its way out and the
//! next block's test of what is left. What the loop pays for it is every register on its way
//! into a block and out, where a block used to load what it read and store what it wrote.
//!
//! Two properties of the record are what keep this small. Guest memory is one 4 GiB window at a
//! fixed host base, so a guest access is one instruction ([`A64::Guest`]). And ARM32 and arm64
//! define N, Z, C and V alike for add and subtract, so the guest's flags are the host's own
//! ([`Flags`]); the one place the two models differ is a logical operation, which leaves C and
//! V alone on ARM32 and clears them on arm64 (`set_nz_only`). Nothing a block computes in takes
//! the host's flags but what sets the guest's, and a compare of floating point, which parks
//! the guest's in a scratch register for the `vmrs` after it.
//!
//! An instruction is emitted or refused whole. [`Emitter::one`] answers `Result`, every refusal
//! is a `?` with its reason, and what a refused instruction had done by then is undone by
//! value: the words are cut back to where they were and the [`State`] is the copy taken before.
//!
//! A block is a stretch of one straight line -- the records the interpreter would fall through,
//! one into the next, with no arrival between them -- and runs all of it or is not entered: that
//! is what lets a block count itself as its records and a slice stop where the interpreter's
//! would. So a block never ends between a compare and the conditional branch after it, which
//! the interpreter answers as one step of two instructions; and what the interpreter adds to an
//! address the image was built with, the slide of where it was loaded, the block adds too.
//!
//! A block counts itself. It is handed what is left of the slice in a register ([`X::LEFT`])
//! and hands it back less its records, beside where the guest goes next; and on its way out
//! it adds its records to the state's count of instructions and its compares answered with
//! their branch to the count of those, in its own words. So whoever comes to a block needs to
//! know one thing of it, that what is left is enough for it, and nothing of what it ran.
//!
//! Where a block's last record branches to its own first -- a loop of one block -- and the arrival
//! that branch would make is one the loop would take itself and answer with that same record
//! ([`Turns`]), the block goes round inside itself. The turn is four words: the branch's own
//! condition; what is left, less a turn; over the next where that is less than nought
//! ([`A64::LeaveIfNegative`], which asks nothing of the flags); and the branch back, which is a
//! `b` and nothing else so that it may be written over ([`Round`]). The guest's registers stay in
//! their homes from one turn to the next, and the flags in the host's NZCV, as from one block to
//! the next: every turn begins with them where the first does. Nothing is counted in memory on the
//! way round. What was left when the block was entered is put in the state once, in front of the
//! first turn (`Interpreter::turns_from`), and on the way out the instructions run are that less
//! what is left now, the turns those by the block's length, and the compares the turns' -- added
//! to the counts once. A block leaves a loop as it leaves any block: by the branch not taken, or,
//! with less left than a turn runs, for its own first record, where the loop finds the block too
//! long for what is left and the interpreter runs the slice out.
//!
//! A block leaves for an address by a way out of its own ([`Emitter::way`], [`Leave`]): a branch
//! of one word, `b` to the word after it, and behind that a branch to the way back to the loop. By
//! then the block has left everything as the next record finds it -- the registers in their homes,
//! the flags in the host's, itself counted in the state -- so the first branch may as well go into
//! another block: that is a link, which whoever keeps the block's books has written over the
//! branch, and takes away again by writing the branch back. A `b` is the one instruction a block
//! has that may be written while a thread is executing it, and only with another `b`; so it is the
//! only word ever changed, and the turn's branch back is one too. What a way out answers is
//! sixty-four bits loaded from behind the block's words, into `S0` before the branch: the address
//! as the emitter leaves them, and where the JIT keeps the way out once it has written that there
//! ([`A_WAY`]). They stay in `S0` across a link, for the block linked to.
//!
//! That block is entered past where the loop enters it ([`Layout::linked`]): it asks what
//! the loop asks before it enters a block -- that what is left of the slice is enough for
//! its records, and FPSCR's question where it has one -- counts the entry in the state's
//! tally, and goes on into the words the loop's entry comes to once it has loaded the homes.
//! Where the answer is no it has changed nothing, and goes by the block's first word to its
//! way back to the loop, which stores what the block before left and returns what is in
//! `S0`: the way out that block left by, as it would have answered it.
//!
//! A block that leaves by what a register holds -- a return, a call through a pointer, a
//! load or a pop of the pc -- has no address to be linked to. Where it is a JIT's, and the
//! JIT keeps a table of the arrivals it has an answer for ([`Emitter::probe_arrivals`],
//! `crate::arrivals`), such a way out asks the table itself ([`Emitter::probe`]): the slot of
//! the value's address, whether what is shown there is for that address in the instruction
//! set the value's bit 0 names, and whether its record is of the image this interpreter has
//! cached. Where all three hold it goes on into the block shown, at that block's entry for
//! links, with what it would have answered the loop still in `S0` and the guest's registers
//! and flags where a link leaves them; anywhere else it answers the loop, marked
//! ([`PROBED`]). It is asked only where the value is all the loop would
//! need: bit 0 of it the set, and no record the line goes on to. What it reads is one cell
//! and one table of the JIT's, which whoever throws one of the process's two switches empties
//! or has name nothing.
//!
//! The pc is no register of a block's: nothing keeps it while a block runs. Where a record
//! reads r15 -- `add r0, pc`, `ldr r0, [pc, r1]`, `mov r0, pc` -- what it reads is a constant,
//! known when the block is made: the interpreter writes r15 before each record it runs, the
//! record's own address with bit 0 off and eight more in ARM or four in Thumb, with no
//! alignment (a literal's aligned pc is the lowering's, which leaves such a record an address
//! and no register at all), and the emitter puts that number in a scratch register
//! ([`Emitter::reads`]). A block is made at the address its records run at, so the slide is in
//! it already. Where a record computes into r15 with no condition -- `add pc, pc, r0, lsl #2`,
//! a jump through a table -- the block leaves by the value, as `mov pc` does, and sets no flag:
//! the interpreter's arm returns before it would.
//!
//! The scalar floating point is the host's own, an instruction for an instruction and in the
//! interpreter's operand order -- which operand a host instruction is given first decides
//! which NaN it answers, and `tests/vfp_oracle.txt` is the record of what the interpreter
//! answers. The guest's float registers are in the state, which every record that writes one
//! writes; the float cache (`crate::floats`) keeps beside it which host register holds the
//! value of which guest register, so that the record after reads that register and not the
//! state -- a store and a load of the same bytes back to back, which the host waits on, and a
//! load of a double after a store of a single of it, which it waits on longer. Nothing of it
//! is written back anywhere: the state has every value at every word, and the cache is
//! emptied wherever it may be wrong (after a record that writes floats it is not told of, after
//! a record under a condition), and at a block's start. A compare parks the guest's flags in a
//! scratch register and leaves FPSCR's four flags in the state as the host's `fcmp` left its
//! own; the `vmrs` after it finds them there still: the host's NZCV is then the guest's, with
//! no word emitted. Any other record after the compare, and the block's end, put the guest's
//! back first.
//!
//! FPSCR's length and stride make one record of arithmetic several instructions, on a run of
//! registers; hand-written assembly of the VFP era sets them, and nothing a compiler writes
//! does. A block is emitted for the scalar case. So a block that holds such a record asks
//! FPSCR once, in front of everything else, and where either is set it answers that it was
//! not entered ([`NOT_ENTERED`]) and has changed nothing: the loop walks its records. Nothing
//! a block takes writes FPSCR's length or stride -- VMSR is the interpreter's -- so what was
//! asked holds to the block's end.
//!
//! FPSCR's mode -- its rounding, flush to zero and default NaN -- is the host's FPCR's while the
//! guest runs (`ios32_interpreter::fp_mode`), which the scalar floating point here answers under
//! as the guest's VFP did under FPSCR. NEON's float arithmetic is ARMv7's standard value's whatever
//! FPSCR says, which is FPCR's only while the mode is the one iOS starts a thread with: so a block
//! that holds NEON's float arithmetic asks a wider question in the same place, FPSCR's length,
//! stride and mode at once, and is not entered unless the mode is that one and there is no length
//! ([`Emitted::asks_mode`]); the interpreter walks it, and runs each such record between two
//! writes of FPCR. A block of scalar floating point alone asks nothing of the mode.
//!
//! The mode is put in FPCR where a run first needs it (`fp_mode::PENDING`): a run that is
//! integers alone writes FPCR at neither end. So a block that holds anything FPCR answers -- VFP's
//! arithmetic, its compares and conversions, NEON's float arithmetic -- asks that too, the one bit
//! more in the same question, or the question alone where it asked none
//! ([`Emitted::asks_live`]); the loop, answered that such a block was not entered while the mode
//! is pending, puts it in and enters the block again (`run`).
//!
//! The NEON a compiler writes for scalars is the host's own too, on the host's vector registers
//! and in the interpreter's instruction order (`ios32_interpreter`'s `neon`), which
//! `tests/neon_oracle.txt` is the record of: a sum and a product of singles take the first
//! operand before the second; a multiply-accumulate is the product rounded and then the
//! accumulator plus it, so of two NaNs the accumulator's is answered, where the scalar VMLA
//! answers the product's; a maximum is a compare and a select that answers the second operand
//! unless the first is greater, which is neither ARM's nor the host's `fmax`. A D operand is
//! loaded with nought above it and its low half stored, as the interpreter loads and stores
//! one. Integer lanes are taken where the record is one host instruction whatever the lanes'
//! sign -- add, subtract, multiply, the two accumulates, negate, absolute -- and a record the
//! host has no one instruction for is refused ([`Refused::Vector`]), with the records no
//! lowering makes: a Q operand named by the last D register, a lane past the end of its
//! register. A load of whole registers reads every one before it writes any, as the
//! interpreter's does: a fault at the last leaves the registers before it as they were.
//!
//! A guest access is the one word of a block that can fault, and a fault there is the guest's:
//! an address it has not mapped, or a page it guards and has a handler for. The block cannot
//! answer it -- the guest's registers are in the host's, and what the interpreter leaves at a
//! fault is its own business -- so beside each block the emitter writes a line an access
//! ([`AccessLine`]): which word it is, the record it is part of, and where the guest's registers
//! and flags were when that record began -- every register in its home and the flags in the
//! host's NZCV, whatever block came before. With that the fault is put back to the start of its
//! record and the interpreter runs the record, and faults in its own way. What that asks of the
//! emitter is that a record can be run from its start a second time after its first went as far
//! as any of its accesses: nothing a record changes before its last access may be something it
//! reads. A write-back lands after the access; a block load loads its own base last.
//!
//! A line says what its record began with in every turn of a block that goes round: every turn
//! begins with the registers in their homes and the flags in the host's, as the first does.
//! Whether a fault is in a later turn is read off what is left ([`Round`]), and so is how many
//! turns to count.
//!
//! One load faults that the host would let through: a load from the guest's null page, which a
//! device never maps (`__PAGEZERO`) and where it faults at the load. The page can be the host's
//! to read -- where the image's first segment starts at 0x1000 it shares a host page of 16 KB
//! with it -- so the interpreter asks before each load, and a block made while the switch is on
//! (`g_null_page_faults`, on for every guest; [`Emitter::guard_null_page`]) asks too: two words
//! in front of every load -- of one register or two, a block load, VLDR and VLDM, VLD1 and VLD2
//! of whole registers, TBB and TBH -- a shift of the lowest address it reads into a scratch
//! register and a branch if nothing is left of it, which touch no flag. The branch goes to a word
//! behind the block's return that faults in the host, at the host's own address nought, with a
//! line of its own that says what the load's does: so the guard leaves by the way a fault leaves,
//! and what is left is the interpreter's, to the word. A block made with the switch off -- by a
//! harness that holds the engines to what they read there -- has no such words, and is not run
//! while it is on: the loop drops what it has when the switch changes.

use ios32_interpreter::{Set, fp_mode};
use ios32_ir::{REG_PC, Record, answers};

use crate::a64::{
    A64, Access, CODE_OFFSET, Cond, Count, EXCL_VALID_OFFSET, FLAGS_OFFSET, FP_FLAGS_OFFSET, FPSCR_OFFSET, Field, Flag,
    FloatOne, FloatThree, FloatTwo, Half, Invert, Lanes, Logic, Narrow, NarrowShift, Permute, Precision, Reverse,
    SetFlags, Shift, Shifted, Sum, Unary, V, VectorInt, VectorOne, VectorSign, VectorTwo, WANT_OFFSET, Widen, X,
    d_offset, fp_flag_offset, s_offset,
};
use crate::arrivals::Door;
use crate::cache::{self, Guest, Homes, SAVED};
use crate::check::Mutation;
use crate::floats::Floats;
use crate::form::{
    Arith, CoreMove, FloatArith, FloatUse, Form, Multiply, Narrowing, Permutation, Spread, VectorArith, VectorBits,
    Widening, Width, form,
};
use crate::record::{
    BlockMode, FloatKind, LaneKind, NO_REGISTER, Predicate, RegShift, Span, by_one_lane, compares_signalling,
    compares_with_nought, extension_rotation, immediate_is_rotated, lanes, precision, rounds_by_fpscr,
    steps_a_word_further, unverified,
};

/// Where the guest's null page ends: a load below it is the fault a guest may ask for. The
/// interpreter's own bound (`ios32_interpreter`'s `null_page_fault`).
pub const NULL_PAGE: u32 = 0x1000;

/// How many records a block takes at most.
pub const MAX_RECORDS: u32 = 192;
/// A block takes no further record once its body is this many words.
pub const MAX_WORDS: usize = 4096;

/// Why the emitter would not take a record. The block ends before it and the interpreter runs
/// it; the reason is for the reports, which the opcode alone tells less.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
#[repr(u16)]
pub enum Refused {
    /// An opcode the emitter leaves to the interpreter: see [`form`].
    NotMine,
    /// A number that names no opcode.
    NotAnOpcode,
    /// The pc where the emitter has no form for it: written by an instruction that is no
    /// move, sum, bitwise operation or load of a word; read by a multiply, a divide, an
    /// extension or a `cbz`; the base of a block move, or of an access that writes it back;
    /// the register `blx` calls through; or written with the flags.
    Pc,
    /// No host register left. There are more of them than guest registers, so this is not
    /// reached; it is what an emitter with a shorter list would answer.
    Pool,
    /// A write of the pc under a condition by an instruction that computes it.
    PredicatedPcWrite,
    /// A rotate through the carry; or a shift by a register of an offset, which no encoding
    /// has and the interpreter would shift by the record's constant.
    Shift,
    /// An instruction under a condition that ends the block some other way than by a register.
    PredicatedExit,
    /// A load of the pc narrower than a word.
    NarrowPcLoad,
    /// A block move of no registers.
    EmptyList,
    /// A block store of the pc.
    StoredPc,
    /// A block move that writes back to a register in its own list.
    WritebackInList,
    /// A conversion that rounds by FPSCR's mode before it converts: VCVTR.
    FpscrRounding,
    /// A NEON record the host has no one instruction for -- a minimum of integer lanes, a
    /// product of sixty-four-bit ones, a conversion that is not between singles and words --
    /// or one no lowering makes: a Q operand named by the last D register, a lane past the
    /// end of its register, more registers than a load has.
    Vector,
    /// Two registers of one record that are no pair: a doubleword transfer whose registers ARM's
    /// encoding has no word for -- an odd first one, or a second that is not the one after it
    /// -- or one register for both words of a load of two or of a long multiply. The
    /// architecture leaves each undefined.
    Pair,
}

impl Refused {
    /// Every reason, at its number.
    pub const ALL: [Refused; 14] = [
        Refused::NotMine,
        Refused::NotAnOpcode,
        Refused::Pc,
        Refused::Pool,
        Refused::PredicatedPcWrite,
        Refused::Shift,
        Refused::PredicatedExit,
        Refused::NarrowPcLoad,
        Refused::EmptyList,
        Refused::StoredPc,
        Refused::WritebackInList,
        Refused::FpscrRounding,
        Refused::Vector,
        Refused::Pair,
    ];

    /// The reason, for a report.
    pub const fn text(self) -> &'static str {
        match self {
            Refused::NotMine => "the interpreter's opcode",
            Refused::NotAnOpcode => "no opcode",
            Refused::Pc => "the pc where no form takes it",
            Refused::Pool => "no host register left",
            Refused::PredicatedPcWrite => "a computed pc under a condition",
            Refused::Shift => "a shift through the carry, or by a register of an offset",
            Refused::PredicatedExit => "a way out under a condition",
            Refused::NarrowPcLoad => "a narrow load of the pc",
            Refused::EmptyList => "a block move of nothing",
            Refused::StoredPc => "a block store of the pc",
            Refused::WritebackInList => "write-back to a listed register",
            Refused::FpscrRounding => "a conversion rounded by FPSCR's mode",
            Refused::Vector => "NEON lanes or operands the host has no one instruction for",
            Refused::Pair => "two registers that are no pair",
        }
    }
}

/// Where the guest's flags are while a block is emitted.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Flags {
    /// In the four bytes of the shared state, as the loop finds and leaves them. No block is
    /// made with them there: they are, at the loop's entry into a block and on the way back.
    InState,
    /// In the host's NZCV, from a block's first word to its last.
    InHost,
}

/// What a register a block leaves by says of the instruction set it goes to.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Interwork {
    /// Its bit 0 is the set: `bx`, `blx`, a load or a pop of the pc, an ARM `mov pc`. The block
    /// hands the value back whole and marked ([`BY_VALUE`]), and the loop reads the bit.
    ByValue,
    /// Nothing: a Thumb `mov pc` stays in Thumb. The block hands back the address, bit 0 off.
    No,
}

/// The mark, in what a block answers, of a destination a register held: bit 0 of the low word
/// is then the instruction set and not part of the address. An address the record named has no
/// mark and no such bit.
pub const BY_VALUE: u64 = 1 << 32;

/// The mark, beside [`BY_VALUE`], of a block that was not entered: it holds a record FPSCR's
/// length and stride make several, and found one of them set. It has changed nothing, and its
/// records are the interpreter's to walk. No block that ran answers it: the bit is above the
/// word a destination is and above the one mark a destination has.
pub const NOT_ENTERED: u64 = 1 << 33;

/// The mark, beside [`BY_VALUE`], of a way out the state says more of: the block has put which
/// of its ways out it left by in its own word of the state (`Interpreter::turns_from`) as the
/// last thing it did. A block leaves so by a register's value where what the loop does next
/// is more than the value says: the line goes on past the block's last record, so that a
/// value that is the address after it is fallen into; or bit 0 of the value is no
/// instruction set, a Thumb write of the pc.
pub const SEE_WAY: u64 = 1 << 34;

/// The mark, beside [`BY_VALUE`], of a way out by a register's value that asked the table of
/// arrivals for a block at the value and came back to the loop all the same: nothing was
/// shown there, or what was shown is not this interpreter's to follow -- or, under
/// [`PROBE_HIT`] too, a block was found and was not to be entered, with less of the slice
/// left than it runs. Only a block of a JIT that was told where its table is asks
/// ([`Emitter::probe_arrivals`]).
pub const PROBED: u64 = 1 << 35;

/// The mark, beside [`PROBED`], of a way out that found a block in the table of arrivals,
/// counted itself as entering it and went there: answered by that block where it was not to
/// be entered, as the block before it would have answered. The count is then one too many,
/// and whoever reads the answer takes it back.
pub const PROBE_HIT: u64 = 1 << 36;

/// The mark of a way out to an address in what a block of a JIT answers: the rest of the word
/// is where the JIT keeps what that way out is -- where the guest goes, what the branch names,
/// whether the line goes on there, and whether the way out is linked. Every way out to an
/// address answers so, and only those: a block the emitter made for nobody -- the
/// differential's, and the oracles' -- has the address itself in the word, with no mark, as
/// [`Leave::literal`] says.
pub const A_WAY: u64 = 1 << 63;

/// How a block leaves by one of its ways out.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Leaves {
    /// To an address a record named. `falls` where that is the address after the block's
    /// last record and the line goes on there: the record there is fallen into, and is no
    /// arrival.
    To { next: u32, falls: bool },
    /// By what a register held, marked [`SEE_WAY`]. `interworks` where bit 0 of the value is
    /// the instruction set; where it is not, the value is an address as a record's is.
    Value { interworks: bool },
}

/// One way out of a block, as whoever keeps the block's books needs it: what it answers is
/// sixty-four bits the block loads from behind its words, and where it is to an address it
/// goes there by a branch of one word that a link is written over.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Leave {
    pub how: Leaves,
    /// Which word of the block the sixty-four bits begin at. As the emitter leaves them they
    /// are the address, for a way out to one, and nought for one by a value; a JIT writes
    /// there where it keeps the way out, before the block is where it runs.
    pub literal: u16,
    /// Which word is the branch -- `b` to the word after it, as made -- where the way out
    /// may be linked: none of a block's way out to its own first record with less left than
    /// a turn, and none by a value.
    pub branch: Option<u16>,
}

/// Where in a block's words what is not its body is: its two entries, its ways out, and what
/// a JIT that counts what runs has it count itself by.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Layout {
    /// Which word a link enters the block at: a test of what is left of the slice against
    /// the block's records, the count of the entry, and then the words the loop enters at.
    /// With less left the block is not entered, and what it answers is what the block that
    /// came here had in `x3`: the way out it left by, as if it had not been linked.
    pub linked: u16,
    /// Which word the loop enters the block at, having asked what a link's entry asks.
    pub entry: u16,
    /// Which word the two entries come together at, once the loop's has loaded the guest's
    /// registers and the way in by a link has counted itself; which word the way back to the
    /// loop begins at, and which word is past it.
    pub joined: u16,
    pub back: u16,
    pub back_end: u16,
    /// The ways out, in the order of their words.
    pub leaves: [Option<Leave>; 2],
    /// Of a block made to count itself: which words begin the sixty-four bits that are to
    /// be the addresses of its count of entries by a link, and of the turns it took inside
    /// itself.
    pub entries: Option<u16>,
    pub turns: Option<u16>,
}

impl Layout {
    const NONE: Layout =
        Layout { linked: 0, entry: 0, joined: 0, back: 0, back_end: 0, leaves: [None; 2], entries: None, turns: None };
}

/// What a branch from a block's last record to its own first is, as whoever has the block made
/// knows it of the state the block is made for.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Turns {
    /// An arrival the loop takes itself and answers with the block's first record, every
    /// time (`ios32_interpreter`'s `Place::is_its_own_arrival`): the block may go round
    /// inside itself.
    Inside,
    /// Somebody's to answer -- a stand-in, a stub, a record of the other instruction set at
    /// that address -- or not known: the block leaves, and the arrival is made.
    Asked,
}

/// A block that goes round inside itself, as a fault in it and a hand that would undo the turn
/// need it: where a turn begins and where the branch back to it is, among the block's words.
/// The branch is one word, a `b`; written over with a `b` to `undone`, the block leaves for
/// its own first record at the end of every turn, as a block made with [`Turns::Asked`] does,
/// and written back it goes round again.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Round {
    /// Which word of the block a turn begins at: the first of its body.
    pub top: u16,
    /// Which word is the branch back to it.
    pub back: u16,
    /// Which word the branch goes to instead where the turn is undone: what is left is put
    /// back as it was before the turn that is not taken, and the block counts what it ran
    /// and leaves.
    pub undone: u16,
}

/// The most words of a block that goes round: what the fourteen bits of the turn's branch
/// reached when that was a test, kept so that the blocks that go round are the ones that did.
const MAX_TURN_WORDS: usize = 7000;

/// The words the loop's entry into a block loads the guest's registers by, and the words the way
/// back to the loop stores them by: a pair a word, and r14 alone.
const LOADS: u32 = 8;
const STORES: u32 = 8;

/// FPSCR's length, bits 16 to 18, and stride, bits 20 and 21, from bit 16:
/// `ios32_interpreter`'s `fp_vectors`.
const LENGTH_AND_STRIDE: u16 = 0x37;

/// The same with the mode, bits 22 to 25: rounding, flush to zero, default NaN.
const LENGTH_STRIDE_AND_MODE: u16 = 0x3F7;

/// What those are where NEON's float arithmetic is FPCR's: no length, no stride, flush to zero
/// and the default NaN, to nearest -- FPSCR as iOS starts a thread with it.
const STANDARD_MODE: u16 = 0x300;

/// `fp_mode::PENDING` from bit 16: FPSCR's mode is still to be put in the host's FPCR.
const MODE_PENDING: u16 = (fp_mode::PENDING >> 16) as u16;

/// Whether a record's answer is the host's FPCR's: scalar VFP's arithmetic, the three of one
/// operand, the conversions and the compares, and NEON's float arithmetic. A block that holds
/// one is not entered while the guest's mode is still to be put in ([`Emitted::asks_live`]).
fn answers_under_fpcr(form: Form, rec: &Record) -> bool {
    matches!(form, Form::FloatArith(_) | Form::FloatUnary(_) | Form::FloatConvert | Form::FloatCompare)
        || under_the_standard_value(form, rec)
}

/// Whether a record is NEON's float arithmetic, which ARMv7 makes under FPSCR's standard value
/// whatever its mode: a block that holds one asks the mode ([`Emitted::asks_mode`]). A sign turned
/// or cleared is a bit, and a permute or a load of singles no arithmetic.
fn under_the_standard_value(form: Form, rec: &Record) -> bool {
    matches!(form, Form::VectorConvert)
        || (matches!(form, Form::VectorArith(_)) && LaneKind::of(rec) == LaneKind::Float)
}

/// How a block leaves: where the guest goes next, which is the block's value.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Exit {
    /// An address: the one after the block's last record, or a branch's target.
    To(u32),
    /// What a register holds: `bx`, `mov pc`, a load or a pop of the pc.
    Reg(X, Interwork),
    /// `b<cc>`.
    If { cond: Cond, taken: u32, otherwise: u32 },
    /// `bx<cc>`, and an instruction under a condition that writes the pc: by its value, each of
    /// them, where it is taken.
    RegIf { cond: Cond, reg: X, otherwise: u32 },
    /// `cbz` and `cbnz`.
    Zero { reg: X, nonzero: bool, taken: u32, otherwise: u32 },
}

/// What an instruction refused halfway has to leave as it found: the registers it took and
/// where the flags are. `Copy`, so that leaving it is one assignment and no field is forgotten.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct State {
    flags: Flags,
    /// Whether the record before was a compare of floating point that left the host's NZCV as
    /// it left FPSCR's four flags, with the guest's own in `S2` ([`State::parked`]): a `vmrs`
    /// next has nothing to do but say the host's are the guest's.
    compared: bool,
    /// Whether the guest's flags are in `S2` and not in the host's NZCV, where a compare of
    /// floating point parked them to leave FPSCR's there for a `vmrs` after it. The next
    /// record puts them back first, unless it is that `vmrs`; so does the block's end.
    parked: bool,
    /// Whether the block holds a record FPSCR's length and stride make several, and so asks
    /// before its first word.
    asks: bool,
    /// Whether it holds NEON's float arithmetic, and so asks FPSCR's mode too.
    asks_mode: bool,
    /// Whether it holds a record FPCR answers, and so asks whether the mode is in it.
    asks_live: bool,
    /// Which host registers hold the values of which guest float registers.
    floats: Floats,
}

/// Operand two in a host register, with the shift its consumer is to fold in.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Operand {
    reg: X,
    shift: Shifted,
    /// Whether it leaves a carry a flag-setting logical operation would take.
    carry_changes: bool,
}

/// Where a record that sets the flags leaves C: ARM32's logical operations and shifts take it
/// from the shifter, which arm64's do not.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Carry {
    /// As it was: nothing shifted out, a constant that is no rotation.
    Kept,
    /// Nought or one in a register: the last bit shifted out. Never the first two scratch
    /// registers, which the flags are made in.
    In(X),
    /// Known when the block is made: a rotated constant's bit 31, or a shift by a constant
    /// that leaves nothing of the word.
    Is(bool),
}

/// The bit a shift by a constant shifts out last: `ios32_interpreter`'s `Shift::apply`, by the
/// amount the record holds, which is the encoding's five bits or what a record nobody lowered
/// holds.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum ShiftedOut {
    /// None: a shift left or a rotation by nought.
    Nothing,
    /// That bit of the value.
    Bit(u8),
    /// Nought: a logical shift by more than thirty-two.
    Nought,
}

impl ShiftedOut {
    const fn of(kind: Shift, amount: u8) -> ShiftedOut {
        match (kind, amount) {
            (Shift::Lsl | Shift::Ror, 0) => ShiftedOut::Nothing,
            (Shift::Lsl, by @ 1..=32) => ShiftedOut::Bit(32u8.wrapping_sub(by)),
            (Shift::Lsl | Shift::Lsr, _) if amount > 32 => ShiftedOut::Nought,
            // Nought encodes thirty-two for the two shifts right, and the sign is all that is left
            // of an arithmetic one past it.
            (Shift::Lsr | Shift::Asr, 0) | (Shift::Asr, 32..) => ShiftedOut::Bit(31),
            (Shift::Lsr | Shift::Asr, by) => ShiftedOut::Bit(by.wrapping_sub(1)),
            // A rotation by thirty-two, sixty-four, ... is the word, and its carry the top bit.
            (Shift::Ror, by) => ShiftedOut::Bit((by.wrapping_sub(1)) & 31),
            (Shift::Lsl, _) => ShiftedOut::Nought,
        }
    }
}

/// Where a load or a store makes its access, worked out before it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Place {
    /// The host register that holds the effective address.
    addr: X,
    /// The base's new value, where the record writes one back: in a register that holds it
    /// until the access is made, since the write-back lands after it.
    written_back: Option<X>,
    /// The address itself, where it is known when the block is made: a literal's, with the
    /// slide, or the pc with a constant from it.
    known: Option<u32>,
}

/// One guest access of a block, and what the record it is part of began with: what a fault at
/// that word is put back to. The lines of a block are in the order of its words.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct AccessLine {
    /// Which word of the block makes the access.
    pub word: u16,
    /// The guest bytes of the block's records before this one: its address, from the block's.
    pub bytes: u16,
    /// The guest registers that are in their host registers and nowhere else when the record
    /// began, a bit a register, and every other still in the state: all fifteen, in every turn,
    /// since a block goes on from whatever block left the registers in their homes and the state
    /// has what the last way back to the loop stored ([`crate::cache::ALL`]).
    pub written: u16,
    /// How many records of the block come before this one, each of them run. None of them is
    /// half of a compare and its branch, which the interpreter counts apart: the branch of such
    /// a pair ends its block.
    pub before: u8,
    /// Where the guest's flags were when the record began, in every turn.
    pub flags: Flags,
}

/// What a record began with, kept while it is emitted for the lines of its accesses.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Began {
    bytes: u16,
    written: u16,
    before: u8,
    flags: Flags,
}

impl Began {
    const NOWHERE: Began = Began { bytes: 0, written: 0, before: 0, flags: Flags::InState };
}

/// What a block came to.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Emitted {
    /// How many records are in the block. Nought is no block: not even the first was taken, and
    /// there are no words.
    pub records: u32,
    /// Of the words, those that load the guest's registers, on the loop's entry: the same for
    /// every block.
    pub loads: u32,
    /// And those that store them, on the way back to the loop.
    pub stores: u32,
    /// The record that ended the block because the emitter would not take it: its opcode's number
    /// as the record has it, and why.
    pub declined: Option<(u16, Refused)>,
    /// Whether the block asks FPSCR's length and stride before its first word, and may answer
    /// [`NOT_ENTERED`].
    pub asks: bool,
    /// Whether it asks FPSCR's mode as well, holding NEON's float arithmetic, and is not entered
    /// unless the mode is ARMv7's standard value with no length or stride.
    pub asks_mode: bool,
    /// Whether it asks that FPSCR's mode is in the host's FPCR, holding a record FPCR answers,
    /// and is not entered while it is pending.
    pub asks_live: bool,
    /// Where the block goes round inside itself, if it does.
    pub round: Option<Round>,
    /// What the loop needs to go on from the block as the interpreter would from its last record.
    pub shape: Shape,
    /// Where its entries and its ways out are among its words.
    pub layout: Layout,
}

/// What a run of the emitter along a line came to, before the block's end is written.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Stretch {
    records: u32,
    exit: Option<Exit>,
    declined: Option<(u16, Refused)>,
    shape: Shape,
    /// The address after the last record taken.
    end: u32,
}

/// How a block that goes round is to be ended: its length and its pairs.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Turning {
    records: u32,
    pairs: u32,
}

/// A block as the loop sees it: how far it goes, and what its last record leaves for the fetch
/// after it.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Shape {
    /// The guest bytes its records are: the address after the last is the start plus this.
    pub bytes: u32,
    /// The compares in it that the interpreter answers together with the conditional branch
    /// after them, and counts: the block adds them to the state's count itself.
    pub pairs: u32,
    /// Whether the line goes on past its last record: where the block leaves for the address
    /// after it, that is fallen into and is no arrival.
    pub falls: bool,
    /// The instruction set its records are in.
    pub set: Set,
    /// The set its last record names by what it is, whatever went before: `blx` to an address
    /// names the other one, a Thumb write of the pc Thumb.
    pub names: Option<Set>,
    /// Whether it names it only where its branch is taken: a call to the other instruction
    /// set under a condition, the second of whose two ways out is the call and the first the
    /// address after it, which names nothing.
    pub named_where_taken: bool,
}

impl Shape {
    const NONE: Shape =
        Shape { bytes: 0, pairs: 0, falls: false, set: Set::Arm, names: None, named_where_taken: false };
}

/// An emitter and its buffers, which one block after another is made in.
///
/// `CHECK` is the instantiation the differential's `--mutate` uses: it can be told to commit
/// one [`Mutation`]. In the plain one nothing of that is compiled.
pub struct Emitter<const CHECK: bool = false> {
    /// The body, and at the end the whole block.
    body: Vec<u32>,
    state: State,
    /// How far the image the block is of was moved from where it was built for: added wherever
    /// a record holds an address of the image.
    slide: u32,
    /// The set the block's last record names outright, if it does.
    names: Option<Set>,
    /// What the record being emitted began with.
    began: Began,
    /// What r15 reads as inside the record being emitted.
    pc_read: u32,
    /// The block's guest accesses so far, by their place in `body`.
    accesses: Vec<AccessLine>,
    /// Whether a load is emitted behind a null-page guard: see [`Emitter::guard_null_page`].
    null_page: bool,
    /// The guards so far: where each one's branch is in `body`, to be pointed at its word
    /// behind the return, and what the load it is in front of began with.
    guards: Vec<(usize, Began)>,
    /// The sixty-four bits the block keeps behind its words, while its end is written: where
    /// in `body` the load of each is, into which register, and what they are as made.
    literals: Vec<(usize, X, u64)>,
    /// The branches to the way back to the loop, while the block's end is written: where in
    /// `body` each is, to be pointed at it once it is there.
    to_leave: Vec<usize>,
    /// Whether a block counts its entries by a link, and its turns, a block at a time: for a
    /// JIT that counts what runs. See [`Emitter::count_what_runs`].
    counts: bool,
    /// Where the cell is that names a JIT's table of arrivals, if a way out by a register's
    /// value is to ask it: see [`Emitter::probe_arrivals`].
    probes: Option<u64>,
    mutation: Option<Mutation>,
}

impl Default for Emitter<false> {
    fn default() -> Self {
        Emitter::new()
    }
}

impl Emitter<false> {
    pub const fn new() -> Self {
        Emitter {
            body: Vec::new(),
            state: State::START,
            slide: 0,
            names: None,
            began: Began::NOWHERE,
            pc_read: 0,
            accesses: Vec::new(),
            null_page: false,
            guards: Vec::new(),
            literals: Vec::new(),
            to_leave: Vec::new(),
            counts: false,
            probes: None,
            mutation: None,
        }
    }
}

impl Emitter<true> {
    /// An emitter that commits `mutation`.
    pub const fn mutated_by(mutation: Option<Mutation>) -> Self {
        Emitter {
            body: Vec::new(),
            state: State::START,
            slide: 0,
            names: None,
            began: Began::NOWHERE,
            pc_read: 0,
            accesses: Vec::new(),
            null_page: false,
            guards: Vec::new(),
            literals: Vec::new(),
            to_leave: Vec::new(),
            counts: false,
            probes: None,
            mutation,
        }
    }
}

impl State {
    /// Where a block begins: the guest's flags in the host's NZCV, whoever came to it -- the
    /// loop's entry brings them there, and a block that came by a link left them there.
    const START: State = State {
        flags: Flags::InHost,
        compared: false,
        parked: false,
        asks: false,
        asks_mode: false,
        asks_live: false,
        floats: Floats::EMPTY,
    };
}

impl<const CHECK: bool> Emitter<CHECK> {
    #[inline(always)]
    fn mutated(&self, mutation: Mutation) -> bool {
        CHECK && self.mutation == Some(mutation)
    }

    /// The words of the block [`Emitter::block`] last made.
    pub fn words(&self) -> &[u32] {
        &self.body
    }

    /// The guest accesses among them, in their order, each with what its record began with.
    pub fn accesses(&self) -> &[AccessLine] {
        &self.accesses
    }

    /// Which host register each guest register lives in: where [`AccessLine::written`] says a
    /// register is. The same for every block.
    pub fn homes(&self) -> Homes {
        Homes
    }

    /// Whether the blocks made from here on ask, before a load, if the lowest address it reads
    /// is in the guest's null page, and leave by a fault if it is: the fault a device takes
    /// there, as the interpreter gives it. Off in an emitter as it is made; a JIT's loop has its
    /// emitter as the process's switch is, which is on.
    pub fn guard_null_page(&mut self, on: bool) {
        self.null_page = on;
    }

    /// Whether they do.
    pub fn guards_null_page(&self) -> bool {
        self.null_page
    }

    /// Whether the blocks made from here on count themselves a block at a time, for a JIT that
    /// counts what runs: an entry by a link, and the turns a block took inside itself, each
    /// added to sixty-four bits whose address the block keeps behind its words
    /// ([`Layout::entries`], [`Layout::turns`]), in one step no other thread comes between.
    /// The loop counts the entries it makes itself, and cannot count these: it is not there.
    /// Off in an emitter as it is made.
    pub fn count_what_runs(&mut self, on: bool) {
        self.counts = on;
    }

    /// Whether the blocks made from here on ask a JIT's table of arrivals where they leave by
    /// a register's value, and go on into the block they find there: `cell` is the host's
    /// address of the cell that names the table (`crate::arrivals`), which stays where it is
    /// for as long as the blocks are run. `None`, as in an emitter as it is made, and such a
    /// way out answers the value and nothing else.
    pub fn probe_arrivals(&mut self, cell: Option<u64>) {
        self.probes = cell;
    }

    /// Writes sixty-four bits a block keeps behind its words: for whoever has the block made,
    /// before its words are where they run.
    pub fn keep(&mut self, word: u16, bits: u64) {
        let at = usize::from(word);
        let [b0, b1, b2, b3, b4, b5, b6, b7] = bits.to_le_bytes();
        if let Some([low, high]) = self.body.get_mut(at..at.saturating_add(2)) {
            (*low, *high) = (u32::from_le_bytes([b0, b1, b2, b3]), u32::from_le_bytes([b4, b5, b6, b7]));
        }
    }

    /// Emits as far as it can along `line`: the records of one straight line from `start`, each
    /// the one the record before it falls into, of an image loaded `slide` from where it was
    /// built for. `turns` says whether a block whose last record branches to `start` may go
    /// round inside itself.
    pub fn block(
        &mut self,
        line: impl Iterator<Item = Record> + Clone,
        start: u32,
        slide: u32,
        turns: Turns,
    ) -> Emitted {
        self.slide = slide;
        let made = self.stretch(line, start);
        if made.records == 0 {
            self.body.clear();
            self.accesses.clear();
            self.guards.clear();
            let Stretch { declined, .. } = made;
            return Emitted {
                records: 0,
                loads: 0,
                stores: 0,
                declined,
                asks: false,
                asks_mode: false,
                asks_live: false,
                round: None,
                shape: Shape::NONE,
                layout: Layout::NONE,
            };
        }
        // A block goes round where its last record branches to its first, by an address and
        // in its own instruction set, and whoever has it made says the arrival would be the
        // loop's own. A call to its own start is such a branch: a function that calls itself.
        // Every turn begins with the guest's registers in their homes and the flags in the
        // host's NZCV, as the first does and as every turn ends: the block is made once.
        let exit = made.exit.unwrap_or(Exit::To(made.end));
        let back = match exit {
            Exit::To(to) | Exit::If { taken: to, .. } => to == start,
            Exit::Reg(..) | Exit::RegIf { .. } | Exit::Zero { .. } => false,
        };
        let turning = (back && turns == Turns::Inside && self.names.is_none() && self.body.len() < MAX_TURN_WORDS)
            .then_some(Turning { records: made.records, pairs: made.shape.pairs });
        let Stretch { records, declined, shape, .. } = made;
        let (round, layout) = self.epilogue(exit, &made, start, turning);
        Emitted {
            records,
            loads: LOADS,
            stores: STORES,
            declined,
            asks: self.state.asks,
            asks_mode: self.state.asks_mode,
            asks_live: self.state.asks_live,
            round,
            shape,
            layout,
        }
    }

    /// The body of a block along `line` from `start`: as far as the emitter takes the line.
    fn stretch(&mut self, line: impl Iterator<Item = Record>, start: u32) -> Stretch {
        self.body.clear();
        self.state = State::START;
        self.names = None;
        self.accesses.clear();
        self.guards.clear();

        let max_records = if self.mutated(Mutation::MaxRecords) { MAX_RECORDS.saturating_add(1) } else { MAX_RECORDS };
        let mut line = line.peekable();
        let mut pc = start;
        let mut count = 0u32;
        let mut exit = None;
        let mut declined = None;
        let mut shape = Shape::NONE;
        // Whether the record before was a compare the interpreter answers together with the
        // conditional branch after it, if that is what comes next.
        let mut compared = false;
        while exit.is_none() {
            let Some(&rec) = line.peek() else { break };
            // The second half of such a pair is taken whatever the block's limits say and
            // whether or not anybody has arrived at it: the interpreter runs the two as one
            // step and asks neither question between them, and a block that ended there would
            // end where no slice of the interpreter's can.
            let paired = compared && Predicate::of(&rec) != Predicate::Always && is_branch(&rec);
            let room = count < max_records && self.body.len() < MAX_WORDS;
            if !paired && (!room || unverified(&rec)) {
                break;
            }
            let saved = self.state;
            let (body, accesses) = (self.body.len(), self.accesses.len());
            let guards = self.guards.len();
            self.began = Began {
                bytes: narrow(pc.wrapping_sub(start)),
                written: cache::ALL,
                before: narrowest(count),
                flags: saved.flags,
            };
            let next = pc.wrapping_add(u32::from(rec.size));
            self.pc_read = self.pc_as_read(pc, rec.flags.thumb());
            match self.one(&rec, next) {
                Ok(leaves) => exit = leaves,
                Err(why) => {
                    self.body.truncate(body);
                    self.accesses.truncate(accesses);
                    self.guards.truncate(guards);
                    // Undone by value: the state is the copy taken before the record.
                    self.state = saved;
                    self.names = None;
                    declined = Some((rec.op, why));
                    break;
                }
            }
            if count == 0 {
                shape.set = Set::of(&rec);
            }
            count = count.saturating_add(1);
            shape.pairs = shape.pairs.saturating_add(u32::from(paired));
            compared = Predicate::of(&rec) == Predicate::Always && is_compare(&rec);
            pc = next;
            line.next();
            // A terminator has put its own destination in `exit`, and the address after it is
            // where a block that simply ran out of room continues: writing that over a
            // terminator's turns every unconditional branch into a fall-through.
            if self.mutated(Mutation::FallthroughTerm)
                && let Some(Exit::To(_)) = exit
            {
                exit = Some(Exit::To(pc));
            }
        }
        if count != 0 {
            shape.bytes = pc.wrapping_sub(start);
            shape.falls = line.peek().is_some();
            shape.names = self.names;
            shape.named_where_taken = self.names.is_some() && matches!(exit, Some(Exit::If { .. }));
        }
        Stretch { records: count, exit, declined, shape, end: pc }
    }

    /// A record's constant as an address of the image where it is: the slide added.
    fn slid(&self, address: u32) -> u32 {
        address.wrapping_add(self.slide)
    }

    fn push(&mut self, word: A64) {
        self.body.push(word.encode());
    }

    /// A guest access, and its line: the one word of a block that can fault.
    fn guest(&mut self, access: Access, rt: X, addr: X) {
        let Began { bytes, written, before, flags } = self.began;
        // Its place in the body for now; the epilogue moves it by what goes in front.
        let word = narrow(u32::try_from(self.body.len()).unwrap_or(u32::MAX));
        self.accesses.push(AccessLine { word, bytes, written, before, flags });
        self.push(A64::Guest { access, rt, addr });
    }

    /// The same of a float register. A load's guard is its record's to put in front of its first
    /// access ([`Emitter::null_page_guard`]), as for a core register's.
    fn guest_float(&mut self, load: bool, size: Precision, rt: V, addr: X) {
        let Began { bytes, written, before, flags } = self.began;
        let word = narrow(u32::try_from(self.body.len()).unwrap_or(u32::MAX));
        self.accesses.push(AccessLine { word, bytes, written, before, flags });
        self.push(A64::GuestFloat { load, size, rt, addr });
    }

    /// The guard in front of a load from `addr`, the lowest address it reads, where blocks are
    /// made with one: nothing of the address is left above the null page's twelve bits, and the
    /// load is not made. `S2` is free here -- a load's own destination where it is the pc, the
    /// second word's address of a pair, a table's entry, each made after the guard -- and no flag
    /// is touched, since the guest's may be in the host's. The branch is pointed at its word by
    /// the epilogue, which puts that word behind the return.
    ///
    /// A literal the lowering resolved to an address outside the page has none: what it would
    /// ask is known here.
    fn null_page_guard(&mut self, addr: X, known: Option<u32>) {
        if !self.null_page || known.is_some_and(|address| address >= NULL_PAGE) {
            return;
        }
        self.push(A64::lsr(X::S2, addr, NULL_PAGE.trailing_zeros() as u8));
        self.guards.push((self.body.len(), self.began));
        // Patched once the block's length is known.
        self.push(A64::BranchIfZero { rt: X::S2, words: 0 });
    }

    // ---- the float cache (`crate::floats`)

    /// A register for the record being emitted, holding nothing anybody reads.
    fn fp_fresh(&mut self) -> Result<V, Refused> {
        self.state.floats.hand_out().ok_or(Refused::Pool)
    }

    /// The host register a D register's value is in, its low sixty-four bits: the cache's,
    /// or one it is put in now -- the two singles the cache has put together, or one of them
    /// beside the other loaded from the state, or the state's eight bytes.
    fn fp_d(&mut self, number: u8) -> Result<V, Refused> {
        let number = number & 31;
        if let Some(host) = self.state.floats.d(number) {
            self.state.floats.pin(host);
            return Ok(host);
        }
        let single = |lane: u8| number.wrapping_mul(2).wrapping_add(lane);
        let (low, high) =
            if number < 16 { (self.state.floats.s(single(0)), self.state.floats.s(single(1))) } else { (None, None) };
        // Pinned, so that the register the double is put in is neither of them.
        for single in [low, high].into_iter().flatten() {
            self.state.floats.pin(single);
        }
        let to = self.fp_fresh()?;
        let zip = |rn, rm| A64::Permute { op: Permute::Zip1, lanes: Lanes::S, quad: false, rd: to, rn, rm };
        match (low, high) {
            (Some(low), Some(high)) => self.push(zip(low, high)),
            (Some(low), None) => {
                self.push(A64::LoadFloat { size: Precision::Single, rt: to, offset: s_offset(single(1)) });
                self.push(zip(low, to));
            }
            (None, Some(high)) => {
                self.push(A64::LoadFloat { size: Precision::Single, rt: to, offset: s_offset(single(0)) });
                self.push(zip(to, high));
            }
            (None, None) => self.push(A64::LoadFloat { size: Precision::Double, rt: to, offset: d_offset(number) }),
        }
        self.state.floats.set_d(number, to);
        Ok(to)
    }

    /// The host register a single's value is in, its low thirty-two bits: the cache's, the
    /// lane of its D register's moved down, or the state's four bytes.
    fn fp_s(&mut self, number: u8) -> Result<V, Refused> {
        let number = number & 31;
        if let Some(host) = self.state.floats.s(number) {
            self.state.floats.pin(host);
            return Ok(host);
        }
        if let Some(double) = self.state.floats.d(number >> 1) {
            self.state.floats.pin(double);
            if number & 1 == 0 {
                return Ok(double);
            }
            let to = self.fp_fresh()?;
            self.push(A64::DupLane { lanes: Lanes::S, rd: to, rn: double, index: 1 });
            return Ok(to);
        }
        let to = self.fp_fresh()?;
        self.push(A64::LoadFloat { size: Precision::Single, rt: to, offset: s_offset(number) });
        self.state.floats.set_s(number, to);
        Ok(to)
    }

    /// A single or a double, by the record's precision.
    fn fp_read(&mut self, size: Precision, number: u8) -> Result<V, Refused> {
        match size {
            Precision::Single => self.fp_s(number),
            Precision::Double => self.fp_d(number),
        }
    }

    /// A Q register, by its first D register: the two put together in a register of the
    /// record's, or the state's sixteen bytes where the cache has neither.
    fn fp_q(&mut self, number: u8) -> Result<V, Refused> {
        let (first, second) = (number & 31, number.wrapping_add(1) & 31);
        let cached = |f: &Floats, d: u8| {
            let single = d.wrapping_mul(2);
            f.d(d).is_some() || (d < 16 && (f.s(single).is_some() || f.s(single.wrapping_add(1)).is_some()))
        };
        if !cached(&self.state.floats, first) && !cached(&self.state.floats, second) {
            let to = self.fp_fresh()?;
            self.load_vector(Span::Q, to, first);
            return Ok(to);
        }
        let low = self.fp_d(first)?;
        let high = self.fp_d(second)?;
        let to = self.fp_fresh()?;
        self.push(A64::Permute { op: Permute::Zip1, lanes: Lanes::D, quad: true, rd: to, rn: low, rm: high });
        Ok(to)
    }

    /// A copy of a single's or a double's value in a register of the record's, for a move: from
    /// the cache's register, or loaded from the state straight into the copy where the cache
    /// has none -- a move reads its source once, and the cache gets the copy.
    fn fp_copy(&mut self, size: Precision, number: u8) -> Result<V, Refused> {
        let number = number & 31;
        let cached = match size {
            Precision::Single => self.state.floats.s(number).is_some() || self.state.floats.d(number >> 1).is_some(),
            Precision::Double => {
                let single = number.wrapping_mul(2);
                self.state.floats.d(number).is_some()
                    || (number < 16
                        && (self.state.floats.s(single).is_some()
                            || self.state.floats.s(single.wrapping_add(1)).is_some()))
            }
        };
        if !cached {
            let to = self.fp_fresh()?;
            let offset = match size {
                Precision::Single => s_offset(number),
                Precision::Double => d_offset(number),
            };
            self.push(A64::LoadFloat { size, rt: to, offset });
            return Ok(to);
        }
        let from = self.fp_read(size, number)?;
        let to = self.fp_fresh()?;
        self.push(A64::Vector { op: VectorTwo::Orr, rd: to, rn: from, rm: from });
        Ok(to)
    }

    /// A NEON operand, by its span.
    fn fp_vector(&mut self, span: Span, number: u8) -> Result<V, Refused> {
        match span {
            Span::D => self.fp_d(number),
            Span::Q => self.fp_q(number),
        }
    }

    /// A D register's new value, in the low sixty-four bits of `host`, a register of the
    /// record's that the cache holds nothing in or the D register's own: into the state, and
    /// the cache's from now on.
    fn fp_set_d(&mut self, number: u8, host: V) {
        let number = number & 31;
        self.push(A64::StoreFloat { size: Precision::Double, rt: host, offset: d_offset(number) });
        self.state.floats.set_d(number, host);
    }

    /// A single's new value, in the low thirty-two bits of `host`, a register of the record's
    /// that the cache holds nothing in: into the state, and into its D register's register
    /// where the cache has one -- which then holds the double still -- or the cache's as a
    /// single.
    fn fp_set_s(&mut self, number: u8, host: V) {
        let number = number & 31;
        self.push(A64::StoreFloat { size: Precision::Single, rt: host, offset: s_offset(number) });
        match self.state.floats.d(number >> 1) {
            Some(double) => {
                self.push(A64::InsLane { lanes: Lanes::S, rd: double, index: number & 1, rn: host, from: 0 })
            }
            None => self.state.floats.set_s(number, host),
        }
    }

    /// A single or a double, by the record's precision.
    fn fp_set(&mut self, size: Precision, number: u8, host: V) {
        match size {
            Precision::Single => self.fp_set_s(number, host),
            Precision::Double => self.fp_set_d(number, host),
        }
    }

    /// A Q register's new value, all of `host`: into the state, and its first D register the
    /// cache's from now on. The second is the state's: it is in the high half of the register.
    fn fp_set_q(&mut self, number: u8, host: V) {
        let (first, second) = (number & 31, number.wrapping_add(1) & 31);
        self.store_vector(Span::Q, host, first);
        self.state.floats.drop_d(second);
        self.state.floats.set_d(first, host);
    }

    /// A NEON result, by its span.
    fn fp_set_vector(&mut self, span: Span, number: u8, host: V) {
        match span {
            Span::D => self.fp_set_d(number, host),
            Span::Q => self.fp_set_q(number, host),
        }
    }

    // ---- registers

    /// The host register a guest register's value is in: its home, which every block has it in
    /// from its first word to its last.
    fn read(&mut self, number: u8) -> Result<X, Refused> {
        Homes::of(number)
    }

    /// The host register a guest register's new value goes in: the same.
    fn write(&mut self, number: u8) -> Result<X, Refused> {
        Homes::of(number)
    }

    /// What r15 reads as inside the record at `pc`: `ios32_interpreter`'s `pc_operand`, which
    /// the interpreter writes to r15 before it runs a record. The record's address, even, and
    /// eight more in ARM or four in Thumb.
    fn pc_as_read(&self, pc: u32, thumb: bool) -> u32 {
        let ahead = if thumb && !self.mutated(Mutation::ThumbPc) { 4 } else { 8 };
        (pc & !1).wrapping_add(ahead)
    }

    /// The host register an operand's value is in, where the operand may be the pc: a guest
    /// register's own, or for r15 `scratch`, with what the record reads there put in it.
    fn reads(&mut self, number: u8, scratch: X) -> Result<X, Refused> {
        if number != REG_PC {
            return self.read(number);
        }
        self.mov_imm(scratch, self.pc_read);
        Ok(scratch)
    }

    // ---- constants

    fn mov_imm(&mut self, rd: X, value: u32) {
        let [b0, b1, b2, b3] = value.to_le_bytes();
        let (low, high) = (u16::from_le_bytes([b0, b1]), u16::from_le_bytes([b2, b3]));
        match (low, high) {
            (low, 0) => self.push(A64::MovZ { rd, imm16: low, half: Half::Low }),
            (0, high) => self.push(A64::MovZ { rd, imm16: high, half: Half::High }),
            (low, high) => {
                self.push(A64::MovZ { rd, imm16: low, half: Half::Low });
                self.push(A64::MovK { rd, imm16: high, half: Half::High });
            }
        }
    }

    /// `rd = rn + delta`.
    fn add_const(&mut self, rd: X, rn: X, delta: i64) {
        let op = if delta < 0 && !self.mutated(Mutation::AddconstSign) { Sum::Sub } else { Sum::Add };
        let flags = SetFlags::No;
        match delta.unsigned_abs() {
            0 => {
                if rd != rn {
                    self.push(A64::mov(rd, rn));
                }
            }
            by @ 1..=0xFFF => self.push(A64::SumImm { op, flags, rd, rn, imm12: low12(by), lsl12: false }),
            by @ 0x1000..=0xFF_FFFF if by & 0xFFF == 0 => {
                self.push(A64::SumImm { op, flags, rd, rn, imm12: low12(by >> 12), lsl12: true });
            }
            by => {
                self.mov_imm(X::S2, low32(by));
                self.push(A64::SumReg { op, flags, rd, rn, rm: X::S2, shift: Shifted::NONE });
            }
        }
    }

    // ---- flags

    fn flags_to_host(&mut self) {
        if self.state.flags == Flags::InHost {
            return;
        }
        self.push(A64::LoadFlags { rt: X::S0 });
        self.gather_flags();
        self.state.flags = Flags::InHost;
    }

    /// The host's NZCV from four flag bytes in `S0`, N lowest: the guest's own, or FPSCR's.
    fn gather_flags(&mut self) {
        for word in gathered() {
            self.push(word);
        }
    }

    fn cset(&self, rd: X, cond: Cond) -> A64 {
        A64::Cset { rd, cond: if self.mutated(Mutation::CsetInvert) { cond.inverted() } else { cond } }
    }

    /// N and Z from a value, leaving C and V exactly as they were. ARM32's logical operations
    /// take C from the barrel shifter and never touch V, where arm64's ANDS clears both.
    fn set_nz_only(&mut self, value: X) {
        match self.state.flags {
            Flags::InHost if self.mutated(Mutation::NzOnly) => self.push(A64::Tst { rn: value, rm: value }),
            Flags::InHost => {
                // Compute N and Z the host's way, then put the guest's C and V back over the two
                // the host just cleared.
                self.push(A64::MrsNzcv { rt: X::S0 });
                self.push(A64::Tst { rn: value, rm: value });
                self.push(A64::MrsNzcv { rt: X::S1 });
                self.push(A64::lsr(X::S1, X::S1, 30));
                self.push(A64::bfi(X::S0, X::S1, 30, 2));
                self.push(A64::MsrNzcv { rt: X::S0 });
            }
            Flags::InState => {
                // C and V need no rescuing: write the two bytes that change and touch nothing
                // else. CLZ gives the zero test without going near NZCV.
                self.push(A64::lsr(X::S0, value, 31));
                self.push(A64::StoreFlag { rt: X::S0, flag: Flag::N });
                self.push(A64::Unary { op: Unary::Clz, rd: X::S0, rn: value });
                self.push(A64::lsr(X::S0, X::S0, 5));
                self.push(A64::StoreFlag { rt: X::S0, flag: Flag::Z });
            }
        }
    }

    /// N and Z from a value, C as `carry` says, and V as it was: ARM32's logical operations and
    /// shifts with the flags, whose C is the shifter's.
    fn set_nz_carry(&mut self, value: X, carry: Carry) {
        // A register that holds one, for a carry that is one.
        let one = |me: &mut Self, rd: X| me.push(A64::MovZ { rd, imm16: 1, half: Half::Low });
        match (self.state.flags, carry) {
            (_, Carry::Kept) => self.set_nz_only(value),
            (Flags::InHost, _) if self.mutated(Mutation::NzOnly) => self.push(A64::Tst { rn: value, rm: value }),
            (Flags::InHost, _) => {
                // As set_nz_only, and C put in where the guest's was before the host's goes back.
                self.push(A64::MrsNzcv { rt: X::S0 });
                self.push(A64::Tst { rn: value, rm: value });
                self.push(A64::MrsNzcv { rt: X::S1 });
                self.push(A64::lsr(X::S1, X::S1, 30));
                self.push(A64::bfi(X::S0, X::S1, 30, 2));
                let bit = match carry {
                    Carry::In(bit) => bit,
                    Carry::Is(false) | Carry::Kept => X::ZR,
                    Carry::Is(true) => {
                        one(self, X::S1);
                        X::S1
                    }
                };
                self.push(A64::bfi(X::S0, bit, 29, 1));
                self.push(A64::MsrNzcv { rt: X::S0 });
            }
            (Flags::InState, _) => {
                self.set_nz_only(value);
                let bit = match carry {
                    Carry::In(bit) => bit,
                    Carry::Is(false) | Carry::Kept => X::ZR,
                    Carry::Is(true) => {
                        one(self, X::S0);
                        X::S0
                    }
                };
                self.push(A64::StoreFlag { rt: bit, flag: Flag::C });
            }
        }
    }

    // ---- operand two

    /// Operand two in a host register, with a shift left for the consumer's own shift field
    /// where the consumer has one. `scratch` is used only if the value has to be computed.
    fn operand2(&mut self, rec: &Record, scratch: X) -> Result<Operand, Refused> {
        if !rec.flags.reg_operand() {
            self.mov_imm(scratch, rec.imm);
            // The carry a rotated constant leaves is the interpreter's to set, like a shifted
            // register's.
            let carry_changes = !self.mutated(Mutation::RotatedImm) && constant_leaves_a_carry(rec);
            return Ok(Operand { reg: scratch, shift: Shifted::NONE, carry_changes });
        }
        let rm = self.reads(rec.rm, scratch)?;
        let plain = Operand { reg: rm, shift: Shifted::NONE, carry_changes: false };
        let folded = |kind, amount| Operand { reg: rm, shift: Shifted { kind, amount }, carry_changes: true };
        match RegShift::of(rec) {
            RegShift::None | RegShift::Lsl(0) | RegShift::Ror(0) => Ok(plain),
            // By a register the value is worked out here, in `scratch`, through the third
            // scratch register, and nothing is left for the consumer to fold. Its carry is the
            // shifter's wherever the amount is not nought, which no block knows when it is made.
            RegShift::ByRegister(kind) => {
                let rs = self.read(rec.rs)?;
                self.shift_by_register(kind, scratch, rm, rs, X::S2);
                Ok(Operand { reg: scratch, shift: Shifted::NONE, carry_changes: true })
            }
            RegShift::Other => Err(Refused::Shift),
            RegShift::Lsr(0) if self.mutated(Mutation::LsrZero) => Ok(folded(Shift::Lsr, 0)),
            RegShift::Asr(0) if self.mutated(Mutation::AsrZero) => Ok(folded(Shift::Asr, 0)),
            // The encoding spells a shift right of thirty-two as nought: every bit is the sign's,
            // or none is left.
            RegShift::Lsr(0) => {
                self.push(A64::mov(scratch, X::ZR));
                Ok(Operand { reg: scratch, shift: Shifted::NONE, carry_changes: true })
            }
            RegShift::Asr(0) => {
                self.push(A64::asr(scratch, rm, 31));
                Ok(Operand { reg: scratch, shift: Shifted::NONE, carry_changes: true })
            }
            RegShift::Lsl(by @ 1..=31) => Ok(folded(Shift::Lsl, by)),
            RegShift::Lsr(by @ 1..=31) => Ok(folded(Shift::Lsr, by)),
            RegShift::Asr(by @ 1..=31) => Ok(folded(Shift::Asr, by)),
            // Thirty-two and past it, which Thumb-2's encoding spells as a record holds it and ARM's
            // as nought: nothing of the word is left, or its sign in every bit.
            RegShift::Lsl(_) | RegShift::Lsr(_) => {
                self.push(A64::mov(scratch, X::ZR));
                Ok(Operand { reg: scratch, shift: Shifted::NONE, carry_changes: true })
            }
            RegShift::Asr(_) => {
                self.push(A64::asr(scratch, rm, 31));
                Ok(Operand { reg: scratch, shift: Shifted::NONE, carry_changes: true })
            }
            RegShift::Ror(by) => Ok(folded(Shift::Ror, by & 31)),
        }
    }

    /// Whether operand two leaves a carry a logical operation or a test with the flags takes: a
    /// rotated constant, a shifted register. The mistake that forgets a rotated constant's
    /// says it does not.
    fn leaves_a_carry(&self, rec: &Record) -> bool {
        if !rec.flags.reg_operand() {
            return !self.mutated(Mutation::RotatedImm) && constant_leaves_a_carry(rec);
        }
        match RegShift::of(rec) {
            RegShift::None | RegShift::Lsl(0) | RegShift::Ror(0) => false,
            RegShift::ByRegister(_)
            | RegShift::Lsl(_)
            | RegShift::Lsr(_)
            | RegShift::Asr(_)
            | RegShift::Ror(_)
            | RegShift::Other => true,
        }
    }

    /// Operand two as [`Emitter::operand2`] makes it, and the carry its shifter leaves
    /// (`ios32_interpreter`'s `operand2`): a rotated constant's bit 31; the last bit a shift by a
    /// constant shifts out, of the register as it is; and of a shift by a register the same,
    /// with the value made through the second scratch register, since the carry is in the
    /// third. Either is worked out before anything is written.
    ///
    /// The mistake is C left as it was where the register was shifted.
    fn operand2_and_carry(&mut self, rec: &Record, scratch: X) -> Result<(Operand, Carry), Refused> {
        if !rec.flags.reg_operand() {
            let constant = (rec.imm >> 31) != 0;
            let operand = self.operand2(rec, scratch)?;
            return Ok((operand, if operand.carry_changes { Carry::Is(constant) } else { Carry::Kept }));
        }
        let forgets = self.mutated(Mutation::LogicCarry);
        let (kind, amount) = match RegShift::of(rec) {
            RegShift::ByRegister(kind) => {
                // The value and the amount are the pool's registers: the pc is neither here.
                if rec.rm == REG_PC || rec.rs == REG_PC {
                    return Err(Refused::Pc);
                }
                let rm = self.read(rec.rm)?;
                let rs = self.read(rec.rs)?;
                let carry = if forgets { Carry::Kept } else { self.carry_by_register(kind, rm, rs) };
                self.shift_by_register(kind, scratch, rm, rs, X::S1);
                return Ok((Operand { reg: scratch, shift: Shifted::NONE, carry_changes: true }, carry));
            }
            RegShift::None | RegShift::Other => return Ok((self.operand2(rec, scratch)?, Carry::Kept)),
            RegShift::Lsl(by) => (Shift::Lsl, by),
            RegShift::Lsr(by) => (Shift::Lsr, by),
            RegShift::Asr(by) => (Shift::Asr, by),
            RegShift::Ror(by) => (Shift::Ror, by),
        };
        let carry = if forgets {
            Carry::Kept
        } else {
            let rm = self.reads(rec.rm, scratch)?;
            self.shifted_out(kind, amount, rm)
        };
        Ok((self.operand2(rec, scratch)?, carry))
    }

    /// A rotated constant's carry, for a move of it with the flags: its bit 31, or C as it was
    /// where it is no rotation.
    fn constant_carry(&self, rec: &Record) -> Carry {
        if self.leaves_a_carry(rec) { Carry::Is((rec.imm >> 31) != 0) } else { Carry::Kept }
    }

    /// The same, flattened: a plain register, the shift computed where it could not be folded.
    fn operand2_flat(&mut self, rec: &Record, scratch: X) -> Result<X, Refused> {
        let Operand { reg, shift, .. } = self.operand2(rec, scratch)?;
        if shift == Shifted::NONE {
            return Ok(reg);
        }
        self.push(match shift.kind {
            Shift::Lsl => A64::lsl(scratch, reg, shift.amount),
            Shift::Lsr => A64::lsr(scratch, reg, shift.amount),
            Shift::Asr => A64::asr(scratch, reg, shift.amount),
            Shift::Ror => A64::ror(scratch, reg, shift.amount),
        });
        Ok(scratch)
    }

    /// `rd = rm` shifted by the low byte of `rs`, as the guest shifts by a register
    /// (`ios32_interpreter`'s `Shift::apply`): by nought the value itself; by thirty-two or more
    /// nought, or of an arithmetic shift the sign in every bit; and a rotation by the amount's
    /// low five bits, which is the host's own `rorv` whatever is above them.
    ///
    /// The host's variable shifts take their amount by thirty-two. So a logical shift is the
    /// host's, and then nothing of it is kept where the amount less thirty-two is not negative;
    /// and an arithmetic one is the host's, and then one more by thirty-one where it is not.
    /// No flag is asked or touched: the guest's may be in the host's. `rd` may be `rm` or `rs`;
    /// `spare` is none of the three.
    ///
    /// The mistake is the host's shift left as it is: by thirty-two the value back.
    fn shift_by_register(&mut self, kind: Shift, rd: X, rm: X, rs: X, spare: X) {
        let sign = Shifted { kind: Shift::Asr, amount: 31 };
        let less_32 = A64::SumImm { op: Sum::Sub, flags: SetFlags::No, rd: spare, rn: spare, imm12: 32, lsl12: false };
        match kind {
            Shift::Ror => self.push(A64::ShiftBy { kind, rd, rn: rm, rm: rs }),
            Shift::Lsl | Shift::Lsr | Shift::Asr if self.mutated(Mutation::ShiftWraps) => {
                self.push(A64::ShiftBy { kind, rd, rn: rm, rm: rs });
            }
            Shift::Lsl | Shift::Lsr => {
                self.push(A64::extend(Field::Unsigned, spare, rs, 8));
                self.push(A64::ShiftBy { kind, rd, rn: rm, rm: spare });
                self.push(less_32);
                // All ones where the amount was under thirty-two, and nought where it was not.
                self.push(A64::Logical { op: Logic::And, invert: Invert::No, rd, rn: rd, rm: spare, shift: sign });
            }
            Shift::Asr => {
                self.push(A64::extend(Field::Unsigned, spare, rs, 8));
                self.push(A64::ShiftBy { kind, rd, rn: rm, rm: spare });
                self.push(less_32);
                // Nought where the amount was under thirty-two, and all ones -- thirty-one, to the
                // host's shift -- where it was not.
                self.push(A64::Logical {
                    op: Logic::Orr,
                    invert: Invert::Yes,
                    rd: spare,
                    rn: X::ZR,
                    rm: spare,
                    shift: sign,
                });
                self.push(A64::ShiftBy { kind, rd, rn: rd, rm: spare });
            }
        }
    }

    /// C as it is, nought or one, into `rd`: what a shift by a register of nought leaves. The
    /// host's NZCV is not touched.
    fn carry_as_it_is(&mut self, rd: X) {
        match self.state.flags {
            Flags::InHost => {
                let set = self.cset(rd, Cond::Cs);
                self.push(set);
            }
            Flags::InState => self.push(A64::LoadFlag { rt: rd, flag: Flag::C }),
        }
    }

    /// The carry a shift by a constant leaves, worked out of `rm` before anything is written: the
    /// last bit shifted out, into the third scratch register.
    ///
    /// The mistake is C left as it was.
    fn carry_by_constant(&mut self, kind: Shift, amount: u8, rm: X) -> Carry {
        if self.mutated(Mutation::ShiftCarry) {
            return Carry::Kept;
        }
        self.shifted_out(kind, amount, rm)
    }

    /// The last bit a shift by a constant shifts out of `rm`, into the third scratch register;
    /// or what C is where no bit is.
    fn shifted_out(&mut self, kind: Shift, amount: u8, rm: X) -> Carry {
        match ShiftedOut::of(kind, amount) {
            ShiftedOut::Nothing => Carry::Kept,
            ShiftedOut::Nought => Carry::Is(false),
            ShiftedOut::Bit(bit) => {
                self.push(A64::Bitfield { kind: Field::Unsigned, rd: X::S2, rn: rm, immr: bit, imms: bit });
                Carry::In(X::S2)
            }
        }
    }

    /// The carry a shift by the low byte of `rs` leaves (`ios32_interpreter`'s `Shift::apply`, and
    /// by nought C as it was), worked out of `rm` and `rs` before anything is written, into the
    /// third scratch register, through the other two. No flag is asked or touched.
    ///
    /// The three that are no rotation shift a value of sixty-four bits that is the word with C
    /// beside it -- above it to shift left, below it to shift right, and of an arithmetic shift
    /// the sign above -- so that by nought the bit read is C, by one to thirty-two the last bit
    /// of the word shifted out, and past that nought or the sign. The host's shift takes six bits
    /// of the amount: an amount of sixty-four or more leaves nought where nought is the answer,
    /// and is sixty-three where the sign is. A rotation's carry is the top bit of the word
    /// rotated, but by nought.
    fn carry_by_register(&mut self, kind: Shift, rm: X, rs: X) -> Carry {
        let (a, c, out) = (X::S0, X::S1, X::S2);
        let sign = Shifted { kind: Shift::Asr, amount: 31 };
        let bit_0 = |rd, rn| A64::Bitfield { kind: Field::Unsigned, rd, rn, immr: 0, imms: 0 };
        let less = |r, imm12| A64::SumImm { op: Sum::Sub, flags: SetFlags::No, rd: r, rn: r, imm12, lsl12: false };
        // Nought where the amount is sixty-four or more, and what it was elsewhere.
        let under_64 = |me: &mut Self| {
            me.push(less(a, 64));
            me.push(A64::Logical { op: Logic::And, invert: Invert::No, rd: out, rn: out, rm: a, shift: sign });
        };
        self.carry_as_it_is(c);
        self.push(A64::extend(Field::Unsigned, a, rs, 8));
        match kind {
            Shift::Lsl => {
                self.push(A64::JoinHalves { rd: c, low: rm, high: c });
                self.push(A64::ShiftBy64 { kind, rd: c, rn: c, rm: a });
                self.push(A64::Bitfield64 { kind: Field::Unsigned, rd: out, rn: c, immr: 32, imms: 32 });
                under_64(self);
            }
            Shift::Lsr => {
                self.push(A64::Orr64 { rd: c, rn: c, rm, by: 1 });
                self.push(A64::ShiftBy64 { kind, rd: c, rn: c, rm: a });
                self.push(bit_0(out, c));
                under_64(self);
            }
            Shift::Asr => {
                // The word with its sign above it, a place up.
                self.push(A64::Bitfield64 { kind: Field::Signed, rd: out, rn: rm, immr: 63, imms: 31 });
                self.push(A64::Orr64 { rd: c, rn: c, rm: out, by: 0 });
                // Sixty-three where the amount is sixty-four or more.
                self.push(A64::SumImm { op: Sum::Sub, flags: SetFlags::No, rd: out, rn: a, imm12: 64, lsl12: false });
                self.push(A64::Logical {
                    op: Logic::Orr,
                    invert: Invert::Yes,
                    rd: out,
                    rn: X::ZR,
                    rm: out,
                    shift: sign,
                });
                self.push(A64::Logical {
                    op: Logic::Orr,
                    invert: Invert::No,
                    rd: a,
                    rn: a,
                    rm: out,
                    shift: Shifted { kind: Shift::Lsr, amount: 26 },
                });
                self.push(A64::ShiftBy64 { kind, rd: c, rn: c, rm: a });
                self.push(bit_0(out, c));
            }
            Shift::Ror => {
                self.push(A64::ShiftBy { kind, rd: out, rn: rm, rm: rs });
                self.push(A64::lsr(out, out, 31));
                // By nought, C as it was: the amount less one is negative there alone.
                self.push(less(a, 1));
                self.push(A64::Logical { op: Logic::And, invert: Invert::Yes, rd: out, rn: out, rm: a, shift: sign });
                self.push(A64::Logical { op: Logic::And, invert: Invert::No, rd: c, rn: c, rm: a, shift: sign });
                self.push(A64::Logical {
                    op: Logic::Orr,
                    invert: Invert::No,
                    rd: out,
                    rn: out,
                    rm: c,
                    shift: Shifted::NONE,
                });
            }
        }
        Carry::In(out)
    }

    /// What the block asks of FPSCR before its first word, from bit 16, and what the answer is
    /// to be less: which bits, and their value where they are not all to be nought. No bits
    /// where it asks nothing.
    fn question(&self) -> (u16, u16) {
        let mut mask = 0;
        let mut standard = 0;
        if self.state.asks {
            mask |= LENGTH_AND_STRIDE;
        }
        if self.state.asks_mode {
            mask |= LENGTH_STRIDE_AND_MODE;
            standard = STANDARD_MODE;
        }
        if self.state.asks_live {
            mask |= MODE_PENDING;
        }
        (mask, standard)
    }

    // ---- one record

    /// One record's words, and how the block leaves if this record ends it.
    fn one(&mut self, rec: &Record, next: u32) -> Result<Option<Exit>, Refused> {
        let form = form(rec.opcode().ok_or(Refused::NotAnOpcode)?);
        if let Form::Interpreter(_) = form {
            return Err(Refused::NotMine);
        }
        self.state.floats.begin();
        // What a compare of floating point left in the host's NZCV is there for the record
        // after it and no further.
        let compared = core::mem::take(&mut self.state.compared);
        if form.steps_under_a_length() {
            self.state.asks = true;
        }
        if under_the_standard_value(form, rec) && fp_mode::on() && fp_mode::mutation() != fp_mode::Mutation::Question {
            self.state.asks_mode = true;
        }
        if answers_under_fpcr(form, rec) && fp_mode::on() && fp_mode::mutation() != fp_mode::Mutation::Enter {
            self.state.asks_live = true;
        }
        // Predication is a skip over the instruction's body. IT blocks are already flattened by
        // the lowering, so every conditional instruction carries its own condition and there is
        // no state to track across them. A branch carries its condition out of the block.
        let predicate = Predicate::of(rec);
        // Where a compare of floating point parked the guest's flags to leave FPSCR's in the
        // host's NZCV, they are put back before anything else -- unless this is the `vmrs`
        // that makes FPSCR's the guest's, which then has nothing to do.
        let takes_them = compared && form == Form::FloatFlags && predicate == Predicate::Always;
        if core::mem::take(&mut self.state.parked) && !takes_them {
            self.push(A64::MsrNzcv { rt: X::S2 });
        }
        let compared = takes_them;
        let skip = match predicate {
            Predicate::If(cond) if !form.carries_its_condition() => {
                self.flags_to_host();
                let at = self.body.len();
                // Patched once the body's length is known.
                self.push(A64::BranchIf { cond: cond.inverted(), words: 0 });
                Some((at, cond))
            }
            Predicate::If(_) | Predicate::Always => None,
        };

        let leaves = self.body_of(form, rec, predicate, next, compared)?;
        // A record that wrote float registers the cache is not told of leaves it knowing
        // nothing; the state has what they are.
        if form.floats() == FloatUse::Behind && !self.mutated(Mutation::FloatBehind) {
            self.state.floats.clear();
        }

        let Some((at, cond)) = skip else { return Ok(leaves) };
        // And so does one under a condition: where the skip was taken, what the record would
        // have put in a register is not there, and what it wrote the state does not have.
        if form.floats() != FloatUse::None && !self.mutated(Mutation::FloatSkipped) {
            self.state.floats.clear();
        }
        // A compare under a condition puts the guest's flags back inside the skip, where it
        // parked them: where the skip was taken nothing was parked, and the host's NZCV is the
        // guest's still.
        if core::mem::take(&mut self.state.parked) {
            self.push(A64::MsrNzcv { rt: X::S2 });
            self.state.compared = false;
        }
        let words = u32::try_from(self.body.len().saturating_sub(at)).unwrap_or(u32::MAX);
        if let Some(branch) = self.body.get_mut(at) {
            *branch = A64::BranchIf { cond: cond.inverted(), words }.encode();
        }
        // An instruction that computes a new pc only computes it when it executes. `popne {r7,
        // pc}` that does not fire is a fall-through, and handing the epilogue the register the
        // skipped load never wrote branches to whatever the stack happened to hold.
        match leaves {
            None => Ok(None),
            Some(exit) if self.mutated(Mutation::SkippedPc) => Ok(Some(exit)),
            Some(Exit::Reg(reg, Interwork::ByValue)) => Ok(Some(Exit::RegIf { cond, reg, otherwise: next })),
            Some(
                Exit::Reg(_, Interwork::No) | Exit::To(_) | Exit::If { .. } | Exit::RegIf { .. } | Exit::Zero { .. },
            ) => Err(Refused::PredicatedExit),
        }
    }

    fn body_of(
        &mut self,
        form: Form,
        rec: &Record,
        predicate: Predicate,
        next: u32,
        compared: bool,
    ) -> Result<Option<Exit>, Refused> {
        let sets_flags = rec.flags.sets_flags();
        match form {
            Form::Interpreter(_) => return Err(Refused::NotMine),
            Form::Nothing => {}
            // Every guest load and store in front of it, in this block or in any before it, is
            // seen by the guest's other threads before any after it: they run their blocks at once
            // (`Form::Fence`). Nothing in a block moves a guest access across another -- each is
            // the one word of its record, emitted in the records' order, and no record's value is
            // taken from another's access -- so the word stands where the guest's barrier did.
            Form::Fence => {
                if !self.mutated(Mutation::BarrierDropped) {
                    self.push(A64::DmbIsh);
                }
            }
            // The reservation is the state's byte, where the interpreter's LDREX and STREX keep it.
            Form::ClearExclusive => self.push(A64::StoreByte { rt: X::ZR, offset: EXCL_VALID_OFFSET }),

            Form::Move { invert } if rec.rd == REG_PC => {
                // `mov pc, lr` is a return. Predicated, it would need the operand computed inside
                // the skip and the destination chosen outside it: two conditions for one
                // instruction.
                if predicate != Predicate::Always {
                    return Err(Refused::PredicatedPcWrite);
                }
                let (moved, slide) = self.moved(rec, invert);
                let mut value = self.operand2_flat(&moved, X::S0)?;
                if invert {
                    self.push(A64::Logical {
                        op: Logic::Orr,
                        invert: Invert::Yes,
                        rd: X::S0,
                        rn: X::ZR,
                        rm: value,
                        shift: Shifted::NONE,
                    });
                    value = X::S0;
                }
                if let Some(slide) = slide {
                    self.add_const(X::S0, value, slide);
                    value = X::S0;
                }
                return Ok(Some(self.leaves_by(rec, value)));
            }
            Form::Move { invert } if sets_flags && !rec.flags.reg_operand() => {
                // A rotated constant's carry is its bit 31, known now.
                let carry = self.constant_carry(rec);
                let rd = self.write(rec.rd)?;
                let (moved, slide) = self.moved(rec, invert);
                let value = if invert { !moved.imm } else { moved.imm };
                self.mov_imm(rd, if slide.is_some() { self.slid(value) } else { value });
                self.set_nz_carry(rd, carry);
            }
            Form::Move { invert } => {
                let (moved, slide) = self.moved(rec, invert);
                // With the flags, operand two's carry is the shifter's.
                let (operand, carry) = if sets_flags && self.leaves_a_carry(&moved) {
                    self.operand2_and_carry(&moved, X::S0)?
                } else {
                    (self.operand2(&moved, X::S0)?, Carry::Kept)
                };
                // The slide is added through the third scratch register, where the carry is.
                if slide.is_some() && carry != Carry::Kept {
                    return Err(Refused::Pc);
                }
                let rd = self.write(rec.rd)?;
                let invert = if invert { Invert::Yes } else { Invert::No };
                self.push(A64::Logical {
                    op: Logic::Orr,
                    invert,
                    rd,
                    rn: X::ZR,
                    rm: operand.reg,
                    shift: operand.shift,
                });
                if let Some(slide) = slide {
                    self.add_const(rd, rd, slide);
                }
                if sets_flags {
                    self.set_nz_carry(rd, carry);
                }
            }
            Form::MoveWide => {
                let rd = self.write(rec.rd)?;
                self.push(A64::MovZ { rd, imm16: low16(rec.imm), half: Half::Low });
            }
            Form::MoveTop => {
                // The low half is kept, so the register is read and then written.
                self.read(rec.rd)?;
                let rd = self.write(rec.rd)?;
                self.push(A64::MovK { rd, imm16: low16(rec.imm), half: Half::High });
            }

            Form::Logic { op, invert } => {
                let to_pc = rec.rd == REG_PC;
                if to_pc {
                    self.computes_the_pc(rec, predicate)?;
                }
                let invert = if invert { Invert::Yes } else { Invert::No };
                // With the flags, C is the shifter's: operand two and its carry first, rn after,
                // which may be the pc in the second scratch register by then.
                if sets_flags && self.leaves_a_carry(rec) {
                    let (operand, carry) = self.operand2_and_carry(rec, X::S0)?;
                    let rn = self.reads(rec.rn, X::S1)?;
                    let rd = self.write(rec.rd)?;
                    self.push(A64::Logical { op, invert, rd, rn, rm: operand.reg, shift: operand.shift });
                    self.set_nz_carry(rd, carry);
                    return Ok(None);
                }
                let rn = self.reads(rec.rn, X::S1)?;
                let operand = self.operand2(rec, X::S0)?;
                let rd = if to_pc { X::S0 } else { self.write(rec.rd)? };
                self.push(A64::Logical { op, invert, rd, rn, rm: operand.reg, shift: operand.shift });
                if to_pc {
                    return Ok(Some(self.leaves_by(rec, rd)));
                }
                if sets_flags {
                    self.set_nz_only(rd);
                }
            }
            Form::Test { op } => {
                // C is the shifter's: as a logical operation's, and the result in the second
                // scratch register, the third being the carry's.
                if self.leaves_a_carry(rec) {
                    let (operand, carry) = self.operand2_and_carry(rec, X::S0)?;
                    let rn = self.reads(rec.rn, X::S1)?;
                    let (rd, rm, shift) = (X::S1, operand.reg, operand.shift);
                    self.push(A64::Logical { op, invert: Invert::No, rd, rn, rm, shift });
                    self.set_nz_carry(X::S1, carry);
                    return Ok(None);
                }
                let rn = self.reads(rec.rn, X::S1)?;
                let operand = self.operand2(rec, X::S0)?;
                self.push(A64::Logical {
                    op,
                    invert: Invert::No,
                    rd: X::S2,
                    rn,
                    rm: operand.reg,
                    shift: operand.shift,
                });
                self.set_nz_only(X::S2);
            }

            Form::Arith(arith) => {
                if let Some(exit) = self.arith(arith, rec, predicate)? {
                    return Ok(Some(exit));
                }
            }

            Form::Shift(kind) => {
                // With the flags, C is the shifter's -- the one thing about ARM32's flags that does
                // not map onto the host -- and is worked out first, of the operands as they are.
                if rec.flags.shift_by_reg() {
                    // Both operands are read before the destination is written, which may be
                    // either of them: `lsl r0, r1, r0`.
                    let rm = self.read(rec.rm)?;
                    let rs = self.read(rec.rs)?;
                    let carry = if sets_flags && !self.mutated(Mutation::ShiftCarry) {
                        self.carry_by_register(kind, rm, rs)
                    } else {
                        Carry::Kept
                    };
                    let rd = self.write(rec.rd)?;
                    self.shift_by_register(kind, rd, rm, rs, X::S0);
                    if sets_flags {
                        self.set_nz_carry(rd, carry);
                    }
                    return Ok(None);
                }
                let rm = self.reads(rec.rm, X::S0)?;
                let carry = if sets_flags { self.carry_by_constant(kind, rec.shift_amt, rm) } else { Carry::Kept };
                let rd = self.write(rec.rd)?;
                self.push(match (kind, rec.shift_amt) {
                    (Shift::Lsl, 0) => A64::mov(rd, rm),
                    (Shift::Lsl, by @ 1..=31) => A64::lsl(rd, rm, by),
                    (Shift::Lsl, _) => A64::mov(rd, X::ZR),
                    // Nought encodes thirty-two.
                    (Shift::Lsr, by @ 1..=31) => A64::lsr(rd, rm, by),
                    (Shift::Lsr, _) => A64::mov(rd, X::ZR),
                    (Shift::Asr, by @ 1..=31) => A64::asr(rd, rm, by),
                    (Shift::Asr, _) => A64::asr(rd, rm, 31),
                    (Shift::Ror, by) if by & 31 == 0 => A64::mov(rd, rm),
                    (Shift::Ror, by) => A64::ror(rd, rm, by & 31),
                });
                if sets_flags {
                    self.set_nz_carry(rd, carry);
                }
            }

            Form::Multiply(kind) => {
                let rn = self.read(rec.rn)?;
                let rm = self.read(rec.rm)?;
                let (op, ra) = match kind {
                    Multiply::Mul => (Sum::Add, X::ZR),
                    Multiply::Mla => (Sum::Add, self.read(rec.rs)?),
                    Multiply::Mls => (Sum::Sub, self.read(rec.rs)?),
                };
                let rd = self.write(rec.rd)?;
                self.push(A64::MulAdd { op, rd, rn, rm, ra });
                if sets_flags && kind != Multiply::Mls {
                    self.set_nz_only(rd);
                }
            }
            Form::Divide { signed } => {
                // arm64 agrees with ARM32 on both the awkward cases: division by zero yields zero
                // and the most negative over minus one wraps and does not trap.
                let rn = self.read(rec.rn)?;
                let rm = self.read(rec.rm)?;
                let rd = self.write(rec.rd)?;
                self.push(A64::Div { signed, rd, rn, rm });
            }

            Form::Extend { signed, width, accumulate } => {
                let rm = self.read(rec.rm)?;
                let rn = if accumulate { Some(self.read(rec.rn)?) } else { None };
                let source = match extension_rotation(rec) {
                    None => rm,
                    Some(by) => {
                        self.push(A64::ror(X::S0, rm, by));
                        X::S0
                    }
                };
                let rd = self.write(rec.rd)?;
                let kind = if signed { Field::Signed } else { Field::Unsigned };
                let bits = match width {
                    Width::Byte => 8,
                    Width::Half => 16,
                };
                match rn {
                    None => self.push(A64::extend(kind, rd, source, bits)),
                    Some(rn) => {
                        self.push(A64::extend(kind, X::S0, source, bits));
                        self.push(A64::SumReg {
                            op: Sum::Add,
                            flags: SetFlags::No,
                            rd,
                            rn,
                            rm: X::S0,
                            shift: Shifted::NONE,
                        });
                    }
                }
            }
            Form::Unary(op) => {
                let rn = self.read(rec.rm)?;
                let rd = self.write(rec.rd)?;
                self.push(A64::Unary { op, rd, rn });
            }

            Form::Memory(access) => return self.memory(access, rec),
            Form::Pair { load } => self.pair(load, rec)?,
            Form::Long { signed, accumulate } => self.long(signed, accumulate, rec)?,
            Form::Table { half } => return self.table(half, rec),
            Form::Multi { load } => return self.multi(load, rec),

            Form::Branch => {
                let taken = self.slid(rec.imm) & !1;
                return Ok(Some(match predicate {
                    Predicate::If(_) if self.mutated(Mutation::CondBranchDropped) => Exit::To(next),
                    Predicate::If(cond) => Exit::If { cond, taken, otherwise: next },
                    Predicate::Always => Exit::To(taken),
                }));
            }
            Form::Call { exchange } => {
                let taken = self.slid(rec.imm) & !1;
                // One that goes to the other instruction set names that set: where it is under a
                // condition, by the way out it takes when it is made and by no other
                // ([`Shape::named_where_taken`]).
                if exchange {
                    self.names = Some(Set::of(rec).other());
                }
                let Predicate::If(cond) = predicate else {
                    let lr = self.write(Guest::LR.number())?;
                    self.mov_imm(lr, self.return_address(rec, next));
                    return Ok(Some(Exit::To(taken)));
                };
                // Under a condition a call is a branch under it, with lr written where it is
                // taken.
                self.links_if(cond, rec, next)?;
                return Ok(Some(Exit::If { cond, taken, otherwise: next }));
            }
            Form::Exchange { link } => {
                // Under a condition the block's end asks the host's flags, and bringing them
                // there takes the two low scratch registers: so they are brought before the
                // pc is put in one of them. The mistake was the other order -- `bxne pc`
                // left for the flags' word gathered into the register the pc was in.
                if predicate != Predicate::Always {
                    self.flags_to_host();
                }
                // `bx pc` is how Thumb code leaves for the ARM code after it; a call through
                // the pc is nobody's.
                let rm = if link { self.read(rec.rm)? } else { self.reads(rec.rm, X::S0)? };
                let reg = if link {
                    // lr is written from rm's value, so capture it first: `blx lr` would otherwise
                    // branch to the return address it just stored.
                    let captured = !self.mutated(Mutation::BlxLr);
                    if captured {
                        self.push(A64::mov(X::S1, rm));
                    }
                    match predicate {
                        Predicate::Always => {
                            let lr = self.write(Guest::LR.number())?;
                            self.mov_imm(lr, self.return_address(rec, next));
                        }
                        Predicate::If(cond) => self.links_if(cond, rec, next)?,
                    }
                    if captured { X::S1 } else { rm }
                } else {
                    rm
                };
                return Ok(Some(match predicate {
                    Predicate::If(cond) => Exit::RegIf { cond, reg, otherwise: next },
                    Predicate::Always => Exit::Reg(reg, Interwork::ByValue),
                }));
            }
            Form::CompareBranch { nonzero } => {
                let reg = self.read(rec.rn)?;
                let taken = self.slid(rec.imm) & !1;
                return Ok(Some(Exit::Zero { reg, nonzero, taken, otherwise: next }));
            }

            Form::Extract { signed } => {
                let rm = self.read(rec.rm)?;
                let rd = self.write(rec.rd)?;
                match field_of(rec) {
                    // No field at all, or one past the register's last bit: nought.
                    None => self.push(A64::mov(rd, X::ZR)),
                    Some((lsb, width)) => {
                        let kind = if signed { Field::Signed } else { Field::Unsigned };
                        let top = lsb.wrapping_add(width).wrapping_sub(1);
                        self.push(A64::Bitfield { kind, rd, rn: rm, immr: lsb, imms: top });
                    }
                }
            }
            Form::Insert { clear } => {
                // The bits around the field are the register's own, so it is read and then
                // written; and where the record names no field nothing is written at all.
                let Some((lsb, width)) = field_of(rec) else { return Ok(None) };
                let rm = if clear { X::ZR } else { self.read(rec.rm)? };
                self.read(rec.rd)?;
                let rd = self.write(rec.rd)?;
                self.push(A64::bfi(rd, rm, lsb, width));
            }

            Form::FloatMemory { load } => self.float_memory(load, rec)?,
            Form::FloatMulti { load } => self.float_multi(load, rec)?,
            Form::FloatCore(moved) => self.float_core(moved, rec)?,
            Form::FloatMove { immediate } => self.float_move(immediate, rec)?,
            Form::FloatArith(arith) => self.float_arith(arith, rec)?,
            Form::FloatUnary(op) => {
                let size = precision(rec);
                let value = self.fp_read(size, rec.rm)?;
                let to = self.fp_fresh()?;
                self.push(A64::FloatOne { op, size, rd: to, rn: value });
                self.fp_set(size, rec.rd, to);
            }
            Form::FloatConvert => self.float_convert(rec)?,
            Form::FloatCompare => self.float_compare(rec)?,
            Form::FloatFlags => self.float_flags(compared),

            Form::VectorArith(arith) => self.vector_arith(arith, rec)?,
            Form::VectorBits(bits) => self.vector_bits(bits, rec)?,
            Form::VectorSign(sign) => self.vector_sign(sign, rec)?,
            Form::VectorConvert => self.vector_convert(rec)?,
            Form::VectorMemory { load } => self.vector_memory(load, rec)?,
            Form::VectorSpread(what) => self.vector_spread(what, rec)?,
            Form::LaneToCore => self.lane_to_core(rec)?,
            Form::CoreToLane => self.core_to_lane(rec)?,
            Form::VectorHalving => self.vector_halving(rec)?,
            Form::VectorPermute(how) => self.vector_permute(how, rec)?,
            Form::VectorWiden(how) => self.vector_widen(how, rec)?,
            Form::VectorNarrow(how) => self.vector_narrow(how, rec)?,
            Form::VectorRoundingShift => self.vector_rounding_shift(rec)?,
            Form::VectorStructures { load } => self.vector_structures(load, rec)?,
        }
        // Reached by the forms that end no block.
        Ok(None)
    }

    /// A move whose record says its value is an address of the image: the interpreter adds the
    /// slide to what was moved. Answers the record to emit and what is then still to be added.
    /// A constant that is moved as it is has the slide in it, and is the record the lowering
    /// would have made of the image where it is; what is inverted on the way, or comes from a
    /// register, has it added after. Nothing changes for an image that is where it was built for.
    fn moved(&self, rec: &Record, invert: bool) -> (Record, Option<i64>) {
        if !rec.flags.absolute() || self.slide == 0 {
            (*rec, None)
        } else if rec.flags.reg_operand() || invert {
            (*rec, Some(i64::from(self.slide)))
        } else {
            (Record { imm: self.slid(rec.imm), ..*rec }, None)
        }
    }

    /// Whether a record that computes into the pc is one the block can leave by: it is under
    /// no condition, and it sets no flag. Under a condition its operands would be computed
    /// inside the skip and its destination chosen outside it; and with the S bit it is the
    /// return from an exception, which is nothing a guest of this runs.
    fn computes_the_pc(&self, rec: &Record, predicate: Predicate) -> Result<(), Refused> {
        if predicate != Predicate::Always {
            return Err(Refused::PredicatedPcWrite);
        }
        if rec.flags.sets_flags() { Err(Refused::Pc) } else { Ok(()) }
    }

    /// How a block leaves by a value a record computed into the pc. A data-processing write of
    /// the pc interworks in ARM and stays in Thumb.
    fn leaves_by(&mut self, rec: &Record, value: X) -> Exit {
        match Set::of(rec) {
            Set::Arm => Exit::Reg(value, Interwork::ByValue),
            Set::Thumb => {
                self.names = Some(Set::Thumb);
                Exit::Reg(value, Interwork::No)
            }
        }
    }

    /// A call under a condition writes lr where the condition holds and leaves it where it does
    /// not: a select between the return address and what lr held, on the host's flags, which
    /// are the guest's by here. The first scratch register holds the address; the second may
    /// hold what the call goes through. The mistake is lr written whether or not the call is
    /// made.
    fn links_if(&mut self, cond: Cond, rec: &Record, next: u32) -> Result<(), Refused> {
        self.flags_to_host();
        self.read(Guest::LR.number())?;
        let lr = self.write(Guest::LR.number())?;
        if self.mutated(Mutation::CallLinks) {
            self.mov_imm(lr, self.return_address(rec, next));
        } else {
            self.mov_imm(X::S0, self.return_address(rec, next));
            self.push(A64::Select { cond, rd: lr, rn: X::S0, rm: lr });
        }
        Ok(())
    }

    /// What a call leaves in lr: the address after it, with bit 0 for Thumb.
    fn return_address(&self, rec: &Record, next: u32) -> u32 {
        if rec.flags.thumb() && !self.mutated(Mutation::ThumbLr) { next | 1 } else { next }
    }

    /// A sum. Answers how the block leaves where the sum is the pc's: `add pc, pc, r0, lsl #2`
    /// is a jump through a table.
    fn arith(&mut self, arith: Arith, rec: &Record, predicate: Predicate) -> Result<Option<Exit>, Refused> {
        let to_pc = arith.writes() && rec.rd == REG_PC;
        if to_pc {
            self.computes_the_pc(rec, predicate)?;
        }
        let flags = if rec.flags.sets_flags() || !arith.writes() { SetFlags::Yes } else { SetFlags::No };
        let op = if arith.subtracts() { Sum::Sub } else { Sum::Add };
        // The flags come to the host's before rn is read: bringing them takes the two low
        // scratch registers, and the pc as rn is in one of them.
        if arith.carry_in() {
            self.flags_to_host();
        }
        let rn = self.reads(rec.rn, X::S1)?;

        /// What operand two came to.
        enum Second {
            /// Twelve bits, or twelve shifted by twelve, in the instruction itself.
            Immediate { imm12: u16, lsl12: bool },
            /// A register, any shift already applied.
            Flat(X),
            /// A register and a shift the instruction folds in.
            Folded(Operand),
        }
        // The pc's new value is nobody's register: it is worked out in a scratch one, which
        // operand two may be in and the sum may overwrite.
        let mut rd = if to_pc { X::S0 } else { X::ZR };
        let writes = arith.writes() && !to_pc;
        let plain = !rec.flags.reg_operand() && !arith.carry_in() && !arith.reversed();
        let constant = rec.imm;
        let second = match constant {
            imm @ 0..=0xFFF if plain => Second::Immediate { imm12: low12(u64::from(imm)), lsl12: false },
            imm @ 0x1000..=0xFF_FFFF if plain && imm & 0xFFF == 0 => {
                Second::Immediate { imm12: low12(u64::from(imm >> 12)), lsl12: !self.mutated(Mutation::ImmShifted) }
            }
            _ if arith.carry_in() || arith.reversed() => Second::Flat(self.operand2_flat(rec, X::S0)?),
            _ => {
                let operand = self.operand2(rec, X::S0)?;
                // arm64's sums fold no rotation: the operand is rotated first, in the first
                // scratch register. The mistake is the rotation left out.
                match operand.shift.kind {
                    Shift::Ror if self.mutated(Mutation::SumRotation) => {
                        Second::Folded(Operand { shift: Shifted::NONE, ..operand })
                    }
                    Shift::Ror => {
                        self.push(A64::ror(X::S0, operand.reg, operand.shift.amount));
                        Second::Folded(Operand { reg: X::S0, shift: Shifted::NONE, ..operand })
                    }
                    Shift::Lsl | Shift::Lsr | Shift::Asr => Second::Folded(operand),
                }
            }
        };
        if writes {
            rd = self.write(rec.rd)?;
        }

        self.push(match second {
            Second::Immediate { imm12, lsl12 } => A64::SumImm { op, flags, rd, rn, imm12, lsl12 },
            Second::Flat(flat) if arith.carry_in() => {
                let (rn, rm) = if arith.reversed() { (flat, rn) } else { (rn, flat) };
                A64::SumCarry { op, flags, rd, rn, rm }
            }
            // Reversed, and no carry: operand two less rn.
            Second::Flat(flat) => A64::SumReg { op: Sum::Sub, flags, rd, rn: flat, rm: rn, shift: Shifted::NONE },
            Second::Folded(operand) => A64::SumReg { op, flags, rd, rn, rm: operand.reg, shift: operand.shift },
        });
        if flags == SetFlags::Yes {
            self.state.flags = Flags::InHost;
        }
        Ok(to_pc.then(|| self.leaves_by(rec, rd)))
    }

    fn memory(&mut self, access: Access, rec: &Record) -> Result<Option<Exit>, Refused> {
        let Place { addr, written_back, known } = self.place(rec)?;

        // `ldr pc, [...]` is a return or a computed jump; keep the loaded value out of the
        // register file and hand it to the epilogue.
        let to_pc = access.is_load() && rec.rd == REG_PC;
        let rt = match access {
            _ if to_pc && access != Access::Ldr => return Err(Refused::NarrowPcLoad),
            _ if to_pc => X::S2,
            Access::Ldr | Access::Ldrb | Access::Ldrh | Access::Ldrsb | Access::Ldrsh => self.write(rec.rd)?,
            // The pc stored is what the record reads of it. No guard is in front of a store, so
            // the third scratch register is free for it.
            Access::Str | Access::Strb | Access::Strh => self.reads(rec.rd, X::S2)?,
        };
        if access.is_load() {
            self.null_page_guard(addr, known);
        }
        self.guest(access, rt, addr);

        // The write-back lands after the access, from a value worked out before it: a fault
        // leaves the base as the record found it, to be run from again. A load into
        // its own base register never arrives here with one: `ldr r0, [r0], #4` keeps the word
        // it loaded, and the lowering takes the write-back off the record so that no engine has
        // to order the two.
        if let Some(value) = written_back {
            let rn = self.write(rec.rn)?;
            self.push(A64::mov(rn, value));
        }
        Ok(to_pc.then_some(Exit::Reg(X::S2, Interwork::ByValue)))
    }

    /// TBB and TBH (`ios32_interpreter`'s `table_branch`): a byte or a halfword of the table -- at
    /// the address the lowering resolved, with the slide, or at what rn holds, the pc as it
    /// reads -- at the index or at twice it, a guest access with the record's line and the null
    /// page's guard in front of it; and the guest goes to the record's pc as it reads, four past
    /// the record, and twice the entry past that. A table branch stays in Thumb and names no set:
    /// the block leaves by the value, an address as a record's is, as a Thumb write of the pc does.
    ///
    /// The mistake is the entry not doubled.
    fn table(&mut self, half: bool, rec: &Record) -> Result<Option<Exit>, Refused> {
        if rec.rm == REG_PC {
            return Err(Refused::Pc);
        }
        let index = self.read(rec.rm)?;
        let table = if rec.flags.absolute() {
            self.mov_imm(X::S0, self.slid(rec.imm));
            X::S0
        } else {
            self.reads(rec.rn, X::S0)?
        };
        let scaled = Shifted { kind: Shift::Lsl, amount: u8::from(half) };
        self.push(A64::SumReg { op: Sum::Add, flags: SetFlags::No, rd: X::S1, rn: table, rm: index, shift: scaled });
        self.null_page_guard(X::S1, None);
        self.guest(if half { Access::Ldrh } else { Access::Ldrb }, X::S2, X::S1);
        self.mov_imm(X::S0, self.pc_read);
        let doubled = Shifted { kind: Shift::Lsl, amount: u8::from(!self.mutated(Mutation::TableEntry)) };
        self.push(A64::SumReg { op: Sum::Add, flags: SetFlags::No, rd: X::S2, rn: X::S0, rm: X::S2, shift: doubled });
        Ok(Some(Exit::Reg(X::S2, Interwork::No)))
    }

    /// UMULL, SMULL, UMLAL and SMLAL: the product of two words, all sixty-four bits of it, in a
    /// scratch register the host has sixty-four of; its low word to the first register and its
    /// high word to the second (`ios32_interpreter`'s `multiply_long_unsigned` and
    /// `multiply_long_signed`). An accumulate adds what the two held, the second above the
    /// first: a host register that holds a guest's has nought above its word, so the two are
    /// joined by one instruction.
    ///
    /// With the S bit, N is the product's bit 63 and Z whether all sixty-four are nought, and C
    /// and V are left: made of one word that has the high word's top bit and is nought where
    /// both words are, so that the flags are a logical operation's.
    ///
    /// One register for both words is the architecture's to leave undefined, and the
    /// interpreter's. The mistake is the second register given the low word.
    fn long(&mut self, signed: bool, accumulate: bool, rec: &Record) -> Result<(), Refused> {
        if rec.rd == rec.rs {
            return Err(Refused::Pair);
        }
        let rn = self.read(rec.rn)?;
        let rm = self.read(rec.rm)?;
        let ra = if accumulate {
            let (low, high) = (self.read(rec.rd)?, self.read(rec.rs)?);
            self.push(A64::JoinHalves { rd: X::S1, low, high });
            X::S1
        } else {
            X::ZR
        };
        self.push(A64::MulLong { op: Sum::Add, signed, rd: X::S0, rn, rm, ra });
        let low = self.write(rec.rd)?;
        let high = self.write(rec.rs)?;
        self.push(A64::mov(low, X::S0));
        if self.mutated(Mutation::LongHigh) {
            self.push(A64::mov(high, X::S0));
        } else {
            self.push(A64::HighHalf { rd: high, rn: X::S0 });
        }
        if rec.flags.sets_flags() {
            // The low word or its negation has bit 31 set where the word is not nought: moved
            // down one, it is nought with the word and never the sign.
            let down_one = Shifted { kind: Shift::Lsr, amount: 1 };
            let or = |rd, rn, rm, shift| A64::Logical { op: Logic::Orr, invert: Invert::No, rd, rn, rm, shift };
            let negated =
                A64::SumReg { op: Sum::Sub, flags: SetFlags::No, rd: X::S2, rn: X::ZR, rm: low, shift: Shifted::NONE };
            self.push(negated);
            self.push(or(X::S2, X::S2, low, Shifted::NONE));
            self.push(or(X::S2, high, X::S2, down_one));
            self.set_nz_only(X::S2);
        }
        Ok(())
    }

    /// LDRD and STRD: two words, the first register's at the address and the second's four
    /// bytes on, each an access with a line of its own -- the record's, both of them, since a
    /// fault at either is put back to the record's start (`ios32_interpreter`'s `memory_op`).
    ///
    /// What that asks of a load. The interpreter runs the record again from its start, and
    /// reads the base and the index to find where: so a word loaded is kept out of a register
    /// the record reads until both are in. Only the first can be in the way -- the second
    /// access is the last -- and where it is, it waits in a scratch register. A store reads
    /// and changes nothing but memory: a word stored before the fault is stored again with
    /// what it was. The base written back lands after both, as a single register's does.
    ///
    /// The null page's question is asked of the first address alone, as the interpreter asks
    /// it. The address of the second is made after that, in the third scratch register, which
    /// the guard has done with by then.
    ///
    /// Refused, and the interpreter's: a pair ARM's encoding has no word for -- an odd first
    /// register, or a second that is not the one after it -- which the architecture leaves
    /// undefined; one register loaded twice; and a load that writes back to a base it loads,
    /// which no lowering makes.
    ///
    /// Two mistakes. The first word put straight in its register where that register is the
    /// base: a fault at the second access is then run again from the word loaded. And the
    /// second access given the line of the record after it: a fault there is put back past
    /// the record, which goes on with its second word not loaded.
    fn pair(&mut self, load: bool, rec: &Record) -> Result<(), Refused> {
        let (first, second) = (rec.rd, rec.rs);
        let a_pair = rec.flags.thumb() || (first & 1 == 0 && second == first.wrapping_add(1));
        if !a_pair || (load && first == second) {
            return Err(Refused::Pair);
        }
        if load && rec.flags.writeback() && (rec.rn == first || rec.rn == second) {
            return Err(Refused::WritebackInList);
        }
        let values = if load { None } else { Some((self.read(first)?, self.read(second)?)) };
        let Place { addr, written_back, known } = self.place(rec)?;
        match values {
            Some((low, high)) => {
                self.add_const(X::S2, addr, 4);
                self.guest(Access::Str, low, addr);
                self.second_access(Access::Str, high, rec);
            }
            None => {
                let read_again = first == rec.rn || (rec.flags.reg_operand() && first == rec.rm);
                let waits = read_again && !self.mutated(Mutation::PairBase);
                // Whichever of the two low scratch registers the place has left.
                let spare = if written_back == Some(X::S1) { X::S0 } else { X::S1 };
                self.null_page_guard(addr, known);
                self.add_const(X::S2, addr, 4);
                let low = if waits { spare } else { self.write(first)? };
                self.guest(Access::Ldr, low, addr);
                let high = self.write(second)?;
                self.second_access(Access::Ldr, high, rec);
                if waits {
                    let rd = self.write(first)?;
                    self.push(A64::mov(rd, spare));
                }
            }
        }
        if let Some(value) = written_back {
            let rn = self.write(rec.rn)?;
            self.push(A64::mov(rn, value));
        }
        Ok(())
    }

    /// A doubleword's second access, at the address in the third scratch register, with the
    /// record's line -- or, for the mistake, the line of the record after it.
    fn second_access(&mut self, access: Access, rt: X, rec: &Record) {
        if !self.mutated(Mutation::PairSecond) {
            return self.guest(access, rt, X::S2);
        }
        let began = self.began;
        self.began = Began {
            bytes: began.bytes.saturating_add(u16::from(rec.size)),
            before: began.before.saturating_add(1),
            ..began
        };
        self.guest(access, rt, X::S2);
        self.began = began;
    }

    /// Where a load or a store of one register or of two makes its access: see [`Place`]. The
    /// address is in the first scratch register or in the base's own, and a new base in the
    /// first or the second; the third is not touched.
    fn place(&mut self, rec: &Record) -> Result<Place, Refused> {
        let flags = rec.flags;
        let offset_op = if flags.subtract() { Sum::Sub } else { Sum::Add };
        let sum = |rd, rn, rm| A64::SumReg { op: offset_op, flags: SetFlags::No, rd, rn, rm, shift: Shifted::NONE };

        // The host register that holds the effective address, and the base's new value where
        // the record writes one back. A literal's address is known here, with the slide; and so
        // is the pc with a constant from it, which the lowering left a register and an offset.
        let from_pc = rec.rn == REG_PC && !flags.reg_operand() && !flags.writeback();
        let known = match (flags.absolute(), from_pc) {
            (true, _) => Some(self.slid(rec.imm)),
            (false, true) if !flags.preindex() => Some(self.pc_read),
            (false, true) if flags.subtract() => Some(self.pc_read.wrapping_sub(rec.imm)),
            (false, true) => Some(self.pc_read.wrapping_add(rec.imm)),
            (false, false) => None,
        };
        let (addr, written_back) = if let Some(address) = known {
            self.mov_imm(X::S0, address);
            (X::S0, None)
        } else {
            // The pc as a base is the number the record reads there, in the register the
            // address is worked out in; written back to, it is no base of this emitter's.
            let writeback = flags.writeback();
            if writeback && rec.rn == REG_PC {
                return Err(Refused::Pc);
            }
            let rn = self.reads(rec.rn, X::S0)?;
            if !flags.reg_operand() {
                let by = if flags.subtract() { i64::from(rec.imm).wrapping_neg() } else { i64::from(rec.imm) };
                match (flags.preindex(), by) {
                    (true, 0) => (rn, writeback.then_some(rn)),
                    (true, by) => {
                        self.add_const(X::S0, rn, by);
                        (X::S0, writeback.then_some(X::S0))
                    }
                    (false, by) if writeback => {
                        self.add_const(X::S1, rn, by);
                        (rn, Some(X::S1))
                    }
                    (false, _) => (rn, None),
                }
            } else {
                // An offset is shifted by a constant and by nothing else: the interpreter reads
                // no register for the amount, whatever the record says of one.
                if let RegShift::ByRegister(_) = RegShift::of(rec) {
                    return Err(Refused::Shift);
                }
                let offset = self.operand2_flat(rec, X::S1)?;
                match (flags.preindex(), writeback) {
                    (true, _) => {
                        self.push(sum(X::S0, rn, offset));
                        (X::S0, writeback.then_some(X::S0))
                    }
                    (false, true) => {
                        self.push(sum(X::S1, rn, offset));
                        (rn, Some(X::S1))
                    }
                    (false, false) => (rn, None),
                }
            }
        };
        Ok(Place { addr, written_back, known })
    }

    fn multi(&mut self, load: bool, rec: &Record) -> Result<Option<Exit>, Refused> {
        let [low, high, ..] = rec.imm.to_le_bytes();
        let list = u16::from_le_bytes([low, high]);
        let listed = |r: u8| r < 16 && list & (1u16 << r) != 0;
        let count = i64::from(list.count_ones());
        if count == 0 {
            return Err(Refused::EmptyList);
        }
        let to_pc = listed(REG_PC);
        if !load && to_pc {
            return Err(Refused::StoredPc);
        }
        // Writeback with the base register in the transfer list is deprecated and
        // architecturally unpredictable. The interpreter picks an answer; agreeing with it by
        // accident is not worth the case analysis.
        if rec.flags.writeback() && listed(rec.rn) {
            return Err(Refused::WritebackInList);
        }
        let rn = self.read(rec.rn)?;

        let up = count.saturating_mul(4);
        let down = up.wrapping_neg();
        let (start, end) = match BlockMode::of(rec) {
            BlockMode::IncrementAfter => (0, up),
            BlockMode::IncrementBefore => (4, up),
            BlockMode::DecrementAfter => (down.saturating_add(4), down),
            BlockMode::DecrementBefore if self.mutated(Mutation::LdmDbStart) => (down.saturating_add(4), down),
            BlockMode::DecrementBefore => (down, down),
        };
        self.add_const(X::S0, rn, start);
        // The null page's guard, of the first word, which is the lowest.
        if load {
            self.null_page_guard(X::S0, None);
        }

        // Registers transfer in increasing register order from the lowest address, whichever
        // way the base pointer moves.
        let access = if load { Access::Ldr } else { Access::Str };
        let mut order = [0u8; 16];
        let mut registers = 0usize;
        for r in 0..16u8 {
            if listed(r)
                && let Some(slot) = order.get_mut(registers)
            {
                *slot = r;
                registers = registers.saturating_add(1);
            }
        }
        let order = order.get_mut(..registers).unwrap_or(&mut []);
        if self.mutated(Mutation::LdmOrder) {
            order.reverse();
        }
        let last = order.last().copied();
        // A load of the base itself, with words still to load after it, is kept out of the
        // register until the last of them is in: a fault at any of those is run again from the
        // record's start, by the interpreter, which reads the base to find where it loads from.
        // Every other register a block load writes it only writes, so one loaded before a fault
        // is loaded again with the same word.
        let mut held_base = None;
        for &r in order.iter() {
            let rt = match r {
                REG_PC => X::S2,
                _ if load && r == rec.rn && Some(r) != last => {
                    held_base = Some(r);
                    X::S1
                }
                _ if load => self.write(r)?,
                _ => self.read(r)?,
            };
            self.guest(access, rt, X::S0);
            if Some(r) != last {
                self.push(A64::SumImm {
                    op: Sum::Add,
                    flags: SetFlags::No,
                    rd: X::S0,
                    rn: X::S0,
                    imm12: 4,
                    lsl12: false,
                });
            }
        }

        if let Some(r) = held_base {
            let base = self.write(r)?;
            self.push(A64::mov(base, X::S1));
        }
        if rec.flags.writeback() {
            let base = self.write(rec.rn)?;
            self.add_const(base, rn, end);
        }
        Ok(to_pc.then_some(Exit::Reg(X::S2, Interwork::ByValue)))
    }

    // ---- the scalar floating point

    /// VLDR and VSTR: `fp_load_store`. A literal's address is the record's, with the slide;
    /// any other is a base and a constant from it, and the base may be the pc. A load has the
    /// null page's guard in front of it, where its address is not known to be outside the page.
    fn float_memory(&mut self, load: bool, rec: &Record) -> Result<(), Refused> {
        let size = precision(rec);
        let known = rec.flags.absolute().then(|| self.slid(rec.imm));
        let addr = if let Some(address) = known {
            self.mov_imm(X::S0, address);
            X::S0
        } else {
            let rn = self.reads(rec.rn, X::S0)?;
            let by = if rec.flags.subtract() { i64::from(rec.imm).wrapping_neg() } else { i64::from(rec.imm) };
            if by == 0 {
                rn
            } else {
                self.add_const(X::S0, rn, by);
                X::S0
            }
        };
        if load {
            self.null_page_guard(addr, known);
            let value = self.fp_fresh()?;
            self.guest_float(true, size, value, addr);
            self.fp_set(size, rec.rd, value);
        } else {
            let value = self.fp_read(size, rec.rd)?;
            self.guest_float(false, size, value, addr);
        }
        Ok(())
    }

    /// VLDM and VSTM: the registers from the record's first, in their order, from the lowest
    /// address up; the base written back after the last access, so that a fault at any of them
    /// leaves it as the record found it. A register loaded before a fault is loaded again with
    /// the same bytes when the record is run again, and a word stored is stored again.
    fn float_multi(&mut self, load: bool, rec: &Record) -> Result<(), Refused> {
        let size = precision(rec);
        let count = u32::from(rec.shift_amt);
        let width = size.bytes();
        // The deprecated forms step one word further than they transfer.
        let further = if steps_a_word_further(rec) { 4 } else { 0 };
        let span = i64::from(count.wrapping_mul(width).wrapping_add(further));
        // Decrement-before is the only descending form VFP has.
        let down = rec.flags.subtract();
        let writeback = rec.flags.writeback();
        if writeback && rec.rn == REG_PC {
            return Err(Refused::Pc);
        }
        let rn = self.reads(rec.rn, X::S1)?;
        if count != 0 {
            self.add_const(X::S0, rn, if down { span.wrapping_neg() } else { 0 });
            // The null page's guard, of the first register's, which is the lowest.
            if load {
                self.null_page_guard(X::S0, None);
            }
        }
        for i in 0..count {
            let [first, ..] = rec.imm.wrapping_add(i).to_le_bytes();
            // Each register is the record's for its own access and no longer: a run of thirty-two
            // would take every register the cache has.
            if load {
                let value = self.fp_fresh()?;
                self.guest_float(true, size, value, X::S0);
                self.fp_set(size, first, value);
                self.state.floats.unpin(value);
            } else {
                let value = self.fp_read(size, first)?;
                self.guest_float(false, size, value, X::S0);
                self.state.floats.unpin(value);
            }
            if i.wrapping_add(1) != count {
                self.push(A64::SumImm {
                    op: Sum::Add,
                    flags: SetFlags::No,
                    rd: X::S0,
                    rn: X::S0,
                    imm12: low12(u64::from(width)),
                    lsl12: false,
                });
            }
        }
        if writeback {
            let base = self.write(rec.rn)?;
            self.add_const(base, rn, if down { span.wrapping_neg() } else { span });
        }
        Ok(())
    }

    /// The six moves between core registers and float registers, each a word or two of the
    /// state read or written, in the interpreter's order.
    fn float_core(&mut self, moved: CoreMove, rec: &Record) -> Result<(), Refused> {
        let (rd, rn, rm, rs) = (rec.rd, rec.rn, rec.rm, rec.rs);
        // A word of a float register into a core register: from the cache's register.
        let to_core =
            |e: &mut Self, rt: X, value: V| e.push(A64::FmovToCore { size: Precision::Single, rd: rt, rn: value });
        match moved {
            CoreMove::SingleToCore => {
                let value = self.fp_s(rm)?;
                let rt = self.write(rd)?;
                to_core(self, rt, value);
            }
            CoreMove::CoreToSingle => {
                let rt = self.read(rm)?;
                let value = self.fp_fresh()?;
                self.push(A64::FmovFromCore { size: Precision::Single, rd: value, rn: rt });
                self.fp_set_s(rd, value);
            }
            CoreMove::DoubleToCores => {
                let value = self.fp_d(rm)?;
                let low = self.write(rd)?;
                to_core(self, low, value);
                let high = self.write(rs)?;
                self.push(A64::Umov { lanes: Lanes::S, rd: high, rn: value, index: 1 });
            }
            CoreMove::CoresToDouble => {
                let low = self.read(rn)?;
                let high = self.read(rm)?;
                let value = self.fp_fresh()?;
                self.push(A64::FmovFromCore { size: Precision::Single, rd: value, rn: low });
                self.push(A64::InsCore { lanes: Lanes::S, rd: value, index: 1, rn: high });
                self.fp_set_d(rd, value);
            }
            CoreMove::CoresToSingles => {
                let low = self.read(rn)?;
                let high = self.read(rm)?;
                let first = self.fp_fresh()?;
                self.push(A64::FmovFromCore { size: Precision::Single, rd: first, rn: low });
                self.fp_set_s(rd, first);
                let second = self.fp_fresh()?;
                self.push(A64::FmovFromCore { size: Precision::Single, rd: second, rn: high });
                self.fp_set_s(rd.wrapping_add(1), second);
            }
            CoreMove::SinglesToCores => {
                let first = self.fp_s(rm)?;
                let low = self.write(rd)?;
                to_core(self, low, first);
                let second = self.fp_s(rm.wrapping_add(1))?;
                let high = self.write(rs)?;
                to_core(self, high, second);
            }
        }
        Ok(())
    }

    /// VMOV between float registers, as bits, and of a constant: `fp_move`.
    fn float_move(&mut self, immediate: bool, rec: &Record) -> Result<(), Refused> {
        let size = precision(rec);
        let value = match (immediate, size) {
            // A register of its own: the cache gives no two registers one host register.
            (false, _) => self.fp_copy(size, rec.rm)?,
            (true, Precision::Single) => {
                self.mov_imm(X::S0, rec.imm);
                let to = self.fp_fresh()?;
                self.push(A64::FmovFromCore { size: Precision::Single, rd: to, rn: X::S0 });
                to
            }
            // The constant is the double's high word, and its low word nought.
            (true, Precision::Double) => {
                self.mov_imm(X::S0, rec.imm);
                let to = self.fp_fresh()?;
                self.push(A64::FmovFromCore { size: Precision::Single, rd: to, rn: X::ZR });
                self.push(A64::InsCore { lanes: Lanes::S, rd: to, index: 1, rn: X::S0 });
                to
            }
        };
        self.fp_set(size, rec.rd, value);
        Ok(())
    }

    /// The thirteen arithmetic instructions: `fp_arith32` and `fp_arith64`, each host
    /// instruction with its operands where the interpreter has them. `F0` is rn, `F1` rm and
    /// `F2` what rd holds.
    fn float_arith(&mut self, arith: FloatArith, rec: &Record) -> Result<(), Refused> {
        let size = precision(rec);
        let a = self.fp_read(size, rec.rn)?;
        let b = self.fp_read(size, rec.rm)?;
        let d = if arith.accumulates() { self.fp_read(size, rec.rd)? } else { b };
        // The result is a register of the record's: the operands are the cache's.
        let t = self.fp_fresh()?;
        let two = |op, rn, rm| A64::FloatTwo { op, size, rd: t, rn, rm };
        let three = |op| A64::FloatThree { op, size, rd: t, rn: a, rm: b, ra: d };
        match arith {
            FloatArith::Add if self.mutated(Mutation::VaddOrder) => self.push(two(FloatTwo::Add, b, a)),
            FloatArith::Add => self.push(two(FloatTwo::Add, a, b)),
            FloatArith::Sub => self.push(two(FloatTwo::Sub, a, b)),
            FloatArith::Mul => self.push(two(FloatTwo::Mul, a, b)),
            // In ARMv7's order, as the interpreter's (`fp_arith32`): VNMUL `-(a * b)`, VMLA
            // `d + p`, VMLS `d + -p`, VNMLA `-d + -p` and VNMLS `-d + p`, d's NaN before the
            // product's and every negation a turn of the sign a NaN takes too. Where the answers
            // are execute()'s (`ios32_ir::answers`), in its order: `-(b * a)`, `p + d`, `d - p`,
            // `-(b * a) - d` and `p - d`.
            FloatArith::Nmul if !answers::iphone() => self.push(two(FloatTwo::Nmul, b, a)),
            FloatArith::Mla if !answers::iphone() && !self.mutated(Mutation::VmlaFused) => {
                self.push(two(FloatTwo::Mul, a, b));
                self.push(two(FloatTwo::Add, t, d));
            }
            FloatArith::Mls if !answers::iphone() => {
                self.push(two(FloatTwo::Mul, a, b));
                self.push(two(FloatTwo::Sub, d, t));
            }
            FloatArith::Nmla | FloatArith::Nmls if !answers::iphone() => {
                let op = if arith == FloatArith::Nmla { FloatTwo::Nmul } else { FloatTwo::Mul };
                let (x, y) = if arith == FloatArith::Nmla { (b, a) } else { (a, b) };
                self.push(two(op, x, y));
                self.push(two(FloatTwo::Sub, t, d));
            }
            FloatArith::Nmul => self.push(two(FloatTwo::Nmul, a, b)),
            FloatArith::Div => self.push(two(FloatTwo::Div, a, b)),
            // The product is rounded, and then the sum: two instructions, never one.
            FloatArith::Mla if self.mutated(Mutation::VmlaFused) => self.push(three(FloatThree::Madd)),
            FloatArith::Mla => {
                self.push(two(FloatTwo::Mul, a, b));
                self.push(two(FloatTwo::Add, d, t));
            }
            FloatArith::Mls => {
                self.push(two(FloatTwo::Nmul, a, b));
                self.push(two(FloatTwo::Add, d, t));
            }
            // An exact cancellation comes out +0, as ARM's FPAdd(-d, -p) does.
            FloatArith::Nmla | FloatArith::Nmls => {
                let op = if arith == FloatArith::Nmla { FloatTwo::Nmul } else { FloatTwo::Mul };
                self.push(two(op, a, b));
                let negated = self.fp_fresh()?;
                self.push(A64::FloatOne { op: FloatOne::Neg, size, rd: negated, rn: d });
                self.push(two(FloatTwo::Add, negated, t));
            }
            // VFPv4 rounds the product together with the sum.
            FloatArith::Fma => self.push(three(FloatThree::Madd)),
            FloatArith::Fms => self.push(three(FloatThree::Msub)),
            FloatArith::Fnma => self.push(three(FloatThree::Nmadd)),
            FloatArith::Fnms => self.push(three(FloatThree::Nmsub)),
        }
        self.fp_set(size, rec.rd, t);
        Ok(())
    }

    /// VCVT between the precisions and to and from a word: the source as a double, and the
    /// double as the result, as the interpreter converts -- toward nought, saturated, a NaN
    /// nought. The form that rounds by FPSCR's mode first is the interpreter's.
    fn float_convert(&mut self, rec: &Record) -> Result<(), Refused> {
        if rounds_by_fpscr(rec) {
            return Err(Refused::FpscrRounding);
        }
        // The value as a double, in a register of the record's -- or, where it is a double
        // already, the cache's, which is only read.
        let (value, ours) = match FloatKind::source(rec) {
            FloatKind::Single => {
                let single = self.fp_s(rec.rm)?;
                let value = self.fp_fresh()?;
                self.push(A64::FloatConvert { to: Precision::Double, rd: value, rn: single });
                (value, true)
            }
            FloatKind::Double => (self.fp_d(rec.rm)?, false),
            FloatKind::Signed | FloatKind::Unsigned => {
                let word = self.fp_s(rec.rm)?;
                self.push(A64::FmovToCore { size: Precision::Single, rd: X::S0, rn: word });
                let signed = FloatKind::source(rec) == FloatKind::Signed;
                let value = self.fp_fresh()?;
                self.push(A64::FloatFromWord { signed, rd: value, rn: X::S0 });
                (value, true)
            }
        };
        match FloatKind::result(rec) {
            FloatKind::Single => {
                let to = self.fp_fresh()?;
                self.push(A64::FloatConvert { to: Precision::Single, rd: to, rn: value });
                self.fp_set_s(rec.rd, to);
            }
            FloatKind::Double if ours => self.fp_set_d(rec.rd, value),
            FloatKind::Double => {
                let to = self.fp_fresh()?;
                self.push(A64::Vector { op: VectorTwo::Orr, rd: to, rn: value, rm: value });
                self.fp_set_d(rec.rd, to);
            }
            FloatKind::Signed | FloatKind::Unsigned => {
                let signed = FloatKind::result(rec) == FloatKind::Signed;
                self.push(A64::FloatToWord { signed, rd: X::S0, rn: value });
                let to = self.fp_fresh()?;
                self.push(A64::FmovFromCore { size: Precision::Single, rd: to, rn: X::S0 });
                self.fp_set_s(rec.rd, to);
            }
        }
        Ok(())
    }

    /// VCMP and VCMPE: the host's compare, and its four flags into FPSCR's, a byte each.
    /// Unordered is C and V, on the host as on the guest.
    ///
    /// The compare takes the host's NZCV. Where the guest's own flags are there -- as they are
    /// from a block's first word on -- they are parked in `S2` ([`State::parked`]) and what the
    /// compare left is left: it is what FPSCR's flags now are, which is all a `vmrs` next has
    /// to bring, and any other record puts the guest's back first. Where they are in the
    /// state, what the compare left is left likewise, with nothing to park.
    fn float_compare(&mut self, rec: &Record) -> Result<(), Refused> {
        let size = precision(rec);
        let left = self.fp_read(size, rec.rn)?;
        let nought = compares_with_nought(rec);
        let right = if nought { left } else { self.fp_read(size, rec.rm)? };
        let kept = self.state.flags == Flags::InHost;
        if kept {
            self.push(A64::MrsNzcv { rt: X::S2 });
        }
        // VCMPE raises IOC for a quiet NaN too, where the answers are the iPhone's
        // (`ios32_ir::answers`), as the interpreter's (`fp_compare`).
        let signalling = compares_signalling(rec) && answers::iphone();
        self.push(match (nought, signalling) {
            (true, false) => A64::FloatCompareZero { size, rn: left },
            (false, false) => A64::FloatCompare { size, rn: left, rm: right },
            (true, true) => A64::FloatCompareZeroSignalling { size, rn: left },
            (false, true) => A64::FloatCompareSignalling { size, rn: left, rm: right },
        });
        let ordered = self.mutated(Mutation::VcmpUnordered);
        for (cond, flag) in [(Cond::Mi, Flag::N), (Cond::Eq, Flag::Z), (Cond::Cs, Flag::C), (Cond::Vs, Flag::V)] {
            // The mistake: V left clear, as if no compare were ever unordered.
            let set = if ordered && flag == Flag::V { A64::mov(X::S0, X::ZR) } else { self.cset(X::S0, cond) };
            self.push(set);
            self.push(A64::StoreByte { rt: X::S0, offset: fp_flag_offset(flag) });
        }
        self.state.parked = kept;
        self.state.compared = !ordered;
        Ok(())
    }

    /// VMRS APSR_nzcv: FPSCR's four flags become the guest's, each as it stands. `compared`
    /// says the record before was the compare that set them and left the host's NZCV the same.
    fn float_flags(&mut self, compared: bool) {
        match self.state.flags {
            Flags::InHost if compared => {}
            Flags::InState if compared => self.state.flags = Flags::InHost,
            // Four bytes that are one word, to four that are one word.
            Flags::InState => {
                self.push(A64::LoadWord { rt: X::S0, offset: FP_FLAGS_OFFSET });
                self.push(A64::StoreWord { rt: X::S0, offset: FLAGS_OFFSET });
            }
            Flags::InHost => {
                self.push(A64::LoadWord { rt: X::S0, offset: FP_FLAGS_OFFSET });
                self.gather_flags();
            }
        }
    }

    // ---- NEON

    /// Whether a NEON operand is in the register file whole. A Q operand named by the last D
    /// register has no second half: no lowering makes one, and the interpreter stops at it.
    fn whole(span: Span, number: u8) -> Result<(), Refused> {
        match span {
            Span::Q if number & 31 == 31 => Err(Refused::Vector),
            Span::D | Span::Q => Ok(()),
        }
    }

    /// A NEON operand out of the state: a D register with nought above it, as the
    /// interpreter loads one, or the sixteen bytes of a Q register. `S2` holds the offset of
    /// one the unscaled form does not reach.
    fn load_vector(&mut self, span: Span, rt: V, number: u8) {
        let offset = d_offset(number);
        match span {
            Span::D => self.push(A64::LoadFloat { size: Precision::Double, rt, offset }),
            Span::Q if offset < 256 => self.push(A64::LoadQ { rt, offset }),
            Span::Q => {
                self.push(A64::MovZ { rd: X::S2, imm16: low16(offset), half: Half::Low });
                self.push(A64::LoadQAt { rt, offset: X::S2 });
            }
        }
    }

    /// And into it: the low half of `rt` into one D register, or all of it into two.
    fn store_vector(&mut self, span: Span, rt: V, number: u8) {
        let offset = d_offset(number);
        match span {
            Span::D => self.push(A64::StoreFloat { size: Precision::Double, rt, offset }),
            Span::Q if offset < 256 => self.push(A64::StoreQ { rt, offset }),
            Span::Q => {
                self.push(A64::MovZ { rd: X::S2, imm16: low16(offset), half: Half::Low });
                self.push(A64::StoreQAt { rt, offset: X::S2 });
            }
        }
    }

    /// The lane a record names by `imm`, where a D register has one: the by-scalar operand,
    /// a duplicated lane, a lane moved to or from a core register.
    fn lane_of_d(rec: &Record, lanes: Lanes) -> Result<u8, Refused> {
        match u8::try_from(rec.imm) {
            Ok(index) if u32::from(index) < lanes.in_d() => Ok(index),
            Ok(_) | Err(_) => Err(Refused::Vector),
        }
    }

    /// VADD, VSUB, VMUL, VMLA, VMLS, VFMA, VFMS, VMIN and VMAX on a whole register: `singles`
    /// and the host half of `Neon::Arith`. `F0` is rn, `F1` rm -- or the one lane of it the
    /// record names, in every lane -- and `F2` what rd holds.
    fn vector_arith(&mut self, arith: VectorArith, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        let width = lanes(rec);
        let singles = match (LaneKind::of(rec), width) {
            (LaneKind::Float, Lanes::S) => true,
            // Only singles are float lanes.
            (LaneKind::Float, Lanes::B | Lanes::H | Lanes::D) => return Err(Refused::Vector),
            (LaneKind::Int | LaneKind::Signed | LaneKind::Unsigned, _) => false,
        };
        Self::whole(span, rec.rn)?;
        Self::whole(span, rec.rd)?;
        if !by_one_lane(rec) {
            Self::whole(span, rec.rm)?;
        }
        // The operands are the cache's, and only read; what is computed is in `t`, a register
        // of the record's, which an accumulation begins as a copy of the accumulator in.
        let n = self.fp_vector(span, rec.rn)?;
        let m = if by_one_lane(rec) {
            let index = Self::lane_of_d(rec, width)?;
            let lane = self.fp_d(rec.rm)?;
            let m = self.fp_fresh()?;
            self.push(A64::DupLane { lanes: width, rd: m, rn: lane, index });
            m
        } else {
            self.fp_vector(span, rec.rm)?
        };
        let d = if arith.accumulates() { self.fp_vector(span, rec.rd)? } else { m };
        let t = self.fp_fresh()?;
        let two = |op, rd, rn, rm| A64::Vector { op, rd, rn, rm };
        let int = |op, rd| A64::VectorInt { op, lanes: width, rd, rn: n, rm: m };
        let copy = |from: V| A64::Vector { op: VectorTwo::Orr, rd: t, rn: from, rm: from };
        let result = match (singles, arith) {
            // The mistake: a sum of singles made as a sum of words.
            (true, VectorArith::Add) if self.mutated(Mutation::VnLaneKind) => {
                self.push(A64::VectorInt { op: VectorInt::Add, lanes: Lanes::S, rd: t, rn: n, rm: m });
                t
            }
            (true, VectorArith::Add) => {
                self.push(two(VectorTwo::Fadd, t, n, m));
                t
            }
            (true, VectorArith::Sub) => {
                self.push(two(VectorTwo::Fsub, t, n, m));
                t
            }
            (true, VectorArith::Mul) => {
                self.push(two(VectorTwo::Fmul, t, n, m));
                t
            }
            // The mistake: the first operand unless the second is greater, which answers the
            // first for a NaN on either side.
            (true, VectorArith::Max) if self.mutated(Mutation::VnMaxNan) => {
                self.push(two(VectorTwo::Fcmgt, t, m, n));
                self.push(two(VectorTwo::Bsl, t, m, n));
                t
            }
            // ARM's FPMax and FPMin, which the host's `fmax` and `fmin` are under the standard
            // value a block of NEON's floats runs under, where the answers are the iPhone's
            // (`ios32_ir::answers`), as the interpreter's.
            (true, VectorArith::Max) if answers::iphone() => {
                self.push(two(VectorTwo::Fmax, t, n, m));
                t
            }
            (true, VectorArith::Min) if answers::iphone() => {
                self.push(two(VectorTwo::Fmin, t, n, m));
                t
            }
            // execute()'s: the second operand unless the first is greater, or less: a NaN on
            // either side answers the second.
            (true, VectorArith::Max) => {
                self.push(two(VectorTwo::Fcmgt, t, n, m));
                self.push(two(VectorTwo::Bsl, t, n, m));
                t
            }
            (true, VectorArith::Min) => {
                self.push(two(VectorTwo::Fcmgt, t, m, n));
                self.push(two(VectorTwo::Bsl, t, n, m));
                t
            }
            // The mistake: rounded once.
            (true, VectorArith::Mla) if self.mutated(Mutation::VnMlaFused) => {
                self.push(copy(d));
                self.push(two(VectorTwo::Fmla, t, n, m));
                t
            }
            // The product is rounded, and then the sum, with the accumulator first.
            (true, VectorArith::Mla) => {
                self.push(two(VectorTwo::Fmul, t, n, m));
                self.push(two(VectorTwo::Fadd, t, d, t));
                t
            }
            (true, VectorArith::Mls) => {
                self.push(two(VectorTwo::Fmul, t, n, m));
                self.push(two(VectorTwo::Fsub, t, d, t));
                t
            }
            // The fused pair take the second factor first.
            (true, VectorArith::Fma) => {
                self.push(copy(d));
                self.push(two(VectorTwo::Fmla, t, m, n));
                t
            }
            (true, VectorArith::Fms) => {
                self.push(copy(d));
                self.push(two(VectorTwo::Fmls, t, m, n));
                t
            }
            (false, VectorArith::Add) => {
                self.push(int(VectorInt::Add, t));
                t
            }
            (false, VectorArith::Sub) => {
                self.push(int(VectorInt::Sub, t));
                t
            }
            // The host has no product of sixty-four-bit lanes, and the interpreter none.
            (false, VectorArith::Mul | VectorArith::Mla | VectorArith::Mls) if width == Lanes::D => {
                return Err(Refused::Vector);
            }
            (false, VectorArith::Mul) => {
                self.push(int(VectorInt::Mul, t));
                t
            }
            (false, VectorArith::Mla) => {
                self.push(copy(d));
                self.push(int(VectorInt::Mla, t));
                t
            }
            (false, VectorArith::Mls) => {
                self.push(copy(d));
                self.push(int(VectorInt::Mls, t));
                t
            }
            // A minimum and a maximum of integer lanes are by how a lane is read, and the
            // fused pair has no integer encoding: the interpreter's, a lane at a time.
            (false, VectorArith::Min | VectorArith::Max | VectorArith::Fma | VectorArith::Fms) => {
                return Err(Refused::Vector);
            }
        };
        self.fp_set_vector(span, rec.rd, result);
        Ok(())
    }

    /// VAND, VORR, VEOR, VBIC and the move: `bitwise`, on a register's bits whatever its
    /// lanes. A move reads rm alone.
    fn vector_bits(&mut self, bits: VectorBits, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        Self::whole(span, rec.rm)?;
        Self::whole(span, rec.rd)?;
        let op = match bits {
            // A register of its own: the cache gives no two registers one host register.
            // A Q register read is a register of the record's already.
            VectorBits::Mov => {
                let to = match span {
                    Span::D => self.fp_copy(Precision::Double, rec.rm)?,
                    Span::Q => self.fp_q(rec.rm)?,
                };
                self.fp_set_vector(span, rec.rd, to);
                return Ok(());
            }
            VectorBits::And => VectorTwo::And,
            VectorBits::Orr => VectorTwo::Orr,
            VectorBits::Eor => VectorTwo::Eor,
            VectorBits::Bic => VectorTwo::Bic,
        };
        Self::whole(span, rec.rn)?;
        let n = self.fp_vector(span, rec.rn)?;
        let m = self.fp_vector(span, rec.rm)?;
        let to = self.fp_fresh()?;
        self.push(A64::Vector { op, rd: to, rn: n, rm: m });
        self.fp_set_vector(span, rec.rd, to);
        Ok(())
    }

    /// VNEG and VABS: `Neon::Sign`. Of singles the sign is a bit, turned or cleared whatever
    /// the rest is; of integer lanes the most negative is its own negation.
    fn vector_sign(&mut self, sign: VectorSign, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        let width = lanes(rec);
        let kind = LaneKind::of(rec);
        if kind == LaneKind::Float && width != Lanes::S {
            return Err(Refused::Vector);
        }
        Self::whole(span, rec.rm)?;
        Self::whole(span, rec.rd)?;
        let value = self.fp_vector(span, rec.rm)?;
        let to = self.fp_fresh()?;
        self.push(match (kind, sign) {
            (LaneKind::Float, VectorSign::Neg) => A64::VectorOne { op: VectorOne::Fneg, rd: to, rn: value },
            (LaneKind::Float, VectorSign::Abs) => A64::VectorOne { op: VectorOne::Fabs, rd: to, rn: value },
            (LaneKind::Int | LaneKind::Signed | LaneKind::Unsigned, _) => {
                A64::VectorSign { op: sign, lanes: width, rd: to, rn: value }
            }
        });
        self.fp_set_vector(span, rec.rd, to);
        Ok(())
    }

    /// VCVT between lanes of singles and of words: `Neon::Convert`, which the host converts
    /// as ARM does -- toward nought, saturated, a NaN nought; and to the nearest single.
    fn vector_convert(&mut self, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        let op = match (FloatKind::source(rec), FloatKind::result(rec)) {
            (FloatKind::Single, FloatKind::Signed) => VectorOne::Fcvtzs,
            (FloatKind::Single, FloatKind::Unsigned) => VectorOne::Fcvtzu,
            (FloatKind::Signed, FloatKind::Single) => VectorOne::Scvtf,
            (FloatKind::Unsigned, FloatKind::Single) => VectorOne::Ucvtf,
            // No conversion NEON has.
            (FloatKind::Single, FloatKind::Single | FloatKind::Double)
            | (FloatKind::Double, FloatKind::Single | FloatKind::Double | FloatKind::Signed | FloatKind::Unsigned)
            | (FloatKind::Signed | FloatKind::Unsigned, FloatKind::Double | FloatKind::Signed | FloatKind::Unsigned) => {
                return Err(Refused::Vector);
            }
        };
        Self::whole(span, rec.rm)?;
        Self::whole(span, rec.rd)?;
        let value = self.fp_vector(span, rec.rm)?;
        let to = self.fp_fresh()?;
        self.push(A64::VectorOne { op, rd: to, rn: value });
        self.fp_set_vector(span, rec.rd, to);
        Ok(())
    }

    /// VLD1 and VST1 of whole registers: `Neon::Registers`. One to four D registers from the
    /// record's first, eight bytes each from the base up, each a guest access with its line;
    /// the base alone, moved past what was transferred, or moved by a register, which is not
    /// the same thing -- written back after the last access, so that a fault at any of them
    /// leaves it as the record found it.
    ///
    /// A load reads every register before it writes any, each into a register of the float
    /// cache's: the interpreter's does, and one that faults at its last has changed nothing. A
    /// store stores as it goes, and what was stored before a fault is stored again when the
    /// record is run again.
    fn vector_memory(&mut self, load: bool, rec: &Record) -> Result<(), Refused> {
        let count = usize::from(rec.shift_amt);
        let Ok(first) = u8::try_from(rec.imm) else { return Err(Refused::Vector) };
        if count == 0 || count > V::ALL.len() || first > 31 {
            return Err(Refused::Vector);
        }
        let rn = self.read(rec.rn)?;
        let writeback = rec.flags.writeback();
        // The register the base is moved by is read before the base is written.
        let by = if writeback && rec.rm != NO_REGISTER { Some(self.read(rec.rm)?) } else { None };
        // The null page's guard, of the base, which is the lowest address.
        if load {
            self.null_page_guard(rn, None);
        }
        // The registers, each with its place in the state -- a list that runs off d31 goes on
        // from d0 -- and how far from the base it is.
        // A load's registers are the record's, each loaded before any is written.
        let mut loaded = [V::F0; 4];
        for (i, slot) in (0u8..).zip(loaded.iter_mut()).take(count) {
            let addr = if i == 0 {
                rn
            } else {
                self.add_const(X::S0, rn, i64::from(i).wrapping_mul(8));
                X::S0
            };
            if load {
                *slot = self.fp_fresh()?;
                self.guest_float(true, Precision::Double, *slot, addr);
            } else {
                let value = self.fp_d(first.wrapping_add(i))?;
                self.guest_float(false, Precision::Double, value, addr);
            }
        }
        if load {
            for (i, &host) in (0u8..).zip(loaded.iter()).take(count) {
                self.fp_set_d(first.wrapping_add(i), host);
            }
        }
        if writeback {
            let base = self.write(rec.rn)?;
            match by {
                Some(by) => self.push(A64::SumReg {
                    op: Sum::Add,
                    flags: SetFlags::No,
                    rd: base,
                    rn,
                    rm: by,
                    shift: Shifted::NONE,
                }),
                None => self.add_const(base, rn, i64::from(rec.shift_amt).wrapping_mul(8)),
            }
        }
        Ok(())
    }

    /// VMOV of an immediate and the two VDUPs: `Neon::Broadcast`, the same bits in every
    /// lane. An immediate is a pattern of thirty-two bits known here, and for lanes of
    /// sixty-four it is that pattern twice.
    fn vector_spread(&mut self, what: Spread, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        let width = lanes(rec);
        Self::whole(span, rec.rd)?;
        let value = self.fp_fresh()?;
        match what {
            Spread::Immediate => {
                let [low, high, ..] = rec.imm.to_le_bytes();
                let pattern = match width {
                    Lanes::B => u32::from_le_bytes([low; 4]),
                    Lanes::H => u32::from_le_bytes([low, high, low, high]),
                    Lanes::S | Lanes::D => rec.imm,
                };
                self.mov_imm(X::S0, pattern);
                self.push(A64::Dup { lanes: Lanes::S, rd: value, rn: X::S0 });
            }
            // A host register that holds a guest's has nought above its word, which is what
            // a lane of sixty-four bits takes of it.
            Spread::Core => {
                let rm = self.read(rec.rm)?;
                self.push(A64::Dup { lanes: width, rd: value, rn: rm });
            }
            Spread::Lane => {
                let index = Self::lane_of_d(rec, width)?;
                let from = self.fp_d(rec.rm)?;
                self.push(A64::DupLane { lanes: width, rd: value, rn: from, index });
            }
        }
        self.fp_set_vector(span, rec.rd, value);
        Ok(())
    }

    /// Where lane `index` of a D register is in the state: the word of the state it is in or
    /// begins, and which bit of that word its lowest is.
    fn lane_place(number: u8, index: u8, lanes: Lanes) -> (u32, u8) {
        let byte = u32::from(index).wrapping_mul(lanes.bytes());
        (d_offset(number).wrapping_add(byte & !3), ((byte & 3) as u8).wrapping_mul(8))
    }

    /// One lane to a core register: `Neon::LaneToCore`. The word of the state the lane is in,
    /// and of a lane narrower than a word its bits, with its sign above them where the record
    /// says the lanes are signed.
    fn lane_to_core(&mut self, rec: &Record) -> Result<(), Refused> {
        let width = lanes(rec);
        let index = Self::lane_of_d(rec, width)?;
        // A word, from the cache's register; a narrower lane, from the word of the state it
        // is in, which the state has as the cache does.
        if matches!(width, Lanes::S | Lanes::D) {
            let from = self.fp_d(rec.rm)?;
            let rd = self.write(rec.rd)?;
            self.push(A64::Umov { lanes: Lanes::S, rd, rn: from, index });
            return Ok(());
        }
        let rd = self.write(rec.rd)?;
        let (offset, lsb) = Self::lane_place(rec.rm, index, width);
        self.push(A64::LoadWord { rt: rd, offset });
        let bits = match width {
            Lanes::B => 8,
            Lanes::H => 16,
            // A word is the word, and of sixty-four bits the low word is what a core register
            // takes.
            Lanes::S | Lanes::D => return Ok(()),
        };
        let kind = match LaneKind::of(rec) {
            LaneKind::Signed => Field::Signed,
            LaneKind::Int | LaneKind::Unsigned | LaneKind::Float => Field::Unsigned,
        };
        self.push(A64::Bitfield { kind, rd, rn: rd, immr: lsb, imms: lsb.wrapping_add(bits).wrapping_sub(1) });
        Ok(())
    }

    /// A core register to one lane: `Neon::CoreToLane`. The lane's bytes of the state are
    /// written and no others, so the rest of the register keeps what it held; a lane of
    /// sixty-four bits is the word with nought above it.
    fn core_to_lane(&mut self, rec: &Record) -> Result<(), Refused> {
        let width = lanes(rec);
        let index = Self::lane_of_d(rec, width)?;
        let rm = self.read(rec.rm)?;
        let offset = d_offset(rec.rd).wrapping_add(u32::from(index).wrapping_mul(width.bytes()));
        match width {
            Lanes::B => self.push(A64::StoreByte { rt: rm, offset }),
            Lanes::H => self.push(A64::StoreHalf { rt: rm, offset }),
            Lanes::S => self.push(A64::StoreWord { rt: rm, offset }),
            Lanes::D => {
                self.push(A64::StoreWord { rt: rm, offset });
                self.push(A64::StoreWord { rt: X::ZR, offset: offset.wrapping_add(4) });
            }
        }
        // The register is the state's from here on.
        self.state.floats.drop_d(rec.rd);
        Ok(())
    }

    // ---- the rest of NEON, by what a guest on the phone was counted walking for (unit 7j)

    /// Every operand a Q register the record names whole: `whole` of each.
    fn all_whole(span: Span, numbers: &[u8]) -> Result<(), Refused> {
        numbers.iter().try_for_each(|&number| Self::whole(span, number))
    }

    /// Whether the lanes of a record are read with their sign: as `.s`, and as nothing else.
    fn signed(rec: &Record) -> bool {
        match LaneKind::of(rec) {
            LaneKind::Signed => true,
            LaneKind::Int | LaneKind::Unsigned | LaneKind::Float => false,
        }
    }

    /// VRHADD of integer lanes: the interpreter's `Arith::RoundingHalvingAdd`, the host's
    /// `urhadd` or `srhadd` with the sign the record reads the lanes with. Float lanes, the
    /// last operand one lane and lanes of sixty-four bits are none the interpreter makes.
    fn vector_halving(&mut self, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        let width = lanes(rec);
        if LaneKind::of(rec) == LaneKind::Float || by_one_lane(rec) || width == Lanes::D {
            return Err(Refused::Vector);
        }
        Self::all_whole(span, &[rec.rn, rec.rm, rec.rd])?;
        let (n, m) = (V::F0, V::F1);
        self.load_vector(span, n, rec.rn);
        self.load_vector(span, m, rec.rm);
        // The mistake: the lanes read with the other sign.
        let op = match Self::signed(rec) != self.mutated(Mutation::VnRhaddSign) {
            true => VectorInt::Srhadd,
            false => VectorInt::Urhadd,
        };
        self.push(A64::VectorInt { op, lanes: width, rd: n, rn: n, rm: m });
        self.store_vector(span, n, rec.rd);
        Ok(())
    }

    /// The permutes: `Neon::Interleave`, `Neon::Transpose`, `Neon::Reverse` and `Neon::Swap`.
    /// Both registers are read before either is written, and the first is written first, so
    /// one register named twice ends as the second, as the interpreter's does. What the
    /// interpreter goes a lane at a time for is refused: a transpose of registers that overlap,
    /// which it trades a pair at a time in place, and one lane of sixty-four bits in a D
    /// register, which nothing moves.
    fn vector_permute(&mut self, how: Permutation, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        let width = lanes(rec);
        let quad = span == Span::Q;
        let (a, b, made) = (V::F0, V::F1, V::F2);
        let (first, second) = match how {
            Permutation::Swap => {
                Self::all_whole(span, &[rec.rd, rec.rm])?;
                self.load_vector(span, a, rec.rd);
                self.load_vector(span, b, rec.rm);
                self.store_vector(span, b, rec.rd);
                self.store_vector(span, a, rec.rm);
                return Ok(());
            }
            // The container is bits 5 and 6 of `extra`; a container of one lane is the register
            // as it is.
            Permutation::Reverse => {
                let container = 8u32 << ((rec.extra >> 5) & 3);
                let per = container.checked_div(width.bytes().wrapping_mul(8)).unwrap_or(0);
                if per == 0 {
                    return Err(Refused::Vector);
                }
                Self::all_whole(span, &[rec.rm, rec.rd])?;
                self.load_vector(span, a, rec.rm);
                if per > 1 {
                    let op = match container {
                        64 => Reverse::In64,
                        32 => Reverse::In32,
                        _ => Reverse::In16,
                    };
                    self.push(A64::Reverse { op, lanes: width, rd: a, rn: a });
                }
                self.store_vector(span, a, rec.rd);
                return Ok(());
            }
            Permutation::Unzip | Permutation::Zip if !quad && width == Lanes::D => return Err(Refused::Vector),
            Permutation::Unzip => (Permute::Uzp1, Permute::Uzp2),
            Permutation::Zip => (Permute::Zip1, Permute::Zip2),
            Permutation::Transpose => {
                let registers = if quad { 2 } else { 1 };
                if (rec.rd & 31).abs_diff(rec.rm & 31) < registers || width == Lanes::D {
                    return Err(Refused::Vector);
                }
                (Permute::Trn1, Permute::Trn2)
            }
        };
        Self::all_whole(span, &[rec.rd, rec.rm])?;
        self.load_vector(span, a, rec.rd);
        self.load_vector(span, b, rec.rm);
        // The mistake: each register given the other's lanes.
        let (first, second) = if self.mutated(Mutation::VnPermuteHalves) { (second, first) } else { (first, second) };
        self.push(A64::Permute { op: first, lanes: width, quad, rd: made, rn: a, rm: b });
        self.store_vector(span, made, rec.rd);
        self.push(A64::Permute { op: second, lanes: width, quad, rd: made, rn: a, rm: b });
        self.store_vector(span, made, rec.rm);
        Ok(())
    }

    /// The widening forms: `Neon::Long`'s add, `Neon::Wide`'s and `Neon::MultiplyLong`, each
    /// the host's one instruction on the low halves with the sign the record reads the lanes
    /// with. The last operand of a multiply may be one lane of a D register, spread to every
    /// lane first. The record's lanes are the narrow ones but for VADDW's, which are its wide
    /// operand's.
    fn vector_widen(&mut self, how: Widening, rec: &Record) -> Result<(), Refused> {
        let width = lanes(rec);
        // The mistake: the lanes widened with the other sign.
        let signed = Self::signed(rec) != self.mutated(Mutation::VnWidenSign);
        let pick = |s, u| if signed { s } else { u };
        let (n, m, d) = (V::F0, V::F1, V::F2);
        if how == Widening::AddWide {
            let span = Span::of(rec);
            let narrow = match width {
                Lanes::B => return Err(Refused::Vector),
                Lanes::H => Lanes::B,
                Lanes::S => Lanes::H,
                Lanes::D => Lanes::S,
            };
            Self::all_whole(span, &[rec.rn, rec.rd])?;
            self.load_vector(span, n, rec.rn);
            self.load_vector(Span::D, m, rec.rm);
            self.push(A64::Widen { op: pick(Widen::Saddw, Widen::Uaddw), lanes: narrow, rd: n, rn: n, rm: m });
            self.store_vector(span, n, rec.rd);
            return Ok(());
        }
        if width == Lanes::D {
            return Err(Refused::Vector);
        }
        Self::whole(Span::Q, rec.rd)?;
        self.load_vector(Span::D, n, rec.rn);
        if how != Widening::AddLong && by_one_lane(rec) {
            let index = Self::lane_of_d(rec, width)?;
            self.push(A64::LoadFloat { size: Precision::Double, rt: m, offset: d_offset(rec.rm) });
            self.push(A64::DupLane { lanes: width, rd: m, rn: m, index });
        } else {
            self.load_vector(Span::D, m, rec.rm);
        }
        let (op, into) = match how {
            Widening::AddLong => (pick(Widen::Saddl, Widen::Uaddl), n),
            Widening::Multiply => (pick(Widen::Smull, Widen::Umull), n),
            Widening::MultiplyAdd => (pick(Widen::Smlal, Widen::Umlal), d),
            Widening::MultiplySub => (pick(Widen::Smlsl, Widen::Umlsl), d),
            Widening::AddWide => return Err(Refused::Vector),
        };
        if into == d {
            self.load_vector(Span::Q, d, rec.rd);
        }
        self.push(A64::Widen { op, lanes: width, rd: into, rn: n, rm: m });
        self.store_vector(Span::Q, into, rec.rd);
        Ok(())
    }

    /// The narrowing forms: `Neon::Narrow`'s rounded one and `Neon::SaturatingNarrow`, a Q
    /// register of wide lanes into a D register. The interpreter rounds with the host's rounding
    /// shift by the amount negated, which keeps every bit it needs, and then cuts or clamps;
    /// here an amount of up to the narrow lane's width is the one instruction that does both
    /// (`rshrn`, `sqrshrn`, ...), nought the narrowing alone, and an amount past the narrow
    /// lane's width the rounding shift of the wide lanes and then the narrowing, as the
    /// interpreter has it. The record's lanes are the narrow ones.
    fn vector_narrow(&mut self, how: Narrowing, rec: &Record) -> Result<(), Refused> {
        let narrow = lanes(rec);
        let wide = match narrow {
            Lanes::B => Lanes::H,
            Lanes::H => Lanes::S,
            Lanes::S => Lanes::D,
            Lanes::D => return Err(Refused::Vector),
        };
        let narrow_bits = narrow.bytes().wrapping_mul(8);
        // What it clamps to -- or nothing, a cut -- the shift and the sign it rounds with.
        let (clamp, by, source_signed) = match how {
            Narrowing::Rounded if rec.imm > narrow_bits.wrapping_mul(2) => return Err(Refused::Vector),
            Narrowing::Rounded => (None, rec.imm, Self::signed(rec)),
            Narrowing::Saturating { shifted: false } => match rec.imm {
                1 => (Some((Narrow::Uqxtn, NarrowShift::Uqshrn)), 0, false),
                2 => (Some((Narrow::Sqxtun, NarrowShift::Sqshrun)), 0, true),
                _ => (Some((Narrow::Sqxtn, NarrowShift::Sqshrn)), 0, true),
            },
            Narrowing::Saturating { shifted: true } if rec.imm == 0 || rec.imm > narrow_bits.wrapping_mul(2) => {
                return Err(Refused::Vector);
            }
            Narrowing::Saturating { shifted: true } => match rec.shift_amt {
                0 => (Some((Narrow::Sqxtn, NarrowShift::Sqshrn)), rec.imm, true),
                1 => (Some((Narrow::Uqxtn, NarrowShift::Uqshrn)), rec.imm, false),
                2 => (Some((Narrow::Sqxtun, NarrowShift::Sqshrun)), rec.imm, true),
                _ => return Err(Refused::Vector),
            },
        };
        let (cut, shift_and_cut) = clamp.unwrap_or((Narrow::Xtn, NarrowShift::Shrn));
        Self::whole(Span::Q, rec.rm)?;
        let value = V::F0;
        self.load_vector(Span::Q, value, rec.rm);
        // The mistake: no half added before the shift.
        let round = !self.mutated(Mutation::VnNarrowRound);
        let shift = u8::try_from(by).unwrap_or(u8::MAX);
        match by {
            0 => self.push(A64::Narrow { op: cut, lanes: narrow, rd: value, rn: value }),
            _ if by <= narrow_bits => {
                self.push(A64::NarrowShift { op: shift_and_cut, round, lanes: narrow, shift, rd: value, rn: value });
            }
            _ => {
                self.push(A64::ShiftRight { signed: source_signed, round, lanes: wide, shift, rd: value, rn: value });
                self.push(A64::Narrow { op: cut, lanes: narrow, rd: value, rn: value });
            }
        }
        self.store_vector(Span::D, value, rec.rd);
        Ok(())
    }

    /// VRSHR: `Neon::RoundingShiftRight`, the host's `srshr` or `urshr` by the amount, one to the
    /// lane's width, with the sign the record reads the lanes with.
    fn vector_rounding_shift(&mut self, rec: &Record) -> Result<(), Refused> {
        let span = Span::of(rec);
        let width = lanes(rec);
        if rec.imm == 0 || rec.imm > width.bytes().wrapping_mul(8) {
            return Err(Refused::Vector);
        }
        Self::all_whole(span, &[rec.rm, rec.rd])?;
        let value = V::F0;
        self.load_vector(span, value, rec.rm);
        let round = !self.mutated(Mutation::VnNarrowRound);
        let shift = u8::try_from(rec.imm).unwrap_or(u8::MAX);
        self.push(A64::ShiftRight { signed: Self::signed(rec), round, lanes: width, shift, rd: value, rn: value });
        self.store_vector(span, value, rec.rd);
        Ok(())
    }

    /// VLD2 and VST2 of whole registers: `Neon::Structures`' load and store of structures of
    /// two, sixteen bytes a pass -- two guest accesses of eight, each with its line -- whose
    /// lanes go to the two members' registers by `uzp1` and `uzp2` of a D register's lanes, and
    /// come from them by `zip1` and `zip2`. A pass's two accesses are made before either of its
    /// registers is written, and its registers written before the next pass's accesses, as the
    /// interpreter writes each element as it goes: a fault leaves what the interpreter, running
    /// the record again, writes over. Structures of three and four, lanes of sixty-four bits,
    /// and a list whose registers are not each its own and inside the file, are refused.
    fn vector_structures(&mut self, load: bool, rec: &Record) -> Result<(), Refused> {
        let width = lanes(rec);
        let (members, stride, count) = (rec.shift_type, rec.rs, rec.shift_amt);
        let Ok(first) = u8::try_from(rec.imm) else { return Err(Refused::Vector) };
        if members != 2 || width == Lanes::D || count == 0 || count % 2 != 0 {
            return Err(Refused::Vector);
        }
        let passes = count >> 1;
        let register = |member: u8, pass: u8| first.checked_add(member.checked_mul(stride)?)?.checked_add(pass);
        let mut seen = 0u32;
        for pass in 0..passes {
            for member in 0..2 {
                match register(member, pass) {
                    Some(r) if r < 32 && seen & (1 << r) == 0 => seen |= 1 << r,
                    Some(_) | None => return Err(Refused::Vector),
                }
            }
        }
        let rn = self.read(rec.rn)?;
        let writeback = rec.flags.writeback();
        // The register the base is moved by is read before the base is written.
        let by = if writeback && rec.rm != NO_REGISTER { Some(self.read(rec.rm)?) } else { None };
        // The null page's guard, of the base, which is the lowest address.
        if load {
            self.null_page_guard(rn, None);
        }
        let (low, high, made) = (V::F0, V::F1, V::F2);
        // The mistake: each member to the other's register.
        let swapped = self.mutated(Mutation::VnStructureMembers);
        for pass in 0..passes {
            let (mut one, mut two) = (register(0, pass).unwrap_or(0), register(1, pass).unwrap_or(0));
            if swapped {
                (one, two) = (two, one);
            }
            let at = |emitter: &mut Self, half: u8| {
                let offset = i64::from(pass).wrapping_mul(16).wrapping_add(i64::from(half).wrapping_mul(8));
                if offset == 0 {
                    rn
                } else {
                    emitter.add_const(X::S0, rn, offset);
                    X::S0
                }
            };
            if load {
                let addr = at(self, 0);
                self.guest_float(true, Precision::Double, low, addr);
                let addr = at(self, 1);
                self.guest_float(true, Precision::Double, high, addr);
                self.push(A64::Permute { op: Permute::Uzp1, lanes: width, quad: false, rd: made, rn: low, rm: high });
                self.store_vector(Span::D, made, one);
                self.push(A64::Permute { op: Permute::Uzp2, lanes: width, quad: false, rd: made, rn: low, rm: high });
                self.store_vector(Span::D, made, two);
            } else {
                self.load_vector(Span::D, low, one);
                self.load_vector(Span::D, high, two);
                self.push(A64::Permute { op: Permute::Zip1, lanes: width, quad: false, rd: made, rn: low, rm: high });
                let addr = at(self, 0);
                self.guest_float(false, Precision::Double, made, addr);
                self.push(A64::Permute { op: Permute::Zip2, lanes: width, quad: false, rd: made, rn: low, rm: high });
                let addr = at(self, 1);
                self.guest_float(false, Precision::Double, made, addr);
            }
        }
        if writeback {
            let base = self.write(rec.rn)?;
            match by {
                Some(by) => self.push(A64::SumReg {
                    op: Sum::Add,
                    flags: SetFlags::No,
                    rd: base,
                    rn,
                    rm: by,
                    shift: Shifted::NONE,
                }),
                None => self.add_const(base, rn, i64::from(count).wrapping_mul(8)),
            }
        }
        Ok(())
    }

    /// The end of a block: its count of itself, the ways out, the way back to the loop, and the
    /// runs of words joined in `body` behind its two entries, the loop's and a link's.
    ///
    /// What the block answers is sixty-four bits. A way out to an address answers what it
    /// loads from behind the block's words: the address, the low word and nothing above it,
    /// until a JIT writes there where it keeps the way out. A destination a register held
    /// by which the set is chosen is the low word whole, bit 0 and all, under [`BY_VALUE`]:
    /// every word the emitter computes is thirty-two bits with nought above them, so the
    /// mark is one instruction. Where there are two ways out one test chooses between them.
    ///
    /// The block counts itself on the way: its `records` and `pairs` into the state's counts
    /// and out of what is left, once where it leaves at its end every time, and where it goes
    /// round (`turning`) by what is left -- see the top of the file. Answers where the turn is
    /// among the words, and where the entries and the ways out are.
    fn epilogue(
        &mut self,
        exit: Exit,
        made: &Stretch,
        start: u32,
        turning: Option<Turning>,
    ) -> (Option<Round>, Layout) {
        let Stretch { records, shape, end, .. } = *made;
        let pairs = shape.pairs;
        // Where the last record was a compare of floating point the guest's flags are parked:
        // back before anything reads them.
        if core::mem::take(&mut self.state.parked) {
            self.push(A64::MsrNzcv { rt: X::S2 });
        }
        // Order matters two ways here. The destination register is parked in a scratch one,
        // because a conditional exit's own destination register is the other scratch. Only
        // then is the condition made into a value.
        let condition = match exit {
            Exit::If { cond, .. } | Exit::RegIf { cond, .. } => Some(cond),
            Exit::To(_) | Exit::Reg(..) | Exit::Zero { .. } => None,
        };
        if condition.is_some() {
            self.flags_to_host();
        }
        let length = narrow(records);
        self.literals.clear();
        self.to_leave.clear();
        let turned = turning.map(|turn| self.turn(exit, turn));
        let parked = !self.mutated(Mutation::ParkOrder);
        let park = |emitter: &mut Self, reg: X| {
            if reg != X::S1 && parked {
                emitter.push(A64::mov(X::S1, reg));
                X::S1
            } else {
                reg
            }
        };
        let exit = match exit {
            Exit::Reg(reg, interwork) => Exit::Reg(park(self, reg), interwork),
            Exit::RegIf { cond, reg, otherwise } => Exit::RegIf { cond, reg: park(self, reg), otherwise },
            Exit::Zero { reg, nonzero, taken, otherwise } => {
                Exit::Zero { reg: park(self, reg), nonzero, taken, otherwise }
            }
            Exit::To(_) | Exit::If { .. } => exit,
        };
        if let Some(cond) = condition {
            let set = self.cset(X::S2, cond);
            self.push(set);
        }

        // The block's count of itself, where it leaves at its end every time: no register is
        // held in `S0` here, and the state is at hand.
        if turning.is_none() {
            self.counted(Count::Steps, length);
            if pairs != 0 {
                self.counted(Count::FusedPairs, narrow(pairs));
            }
            self.push(A64::CountImm { op: Sum::Sub, rd: X::LEFT, rn: X::LEFT, imm12: length });
        }

        // The ways out: one, or one each way of what the last record asks. The guest's
        // registers are in their homes and its flags in the host's NZCV, and the state has
        // the block counted and what is left: so a way out to an address can as well go to
        // the next block's words, which find everything where they would have put it, as
        // back to the loop, which the way back below stores everything for.
        let goes_on = shape.falls.then_some(end);
        let own = turning.is_some().then_some(start);
        let mut leaves = [None; 2];
        match exit {
            Exit::To(next) => leaves[0] = Some(self.way(next, goes_on, own)),
            Exit::Reg(reg, interwork) => leaves[0] = self.by_value(reg, interwork, goes_on.is_some()),
            Exit::If { taken, otherwise, .. } => {
                let at = self.body.len();
                self.push(A64::BranchIfNotZero { rt: X::S2, words: 0 });
                leaves[0] = Some(self.way(otherwise, goes_on, own));
                self.lands(at, |words| A64::BranchIfNotZero { rt: X::S2, words });
                leaves[1] = Some(self.way(taken, goes_on, own));
            }
            Exit::RegIf { reg, otherwise, .. } => {
                let at = self.body.len();
                self.push(A64::BranchIfNotZero { rt: X::S2, words: 0 });
                leaves[0] = Some(self.way(otherwise, goes_on, own));
                self.lands(at, |words| A64::BranchIfNotZero { rt: X::S2, words });
                leaves[1] = self.by_value(reg, Interwork::ByValue, goes_on.is_some());
            }
            Exit::Zero { reg, nonzero, taken, otherwise } => {
                let at = self.body.len();
                let asks = move |words: i32| match nonzero {
                    true => A64::BranchIfNotZero { rt: reg, words },
                    false => A64::BranchIfZero { rt: reg, words: words.cast_unsigned() },
                };
                self.push(asks(0));
                leaves[0] = Some(self.way(otherwise, goes_on, own));
                self.lands(at, asks);
                leaves[1] = Some(self.way(taken, goes_on, own));
            }
        }

        // The way back to the loop, which every way out that does not go on into another
        // block comes to, with what it answers in `S0`; and so does the way in by a link
        // where the block is not entered. The branches to it are pointed at it here.
        let leave = self.body.len();
        self.way_back();
        let leave_end = self.body.len();
        let branches = std::mem::take(&mut self.to_leave);
        for &at in &branches {
            let words = i32::try_from(leave.saturating_sub(at)).unwrap_or(i32::MAX);
            if let Some(word) = self.body.get_mut(at) {
                *word = A64::B { words }.encode();
            }
        }
        self.to_leave = branches;
        self.to_leave.clear();

        // Behind the ways out, a word a null-page guard: the load from the host's address
        // nought that its branch goes to, with the scratch register the branch found empty. Its
        // line is the load's own, so the fault is put back to the record the load is in. They
        // are behind every access of the body and in the guards' order, so the lines stay in
        // the order of their words.
        let guards = std::mem::take(&mut self.guards);
        for &(branch, began) in &guards {
            let at = self.body.len();
            let words = u32::try_from(at.saturating_sub(branch)).unwrap_or(u32::MAX);
            if let Some(word) = self.body.get_mut(branch) {
                *word = A64::BranchIfZero { rt: X::S2, words }.encode();
            }
            let Began { bytes, written, before, flags } = began;
            let word = narrow(u32::try_from(at).unwrap_or(u32::MAX));
            self.accesses.push(AccessLine { word, bytes, written, before, flags });
            self.push(A64::HostNull { rt: X::S2 });
        }
        // The list is the emitter's to fill again, with the room it has.
        self.guards = guards;
        self.guards.clear();

        // And last of all the sixty-four bits each load of them asked for, which no word of
        // the block falls into: a way out ends in a branch, and the way back in a return.
        let literals = std::mem::take(&mut self.literals);
        let kept = self.body.len();
        for (number, &(load, rt, bits)) in literals.iter().enumerate() {
            let at = kept.saturating_add(number.saturating_mul(2));
            let words = u32::try_from(at.saturating_sub(load)).unwrap_or(u32::MAX);
            if let Some(word) = self.body.get_mut(load) {
                *word = A64::LoadLiteral { rt, words }.encode();
            }
            let [b0, b1, b2, b3, b4, b5, b6, b7] = bits.to_le_bytes();
            self.body.push(u32::from_le_bytes([b0, b1, b2, b3]));
            self.body.push(u32::from_le_bytes([b4, b5, b6, b7]));
        }
        // Which word a load's bits begin at, by which load of the block it was.
        let kept_at =
            |number: u16| narrow(u32::try_from(kept).unwrap_or(u32::MAX)).saturating_add(number.saturating_mul(2));
        self.literals = literals;
        self.literals.clear();

        // In front of everything, the word the way in by a link leaves by where the block is
        // not entered: a branch to the way back, which stores what the block before left in
        // the homes and returns what that block left in `S0` -- the way out it took, answered
        // as that block would have answered it. Then the loop's entry, then the way in by a
        // link, which goes on into the words both come to.
        let mut front = vec![A64::B { words: 0 }.encode()];
        let entry = front.len();
        // The loop's entry asks FPSCR's length and stride, where the block asks at all, and
        // with either set answers that the block was not entered, before anything is changed;
        // of a block with NEON's float arithmetic in it, the mode as well, which is to be
        // ARMv7's standard value; and of a block with anything FPCR answers, that the mode is
        // in FPCR and not pending. One question, of whichever of the three the block asks.
        // Then it pushes the callee-saved registers the homes take, loads every guest register
        // into its home and the guest's flags into the host's NZCV: the state is the guest's
        // here, and nothing of it is in the host's. The mistake is the flags left as the loop
        // left the host's.
        let (mask, standard) = self.question();
        if mask != 0 {
            front.extend(
                [
                    A64::LoadWord { rt: X::S0, offset: FPSCR_OFFSET },
                    A64::MovZ { rd: X::S1, imm16: mask, half: Half::Low },
                    A64::Logical {
                        op: Logic::And,
                        invert: Invert::No,
                        rd: X::S0,
                        rn: X::S1,
                        rm: X::S0,
                        shift: Shifted { kind: Shift::Lsr, amount: 16 },
                    },
                ]
                .map(A64::encode),
            );
            if standard != 0 {
                front.push(A64::CountImm { op: Sum::Sub, rd: X::S0, rn: X::S0, imm12: standard }.encode());
            }
            front.extend([A64::BranchIfZero { rt: X::S0, words: 3 }, A64::AnswerNotEntered, A64::Ret].map(A64::encode));
        }
        front.extend(SAVED.chunks(2).filter_map(|pair| match *pair {
            [a, b] => Some(A64::PushPair { a, b }.encode()),
            _ => None,
        }));
        front.extend(home_pairs().map(|(guest, homes)| match homes {
            (rt, Some(rt2)) => A64::LoadRegPair { rt, rt2, guest }.encode(),
            (rt, None) => A64::LoadReg { rt, guest }.encode(),
        }));
        if !self.mutated(Mutation::EntryFlags) {
            front.push(A64::LoadFlags { rt: X::S0 }.encode());
            front.extend(gathered().map(A64::encode));
        }
        let over = front.len();
        front.push(A64::B { words: 0 }.encode());
        // The way in by a link asks what the loop asks before it enters a block -- that what
        // is left of the slice is enough for the block's records -- and, of a block that asks
        // FPSCR, that too, before anything is counted or changed; it uses the two scratch
        // registers that are not `S0`. Then the entry is counted, in the state's tally, and the
        // words go on into the ones the loop's entry comes to. The mistake is the test of what
        // is left one instruction short.
        let linked = front.len();
        let back = |from: usize| i32::try_from(from).unwrap_or(i32::MAX).wrapping_neg();
        let short = u16::from(self.mutated(Mutation::LinkLeft));
        front
            .push(A64::CountImm { op: Sum::Sub, rd: X::S1, rn: X::LEFT, imm12: length.saturating_sub(short) }.encode());
        front.push(A64::LeaveIfNegative { rt: X::S1, words: back(front.len()) }.encode());
        if mask != 0 {
            front.extend(
                [
                    A64::LoadWord { rt: X::S1, offset: FPSCR_OFFSET },
                    A64::MovZ { rd: X::S2, imm16: mask, half: Half::Low },
                    A64::Logical {
                        op: Logic::And,
                        invert: Invert::No,
                        rd: X::S1,
                        rn: X::S2,
                        rm: X::S1,
                        shift: Shifted { kind: Shift::Lsr, amount: 16 },
                    },
                ]
                .map(A64::encode),
            );
            if standard != 0 {
                front.push(A64::CountImm { op: Sum::Sub, rd: X::S1, rn: X::S1, imm12: standard }.encode());
            }
            front.push(A64::BranchIfNotZero { rt: X::S1, words: back(front.len()) }.encode());
        }
        front.extend(
            [
                A64::LoadCount { rt: X::S1, count: Count::Linked },
                A64::CountImm { op: Sum::Add, rd: X::S1, rn: X::S1, imm12: 1 },
                A64::StoreCount { rt: X::S1, count: Count::Linked },
            ]
            .map(A64::encode),
        );
        // Where the block counts itself a block at a time: the load of where its count of
        // these entries is, pointed at its bits once it is known how far off they are.
        let counted = self.counts.then(|| {
            let load = front.len();
            front.extend(
                [
                    A64::LoadLiteral { rt: X::S1, words: 0 },
                    A64::MovZ { rd: X::S2, imm16: 1, half: Half::Low },
                    A64::AddAtomic { rs: X::S2, rn: X::S1 },
                ]
                .map(A64::encode),
            );
            let at = self.body.len();
            self.body.push(0);
            self.body.push(0);
            (load, at)
        });
        // Both entries come to here: the loop's over the way in by a link.
        let joined = front.len();
        if let Some(word) = front.get_mut(over) {
            *word = A64::B { words: i32::try_from(joined.saturating_sub(over)).unwrap_or(i32::MAX) }.encode();
        }
        // And last in front of the body, where the block goes round: what is done once, before
        // the first turn. What was left of the slice as the block was entered goes to the
        // state, for the way out and for a fault; and the register is from here on what will
        // be left after the turn under way. The mistake is a turn counted one instruction
        // short.
        if turning.is_some() {
            let short = u16::from(self.mutated(Mutation::TurnLeft));
            front.push(A64::StoreCount { rt: X::LEFT, count: Count::TurnsFrom }.encode());
            front.push(
                A64::CountImm { op: Sum::Sub, rd: X::LEFT, rn: X::LEFT, imm12: length.saturating_sub(short) }.encode(),
            );
        }
        let before = self.body.len();
        drop(self.body.splice(0..0, front.iter().copied()));
        // The accesses are that many words further on, and so are the turn, the ways out and
        // the way back, which the first word goes to.
        let moved = narrow(u32::try_from(self.body.len().saturating_sub(before)).unwrap_or(u32::MAX));
        for line in &mut self.accesses {
            line.word = line.word.saturating_add(moved);
        }
        let further = |word: usize| narrow(u32::try_from(word).unwrap_or(u32::MAX)).saturating_add(moved);
        if let Some(word) = self.body.first_mut() {
            *word = A64::B { words: i32::from(further(leave)) }.encode();
        }
        let entries = counted.map(|(load, at)| {
            let at = further(at);
            let words = u32::from(at).saturating_sub(u32::try_from(load).unwrap_or(u32::MAX));
            if let Some(word) = self.body.get_mut(load) {
                *word = A64::LoadLiteral { rt: X::S1, words }.encode();
            }
            at
        });
        let placed = |leave: Leave| Leave {
            how: leave.how,
            literal: kept_at(leave.literal).saturating_add(moved),
            branch: leave.branch.map(|branch| branch.saturating_add(moved)),
        };
        let round = turned.map(|Turned { back, undone, .. }| Round {
            top: moved,
            back: back.saturating_add(moved),
            undone: undone.saturating_add(moved),
        });
        let layout = Layout {
            linked: narrow(u32::try_from(linked).unwrap_or(u32::MAX)),
            entry: narrow(u32::try_from(entry).unwrap_or(u32::MAX)),
            joined: narrow(u32::try_from(joined).unwrap_or(u32::MAX)),
            back: further(leave),
            back_end: further(leave_end),
            leaves: leaves.map(|leave| leave.map(placed)),
            entries,
            turns: turned.and_then(|turned| turned.count).map(|number| kept_at(number).saturating_add(moved)),
        };
        (round, layout)
    }

    /// The way back to the loop: every guest register stored from its home, the guest's flags
    /// from the host's NZCV, a byte each, the callee-saved registers the loop's entry pushed
    /// popped, and what is in `S0` answered. The mistakes are a pair popped the other way
    /// round, and the registers stored after the pops, when the last three homes hold what the
    /// loop had in them.
    fn way_back(&mut self) {
        let pops = |emitter: &mut Self| {
            for pair in SAVED.chunks(2).rev() {
                if let [a, b] = *pair {
                    emitter.push(match emitter.mutated(Mutation::PairOrder) {
                        true => A64::PopPair { a: b, b: a },
                        false => A64::PopPair { a, b },
                    });
                }
            }
        };
        let late = self.mutated(Mutation::LeaveOrder);
        if late {
            pops(self);
        }
        for (guest, homes) in home_pairs() {
            self.push(match homes {
                (rt, Some(rt2)) => A64::StoreRegPair { rt, rt2, guest },
                (rt, None) => A64::StoreReg { rt, guest },
            });
        }
        for (cond, flag) in [(Cond::Mi, Flag::N), (Cond::Eq, Flag::Z), (Cond::Cs, Flag::C), (Cond::Vs, Flag::V)] {
            let set = self.cset(X::S1, cond);
            self.push(set);
            self.push(A64::StoreFlag { rt: X::S1, flag });
        }
        if !late {
            pops(self);
        }
        self.push(A64::MoveWhole { rd: X::CPU, rm: X::S0 });
        self.push(A64::Ret);
    }

    /// A branch to the way back to the loop, pointed at it once it is there.
    fn back_to_the_loop(&mut self) {
        self.to_leave.push(self.body.len());
        self.push(A64::B { words: 0 });
    }

    /// Points the branch at `at`, which was pushed with nowhere to go, at the word that comes
    /// next.
    fn lands(&mut self, at: usize, branch: impl FnOnce(i32) -> A64) {
        let words = i32::try_from(self.body.len().saturating_sub(at)).unwrap_or(i32::MAX);
        if let Some(word) = self.body.get_mut(at) {
            *word = branch(words).encode();
        }
    }

    /// A load of sixty-four bits the block keeps behind its words, which are `bits` as made:
    /// answers which load of the block it is. Where the bits are is known when the block's
    /// end is written, and the load is pointed at them then.
    fn literal(&mut self, rt: X, bits: u64) -> u16 {
        let number = narrow(u32::try_from(self.literals.len()).unwrap_or(u32::MAX));
        self.literals.push((self.body.len(), rt, bits));
        self.push(A64::LoadLiteral { rt, words: 0 });
        number
    }

    /// A way out to an address: what it answers into `S0`, the branch a link is written
    /// over, and the branch to the way back to the loop, which the first goes to as made.
    /// What it answers is the address, until a JIT writes there where it keeps the way out
    /// ([`A_WAY`]).
    ///
    /// `goes_on` is the address after the block's last record where the line goes on there,
    /// and a way out to it falls into that record; any other is a branch, whose arrival
    /// takes the set the branch names and leaves the state's note of it at nought -- which
    /// is written here, since a link goes round the arrival. (Back in the loop the note is
    /// written again before the arrival reads it.) `own` is the block's own first record
    /// where the block goes round: its way out there, with less left than a turn, is never
    /// linked, and has no branch.
    fn way(&mut self, next: u32, goes_on: Option<u32>, own: Option<u32>) -> Leave {
        let falls = goes_on == Some(next);
        let links = own != Some(next);
        if links && !falls {
            self.push(A64::StoreByte { rt: X::ZR, offset: WANT_OFFSET });
        }
        let literal = self.literal(X::S0, u64::from(next));
        let branch = links.then(|| {
            let at = narrow(u32::try_from(self.body.len()).unwrap_or(u32::MAX));
            self.push(A64::B { words: 1 });
            at
        });
        self.back_to_the_loop();
        Leave { how: Leaves::To { next, falls }, literal, branch }
    }

    /// The way out by what a register holds: the value under [`BY_VALUE`], bit 0 and all
    /// where that is the instruction set, into `S0` for the way back to the loop. Where the
    /// loop needs more than the value -- the
    /// line goes on past the block (`goes_on`), or bit 0 is no set -- the block says which
    /// way out this is in its own word of the state, through `S2`, and marks the value
    /// [`SEE_WAY`]; answers that way out, if so.
    ///
    /// The mistake is a value handed back as an address is: its bit 0 on it, and nothing
    /// that says it is the set.
    fn by_value(&mut self, reg: X, interwork: Interwork, goes_on: bool) -> Option<Leave> {
        let told_apart = !self.mutated(Mutation::Bit0);
        let interworks = interwork == Interwork::ByValue && told_apart;
        // Where the value is all the loop needs -- bit 0 of it the set, and no record the
        // line goes on to -- and the block is a JIT's that has a table of arrivals, the
        // block asks the table itself.
        if let (true, false, Some(cell)) = (interworks, goes_on, self.probes) {
            self.probe(reg, cell);
            return None;
        }
        let leave = (goes_on || !interworks).then(|| {
            let literal = self.literal(X::S2, 0);
            self.push(A64::StoreCount { rt: X::S2, count: Count::TurnsFrom });
            Leave { how: Leaves::Value { interworks }, literal, branch: None }
        });
        self.push(A64::mov(X::S0, reg));
        if interwork == Interwork::No && told_apart {
            self.push(A64::bfi(X::S0, X::ZR, 0, 1));
        }
        self.push(A64::MarkByValue { rd: X::S0 });
        if leave.is_some() {
            self.push(A64::MarkSeeWay { rd: X::S0 });
        }
        self.back_to_the_loop();
        leave
    }

    /// The way out by what a register holds, of a block that asks the table of arrivals:
    /// what an arrival at the value would be answered with, read as the loop reads it
    /// (`crate::arrivals`), and a branch into the block found.
    ///
    /// What the block would answer the loop is made first, in `S0`: the value under
    /// [`BY_VALUE`], and under [`PROBED`]. Then the cell that names the table, the table's
    /// mask, the slot of the value's address; with nothing shown there, the answer. What is
    /// shown is what was made of a record, whose first three words are its door: the address
    /// with bit 0 the instruction set, which is the value itself where a block is to be
    /// followed -- the set a `bx` names is the bit, and the arrival would hold the record to
    /// it; where the records of its image begin, which has to be where this interpreter's
    /// cached image's do, as the arrival reads that image's map and no other; and the
    /// block's entry for links. With either not so, the answer.
    ///
    /// Where a block is found the state is left as the arrival would have left it -- the
    /// note of the set at nought -- the tally's count of these is added to, the answer is
    /// marked [`PROBE_HIT`], and the block is entered where a link enters it, with the guest's
    /// registers in their homes and its flags in the host's NZCV, as a link leaves them: it
    /// asks what the loop asks before it enters a block, counts itself, and where it is not
    /// to be entered goes back to the loop with what is in `S0`, as this block would have
    /// with nothing found. The loop then finds the mark and takes the count back. Nothing
    /// here touches the host's flags: two words are told apart by their difference and a
    /// branch where it is not nought.
    ///
    /// The words read memory another thread may be writing: the cell, where a switch is
    /// thrown, and a slot, where a door is shown or taken out. Each is one aligned word,
    /// read once; what a slot names is whole before the slot names it and is never changed
    /// or freed while the JIT lives. So a block finds a door that was right when it was
    /// shown, or none.
    fn probe(&mut self, reg: X, cell: u64) {
        if reg != X::S1 {
            self.push(A64::mov(X::S1, reg));
        }
        self.push(A64::mov(X::S0, X::S1));
        self.push(A64::MarkByValue { rd: X::S0 });
        self.push(A64::MarkProbed { rd: X::S0 });
        self.literal(X::P0, cell);
        self.push(A64::LoadAt { rt: X::P0, rn: X::P0, offset: 0 });
        self.push(A64::LoadAt { rt: X::S2, rn: X::P0, offset: 0 });
        self.push(A64::AndHalved { rd: X::S2, rn: X::S2, rm: X::S1 });
        self.push(A64::AddScaled { rd: X::P0, rn: X::P0, rm: X::S2 });
        self.push(A64::LoadAt { rt: X::P0, rn: X::P0, offset: 8 });
        let nothing = self.body.len();
        self.push(A64::BranchIfNought { rt: X::P0, words: 0 });
        self.push(A64::LoadAt { rt: X::S2, rn: X::P0, offset: Door::KEY });
        self.push(A64::EorWhole { rd: X::S2, rn: X::S2, rm: X::S1 });
        let another = self.body.len();
        self.push(A64::BranchIfSome { rt: X::S2, words: 0 });
        // The value is in `S0` from here on, under its marks, and `S1` is free.
        self.push(A64::LoadAt { rt: X::S1, rn: X::P0, offset: Door::IMAGE });
        self.push(A64::LoadAt { rt: X::S2, rn: X::CPU, offset: CODE_OFFSET });
        self.push(A64::EorWhole { rd: X::S1, rn: X::S1, rm: X::S2 });
        let elsewhere = self.body.len();
        self.push(A64::BranchIfSome { rt: X::S1, words: 0 });
        // A block to go on into.
        self.push(A64::StoreByte { rt: X::ZR, offset: WANT_OFFSET });
        self.push(A64::LoadCount { rt: X::S1, count: Count::Probed });
        self.push(A64::CountImm { op: Sum::Add, rd: X::S1, rn: X::S1, imm12: 1 });
        self.push(A64::StoreCount { rt: X::S1, count: Count::Probed });
        self.push(A64::MarkHit { rd: X::S0 });
        self.push(A64::LoadAt { rt: X::S1, rn: X::P0, offset: Door::LINKED });
        self.push(A64::BranchTo { rn: X::S1 });
        // None: back to the loop, with the answer.
        let back = self.body.len();
        let over = |from: usize| u32::try_from(back.saturating_sub(from)).unwrap_or(u32::MAX);
        if let Some(word) = self.body.get_mut(nothing) {
            *word = A64::BranchIfNought { rt: X::P0, words: over(nothing) }.encode();
        }
        if let Some(word) = self.body.get_mut(another) {
            *word = A64::BranchIfSome { rt: X::S2, words: over(another) }.encode();
        }
        if let Some(word) = self.body.get_mut(elsewhere) {
            *word = A64::BranchIfSome { rt: X::S1, words: over(elsewhere) }.encode();
        }
        self.back_to_the_loop();
    }

    /// Adds `by` to a count of the state, through `S0`.
    fn counted(&mut self, count: Count, by: u16) {
        self.push(A64::LoadCount { rt: X::S0, count });
        self.push(A64::CountImm { op: Sum::Add, rd: X::S0, rn: X::S0, imm12: by });
        self.push(A64::StoreCount { rt: X::S0, count });
    }

    /// The turn of a block that goes round, and behind it the block's count of itself on its
    /// way out: see the top of the file. Answers which words of the body are the branch back
    /// and where that branch goes when the turn is undone.
    ///
    /// The guest's flags are where every turn begins with them, and where they are the
    /// host's no word here touches them: the block's end, which comes next, reads the branch's
    /// condition again.
    fn turn(&mut self, exit: Exit, turn: Turning) -> Turned {
        let Turning { records, pairs } = turn;
        let length = narrow(records);
        // The branch's own answer first: not taken, the block leaves for the address after it.
        let leaves = match exit {
            Exit::If { cond, .. } => {
                let at = self.body.len();
                self.push(A64::BranchIf { cond: cond.inverted(), words: 0 });
                Some((at, cond))
            }
            Exit::To(_) | Exit::Reg(..) | Exit::RegIf { .. } | Exit::Zero { .. } => None,
        };
        // What will be left after one turn more; with less than nought, over the branch; and
        // round. The branch is a `b` and nothing else, so that it can be written over with
        // another while a thread is in the block.
        self.push(A64::CountImm { op: Sum::Sub, rd: X::LEFT, rn: X::LEFT, imm12: length });
        self.push(A64::LeaveIfNegative { rt: X::LEFT, words: 2 });
        let back = self.body.len();
        self.push(A64::B { words: i32::try_from(back).unwrap_or(i32::MAX).wrapping_neg() });
        // Less is left than a turn runs: that the block left so is counted, and it leaves for
        // its own first record.
        self.counted(Count::TurnsCut, 1);
        // Here too where the turn is undone, which is not counted: what is left is as it was
        // before the turn that is not taken.
        let undone = self.body.len();
        self.push(A64::CountImm { op: Sum::Add, rd: X::LEFT, rn: X::LEFT, imm12: length });
        if let Some((at, cond)) = leaves {
            let words = u32::try_from(self.body.len().saturating_sub(at)).unwrap_or(u32::MAX);
            if let Some(branch) = self.body.get_mut(at) {
                *branch = A64::BranchIf { cond: cond.inverted(), words }.encode();
            }
        }
        // On the way out, either way. The instructions the turns ran are what was left as the
        // block was entered less what is left now; the turns are those by the block's length.
        self.push(A64::LoadCount { rt: X::S0, count: Count::TurnsFrom });
        self.push(A64::CountReg { op: Sum::Sub, rd: X::S0, rn: X::S0, rm: X::LEFT });
        self.push(A64::LoadCount { rt: X::S1, count: Count::Steps });
        self.push(A64::CountReg { op: Sum::Add, rd: X::S1, rn: X::S1, rm: X::S0 });
        self.push(A64::StoreCount { rt: X::S1, count: Count::Steps });
        self.push(A64::MovZ { rd: X::S1, imm16: length, half: Half::Low });
        self.push(A64::CountDiv { rd: X::S0, rn: X::S0, rm: X::S1 });
        // The turns after the first, which was counted where the block was entered.
        self.push(A64::LoadCount { rt: X::S1, count: Count::Turns });
        self.push(A64::CountReg { op: Sum::Add, rd: X::S1, rn: X::S1, rm: X::S0 });
        self.push(A64::CountImm { op: Sum::Sub, rd: X::S1, rn: X::S1, imm12: 1 });
        self.push(A64::StoreCount { rt: X::S1, count: Count::Turns });
        // And for a JIT that counts what runs, to the block's own count of them.
        let count = self.counts.then(|| {
            let number = self.literal(X::S1, 0);
            self.push(A64::CountImm { op: Sum::Sub, rd: X::S2, rn: X::S0, imm12: 1 });
            self.push(A64::AddAtomic { rs: X::S2, rn: X::S1 });
            number
        });
        match pairs {
            0 => {}
            1 => {
                self.push(A64::LoadCount { rt: X::S1, count: Count::FusedPairs });
                self.push(A64::CountReg { op: Sum::Add, rd: X::S1, rn: X::S1, rm: X::S0 });
                self.push(A64::StoreCount { rt: X::S1, count: Count::FusedPairs });
            }
            pairs => {
                self.push(A64::MovZ { rd: X::S1, imm16: narrow(pairs), half: Half::Low });
                self.push(A64::CountMul { rd: X::S0, rn: X::S0, rm: X::S1 });
                self.push(A64::LoadCount { rt: X::S1, count: Count::FusedPairs });
                self.push(A64::CountReg { op: Sum::Add, rd: X::S1, rn: X::S1, rm: X::S0 });
                self.push(A64::StoreCount { rt: X::S1, count: Count::FusedPairs });
            }
        }
        let word = |at: usize| narrow(u32::try_from(at).unwrap_or(u32::MAX));
        Turned { back: word(back), undone: word(undone), count }
    }
}

/// Where the turn of a block that goes round is in its body, while its end is written: the
/// branch back, where that goes when the turn is undone, and which load of the block is of
/// where its turns are counted, for a JIT that counts what runs.
#[derive(Clone, Copy)]
struct Turned {
    back: u16,
    undone: u16,
    count: Option<u16>,
}

/// The guest's registers by the words that load and store them: each pair of neighbours from
/// r0 on, with their homes, and r14 alone.
fn home_pairs() -> impl Iterator<Item = (Guest, (X, Option<X>))> {
    let homes = Homes;
    Guest::all().filter(|guest| guest.number() % 2 == 0).map(move |guest| {
        let next = Guest::new(guest.number().wrapping_add(1)).map(|next| homes.home(next));
        (guest, (homes.home(guest), next))
    })
}

/// The words that make the host's NZCV of four flag bytes in `S0`, N lowest: the guest's own, or
/// FPSCR's. The four bytes are one aligned word; they are gathered into NZCV's nibble. Only bits
/// 0, 8, 16 and 24 can be set, so the junk the shifted ORs drag along lands above bit 3 and the
/// field extract discards it.
const fn gathered() -> [A64; 6] {
    const fn or(amount: u8) -> A64 {
        A64::Logical {
            op: Logic::Orr,
            invert: Invert::No,
            rd: X::S1,
            rn: X::S1,
            rm: X::S0,
            shift: Shifted { kind: Shift::Lsr, amount },
        }
    }
    [A64::lsl(X::S1, X::S0, 3), or(6), or(15), or(24), A64::ubfiz(X::S1, X::S1, 28, 4), A64::MsrNzcv { rt: X::S1 }]
}

/// Whether a record is the compare the interpreter answers with a conditional branch after it,
/// and whether one is the branch: asked of the form, which is where an opcode is read.
fn is_compare(rec: &Record) -> bool {
    rec.opcode().is_some_and(|op| form(op) == Form::Arith(Arith::Cmp))
}

fn is_branch(rec: &Record) -> bool {
    rec.opcode().is_some_and(|op| form(op) == Form::Branch)
}

/// The field a record of UBFX, SBFX, BFI or BFC names -- its lowest bit and how many bits it is,
/// the low two bytes of the record's constant -- where it is one of a register's: at least a
/// bit, and none past the thirty-second. A field that is not, which no encoding names, the
/// interpreter answers with nought or with nothing written (`ios32_interpreter`'s
/// `bit_field_extract` and `bit_field_write`).
fn field_of(rec: &Record) -> Option<(u8, u8)> {
    let [lsb, width, ..] = rec.imm.to_le_bytes();
    (width != 0 && u32::from(lsb).saturating_add(u32::from(width)) <= 32).then_some((lsb, width))
}

/// Whether a record's immediate operand two leaves a carry: a rotated constant that is not an
/// address the image's builder resolved -- or a byte its encoding rotated all the same, which the
/// lowering says as a rotation of it (`ios32_lower`'s `byte_rotated`).
fn constant_leaves_a_carry(rec: &Record) -> bool {
    !rec.flags.absolute()
        && (immediate_is_rotated(rec.imm, rec.flags.thumb())
            || (rec.shift_type == 3 && rec.shift_amt != 0 && answers::iphone()))
}

const fn low12(value: u64) -> u16 {
    (value & 0xFFF) as u16
}

const fn low16(value: u32) -> u16 {
    (value & 0xFFFF) as u16
}

/// A count that a block's limits keep within sixteen bits -- a block's words, the bytes of its
/// records -- as sixteen: one past them all, which no word of a block is at, if it ever were not.
fn narrow(value: u32) -> u16 {
    u16::try_from(value).unwrap_or(u16::MAX)
}

/// And one they keep within eight: the records of a block.
fn narrowest(value: u32) -> u8 {
    u8::try_from(value).unwrap_or(u8::MAX)
}

/// The low word. What is passed is a record's 32-bit constant or the negation of one.
const fn low32(value: u64) -> u32 {
    value as u32
}
