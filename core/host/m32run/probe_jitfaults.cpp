// Part of core/host/m32run.cpp: `m32run-jit IMAGE --jit-faults`, every guest access the JIT's emitter makes, faulting.
//
// A guest access is the one word of a compiled block that can fault, and a
// fault there is put back to the record it was in and taken again by the
// interpreter (ios32_jit_recover; see rust/crates/ios32-jit/src/emit.rs and
// run.rs). That rests on every record that makes an access being safe to run
// a second time from its start, after its first run went as far as any of its
// accesses. `--jit-slices` holds the two engines to each other over the
// functions of an image that happen to fault; this is the list of what the
// emitter makes, one routine a form, so that a form no function of an image
// faults in is run faulting all the same.
//
// A routine is a few instructions that leave the block something to put back
// -- a register written and not yet stored, the flags in the host's -- then
// the access, then an instruction that must not have run, and a return:
//
//   ARM     mov r7, #0x77 ; add r8, r1, #4 ; cmp r2, #1 ; ACCESS ; mov r9, #0x99 ; bx lr
//   Thumb   adds r7, r1, #4 ; cmp r2, #1 ; ACCESS ; movs r2, #0x22 ; bx lr
//
// Each is run by the interpreter and then by the JIT from the same registers
// and memory, three ways: with its address in a page nothing is mapped at, so
// that the access faults -- for a block move, once for each of its words
// being the first one over the edge, the words before it having moved; with
// the fault answered by a handler, as a guest's own would answer one for a
// page it guards, which moves the base to where the words are and has the
// access made again; and with the words there to begin with, so that the
// order the emitter gives a record's effects is also held where nothing
// faults. What the two left is compared whole: the stop, r0-r15, the flags,
// d0-d31, the count of instructions, the pc of the stop, the address of the
// fault, the set the last branch named, what the handler was told and the
// registers it saw, and the memory.
//
// The float registers' loads and stores are among the forms: one register,
// and a run of them, whose elements are a word or two words each -- so a
// run of doubles is also run with an element half over the edge. And NEON's
// of whole registers, one to four of them: a load reads every register
// before it writes any, so one that faults at its last has changed none.
//
// And two ways more, with the null page's switch on, as every guest has it
// (setNullPageFaults): the address in the guest's null page, which the host
// can read -- it shares a host page with the image's first -- and where every
// load is then the fault a device takes, of the lowest word it reads, by
// either engine: the interpreter asks before the load, and a block has a
// guard in front of it that leaves by a fault of its own, put back like any
// other. Once with nobody to answer, and once with the handler. A store
// there is whatever the page makes of it, and is compared too. Last, the
// switch thrown and thrown back under one JIT, which drops what it compiled
// each time: the same load reads the page, faults, and reads it again.
//
// And last, with no fault in it, the one other way a block gives its records
// back to the interpreter: a block of floating-point arithmetic, run by one
// JIT with FPSCR's length and stride at nought, set, and at nought again.
// Under a length one such instruction is several, on a run of registers,
// which is the interpreter's to make of it: the block asks before its first
// word, answers that it was not entered, and its records are walked and
// counted for that.
//
// And a fault in a later turn of a block that goes round inside itself: two
// routines whose last instruction branches to their first, each run with its
// third turn's load the first over the edge. By then the turns before have
// written registers the first turn had not written when it made that load --
// the base, the count, the word loaded, and in one of them a register a move
// under a condition writes in the second turn alone -- and all of them are in
// the host's registers and nowhere else. What is put back is those, the
// flags the turn before left, and the count of the two turns' instructions
// and of their compares answered with a branch.
//
// And a fault in a block that was entered by a link: a third routine, of two
// blocks that go to each other -- the first falls into the second, which
// branches back to it -- with the same third turn's load over the edge. The
// loop comes to each of the two once and links them; the second turn's
// second block and the third turn's first are entered from the block before
// with no loop between, and the fault is in that last one. It is put back as
// any is: by the word that faulted, whose block the JIT knows, whatever came
// before it. The blocks before it in the chain had counted themselves as
// they left.
//
// And one in a block that was entered from another block's way out by a
// register: a fourth routine, of two blocks that go to each other by `bx` --
// the load's and the count's -- with its fourth turn's load over the edge.
// The loop arrives at each of the two twice before the JIT's table of
// arrivals has it; the third turn's count and the fourth turn's load are
// entered from the block before, which found them in the table, with no loop
// between, and the fault is in that last one.
//
// Beside each form is whether its fault was taken inside a block -- the JIT
// counts those it put back -- and for the forms the emitter declines, which
// are the interpreter's from the start, the emitter's own reason.
//
// `--mutate KIND` in front has every JIT here commit one mistake
// (`m32run-jit --jit-diff mutations`): `turn-fault`, a fault in a later turn
// put back as one in the first, is the one this list is where to see.
namespace jitfaults {

// The mistake the JITs made here are to commit, if any (--mutate).
JitMutation g_mutate = JitMutation::None;

// FromPc: one register, at the pc the access reads and an index from it (r3),
// which is what places it.
enum Kind { One, Many, Literal, FromPc };

struct Case {
    const char* text;
    uint32_t arm;      // the ARM word, or nought
    uint16_t thumb;    // the 16-bit Thumb word, or nought
    Kind kind;
    // One: where the access is, from the base. Many: where the lowest word
    // is, from the base, and how many words.
    int32_t reach;
    int words;
    // Which register is the base, and what the index (r3) holds. A base of
    // r8 is one the routine itself makes, of r1.
    uint8_t base;
    uint32_t index;
    // Whether the emitter takes the record: a fault of one it declines is the
    // interpreter's own from the start.
    bool compiled;
    // And whether the routine compares before it, which is what leaves the
    // guest's flags in the host's.
    bool compared;
};

constexpr Case kCases[] = {
    // ---- one register, by every way of addressing it
    {"ldr r0, [r1]",                  0xe5910000, 0x6808, One, 0, 1, 1, 0, true, true},
    {"ldr r0, [r1, #4]",              0xe5910004, 0x6848, One, 4, 1, 1, 0, true, true},
    {"ldr r0, [r1, #-4]",             0xe5110004, 0,      One, -4, 1, 1, 0, true, true},
    {"ldr r0, [r1, #4]!",             0xe5b10004, 0,      One, 4, 1, 1, 0, true, true},
    {"ldr r0, [r1], #4",              0xe4910004, 0,      One, 0, 1, 1, 0, true, true},
    {"ldr r0, [r1, r3]",              0xe7910003, 0x58c8, One, 0x40, 1, 1, 0x40, true, true},
    {"ldr r0, [r1, r3, lsl #2]",      0xe7910103, 0,      One, 0x40, 1, 1, 0x10, true, true},
    {"ldr r0, [r1, -r3]",             0xe7110003, 0,      One, -0x40, 1, 1, 0x40, true, true},
    {"ldr r0, [r1, r3]!",             0xe7b10003, 0,      One, 0x40, 1, 1, 0x40, true, true},
    {"ldr r0, [r1], r3",              0xe6910003, 0,      One, 0, 1, 1, 0x40, true, true},
    {"ldrb r0, [r1]",                 0xe5d10000, 0x7808, One, 0, 1, 1, 0, true, true},
    {"ldrh r0, [r1]",                 0xe1d100b0, 0x8808, One, 0, 1, 1, 0, true, true},
    {"ldrsb r0, [r1]",                0xe1d100d0, 0,      One, 0, 1, 1, 0, true, true},
    {"ldrsh r0, [r1]",                0xe1d100f0, 0,      One, 0, 1, 1, 0, true, true},
    {"ldrsb r0, [r1, r3]",            0xe19100d3, 0x56c8, One, 0x40, 1, 1, 0x40, true, true},
    {"ldrb r0, [r1], #1",             0xe4d10001, 0,      One, 0, 1, 1, 0, true, true},
    {"ldrh r0, [r1, #2]!",            0xe1f100b2, 0,      One, 2, 1, 1, 0, true, true},
    {"str r0, [r1]",                  0xe5810000, 0x6008, One, 0, 1, 1, 0, true, true},
    {"str r0, [r1, #4]!",             0xe5a10004, 0,      One, 4, 1, 1, 0, true, true},
    {"str r0, [r1], #4",              0xe4810004, 0,      One, 0, 1, 1, 0, true, true},
    {"str r0, [r1, r3]",              0xe7810003, 0x50c8, One, 0x40, 1, 1, 0x40, true, true},
    {"strb r0, [r1]",                 0xe5c10000, 0x7008, One, 0, 1, 1, 0, true, true},
    {"strh r0, [r1]",                 0xe1c100b0, 0x8008, One, 0, 1, 1, 0, true, true},
    {"strb r0, [r1, #1]!",            0xe5e10001, 0,      One, 1, 1, 1, 0, true, true},
    {"strh r0, [r1], #2",             0xe0c100b2, 0,      One, 0, 1, 1, 0, true, true},
    // The base is the register loaded, and the store of a base through itself.
    {"ldr r0, [r0]",                  0xe5900000, 0x6800, One, 0, 1, 0, 0, true, true},
    {"ldr r0, [r0], #4",              0xe4900004, 0,      One, 0, 1, 0, 0, true, true},
    {"ldr r0, [r0], r3",              0xe6900003, 0,      One, 0, 1, 0, 0x40, true, true},
    {"str r0, [r0, #16]!",            0xe5a00010, 0,      One, 16, 1, 0, 0, true, true},
    // The pc loaded: a return, or a jump through a table.
    {"ldr pc, [r1]",                  0xe591f000, 0,      One, 0, 1, 1, 0, true, true},
    {"ldr pc, [r1], #4",              0xe491f004, 0,      One, 0, 1, 1, 0, true, true},
    // Under a condition that holds, and with the flags still in the state.
    {"ldrne r0, [r1]",                0x15910000, 0,      One, 0, 1, 1, 0, true, true},
    {"strne r0, [r1, #4]!",           0x15a10004, 0,      One, 4, 1, 1, 0, true, true},
    {"ldr r0, [r1] (no compare)",     0xe5910000, 0,      One, 0, 1, 1, 0, true, false},
    {"str r0, [r1], #4 (no compare)", 0xe4810004, 0,      One, 0, 1, 1, 0, true, false},
    // A word of the image's own, at an address the lowering worked out: the
    // routine is put where that address is past the edge. No register is in
    // it, so there is nothing a handler could move.
    {"ldr r0, [pc, #0xff8]",          0xe59f0ff8, 0,      Literal, 0, 1, 1, 0, true, true},
    // The pc as a base, which a block has as a number: an index from it, as a
    // table of a function's own is read, and through it a jump. And the pc
    // stored, which is what the record reads of it.
    {"ldr r0, [pc, r3]",              0xe79f0003, 0,      FromPc, 0, 1, 3, 0, true, true},
    {"ldrb r0, [pc, r3]",             0xe7df0003, 0,      FromPc, 0, 1, 3, 0, true, true},
    {"str r0, [pc, r3]",              0xe78f0003, 0,      FromPc, 0, 1, 3, 0, true, true},
    {"ldr pc, [pc, r3]",              0xe79ff003, 0,      FromPc, 0, 1, 3, 0, true, true},
    {"str pc, [r1]",                  0xe581f000, 0,      One, 0, 1, 1, 0, true, true},
    {"str pc, [r1, #4]!",             0xe5a1f004, 0,      One, 4, 1, 1, 0, true, true},
    // ---- two registers at once: two accesses, each with the record's line, so
    // that the first word is the first one over the edge and then the second,
    // the first having moved. By every way of addressing them; with the base
    // the first register loaded, the second, and one the block itself wrote;
    // and with the index the second.
    {"ldrd r4, r5, [r1]",             0xe1c140d0, 0,      Many, 0, 2, 1, 0, true, true},
    {"ldrd r4, r5, [r1, #8]",         0xe1c140d8, 0,      Many, 8, 2, 1, 0, true, true},
    {"ldrd r4, r5, [r1, #-8]",        0xe14140d8, 0,      Many, -8, 2, 1, 0, true, true},
    {"ldrd r4, r5, [r1, #8]!",        0xe1e140d8, 0,      Many, 8, 2, 1, 0, true, true},
    {"ldrd r4, r5, [r1], #8",         0xe0c140d8, 0,      Many, 0, 2, 1, 0, true, true},
    {"ldrd r4, r5, [r1, r3]",         0xe18140d3, 0,      Many, 0x40, 2, 1, 0x40, true, true},
    {"ldrd r2, r3, [r1, r3]",         0xe18120d3, 0,      Many, 0x40, 2, 1, 0x40, true, true},
    {"ldrd r0, r1, [r0]",             0xe1c000d0, 0,      Many, 0, 2, 0, 0, true, true},
    {"ldrd r0, r1, [r1]",             0xe1c100d0, 0,      Many, 0, 2, 1, 0, true, true},
    {"ldrd r8, r9, [r8]",             0xe1c880d0, 0,      Many, 0, 2, 8, 0, true, true},
    {"ldrd r8, r9, [r8, #8]",         0xe1c880d8, 0,      Many, 8, 2, 8, 0, true, true},
    {"ldrdne r4, r5, [r1]",           0x11c140d0, 0,      Many, 0, 2, 1, 0, true, true},
    {"ldrd r4, r5, [r1] (no compare)", 0xe1c140d0, 0,     Many, 0, 2, 1, 0, true, false},
    {"strd r4, r5, [r1]",             0xe1c140f0, 0,      Many, 0, 2, 1, 0, true, true},
    {"strd r4, r5, [r1, #8]!",        0xe1e140f8, 0,      Many, 8, 2, 1, 0, true, true},
    {"strd r4, r5, [r1], #8",         0xe0c140f8, 0,      Many, 0, 2, 1, 0, true, true},
    {"strd r4, r5, [r1, -r3]",        0xe10140f3, 0,      Many, -0x40, 2, 1, 0x40, true, true},
    {"strd r8, r9, [r8]",             0xe1c880f0, 0,      Many, 0, 2, 8, 0, true, true},
    {"strdne r4, r5, [r1]",           0x11c140f0, 0,      Many, 0, 2, 1, 0, true, true},
    {"strd r4, r5, [r1] (no compare)", 0xe1c140f0, 0,     Many, 0, 2, 1, 0, true, false},
    // ---- a block move, each way it runs
    {"ldm r1, {r4, r5, r6}",          0xe8910070, 0,      Many, 0, 3, 1, 0, true, true},
    {"ldmib r1, {r4, r5, r6}",        0xe9910070, 0,      Many, 4, 3, 1, 0, true, true},
    {"ldmda r1, {r4, r5, r6}",        0xe8110070, 0,      Many, -8, 3, 1, 0, true, true},
    {"ldmdb r1, {r4, r5, r6}",        0xe9110070, 0,      Many, -12, 3, 1, 0, true, true},
    {"ldm r1!, {r4, r5, r6}",         0xe8b10070, 0xc970, Many, 0, 3, 1, 0, true, true},
    {"ldmdb r1!, {r4, r5, r6}",       0xe9310070, 0,      Many, -12, 3, 1, 0, true, true},
    {"stm r1, {r4, r5, r6}",          0xe8810070, 0,      Many, 0, 3, 1, 0, true, true},
    {"stmib r1, {r4, r5, r6}",        0xe9810070, 0,      Many, 4, 3, 1, 0, true, true},
    {"stmda r1, {r4, r5, r6}",        0xe8010070, 0,      Many, -8, 3, 1, 0, true, true},
    {"stmdb r1, {r4, r5, r6}",        0xe9010070, 0,      Many, -12, 3, 1, 0, true, true},
    {"stm r1!, {r4, r5, r6}",         0xe8a10070, 0xc170, Many, 0, 3, 1, 0, true, true},
    {"stmdb r1!, {r4, r5, r6}",       0xe9210070, 0,      Many, -12, 3, 1, 0, true, true},
    {"push {r4, r5, r6}",             0xe92d0070, 0xb470, Many, -12, 3, 13, 0, true, true},
    {"pop {r4, pc}",                  0xe8bd8010, 0xbd10, Many, 0, 2, 13, 0, true, true},
    {"ldm r1, {r4, pc}",              0xe8918010, 0,      Many, 0, 2, 1, 0, true, true},
    {"ldmne r1!, {r4, r5, r6}",       0x18b10070, 0,      Many, 0, 3, 1, 0, true, true},
    {"stmne r1, {r4, r5, r6}",        0x18810070, 0,      Many, 0, 3, 1, 0, true, true},
    // The base among the registers loaded: first, in the middle, and last.
    // Loaded before the last word, it is what a second run would load from.
    {"ldm r4, {r4, r5, r6}",          0xe8940070, 0,      Many, 0, 3, 4, 0, true, true},
    {"ldm r5, {r4, r5, r6}",          0xe8950070, 0,      Many, 0, 3, 5, 0, true, true},
    {"ldm r6, {r4, r5, r6}",          0xe8960070, 0,      Many, 0, 3, 6, 0, true, true},
    {"ldmdb r5, {r4, r5, r6}",        0xe9150070, 0,      Many, -12, 3, 5, 0, true, true},
    {"stm r5, {r4, r5, r6}",          0xe8850070, 0,      Many, 0, 3, 5, 0, true, true},
    // The same with a base the block itself wrote, which is then in a host
    // register and nowhere else (r8 is r1 + 4 by the routine's second
    // instruction): put back from that register, it has to hold the base
    // still. And registers the block wrote, loaded over before the fault.
    {"ldm r8, {r4, r8, r9}",          0xe8980310, 0,      Many, 0, 3, 8, 0, true, true},
    {"ldmib r8, {r4, r8, r9}",        0xe9980310, 0,      Many, 4, 3, 8, 0, true, true},
    {"ldm r8, {r4, r5, r8}",          0xe8980130, 0,      Many, 0, 3, 8, 0, true, true},
    {"ldm r1, {r7, r8, r9}",          0xe8910380, 0,      Many, 0, 3, 1, 0, true, true},
    {"ldr r8, [r8]",                  0xe5988000, 0,      One, 0, 1, 8, 0, true, true},
    {"str r7, [r8, #4]!",             0xe5a87004, 0,      One, 4, 1, 8, 0, true, true},
    // ---- the float registers: one, and a run of them. A register loaded
    // before the fault is loaded again when the record is run again, and
    // the base is written back after the last access.
    {"vldr d0, [r1]",                 0xed910b00, 0,      One, 0, 1, 1, 0, true, true},
    {"vldr d0, [r1, #8]",             0xed910b02, 0,      One, 8, 1, 1, 0, true, true},
    {"vldr s0, [r1, #-4]",            0xed110a01, 0,      One, -4, 1, 1, 0, true, true},
    {"vldr d0, [r8]",                 0xed980b00, 0,      One, 0, 1, 8, 0, true, true},
    {"vstr d0, [r1]",                 0xed810b00, 0,      One, 0, 1, 1, 0, true, true},
    {"vstr s1, [r1, #4]",             0xedc10a01, 0,      One, 4, 1, 1, 0, true, true},
    {"vldrne d0, [r1]",               0x1d910b00, 0,      One, 0, 1, 1, 0, true, true},
    {"vstr d0, [r1] (no compare)",    0xed810b00, 0,      One, 0, 1, 1, 0, true, false},
    {"vldm r1, {d0-d2}",              0xec910b06, 0,      Many, 0, 6, 1, 0, true, true},
    {"vldm r1!, {d0-d2}",             0xecb10b06, 0,      Many, 0, 6, 1, 0, true, true},
    {"vldmdb r1!, {d0-d2}",           0xed310b06, 0,      Many, -24, 6, 1, 0, true, true},
    {"vldm r1, {s0-s2}",              0xec910a03, 0,      Many, 0, 3, 1, 0, true, true},
    {"vstm r1, {d0-d2}",              0xec810b06, 0,      Many, 0, 6, 1, 0, true, true},
    {"vstm r1!, {s0-s2}",             0xeca10a03, 0,      Many, 0, 3, 1, 0, true, true},
    {"vstmdb r1!, {d0-d2}",           0xed210b06, 0,      Many, -24, 6, 1, 0, true, true},
    {"vpush {d8-d9}",                 0xed2d8b04, 0,      Many, -16, 4, 13, 0, true, true},
    {"vpop {d8-d9}",                  0xecbd8b04, 0,      Many, 0, 4, 13, 0, true, true},
    {"vldmne r1!, {d0-d2}",           0x1cb10b06, 0,      Many, 0, 6, 1, 0, true, true},
    // ---- NEON's whole registers: one to four of them, eight bytes each from
    // the base up, the base alone, moved past them and moved by a register
    // (r3). A load reads every register before it writes any, so one that
    // faults at its last has changed none; a store stores as it goes.
    {"vld1.64 {d0}, [r1]",            0xf42107cf, 0,      Many, 0, 2, 1, 0, true, true},
    {"vld1.32 {d0, d1}, [r1]!",       0xf4210a8d, 0,      Many, 0, 4, 1, 0, true, true},
    {"vld1.8 {d0-d3}, [r1], r3",      0xf4210203, 0,      Many, 0, 8, 1, 0x40, true, true},
    {"vld1.64 {d2, d3}, [r8]",        0xf4282acf, 0,      Many, 0, 4, 8, 0, true, true},
    {"vld1.64 {d0, d1}, [r1] (no compare)", 0xf4210acf, 0, Many, 0, 4, 1, 0, true, false},
    {"vst1.64 {d0}, [r1]",            0xf40107cf, 0,      Many, 0, 2, 1, 0, true, true},
    {"vst1.32 {d0, d1}, [r1]!",       0xf4010a8d, 0,      Many, 0, 4, 1, 0, true, true},
    {"vst1.16 {d0-d2}, [r1], r3",     0xf4010643, 0,      Many, 0, 6, 1, 0x40, true, true},
    {"vst1.64 {d0-d3}, [r1]",         0xf40102cf, 0,      Many, 0, 8, 1, 0, true, true},
    // Structures of two (unit 7j): sixteen bytes a pass, each pass's two
    // accesses before its registers are written, a store's as it goes.
    {"vld2.32 {d0-d3}, [r1]",         0xf421038f, 0,      Many, 0, 8, 1, 0, true, true},
    {"vld2.16 {d0, d1}, [r1]!",       0xf421084d, 0,      Many, 0, 4, 1, 0, true, true},
    {"vld2.8 {d0, d2}, [r1], r3",     0xf4210903, 0,      Many, 0, 4, 1, 0x40, true, true},
    {"vst2.8 {d0, d2}, [r1], r3",     0xf4010903, 0,      Many, 0, 4, 1, 0x40, true, true},
    {"vst2.32 {d0-d3}, [r1]",         0xf401038f, 0,      Many, 0, 8, 1, 0, true, true},
    // Written back to, and in the list: the emitter declines it.
    {"stm r5!, {r4, r5, r6}",         0xe8a50070, 0,      Many, 0, 3, 5, 0, false, true},
    {"ldm r5!, {r4, r5, r6}",         0xe8b50070, 0,      Many, 0, 3, 5, 0, false, true},
};

struct Layout {
    uint32_t scratch = 0xB7000000u;
    uint32_t size = 0x10000;
    // Nothing is mapped from here on.
    uint32_t hole() const { return scratch + size; }
    uint32_t arm_code() const { return scratch; }
    uint32_t thumb_code() const { return scratch + 0x2000; }
    // A routine that only returns, which a loaded pc goes to.
    uint32_t back() const { return scratch + 0x3FF0; }
    // And one of arithmetic on doubles: see the last part of run().
    uint32_t floats() const { return scratch + 0x3F00; }
    // The routines that go round, sixty-four bytes each.
    uint32_t rounds() const { return scratch + 0x3C00; }
    uint32_t code_size() const { return 0x4000; }
    // An address in the guest's null page, for the lowest word a record
    // touches there.
    uint32_t null() const { return 0x800; }
    // And one routine near the edge, whose literal is past it.
    uint32_t literal_code() const { return scratch + 0xF000; }
    uint32_t literal_size() const { return 0x100; }
    // Where the words are when nothing is to fault.
    uint32_t words() const { return scratch + 0x8100; }
    uint32_t stack() const { return scratch + 0xE000; }
};

constexpr uint32_t kArmSlot = 32, kThumbSlot = 16;

// What a run left.
struct Left {
    StopReason stop = StopReason::Running;
    uint32_t r[16] = {};
    uint8_t f[4] = {};
    uint64_t d[32] = {};
    uint64_t steps = 0;
    uint64_t fused = 0;
    uint32_t stop_pc = 0;
    uint32_t fault_addr = 0;
    uint8_t want = 0;
    uint64_t memory = 0;
    // The handler: how often it was asked, what it was told the last time,
    // and a digest of the registers it saw each time.
    uint32_t asked = 0;
    GuardFault told;
    uint64_t saw = frozen::kSeed;
    // By the JIT: the faults it put back to their record.
    uint64_t in_block = 0;

