// Part of core/host/m32run.cpp: --guest-memory-diff and --guest-memory-fuzz, the guest window's
// ledger held to what is on record of it.
//
// The window's bookkeeping is Rust (rust/crates/ios32-guest-memory). While the C++
// ledger it was written from was kept, both arms kept a pair of windows, one
// with each ledger, did to both what was done and compared them after every
// change. There is one ledger now, and each arm holds it to a record made
// while there were two:
//
// --guest-memory-diff TRACE... does to a window what an IOS32_GUEST_MEMORY_TRACE file says was
// done (the lines are set out in core/src/guest_memory.cpp), and holds it to
// what the file says of it: whether each change was made or refused, and each
// answer recorded after the n-th change of a window, asked again once that
// change has been made. `--tamper answer` changes the first recorded answer on
// the way, to show the comparison sees it.
//
// --guest-memory-fuzz N SEED record | FILE | list NAME makes its own changes, N
// sequences of them: regions that overlap, touch and nest, of no size, past
// the top of the space and of no access; pages closed and opened at the edges
// of regions and of the space, not whole, twice; ranges opened unlisted,
// shared and given fresh pages; resets that keep a range and that keep none;
// the space given up and reserved again. A line a sequence (guest-memory/fuzz/ and the
// sequence's seed), with how many changes it made, a digest of the changes
// and a digest of everything the pair was compared by:
//
//   whether each change was made, and the sentence it was refused with;
//   the regions, the committed bytes, the count of closed pages;
//   isMapped, isWritable, regionEnd, isClosed and readable -- of 0, 1, 4 and
//     8 bytes, a host page and a megabyte -- at every address a change has
//     named as an edge and at each region's edges, at the edge itself and a
//     byte and a page either side of it, and at addresses drawn from a seed;
//   after each commit, the protection of every host page of the window, as
//     the kernel reports it through mach_vm_region.
//
// The addresses asked at are drawn apart from the changes, so that the
// changes are the seed's whatever was answered. `--tamper map|close|prot`
// after --guest-memory-fuzz spoils the window after the first commit of every
// sequence -- a region nobody mapped, a page nobody closed, a page closed to
// the host behind the ledger's back -- to show the record notices. See
// core/host/frozen.h.

#include <mach/mach_vm.h>
#include <sys/mman.h>

#include <set>

