// Part of core/host/m32run.cpp: `m32run-jit IMAGE --classes 0 --mix FILE --jit-sessions`, the JITs of sessions that end and begin in one process.
//
// A process runs one app after another, and a session that is over may not
// be gone: one held back at its stop has a callback of its own still in the
// guest, and keeps its image -- and so its JIT, whose blocks are of the
// image's records -- while the next session runs beside it. So a process has
// a JIT a session and now and then two at once, one code buffer that all of
// them put their blocks in, and a number for each JIT that an interpreter
// says which it runs in by. This walks that life with JITs made here:
//
//   one, and a second while the first lives: the second's blocks go after the
//   first's, and the first still runs what it compiled;
//   the first gone and a third made: after the second's, since the second
//   holds the buffer -- nothing is written over while any JIT may run;
//   all gone and a fourth made: the buffer is begun again, at its start;
//   sixteen at once, and the seventeenth is refused, with the reason;
//   a session's, made over the loader: an interpreter made over the loader
//   after it runs compiled, one made before it does not, and nor does one
//   made after the JIT is gone.
//
// What each ran is held to the interpreter's by what it left of one function
// of the profile: the mix's compute-only one (--mix), which compiles whole and
// calls nothing.
namespace jitsessions {

inline uint32_t function() { return mixOf(kMixComputeOnly).front(); }

struct Ran {
    StopReason stop = StopReason::Running;
    uint64_t steps = 0;
    uint64_t digest = 0;
    bool operator==(const Ran& o) const { return stop == o.stop && steps == o.steps && digest == o.digest; }
};

// The function once, from the same start each time, over `probe`.
inline Ran once(GuestMemory& memory, Interpreter& probe) {
    memset(memory.host(kMixScratch), 0, kMixScratchSize);
    uint32_t x = 0x12345678u;
    for (uint32_t i = 0; i < 0x400; i += 4) {
        x = x * 1664525u + 1013904223u;
        memory.write<uint32_t>(kMixScratch + i, x);
    }
    for (uint32_t& r : probe.cpu().r) r = 0;
    probe.cpu().sp() = kMixScratch + kMixScratchSize - 4096;
    const uint64_t before = probe.steps();
    Ran ran;
    ran.stop = probe.call(function(), {kMixScratch}, 2000000);
    ran.steps = probe.steps() - before;
    uint64_t h = frozen::fnv(frozen::kSeed, probe.cpu().r, sizeof probe.cpu().r);
    ran.digest = frozen::fnv(h, memory.host(kMixScratch), kMixScratchSize);
    return ran;
}

int run(const Image& img, GuestMemory& memory, Loader& loader) {
    std::string err;
    if (!memory.mapRange(kMixScratch, kMixScratchSize, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }
    JitCode& buffer = JitCode::ofProcess();
    if (!buffer.available()) {
        fprintf(stderr, "m32run-jit: --jit-sessions: no JIT here: %s\n", buffer.whyNot());
        return 2;
    }
    printf("  jit code buffer: %s\n", buffer.mapping());
    bool good = true;
    auto say = [&](const char* what, bool ok) {
        printf("  %s: %s\n", what, ok ? "yes" : "\033[31mNO\033[0m");
        good &= ok;
    };

    // This walk makes every JIT it speaks of: a session's that IOS32_ENGINE
    // gave the run would hold the buffer beside them.
    if (getenv("IOS32_ENGINE")) {
        fprintf(stderr, "m32run-jit: --jit-sessions makes its own JITs: run it without IOS32_ENGINE\n");
        return 2;
    }
    Interpreter plain(img, memory, loader);
    const Ran wanted = once(memory, plain);
    printf("  the interpreter: %s after %llu instructions\n", stopReasonName(wanted.stop),
           (unsigned long long)wanted.steps);
    say("the buffer holds nothing before a JIT is made", buffer.used() == 0);

    // One, and a second while the first lives.
    Interpreter first_probe(img, memory, loader), second_probe(img, memory, loader);
    auto first = std::make_unique<Jit>(first_probe);
    const bool first_ran = once(memory, first_probe) == wanted;
    const uint64_t a = first->stats().code_bytes;
    say("the first JIT runs the function as the interpreter does, compiled", first_ran && a != 0 && buffer.used() == a);
    auto second = std::make_unique<Jit>(second_probe);
    const bool second_ran = once(memory, second_probe) == wanted;
    const uint64_t b = second->stats().code_bytes;
    say("a second, made while the first lives, compiles it again for itself: its blocks go after the first's",
        second_ran && b == a && buffer.used() == a + b);
    const uint64_t entered = first->stats().entries;
    say("...and the first still runs what it compiled, with nothing compiled anew",
        once(memory, first_probe) == wanted && first->stats().code_bytes == a && first->stats().entries > entered &&
            buffer.used() == a + b);

    // The first gone, and a third: not at the start, which the second's blocks are after.
    first.reset();
    say("an interpreter whose JIT is gone runs interpreted", once(memory, first_probe) == wanted);
    Interpreter third_probe(img, memory, loader);
    auto third = std::make_unique<Jit>(third_probe);
    const bool third_ran = once(memory, third_probe) == wanted;
    say("with the first gone a third's blocks go after the second's: nothing is written over while a JIT holds "
        "the buffer",
        third_ran && buffer.used() == a + b + third->stats().code_bytes && once(memory, second_probe) == wanted);

    // All gone: the buffer is begun again.
    second.reset();
    third.reset();
    say("with every JIT gone the buffer holds nothing", buffer.used() == 0);
    {
        Interpreter fourth_probe(img, memory, loader);
        Jit fourth(fourth_probe);
        say("...and a fourth's blocks are at its start again, and run",
            once(memory, fourth_probe) == wanted && buffer.used() == a && fourth.stats().code_bytes == a);
    }

    // As many at once as the process keeps, and one more.
    {
        std::vector<std::unique_ptr<Interpreter>> probes;
        std::vector<std::unique_ptr<Jit>> jits;
        size_t available = 0;
        for (int i = 0; i < 17; ++i) {
            probes.push_back(std::make_unique<Interpreter>(img, memory, loader));
            jits.push_back(std::make_unique<Jit>(*probes.back()));
            if (jits.back()->available()) ++available;
        }
        say("sixteen JITs live at once, and the seventeenth is refused",
            available == 16 && !jits.back()->available());
        printf("    the seventeenth: %s\n", jits.back()->whyNot());
        say("...whose interpreter runs interpreted, as the sixteenth's runs compiled",
            once(memory, *probes.back()) == wanted && once(memory, *probes[15]) == wanted &&
                jits[15]->stats().entries != 0 && jits.back()->stats().entries == 0);
    }
    say("with those gone the buffer holds nothing", buffer.used() == 0);

    // A session's: every interpreter made over the loader while it lives.
    {
        Interpreter before(img, memory, loader);
        auto session = std::make_unique<Jit>(loader, /*counted=*/true);
        Interpreter during(img, memory, loader), also(img, memory, loader);
        const bool ran = once(memory, during) == wanted;
        const uint64_t entries = session->stats().entries;
        say("an interpreter made over a session's loader after its JIT runs in it", ran && entries != 0);
        say("...and so does the next, which compiles nothing the first did",
            once(memory, also) == wanted && session->stats().entries == 2 * entries &&
                session->stats().code_bytes == a);
        say("one made before the session's JIT does not",
            once(memory, before) == wanted && session->stats().entries == 2 * entries);
        session.reset();
        Interpreter after(img, memory, loader);
        say("nor does one made after the JIT is gone, nor one that had it",
            once(memory, after) == wanted && once(memory, during) == wanted && buffer.used() == 0);
    }
    printf("  jit-sessions: %s\n", good ? "\033[32mall as said\033[0m" : "\033[31mNOT as said\033[0m");
    return good ? 0 : 1;
}

}  // namespace jitsessions