    bool operator==(const Left& o) const {
        return stop == o.stop && !memcmp(r, o.r, sizeof r) && !memcmp(f, o.f, sizeof f) &&
               !memcmp(d, o.d, sizeof d) && steps == o.steps &&
               fused == o.fused && stop_pc == o.stop_pc && fault_addr == o.fault_addr && want == o.want &&
               memory == o.memory && asked == o.asked && told.addr == o.told.addr && told.pc == o.told.pc &&
               told.thumb == o.told.thumb && told.write == o.told.write && saw == o.saw;
    }
};

void say(const Left& a, const Left& b) {
    if (a.stop != b.stop)
        printf("      stop: interpreter %s, jit %s\n", stopReasonName(a.stop), stopReasonName(b.stop));
    if (a.steps != b.steps)
        printf("      instructions: interpreter %llu, jit %llu\n", (unsigned long long)a.steps,
               (unsigned long long)b.steps);
    for (int i = 0; i < 16; ++i)
        if (a.r[i] != b.r[i]) printf("      r%d: interpreter %#010x, jit %#010x\n", i, a.r[i], b.r[i]);
    if (memcmp(a.f, b.f, 4))
        printf("      nzcv: interpreter %d%d%d%d, jit %d%d%d%d\n", a.f[0], a.f[1], a.f[2], a.f[3], b.f[0], b.f[1],
               b.f[2], b.f[3]);
    for (int i = 0; i < 32; ++i)
        if (a.d[i] != b.d[i])
            printf("      d%d: interpreter %#018llx, jit %#018llx\n", i, (unsigned long long)a.d[i],
                   (unsigned long long)b.d[i]);
    if (a.fused != b.fused)
        printf("      compares answered with their branch: interpreter %llu, jit %llu\n", (unsigned long long)a.fused,
               (unsigned long long)b.fused);
    if (a.stop_pc != b.stop_pc) printf("      the stop's pc: interpreter %#x, jit %#x\n", a.stop_pc, b.stop_pc);
    if (a.fault_addr != b.fault_addr)
        printf("      the fault's address: interpreter %#x, jit %#x\n", a.fault_addr, b.fault_addr);
    if (a.want != b.want) printf("      the set the last branch named: interpreter %u, jit %u\n", a.want, b.want);
    if (a.memory != b.memory) printf("      the memory differs\n");
    if (a.asked != b.asked) printf("      the handler was asked: interpreter %u time(s), jit %u\n", a.asked, b.asked);
    if (a.told.addr != b.told.addr || a.told.pc != b.told.pc || a.told.thumb != b.told.thumb ||
        a.told.write != b.told.write)
        printf("      the handler was told: interpreter %s of %#x at %#x%s, jit %s of %#x at %#x%s\n",
               a.told.write ? "a store" : "a load", a.told.addr, a.told.pc, a.told.thumb ? " (Thumb)" : "",
               b.told.write ? "a store" : "a load", b.told.addr, b.told.pc, b.told.thumb ? " (Thumb)" : "");
    if (a.saw != b.saw) printf("      the registers the handler saw differ\n");
}

// The handler of the second way: a fault is answered by moving the base by
// `g_move`, to where the words are, and having the instruction run again.
// One for the process, as the hook is.
struct Handler {
    Left* into = nullptr;
    uint8_t base = 0;
    uint32_t move = 0;
};
Handler g_handler;

bool answer(Interpreter& interpreter, GuardFault* fault) {
    Left& left = *g_handler.into;
    ++left.asked;
    left.told = *fault;
    left.saw = frozen::fnv(left.saw, interpreter.cpu().r, 16 * sizeof(uint32_t));
    // Once: an answer that did not help is not given again.
    if (left.asked > 1) return false;
    interpreter.cpu().r[g_handler.base] += g_handler.move;
    return true;
}

enum Way { Unmapped, Answered, There, Null, NullAnswered, Ways };

// Whether a form is a load: what the null page's fault is of, of the lowest
// word it reads -- one register or two, a block load, VLDR, VLDM and NEON's --
// as the interpreter's is.
bool loads(const Case& c) {
    static const char* const kLoads[] = {"ldr", "ldm", "pop", "vldr", "vldm", "vpop", "vld1", "vld2"};
    for (const char* load : kLoads)
        if (!strncmp(c.text, load, strlen(load))) return true;
    return false;
}

// A JIT and its interpreter that outlive a run: the last part's, which throws
// the switch under one JIT.
struct Kept {
    Interpreter probe;
    Jit jit;
    Kept(const Image& img, GuestMemory& memory, Loader& loader) : probe(img, memory, loader), jit(probe, g_mutate) {}
};

// A routine whose last instruction branches to its first, r1 the address it
// loads from and moves on a word a turn, r2 the count of turns.
struct Round {
    const char* text;
    uint32_t words[10];
    // What a turn is: its instructions, and of them the compares answered
    // with the branch after them.
    uint32_t records, pairs;
    // Whether a turn is two blocks that go to each other by links, and not
    // one that goes round inside itself.
    bool chain;
    // Or two that go to each other by a register, through the table of
    // arrivals; the instructions in front of the first turn; and how many
    // turns' loads are sound before the one over the edge.
    bool by_register = false;
    uint32_t lead = 0, sound = 2;
};

constexpr Round kRounds[] = {
    // The base, the count, the word and the sum are all written after the
    // load, and before it in every turn but the first.
    {"ldr r3, [r1], #4 ; add r4, r4, r3 ; subs r2, r2, #1 ; bne <the load>",
     {0xe4913004u, 0xe0844003u, 0xe2522001u, 0x1afffffbu, 0xe12fff1eu}, 4, 0, false},
    // And r7 by the second turn alone: the first leaves it as it found it.
    {"ldr r3, [r1], #4 ; cmp r2, #9 ; moveq r7, #0x77 ; sub r2, r2, #1 ; cmp r2, #0 ; bne <the load>",
     {0xe4913004u, 0xe3520009u, 0x03a07077u, 0xe2422001u, 0xe3520000u, 0x1afffff9u, 0xe12fff1eu}, 6, 1, false},
    // Two blocks: the load's, which ends at a branch never taken and falls
    // into the count's, which branches back to it.
    {"ldr r3, [r1], #4 ; add r4, r4, r3 ; cmp r2, #100 ; beq <out> ; subs r2, r2, #1 ; bne <the load>",
     {0xe4913004u, 0xe0844003u, 0xe3520064u, 0x0a000002u, 0xe2522001u, 0x1afffff9u, 0xe12fff1eu, 0xe12fff1eu}, 6, 1,
     true},
    // Two blocks that go to each other by a register: r5 and r6, made in
    // front of the first turn. Each `bx` is under a condition -- the first's
    // always holds -- so that the line goes on past it and the routine is
    // one table.
    {"add r5, pc, #20 ; add r6, pc, #0 ; nop ; ldr r3, [r1], #4 ; add r4, r4, r3 ; cmp r2, #100 ; bxne r5 ; "
     "subs r2, r2, #1 ; bxne r6",
     {0xe28f5014u, 0xe28f6000u, 0xe1a00000u, 0xe4913004u, 0xe0844003u, 0xe3520064u, 0x112fff15u, 0xe2522001u,
      0x112fff16u, 0xe12fff1eu},
     6, 0, false, true, 3, 3},
};

int run(const Image& img, GuestMemory& memory, Loader& loader, JitMutation mutate) {
    g_mutate = mutate;
    if (mutate != JitMutation::None) printf("  jit-faults: the JIT is told to commit %s\n", Jit::mutationName(mutate));
    const Layout at;
    std::string err;
    if (!memory.mapRange(at.scratch, at.size, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "m32run-jit: --jit-faults: %s\n", err.c_str());
        return 2;
    }
    // The guest's null page, mapped and readable, as it is under an image
    // whose first segment shares a host page with it: what a load there finds
    // is then the switch's to say and not the host's. Where the image at hand
    // has left the page unmapped it is mapped here, for the length of the run.
    const bool null_was_mapped = memory.isMapped(at.null());
    if (!null_was_mapped && (!memory.mapRange(0, 0x1000, kProtRead | kProtWrite, &err) || !memory.commit(&err))) {
        fprintf(stderr, "m32run-jit: --jit-faults: the null page: %s\n", err.c_str());
        return 2;
    }
    printf("  the guest's null page: %s\n", null_was_mapped ? "the image's first host page has it, readable"
                                                           : "mapped for the run, readable");
    {
        Interpreter probe(img, memory, loader);
        Jit jit(probe, g_mutate);
        if (!jit.available()) {
            fprintf(stderr, "m32run-jit: --jit-faults: no JIT here: %s\n", jit.whyNot());
            return 2;
        }
        printf("  jit code buffer: %s\n", jit.mapping());
    }
    const size_t n = sizeof kCases / sizeof kCases[0];
    memset(memory.host(at.scratch), 0, at.size);
    for (size_t i = 0; i < n; ++i) {
        const Case& c = kCases[i];
        if (c.arm) {
            const uint32_t words[] = {0xe3a07077u, 0xe2818004u, c.compared ? 0xe3520001u : 0xe3a0a001u,
                                      c.arm,       0xe3a09099u, 0xe12fff1eu};
            const uint32_t to = c.kind == Literal ? at.literal_code() : at.arm_code() + uint32_t(i) * kArmSlot;
            for (uint32_t w = 0; w < 6; ++w) memory.write<uint32_t>(to + w * 4, words[w]);
        }
        if (c.thumb) {
            const uint16_t words[] = {0x1d0f, uint16_t(c.compared ? 0x2a01 : 0x46c0), c.thumb, 0x2222, 0x4770, 0xbf00};
            for (uint32_t w = 0; w < 6; ++w) memory.write<uint16_t>(at.thumb_code() + i * kThumbSlot + w * 2, words[w]);
        }
    }
    memory.write<uint32_t>(at.back(), 0xe12fff1eu);
    // vadd.f64 d8, d9, d10 ; vmul.f64 d11, d8, d9 ; vmla.f64 d8, d9, d10 ; bx lr
    {
        const uint32_t words[] = {0xee398b0au, 0xee28bb09u, 0xee098b0au, 0xe12fff1eu};
        for (uint32_t w = 0; w < 4; ++w) memory.write<uint32_t>(at.floats() + w * 4, words[w]);
    }
    for (size_t k = 0; k < sizeof kRounds / sizeof kRounds[0]; ++k)
        for (uint32_t w = 0; w < 10; ++w)
            memory.write<uint32_t>(at.rounds() + uint32_t(k) * 64 + w * 4, kRounds[k].words[w]);
    // The one way code outside an image is run at all.
    noteCodeCopiedOutOfAnImage(at.scratch, at.code_size());
    noteCodeCopiedOutOfAnImage(at.literal_code(), at.literal_size());

    // The memory as every run finds it: each word its own, and where a loaded
    // pc is read from when nothing faults, the routine that returns.
    auto reset = [&] {
        for (uint32_t a = at.scratch + at.code_size(); a < at.hole(); a += 4)
            if (a - at.literal_code() >= at.literal_size()) memory.write<uint32_t>(a, 0xD0000000u + (a - at.scratch));
        for (uint32_t a = at.words() - 16; a < at.words() + 32; a += 4) memory.write<uint32_t>(a, at.back());
        // The same in the null page, where it is this run's to write.
        if (!null_was_mapped)
            for (uint32_t a = at.null() - 16; a < at.null() + 32; a += 4) memory.write<uint32_t>(a, at.back());
    };
    auto digest = [&] {
        return frozen::fnv(frozen::kSeed, memory.host(at.scratch + at.code_size()), at.size - at.code_size());
    };

    // One routine, one way, by one engine. `over` is which word of a block
    // move is the first one over the edge.
    // `kept`, where it is given, is the JIT the run is by, and its
    // interpreter. `asked` is whether the null page's fault is, in the two
    // ways that have the address there.
    auto one = [&](const Case& c, size_t i, bool thumb, Way way, int over, bool by_jit, Kept* kept = nullptr,
                   bool asked = true) {
        Left left;
        reset();
        std::unique_ptr<Interpreter> made;
        if (!kept) made.reset(new Interpreter(img, memory, loader));
        Interpreter& probe = kept ? kept->probe : *made;
        probe.setUseRecompiler(false);
        probe.setRecompilerInner(false);
        // Whatever IOS32_ENGINE gave the run, an engine here is the one it is
        // called: the interpreter is the interpreter, and a JIT is the one
        // made for the probe below.
        std::unique_ptr<Jit> jit;
        if (!kept) {
            probe.setJit(0);
            if (by_jit) jit.reset(new Jit(probe, g_mutate));
        }
        const bool in_null = way == Null || way == NullAnswered;
        // The lowest address the record touches, and the base that puts it
        // there: at the words, or with word `over` the first in the hole.
        const uint32_t lowest_there = at.words();
        const uint32_t lowest_over = at.hole() - 4 * uint32_t(over);
        const uint32_t base_there = lowest_there - uint32_t(c.reach);
        const uint32_t base_over = lowest_over - uint32_t(c.reach);
        const uint32_t base_null = at.null() - uint32_t(c.reach);
        // An access from the pc is placed by its index: the address less what
        // the access reads of the pc, which is eight past the routine's
        // fourth word.
        const uint32_t pc_read = at.arm_code() + uint32_t(i) * kArmSlot + 12 + 8;
        const uint32_t from = c.kind == FromPc ? pc_read : 0;
        const uint32_t base = (way == There ? base_there : in_null ? base_null : base_over) - from;
        uint32_t* r = probe.cpu().r;
        for (int k = 0; k < 16; ++k) r[k] = 0;
        r[4] = 0x44444444u;
        r[5] = 0x55555555u;
        r[6] = 0x66666666u;
        r[13] = at.stack();
        r[c.base] = base;
        // The float registers, each its own: a signalling NaN in each half of every third, which a
        // load or a store that went through a number would quiet.
        for (int k = 0; k < 32; ++k)
            probe.cpu().d[k] = k % 3 == 0 ? 0x7FF4000000000000ull + 0x7FA0000100000001ull * uint64_t(k + 1)
                                          : 0x0D0D0D0D00000000ull + 0x0101010101010101ull * uint64_t(k);
        const uint32_t r1 = c.base == 1 ? base : c.base == 8 ? base - 4 : 0x01010101u;
        const std::vector<uint32_t> args = {c.base == 0 ? base : 0xA0A0A0A0u, r1, 0, c.base == 3 ? base : c.index};
        g_handler = {&left, c.base, base_there - from - base};
        setGuardFaultHook(way == Answered || way == NullAnswered ? &answer : nullptr);
        // The switch is the process's, on as every guest has it, and off for
        // a run that is to read the page.
        setNullPageFaults(in_null && asked);
        const uint32_t fn = c.kind == Literal ? at.literal_code()
                            : thumb           ? (at.thumb_code() + uint32_t(i) * kThumbSlot) | 1u
                                              : at.arm_code() + uint32_t(i) * kArmSlot;
        const uint64_t start = probe.steps();
        left.stop = probe.callPointer(fn, args, 1000);
        setGuardFaultHook(nullptr);
        setNullPageFaults(true);
        memcpy(left.r, probe.cpu().r, sizeof left.r);
        memcpy(left.d, probe.cpu().d, sizeof left.d);
        left.f[0] = probe.cpu().n;
        left.f[1] = probe.cpu().z;
        left.f[2] = probe.cpu().c;
        left.f[3] = probe.cpu().v;
        left.steps = probe.steps() - start;
        left.fused = probe.fusedPairs();
        left.stop_pc = probe.stopPc();
        left.fault_addr = left.stop == StopReason::MemoryFault ? probe.faultAddr() : 0;
        left.want = reinterpret_cast<const Ios32Interpreter*>(&probe)->want_mode;
        left.memory = digest();
        if (jit) left.in_block = jit->stats().faults;
        if (kept) left.in_block = kept->jit.stats().faults;
        return left;
    };

    struct Tally {
        uint64_t runs = 0, agree = 0, differ = 0, in_block = 0, interpreted = 0, misplaced = 0, returned = 0;
    };
    Tally tally[Ways];
    static const char* const kWays[Ways] = {"unmapped", "answered by a handler", "nothing faults",
                                            "the null page, its fault asked for",
                                            "the null page, answered by a handler"};
    uint64_t null_forms = 0;
    uint64_t forms = 0, declined = 0;
    for (size_t i = 0; i < n; ++i) {
        const Case& c = kCases[i];
        for (int thumb = 0; thumb < 2; ++thumb) {
            if (thumb ? !c.thumb : !c.arm) continue;
            ++forms;
            if (!c.compiled) ++declined;
            std::string said;
            bool differs = false;
            // A literal's address is the image's, never in the null page.
            if (loads(c) && c.kind != Literal) ++null_forms;
            for (int way = 0; way < Ways; ++way) {
                if (c.kind == Literal && way != Unmapped) continue;
                const bool in_null = way == Null || way == NullAnswered;
                const int overs = way == There || in_null ? 1 : (c.kind == Many ? c.words : 1);
                for (int over = 0; over < overs; ++over) {
                    const Left a = one(c, i, thumb != 0, Way(way), over, false);
                    const Left b = one(c, i, thumb != 0, Way(way), over, true);
                    Tally& t = tally[way];
                    ++t.runs;
                    // What a way is for: the fault; the handler asked -- and
                    // the routine returning, unless the words that moved
                    // before the fault took the base with them; the routine
                    // returning with nobody asked.
                    // In the null page: a load is the fault, at the address
                    // in the page, and a store is whatever the page makes of
                    // it.
                    const bool as_meant =
                        way == Unmapped   ? a.stop == StopReason::MemoryFault && a.asked == 0
                        : way == Answered ? a.asked >= 1
                        : way == There    ? a.stop == StopReason::Returned && a.asked == 0
                        : !loads(c)    ? true
                        : way == Null     ? a.stop == StopReason::MemoryFault && a.asked == 0 &&
                                                a.fault_addr == at.null()
                                          : a.asked >= 1 && a.told.addr == at.null() && !a.told.write;
                    // And where the fault was taken: in a block for a record
                    // the emitter takes, and never for one it declines. A
                    // fault that is answered may be taken again.
                    // In the null page, a load the emitter takes leaves its
                    // block by the guard, which is a fault put back.
                    const bool placed = in_null ? !loads(c) || !c.compiled ||
                                                      (way == Null ? b.in_block == 1 : b.in_block >= 1)
                                        : way == There || !c.compiled ? b.in_block == 0
                                        : way == Unmapped            ? b.in_block == 1
                                                                     : b.in_block >= 1;
                    if (!placed) ++t.misplaced;
                    t.in_block += b.in_block;
                    if (way != There && !b.in_block && (!in_null || a.stop == StopReason::MemoryFault || a.asked))
                        ++t.interpreted;
                    if ((way == Answered || way == NullAnswered) && a.stop == StopReason::Returned) ++t.returned;
                    if (a == b && as_meant && placed) {
                        ++t.agree;
                        continue;
                    }
                    ++t.differ;
                    differs = true;
                    printf("    %s %s, %s", thumb ? "thumb" : "arm", c.text, kWays[way]);
                    if (c.kind == Many && way != There && !in_null) printf(", word %d the first over the edge", over);
                    printf(": \033[31mJIT differs\033[0m\n");
                    if (!as_meant)
                        printf("      the interpreter: %s, the handler asked %u time(s)\n", stopReasonName(a.stop),
                               a.asked);
                    if (!placed)
                        printf("      faults the JIT took in a block and put back: %llu, of a record the emitter %s\n",
                               (unsigned long long)b.in_block, c.compiled ? "takes" : "declines");
                    say(a, b);
                }
            }
            // A line a form: what the unmapped run comes to, by the
            // interpreter, and where the JIT took it.
            const Left a = one(c, i, thumb != 0, Unmapped, 0, false);
            printf("  %-5s %-30s %s at %#x, %llu instruction(s) in; %s%s\n", thumb ? "thumb" : "arm", c.text,
                   stopReasonName(a.stop), a.fault_addr, (unsigned long long)a.steps,
                   c.compiled ? "in a block" : "the interpreter's record", differs ? "; DIFFERS" : "");
        }
    }
    bool bad = false;
    for (int way = 0; way < Ways; ++way) {
        const Tally& t = tally[way];
        printf("  jit-faults, %s: %llu runs of %llu forms, %llu agree, %llu differ; %llu fault(s) put back to their "
               "record from inside a block, %llu taken by the interpreter in a record the emitter declines\n",
               kWays[way], (unsigned long long)t.runs, (unsigned long long)forms, (unsigned long long)t.agree,
               (unsigned long long)t.differ, (unsigned long long)t.in_block, (unsigned long long)t.interpreted);
        if (way == Answered)
            printf("    the handler's answer let %llu of them return; in the others the words that moved before the "
                   "fault had moved the base\n", (unsigned long long)t.returned);
        if (way == NullAnswered)
            printf("    %llu of the forms are a load, which is what the fault is of; the handler's "
                   "answer let %llu of the runs return\n", (unsigned long long)null_forms,
                   (unsigned long long)t.returned);
        bad |= t.differ != 0 || t.misplaced != 0;
    }
    // The switch thrown under one JIT: `ldr r0, [r1]` with its address in the
    // null page, by one interpreter and its JIT, with the switch off, on, off
    // and on again. What the JIT compiled is dropped each time, so the load's
    // block is made four times, and each run is the interpreter's own: the
    // page read, the fault, the page read, the fault.
    {
        const Case& c = kCases[0];
        Kept kept(img, memory, loader);
        const uint64_t before = kept.jit.stats().blocks;
        uint64_t agree = 0, faulted = 0, last_in_block = 0;
        std::string made;
        for (int turn = 0; turn < 4; ++turn) {
            const bool on = turn % 2 != 0;
            const Left a = one(c, 0, false, Null, 0, false, nullptr, on);
            const Left b = one(c, 0, false, Null, 0, true, &kept, on);
            const uint64_t in_block = b.in_block - last_in_block;
            last_in_block = b.in_block;
            const bool as_meant = on ? a.stop == StopReason::MemoryFault && in_block == 1
                                     : a.stop == StopReason::Returned && in_block == 0;
            if (a == b && as_meant) {
                ++agree;
            } else {
                bad = true;
                printf("    the switch %s, turn %d: \033[31mJIT differs\033[0m\n", on ? "on" : "off", turn);
                say(a, b);
            }
            if (a.stop == StopReason::MemoryFault) ++faulted;
            made += (made.empty() ? "" : ", ") + std::to_string(kept.jit.stats().blocks - before);
        }
        printf("  jit-faults, the switch thrown under one JIT: 4 runs of one load, off and on by turns, %llu agree; "
               "%llu fault; blocks made by the end of each: %s\n", (unsigned long long)agree,
               (unsigned long long)faulted, made.c_str());
    }
    // A block not entered: four records of arithmetic on doubles and a
    // return, by one interpreter and its JIT, with FPSCR's length and stride
    // nought, a length of four, a length and a stride of two, and nought
    // again. The block is made once. With either set it answers that it was
    // not entered, and the interpreter walks its four records, each
    // arithmetic one of them several instructions on a run of registers.
    {
        Kept kept(img, memory, loader);
        static const uint32_t kFpscr[] = {0, 3u << 16, (3u << 16) | (3u << 20), 0};
        const size_t not_entered = IOS32_TALLY_WALKED - 1;
        const bool named = Jit::walkedCause(not_entered).find("not entered") != std::string::npos;
        uint64_t agree = 0, vector_runs = 0;
        uint64_t scalar[32] = {};
        std::string walked, made;
        uint64_t last_walked = 0;
        bool as_meant = named;
        for (int turn = 0; turn < 4; ++turn) {
            Left got[2];
            for (int by_jit = 0; by_jit < 2; ++by_jit) {
                std::unique_ptr<Interpreter> plain;
                if (!by_jit) {
                    plain.reset(new Interpreter(img, memory, loader));
                    plain->setJit(0);
                }
                Interpreter& probe = by_jit ? kept.probe : *plain;
                probe.setUseRecompiler(false);
                probe.setRecompilerInner(false);
                for (int k = 0; k < 16; ++k) probe.cpu().r[k] = 0;
                probe.cpu().r[13] = at.stack();
                // Doubles that are each their own, so that an element of a
                // run added where one alone should be shows.
                for (int k = 0; k < 32; ++k) {
                    const double v = 1.5 + 0.25 * k;
                    memcpy(&probe.cpu().d[k], &v, 8);
                }
                probe.cpu().fpscr = kFpscr[turn];
                Left& left = got[by_jit];
                const uint64_t start = probe.steps();
                left.stop = probe.callPointer(at.floats(), {0, 0, 0, 0}, 1000);
                memcpy(left.r, probe.cpu().r, sizeof left.r);
                memcpy(left.d, probe.cpu().d, sizeof left.d);
                left.steps = probe.steps() - start;
                left.stop_pc = probe.stopPc();
            }
            const Jit::Stats st = kept.jit.stats();
            const uint64_t now = st.walked_by[not_entered] - last_walked;
            last_walked = st.walked_by[not_entered];
            const bool set = kFpscr[turn] != 0;
            // Under a length the doubles come out other than the scalar
            // run's: that is what shows a block entered where it should not
            // have been.
            if (turn == 0) memcpy(scalar, got[0].d, sizeof scalar);
            if (set && memcmp(got[0].d, scalar, sizeof scalar) != 0) ++vector_runs;
            if (got[0] == got[1] && got[0].stop == StopReason::Returned && got[0].steps == 4 &&
                now == (set ? 4u : 0u) && st.blocks == 1) {
                ++agree;
            } else {
                as_meant = false;
                bad = true;
                printf("    FPSCR %#x, turn %d: \033[31mJIT differs\033[0m, or %llu instruction(s) walked for a block "
                       "not entered and %llu block(s) made\n", kFpscr[turn], turn, (unsigned long long)now,
                       (unsigned long long)st.blocks);
                say(got[0], got[1]);
            }
            walked += (walked.empty() ? "" : ", ") + std::to_string(now);
            made += (made.empty() ? "" : ", ") + std::to_string(st.blocks);
        }
        printf("  jit-faults, a block not entered: 4 runs of four records of arithmetic on doubles under one JIT, "
               "FPSCR's length and stride nought, set, set and nought, %llu agree%s; instructions walked for a block "
               "not entered in each: %s; blocks made by the end of each: %s\n", (unsigned long long)agree,
               as_meant && vector_runs == 2 ? "" : " -- NOT as meant", walked.c_str(), made.c_str());
        if (vector_runs != 2) bad = true;
    }
    // A fault in a later turn of a block that goes round: each routine with
    // its third turn's load the first word over the edge, nobody answering;
    // the same answered by a handler, which moves the base to where words
    // are and has the load made again, so that the turns go on to the count's
    // end; and with the words there from the start, ten turns and no fault.
    {
        const size_t count = sizeof kRounds / sizeof kRounds[0];
        uint64_t runs = 0, agree = 0, in_block = 0, turned = 0, linked = 0, probed = 0;
        auto round = [&](size_t k, Way way, bool by_jit, Jit::Stats* made) {
            Left left;
            reset();
            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            probe.setRecompilerInner(false);
            probe.setJit(0);
            std::unique_ptr<Jit> jit;
            if (by_jit) jit.reset(new Jit(probe, g_mutate));
            // Two words before the edge: the third turn's load is over it.
            const uint32_t base = way == There ? at.words() : at.hole() - 4 * kRounds[k].sound;
            uint32_t* r = probe.cpu().r;
            for (int i = 0; i < 16; ++i) r[i] = 0;
            r[4] = 0x44444444u;
            r[7] = 0x07070707u;
            r[13] = at.stack();
            g_handler = {&left, 1, at.words() - at.hole()};
            setGuardFaultHook(way == Answered ? &answer : nullptr);
            const uint64_t start = probe.steps();
            left.stop = probe.callPointer(at.rounds() + uint32_t(k) * 64, {0xA0A0A0A0u, base, 10, 0}, 1000);
            setGuardFaultHook(nullptr);
            memcpy(left.r, probe.cpu().r, sizeof left.r);
            memcpy(left.d, probe.cpu().d, sizeof left.d);
            left.f[0] = probe.cpu().n;
            left.f[1] = probe.cpu().z;
            left.f[2] = probe.cpu().c;
            left.f[3] = probe.cpu().v;
            left.steps = probe.steps() - start;
            left.fused = probe.fusedPairs();
            left.stop_pc = probe.stopPc();
            left.fault_addr = left.stop == StopReason::MemoryFault ? probe.faultAddr() : 0;
            left.want = reinterpret_cast<const Ios32Interpreter*>(&probe)->want_mode;
            left.memory = digest();
            if (jit) {
                *made = jit->stats();
                left.in_block = made->faults;
            }
            return left;
        };
        for (size_t k = 0; k < count; ++k) {
            const Round& c = kRounds[k];
            bool differs = false;
            uint64_t turns_before = 0;
            for (Way way : {Unmapped, Answered, There}) {
                Jit::Stats made;
                const Left a = round(k, way, false, &made);
                const Left b = round(k, way, true, &made);
                ++runs;
                in_block += b.in_block;
                // Two turns and no more before the fault, by the interpreter's
                // own count, which has the load that faulted as an instruction
                // too -- and twice where a handler had it made again, with the
                // return at the end; and by the JIT's, the one block made that
                // goes round, entered and gone round in twice by the fault.
                //
                // Of the two blocks that go to each other: the loop comes to
                // each once, and links the fall and the branch back; the
                // second turn's second block and the third turn's first are
                // entered by those. With nothing faulting the eighteen of the
                // twenty are, less the first three, and the fall into the
                // return is linked too.
                //
                // Of the two that go to each other by a register: the loop
                // arrives at each twice before the table has it, the first
                // turn's load being in the block the routine begins with;
                // the third turn's count and the fourth turn's load are
                // entered from the block before. With nothing faulting the
                // fifteen after that are: eight counts and seven loads.
                const uint64_t before = c.lead + uint64_t(c.sound) * c.records;
                const bool links = Jit::links();
                const bool went = c.chain || c.by_register ? made.rounds == 0 && made.turns == 0 : made.rounds == 1;
                const auto came = [&](uint64_t by_links, uint64_t linked_so, uint64_t by_register, uint64_t turns) {
                    return c.by_register ? made.probed == (links ? by_register : 0u) && made.linked == 0
                           : c.chain     ? made.links == (links ? by_links : 0u) &&
                                           made.linked == (links ? linked_so : 0u) && made.probed == 0
                                         : made.turns == turns && made.probed == 0;
                };
                const bool as_meant =
                    way == Unmapped   ? a.stop == StopReason::MemoryFault && a.fault_addr == at.hole() &&
                                            a.steps == before + 1 && a.fused == 2 * uint64_t(c.pairs) && b.in_block == 1 &&
                                            went && came(2, 2, 2, 2)
                    : way == Answered ? a.stop == StopReason::Returned && a.asked == 1 && b.in_block == 1 &&
                                            a.steps == c.lead + 10 * uint64_t(c.records) + 2
                                      : a.stop == StopReason::Returned && a.asked == 0 && b.in_block == 0 && went &&
                                            came(3, 17, 15, 9);
                if (way == Unmapped) turns_before = c.by_register ? made.probed : c.chain ? made.linked : made.turns;
                turned += made.turns;
                linked += made.linked;
                probed += made.probed;
                if (a == b && as_meant) {
                    ++agree;
                    continue;
                }
                differs = true;
                bad = true;
                printf("    a block that goes round, %s, %s: \033[31mJIT differs\033[0m\n", c.text, kWays[way]);
                if (!as_meant)
                    printf("      not as meant: the interpreter %s after %llu instruction(s), the handler asked %u "
                           "time(s); the JIT put %llu fault(s) back, made %llu block(s) that go round and took %llu "
                           "turn(s) inside, made %llu link(s) and entered %llu block(s) by one, and %llu from a "
                           "way out by a register\n",
                           stopReasonName(a.stop), (unsigned long long)a.steps, a.asked,
                           (unsigned long long)b.in_block, (unsigned long long)made.rounds,
                           (unsigned long long)made.turns, (unsigned long long)made.links,
                           (unsigned long long)made.linked, (unsigned long long)made.probed);
                say(a, b);
            }
            printf("  round %-80s the fault in its %s turn, %llu %s before it%s\n", c.text,
                   c.sound == 2 ? "third" : "fourth", (unsigned long long)turns_before,
                   c.by_register ? "block(s) entered from a way out by a register"
                   : c.chain     ? "block(s) entered by a link"
                                 : "turn(s) taken inside",
                   differs ? "; DIFFERS" : "");
        }
        printf("  jit-faults, a fault in a later turn of a block that goes round, and in a block entered by a link: "
               "%llu runs of %llu routines -- unmapped, answered by a handler, nothing faults -- %llu agree; %llu "
               "fault(s) put back to their record from inside a block, %llu turn(s) taken inside, %llu block(s) "
               "entered by a link, %llu from a way out by a register\n",
               (unsigned long long)runs, (unsigned long long)count, (unsigned long long)agree,
               (unsigned long long)in_block, (unsigned long long)turned, (unsigned long long)linked,
               (unsigned long long)probed);
    }
    printf("  jit-faults: %llu of the forms are records the emitter declines\n", (unsigned long long)declined);
    return bad ? 1 : 0;
}

}  // namespace jitfaults
