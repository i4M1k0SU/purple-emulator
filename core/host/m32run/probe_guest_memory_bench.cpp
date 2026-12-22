// Part of core/host/m32run.cpp: --guest-memory-bench, what the guest window's questions
// and its changes of state cost.
//
// The window is asked whether an address is mapped two or three times for
// every guest-to-guest send, where a span ends for every pointer argument of a
// trap, and whether four bytes can be read for every isa the bridge reads out
// of it; and it is changed a dozen times a session, when the loader and the
// bridge map what they need. This times both on a window laid out as a
// session lays one out -- an image's segments abutting, the libraries, the
// three malloc arenas, the stacks, the mmap arena, the trap page and the
// handles' slots -- with no page closed and then with a few closed in the
// mmap arena, which is where a guest closes them and what turns each
// question's last test from one load into a look at the bitmap.
//
// The questions are asked of 4096 addresses drawn once from a fixed seed,
// seven in eight inside something mapped, so that the search branches as it
// does on a guest's pointers and not as it would on one address asked again.
// Each figure is the best and the median of several runs, nanoseconds a call:
// the best is what the code costs, and the median says how far the machine
// was from letting it.
//
// The ledger asked is the window's own, which is Rust's
// (rust/crates/ios32-guest-memory). While the C++ ledger it moved from was kept, this
// timed the two turn and turn about; the last figures of that are in
// docs/architecture.md. The sum of what was answered is printed, and is the
// same number for the same RUNS and ROUNDS: the addresses are the seed's.

