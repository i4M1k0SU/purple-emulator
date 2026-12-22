// Part of core/host/m32run.cpp: `m32run-jit IMAGE [--lib IMAGE] --mix FILE --jit-slices N SEED [mix|all|ADDR]`, the JIT held to the interpreter a slice at a time.
//
// The JIT runs under Interpreter::run and is to end every slice as the
// interpreter would have: the same stop, at the same pc, after the same count
// of instructions, with the same registers. This asks exactly that. Each
// function of the profile (the mix, --mix), of the image's table and of the table
// of every library loaded beside it (--lib) is run
// from the same start, by the interpreter and then by the JIT, in slices
// whose lengths one generator draws for both, from 1 to N instructions; and
// after every slice what the two left is compared:
//
//   the stop, r0-r15, N Z C V, d0-d31, FPSCR, how many instructions have run,
//   how many compares were answered with their branch, the pc of the stop,
//   the import of a trap, the address of a fault, the instruction set the
//   last branch named, and the 64 KB the function is handed, which holds its
//   stack.
//
// N of 1 is lockstep; a large N is slices as a thread's are. The seed draws
// the slices' lengths and, unless it is nought, the low kilobyte of the 64 KB
// too, as --bench-jit seeds it: a function handed zeros -- which is what seed
// 0 hands it, and what `--jit-diff` does -- mostly finds nothing to do, and
// one handed numbers mostly runs. The 64 KB are
// digested after a slice that ends 8,192 instructions or more after they last
// were, and wherever a slice ends in anything but its own length -- a kilobyte
// a compare is what a slice of one instruction cannot pay.
//
// A function ends at whatever stops it. An import's trap stops it, as in
// `--jit-diff`: a function called from here is handed zeros where the app
// would have handed it objects, and what a bridge makes of those is not an
// engine's doing. The imports the loop answers itself are answered all the
// same, in both. The profile's functions are then run a second time as
// --bench-jit runs them, with their imports served, so that what comes after
// an import is compared too -- but for the ones the mix says two runs of one
// engine differ on then, with why ("-- WHY", MixEntry), which are named with
// it. Many of
// the others leave something behind them in the process when their imports
// are served, a lock taken or a count, and are not reproducible there.
//
// A fault ends a function too, and is compared as any other stop is: a fault
// inside a block is put back to the record it was in and taken again by the
// interpreter (ios32_jit_recover), so the registers, the count, the pc of the
// stop and the address that faulted are the interpreter's to the word. How
// many of the functions that agree end in one is said beside them.
//
// --mutate KIND before it has the JIT commit one mistake (ios32/jit.h), which
// the comparison is then to notice: it answers 1 where any function differs.
//
// A library is where an image is not at the address it was built for: every
// branch's target and every address the lowering folded into a record is its
// record's plus the slide the loader gave it, by either engine, and a block
// that left the slide out goes to the main image or loads from it. The
// library has a line of its own in what is said.
//
// The interpreter runs each function twice before the JIT does at all: a
// function that leaves something behind it in the guest's own data is not the
// same function twice, by either engine, and is counted apart as not
// reproducible -- unless it only does so the first time, and a third run is
// the second's equal.
namespace jitslices {

// Why two runs of one engine differ on a function of the profile when its
// imports are served, where the mix says they do (MixEntry::why), or null.
// --bench-jit says so beside its differential, and here such a function is
// not run that way. Such a function is one that reads the clock, or one an
// import of which leaves a count the process keeps where nothing saves it.
const char* knownToDiffer(uint32_t fn) {
    for (const MixEntry& m : theMix)
        if (!m.why.empty() && (m.addr & ~1u) == (fn & ~1u)) return m.why.c_str();
    return nullptr;
}

// What a slice left.
struct Left {
    StopReason stop = StopReason::Running;
    uint32_t r[16] = {};
    uint8_t f[4] = {};
    uint64_t d[32] = {};
    uint32_t fpscr = 0;
    uint64_t steps = 0;
    uint64_t fused = 0;
    uint32_t stop_pc = 0;
    uint32_t stop_import = 0;
    uint32_t fault_addr = 0;
    uint8_t want = 0;
    // The 64 KB, where they were digested after this slice.
    bool with_memory = false;
    uint64_t memory = 0;

