#include "ios32/guest_memory.h"
#include "ios32/recompiler_runtime.h"
#include "ios32/cpu.h"

#include <mach/mach.h>
#include <mach/vm_statistics.h>
#include <sys/mman.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdlib>
#include <cstdio>
#include <map>
#include <mutex>

namespace ios32 {

// The window, named. On Darwin an anonymous mapping's fd is the tag its owner
// is known by, and without one these four gibibytes were part of an
// "untagged" figure that nothing could take apart -- see addressOwners in
// guest_runtime.mm, which prints the address space by owner.
static const int kGuestWindowTag = VM_MAKE_TAG(VM_MEMORY_APPLICATION_SPECIFIC_1);

namespace detail {

bool g_guest_memory_trace = false;
bool g_null_page_faults = true;
void (*g_switch_thrown)() = nullptr;
uint32_t g_mwatch_lo = 0, g_mwatch_hi = 0;

uint64_t g_mwatch_budget = 0;
uint32_t g_watch_pc = 0;

namespace {
thread_local StoreLog* g_store_log = nullptr;
// The log's own note of one store; true when there is a log to take it.
bool logStore(uint32_t addr, uint32_t size, uint64_t value) {
    StoreLog* log = g_store_log;
    if (!log) return false;
    if (log->stores < StoreLog::kStores) log->store[log->stores] = {addr, size, value};
    ++log->stores;
    return true;
}
// IOS32_MWATCH_UNDER=lo:hi, two addresses in hexadecimal: only the stores made
// there, or by what was called from there. The rest cost no budget. Read once.
bool isOfTheCodeAskedFor() {
    struct Range {
        unsigned lo = 0, hi = 0;
        bool given = false;
    };
    static const Range under = [] {
        Range u;
        const char* w = getenv("IOS32_MWATCH_UNDER");
        u.given = w && sscanf(w, "%x:%x", &u.lo, &u.hi) == 2;
        return u;
    }();
    return !under.given || recompilerWriterIsUnder(g_watch_pc, under.lo, under.hi);
}
}  // namespace

void reportWrite(uint32_t addr, unsigned size, uint64_t value) {
    if (logStore(addr, size, value) || !isOfTheCodeAskedFor()) return;
    if (g_mwatch_budget == 0) {
        // Budget spent: disarm rather than keep paying for the check.
        g_mwatch_lo = g_mwatch_hi = 0;
        ios32_mwatch_lo = ios32_mwatch_hi = 0;
        return;
    }
    --g_mwatch_budget;
    fprintf(stderr, "ios32: mw %08x <- %0*llx (%u bytes) from pc %#x%s\n", addr,
            static_cast<int>(size * 2), (unsigned long long)value, size, g_watch_pc,
            recompilerDescribeWriter().c_str());
}

void reportBulkWrite(uint32_t addr, uint32_t n, const char* what, uint32_t from) {
    const uint64_t end = static_cast<uint64_t>(addr) + n;
    if (!n || addr >= g_mwatch_hi || end <= g_mwatch_lo) return;
    if (logStore(addr, n, 0) || !isOfTheCodeAskedFor()) return;
    if (g_mwatch_budget == 0) {
        g_mwatch_lo = g_mwatch_hi = 0;
        ios32_mwatch_lo = ios32_mwatch_hi = 0;
        return;
    }
    --g_mwatch_budget;
    fprintf(stderr, "ios32: mw %08x..%08x <- %s (%u bytes at %#x) from lr %#x%s\n",
            std::max(addr, g_mwatch_lo),
            static_cast<uint32_t>(std::min<uint64_t>(end, g_mwatch_hi)), what, n, addr, from,
            recompilerDescribeWriter().c_str());
}

}  // namespace detail

void setMemoryWatch(uint32_t lo, uint32_t hi, uint64_t budget) {
    detail::g_mwatch_budget = budget;
    detail::g_mwatch_lo = lo;
    detail::g_mwatch_hi = hi;
    // The compiled code keeps its own copy of the bounds: its accessors are in
    // a header the generated C includes, and cannot reach into a C++ namespace.
    ios32_mwatch_lo = lo;
    ios32_mwatch_hi = hi;
    // Armed: whoever runs guest code without asking at every store is told.
    if (hi != 0 && detail::g_switch_thrown) detail::g_switch_thrown();
}

bool armMemoryWatchFromEnvironment(uint32_t* lo, uint32_t* hi, uint64_t* budget) {
    const char* w = getenv("IOS32_MWATCH");
    unsigned from = 0, to = 0, stores = 0;
    if (!w || sscanf(w, "%x:%x:%u", &from, &to, &stores) != 3) return false;
    setMemoryWatch(from, to, stores);
    *lo = from;
    *hi = to;
    *budget = stores;
    return true;
}

void setWatchPc(uint32_t pc) { detail::g_watch_pc = pc; }

void setStoreLog(StoreLog* log) {
    static uint32_t was_lo = 0, was_hi = 0;
    const bool had = detail::g_store_log != nullptr;
    detail::g_store_log = log;
    if (log && !had) {
        was_lo = detail::g_mwatch_lo;
        was_hi = detail::g_mwatch_hi;
        // Every address but the last, which no store of the interpreter's
        // that is worth logging begins at.
        detail::g_mwatch_lo = ios32_mwatch_lo = 0;
        detail::g_mwatch_hi = ios32_mwatch_hi = 0xFFFFFFFFu;
        if (detail::g_switch_thrown) detail::g_switch_thrown();
    } else if (!log && had) {
        detail::g_mwatch_lo = ios32_mwatch_lo = was_lo;
        detail::g_mwatch_hi = ios32_mwatch_hi = was_hi;
    }
}

namespace {

// IOS32_GUEST_MEMORY_SKEW=N: how far into its mapping a window starts, in
// bytes, rounded up to whole host pages; see GuestMemory::reserve. Read once
// for the process. Nought where it is not set, is not a number, or is not
// below 4 GiB -- and said once on stderr for the last two, so that a check
// that meant to move the base does not pass on one that never moved.
uint64_t windowSkew(uint64_t page) {
    static const uint64_t asked = [] {
        const char* v = getenv("IOS32_GUEST_MEMORY_SKEW");
        if (!v || !*v) return uint64_t{0};
        char* end = nullptr;
        errno = 0;
        const unsigned long long n = strtoull(v, &end, 0);
        if (errno || end == v || *end || n >= GuestMemory::kAddressSpace) {
            fprintf(stderr,
                    "ios32: IOS32_GUEST_MEMORY_SKEW=%s is not a count of bytes below 4 GiB; "
                    "the window is not moved\n",
                    v);
            return uint64_t{0};
        }
        return static_cast<uint64_t>(n);
    }();
    return (asked + page - 1) / page * page;
}

}  // namespace

void setNullPageFaults(bool on) {
    const bool was = detail::g_null_page_faults;
    detail::g_null_page_faults = on;
    if (detail::g_null_page_faults != was && detail::g_switch_thrown) detail::g_switch_thrown();
}

namespace {

int toHostProt(int p) {
    int r = 0;
    if (p & kProtRead) r |= PROT_READ;
    if (p & kProtWrite) r |= PROT_WRITE;
    // PROT_EXEC is deliberately not forwarded: guest code is never executed as
    // host instructions, and requesting it on iOS would need an entitlement we
    // do not have.
    return r;
}

}  // namespace

// ---- IOS32_GUEST_MEMORY_TRACE
//
// IOS32_GUEST_MEMORY_TRACE=<file>: what was done to every window of the process, in the
// order it was done, and a sample of what the windows answered -- enough to do
// the same again to another window and ask it the same. `m32run --guest-memory-diff`
// is what reads it. The file begins
//
//   ios32-guest-memory-trace 1 page <host page size>
//
// and every line after it begins with the window it is about, w1 for the
// first one reserved. A change of state is its name, its arguments and
// whether it succeeded, numbers in hexadecimal:
//
//   w1 reserve 1                       w1 close <addr> <size> <ok>
//   w1 map <addr> <size> <prot> <ok>   w1 open <addr> <size> <ok>
//   w1 commit <ok>                     w1 share <at> <from> <size> <ok>
//   w1 unlisted <addr> <size> <ok>     w1 fresh <addr> <size> <ok>
//   w1 reset <keep_addr> <keep_size> 1
//   w1 release 1
//
// and an answer is the number of changes the window had been through when it
// was given, in decimal, the question, and the answer:
//
//   w1 ? <changes> m <addr> <0|1>          isMapped
//   w1 ? <changes> w <addr> <0|1>          isWritable
//   w1 ? <changes> e <addr> <end>          regionEnd
//   w1 ? <changes> r <offset> <n> <0|1>    readable
//
// The count is what places an answer: the questions are asked from any thread
// with no lock, so a line can reach the file after the line of a change that
// came later. An answer given while a change was being made is left out,
// since which side of the change it saw is not known. Every question in the
// first 256 after a change is written and one in 1024 after that;
// IOS32_GUEST_MEMORY_TRACE_SAMPLE=N makes that one in N, 1 every question and 0 none.
namespace {

struct GuestMemoryTrace {
    FILE* file = nullptr;
    std::mutex mu;
    uint64_t every = 1024;
    uint32_t windows = 0;
};

constexpr uint64_t kTraceFirst = 256;

GuestMemoryTrace& guestMemoryTrace() {
    static GuestMemoryTrace trace;
    return trace;
}

// Set while this thread is inside a traced call, whose body is the same
// function entered again: the second entry is the one that does the work.
thread_local bool t_tracing = false;

inline bool tracing() { return __builtin_expect(detail::g_guest_memory_trace, 0) && !t_tracing; }

// Read once, by the first window the process reserves.
void openGuestMemoryTrace() {
    static std::once_flag once;
    std::call_once(once, [] {
        const char* path = getenv("IOS32_GUEST_MEMORY_TRACE");
        if (!path || !*path) return;
        GuestMemoryTrace& trace = guestMemoryTrace();
        trace.file = fopen(path, "we");
        if (!trace.file) {
            fprintf(stderr, "ios32: IOS32_GUEST_MEMORY_TRACE: %s: %s\n", path, strerror(errno));
            return;
        }
        if (const char* n = getenv("IOS32_GUEST_MEMORY_TRACE_SAMPLE"); n && *n)
            trace.every = strtoull(n, nullptr, 0);
        fprintf(trace.file, "ios32-guest-memory-trace 1 page %x\n", static_cast<unsigned>(::getpagesize()));
        fflush(trace.file);
        detail::g_guest_memory_trace = true;
    });
}

}  // namespace

template <typename F>
bool GuestMemory::traceChange(const char* what, std::initializer_list<uint64_t> args, F&& change) {
    GuestMemoryTrace& trace = guestMemoryTrace();
    t_tracing = true;
    trace_changes_.fetch_add(1, std::memory_order_seq_cst);
    const bool ok = change();
    {
        std::lock_guard<std::mutex> lk(trace.mu);
        fprintf(trace.file, "w%u %s", trace_id_, what);
        for (uint64_t a : args) fprintf(trace.file, " %llx", static_cast<unsigned long long>(a));
        fprintf(trace.file, " %d\n", ok ? 1 : 0);
        // A change is rare, and the line of the one a process died in is the
        // line that is wanted.
        fflush(trace.file);
    }
    trace_asked_.store(0, std::memory_order_relaxed);
    trace_changes_.fetch_add(1, std::memory_order_seq_cst);
    t_tracing = false;
    return ok;
}

uint64_t GuestMemory::traceAsked(char what, uint64_t addr, uint64_t n) const {
    GuestMemoryTrace& trace = guestMemoryTrace();
    t_tracing = true;
    const uint64_t before = trace_changes_.load(std::memory_order_seq_cst);
    uint64_t answer = 0;
    const uint32_t a = static_cast<uint32_t>(addr);
    switch (what) {
        case 'm': answer = isMapped(a); break;
        case 'w': answer = isWritable(a); break;
        case 'e': answer = regionEnd(a); break;
        default: answer = readable(addr, static_cast<size_t>(n)); break;
    }
    const uint64_t after = trace_changes_.load(std::memory_order_seq_cst);
    t_tracing = false;
    const uint64_t asked = trace_asked_.fetch_add(1, std::memory_order_relaxed);
    if (before != after || (before & 1) || !trace.every) return answer;
    if (asked >= kTraceFirst && asked % trace.every) return answer;
    std::lock_guard<std::mutex> lk(trace.mu);
    fprintf(trace.file, "w%u ? %llu %c %llx", trace_id_, static_cast<unsigned long long>(before / 2),
            what, static_cast<unsigned long long>(addr));
    if (what == 'r') fprintf(trace.file, " %llx", static_cast<unsigned long long>(n));
    fprintf(trace.file, " %llx\n", static_cast<unsigned long long>(answer));
    return answer;
}

// What mapRange is answered, by the numbers
// rust/crates/ios32-core/src/guest_memory.rs holds its enum to on its side.
static_assert(IOS32_GUEST_MEMORY_MAPPED == 0 && IOS32_GUEST_MEMORY_NOT_RESERVED == 1 && IOS32_GUEST_MEMORY_ESCAPES == 2 &&
              IOS32_GUEST_MEMORY_NOTHING == 3,
              "Ios32GuestMemoryMapped has these numbers");

// ---- the window
//
// What follows is GuestMemory: every call of the system is here, and each
// function asks the ledger of its window -- Rust's, through the functions of
// ios32/rust/guest_memory.h, with book_mu_ held where the book is passed -- for what
// to do or what to answer.

GuestMemory::~GuestMemory() {
    release();
}

void GuestMemory::reset(uint32_t keep_addr, uint32_t keep_size) {
    if (!win_.base) return;
    if (tracing()) {
        traceChange("reset", {keep_addr, keep_size}, [&] { return reset(keep_addr, keep_size), true; });
        return;
    }
    // A harness that turned the null page's fault off for its own comparison
    // has it on again for the next session; see setNullPageFaults.
    setNullPageFaults(true);
    // MAP_FIXED rather than unmap-then-map: the address has to stay ours across
    // the gap, and anything still holding a pointer into it has to keep landing
    // on memory that is mapped. In two passes when a range is kept, so that the
    // one thing the next session must not disturb is never named to mmap.
    // Nothing is readable from here until the ledger is told the blanking is
    // done, below.
    ios32_guest_memory_reset_begin(&win_);
    uint64_t lo = keep_size ? keep_addr : kAddressSpace;
    uint64_t hi = keep_size ? static_cast<uint64_t>(keep_addr) + keep_size
                            : kAddressSpace;
    auto blank = [&](uint64_t addr, uint64_t size) {
        if (size == 0) return true;
        void* p = mmap(win_.base + addr, static_cast<size_t>(size), PROT_NONE,
                       MAP_PRIVATE | MAP_ANON | MAP_FIXED | MAP_NORESERVE,
                       kGuestWindowTag, 0);
        return p != MAP_FAILED;
    };
    if (!blank(0, lo)) return;  // the old mapping is still there and usable
    blank(hi, kAddressSpace - hi);
    std::lock_guard<std::mutex> lk(book_mu_);
    ios32_guest_memory_reset_end(book_, &win_, keep_addr, keep_size);
}

void GuestMemory::release() {
    if (!win_.base) return;
    if (tracing()) {
        traceChange("release", {}, [&] { return release(), true; });
        return;
    }
    ios32_guest_memory_reset_begin(&win_);
    munmap(win_.base - skew_, kAddressSpace + skew_);
    win_.base = nullptr;
    skew_ = 0;
    std::lock_guard<std::mutex> lk(book_mu_);
    ios32_guest_memory_book_free(book_, &win_);
    book_ = nullptr;
}

bool GuestMemory::reserve(std::string* err) {
    openGuestMemoryTrace();
    if (tracing()) {
        if (!trace_id_) {
            std::lock_guard<std::mutex> lk(guestMemoryTrace().mu);
            trace_id_ = ++guestMemoryTrace().windows;
        }
        return traceChange("reserve", {}, [&] { return reserve(err); });
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winvalid-offsetof"
    static_assert(__builtin_offsetof(GuestMemory, win_) == 0 &&
                      __builtin_offsetof(Ios32GuestWindow, base) == 0,
                  "the base is the first word of a GuestMemory");
#pragma clang diagnostic pop
    win_.page_size = static_cast<uint64_t>(::getpagesize());
    // The pages in front of the base, when the environment asks for some, are
    // reserved with the window and given up with it, and nothing maps them:
    // see reserve() in the header.
    const uint64_t skew = windowSkew(win_.page_size);
    void* p = mmap(nullptr, kAddressSpace + skew, PROT_NONE,
                   MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, kGuestWindowTag, 0);
    if (p == MAP_FAILED) {
        if (err) *err = std::string("mmap 4GiB reservation failed: ") + strerror(errno);
        return false;
    }
    skew_ = skew;
    win_.base = static_cast<uint8_t*>(p) + skew;
    // The window's ledger: made here, once, and kept until the space has been
    // given up. A window the library will make no book for is no window: there
    // is nothing else to keep its regions.
    if (!book_) {
        std::lock_guard<std::mutex> lk(book_mu_);
        book_ = ios32_guest_memory_book_new(&win_);
        if (!book_) {
            munmap(p, kAddressSpace + skew);
            win_.base = nullptr;
            skew_ = 0;
            if (err) *err = "the guest window's ledger could not be made";
            return false;
        }
    }
    return true;
}

bool GuestMemory::mapRange(uint32_t addr, uint32_t size, int prot, std::string* err) {
    if (tracing())
        return traceChange("map", {addr, size, static_cast<uint32_t>(prot)},
                           [&] { return mapRange(addr, size, prot, err); });
    uint64_t first = 0, last = 0;
    uint32_t listed;
    {
        // A window with no space has no book, and is answered NOT_RESERVED.
        std::lock_guard<std::mutex> lk(book_mu_);
        listed = ios32_guest_memory_map_range(book_, &win_, addr, size, prot, &first, &last);
    }
    switch (listed) {
        case IOS32_GUEST_MEMORY_NOT_RESERVED:
            if (err) *err = "guest space not reserved";
            return false;
        case IOS32_GUEST_MEMORY_NOTHING:
            return true;
        case IOS32_GUEST_MEMORY_ESCAPES:
            if (err) *err = "range escapes the 32-bit address space";
            return false;
        default:
            break;
    }

    // Open the pages read-write now so the loader can write segment payloads
    // and apply binds. commit() tightens them to the real protections after.
    void* p = win_.base + first * win_.page_size;
    size_t len = static_cast<size_t>((last - first) * win_.page_size);
    if (mprotect(p, len, PROT_READ | PROT_WRITE) != 0) {
        if (err) *err = std::string("mprotect(rw) failed: ") + strerror(errno);
        return false;
    }
    return true;
}

bool GuestMemory::commit(std::string* err) {
    if (tracing()) return traceChange("commit", {}, [&] { return commit(err); });
    if (!win_.base) {
        if (err) *err = "guest space not reserved";
        return false;
    }

    // The protections of every page a region touches, in runs. The ledger is
    // held for the whole of this.
    std::lock_guard<std::mutex> book(book_mu_);
    std::vector<Ios32GuestMemoryRun> runs;
    runs.resize(ios32_guest_memory_commit_runs(book_, &win_, nullptr, 0));
    ios32_guest_memory_commit_runs(book_, &win_, runs.data(), runs.size());
    const uint64_t page_size = win_.page_size;
    for (const Ios32GuestMemoryRun& run : runs) {
        void* p = win_.base + run.first * page_size;
        size_t len = static_cast<size_t>((run.end - run.first) * page_size);
        if (mprotect(p, len, toHostProt(run.prot)) != 0) {
            if (err) {
                *err = "mprotect(" + std::to_string(run.first * page_size) + ", " +
                       std::to_string(len) + ") failed: " + strerror(errno);
            }
            return false;
        }
    }
    // And what the guest has closed stays closed: the loop above has just put
    // those pages back to what their region asked for, which is not what the
    // guest asked for since. See closePages.
    runs.clear();
    runs.resize(ios32_guest_memory_closed_runs(book_, &win_, nullptr, 0));
    ios32_guest_memory_closed_runs(book_, &win_, runs.data(), runs.size());
    for (const Ios32GuestMemoryRun& run : runs) {
        if (mprotect(win_.base + run.first * page_size,
                     static_cast<size_t>((run.end - run.first) * page_size), PROT_NONE) != 0) {
            if (err) *err = std::string("mprotect(none) failed: ") + strerror(errno);
            return false;
        }
    }
    return true;
}

bool GuestMemory::closePages(uint32_t addr, uint32_t size) {
    if (tracing()) return traceChange("close", {addr, size}, [&] { return closePages(addr, size); });
    if (!win_.base || size == 0) return false;
    const uint64_t hp = win_.page_size;
    if ((addr % hp) || (size % hp) || static_cast<uint64_t>(addr) + size > kAddressSpace)
        return false;
    std::lock_guard<std::mutex> lk(book_mu_);
    if (!ios32_guest_memory_closed_prepare(book_, &win_)) return false;
    if (mprotect(win_.base + addr, size, PROT_NONE) != 0) return false;
    ios32_guest_memory_closed_set(book_, &win_, addr, size);
    return true;
}

bool GuestMemory::openPages(uint32_t addr, uint32_t size) {
    if (tracing()) return traceChange("open", {addr, size}, [&] { return openPages(addr, size); });
    if (!win_.base || size == 0) return false;
    const uint64_t hp = win_.page_size;
    if ((addr % hp) || (size % hp) || static_cast<uint64_t>(addr) + size > kAddressSpace)
        return false;
    std::lock_guard<std::mutex> lk(book_mu_);
    if (mprotect(win_.base + addr, size, PROT_READ | PROT_WRITE) != 0) return false;
    ios32_guest_memory_closed_clear(book_, &win_, addr, size);
    return true;
}

size_t GuestMemory::closedPages() const {
    return ios32_guest_memory_closed_pages(&win_);
}

bool GuestMemory::isClosed(uint32_t addr) const {
    return ios32_guest_memory_is_closed(&win_, addr);
}

bool GuestMemory::openUnlisted(uint32_t addr, uint32_t size, std::string* err) {
    if (tracing())
        return traceChange("unlisted", {addr, size}, [&] { return openUnlisted(addr, size, err); });
    if (!win_.base) {
        if (err) *err = "guest space not reserved";
        return false;
    }
    uint64_t end = static_cast<uint64_t>(addr) + size;
    if (size == 0 || end > kAddressSpace) {
        if (err) *err = "range escapes the 32-bit address space";
        return false;
    }
    // Not told to the ledger: commit() would otherwise tighten these pages
    // back to whatever a listed region on the same page asked for, and every
    // bounds check on a guest pointer would start accepting a token.
    const uint64_t page_size = win_.page_size;
    uint64_t first = addr / page_size;
    uint64_t last = (end + page_size - 1) / page_size;
    void* p = win_.base + first * page_size;
    size_t len = static_cast<size_t>((last - first) * page_size);
    if (mprotect(p, len, PROT_READ | PROT_WRITE) != 0) {
        if (err) *err = std::string("mprotect(rw) failed: ") + strerror(errno);
        return false;
    }
    return true;
}

bool GuestMemory::sharePages(uint32_t at, uint32_t from, uint32_t size) {
    if (tracing())
        return traceChange("share", {at, from, size}, [&] { return sharePages(at, from, size); });
    if (!win_.base || size == 0 || at == from) return false;
    const uint64_t hp = win_.page_size;
    if ((at % hp) || (from % hp) || (size % hp)) return false;
    if (static_cast<uint64_t>(from) + size > kAddressSpace) return false;
    return shareHostPages(at, win_.base + from, size);
}

// Not traced for itself: what is replayed is the window's own, and the pages
// would not be there.
bool GuestMemory::shareHostPages(uint32_t at, const void* from, uint32_t size) {
    if (!win_.base || size == 0) return false;
    const uint64_t hp = win_.page_size;
    if ((at % hp) || (reinterpret_cast<uintptr_t>(from) % hp) || (size % hp) ||
        static_cast<uint64_t>(at) + size > kAddressSpace)
        return false;
    vm_address_t target = reinterpret_cast<vm_address_t>(win_.base + at);
    vm_prot_t cur = 0, max = 0;
    const kern_return_t kr =
        vm_remap(mach_task_self(), &target, size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                 mach_task_self(), reinterpret_cast<vm_address_t>(from),
                 /*copy=*/FALSE, &cur, &max, VM_INHERIT_NONE);
    return kr == KERN_SUCCESS && target == reinterpret_cast<vm_address_t>(win_.base + at);
}

// Not traced either: a replay has no such file.
bool GuestMemory::filePages(uint32_t at, int fd, uint64_t offset, uint32_t size, bool write) {
    const uint64_t hp = win_.page_size;
    if (!win_.base || size == 0 || (at % hp) || (offset % hp) || (size % hp) ||
        static_cast<uint64_t>(at) + size > kAddressSpace) {
        errno = EINVAL;
        return false;
    }
    void* p = mmap(win_.base + at, size, write ? PROT_READ | PROT_WRITE : PROT_READ,
                   MAP_SHARED | MAP_FIXED, fd, static_cast<off_t>(offset));
    return p != MAP_FAILED;
}

bool GuestMemory::freshPages(uint32_t addr, uint32_t size) {
    if (tracing()) return traceChange("fresh", {addr, size}, [&] { return freshPages(addr, size); });
    if (!win_.base || size == 0) return false;
    const uint64_t hp = win_.page_size;
    if ((addr % hp) || (size % hp) || static_cast<uint64_t>(addr) + size > kAddressSpace)
        return false;
    void* p = mmap(win_.base + addr, size, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANON | MAP_FIXED, kGuestWindowTag, 0);
    return p != MAP_FAILED;
}

// The four questions. Each is the ledger's to answer, of the window alone,
// and its answer is the call's own: nothing is done after it, so that the
// compiler leaves by a jump and the question costs what it cost when it was
// answered here.

bool GuestMemory::isMapped(uint32_t addr) const {
    if (tracing()) return traceAsked('m', addr, 0) != 0;
    return ios32_guest_memory_is_mapped(&win_, addr);
}

bool GuestMemory::isWritable(uint32_t addr) const {
    if (tracing()) return traceAsked('w', addr, 0) != 0;
    return ios32_guest_memory_is_writable(&win_, addr);
}

uint32_t GuestMemory::regionEnd(uint32_t addr) const {
    if (tracing()) return static_cast<uint32_t>(traceAsked('e', addr, 0));
    return ios32_guest_memory_region_end(&win_, addr);
}

bool GuestMemory::readable(uint64_t offset, size_t n) const {
    if (tracing()) return traceAsked('r', offset, n) != 0;
    return ios32_guest_memory_readable(&win_, offset, n);
}

size_t GuestMemory::committedBytes() const {
    std::lock_guard<std::mutex> lk(book_mu_);
    return static_cast<size_t>(ios32_guest_memory_committed_bytes(book_, &win_));
}

std::vector<GuestMemory::Region> GuestMemory::regions() const {
    std::lock_guard<std::mutex> lk(book_mu_);
    std::vector<Region> out(ios32_guest_memory_regions(book_, nullptr, 0));
    ios32_guest_memory_regions(book_, out.data(), out.size());
    return out;
}

}  // namespace ios32
