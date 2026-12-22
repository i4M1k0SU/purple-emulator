// Part of core/host/m32run.cpp: `m32run-jit IMAGE --classes 0 [--mutate KIND] --jit-fences [TURNS [ROUNDS]]`, a guest's barriers as a block makes them.
//
// A session's threads run its blocks at once, each on a host thread of its
// own, and the host orders memory weakly: a load may be answered before a
// load in front of it, and a store seen by another thread after one behind
// it. A guest that hands data to another thread with no lock -- the data
// stored, a barrier, the pointer that publishes it stored; and on the other
// side the pointer loaded, a barrier, the data loaded -- has its order from
// the two barriers and from nothing else. So a block makes each of the
// guest's DMB, DSB and ISB a `dmb ish` of the host's (rust/crates/ios32-jit,
// Form::Fence), as the interpreter makes each a sequentially consistent
// fence, which is that instruction on this host. This asks it two ways.
//
// The words. Each barrier a guest may write -- DMB, DSB and ISB in ARM and in
// Thumb, and the three ARMv6 wrote to CP15 (`mcr p15, 0, rt, c7, c10, 5`,
// `c10, 4` and `c5, 4`) -- between a load and a store,
//
//   ldr r0, [r1] ; BARRIER ; str r0, [r2] ; bx lr
//
// lowered from its bytes as the lowering lowers a guest's, and the block made
// of it by the emitter as `--jit-diff` asks for one. What is printed is the
// block's words, in which a `dmb ish` (d5033bbf) is between the load's and the
// store's. And CLREX between the same two, whose block clears the reservation
// LDREX made: its byte of the state, which the interpreter's LDREX and STREX
// keep.
//
// The order. Two host threads, two interpreters of the session and one JIT
// they both run their slices in -- made for the first, as a harness's is so
// that it can be told a mistake, and lent to the second (Interpreter::setJit):
// two interpreters in one JIT at once, as a session's threads are in the
// session's. It counts what runs, which a session's does not: words at a
// block's entry and where a turn is left, and none in the turns. Each runs a routine written here that loops TURNS times, in a block
// that goes round inside itself:
//
//   writer   add r3, r3, #1 ; str r3, [r1] ; dmb ish ; str r3, [r0] ; subs r2, r2, #1 ; bne <the add>
//   reader   ldr r3, [r0] ; dmb ish ; ldr r5, [r1] ; cmp r5, r3 ; addlo r4, r4, #1 ; subs r2, r2, #1 ;
//            bne <the ldr>
//
// with r0 the flag and r1 the data, a page apart. The writer stores its count
// to the data and then to the flag; the reader loads the flag and then the
// data, and counts a read in which the data is less than the flag: a stale
// one, which the two barriers forbid. ROUNDS rounds, the two threads let go
// at once in each; and by the interpreter, which is what a block is held to,
// a quarter as many, each a tenth as long. Then the reader alone, the least of
// three runs: what a turn costs. `--mutate barrier-dropped` has the JIT make no word
// of a guest's barrier, which is what it did until 2026-12-13: the host then
// reorders what the guest ordered, and does -- the stale reads are counted, and
// the probe answers 1 wherever there is one.
namespace jitfences {

// The flag and the data, a page apart; the two routines; and a stack for each
// thread, which neither routine touches.
constexpr uint32_t kFlag = kMixScratch + 0x1000;
constexpr uint32_t kData = kMixScratch + 0x2000;
constexpr uint32_t kWriter = kMixScratch + 0x8000;
constexpr uint32_t kReader = kMixScratch + 0x8100;
constexpr uint32_t kWriterStack = kMixScratch + 0xE000;
constexpr uint32_t kReaderStack = kMixScratch + 0xF000;
// Where the blocks of the words' part are made, which is no memory: the
// emitter is handed their records.
constexpr uint32_t kAt = 0x10000;

constexpr uint32_t kWriterWords[] = {
    0xe3a03000u,  // mov r3, #0
    0xe2833001u,  // add r3, r3, #1
    0xe5813000u,  // str r3, [r1]
    0xf57ff05bu,  // dmb ish
    0xe5803000u,  // str r3, [r0]
    0xe2522001u,  // subs r2, r2, #1
    0x1afffff9u,  // bne <the add>
    0xe12fff1eu,  // bx lr
};
constexpr uint32_t kReaderWords[] = {
    0xe3a04000u,  // mov r4, #0
    0xe5903000u,  // ldr r3, [r0]
    0xf57ff05bu,  // dmb ish
    0xe5915000u,  // ldr r5, [r1]
    0xe1550003u,  // cmp r5, r3
    0x32844001u,  // addlo r4, r4, #1
    0xe2522001u,  // subs r2, r2, #1
    0x1afffff8u,  // bne <the ldr>
    0xe1a00004u,  // mov r0, r4
    0xe12fff1eu,  // bx lr
};

// One of the words' part: what goes between the load and the store, in which
// instruction set, and its bytes as the guest has them.
struct Between {
    const char* text;
    bool thumb;
    uint32_t arm;               // the ARM word
    uint16_t first, second;     // or the two halfwords of a 32-bit Thumb one
};

constexpr Between kBetween[] = {
    {"ARM dmb ish", false, 0xf57ff05bu, 0, 0},
    {"ARM dsb sy", false, 0xf57ff04fu, 0, 0},
    {"ARM isb sy", false, 0xf57ff06fu, 0, 0},
    {"Thumb dmb ish", true, 0, 0xf3bf, 0x8f5b},
    {"Thumb dsb sy", true, 0, 0xf3bf, 0x8f4f},
    {"Thumb isb sy", true, 0, 0xf3bf, 0x8f6f},
    {"ARMv6 mcr p15, 0, r0, c7, c10, 5 (DMB)", false, 0xee070fbau, 0, 0},
    {"ARMv6 mcr p15, 0, r0, c7, c10, 4 (DSB)", false, 0xee070f9au, 0, 0},
    {"ARMv6 mcr p15, 0, r0, c7, c5, 4 (ISB)", false, 0xee070f95u, 0, 0},
    {"ARM clrex", false, 0xf57ff01fu, 0, 0},
    {"Thumb clrex", true, 0, 0xf3bf, 0x8f2f},
};

// The block of `ldr r0, [r1] ; X ; str r0, [r2] ; bx lr`, or no block where
// the four do not lower to four records.
jitdiff::Emitted blockAround(const Between& b, JitMutation mutate, size_t* records) {
    std::vector<uint8_t> bytes;
    auto word = [&](uint32_t w) {
        for (int i = 0; i < 4; ++i) bytes.push_back(uint8_t(w >> (8 * i)));
    };
    auto half = [&](uint16_t h) {
        bytes.push_back(uint8_t(h));
        bytes.push_back(uint8_t(h >> 8));
    };
    if (b.thumb) {
        half(0x6808);  // ldr r0, [r1]
        half(b.first);
        half(b.second);
        half(0x6010);  // str r0, [r2]
        half(0x4770);  // bx lr
    } else {
        word(0xe5910000u);  // ldr r0, [r1]
        word(b.arm);
        word(0xe5820000u);  // str r0, [r2]
        word(0xe12fff1eu);  // bx lr
    }
    Record out[8];
    *records = lowerRun(bytes.data(), bytes.size(), kAt, b.thumb, out, 8);
    jitdiff::Run run;
    uint32_t pc = kAt;
    for (size_t i = 0; i < *records; ++i) {
        run.records.push_back({pc, out[i]});
        pc += out[i].size;
    }
    jitdiff::Options opt;
    opt.mutate = mutate;
    return jitdiff::emit(opt, jitdiff::runRecord, &run, kAt);
}

// What the two threads left of a round.
struct Raced {
    StopReason writer = StopReason::Running, reader = StopReason::Running;
    uint32_t stale = 0;
};

// One round: the flag and the data nought, the two let go at once, each its
// routine TURNS times on its own interpreter.
Raced race(GuestMemory& memory, Interpreter& writer, Interpreter& reader, uint32_t turns) {
    memory.write<uint32_t>(kFlag, 0);
    memory.write<uint32_t>(kData, 0);
    const uint64_t budget = uint64_t(turns) * 16 + 1000;
    std::atomic<int> ready{0};
    std::atomic<bool> go{false};
    Raced raced;
    auto one = [&](Interpreter& in, uint32_t fn, uint32_t sp, StopReason* stop) {
        for (uint32_t& r : in.cpu().r) r = 0;
        in.cpu().sp() = sp;
        ready.fetch_add(1);
        while (!go.load(std::memory_order_acquire)) {
        }
        // By the pointer, whose bit 0 names the set: the routines are ARM, outside any image.
        *stop = in.callPointer(fn, {kFlag, kData, turns}, budget);
        in.handInTally();
    };
    std::thread w([&] { one(writer, kWriter, kWriterStack, &raced.writer); });
    std::thread r([&] { one(reader, kReader, kReaderStack, &raced.reader); });
    while (ready.load() < 2) {
    }
    go.store(true, std::memory_order_release);
    w.join();
    r.join();
    // The reader's count, which is what it returns; nothing where it did not return.
    raced.stale = raced.reader == StopReason::Returned ? reader.cpu().r[0] : 0;
    return raced;
}

int run(const Image& img, GuestMemory& memory, Loader& loader, JitMutation mutate, uint32_t turns, uint32_t rounds) {
    if (mutate != JitMutation::None) printf("  jit-fences: the JIT is told to commit %s\n", Jit::mutationName(mutate));
    if (getenv("IOS32_ENGINE")) {
        fprintf(stderr, "m32run-jit: --jit-fences makes its own JIT: run it without IOS32_ENGINE\n");
        return 2;
    }
    std::string err;
    if (!memory.mapRange(kMixScratch, kMixScratchSize, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }

    // ---- the words
    bool lowered = true;
    for (const Between& b : kBetween) {
        size_t records = 0;
        const jitdiff::Emitted e = blockAround(b, mutate, &records);
        printf("  jit-fences: %s, between a load and a store: %s\n    %s\n", b.text, jitdiff::blockText(e).c_str(),
               jitdiff::wordsText(e.words).c_str());
        lowered &= records == 4;
    }
    if (!lowered) {
        fprintf(stderr, "m32run-jit: --jit-fences: a barrier did not lower to one record\n");
        return 1;
    }

    // ---- the order
    memset(memory.host(kMixScratch), 0, kMixScratchSize);
    for (uint32_t i = 0; i < sizeof kWriterWords / 4; ++i) memory.write<uint32_t>(kWriter + 4 * i, kWriterWords[i]);
    for (uint32_t i = 0; i < sizeof kReaderWords / 4; ++i) memory.write<uint32_t>(kReader + 4 * i, kReaderWords[i]);
    // The one way code outside an image is run at all.
    noteCodeCopiedOutOfAnImage(kWriter, sizeof kWriterWords);
    noteCodeCopiedOutOfAnImage(kReader, sizeof kReaderWords);

    // Whether every call returned; the first that did not is said, with how it stopped.
    bool ran = true;
    auto returned = [&](const char* by, const char* who, Interpreter& in, StopReason stop) {
        if (stop == StopReason::Returned) return;
        if (ran)
            fprintf(stderr, "m32run-jit: --jit-fences: %s, the %s stopped: %s at %#x\n", by, who, stopReasonName(stop),
                    in.stopPc());
        ran = false;
    };
    auto rounds_of = [&](const char* by, Interpreter& writer, Interpreter& reader, uint32_t each, uint32_t n) {
        // Each routine a few turns on this thread first, by the engine it is
        // to race in: its records verified and its blocks made before the
        // threads come to them.
        for (Interpreter* in : {&writer, &reader}) {
            for (uint32_t& r : in->cpu().r) r = 0;
            in->cpu().sp() = kWriterStack;
            returned(by, in == &writer ? "writer" : "reader", *in,
                     in->callPointer(in == &writer ? kWriter : kReader, {kFlag, kData, 4}, 1000));
        }
        uint64_t stale = 0, with_stale = 0;
        for (uint32_t k = 0; k < n; ++k) {
            const Raced raced = race(memory, writer, reader, each);
            returned(by, "writer", writer, raced.writer);
            returned(by, "reader", reader, raced.reader);
            stale += raced.stale;
            with_stale += raced.stale != 0;
        }
        printf("  jit-fences: %s, %u rounds of %u turns, the writer and the reader on two host threads at once: "
               "%llu stale reads of %llu, in %llu of the rounds\n",
               by, n, each, (unsigned long long)stale, (unsigned long long)(uint64_t(n) * each),
               (unsigned long long)with_stale);
        return stale;
    };

    // By the interpreter, whose DMB, DSB and ISB are a sequentially consistent
    // fence each: what the blocks are held to.
    uint64_t stale_interpreted = 0;
    {
        Interpreter writer(img, memory, loader), reader(img, memory, loader);
        for (Interpreter* in : {&writer, &reader}) {
            in->setUseRecompiler(false);
            in->setRecompilerInner(false);
            in->setJit(0);
        }
        stale_interpreted = rounds_of("by the interpreter", writer, reader, std::max(turns / 10, 1u),
                                      std::max(rounds / 4, 1u));
    }
    // And by one JIT the two run their slices in.
    uint64_t stale_jitted = 0;
    {
        Interpreter writer(img, memory, loader), reader(img, memory, loader);
        for (Interpreter* in : {&writer, &reader}) {
            in->setUseRecompiler(false);
            in->setRecompilerInner(false);
        }
        Jit jit(writer, mutate);
        if (!jit.available()) {
            fprintf(stderr, "m32run-jit: --jit-fences: no JIT here: %s\n", jit.whyNot());
            return 2;
        }
        printf("  jit code buffer: %s\n", jit.mapping());
        reader.setJit(jit.number());
        stale_jitted = rounds_of("by the JIT", writer, reader, turns, rounds);
        const Jit::Stats st = jit.stats();
        printf("    ...%llu blocks, %llu of which go round inside themselves; %llu instructions in blocks and "
               "%llu walked between them; %llu turns\n",
               (unsigned long long)st.blocks, (unsigned long long)st.rounds, (unsigned long long)st.in_blocks,
               (unsigned long long)st.walked, (unsigned long long)st.turns);
        // And what a turn of the reader costs with nobody writing, the least
        // of three: the price of its barrier, against the same run with
        // `--mutate barrier-dropped`.
        double least = 0;
        for (int k = 0; k < 3; ++k) {
            for (uint32_t& r : reader.cpu().r) r = 0;
            reader.cpu().sp() = kReaderStack;
            const auto from = std::chrono::steady_clock::now();
            returned("the reader alone", "reader", reader,
                     reader.callPointer(kReader, {kFlag, kData, turns}, uint64_t(turns) * 16 + 1000));
            const double ns =
                std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - from).count() / turns;
            least = k == 0 ? ns : std::min(least, ns);
        }
        reader.handInTally();
        reader.setJit(0);
        printf("  jit-fences: the reader alone by the JIT, %u turns: %.2f ns a turn, the least of three\n", turns,
               least);
    }
    if (!ran) return 1;
    return stale_interpreted || stale_jitted ? 1 : 0;
}

}  // namespace jitfences
