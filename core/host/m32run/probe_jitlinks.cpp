// Part of core/host/m32run.cpp: `m32run-jit IMAGE --classes 0 --jit-links`, blocks that go to each other, and what brings a thread out from among them.
//
// A block's way out to an address is a branch of one word that goes to the
// words after it, and back to the JIT's loop. Where the loop goes on from
// such a way out to a block, by an arrival that is always its own or by the
// line going on, it has the host write a branch to that block over the word
// (ios32::JitCode::patch; rust/crates/ios32-jit/src/run.rs, Jit::link), and
// from then on a thread goes from the one block to the other with no loop
// between. The loop is where two things are asked on the way to every block:
// whether a memory watch is armed, and whether the guest has asked for the
// fault of a load from its null page since the blocks were made. A thread
// among linked blocks asks neither, and neither does one going round inside a
// block that branches to its own start. So whoever throws either switch says
// so to every JIT (tellJitsOfSwitches), which writes every link back as it
// was made and every turn's branch to where the block leaves: the thread
// comes back to the loop where its block's words next say to.
//
// What `--jit-slices` and `--jit-threads` hold is that linked blocks leave
// what the interpreter leaves wherever a slice ends. This is the rest:
//
//   a routine of blocks that go to each other until a count reaches its
//   limit -- by a branch taken, by a branch fallen from and by a branch back
//   -- and one of a single block that branches to its own start, each
//   run to its end by the interpreter and by a JIT: the same registers, the
//   same count of instructions, the same memory -- and what the JIT says it
//   linked. With IOS32_JIT_LINKS=0 it links nothing and leaves the same; and
//   with a code buffer too small for the last block
//   (IOS32_JIT_CODE_MEMORY_BYTES), the way out to that block stays a way out.
//
//   the same two, with no limit to reach, each on a thread of its own in a
//   slice with no end to speak of; and a memory watch armed by this thread
//   once the routine's count says the other is well inside. The watch is of
//   the word the routine stores its count to, for one store. The thread
//   comes back: the interpreter runs what is left of its slice, tells the
//   watch of the next store -- `ios32: mw ... <- COUNT` on the standard error,
//   with a count that is past the one this thread read before it armed the
//   watch -- and the watch, told its one store, disarms itself at the store
//   after. Only then is the routine given a limit, and returns.
//
//   the two blocks again, each turn of which loads from the guest's null
//   page; and the null page's switch thrown by this thread once the other is
//   inside. The blocks it is in were made with no guard in front of that
//   load. It comes back; the JIT has forgotten them, and the block made in
//   their place has the guard: the load is the fault a device takes, and the
//   call ends in it.
//
// `--mutate link-kept` has the JIT leave its links as they are where it
// forgets what it compiled: the thread stays among the blocks made before
// the switch, the fault never comes, and the last of these says so.
//
// A third routine is of two blocks that go to each other by what a register
// holds, as a call through a pointer and its return do. No link is made
// between them: there is no address to link to. What takes a thread from the
// one to the other is the JIT's table of the arrivals it has an answer for,
// which each block asks in its own words on its way out and, finding the
// other there, goes on into it with no loop between. So it too asks neither
// of the two questions, and whoever throws a switch has the table answer
// nothing (a memory watch) or has everything taken out of it (the null
// page): the thread comes back to the loop at the end of the block it is in.
// This routine is run through all three of the above. `--mutate probe-kept`
// has the JIT leave the table as it is: the thread stays among its blocks
// for either switch, and both say so.
#include <atomic>
#include <chrono>
#include <thread>