    uint64_t digest() const {
        uint64_t h = frozen::kSeed;
        h = frozen::fnvOf(h, uint64_t(stop));
        h = frozen::fnv(h, r, sizeof r);
        h = frozen::fnv(h, f, sizeof f);
        h = frozen::fnv(h, d, sizeof d);
        h = frozen::fnvOf(h, fpscr);
        h = frozen::fnvOf(h, steps);
        h = frozen::fnvOf(h, fused);
        h = frozen::fnvOf(h, stop_pc);
        h = frozen::fnvOf(h, stop_import);
        h = frozen::fnvOf(h, fault_addr);
        h = frozen::fnvOf(h, want);
        h = frozen::fnvOf(h, with_memory ? memory : 0);
        return h;
    }
};

struct Env {
    const Image& img;
    GuestMemory& memory;
    Loader& loader;
    ObjCBridge& bridge;
    uint64_t n;
    uint64_t seed;
    uint64_t budget;
    // A mistake the JIT is to commit (--mutate), which then has to show.
    JitMutation mutate;
    // The 64 KB a function is handed.
    uint32_t scratch = kMixScratch;
    // Whether the session has a JIT of its own, which an interpreter made
    // over its loader takes (--jit-threads): then a run by the interpreter is
    // one that hands it back, and a run by the JIT makes none.
    bool of_session = false;
};

constexpr uint64_t kMemoryEvery = 8192;

// One function by one engine, in the slices the seed draws for it. `each` is
// told what every slice left, with the slice's number, and ends the run by
// answering false. Returns how many slices ran; and in `*made`, of a run by a
// JIT of the probe's own, what that JIT says of itself when the run is over.
template <class Each>
uint64_t walk(const Env& env, bool by_jit, uint32_t fn, bool serve, Each each, Jit::Stats* made = nullptr) {
    memset(env.memory.host(env.scratch), 0, kMixScratchSize);
    if (env.seed) {
        uint32_t x = 0x12345678u ^ uint32_t(env.seed);
        for (uint32_t i = 0; i < 0x400; i += 4) {
            x = x * 1664525u + 1013904223u;
            env.memory.write<uint32_t>(env.scratch + i, x);
        }
    }
    Interpreter probe(env.img, env.memory, env.loader);
    probe.setUseRecompiler(false);
    probe.setRecompilerInner(false);
    // An interpreter made over the loader has the session's JIT, where the
    // session has one (--jit-threads; IOS32_ENGINE=jit): the run by the
    // interpreter hands it back, and the run by the JIT keeps it or, where
    // the probe is to make its own, is handed that.
    std::unique_ptr<Jit> jit;
    if (!by_jit || !env.of_session) probe.setJit(0);
    if (by_jit && !env.of_session) jit.reset(new Jit(probe, env.mutate));
    probe.cpu().sp() = env.scratch + kMixScratchSize - 4096;
    guestasm::Rng rng(guestasm::mix(env.seed, fn));
    auto length = [&] { return env.n <= 1 ? uint64_t(1) : 1 + rng.next() % env.n; };
    const uint64_t start = probe.steps();
    uint64_t digested_at = 0;
    uint64_t slices = 0;
    StopReason r = probe.call(fn, {env.scratch}, length());
    for (;;) {
        Left left;
        left.stop = r;
        memcpy(left.r, probe.cpu().r, sizeof left.r);
        left.f[0] = probe.cpu().n;
        left.f[1] = probe.cpu().z;
        left.f[2] = probe.cpu().c;
        left.f[3] = probe.cpu().v;
        memcpy(left.d, probe.cpu().d, sizeof left.d);
        left.fpscr = probe.cpu().fpscrValue();
        left.steps = probe.steps() - start;
        left.fused = probe.fusedPairs();
        left.stop_pc = probe.stopPc();
        left.stop_import = r == StopReason::ImportTrap ? probe.stopImport() : 0;
        left.fault_addr = r == StopReason::MemoryFault ? probe.faultAddr() : 0;
        // The interpreter's state begins with the one the loop is handed.
        left.want = reinterpret_cast<const Ios32Interpreter*>(&probe)->want_mode;
        const bool over = r != StopReason::StepLimit || left.steps >= env.budget;
        if (over || left.steps - digested_at >= kMemoryEvery) {
            left.with_memory = true;
            left.memory = frozen::fnv(frozen::kSeed, env.memory.host(env.scratch), kMixScratchSize);
            digested_at = left.steps;
        }
        const bool more = each(slices, left);
        ++slices;
        if (!more) break;
        if (r == StopReason::ImportTrap && serve && left.steps < env.budget) {
            if (!env.bridge.dispatch(probe, probe.stopImport()).handled) break;
        } else if (over) {
            break;
        }
        r = probe.run(length());
    }
    if (made && jit) *made = jit->stats();
    return slices;
}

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
    if (a.fpscr != b.fpscr) printf("      fpscr: interpreter %#010x, jit %#010x\n", a.fpscr, b.fpscr);
    if (a.fused != b.fused)
        printf("      compares answered with their branch: interpreter %llu, jit %llu\n", (unsigned long long)a.fused,
               (unsigned long long)b.fused);
    if (a.stop_pc != b.stop_pc) printf("      the stop's pc: interpreter %#x, jit %#x\n", a.stop_pc, b.stop_pc);
    if (a.stop_import != b.stop_import)
        printf("      the trap's import: interpreter %u, jit %u\n", a.stop_import, b.stop_import);
    if (a.fault_addr != b.fault_addr)
        printf("      the fault's address: interpreter %#x, jit %#x\n", a.fault_addr, b.fault_addr);
    if (a.want != b.want) printf("      the set the last branch named: interpreter %u, jit %u\n", a.want, b.want);
    if (a.with_memory != b.with_memory || a.memory != b.memory) printf("      the 64 KB differ\n");
}

