// Part of core/host/m32run.cpp: `m32run-jit IMAGE [--lib IMAGE] --mix FILE --jit-threads THREADS N SEED [mix|all|COUNT]`, one JIT run by several host threads at once.
//
// A session has one JIT, and every thread of the session runs in it: what one
// thread compiled the next finds, and two that come to a record nobody has
// compiled yet at the same moment are to end with one block of it. This asks
// that with the JIT's own differential. One JIT is made for the session
// (Jit's constructor over the loader), and THREADS host threads each take the
// same functions, in the same order, so that each function's blocks are first
// asked for by all of them at about once; each thread runs a function by the
// interpreter and then by the JIT -- its interpreter made over the session's
// loader, which is what hands it the JIT -- in slices of 1 to N instructions,
// and compares what every slice left, as `--jit-slices` does and with its
// code (jitslices::one). The functions are the profile's (the mix, --mix) and the image's table's,
// and with `all` every library's too, where it was loaded; COUNT is the
// profile's and so many of the table's.
//
// A thread has 64 KB of its own for a function's stack and argument, and
// everything else the guest may write is made read-only for the length of
// the probe: a function that writes anything it was not handed faults there,
// in both engines and on every thread, and that is where it ends. So what a
// function does depends on nothing another thread did, and a thread's
// functions are the same functions whoever else is running. (It also means a
// good many of them end in a fault, half of those inside a compiled block,
// which is the fault's landing and ios32_jit_recover on several threads at
// once.)
//
// And it is asked twice. First the threads' work is done in turn, a thread's
// worth after another, by one JIT; then at once, by another. What a JIT
// compiled and how often its blocks were entered is a property of the work
// and not of who did it when, so the two JITs are to have compiled the same
// blocks, of the same records, in the same words, entered them as often and
// put as many faults back. A block compiled twice, an entry lost or one made
// into a block that was not whole would show there or in a slice. (Before
// either, every function is run once by the interpreter in every thread's
// 64 KB: a block ends at a record nobody has verified, so what a block is
// depends on which records had been run when it was made, and after that
// run every record the work reaches has been.)
namespace jitthreads {

// A thread's 64 KB is one of a row of them, each a stride from the last,
// wherever above this the guest has nothing mapped.
constexpr uint32_t kScratchFrom = 0x60000000u;
constexpr uint32_t kScratchStride = 2 * kMixScratchSize;
constexpr uint32_t kMaxThreads = 16;

// What a JIT made and ran, as far as it is the work's and not the clock's.
//
// And the links, which are the work's too: a way out of a block is linked
// the first time the loop goes from it to a block, whichever thread that is,
// so the links made are the pairs of blocks the work goes between. How many
// blocks were then entered by one is the clock's -- a thread that comes to a
// way out a moment before another has linked it goes through the loop -- and
// is said, and not compared. An entry is counted either way, by the loop or
// by the block entered, so the entries are the same.
struct Made {
    uint64_t blocks, records, words, entries, ran_records, interpreted, faults, code_bytes, links, unlinked;
    uint64_t linked;
    // And what the table of arrivals did, which is the clock's likewise: which
    // thread's arrival put an answer there, and who found it.
    uint64_t probed, tabled, probes_missed;
    // And of the instructions interpreted, those walked as at a record nobody
    // had verified. Every record the work reaches is verified before either
    // round, so in turn there are none. At once there are a few, and they are
    // the one way the entries and what was interpreted are not to the count
    // what they are in turn: the loop looks a record up in the cache in front
    // of the blocks, on a miss has the block made or found under the JIT's
    // lock, and reads the slot again; where two records of one slot are asked
    // for by two threads at once the slot is the other's by then, now and
    // then, and the loop takes that for a record nobody has verified and has
    // the interpreter walk one instruction. Right -- every slice agrees --
    // and where the block there would have been entered, one entry the fewer
    // and one instruction interpreted the more. It shows with many threads
    // and slices of one instruction, where the cache misses all the time.
    // See butForSlotsTaken.
    uint64_t unverified;
    // And how often the loop's lookup missed the cache in front of the blocks,
    // of how many slots, and how often of those it found behind it what had
    // been made of the record: the clock's too, at once, where two threads
    // ask for one record a moment apart.
    uint64_t missed, found_behind, cache_slots;
    bool operator==(const Made& o) const {
        return blocks == o.blocks && records == o.records && words == o.words && entries == o.entries &&
               ran_records == o.ran_records && interpreted == o.interpreted && faults == o.faults &&
               code_bytes == o.code_bytes && links == o.links && unlinked == o.unlinked;
    }
};

// Of what a JIT says was interpreted, the instructions at a record nobody had
// verified.
inline uint64_t unverifiedWalked(const Jit::Stats& st) {
    for (size_t k = 0; k < IOS32_TALLY_WALKED; ++k)
        if (Jit::walkedCause(k).find("verified") != std::string::npos) return st.walked_by[k];
    return 0;
}

// Whether what the JIT made and ran at once (`once`) is what it did in turn
// (`turn`) but for threads that walked an instruction where another had
// taken their record's slot of the cache: the same blocks, records, words,
// faults, code and links; no more entries and no fewer instructions
// interpreted at once than in turn, by one number that is no more than the
// instructions walked so; and the same instructions in all. Answers that
// number, or UINT64_MAX where they differ some other way.
inline uint64_t butForSlotsTaken(const Made& turn, const Made& once) {
    Made as_turn = once;
    as_turn.entries = turn.entries;
    as_turn.ran_records = turn.ran_records;
    as_turn.interpreted = turn.interpreted;
    if (!(as_turn == turn) || once.entries > turn.entries) return UINT64_MAX;
    const uint64_t fewer = turn.entries - once.entries;
    const uint64_t walked = once.unverified >= turn.unverified ? once.unverified - turn.unverified : 0;
    return fewer <= walked && turn.ran_records - once.ran_records == fewer &&
                   once.interpreted - turn.interpreted == fewer
               ? fewer
               : UINT64_MAX;
}

inline Made madeBy(const Jit& jit) {
    const Jit::Stats st = jit.stats();
    return {st.blocks, st.records, st.words, st.entries, st.run_records, st.interpreted, st.faults, st.code_bytes,
            st.links, st.unlinked, st.linked, st.probed, st.tabled, st.probes_missed, unverifiedWalked(st),
            st.missed, st.found_behind, st.cache_slots};
}

inline void say(const char* who, const Made& m) {
    printf("    %s: %llu blocks of %llu records in %llu words (%llu bytes of code), entered %llu times for "
           "%llu instructions, %llu instructions interpreted, %llu faults put back from inside a block\n",
           who, (unsigned long long)m.blocks, (unsigned long long)m.records, (unsigned long long)m.words,
           (unsigned long long)m.code_bytes, (unsigned long long)m.entries, (unsigned long long)m.ran_records,
           (unsigned long long)m.interpreted, (unsigned long long)m.faults);
    printf("    ...and %llu links between them, %llu undone; %llu of the entries were from another block by a link\n",
           (unsigned long long)m.links, (unsigned long long)m.unlinked, (unsigned long long)m.linked);
    printf("    ...%llu from another block's way out by a register, by the table of arrivals, which answered %llu of "
           "the loop's arrivals; %llu ways out by a register found no block there; %llu of the instructions "
           "interpreted were at a record nobody had verified\n",
           (unsigned long long)m.probed, (unsigned long long)m.tabled, (unsigned long long)m.probes_missed,
           (unsigned long long)m.unverified);
    printf("    ...the cache in front of the blocks missed %llu times in %llu slots, %llu of them where something had "
           "been made of the record before\n",
           (unsigned long long)m.missed, (unsigned long long)m.cache_slots, (unsigned long long)m.found_behind);
}

// What the process weighs, as the launcher's footprint line reads it
// (logFootprint, core/host/guest_runtime/bundles_mods.mm): the footprint the
// system charges, and the default zone's bytes in use, which is its host heap.
struct Weight {
    uint64_t footprint = 0, heap = 0;
};

inline Weight weighed() {
    Weight w;
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&info), &count) == KERN_SUCCESS)
        w.footprint = info.phys_footprint;
    malloc_statistics_t heap{};
    malloc_zone_statistics(malloc_default_zone(), &heap);
    w.heap = heap.size_in_use;
    return w;
}