namespace ios32 {
namespace {

struct GuestMemoryDiffRng {
    uint64_t s;
    uint64_t next() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return s;
    }
    uint64_t below(uint64_t n) { return next() % n; }
};

// What --tamper spoils, once: nothing, or one of the four.
enum class GuestMemoryTamper { None, Answer, Map, Close, Prot };

// One change of a window's state: its name as a trace has it and its numbers.
struct GuestMemoryChange {
    std::string what;
    std::vector<uint64_t> args;
    uint64_t arg(size_t i) const { return i < args.size() ? args[i] : 0; }
};

struct GuestMemoryDiffTotals {
    uint64_t changes = 0, refused = 0, answers = 0, probes = 0, commits = 0, differences = 0;
    std::vector<std::string> said;
    // Where a window's answers go: the digest of the line being made, or null
    // where nothing is digested.
    uint64_t* answer = nullptr;
    template <typename T>
    void feed(const T& v) {
        if (answer) *answer = frozen::fnvOf(*answer, v);
    }
    // The same, and into a digest of its own kind besides -- the lists, the
    // questions, the kernel's account -- which is how a spoiled window is
    // shown to be noticed by the kind of answer that should notice.
    enum Part { Lists, Questions, Kernel, Parts };
    uint64_t part[Parts] = {frozen::kSeed, frozen::kSeed, frozen::kSeed};
    template <typename T>
    void feed(Part p, const T& v) {
        feed(v);
        part[p] = frozen::fnvOf(part[p], v);
    }
    void differ(const std::string& line) {
        if (++differences <= 12) said.push_back(line);
    }
};

std::string memoryHex(uint64_t v) {
    char b[24];
    snprintf(b, sizeof b, "%llx", static_cast<unsigned long long>(v));
    return b;
}

std::string memoryChangeText(const GuestMemoryChange& c) {
    std::string out = c.what;
    for (uint64_t a : c.args) out += " " + memoryHex(a);
    return out;
}

// A window and what has been done to it.
struct MemoryWindow {
    GuestMemory memory;
    // Every address a change has named as the start or the end of a range.
    std::set<uint64_t> edges;
    uint64_t changes = 0;
};

// The protection of every host page of a window, as the kernel has it: runs
// of [offset, end) with one protection, -1 where nothing is mapped at all.
struct GuestMemoryHostRun {
    uint64_t lo, hi;
    int prot;
};

std::vector<GuestMemoryHostRun> memoryHostProtections(const GuestMemory& memory) {
    std::vector<GuestMemoryHostRun> out;
    if (!memory.base()) return out;
    const mach_vm_address_t base = reinterpret_cast<mach_vm_address_t>(memory.base());
    const mach_vm_address_t top = base + GuestMemory::kAddressSpace;
    auto add = [&](uint64_t lo, uint64_t hi, int prot) {
        if (lo >= hi) return;
        if (!out.empty() && out.back().hi == lo && out.back().prot == prot) {
            out.back().hi = hi;
        } else {
            out.push_back({lo, hi, prot});
        }
    };
    mach_vm_address_t at = base;
    while (at < top) {
        mach_vm_address_t addr = at;
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        const kern_return_t kr =
            mach_vm_region(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
                           reinterpret_cast<vm_region_info_t>(&info), &count, &object);
        if (kr != KERN_SUCCESS || addr >= top) {
            add(at - base, top - base, -1);
            break;
        }
        if (addr > at) add(at - base, addr - base, -1);
        const mach_vm_address_t lo = std::max(addr, at);
        const mach_vm_address_t hi = std::min<mach_vm_address_t>(addr + size, top);
        add(lo - base, hi - base, info.protection & (VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE));
        at = addr + size;
    }
    return out;
}

// The kernel's account of the window's pages, into the digest.
void memoryFeedProtections(MemoryWindow& w, GuestMemoryDiffTotals* totals) {
    ++totals->commits;
    const std::vector<GuestMemoryHostRun> a = memoryHostProtections(w.memory);
    totals->feed(GuestMemoryDiffTotals::Kernel, uint64_t(a.size()));
    for (const GuestMemoryHostRun& r : a) {
        totals->feed(GuestMemoryDiffTotals::Kernel, r.lo);
        totals->feed(GuestMemoryDiffTotals::Kernel, r.hi);
        totals->feed(GuestMemoryDiffTotals::Kernel, r.prot);
    }
}

// Does to the window what `c` says, and says whether it did it.
bool memoryApply(MemoryWindow& w, const GuestMemoryChange& c, std::string* err) {
    const uint32_t a = static_cast<uint32_t>(c.arg(0)), b = static_cast<uint32_t>(c.arg(1)),
                   d = static_cast<uint32_t>(c.arg(2));
    auto edge = [&](uint64_t lo, uint64_t size) {
        w.edges.insert(lo);
        w.edges.insert(lo + size);
    };
    GuestMemory& memory = w.memory;
    bool ok = false;
    if (c.what == "reserve") {
        memory.reserve(err);
        return memory.base() != nullptr;
    }
    if (c.what == "map") {
        ok = memory.mapRange(a, b, static_cast<int>(d), err);
    } else if (c.what == "commit") {
        ok = memory.commit(err);
    } else if (c.what == "unlisted") {
        ok = memory.openUnlisted(a, b, err);
    } else if (c.what == "close") {
        ok = memory.closePages(a, b);
    } else if (c.what == "open") {
        ok = memory.openPages(a, b);
    } else if (c.what == "share") {
        ok = memory.sharePages(a, b, d);
    } else if (c.what == "fresh") {
        ok = memory.freshPages(a, b);
    } else if (c.what == "reset") {
        memory.reset(a, b);
        ok = true;
    } else if (c.what == "release") {
        memory.release();
        ok = true;
    } else {
        *err = "not a change this knows";
    }
    if (c.what == "share") {
        edge(a, d);
        edge(b, d);
    } else if (c.what != "commit" && c.what != "release") {
        edge(a, b);
    }
    return ok;
}

// The window asked at every address worth asking, and every answer into the
// digest: `near` and each region's edges always, every edge any change has
// named when `full`.
void memoryAsk(MemoryWindow& w, const std::vector<uint64_t>& near, bool full, GuestMemoryDiffRng* rng,
            GuestMemoryDiffTotals* totals) {
    GuestMemory& a = w.memory;
    const std::vector<GuestMemory::Region> ra = a.regions();
    totals->feed(GuestMemoryDiffTotals::Lists, uint64_t(ra.size()));
    for (const GuestMemory::Region& r : ra) {
        totals->feed(GuestMemoryDiffTotals::Lists, r.addr);
        totals->feed(GuestMemoryDiffTotals::Lists, r.size);
        totals->feed(GuestMemoryDiffTotals::Lists, r.prot);
    }
    totals->feed(GuestMemoryDiffTotals::Lists, uint64_t(a.committedBytes()));
    totals->feed(GuestMemoryDiffTotals::Lists, uint64_t(a.closedPages()));

    const uint64_t page = a.hostPageSize() ? a.hostPageSize() : 0x4000;
    std::set<uint64_t> edges(near.begin(), near.end());
    // A window of many regions is asked at all of their edges only when asked
    // in full: a guest that maps a thousand is otherwise asked a million
    // times. Sixty-four, which was 128 between the two windows of a pair: the
    // record's sequences were asked by that rule.
    if (full || ra.size() <= 64) {
        for (const GuestMemory::Region& r : ra) {
            edges.insert(r.addr);
            edges.insert(static_cast<uint64_t>(r.addr) + r.size);
        }
    }
    if (full) {
        edges.insert(w.edges.begin(), w.edges.end());
        edges.insert({0, GuestMemory::kAddressSpace});
    }
    std::set<uint64_t> asked;
    for (uint64_t e : edges) {
        for (uint64_t d : {uint64_t(0), uint64_t(1), page - 1, page}) {
            if (e >= d) asked.insert(e - d);
            asked.insert(e + d);
        }
    }
    for (int i = 0, n = full ? 256 : 16; i < n; ++i) {
        // Half anywhere in the space and half inside something mapped.
        if ((i & 1) && !ra.empty()) {
            const GuestMemory::Region& r = ra[rng->below(ra.size())];
            asked.insert(r.addr + rng->below(r.size));
        } else {
            asked.insert(rng->below(GuestMemory::kAddressSpace));
        }
    }
    const size_t sizes[] = {0, 1, 4, 8, static_cast<size_t>(page), size_t(1) << 20};
    for (uint64_t at : asked) {
        for (size_t n : sizes) {
            ++totals->probes;
            totals->feed(GuestMemoryDiffTotals::Questions, uint8_t(a.readable(at, n)));
        }
        if (at >= GuestMemory::kAddressSpace) continue;
        const uint32_t addr = static_cast<uint32_t>(at);
        totals->probes += 4;
        totals->feed(GuestMemoryDiffTotals::Questions, uint8_t(a.isMapped(addr)));
        totals->feed(GuestMemoryDiffTotals::Questions, uint8_t(a.isWritable(addr)));
        totals->feed(GuestMemoryDiffTotals::Questions, uint32_t(a.regionEnd(addr)));
        totals->feed(GuestMemoryDiffTotals::Questions, uint8_t(a.isClosed(addr)));
    }
}

// One change made to the window. With `rng`, everything is asked after it and
// digested; with `recorded`, whether it was made is held to what a trace says.
// Whether the window made it.
bool memoryStep(MemoryWindow& w, const GuestMemoryChange& c, const std::string& when, const bool* recorded,
             GuestMemoryDiffRng* rng, GuestMemoryDiffTotals* totals) {
    std::string err;
    const bool ok = memoryApply(w, c, &err);
    ++w.changes;
    ++totals->changes;
    if (!ok) ++totals->refused;
    if (totals->answer) {
        totals->feed(uint8_t(ok));
        *totals->answer = frozen::fnvText(*totals->answer, err);
    }
    if (recorded && *recorded != ok)
        totals->differ(when + ": recorded as " + (*recorded ? "done" : "refused") + ", and the window " +
                       (ok ? "did it" : "refused") + (err.empty() ? "" : " (" + err + ")"));
    if (!rng) return ok;
    std::vector<uint64_t> near;
    if (c.what == "share") {
        near = {c.arg(0), c.arg(0) + c.arg(2), c.arg(1), c.arg(1) + c.arg(2)};
    } else if (c.what != "commit" && c.what != "release" && c.what != "reserve") {
        near = {c.arg(0), c.arg(0) + c.arg(1)};
    }
    const bool full = c.what == "commit" || c.what == "reset" || c.what == "release";
    memoryAsk(w, near, full, rng, totals);
    if (c.what == "commit") memoryFeedProtections(w, totals);
    return ok;
}

// The first whole host page of a region the window says may be written.
bool memoryWritablePage(const GuestMemory& memory, uint32_t* at) {
    const uint64_t hp = memory.hostPageSize();
    for (const GuestMemory::Region& r : memory.regions()) {
        const uint64_t lo = (static_cast<uint64_t>(r.addr) + hp - 1) / hp * hp;
        if ((r.prot & kProtWrite) && lo + hp <= static_cast<uint64_t>(r.addr) + r.size &&
            memory.isWritable(static_cast<uint32_t>(lo))) {
            *at = static_cast<uint32_t>(lo);
            return true;
        }
    }
    return false;
}

// ---- --guest-memory-diff

struct GuestMemoryAnswer {
    char what;
    uint64_t addr, n, said;
    size_t line;
};

int guestMemoryDiffTrace(const char* path, GuestMemoryTamper tamper) {
    FILE* f = fopen(path, "r");
    if (!f) {
        printf("%s: cannot be opened\n", path);
        return 2;
    }
    std::vector<std::string> lines;
    {
        char buf[512];
        while (fgets(buf, sizeof buf, f)) lines.push_back(buf);
        fclose(f);
    }
    unsigned page = 0;
    if (lines.empty() || sscanf(lines[0].c_str(), "ios32-guest-memory-trace 1 page %x", &page) != 1) {
        printf("%s: not a memory trace\n", path);
        return 2;
    }
    if (page != static_cast<unsigned>(getpagesize())) {
        printf("%s: recorded on a host with pages of %#x bytes, and this one's are %#x\n", path, page,
               static_cast<unsigned>(getpagesize()));
        return 2;
    }
    // The changes in the order of the file, and the answers by the window and
    // the number of changes they were given after.
    struct Line {
        std::string window;
        GuestMemoryChange change;
        bool ok;
        size_t line;
    };
    std::vector<Line> changes;
    std::map<std::pair<std::string, uint64_t>, std::vector<GuestMemoryAnswer>> answers;
    uint64_t recorded = 0;
    for (size_t i = 1; i < lines.size(); ++i) {
        std::vector<std::string> w;
        {
            const std::string& l = lines[i];
            size_t at = 0;
            while (at < l.size()) {
                while (at < l.size() && isspace(static_cast<unsigned char>(l[at]))) ++at;
                size_t end = at;
                while (end < l.size() && !isspace(static_cast<unsigned char>(l[end]))) ++end;
                if (end > at) w.push_back(l.substr(at, end - at));
                at = end;
            }
        }
        // A line cut short is the one a process died writing.
        if (w.size() < 3 || lines[i].empty() || lines[i].back() != '\n') continue;
        auto hex = [&](size_t k) { return strtoull(w[k].c_str(), nullptr, 16); };
        if (w[1] == "?") {
            if (w.size() < 6 || w[3].size() != 1) continue;
            GuestMemoryAnswer a{w[3][0], hex(4), 0, hex(w.size() - 1), i + 1};
            if (a.what == 'r' && w.size() >= 7) a.n = hex(5);
            if (tamper == GuestMemoryTamper::Answer && !recorded) {
                a.said ^= 1;
                printf("tampered: the answer recorded on line %zu\n", i + 1);
            }
            answers[{w[0], strtoull(w[2].c_str(), nullptr, 10)}].push_back(a);
            ++recorded;
        } else {
            Line l{w[0], {w[1], {}}, w.back() == "1", i + 1};
            for (size_t k = 2; k + 1 < w.size(); ++k) l.change.args.push_back(hex(k));
            changes.push_back(l);
        }
    }

    GuestMemoryDiffTotals totals;
    std::map<std::string, std::unique_ptr<MemoryWindow>> windows;
    auto asked = [&](const std::string& window, MemoryWindow& w) {
        auto it = answers.find({window, w.changes});
        if (it == answers.end()) return;
        for (const GuestMemoryAnswer& a : it->second) {
            ++totals.answers;
            const GuestMemory& memory = w.memory;
            const uint32_t addr = static_cast<uint32_t>(a.addr);
            const uint64_t got = a.what == 'm'   ? memory.isMapped(addr)
                                 : a.what == 'w' ? memory.isWritable(addr)
                                 : a.what == 'e' ? memory.regionEnd(addr)
                                                 : memory.readable(a.addr, static_cast<size_t>(a.n));
            if (got != a.said)
                totals.differ("line " + std::to_string(a.line) + ": " + a.what + " " + memoryHex(a.addr) +
                              (a.what == 'r' ? " " + memoryHex(a.n) : "") + " recorded " + memoryHex(a.said) +
                              ": the window answers " + memoryHex(got));
        }
        answers.erase(it);
    };
    for (const Line& l : changes) {
        std::unique_ptr<MemoryWindow>& w = windows[l.window];
        if (!w) {
            w = std::make_unique<MemoryWindow>();
            asked(l.window, *w);
        }
        const std::string when = "line " + std::to_string(l.line) + " (" + memoryChangeText(l.change) + ")";
        memoryStep(*w, l.change, when, &l.ok, nullptr, &totals);
        asked(l.window, *w);
    }
    uint64_t late = 0;
    for (auto& [key, list] : answers) late += list.size();
    if (tamper == GuestMemoryTamper::Answer && !recorded) printf("%s: nothing to tamper with\n", path);
    printf("%s: %llu changes, %llu of %llu recorded answers: ", path,
           static_cast<unsigned long long>(totals.changes), static_cast<unsigned long long>(totals.answers),
           static_cast<unsigned long long>(recorded));
    if (!totals.differences) {
        printf("as recorded\n");
    } else {
        printf("%llu differences\n", static_cast<unsigned long long>(totals.differences));
        for (const std::string& s : totals.said) printf("  %s\n", s.c_str());
    }
    if (late)
        printf("  (%llu answers were recorded after a change the file does not have)\n",
               static_cast<unsigned long long>(late));
    return totals.differences ? 1 : 0;
}

// m32run --guest-memory-diff [--tamper answer] TRACE...
int guestMemoryDiffMain(int argc, char** argv) {
    GuestMemoryTamper tamper = GuestMemoryTamper::None;
    int first = 2;
    if (argc >= 4 && !strcmp(argv[2], "--tamper")) {
        if (strcmp(argv[3], "answer")) {
            fprintf(stderr, "error: --guest-memory-diff --tamper answer; a region, a closed page or a protection is "
                            "spoiled where the kernel is asked, --guest-memory-fuzz --tamper map|close|prot\n");
            return 2;
        }
        tamper = GuestMemoryTamper::Answer;
        first = 4;
    }
    if (first >= argc) {
        fprintf(stderr, "usage: m32run --guest-memory-diff [--tamper answer] <trace>...\n");
        return 2;
    }
    int rc = 0;
    for (int i = first; i < argc; ++i) rc = std::max(rc, guestMemoryDiffTrace(argv[i], tamper));
    return rc;
}

// ---- --guest-memory-fuzz

// The line being made of a sequence, what is spoiled on the way, and the line
// whose changes are printed.
struct GuestMemoryFrozen {
    GuestMemoryTamper tamper = GuestMemoryTamper::None;
    const char* list = nullptr;
    frozen::Lines lines;
    // How many sequences were spoiled, and in how many of them each kind of
    // answer was not what it had been a moment before.
    uint64_t tampered = 0;
    uint64_t moved[GuestMemoryDiffTotals::Parts] = {0, 0, 0};
};

// One sequence of changes, drawn from `seed`, made to a window, whose line is
// added to z's.
void guestMemoryFuzzSequence(uint64_t seed, GuestMemoryDiffTotals* totals, GuestMemoryFrozen* z) {
    GuestMemoryDiffRng rng{seed | 1};
    // The questions are drawn from a stream of their own, so that the changes
    // are the seed's whatever regions the window lists.
    GuestMemoryDiffRng asks{(seed ^ 0x61736B73ull) | 1};
    GuestMemoryDiffRng* const probe = &asks;
    MemoryWindow pair;
    char name[48];
    snprintf(name, sizeof name, "guest-memory/fuzz/%016llx", static_cast<unsigned long long>(seed));
    const bool listed = z->list && !strcmp(z->list, name);
    uint64_t input = frozen::fnvOf(frozen::kSeed, uint64_t(getpagesize())), answer = frozen::kSeed;
    totals->answer = &answer;
    bool spoiled = z->tamper == GuestMemoryTamper::None;
    const uint64_t hp = static_cast<uint64_t>(getpagesize());
    const uint64_t grid = hp / 4;
    // Three places a sequence works in, so that what it maps collides: the
    // bottom of the space, somewhere in the middle, and the top.
    const uint64_t slots = 96;
    const uint64_t arenas[3] = {0, 0x40000000ull, GuestMemory::kAddressSpace - slots * grid};
    const uint64_t arena = arenas[rng.below(3)];
    const int prots[] = {0, 1, 2, 3, 4, 5, 7, 3, 3, 1, 8};
    auto step = [&](const std::string& what, std::vector<uint64_t> args) {
        GuestMemoryChange c{what, std::move(args)};
        char tag[64];
        snprintf(tag, sizeof tag, "seed %#llx change %llu (", static_cast<unsigned long long>(seed),
                 static_cast<unsigned long long>(pair.changes + 1));
        input = frozen::fnvText(input, memoryChangeText(c));
        const bool ok = memoryStep(pair, c, tag + memoryChangeText(c) + ")", nullptr, probe, totals);
        if (listed)
            printf("%s change %llu (%s): %s, answers so far %016llx\n", name,
                   static_cast<unsigned long long>(pair.changes), memoryChangeText(c).c_str(),
                   ok ? "made" : "refused", static_cast<unsigned long long>(answer));
        if (spoiled || c.what != "commit" || !ok) return;
        // The window spoiled, and asked again at once: a region or a closed
        // page the sequence never made, or a page closed to the host behind
        // the ledger's back, which only the kernel's account shows and which
        // is opened again once shown.
        const uint32_t hp = static_cast<uint32_t>(pair.memory.hostPageSize());
        std::string err;
        uint32_t at = 0;
        if (z->tamper == GuestMemoryTamper::Map) {
            at = 0xE0000000u;
            while (pair.memory.isMapped(at) || pair.memory.isMapped(at + hp - 1)) at += hp;
        } else if (!memoryWritablePage(pair.memory, &at)) {
            return;
        }
        // What the window says a moment before, at the addresses it is about
        // to be asked at: into digests nothing keeps, from a copy of the
        // stream, so that the line is spoiled by the spoiling alone.
        GuestMemoryDiffTotals before;
        GuestMemoryDiffRng same = *probe;
        memoryAsk(pair, {at, static_cast<uint64_t>(at) + hp}, true, &same, &before);
        memoryFeedProtections(pair, &before);
        if (z->tamper == GuestMemoryTamper::Map) spoiled = pair.memory.mapRange(at, hp, kProtRead | kProtWrite, &err);
        else if (z->tamper == GuestMemoryTamper::Close) spoiled = pair.memory.closePages(at, hp);
        else spoiled = mprotect(pair.memory.host(at), hp, PROT_NONE) == 0;
        if (!spoiled) return;
        ++z->tampered;
        for (uint64_t& p : totals->part) p = frozen::kSeed;
        memoryAsk(pair, {at, static_cast<uint64_t>(at) + hp}, true, probe, totals);
        memoryFeedProtections(pair, totals);
        for (int p = 0; p < GuestMemoryDiffTotals::Parts; ++p) z->moved[p] += totals->part[p] != before.part[p];
        if (z->tamper == GuestMemoryTamper::Prot) mprotect(pair.memory.host(at), hp, PROT_READ | PROT_WRITE);
    };
    // Whole pages inside the arena, mostly; now and then not whole, empty, or
    // run past the top, each of which is refused.
    auto pages = [&](uint64_t most, uint64_t* addr, uint64_t* size) {
        const uint64_t lo = rng.below(slots / 4);
        *addr = arena + lo * hp;
        *size = (1 + rng.below(std::min<uint64_t>(most, slots / 4 - lo))) * hp;
        switch (rng.below(24)) {
            case 0: *addr += grid; break;
            case 1: *size -= grid; break;
            case 2: *size = 0; break;
            case 3: *addr = GuestMemory::kAddressSpace - hp; *size = 2 * hp; break;
            default: break;
        }
    };
    if (rng.below(16)) step("reserve", {});
    const uint64_t count = 24 + rng.below(72);
    for (uint64_t i = 0; i < count; ++i) {
        const uint64_t pick = rng.below(100);
        uint64_t addr = 0, size = 0;
        if (pick < 42) {
            const uint64_t lo = rng.below(slots);
            addr = arena + lo * grid;
            size = (1 + rng.below(std::min<uint64_t>(slots - lo, 28))) * grid;
            switch (rng.below(16)) {
                case 0: size = 0; break;
                case 1: size -= 1 + rng.below(grid - 1); break;
                case 2: addr += 1 + rng.below(grid - 1); size = grid; break;
                case 3: addr = 0xFFFFF000u + rng.below(0x1000); size = 0x1000 + rng.below(0x3000); break;
                case 4: addr = rng.below(GuestMemory::kAddressSpace - (64u << 20)); size = 1 + rng.below(64u << 20); break;
                default: break;
            }
            step("map", {addr, size, static_cast<uint64_t>(prots[rng.below(sizeof prots / sizeof *prots)])});
        } else if (pick < 54) {
            step("commit", {});
        } else if (pick < 70) {
            pages(3, &addr, &size);
            step("close", {addr, size});
        } else if (pick < 82) {
            pages(6, &addr, &size);
            step("open", {addr, size});
        } else if (pick < 86) {
            pages(4, &addr, &size);
            step("unlisted", {addr, size});
        } else if (pick < 89) {
            uint64_t from = 0, n = 0;
            pages(2, &addr, &size);
            pages(2, &from, &n);
            step("share", {addr, from, size});
        } else if (pick < 92) {
            pages(3, &addr, &size);
            step("fresh", {addr, size});
        } else if (pick < 97) {
            // A reset that keeps whole pages, one that keeps a range that is
            // not whole -- which the host refuses to blank around, and which
            // leaves the window as it was but for what may be read -- and one
            // that keeps nothing.
            const uint64_t lo = rng.below(slots / 4 - 2);
            switch (rng.below(5)) {
                case 0: step("reset", {0, 0}); break;
                case 1: step("reset", {arena + lo * hp + grid, hp}); break;
                default: step("reset", {arena + lo * hp, (1 + rng.below(2)) * hp}); break;
            }
        } else if (pick < 99) {
            step("release", {});
            if (rng.below(4)) step("reserve", {});
        } else {
            step("reserve", {});
        }
    }
    if (pair.memory.base()) {
        memoryAsk(pair, {}, true, probe, totals);
        memoryFeedProtections(pair, totals);
    }
    z->lines.add(name, pair.changes, input, answer);
    totals->answer = nullptr;
}

// m32run --guest-memory-fuzz [--tamper map|close|prot] N SEED record | FILE | list NAME
int guestMemoryFuzzFrozen(uint64_t n, uint64_t seed, GuestMemoryTamper tamper, const frozen::Ask& ask) {
    GuestMemoryFrozen z;
    z.tamper = tamper;
    z.list = ask.list;
    GuestMemoryDiffTotals totals;
    for (uint64_t i = 0; i < n; ++i) guestMemoryFuzzSequence(seed + i * 0x9E3779B97F4A7C15ull, &totals, &z);
    if (ask.list) {
        for (const frozen::Line& l : z.lines.lines)
            if (l.name == ask.list) return 0;
        fprintf(stderr, "guest-memory-fuzz: no line %s\n", ask.list);
        return 2;
    }
    if (ask.path) {
        printf("guest-memory-fuzz: %llu sequences from %#llx in one window, %llu changes of which %llu "
               "refused, %llu questions, %llu sets of host protections",
               static_cast<unsigned long long>(n), static_cast<unsigned long long>(seed),
               static_cast<unsigned long long>(totals.changes),
               static_cast<unsigned long long>(totals.refused), static_cast<unsigned long long>(totals.probes),
               static_cast<unsigned long long>(totals.commits));
        if (tamper != GuestMemoryTamper::None)
            printf("; tampered: %llu sequences, and in %llu of them the lists moved, in %llu the questions' "
                   "answers, in %llu the kernel's account",
                   static_cast<unsigned long long>(z.tampered),
                   static_cast<unsigned long long>(z.moved[GuestMemoryDiffTotals::Lists]),
                   static_cast<unsigned long long>(z.moved[GuestMemoryDiffTotals::Questions]),
                   static_cast<unsigned long long>(z.moved[GuestMemoryDiffTotals::Kernel]));
        printf("\n");
    }
    return frozen::finish(ask, "guest-memory/fuzz/", z.lines);
}

// m32run --guest-memory-fuzz [--tamper map|close|prot] N SEED record | FILE | list NAME
int guestMemoryFuzzMain(int argc, char** argv) {
    static const char* const usage =
        "usage: m32run --guest-memory-fuzz [--tamper map|close|prot] N SEED record | FILE | list NAME\n";
    GuestMemoryTamper tamper = GuestMemoryTamper::None;
    if (argc >= 4 && !strcmp(argv[2], "--tamper")) {
        const std::string what = argv[3];
        tamper = what == "map" ? GuestMemoryTamper::Map : what == "close" ? GuestMemoryTamper::Close
                 : what == "prot" ? GuestMemoryTamper::Prot : GuestMemoryTamper::None;
        if (tamper == GuestMemoryTamper::None || argc < 7) {
            fputs(usage, stderr);
            return 2;
        }
        argv += 2;
        argc -= 2;
    }
    // A run with nothing after the seed was two windows compared with each
    // other, which needed two ledgers.
    const frozen::Ask ask = argc >= 5 ? frozen::ask(argc - 4, argv + 4) : frozen::Ask{};
    if (!ask.given) {
        fputs(usage, stderr);
        return 2;
    }
    return guestMemoryFuzzFrozen(strtoull(argv[2], nullptr, 0), strtoull(argv[3], nullptr, 0), tamper, ask);
}

}  // namespace
}  // namespace ios32