struct Tally {
    uint64_t functions = 0, agree = 0, faults = 0, differ = 0, unstable = 0, known = 0;
    uint64_t slices = 0, instructions = 0;
    // Of the JIT's runs that agree: the blocks it made that go round inside
    // themselves, the turns they took so, and how often one left for its own
    // start because less of the slice was left than a turn runs -- a slice
    // that ended inside a loop of one block, which is where a turn that
    // asked the wrong thing of what is left would show.
    uint64_t rounds = 0, turns = 0, turns_cut = 0, entered = 0;
    // And the links: how many it made from a block's way out to the block at
    // that address, how many blocks were entered by one, with no arrival of
    // the loop's between, and how many were undone. A slice that ends inside
    // a chain of linked blocks is where a link that asked the wrong thing of
    // what is left would show.
    uint64_t links = 0, linked = 0, unlinked = 0;
    // And what the JITs' tables of arrivals did: the blocks entered from
    // another block's way out by a register, which found them there; the
    // arrivals of the loop's the table answered; and the ways out by a
    // register that asked it and came back to the loop -- which a slice that
    // ends there does every time.
    uint64_t probed = 0, tabled = 0, probes_missed = 0;
    std::map<int, uint64_t> stops;
};

void one(const Env& env, uint32_t fn, bool serve, Tally* t) {
    ++t->functions;
    // The interpreter, and what each slice left as a digest -- twice, and the
    // two the same, before any JIT is asked: a function that leaves something
    // behind it in the guest's own data is not the same function twice. One
    // that only does so the first time it is called has a third run to be the
    // second's equal in.
    std::vector<uint64_t> held, now;
    Left last;
    auto interpreted = [&](std::vector<uint64_t>* out) {
        out->clear();
        walk(env, false, fn, serve, [&](uint64_t, const Left& left) {
            out->push_back(left.digest());
            last = left;
            return true;
        });
    };
    interpreted(&held);
    interpreted(&now);
    if (now != held) {
        held.swap(now);
        interpreted(&now);
        if (now != held) {
            ++t->unstable;
            return;
        }
    }
    // The JIT, held to it as it goes.
    uint64_t at = UINT64_MAX;
    Left jitted;
    Jit::Stats made;
    const uint64_t ran = walk(env, true, fn, serve, [&](uint64_t k, const Left& left) {
        if (k < held.size() && held[k] == left.digest()) return true;
        at = k;
        jitted = left;
        return false;
    }, &made);
    if (at == UINT64_MAX && ran != held.size()) at = ran;
    if (at == UINT64_MAX) {
        ++t->agree;
        t->rounds += made.rounds;
        t->turns += made.turns;
        t->turns_cut += made.turns_cut;
        t->entered += made.entered;
        t->links += made.links;
        t->linked += made.linked;
        t->unlinked += made.unlinked;
        t->probed += made.probed;
        t->tabled += made.tabled;
        t->probes_missed += made.probes_missed;
        if (last.stop == StopReason::MemoryFault) ++t->faults;
        t->slices += held.size();
        t->instructions += last.steps;
        t->stops[int(last.stop)]++;
        return;
    }
    // The interpreter once more, for what it left where they part.
    Left there;
    bool same = true;
    uint64_t reached = 0;
    walk(env, false, fn, serve, [&](uint64_t k, const Left& left) {
        reached = k + 1;
        if (k >= held.size() || held[k] != left.digest()) same = false;
        if (k == at) there = left;
        return same && k < at;
    });
    if (!same) {
        ++t->unstable;
        return;
    }
    ++t->differ;
    printf("    %#010x \033[31mJIT differs\033[0m in slice %llu", fn, (unsigned long long)at);
    if (reached <= at) {
        printf(": the interpreter's run was over, and the jit's went on\n");
    } else if (at >= ran) {
        printf(", %llu instructions in: the jit's run was over, and the interpreter's went on\n",
               (unsigned long long)there.steps);
    } else {
        printf(", %llu instructions in\n", (unsigned long long)there.steps);
        say(there, jitted);
    }
}