// What the JIT of the round in turn held beside its code, by part, and what
// the process grew by from before it was made to the end of its round. The
// host heap is to have grown by what the allocator counts of it; the
// footprint by what the system charges of it, its code's pages and the
// allocator's own beside them -- the room between its boxes, and pages a
// vector's buffer left dirty where it was freed for a larger one. Over every
// function of a guest the last was 8% of the footprint's growth: of 269.9
// MB, the code 53.4 and what the JIT held 194.6 (the pages the system had
// given its own mappings, 99.8 MB, were the code's and the cache's to the
// tenth; the allocator's zones grew by 175 MB where the JIT asked 174.8).
inline void sayHeld(const Jit::Holding& held, const Weight& before, const Weight& after, uint64_t code_bytes) {
    const auto mb = [](uint64_t bytes) { return double(bytes) / double(1u << 20); };
    const auto grew = [](uint64_t from, uint64_t to) { return to > from ? to - from : 0; };
    printf("    ...%s\n", Jit::heldSaid(held).c_str() + 2);
    printf("    ...while it was made and ran, the process's footprint grew by %.1f MB and its host heap by %.1f MB; "
           "it held %.1f MB as the system charges it and %.1f MB as the allocator counts it, and its code is %.1f MB\n",
           mb(grew(before.footprint, after.footprint)), mb(grew(before.heap, after.heap)), mb(held.charged()),
           mb(held.allocated()), mb(code_bytes));
}