namespace ios32 {
namespace {

struct GuestMemoryBenchRegion {
    uint32_t addr;
    uint32_t size;
    int prot;
};

// A session's window, from the constants the loader and the bridge map by. The
// image is a made-up one of the usual shape: a null page of no access, text,
// data that abuts it, and the link-edit segment after a hole.
std::vector<GuestMemoryBenchRegion> guestMemoryBenchLayout() {
    const int rw = kProtRead | kProtWrite;
    return {
        {0x00000000u, 0x00001000u, kProtNone},
        {0x00001000u, 0x00A3C000u, kProtRead | kProtExec},
        {0x00A3D000u, 0x0011F000u, rw},
        {0x00B5C000u, 0x00240000u, rw},
        {0x00DA0000u, 0x00094000u, kProtRead},
        {0x00E40000u, 0x00100000u, rw},
        {0x10000000u, 0x00640000u, kProtRead | kProtExec},
        {0x10640000u, 0x00058000u, rw},
        {0x10800000u, 0x002C0000u, kProtRead | kProtExec},
        {0x10AC0000u, 0x00024000u, rw},
        {kLowMallocBase, kLowMallocSize, rw},
        {kGuestThreadStackBase, kGuestThreadStackRegion, rw},
        {kCallStackBase, kCallStackSize, rw},
        {kCallStackTop, 1u << 20, rw},
        {kGuestHeapBase, kGuestHeapSize, rw},
        {kMallocHeapBase, kMallocHeapSize, rw},
        {kMmapArenaBase, kMmapArenaSize, rw},
        {0xF0000000u, 1u << 20, kProtRead},
        {LibcBridge::kFileHandleBase, LibcBridge::kFileHandlePage + 0x100, rw},
        {LibcBridge::kDirHandleBase, LibcBridge::kDirHandlePage, rw},
    };
}

bool guestMemoryBenchBuild(GuestMemory& memory, const std::vector<GuestMemoryBenchRegion>& layout, bool closed,
                   std::string* err) {
    if (!memory.reserve(err)) return false;
    for (const GuestMemoryBenchRegion& r : layout)
        if (!memory.mapRange(r.addr, r.size, r.prot, err)) return false;
    if (!memory.commit(err)) return false;
    if (closed) {
        // A guard page under each of three mappings, as a guest's own stack
        // allocator leaves them, the third some way up the arena.
        const uint32_t hp = static_cast<uint32_t>(memory.hostPageSize());
        for (uint32_t at : {0x00100000u, 0x00180000u, 0x04000000u}) {
            if (!memory.closePages(kMmapArenaBase + at, hp)) {
                *err = "closePages refused";
                return false;
            }
        }
    }
    return true;
}

struct GuestMemoryBenchTimes {
    std::vector<double> ns;
    void add(double v) { ns.push_back(v); }
    double best() const { return *std::min_element(ns.begin(), ns.end()); }
    double median() const {
        std::vector<double> s = ns;
        std::sort(s.begin(), s.end());
        return s[s.size() / 2];
    }
};

// Times `body`, which answers with the sum of what it was told: the sum goes
// into `sum`, so that the calls are not something a compiler may leave out and
// so that what was answered can be seen to be what it was.
template <typename F>
double guestMemoryBenchTime(uint64_t calls, uint64_t* sum, F&& body) {
    const auto t0 = std::chrono::steady_clock::now();
    const uint64_t got = body();
    const auto t1 = std::chrono::steady_clock::now();
    *sum += got;
    return std::chrono::duration<double, std::nano>(t1 - t0).count() / static_cast<double>(calls);
}

std::vector<uint32_t> guestMemoryBenchAddresses(const std::vector<GuestMemoryBenchRegion>& layout) {
    std::vector<uint32_t> out;
    uint64_t s = 0x9E3779B97F4A7C15ull;
    auto next = [&] {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        return s;
    };
    for (int i = 0; i < 4096; ++i) {
        if ((i & 7) == 7) {
            out.push_back(static_cast<uint32_t>(next()));
            continue;
        }
        // The mmap arena twice as often as the rest, and near its start, where
        // the closed pages are.
        const uint64_t pick = next() % (layout.size() + 2);
        if (pick >= layout.size()) {
            out.push_back(kMmapArenaBase + static_cast<uint32_t>(next() % 0x00200000u));
            continue;
        }
        const GuestMemoryBenchRegion& r = layout[pick];
        out.push_back(r.addr + static_cast<uint32_t>(next() % r.size));
    }
    return out;
}

// The windows and what was measured on them.
struct GuestMemoryBenchSide {
    GuestMemory window[2];  // nothing closed; three pages closed
    GuestMemoryBenchTimes asked[2][4];
    GuestMemoryBenchTimes map, commit;
    uint64_t sum = 0;
};

const char* const kGuestMemoryBenchQuestions[4] = {"isMapped", "regionEnd", "readable(a,4)", "isWritable"};
const char* const kGuestMemoryBenchStates[2] = {"open", "closed"};

// m32run --guest-memory-bench [RUNS [ROUNDS]]
int guestMemoryBenchMain(int argc, char** argv) {
    const int runs = argc >= 3 ? std::max(1, atoi(argv[2])) : 9;
    const uint64_t rounds = argc >= 4 ? std::max<uint64_t>(1, strtoull(argv[3], nullptr, 0)) : 256;
    const std::vector<GuestMemoryBenchRegion> layout = guestMemoryBenchLayout();
    const std::vector<uint32_t> addrs = guestMemoryBenchAddresses(layout);
    const uint64_t calls = rounds * addrs.size();
    GuestMemoryBenchSide s;
    std::string err;
    for (int closed = 0; closed < 2; ++closed) {
        if (!guestMemoryBenchBuild(s.window[closed], layout, closed != 0, &err)) {
            fprintf(stderr, "error: %s\n", err.c_str());
            return 1;
        }
    }
    for (int run = 0; run < runs; ++run) {
        for (int closed = 0; closed < 2; ++closed) {
            const GuestMemory& memory = s.window[closed];
            s.asked[closed][0].add(guestMemoryBenchTime(calls, &s.sum, [&] {
                uint64_t sum = 0;
                for (uint64_t r = 0; r < rounds; ++r)
                    for (uint32_t a : addrs) sum += memory.isMapped(a);
                return sum;
            }));
            s.asked[closed][1].add(guestMemoryBenchTime(calls, &s.sum, [&] {
                uint64_t sum = 0;
                for (uint64_t r = 0; r < rounds; ++r)
                    for (uint32_t a : addrs) sum += memory.regionEnd(a);
                return sum;
            }));
            s.asked[closed][2].add(guestMemoryBenchTime(calls, &s.sum, [&] {
                uint64_t sum = 0;
                for (uint64_t r = 0; r < rounds; ++r)
                    for (uint32_t a : addrs) sum += memory.readable(a, 4);
                return sum;
            }));
            s.asked[closed][3].add(guestMemoryBenchTime(calls, &s.sum, [&] {
                uint64_t sum = 0;
                for (uint64_t r = 0; r < rounds; ++r)
                    for (uint32_t a : addrs) sum += memory.isWritable(a);
                return sum;
            }));
        }
        // The changes of state, on a window of their own: all of a session's
        // regions mapped, and then the one commit that follows them.
        GuestMemory memory;
        if (!memory.reserve(&err)) {
            fprintf(stderr, "error: %s\n", err.c_str());
            return 1;
        }
        bool ok = true;
        uint64_t unused = 0;
        s.map.add(guestMemoryBenchTime(1000, &unused, [&] {
            for (const GuestMemoryBenchRegion& r : layout)
                ok = memory.mapRange(r.addr, r.size, r.prot, &err) && ok;
            return uint64_t(ok);
        }));
        s.commit.add(guestMemoryBenchTime(1000, &unused, [&] { return uint64_t(ok = memory.commit(&err) && ok); }));
        if (!ok) {
            fprintf(stderr, "error: %s\n", err.c_str());
            return 1;
        }
    }
    char map_name[32];
    snprintf(map_name, sizeof map_name, "mapRange x %zu", layout.size());
    auto line = [](const char* what, const char* state, const GuestMemoryBenchTimes& t, const char* unit) {
        printf("  %-14s %-7s best %9.2f %s   median %9.2f %s\n", what, state, t.best(), unit,
               t.median(), unit);
    };
    printf("window: %zu regions, %zu addresses x %llu, %d runs\n", layout.size(), addrs.size(),
           static_cast<unsigned long long>(rounds), runs);
    for (int closed = 0; closed < 2; ++closed)
        for (int q = 0; q < 4; ++q)
            line(kGuestMemoryBenchQuestions[q], kGuestMemoryBenchStates[closed], s.asked[closed][q], "ns");
    line(map_name, "", s.map, "us");
    line("commit", "", s.commit, "us");
    printf("answers summed: %llu\n", static_cast<unsigned long long>(s.sum));
    return 0;
}

}  // namespace
}  // namespace ios32