int run(const Image& img, GuestMemory& memory, Loader& loader, ObjCBridge& bridge, uint64_t n, uint64_t seed,
        int scope, uint32_t only, uint64_t budget, JitMutation mutate) {
    {
        Interpreter probe(img, memory, loader);
        Jit jit(probe);
        if (!jit.available()) {
            fprintf(stderr, "m32run-jit: --jit-slices: no JIT here: %s\n", jit.whyNot());
            return 2;
        }
    }
    const Env env{img, memory, loader, bridge, n, seed, budget, mutate};
    if (mutate != JitMutation::None) printf("  jit-slices: the JIT is told to commit %s\n", Jit::mutationName(mutate));
    auto of_the_profile = [](uint32_t fn) {
        for (const MixEntry& m : theMix)
            if ((m.addr & ~1u) == (fn & ~1u)) return true;
        return false;
    };
    auto said = [&](const Tally& t, const char* what) {
        printf("  jit-slices: %llu %s in slices of 1 to %llu instructions, seed %llu: %llu agree, "
               "%llu of them to a fault and in it, %llu differ, %llu not reproducible\n",
               (unsigned long long)t.functions, what, (unsigned long long)n, (unsigned long long)seed,
               (unsigned long long)t.agree, (unsigned long long)t.faults, (unsigned long long)t.differ,
               (unsigned long long)t.unstable);
        printf("    %llu slices compared over %llu instructions; of those that agree, they stop as:",
               (unsigned long long)t.slices, (unsigned long long)t.instructions);
        for (const auto& [k, v] : t.stops) printf(" %s x%llu", stopReasonName(StopReason(k)), (unsigned long long)v);
        printf("\n");
        // Nothing of a session's JIT, whose counts are every function's at once.
        if (!env.of_session) {
            printf("    of the %llu blocks the JIT entered in those, %llu were a turn taken inside one of the %llu "
                   "it made that branch to their own start; %llu times such a block left with less of the slice "
                   "left than a turn\n",
                   (unsigned long long)t.entered, (unsigned long long)t.turns, (unsigned long long)t.rounds,
                   (unsigned long long)t.turns_cut);
            printf("    and %llu were entered from another block by one of the %llu links it made, %llu of which "
                   "it undid\n",
                   (unsigned long long)t.linked, (unsigned long long)t.links, (unsigned long long)t.unlinked);
            printf("    and %llu from another block's way out by a register, which found them in the JIT's table "
                   "of arrivals; the table answered %llu of the loop's arrivals, and %llu times a way out by a "
                   "register found no block there to enter\n",
                   (unsigned long long)t.probed, (unsigned long long)t.tabled, (unsigned long long)t.probes_missed);
        }
    };
    // Every function to its first import.
    Tally t;
    if (only) {
        one(env, only, false, &t);
    } else {
        for (const MixEntry& m : theMix) one(env, m.addr, false, &t);
        if (scope != 1)
            for (uint32_t i = 0; i < img.functionCount(); ++i) one(env, img.functionStarts()[i], false, &t);
    }
    said(t, only ? "function" : scope == 1 ? "functions of the profile" : "functions of the profile and the table");
    // Every function of every library, where it was loaded.
    bool libraries_differ = false;
    if (!only && scope != 1) {
        for (const auto& [lib, slide] : loader.images()) {
            if (lib == &img) continue;
            Tally of_it;
            for (uint32_t i = 0; i < lib->functionCount(); ++i) one(env, lib->functionStarts()[i] + slide, false, &of_it);
            char what[96];
            snprintf(what, sizeof what, "functions of a library loaded %#x from where it was built for,", slide);
            said(of_it, what);
            libraries_differ |= of_it.differ != 0;
        }
    }
    // And the profile's with their imports served.
    Tally served;
    auto with_imports = [&](uint32_t fn) {
        if (const char* why = knownToDiffer(fn)) {
            ++served.known;
            printf("    %#010x is not run with its imports served: two runs of one engine differ then, "
                   "because %s\n", fn, why);
            return;
        }
        one(env, fn, true, &served);
    };
    if (only) {
        if (of_the_profile(only)) with_imports(only);
    } else {
        for (const MixEntry& m : theMix) with_imports(m.addr);
    }
    if (served.functions || served.known) said(served, "of the profile's again, with their imports served,");
    return t.differ || served.differ || libraries_differ ? 1 : 0;
}

}  // namespace jitslices