int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge, uint32_t threads, uint64_t n,
        uint64_t seed, uint64_t count, uint64_t budget) {
    if (threads == 0 || threads > kMaxThreads) {
        fprintf(stderr, "m32run-jit: --jit-threads THREADS N SEED [mix|all|COUNT], with 1 to %u threads\n",
                kMaxThreads);
        return 2;
    }
    // The functions: the profile's, and the first `count` of the table's; or
    // with `all` the whole table and every library's, where it was loaded.
    std::vector<uint32_t> functions = mixOf();
    for (uint32_t i = 0; i < img.functionCount() && i < count; ++i) functions.push_back(img.functionStarts()[i]);
    if (count == UINT64_MAX) {
        for (const auto& [lib, slide] : loader.images()) {
            if (lib == &img) continue;
            for (uint32_t i = 0; i < lib->functionCount(); ++i) functions.push_back(lib->functionStarts()[i] + slide);
        }
    }

    // Everything the guest may write is read-only from here, but for what a
    // thread is handed. Done to the host's pages directly: the ledger still
    // says what the app mapped, and nothing after this probe reads either.
    const std::vector<GuestMemory::Region> before = memory.regions();
    uint32_t row = kScratchFrom;
    for (bool moved = true; moved;) {
        moved = false;
        for (const GuestMemory::Region& r : before) {
            const uint64_t end = uint64_t(r.addr) + r.size;
            if (r.addr < uint64_t(row) + threads * kScratchStride && end > row) {
                row = uint32_t((end + kScratchStride - 1) / kScratchStride * kScratchStride);
                moved = true;
            }
        }
    }
    auto scratchOf = [row](uint32_t thread) { return row + thread * kScratchStride; };
    std::string err;
    for (uint32_t t = 0; t < threads; ++t) {
        if (!memory.mapRange(scratchOf(t), kMixScratchSize, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
            fprintf(stderr, "error: %s\n", err.c_str());
            return 1;
        }
    }
    const size_t page = memory.hostPageSize();
    for (const GuestMemory::Region& r : before) {
        if (!(r.prot & kProtWrite)) continue;
        const uint64_t lo = r.addr / page * page;
        const uint64_t hi = (uint64_t(r.addr) + r.size + page - 1) / page * page;
        if (mprotect(memory.host(uint32_t(lo)), size_t(hi - lo), PROT_READ) != 0) {
            fprintf(stderr, "m32run-jit: --jit-threads: mprotect of guest %#llx..%#llx failed: %s\n",
                    (unsigned long long)lo, (unsigned long long)hi, strerror(errno));
            return 1;
        }
    }

    // One thread's work: every function, by the interpreter and by the
    // session's JIT, in the thread's own 64 KB.
    auto work = [&](uint32_t thread, jitslices::Tally* tally) {
        jitslices::Env env{img, memory, loader, bridge, n, seed, budget, JitMutation::None};
        env.scratch = scratchOf(thread);
        env.of_session = true;
        for (uint32_t fn : functions) jitslices::one(env, fn, false, tally);
    };
    auto said = [&](const char* how, const std::vector<jitslices::Tally>& tallies) {
        jitslices::Tally all;
        for (const jitslices::Tally& t : tallies) {
            all.functions += t.functions;
            all.agree += t.agree;
            all.faults += t.faults;
            all.differ += t.differ;
            all.unstable += t.unstable;
            all.slices += t.slices;
            all.instructions += t.instructions;
        }
        printf("  jit-threads: %u threads %s, %zu functions each in slices of 1 to %llu instructions, seed %llu: "
               "%llu agree, %llu of them to a fault and in it, %llu differ, %llu not reproducible\n",
               threads, how, functions.size(), (unsigned long long)n, (unsigned long long)seed,
               (unsigned long long)all.agree, (unsigned long long)all.faults, (unsigned long long)all.differ,
               (unsigned long long)all.unstable);
        printf("    %llu slices compared over %llu instructions\n", (unsigned long long)all.slices,
               (unsigned long long)all.instructions);
        return all;
    };

    // Every record the work reaches, verified: see the top of the file.
    for (uint32_t t = 0; t < threads; ++t) {
        jitslices::Env env{img, memory, loader, bridge, n, seed, budget, JitMutation::None};
        env.scratch = scratchOf(t);
        for (uint32_t fn : functions) jitslices::walk(env, false, fn, false, [](uint64_t, const jitslices::Left&) { return true; });
    }

    // In turn, by one JIT.
    std::vector<jitslices::Tally> in_turn(threads), at_once(threads);
    Made turn{}, once{};
    Jit::Holding held;
    Weight weight_before, weight_after;
    {
        weight_before = weighed();
        Jit jit(loader, /*counted=*/true);
        if (!jit.available()) {
            fprintf(stderr, "m32run-jit: --jit-threads: no JIT here: %s\n", jit.whyNot());
            return 2;
        }
        printf("  jit code buffer: %s\n", jit.mapping());
        for (uint32_t t = 0; t < threads; ++t) work(t, &in_turn[t]);
        turn = madeBy(jit);
        held = jit.holding();
        weight_after = weighed();
    }
    const jitslices::Tally a = said("in turn", in_turn);
    say("the JIT they shared", turn);
    sayHeld(held, weight_before, weight_after, turn.code_bytes);
    // At once, by another: the first is gone, and the code buffer begun again.
    {
        Jit jit(loader, /*counted=*/true);
        if (!jit.available()) {
            fprintf(stderr, "m32run-jit: --jit-threads: no JIT here: %s\n", jit.whyNot());
            return 2;
        }
        std::vector<std::thread> hosts;
        for (uint32_t t = 0; t < threads; ++t) hosts.emplace_back([&, t] { work(t, &at_once[t]); });
        for (std::thread& h : hosts) h.join();
        once = madeBy(jit);
    }
    const jitslices::Tally b = said("at once", at_once);
    say("the JIT they shared", once);

    bool same = true;
    for (uint32_t t = 0; t < threads; ++t) {
        const jitslices::Tally& x = in_turn[t];
        const jitslices::Tally& y = at_once[t];
        if (x.agree != y.agree || x.faults != y.faults || x.unstable != y.unstable || x.slices != y.slices ||
            x.instructions != y.instructions) {
            same = false;
            printf("    thread %u's functions are not the same functions at once as in turn: %llu agree, %llu "
                   "fault, %llu slices, %llu instructions for %llu, %llu, %llu, %llu\n",
                   t, (unsigned long long)y.agree, (unsigned long long)y.faults, (unsigned long long)y.slices,
                   (unsigned long long)y.instructions, (unsigned long long)x.agree, (unsigned long long)x.faults,
                   (unsigned long long)x.slices, (unsigned long long)x.instructions);
        }
    }
    const uint64_t fewer = butForSlotsTaken(turn, once);
    const bool made_alike = fewer != UINT64_MAX;
    printf("  jit-threads: what the JIT compiled and ran at once is %s what it did in turn",
           made_alike ? "\033[32mexactly\033[0m" : "\033[31mNOT\033[0m");
    if (made_alike && fewer)
        printf(", but for %llu block(s) a thread did not enter where another thread's record had taken its "
               "slot of the cache in front of the blocks: the interpreter walked an instruction there, as at a "
               "record nobody had verified", (unsigned long long)fewer);
    printf("\n");
    return a.differ || b.differ || !same || !made_alike ? 1 : 0;
}

}  // namespace jitthreads
