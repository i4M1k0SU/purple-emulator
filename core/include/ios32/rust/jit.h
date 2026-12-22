// The Rust core's C ABI: the JIT.
//
// Only a library built with the Cargo feature `jit` has these: build/m32run-jit
// links it, and the app built with IOS32_JIT=1. The app as the project builds
// it and m32run link the library without them. See docs/architecture.md.
//
// The JIT is rust/crates/ios32-jit. Its emitter is a function here: records in
// through a callback, a block's words out through another, which m32run-jit
// --jit-diff holds to the record of them (tests/frozen/jit.txt). And the
// JIT that runs is an Ios32Jit, which ios32::Jit owns and hands an
// Ios32JitHost: the code buffer is the host's, and this library never maps
// memory nor writes into what it runs. It runs a slice of an interpreter
// where ios32_interpreter_run would have, over the same Ios32Interpreter; and
// a guest fault inside a block, which leaves that call by the host's jump, is
// put back to the record it was in by ios32_jit_recover.
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "ios32/rust/interpreter.h"

#ifdef __cplusplus
extern "C" {
#endif

// The version of the JIT's part of the ABI.
uint32_t ios32_jit_abi_version(void);

// The record (an ios32::Record, sixteen bytes) at a guest address, or null, and
// in *follows whether the instruction after it is fallen into from it: a block
// is a stretch of one straight line. The record is read before the next call
// and not kept.
typedef const void* (*Ios32JitFetch)(void* ctx, uint32_t pc, uint32_t* follows);
// A block's words, lent for the length of the call.
typedef void (*Ios32JitWords)(void* ctx, const uint32_t* words, size_t count);

// In Ios32JitBlock: no record was declined.
#define IOS32_JIT_NOTHING_DECLINED 0xFFFFu

// What a block came to.
typedef struct Ios32JitBlock {
    // Records in the block. Nought is no block, and no words.
    uint32_t records;
    // Of its words, the loads of the guest's registers on the loop's entry,
    // and their stores on the way back to the loop.
    uint32_t loads;
    uint32_t stores;
    // The opcode's number in the record that ended the block because the
    // emitter would not take it, and why (ios32_jit_refusal names it); both
    // IOS32_JIT_NOTHING_DECLINED where no record did.
    uint16_t declined;
    uint16_t reason;
    // Where the block goes round inside itself, where its last record
    // branches to its first: which of its words a turn begins at, and which is
    // the one word that branches back to it. Both nought where it does not.
    uint16_t round_top;
    uint16_t round_back;
    // Which of its words the block is entered at -- the function below -- and
    // which a link from another block enters it at, which asks for itself
    // what the caller of the first has asked: that what is left of the slice
    // is enough for the block's records.
    uint16_t entry;
    uint16_t linked;
    // How many of its ways out are to an address by a branch a link may be
    // written over.
    uint16_t links;
} Ios32JitBlock;

// What a block answers, called at its word `entry` with the state, what is
// left of the slice in instructions and the guest window's base -- two words,
// the second what is left then, which is what it was handed less the
// instructions the block ran (it has added those to the state's count
// itself). The first: an address a record named, in the low word; under
// IOS32_JIT_BY_VALUE what a register held, whose bit 0 is the instruction
// set; under that and IOS32_JIT_NOT_ENTERED nothing -- the block holds
// floating-point arithmetic, found FPSCR's length or stride set, under which
// one such instruction is several, and changed nothing. Its records are then
// the interpreter's. Under IOS32_JIT_BY_VALUE and IOS32_JIT_SEE_WAY, what a
// register held where the JIT's loop needs to know which way out of the
// block that was -- the line goes on past the block, or bit 0 of the value
// is no instruction set (a Thumb write of the pc, whose bit 0 the block has
// cleared): the block has written where the JIT keeps that way out in the
// state's turns_from, which is nought for a block made here, by
// ios32_jit_emit.
//
// A block of a JIT's answers an address another way: where the JIT keeps the
// way out it left by, under a mark of its own, with the address there. Those
// are the JIT's own to call.
#define IOS32_JIT_BY_VALUE (UINT64_C(1) << 32)
#define IOS32_JIT_NOT_ENTERED (UINT64_C(1) << 33)
#define IOS32_JIT_SEE_WAY (UINT64_C(1) << 34)
// And two more beside IOS32_JIT_BY_VALUE that only a block of a JIT's answers
// under, where the JIT has a table of the arrivals it has an answer for and
// the block left by a register's value: it asked the table for a block at the
// value (IOS32_JIT_PROBED) and came back all the same -- nothing was shown
// there for this interpreter, or, under IOS32_JIT_PROBE_HIT too, a block was
// and was not to be entered, with less of the slice left than it runs. A
// block made by ios32_jit_emit asks no table and answers under neither.
#define IOS32_JIT_PROBED (UINT64_C(1) << 35)
#define IOS32_JIT_PROBE_HIT (UINT64_C(1) << 36)
typedef struct Ios32JitAnswer {
    uint64_t next;
    uint64_t left;
} Ios32JitAnswer;
// A block, as the function its words are from its word `entry` on. `left` is
// no less than its records.
typedef Ios32JitAnswer (*Ios32JitEntry)(Ios32Interpreter* state, uint64_t left, uint8_t* base);

// The block that begins at `pc`: its words handed to `words` once, if there
// is a block, and what it came to. `mutation` is nought, or the number of a
// mistake for the emitter to commit (ios32_jit_mutation; ios32::JitMutation's
// numbers). The block is made as the loop has one made where a branch to its
// own first record is an arrival the loop takes itself: one whose last record
// is such a branch goes round inside itself.
Ios32JitBlock ios32_jit_emit(Ios32JitFetch fetch, void* fetch_ctx, uint32_t pc, uint32_t mutation,
                             Ios32JitWords words, void* words_ctx);

// Whether the emitter takes an opcode at all, by its number.
uint32_t ios32_jit_implemented(uint16_t op);

// The name --mutate takes for the mistake of a number, from one, copied as far
// as there is room, and its length; nought for a number past the list.
size_t ios32_jit_mutation(uint32_t number, uint8_t* out, size_t cap);

// Why a record was refused, in words, by Ios32JitBlock::reason, copied as far
// as there is room, and its length; nought for a number that is no reason's.
size_t ios32_jit_refusal(uint16_t reason, uint8_t* out, size_t cap);

// What the emitter assumes of the state it writes and what limits it keeps,
// for the C++ to hold against its own.
typedef struct Ios32JitFormat {
    // Where the four flag bytes are in the state, N first.
    uint32_t flags_offset;
    // The most records a block takes, and the words of body after which it
    // takes no further record.
    uint32_t max_records;
    uint32_t max_words;
    // How many opcodes there are, and how many of them the emitter takes.
    uint32_t opcodes;
    uint32_t implemented;
} Ios32JitFormat;

Ios32JitFormat ios32_jit_format(void);

// ---- the JIT that runs

// What a JIT asks of the C++ that owns it.
typedef struct Ios32JitHost {
    void* ctx;
    // Copies a block's words into executable memory and answers where, or
    // null with no room left. The words are there to be run by any thread
    // before the address is answered, and none is changed afterwards but by
    // `patch`.
    const void* (*install)(void* ctx, const uint32_t* words, size_t count);
    // Writes `word` over the word at `at` of a block this host installed, the
    // way it writes a block and with the instruction cache told, and answers
    // whether it did: nought where it would not. Both words are a `b`: a
    // thread running the block meanwhile runs the one or the other. This is
    // how a way out of a block is linked to another block, and unlinked.
    uint32_t (*patch)(void* ctx, const void* at, uint32_t word);
} Ios32JitHost;

typedef struct Ios32Jit Ios32Jit;

// Of ios32_jit_new's flags: the JIT counts what runs in it -- the entries of
// Ios32JitStats, interpreted and the ran_ four -- which is what a harness
// measures by. A session's is made without: the count of entries is a write
// on the way into every block, to memory all the session's threads share.
#define IOS32_JIT_COUNTED 1u
// And: the JIT links no block to another. Every way out of every block goes
// back to the loop, as it is made to, and the loop makes every arrival: the
// JIT keeps no table of arrivals, and no block asks one. What a JIT that
// links is compared with.
#define IOS32_JIT_NO_LINKS 2u

// A JIT over a host, which is copied; `mutation` as ios32_jit_emit takes it,
// and `flags` nought or IOS32_JIT_COUNTED (a mutated JIT always counts). The
// callback is called from any thread that calls into the JIT, by one of them
// at a time, until it is freed.
//
// A JIT is one session's, and is handed to every thread of the session: any
// number of them may be in ios32_jit_run at once, each with an interpreter of
// its own. It is freed when none is and none will be.
Ios32Jit* ios32_jit_new(const Ios32JitHost* host, uint32_t mutation, uint32_t flags);
void ios32_jit_free(Ios32Jit* jit);

// A slice of an interpreter, where ios32_interpreter_run would have run it:
// the same arguments after the JIT, the same answers, at the pc and after the
// count of instructions that would have given them. The straight lines the
// emitter takes run as compiled blocks, whole; every arrival, every record it
// declines and the end of a slice a block is too long for are the
// interpreter's own loop. No check may hang on the interpreter. A guest fault
// inside a block does not come back: the host's handler jumps out over the
// call, which owns nothing, and asks ios32_jit_recover.
uint32_t ios32_jit_run(const Ios32Jit* jit, Ios32Interpreter* cx, uint64_t max_steps);

// The process's two switches as they stand, said to a JIT by whoever threw
// one: whether a memory watch is armed, and whether the guest asked for the
// fault of a load from its null page. The JIT's loop asks both on its way to
// every block; a thread that is going from block to block by links, or round
// inside a block, is on its way to none. So with a watch armed the JIT undoes
// every link and every turn -- each is one word, written back as it was made
// -- and where the null page's switch is not as its blocks were made for it
// forgets them, links and all: every such thread comes back to the loop where
// its block's words next say to. From any thread.
void ios32_jit_switched(const Ios32Jit* jit, uint32_t watch_armed, uint32_t null_page);

// An image's map has given up the `span` bytes of addresses from `lo`, where
// it had verified records: an arrival there is the host's to answer from now
// on, for every interpreter. Said to a JIT when the map has been written. The
// JIT undoes what stood for an arrival there -- every link, to be made again
// where one still may be, and for good the turn of a block that goes round
// inside itself at one of those addresses -- and makes none there again. From
// any thread.
void ios32_jit_given_up(const Ios32Jit* jit, uint32_t lo, uint32_t span);

// The host's registers where a guest access of a block faulted, as the fault
// handler found them in the thread's state: the address of the instruction,
// x0 to x28, and the state word whose bits 31 to 28 are N, Z, C and V.
typedef struct Ios32JitFault {
    uint64_t pc;
    uint64_t x[29];
    uint32_t cpsr;
} Ios32JitFault;

// What ios32_jit_recover answers besides a stop: the record that faulted ran
// when the interpreter ran it, and the pc is past it; and the address is no
// guest access of a block's, with nothing changed.
enum { IOS32_JIT_RECOVERED_RAN = 0x200, IOS32_JIT_NOT_RECOVERED = 0x201 };

// A fault inside a block, landed. While a block runs the guest's registers
// are the host's, so the state the fault left is not the guest's: this puts
// back what the record that faulted began with -- the registers the block had
// written by then, the flags, the pc on the record -- counts the records of
// the block before it, and has the interpreter run that one record, which
// faults again and this time as the interpreter faults. Answers what
// ios32_jit_run answers for that stop: IOS32_RUN_FAULT, unless the fault has
// gone. `cx` is the interpreter whose ios32_jit_run the fault left, with
// nothing run on it since.
uint32_t ios32_jit_recover(const Ios32Jit* jit, Ios32Interpreter* cx, const Ios32JitFault* fault);

// Why an instruction of a JIT's slice was walked by the interpreter and did
// not run inside a block, in words, by its number in Ios32JitStats::walked_by:
// copied as far as there is room, and how long it is; nought for a number
// that is no cause's. The first IOS32_JIT_WALKED_OF_A_RECORD are of the
// record that was walked -- what the emitter would not take of it, by what
// would have to be built for it to -- and the rest of the walk, whatever its
// records were.
#define IOS32_JIT_WALKED_OF_A_RECORD 8
size_t ios32_jit_walked(uint32_t cause, uint8_t* out, size_t cap);

// What a JIT counts: the first five of what was compiled, entries and
// interpreted of what ran, the ran_ four the compiled counts weighted by how
// often each block was entered, and recovered the faults inside a block that
// ios32_jit_recover put back to their record. Those of what ran are counted by
// a JIT made with IOS32_JIT_COUNTED.
//
// From in_blocks on is what every JIT says of what its slices ran, a
// session's too. None of it is counted in the JIT: each interpreter counts in
// its own state (Ios32Tally), where no other thread writes, and the JIT has
// the sum of what was handed in -- by ios32_jit_take, and by the loop itself
// at the end of a slice once an interpreter has counted 65,536 instructions.
// What an interpreter has counted and not handed in is not in it.
// in_blocks and walked are the whole of what the slices ran: the guest
// instructions that ran inside blocks, and those the interpreter's loop
// walked from a record there was no block to enter at, which walked_by has
// by why. An arrival runs no instruction and is in neither. entered is the
// blocks entered, one that faulted among them; fallen_into those of them
// the line went on into from the record before; and turns those that were a
// turn a block took inside itself, its last record having branched to its
// own first (rounds is how many of the blocks compiled go round so); the
// others were arrived at. turns_cut is how often such a block left for its
// own first record because less of the slice was left than a turn of it runs.
// linked is those of the blocks entered that were entered by a link, from
// another block's way out with no arrival between: they are among neither
// the fallen into nor the turns. links is the links made since the JIT was,
// and unlinked those of them undone since. tabled is those of the blocks
// arrived at whose arrival the JIT's table of arrivals answered -- by the
// address and the instruction set, with no arrival made
// (Ios32InterpreterHost::arrive not asked, and the map not read); doors is
// how often an answer was put into that table since the JIT was, and
// door_slots how many slots the table has, which is by the largest image a
// block was made of: nought before there is a block, and of a JIT made with
// IOS32_JIT_NO_LINKS. probed is those of the blocks entered that were entered
// from another block's way out by a register's value -- a return, a call
// through a pointer -- which found the block in that table, in its own words,
// and went on into it with no loop between: they are not among linked, nor
// among the arrived at. probes_missed is how often such a way out asked the
// table and came back to the loop. missed is how often the loop's lookup of
// the cache in front of the blocks found the record's slot showing another
// record or nothing and asked behind it, under the JIT's lock; found_behind
// how often of those something made of the record was there -- its slot had
// been given to another record since, or another thread had just made it --
// and cache_slots how many slots the cache has.
// walks is the interpreter's walks between blocks and walks_arrived those
// begun where the pc arrived. host_arrivals is the arrivals the host was
// asked about (Ios32InterpreterHost::arrive), imports_answered the imports it
// answered without leaving the loop, and import_stops the arrivals that were
// the stop at an import.
typedef struct Ios32JitStats {
    uint64_t blocks;
    uint64_t rounds;
    uint64_t records;
    uint64_t words;
    uint64_t loads;
    uint64_t stores;
    uint64_t emit_ns;
    uint64_t entries;
    uint64_t interpreted;
    uint64_t ran_words;
    uint64_t ran_loads;
    uint64_t ran_stores;
    uint64_t ran_records;
    uint64_t recovered;
    uint64_t in_blocks;
    uint64_t walked;
    uint64_t slices;
    uint64_t entered;
    uint64_t fallen_into;
    uint64_t turns;
    uint64_t turns_cut;
    uint64_t walks;
    uint64_t walks_arrived;
    uint64_t walked_by[IOS32_TALLY_WALKED];
    uint64_t host_arrivals;
    uint64_t imports_answered;
    uint64_t import_stops;
    uint64_t linked;
    uint64_t links;
    uint64_t unlinked;
    uint64_t tabled;
    uint64_t doors;
    uint64_t door_slots;
    uint64_t probed;
    uint64_t probes_missed;
    uint64_t missed;
    uint64_t found_behind;
    uint64_t cache_slots;
} Ios32JitStats;

Ios32JitStats ios32_jit_stats(const Ios32Jit* jit);

// What a JIT holds of the process's memory beside its code, by part, in bytes:
// worked out from its structures where it is asked, under its lock, and
// counted nowhere on the way from block to block. The cache in front of the
// blocks and the tables of arrivals are slots on pages the system hands over
// as noughts, which cost nothing until a slot on one is written: each is the
// bytes of its pages ever written, of sixteen kilobytes, beside what its slots
// span (cache_span: addresses asked of the system) or what was asked of the
// allocator for them (arrivals_asked: the live table and those it outgrew,
// which the allocator counts as in use whole). What was made of each record
// the loop came to and what each block keeps outside its words (its ways out
// and its counts) are a box each: how many, and the bytes the allocator gave
// one (malloc_size). by_key is the map from a record to what was made of it,
// by its buckets; installed the blocks by where their words are and lines
// their guest accesses' lines, links the links made, and lists the rest of
// what it keeps a list of, all by capacity.
typedef struct Ios32JitHolding {
    uint64_t cache_written;
    uint64_t cache_span;
    uint64_t arrivals_written;
    uint64_t arrivals_asked;
    uint64_t made;
    uint64_t made_each;
    uint64_t tails;
    uint64_t tail_each;
    uint64_t by_key;
    uint64_t installed;
    uint64_t lines;
    uint64_t links;
    uint64_t lists;
} Ios32JitHolding;

Ios32JitHolding ios32_jit_holding(const Ios32Jit* jit);
// Adds what a tally has of the JIT's slices -- what one interpreter counted,
// or several summed -- to what the JIT says of itself, and clears it but for
// a slice it has open. Nothing else may be writing the tally.
void ios32_jit_take(const Ios32Jit* jit, Ios32Tally* tally);
// How many blocks each opcode ended by being declined, at the opcode's number,
// and the same by the reason, at ios32_jit_refusal's: copied as far as there
// is room, and how many there are.
size_t ios32_jit_declined(const Ios32Jit* jit, uint64_t* out, size_t cap);
size_t ios32_jit_reasons(const Ios32Jit* jit, uint64_t* out, size_t cap);
// Forgets what ran -- what the interpreters handed in with it -- and keeps
// what was compiled.
void ios32_jit_reset_run_stats(const Ios32Jit* jit);

#ifdef __cplusplus
}  // extern "C"
#endif
