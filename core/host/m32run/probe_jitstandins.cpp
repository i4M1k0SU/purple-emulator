// Part of core/host/m32run.cpp: `m32run-jit IMAGE --classes 0 --mix FILE --jit-standins`, a session with more than one stand-in through the JIT.
//
// A guest function the host answers for itself is known to an interpreter by
// its address, and an arrival there is the host's to answer. The Rust loop,
// and the JIT whose arrivals are that loop's, used to be told of one such
// address; an interpreter with two had every arrival of every slice asked of
// the C++ and no slice handed to its JIT, and said neither. It is told of
// all of them now (Interpreter::settleStandins, at_standin in
// rust/crates/ios32-interpreter/src/run.rs), and this asks what that
// promises, of interpreters with one, two and three:
//
//   the one is the image's own -- the function the staged image has a
//   stand-in for; the second is a function written here, far above the
//   image, so that every address of the image lies between two stand-ins;
//   the third is another function of the image, between them.
//
// One routine written here is run by the interpreter and by a JIT, an
// interpreter each. It calls three functions through a register, branches to
// the first again with the return address in lr and no call, and calls a
// function of the profile that has no stand-in and lies between two that
// have. A stand-in here is the inflating one, so each of the four answers a
// buffer of the guest's heap with the text the routine handed it deflated:
// what is compared is the text, and the count of calls the stand-in
// answered, which is four where every arrival was the host's.
//
// A second routine calls the function written here from the straight line
// the function is itself part of, so that the two are one run of records and
// the call arrives on a record of the table the last fetch landed in -- the
// arrival the Rust loop takes by itself, asking nobody, unless it was told a
// stand-in is there. With the stand-in it is the host's and answers the
// text; without, the function's own body answers its own number. And the
// same function is fallen into from the instruction before it, which is no
// arrival: its own body runs, a stand-in or not.
//
// A third routine, in front of the second and in the same straight line again
// -- it too ends in a return under a condition -- calls that function five
// times from a loop. A JIT links a block's way out to the block at its
// address, so that the next thread to leave by it goes there with no arrival
// -- and an arrival at a stand-in is the host's. With no stand-in there, the
// two ways out that call the function are linked to its block, and five calls
// run its body. With one, they are never linked: each of the five calls
// arrives, and is answered with the text; the links made are the loop's own
// two, which go nowhere a stand-in is. `--mutate link-standin` has the JIT
// link the way out all the same, to where the first answered call came back
// to: the calls after it are not made at all, and that shows here.
//
// A fourth routine is for two interpreters of one JIT whose tables differ,
// which a session has where a library was loaded between their making: one
// has a stand-in at a function the other has none at. The function is a loop
// of one block -- its last instruction branches to its first -- and is fallen
// into from an instruction no block takes, which is no arrival: its body
// runs once, a stand-in or not, and each turn after that is an arrival at its
// first instruction. A block that branches to its own start goes round inside
// itself, with no arrival, where the arrival would be the loop's own. For the
// interpreter with no stand-in it is; for the one that has one the second
// turn is the host's, answered with the text. So the block made for the
// first goes round five times for it, and when the second has run a slice in
// the same JIT it goes round for neither: the second is answered by its
// stand-in after one turn, as the interpreter answers it. `--mutate
// turn-standin` has the JIT ask only the interpreter the block was made for:
// the second goes round past its stand-in, and that shows here.
//
// And a fifth, for the same two: it calls the function written here five
// times through a register, from the straight line the function is part of. A
// JIT keeps the arrivals it has an answer for in a table, by the address and
// the instruction set; its loop asks the table before it makes an arrival,
// and a block that leaves by what a register holds asks it in its own words
// and goes on into the block it finds: so a call through a register, and its
// return, to a block that is made already cost no arrival and no loop. An
// answer is put there only where the arrival is the loop's own for every
// interpreter that has run a slice in the JIT. For the interpreter with no
// stand-in at the function the table answers the calls after the second;
// when the one that has a stand-in there runs its first slice the table is
// emptied, and each of its five calls is the host's, answered with the text. `--mutate probe-standin` leaves the answers where
// they were: the second's calls are answered with the function's own block.
//
// What a JIT made is said too: it compiled blocks, entered them, and ran in
// them most of what its slices ran.
namespace jitstandins {

// A function of the profile that compiles whole and calls nothing: the one
// with no stand-in, between two that have. The mix's compute-only one (--mix).
inline uint32_t plainFunction() { return mixOf(kMixComputeOnly).front(); }

// Where in the scratch everything is. The plain function has the first
// kilobyte and the stack the end.
constexpr uint32_t kRoutine = kMixScratch + 0x8000;
constexpr uint32_t kInner = kMixScratch + 0x8800;
// The instruction of the second routine that the function is fallen into
// from, where r4 is nought; and the function.
constexpr uint32_t kFall = kInner + 28;
constexpr uint32_t kOwn = kInner + 40;
// The third routine, in front of the second; and how often it calls the
// function.
constexpr uint32_t kAgain = kInner - 48;
constexpr uint32_t kCalls = 5;
// The fourth routine; the function it falls into, which branches to its own
// first instruction; and how many turns that takes.
constexpr uint32_t kRound = kMixScratch + 0x8c00;
constexpr uint32_t kRoundFn = kRound + 16;
constexpr uint32_t kTurns = 5;
// The fifth routine, in front of the third in the same straight line, and how
// often it calls the function through a register.
constexpr uint32_t kByRegister = kAgain - 52;
constexpr uint32_t kCallsByRegister = 5;
constexpr uint32_t kTable = kMixScratch + 0x9000;
constexpr uint32_t kDeflated = kMixScratch + 0x9100;
constexpr uint32_t kLength = kMixScratch + 0x9200;
// What the function written here answers when its own body runs.
constexpr uint32_t kOwnAnswer = 0x1122;

// The table the routine reads: three functions to call, the plain one, the
// stream and its length, where the length of the text is written, and after
// those what each of the five came back with.
enum Slot : uint32_t {
    Fn0 = 0, Fn1 = 4, Fn2 = 8, FnPlain = 12, Buffer = 16, Size = 20, LengthAt = 24,
    Got0 = 28, Got1 = 32, Got2 = 36, GotBranch = 40, PlainArg = 44, GotPlain = 48,
};

const uint32_t kRoutineWords[] = {
    0xe92d40f0,  // push {r4-r7, lr}
    0xe1a04000,  // mov r4, r0
    // the first, called
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,  // r0-r3: the stream, its length, 0, where the length goes
    0xe5945000,  // ldr r5, [r4, #Fn0]
    0xe12fff35,  // blx r5
    0xe584001c,  // str r0, [r4, #Got0]
    // the second
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,
    0xe5945004,  // ldr r5, [r4, #Fn1]
    0xe12fff35,
    0xe5840020,  // str r0, [r4, #Got1]
    // the third
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,
    0xe5945008,  // ldr r5, [r4, #Fn2]
    0xe12fff35,
    0xe5840024,  // str r0, [r4, #Got2]
    // the first again, by a branch that is no call: lr is set by hand
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,
    0xe5945000,
    0xe28fe000,  // add lr, pc, #0: the instruction after the branch
    0xe12fff15,  // bx r5
    0xe5840028,  // str r0, [r4, #GotBranch]
    // the plain one
    0xe594002c,  // ldr r0, [r4, #PlainArg]
    0xe594500c,  // ldr r5, [r4, #FnPlain]
    0xe12fff35,
    0xe5840030,  // str r0, [r4, #GotPlain]
    0xe3a00000,  // mov r0, #0
    0xe8bd80f0,  // pop {r4-r7, pc}
};

// The second routine and, in the same straight line, the function written
// here: a return that is conditional does not end the line.
const uint32_t kInnerWords[] = {
    0xe92d4010,  // push {r4, lr}
    0xe1a04000,  // mov r4, r0
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,  // r0-r3, as the first routine has them
    0xeb000002,  // bl kOwn
    // kFall:
    0xe3540000,  // cmp r4, #0
    0x18bd8010,  // popne {r4, pc}
    // What is after an instruction that may write the pc is arrived at, taken
    // or not; so one more, which the function is fallen into from.
    0xe1a00000,  // mov r0, r0
    // kOwn:
    0xe92d4010,  // push {r4, lr}
    0xe3a00c11,  // mov r0, #0x1100
    0xe2800022,  // add r0, r0, #0x22
    0xe8bd8010,  // pop {r4, pc}
};

// The third routine, which the second comes after: it returns under a
// condition that always holds, so that the line goes on from it.
const uint32_t kAgainWords[] = {
    0xe92d4030,  // push {r4, r5, lr}
    0xe1a04000,  // mov r4, r0
    0xe3a05005,  // mov r5, #kCalls
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,  // r0-r3, as the first routine has them
    0xeb00000d,  // bl kOwn
    0xe2555001,  // subs r5, r5, #1
    0x1afffff8,  // bne <the four loads>
    0xe3540000,  // cmp r4, #0
    0x18bd8030,  // popne {r4, r5, pc}
};
static_assert(sizeof kAgainWords == kInner - kAgain, "the second routine comes straight after the third");

// The fifth routine, which the third comes after: it calls what the table's
// first slot names through a register, five times, and returns under a
// condition that always holds, so that the line goes on from it.
const uint32_t kByRegisterWords[] = {
    0xe92d4070,  // push {r4, r5, r6, lr}
    0xe1a04000,  // mov r4, r0
    0xe3a05005,  // mov r5, #kCallsByRegister
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,  // r0-r3, as the first routine has them
    0xe5946000,  // ldr r6, [r4, #Fn0]
    0xe12fff36,  // blx r6
    0xe2555001,  // subs r5, r5, #1
    0x1afffff7,  // bne <the four loads>
    0xe3540000,  // cmp r4, #0
    0x18bd8070,  // popne {r4, r5, r6, pc}
};
static_assert(sizeof kByRegisterWords == kAgain - kByRegister, "the third routine comes straight after the fifth");

// The fourth routine: a function that is a loop of one block, fallen into.
const uint32_t kRoundWords[] = {
    0xe1a04000,  // mov r4, r0
    0xe3a05005,  // mov r5, #kTurns
    0xe3a06000,  // mov r6, #0
    0xe1a01061,  // mov r1, r1, rrx: a rotate through the carry, which no block takes
    // kRoundFn:
    0xe92d4080,  // push {r7, lr}
    0xe8bd4080,  // pop {r7, lr}
    0xe2866001,  // add r6, r6, #1
    0xe5940010, 0xe5941014, 0xe3a02000, 0xe5943018,  // r0-r3, as the first routine has them
    0xe2555001,  // subs r5, r5, #1
    0x1afffff6,  // bne kRoundFn
    0xe1a00006,  // mov r0, r6
    0xe12fff1e,  // bx lr
};

// "a stand-in answers for the guest's own function\n" three times, deflated.
const char kText[] = "a stand-in answers for the guest's own function\n"
                     "a stand-in answers for the guest's own function\n"
                     "a stand-in answers for the guest's own function\n";
const uint8_t kStream[] = {
    0x78, 0xda, 0x4b, 0x54, 0x28, 0x2e, 0x49, 0xcc, 0x4b, 0xd1, 0xcd, 0xcc, 0x53, 0x48, 0xcc, 0x2b, 0x2e, 0x4f, 0x2d, 0x2a,
    0x56, 0x48, 0xcb, 0x2f, 0x52, 0x28, 0xc9, 0x48, 0x55, 0x48, 0x2f, 0x4d, 0x2d, 0x2e, 0x51, 0x2f, 0x56, 0xc8, 0x2f, 0xcf,
    0x53, 0x48, 0x2b, 0xcd, 0x4b, 0x2e, 0xc9, 0xcc, 0xcf, 0xe3, 0x4a, 0xa4, 0xb1, 0x7a, 0x00, 0xd2, 0x43, 0x34, 0x51,
};

// Whether a function begins by pushing, as Interpreter::takeStandin asks it.
inline bool beginsByPushing(GuestMemory& memory, uint32_t addr) {
    const uint32_t at = addr & ~1u;
    if (memory.regionEnd(at) < uint64_t(at) + 4) return false;
    const uint16_t h = memory.read<uint16_t>(at);
    const uint32_t w = memory.read<uint32_t>(at);
    return (addr & 1) ? ((h & 0xFE00u) == 0xB400u || (w & 0x0000FFFFu) == 0x0000E92Du)
                      : ((w & 0x0FFF0000u) == 0x092D0000u);
}

// Whether `at` is the text.
inline bool isText(GuestMemory& memory, uint32_t at) {
    return at && memory.regionEnd(at) >= uint64_t(at) + sizeof kText - 1 &&
           !memcmp(memory.host(at), kText, sizeof kText - 1);
}

// What one run of the routine left: how it stopped, after how many
// instructions, which of the four answers were the text, what the plain
// function answered and left of its kilobyte, and how many calls the
// stand-in answered.
struct Left {
    StopReason stop = StopReason::Running;
    uint64_t steps = 0;
    uint32_t r0 = 0;
    bool text[4] = {};
    uint32_t length = 0;
    uint64_t plain = 0;
    uint64_t answered = 0;
    bool same(const Left& o) const {
        return stop == o.stop && steps == o.steps && r0 == o.r0 && !memcmp(text, o.text, sizeof text) &&
               length == o.length && plain == o.plain && answered == o.answered;
    }
};

inline void fill(GuestMemory& memory, const uint32_t fns[3]) {
    memset(memory.host(kMixScratch), 0, kMixScratchSize);
    uint32_t x = 0x12345678u;
    for (uint32_t i = 0; i < 0x400; i += 4) {
        x = x * 1664525u + 1013904223u;
        memory.write<uint32_t>(kMixScratch + i, x);
    }
    for (size_t w = 0; w < sizeof kRoutineWords / 4; ++w) memory.write<uint32_t>(kRoutine + uint32_t(w) * 4, kRoutineWords[w]);
    for (size_t w = 0; w < sizeof kInnerWords / 4; ++w) memory.write<uint32_t>(kInner + uint32_t(w) * 4, kInnerWords[w]);
    for (size_t w = 0; w < sizeof kAgainWords / 4; ++w) memory.write<uint32_t>(kAgain + uint32_t(w) * 4, kAgainWords[w]);
    for (size_t w = 0; w < sizeof kRoundWords / 4; ++w) memory.write<uint32_t>(kRound + uint32_t(w) * 4, kRoundWords[w]);
    for (size_t w = 0; w < sizeof kByRegisterWords / 4; ++w)
        memory.write<uint32_t>(kByRegister + uint32_t(w) * 4, kByRegisterWords[w]);
    memcpy(memory.host(kDeflated), kStream, sizeof kStream);
    memory.write<uint32_t>(kTable + Fn0, fns[0]);
    memory.write<uint32_t>(kTable + Fn1, fns[1]);
    memory.write<uint32_t>(kTable + Fn2, fns[2]);
    memory.write<uint32_t>(kTable + FnPlain, plainFunction());
    memory.write<uint32_t>(kTable + Buffer, kDeflated);
    memory.write<uint32_t>(kTable + Size, sizeof kStream);
    memory.write<uint32_t>(kTable + LengthAt, kLength);
    memory.write<uint32_t>(kTable + PlainArg, kMixScratch);
}

// The routine once over `probe`, calling `fns`.
inline Left once(GuestMemory& memory, Interpreter& probe, const uint32_t fns[3]) {
    fill(memory, fns);
    for (uint32_t& r : probe.cpu().r) r = 0;
    probe.cpu().sp() = kMixScratch + kMixScratchSize - 4096;
    const uint64_t before = probe.steps();
    const uint64_t answered = ios32_standin_calls(uint32_t(StandinId::StbiZlibDecodeMallocGuesssize));
    Left left;
    left.stop = probe.callPointer(kRoutine, {kTable}, 2000000);
    left.steps = probe.steps() - before;
    left.r0 = probe.cpu().r[0];
    left.answered = ios32_standin_calls(uint32_t(StandinId::StbiZlibDecodeMallocGuesssize)) - answered;
    left.length = memory.read<uint32_t>(kLength);
    const uint32_t got[4] = {Got0, Got1, Got2, GotBranch};
    for (int k = 0; k < 4; ++k) {
        const uint32_t at = memory.read<uint32_t>(kTable + got[k]);
        left.text[k] = isText(memory, at);
    }
    left.plain = frozen::fnv(frozen::kSeed, memory.host(kMixScratch), 0x400);
    const uint32_t r0 = memory.read<uint32_t>(kTable + GotPlain);
    left.plain = frozen::fnv(left.plain, &r0, sizeof r0);
    return left;
}

// What a call of `fn` with `arg` answered: the text, or else what r0 is when
// it returns, after how many instructions, with how many calls answered by
// the stand-in on the way.
struct Answer {
    bool returned = false, text = false;
    uint32_t r0 = 0;
    uint64_t steps = 0, answered = 0;
    bool operator==(const Answer& o) const {
        return returned == o.returned && text == o.text && r0 == o.r0 && steps == o.steps && answered == o.answered;
    }
};

inline Answer ask(GuestMemory& memory, Interpreter& probe, uint32_t fn, const std::vector<uint32_t>& args,
                  uint64_t budget = 1000) {
    for (uint32_t& r : probe.cpu().r) r = 0;
    probe.cpu().sp() = kMixScratch + kMixScratchSize - 4096;
    const uint64_t answered = ios32_standin_calls(uint32_t(StandinId::StbiZlibDecodeMallocGuesssize));
    const uint64_t before = probe.steps();
    Answer a;
    a.returned = probe.callPointer(fn, args, budget) == StopReason::Returned;
    a.steps = probe.steps() - before;
    a.answered = ios32_standin_calls(uint32_t(StandinId::StbiZlibDecodeMallocGuesssize)) - answered;
    a.text = a.returned && isText(memory, probe.cpu().r[0]);
    a.r0 = a.text ? 0 : probe.cpu().r[0];
    return a;
}

int run(const Image& img, GuestMemory& memory, Loader& loader, JitMutation mutate) {
    if (mutate != JitMutation::None) printf("  jit-standins: the JIT is told to commit %s\n", Jit::mutationName(mutate));
    std::string err;
    if (!memory.mapRange(kMixScratch, kMixScratchSize, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    if (getenv("IOS32_ENGINE")) {
        fprintf(stderr, "m32run-jit: --jit-standins makes its own JITs: run it without IOS32_ENGINE\n");
        return 2;
    }
    if (!ios32_standins_enabled() || !ios32_standins_heap()) {
        fprintf(stderr, "m32run-jit: --jit-standins: stand-ins are off (IOS32_NO_STANDINS) or there is no heap\n");
        return 2;
    }
    // The image's own: the one function it has a stand-in for, the inflating one.
    uint32_t own = 0;
    for (uint32_t k = 0; k < img.substitutionCount(); ++k)
        if (img.substitutions()[k].id == uint32_t(StandinId::StbiZlibDecodeMallocGuesssize)) own = img.substitutions()[k].addr;
    if (img.substitutionCount() != 1 || !own) {
        fprintf(stderr, "m32run-jit: --jit-standins wants an image with one stand-in, the inflating one: this has %u\n",
                img.substitutionCount());
        return 2;
    }
    // Another function of the image, between that one and the plain one,
    // that begins by pushing: the third stand-in is put there.
    const uint32_t plain_fn = plainFunction();
    uint32_t between = 0;
    for (uint32_t i = 0; i < img.functionCount() && !between; ++i) {
        const uint32_t f = img.functionStarts()[i];
        if ((f & ~1u) > (own & ~1u) + 0x1000 && (f & ~1u) + 0x1000 < plain_fn && beginsByPushing(memory, f)) between = f;
    }
    if (!between) {
        fprintf(stderr, "m32run-jit: --jit-standins: no function between %#x and %#x begins by pushing\n", own, plain_fn);
        return 2;
    }
    {
        Interpreter probe(img, memory, loader);
        Jit jit(probe);
        if (!jit.available()) {
            fprintf(stderr, "m32run-jit: --jit-standins: no JIT here: %s\n", jit.whyNot());
            return 2;
        }
        printf("  jit code buffer: %s\n", jit.mapping());
    }
    // The one way code outside an image is run at all.
    noteCodeCopiedOutOfAnImage(kRoutine, sizeof kRoutineWords);
    noteCodeCopiedOutOfAnImage(kByRegister, sizeof kByRegisterWords + sizeof kAgainWords + sizeof kInnerWords);
    noteCodeCopiedOutOfAnImage(kRound, sizeof kRoundWords);
    printf("  stand-ins: the image's own at %#x, one put at %#x of the image, one at %#x written here; "
           "%#x between them has none\n", own, between, kOwn, plain_fn);

    bool good = true;
    auto say = [&](const char* what, bool ok) {
        printf("  %s: %s\n", what, ok ? "yes" : "\033[31mNO\033[0m");
        good &= ok;
    };
    const StandinId inflating = StandinId::StbiZlibDecodeMallocGuesssize;
    struct Case {
        const char* name;
        uint32_t fns[3];
        // Which of the two more stand-ins the interpreters are given.
        bool here, in_image;
    };
    const Case cases[] = {
        {"one stand-in", {own, own, own}, false, false},
        {"two stand-ins", {own, kOwn, kOwn}, true, false},
        {"three stand-ins", {own, between, kOwn}, true, true},
    };
    Left first{};
    for (const Case& c : cases) {
        const uint32_t registered = ios32_standins_registered();
        Interpreter plain(img, memory, loader), probe(img, memory, loader);
        for (Interpreter* in : {&plain, &probe}) {
            if (c.here) in->addStandin(kOwn, inflating);
            if (c.in_image) in->addStandin(between, inflating);
        }
        const uint32_t more = ios32_standins_registered() - registered;
        const uint32_t wanted_more = 2 * (1 + (c.here ? 1 : 0) + (c.in_image ? 1 : 0));
        const Left wanted = once(memory, plain, c.fns);
        // The third routine before the second, the first time of all: what is
        // lowered where the guest arrives is then one line from its first
        // instruction to the function's last, and one table. A stand-in's
        // answer is charged to the slice as a compiled body's is, so the five
        // of them want more of a budget than the instructions do.
        const Answer wanted_again = ask(memory, plain, kAgain, {kTable}, 100000);
        const Answer wanted_inner = ask(memory, plain, kInner, {kTable});
        const Answer wanted_fallen = ask(memory, plain, kFall, {});
        Jit jit(probe, mutate);
        const uint64_t from = probe.steps();
        const Left got = once(memory, probe, c.fns);
        const Answer got_inner = ask(memory, probe, kInner, {kTable});
        const Answer got_fallen = ask(memory, probe, kFall, {});
        const uint64_t links_before = jit.stats().links;
        const Answer got_again = ask(memory, probe, kAgain, {kTable}, 100000);
        const uint64_t ran = probe.steps() - from;
        const Jit::Stats st = jit.stats();
        printf("  %s: the interpreter %s after %llu instructions, %llu calls answered by the stand-in; the JIT %s "
               "after %llu, %llu answered, in %llu blocks of %llu records entered %llu times, %llu instructions "
               "inside blocks and %llu walked\n",
               c.name, stopReasonName(wanted.stop), (unsigned long long)wanted.steps,
               (unsigned long long)wanted.answered, stopReasonName(got.stop), (unsigned long long)got.steps,
               (unsigned long long)got.answered, (unsigned long long)st.blocks, (unsigned long long)st.records,
               (unsigned long long)st.entries, (unsigned long long)st.in_blocks, (unsigned long long)st.walked);
        std::string what = std::string(c.name) + ": every stand-in asked for was taken, by both interpreters";
        say(what.c_str(), more == wanted_more);
        what = std::string(c.name) + ": the interpreter returns, each of the three calls and the branch that is no "
                                     "call answered by the stand-in with the text";
        say(what.c_str(), wanted.stop == StopReason::Returned && wanted.r0 == 0 && wanted.answered == 4 &&
                              wanted.text[0] && wanted.text[1] && wanted.text[2] && wanted.text[3] &&
                              wanted.length == sizeof kText - 1);
        what = std::string(c.name) + ": the JIT leaves what the interpreter left";
        say(what.c_str(), got.same(wanted));
        what = std::string(c.name) + ": ...having compiled blocks and run most of what it ran in them";
        say(what.c_str(), st.blocks != 0 && st.entries != 0 && st.in_blocks > st.walked &&
                              st.in_blocks + st.walked == ran);
        // The call that arrives on a record of the table the last fetch
        // landed in: the host's where the function has a stand-in, and the
        // function's own where it has none.
        Answer inner;
        inner.returned = true;
        inner.text = c.here;
        inner.r0 = c.here ? 0 : kOwnAnswer;
        inner.steps = c.here ? 9 : 13;
        inner.answered = c.here ? 1 : 0;
        what = std::string(c.name) + (c.here ? ": the function written here, called from its own straight line, is "
                                               "answered by the stand-in, by both"
                                             : ": the function written here, called from its own straight line, "
                                               "runs its own body, by both");
        say(what.c_str(), wanted_inner == inner && got_inner == inner);
        Answer fell;
        fell.returned = true;
        fell.r0 = kOwnAnswer;
        fell.steps = 7;
        what = std::string(c.name) + ": ...and fallen into, runs its own body by both";
        say(what.c_str(), wanted_fallen == fell && got_fallen == fell);
        // The function called five times from a loop: with no stand-in the
        // calls' two ways out are linked to its block beside the loop's own
        // two, and with one only those two are.
        Answer again;
        again.returned = true;
        again.text = c.here;
        again.r0 = c.here ? 0 : kOwnAnswer;
        again.steps = 3 + kCalls * (c.here ? 7 : 11) + 2;
        again.answered = c.here ? kCalls : 0;
        const uint64_t linked_there = st.links - links_before;
        printf("  %s: the function called %u times from a loop: %llu calls answered by the stand-in by the "
               "interpreter and %llu by the JIT, which made %llu links there\n",
               c.name, kCalls, (unsigned long long)wanted_again.answered, (unsigned long long)got_again.answered,
               (unsigned long long)linked_there);
        what = std::string(c.name) + (c.here ? ": called five times from a loop, every call is answered by the "
                                               "stand-in, by both"
                                             : ": called five times from a loop, it runs its own body five "
                                               "times, by both");
        say(what.c_str(), wanted_again == again && got_again == again);
        what = std::string(c.name) + (c.here ? ": ...and no way out to it is linked: the loop's own two are"
                                             : ": ...by a link from each of the two ways out that call it, "
                                               "beside the loop's own two");
        say(what.c_str(), linked_there == (!Jit::links() ? 0u : c.here ? 2u : 4u));
        if (&c == &cases[0]) {
            first = wanted;
        } else {
            what = std::string(c.name) + ": what the routine left is what it left with one, the branch that is no "
                                         "call and the plain function between two stand-ins among it";
            say(what.c_str(), wanted.same(first));
        }
    }
    // Two interpreters of one JIT whose tables differ: the first has no
    // stand-in at the function that is a loop of one block, the second has.
    {
        const uint32_t fns[3] = {kOwn, own, own};
        fill(memory, fns);
        Interpreter plain_first(img, memory, loader), plain_second(img, memory, loader);
        Interpreter first_in(img, memory, loader), second_in(img, memory, loader);
        for (Interpreter* in : {&plain_second, &second_in}) {
            in->addStandin(kRoundFn, inflating);
            in->addStandin(kOwn, inflating);
        }
        const Answer wanted_calls_first = ask(memory, plain_first, kByRegister, {kTable}, 100000);
        const Answer wanted_calls_second = ask(memory, plain_second, kByRegister, {kTable}, 100000);
        const Answer wanted_first = ask(memory, plain_first, kRound, {kTable}, 100000);
        const Answer wanted_second = ask(memory, plain_second, kRound, {kTable}, 100000);
        Jit jit(first_in, mutate);
        const Answer got_first = ask(memory, first_in, kRound, {kTable}, 100000);
        const uint64_t turns_first = jit.stats().turns;
        const Answer got_calls_first = ask(memory, first_in, kByRegister, {kTable}, 100000);
        const Jit::Stats by_first = jit.stats();
        // The second runs its slices in the first one's JIT from here.
        second_in.setJit(jit.number());
        const Answer got_second = ask(memory, second_in, kRound, {kTable}, 100000);
        const Answer got_calls_second = ask(memory, second_in, kByRegister, {kTable}, 100000);
        second_in.handInTally();
        const uint64_t turns_second = jit.stats().turns - turns_first;
        const Answer got_first_again = ask(memory, first_in, kRound, {kTable}, 100000);
        const Jit::Stats st = jit.stats();
        second_in.setJit(0);
        printf("  two interpreters of one JIT, the second with a stand-in at a block that goes round: the first "
               "took %llu turns inside it and returned %u after %llu instructions; the second then took %llu, "
               "%llu calls answered by its stand-in by the interpreter and %llu by the JIT; the first after it "
               "took %llu, in %llu blocks of which %llu go round\n",
               (unsigned long long)turns_first, got_first.r0, (unsigned long long)got_first.steps,
               (unsigned long long)turns_second, (unsigned long long)wanted_second.answered,
               (unsigned long long)got_second.answered,
               (unsigned long long)(st.turns - turns_first - turns_second), (unsigned long long)st.blocks,
               (unsigned long long)st.rounds);
        Answer round;
        round.returned = true;
        round.r0 = kTurns;
        round.steps = 4 + 9 * kTurns + 2;
        say("two tables: with no stand-in the function fallen into runs its body five times, by the interpreter "
            "and by the JIT, which goes round inside its block",
            wanted_first == round && got_first == round && turns_first == kTurns - 1 && st.rounds == 1);
        Answer answered;
        answered.returned = true;
        answered.text = true;
        answered.steps = 4 + 9;
        answered.answered = 1;
        say("two tables: with a stand-in there the body runs once and the second turn is answered by the "
            "stand-in, by the interpreter and by the JIT the first made the block in",
            wanted_second == answered && got_second == answered && turns_second == 0);
        say("two tables: ...and the first runs its body five times after it as before, by an arrival a turn",
            got_first_again == round && st.turns == turns_first);
        printf("  two interpreters of one JIT, the second with a stand-in at a function called %u times through a "
               "register: of the first one's calls and returns %llu were answered by the JIT's table of arrivals, "
               "%llu of them to the block that left, which went on into the block it found, and an answer was "
               "put there %llu times; the second had %llu calls answered by its stand-in by the interpreter and "
               "%llu by the JIT\n",
               kCallsByRegister, (unsigned long long)(by_first.tabled + by_first.probed),
               (unsigned long long)by_first.probed, (unsigned long long)by_first.doors,
               (unsigned long long)wanted_calls_second.answered, (unsigned long long)got_calls_second.answered);
        Answer own_body;
        own_body.returned = true;
        own_body.r0 = kOwnAnswer;
        own_body.steps = 3 + kCallsByRegister * 12 + 2;
        say("two tables: with no stand-in a function called through a register runs its own body each time, by "
            "the interpreter and by the JIT, whose table answers arrivals at it once its block is made",
            wanted_calls_first == own_body && got_calls_first == own_body &&
                (Jit::links() ? by_first.probed != 0 && by_first.doors != 0
                              : by_first.tabled + by_first.probed + by_first.doors == 0));
        Answer stood_in;
        stood_in.returned = true;
        stood_in.text = true;
        stood_in.steps = 3 + kCallsByRegister * 8 + 2;
        stood_in.answered = kCallsByRegister;
        say("two tables: with a stand-in there every call is answered by the stand-in, by the interpreter and by "
            "the JIT whose table had answered the first one's",
            wanted_calls_second == stood_in && got_calls_second == stood_in);
    }
    printf("  jit-standins: %s\n", good ? "\033[32mall as said\033[0m" : "\033[31mNOT as said\033[0m");
    return good ? 0 : 1;
}

}  // namespace jitstandins