namespace jitlinks {

constexpr uint32_t kScratch = 0xB6000000u;
constexpr uint32_t kSize = 0x10000;
constexpr uint32_t kChain = kScratch;
constexpr uint32_t kTurn = kScratch + 0x100;
constexpr uint32_t kByRegister = kScratch + 0x200;
constexpr uint32_t kCodeSize = 0x1000;
// The word the routine stores its count to, and after it the limit it reads.
constexpr uint32_t kData = kScratch + 0x8000;
constexpr uint32_t kStack = kScratch + 0xE000;
// An address in the guest's null page.
constexpr uint32_t kNull = 0x800;

//   0  ldr r3, [r6]        the null page, where r6 points
//   4  str r5, [r1]        the count, where another thread reads it
//   8  add r5, r5, #1
//  12  tst r5, #1
//  16  bne 24              the end of the first block: taken where the count is odd
//  20  add r7, r7, #1      and fallen from where it is even, into this one
//  24  ldr r2, [r1, #4]    the limit; arrived at, this is a block of its own
//  28  cmp r5, r2
//  32  bne 0               the end of both, back to the first
//  36  bx lr
//
// One straight line, so that every arrival in it is on a record of the table
// the last fetch landed in, which is the arrival the loop takes by itself: a
// branch under no condition would end the line, and what is lowered where
// the guest arrives after it is a table of its own.
const uint32_t kChainWords[] = {0xe5963000u, 0xe5815000u, 0xe2855001u, 0xe3150001u, 0x1a000000u,
                                0xe2877001u, 0xe5912004u, 0xe1550002u, 0x1afffff6u, 0xe12fff1eu};
// The same in one block, whose last instruction branches to its first.
const uint32_t kTurnWords[] = {0xe5963000u, 0xe5815000u, 0xe2855001u, 0xe5912004u,
                               0xe1550002u, 0x1afffff9u, 0xe12fff1eu};

// Two blocks that go to each other by a register, r8 and r10, until the
// count reaches its limit:
//   0  ldr r3, [r6]        the null page
//   4  str r5, [r1]        the count
//   8  add r5, r5, #1
//  12  ldr r2, [r1, #4]    the limit
//  16  cmp r5, r2
//  20  bxne r8             the end of the first block: to 28, by the register
//  24  bxeq lr             at the limit
//  28  add r7, r7, #1      the second
//  32  cmp r5, r2
//  36  bxne r10            back to the first, by the register
//  40  bx lr
// Each `bx` is under a condition, so that the line goes on past it and the
// whole is one table: see above.
const uint32_t kByRegisterWords[] = {0xe5963000u, 0xe5815000u, 0xe2855001u, 0xe5912004u, 0xe1550002u, 0x112fff18u,
                                     0x012fff1eu, 0xe2877001u, 0xe1550002u, 0x112fff1au, 0xe12fff1eu};

// How far the count is to have gone before the other thread is taken to be
// inside -- going from block to block, or round -- and how much further the
// limit is put once it has come back.
constexpr uint32_t kInside = 1000000;
constexpr uint32_t kMore = 300000;

// The mistake the JITs made here are to commit, if any (--mutate).
JitMutation g_mutate = JitMutation::None;

struct Left {
    StopReason stop = StopReason::Running;
    uint32_t r[16] = {};
    uint64_t steps = 0;
    uint32_t count = 0, fault_addr = 0;
    bool operator==(const Left& o) const {
        return stop == o.stop && !memcmp(r, o.r, sizeof r) && steps == o.steps && count == o.count &&
               fault_addr == o.fault_addr;
    }
};

inline uint32_t countNow(GuestMemory& memory) {
    return __atomic_load_n(reinterpret_cast<uint32_t*>(memory.host(kData)), __ATOMIC_RELAXED);
}

inline void setLimit(GuestMemory& memory, uint32_t limit) {
    __atomic_store_n(reinterpret_cast<uint32_t*>(memory.host(kData + 4)), limit, __ATOMIC_RELAXED);
}

inline void prepare(GuestMemory& memory, Interpreter& probe, uint32_t limit) {
    memory.write<uint32_t>(kData, 0);
    setLimit(memory, limit);
    probe.setUseRecompiler(false);
    probe.setRecompilerInner(false);
    for (uint32_t& r : probe.cpu().r) r = 0;
    probe.cpu().r[6] = kNull;
    // Where the third routine's two blocks go by.
    probe.cpu().r[8] = kByRegister + 28;
    probe.cpu().r[10] = kByRegister;
    probe.cpu().r[13] = kStack;
}

// The routine at `fn` to its end, the limit being `limit`.
inline Left whole(GuestMemory& memory, Interpreter& probe, uint32_t fn, uint32_t limit) {
    prepare(memory, probe, limit);
    Left left;
    const uint64_t from = probe.steps();
    left.stop = probe.callPointer(fn, {0, kData, 0, 0}, 100000000);
    left.steps = probe.steps() - from;
    memcpy(left.r, probe.cpu().r, sizeof left.r);
    left.count = memory.read<uint32_t>(kData);
    return left;
}

// Waits until `done` answers true, for so many milliseconds at most.
template <typename F>
bool within(int ms, F done) {
    const auto until = std::chrono::steady_clock::now() + std::chrono::milliseconds(ms);
    while (!done()) {
        if (std::chrono::steady_clock::now() > until) return false;
        std::this_thread::yield();
    }
    return true;
}

int run(const Image& img, GuestMemory& memory, Loader& loader, JitMutation mutate) {
    g_mutate = mutate;
    if (mutate != JitMutation::None) printf("  jit-links: the JIT is told to commit %s\n", Jit::mutationName(mutate));
    if (getenv("IOS32_ENGINE")) {
        fprintf(stderr, "m32run-jit: --jit-links makes its own JITs: run it without IOS32_ENGINE\n");
        return 2;
    }
    std::string err;
    if (!memory.mapRange(kScratch, kSize, kProtRead | kProtWrite, &err) || !memory.commit(&err)) {
        fprintf(stderr, "m32run-jit: --jit-links: %s\n", err.c_str());
        return 2;
    }
    // The guest's null page, readable: see probe_jitfaults.cpp. The routines
    // read it, so the null page's switch is off for them -- every guest has it
    // on -- but where this thread throws it, and on again at the end.
    if (!memory.isMapped(kNull) && (!memory.mapRange(0, 0x1000, kProtRead | kProtWrite, &err) || !memory.commit(&err))) {
        fprintf(stderr, "m32run-jit: --jit-links: the null page: %s\n", err.c_str());
        return 2;
    }
    setNullPageFaults(false);
    {
        Interpreter probe(img, memory, loader);
        Jit jit(probe, g_mutate);
        if (!jit.available()) {
            fprintf(stderr, "m32run-jit: --jit-links: no JIT here: %s\n", jit.whyNot());
            return 2;
        }
        printf("  jit code buffer: %s\n", jit.mapping());
        printf("  links: %s\n", Jit::links() ? "made" : "refused (IOS32_JIT_LINKS=0)");
    }
    memset(memory.host(kScratch), 0, kSize);
    for (size_t w = 0; w < sizeof kChainWords / 4; ++w) memory.write<uint32_t>(kChain + uint32_t(w) * 4, kChainWords[w]);
    for (size_t w = 0; w < sizeof kTurnWords / 4; ++w) memory.write<uint32_t>(kTurn + uint32_t(w) * 4, kTurnWords[w]);
    for (size_t w = 0; w < sizeof kByRegisterWords / 4; ++w)
        memory.write<uint32_t>(kByRegister + uint32_t(w) * 4, kByRegisterWords[w]);
    // The one way code outside an image is run at all.
    noteCodeCopiedOutOfAnImage(kScratch, kCodeSize);

    size_t watch_cause = IOS32_TALLY_WALKED;
    for (size_t k = 0; k < IOS32_TALLY_WALKED; ++k)
        if (Jit::walkedCause(k).find("memory watch") != std::string::npos) watch_cause = k;

    bool good = watch_cause != IOS32_TALLY_WALKED;
    auto say = [&](const std::string& what, bool ok) {
        printf("  %s: %s\n", what.c_str(), ok ? "yes" : "\033[31mNO\033[0m");
        good &= ok;
    };
    constexpr uint32_t kTimes = 1000;
    struct Routine {
        const char* name;
        uint32_t fn;
        // Its blocks, and of them those that go round; the links between
        // them; and how many instructions kTimes times round and the return
        // are.
        uint64_t blocks, rounds, links, steps;
        // Whether its blocks go to each other by a register, with no link.
        bool by_register;
    };
    const Routine routines[] = {
        // The first block's five and then the three it branches to, or the
        // four it falls into. Linked: each way of the first block's branch,
        // the branch back from each of the two it goes to, and the fall into
        // the return from whichever of them the count ends in.
        {"blocks that go to each other", kChain, 4, 0, 5, uint64_t(kTimes) / 2 * 17 + 1, false},
        {"a block that branches to its own start", kTurn, 2, 1, 1, uint64_t(kTimes) / 2 * 12 + 1, false},
        // The two, nine instructions a time round, and the return the first
        // falls to at the limit; the one link is that fall's, made as the
        // routine ends.
        {"blocks that go to each other by a register", kByRegister, 3, 0, 1, uint64_t(kTimes) * 9 - 2, true},
    };

    // ---- each to its end, by the interpreter and by a JIT
    for (const Routine& c : routines) {
        Interpreter plain(img, memory, loader), probe(img, memory, loader);
        plain.setJit(0);
        const Left wanted = whole(memory, plain, c.fn, kTimes);
        Jit jit(probe, g_mutate);
        const Left got = whole(memory, probe, c.fn, kTimes);
        const Jit::Stats st = jit.stats();
        printf("  %s, %u times round: the interpreter %s after %llu instructions; the JIT %s after %llu, in %llu "
               "blocks (%llu of them go round) of %llu bytes of code, entered %llu times: %llu from another block "
               "by one of the %llu links it made, %llu as a turn inside, %llu from another block's way out by a "
               "register, where %llu more found no block\n",
               c.name, kTimes, stopReasonName(wanted.stop), (unsigned long long)wanted.steps,
               stopReasonName(got.stop), (unsigned long long)got.steps, (unsigned long long)st.blocks,
               (unsigned long long)st.rounds, (unsigned long long)st.code_bytes, (unsigned long long)st.entered,
               (unsigned long long)st.linked, (unsigned long long)st.links, (unsigned long long)st.turns,
               (unsigned long long)st.probed, (unsigned long long)st.probes_missed);
        say(std::string(c.name) + ": the interpreter returns with the count at its limit",
            wanted.stop == StopReason::Returned && wanted.count == kTimes - 1 && wanted.r[5] == kTimes &&
                wanted.steps == c.steps);
        say(std::string(c.name) + ": the JIT leaves what the interpreter left", got == wanted);
        say(std::string(c.name) + ": ...having run all of it inside blocks", st.in_blocks == got.steps && st.walked == 0);
        // Whatever the code buffer has room for is linked, and with links
        // refused nothing is.
        say(std::string(c.name) + ": ...its blocks made, and linked as far as the links go",
            st.blocks == c.blocks && st.rounds == c.rounds && st.links == (Jit::links() ? c.links : 0) &&
                st.unlinked == 0 && (st.linked != 0) == (Jit::links() && c.links > 1));
        // Two arrivals at each of the two before the table has it, and one at
        // the return: every other block is entered from the other's way out,
        // and four ways out find nothing -- three before the table has the
        // blocks, and the return. With links refused nobody asks the table.
        if (c.by_register)
            say(std::string(c.name) + ": ...each entered from the other's way out, which found it in the table of "
                                      "arrivals",
                Jit::links() ? st.probed == 2 * uint64_t(kTimes) - 5 && st.probes_missed == 4
                             : st.probed + st.probes_missed + st.tabled == 0);
    }

    // ---- a switch thrown by this thread while another is inside
    auto threaded = [&](const Routine& c, bool null_page) {
        Interpreter probe(img, memory, loader);
        Jit jit(probe, g_mutate);
        prepare(memory, probe, UINT32_MAX);
        StopReason stop = StopReason::Running;
        std::atomic<bool> over{false};
        std::thread other([&] {
            stop = probe.callPointer(c.fn, {0, kData, 0, 0}, UINT64_MAX >> 2);
            over.store(true);
        });
        // Nothing of the JIT is asked while the other thread is in it: what an
        // interpreter has counted is its own until its call is over.
        const bool inside = within(60000, [&] { return countNow(memory) >= kInside || over.load(); }) && !over.load();
        const uint32_t at = countNow(memory);
        bool back = false;
        if (null_page) {
            setNullPageFaults(true);
            // The call ends in the fault: nobody answers it here.
            back = within(5000, [&] { return over.load(); });
        } else {
            // One store told, of the count's own word; the store after it
            // finds the watch spent and disarms it.
            setMemoryWatch(kData, kData + 4, 1);
            back = within(5000, [&] { return detail::g_mwatch_hi == 0 || over.load(); }) && !over.load();
        }
        // The routine is let go: a limit a little past where its count is.
        const uint32_t now = countNow(memory);
        if (!over.load()) setLimit(memory, now + kMore);
        other.join();
        if (null_page) setNullPageFaults(false);
        setMemoryWatch(0, 0, 0);
        const Jit::Stats st = jit.stats();
        const uint32_t ended = memory.read<uint32_t>(kData);
        const std::string name = std::string(c.name) + (null_page ? ", the null page's switch thrown"
                                                                   : ", a memory watch armed") +
                                 " by another thread";
        printf("  %s: the routine's count was %u when it was; the thread %s, and the call ended %s with the count "
               "at %u; the JIT made %llu links and undid %llu, %llu of its %llu blocks go round, %llu were entered "
               "by a link, %llu from a way out by a register and %llu were a turn inside, %llu instructions walked "
               "for the watch\n",
               name.c_str(), at, back ? "came back" : "did NOT come back", stopReasonName(stop), ended,
               (unsigned long long)st.links, (unsigned long long)st.unlinked, (unsigned long long)st.rounds,
               (unsigned long long)st.blocks, (unsigned long long)st.linked, (unsigned long long)st.probed,
               (unsigned long long)st.turns, (unsigned long long)st.walked_by[watch_cause]);
        // The way out to the return is never come to before the switch: the
        // links are the others. Where the null page's switch was thrown the
        // thread may have come back in the middle of a time round, and the
        // block made of what was left of it been linked to the one after:
        // one block and one link more, undone when the switch is put back.
        const uint64_t links = Jit::links() ? c.links - 1 : 0;
        const uint64_t more = null_page && Jit::links() ? 1 : 0;
        say(name + ": the thread was inside, going from block to block or round", inside && st.links >= links &&
                st.links <= links + more && st.rounds == c.rounds &&
                (st.linked >= kInside / 2 || st.turns >= kInside / 2 || st.probed >= kInside / 2 ||
                 !Jit::links()) &&
                (c.by_register && Jit::links()) == (st.probed != 0));
        say(name + ": it came back to the loop", back);
        if (null_page) {
            // The three blocks, and the first made again with its guard.
            say(name + ": ...and the load it made next was the fault a device takes",
                stop == StopReason::MemoryFault && probe.faultAddr() == kNull && st.blocks >= c.blocks &&
                    st.blocks <= c.blocks + 1 && st.unlinked == st.links);
        } else {
            say(name + ": ...and the interpreter ran what was left of its slice, the watch told of its store",
                stop == StopReason::Returned && probe.cpu().r[5] == now + kMore && st.walked_by[watch_cause] != 0 &&
                    st.unlinked == links);
        }
    };
    threaded(routines[0], false);
    threaded(routines[1], false);
    threaded(routines[0], true);
    threaded(routines[2], false);
    threaded(routines[2], true);
    setNullPageFaults(true);

    printf("  jit-links: %s\n", good ? "\033[32mall as said\033[0m" : "\033[31mNOT as said\033[0m");
    return good ? 0 : 1;
}

}  // namespace jitlinks
