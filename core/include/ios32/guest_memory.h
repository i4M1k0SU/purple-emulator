// The guest's 32-bit address space, reserved as one contiguous host window.
//
// Reserving the full 4 GiB up front means every representable guest address
// maps to a valid host address, so guest->host translation is a single add with
// no bounds check, and touching an unmapped guest page faults naturally instead
// of silently reading host memory.
#pragma once

#include <atomic>
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <mutex>
#include <string>
#include <vector>

#include "ios32/rust/guest_memory.h"

namespace ios32 {

enum GuestProt : int {
    kProtNone = 0,
    kProtRead = 1,
    kProtWrite = 2,
    kProtExec = 4,
};

// A watch over guest writes. Every write that lands in [lo, hi) is logged with
// the guest pc that made it, the size and the value. This is the counterpart to
// setInstructionWatch(): that one answers "what did this code do to the
// registers", this one answers "who wrote that". Set lo == hi to disarm.
//
// The check is two comparisons against globals on a branch the predictor gets
// right, so leaving the facility compiled in costs nothing measurable when it
// is off.
void setMemoryWatch(uint32_t lo, uint32_t hi, uint64_t budget);
// IOS32_MWATCH=lo:hi:budget -- two addresses in hexadecimal and a count of
// stores -- armed as setMemoryWatch arms a watch. The launcher asks as a
// session starts and m32run once it has loaded an image, both here, so that
// the variable is read one way. False, with nothing armed, where it is not
// set or is not that; otherwise `lo`, `hi` and `budget` are what was armed.
bool armMemoryWatchFromEnvironment(uint32_t* lo, uint32_t* hi, uint64_t* budget);
// Where the interpreter currently is, for the watch to attribute writes to.
// Bridge code leaves it at whatever instruction called in, which is the right
// answer: the bridge is acting on the guest's behalf.
void setWatchPc(uint32_t pc);
// m32run --interpreter-diff: where the stores of one instruction went. While a
// thread has one set, every store the watch would report is written down in
// it instead -- address, width and the value the report would have printed,
// the first kStores of them, and how many there were -- and nothing is
// printed and no budget spent.
struct StoreLog {
    static constexpr uint32_t kStores = 40;
    uint32_t stores = 0;
    struct {
        uint32_t addr, size;
        uint64_t value;
    } store[kStores];
};
// Sets the calling thread's store log and puts the memory watch over the whole
// space so that every store comes to it; null takes it away and puts the watch
// back as it was. For a harness that runs one instruction at a time on one
// thread: the watch is the process's. See StoreLog.
void setStoreLog(StoreLog* log);
// Whether a guest load from the null page faults, as it does on a device,
// rather than reading the poison the loader puts in what the host maps of the
// page. On for every guest, from the start and at every reset: an iPhone 5
// faults at the load whatever handler the guest has, and the host's page size
// is no business of the guest's. Off only where a harness asks -- one that
// steps a record by itself or holds the engines to what they read there.
void setNullPageFaults(bool on);
namespace detail {
// Whether IOS32_GUEST_MEMORY_TRACE named a file that could be opened: every change of a
// window's state is then written to it, and a sample of the questions the
// window answered. Set once, by the first reserve() of the process, and one
// load on a branch the predictor gets right while it is off. See traceChange
// in guest_memory.cpp for the lines.
extern bool g_guest_memory_trace;
extern bool g_null_page_faults;
// Called when one of the process's two switches has been thrown -- a memory
// watch armed (setMemoryWatch, setStoreLog) or the null page's fault asked for
// or no longer (setNullPageFaults) -- after the switch is as it is to be.
// Null, and nothing is called, until somebody has something to do about it:
// a build with compiled blocks that go to each other without asking, which
// have to be made to come back and ask (core/src/interpreter/run.cpp).
extern void (*g_switch_thrown)();
extern uint32_t g_mwatch_lo, g_mwatch_hi, g_watch_pc;
extern uint64_t g_mwatch_budget;
void reportWrite(uint32_t addr, unsigned size, uint64_t value);
// A bulk write the bridge made through a host pointer -- memcpy, memset and
// their kin -- which the per-store check never sees. `from` is the guest's
// return address.
void reportBulkWrite(uint32_t addr, uint32_t n, const char* what, uint32_t from);
}  // namespace detail

class GuestMemory {
public:
    static constexpr uint64_t kAddressSpace = 1ull << 32;

    GuestMemory() = default;
    ~GuestMemory();
    GuestMemory(const GuestMemory&) = delete;
    GuestMemory& operator=(const GuestMemory&) = delete;

    // Reserves the whole 32-bit space as PROT_NONE. Cheap: no pages committed.
    //
    // IOS32_GUEST_MEMORY_SKEW=N in the environment -- a count of bytes, in
    // decimal or with 0x in hexadecimal, below 4 GiB -- maps N more, rounded
    // up to whole host pages, and starts the window that far into the
    // mapping, so that its base is not on a 4 GiB boundary where the host's
    // mmap would have put it on one. For the checks: a host pointer into the
    // window that is cut to 32 bits instead of being made the guest's word
    // (see holds()) comes back as that word on such a base, and wrong on any
    // other.
    bool reserve(std::string* err);

    // Empties the space without giving it up: every committed page goes back to
    // the system, and what is left is the same reservation at the same address,
    // as untouched as it was after reserve().
    //
    // This exists because handing the space back between sessions cannot be
    // made safe. A session's objects outlive it -- the launcher goes on taking
    // the guest's views apart for turns afterwards, and the guest leaves
    // callbacks behind that arrive later still -- and every one of those
    // objects has its header in guest memory. Reading one after the space is
    // gone faults, into a handler with no guest left to hand the fault to, and
    // the process spins at a hundred per cent with the screen frozen. There is
    // no point in the teardown that is provably after the last such touch.
    //
    // Keeping the reservation removes the question: a stale pointer lands on
    // mapped memory and reads a stale byte instead of taking the process down.
    // What iOS objects to is a *second* 4 GiB alongside the first, and one that
    // is reused is never two.
    //
    // A stale byte is not enough for everything, though, which is what the kept
    // range is for: [keep_addr, keep_addr + keep_size) is left exactly as it
    // was, pages and contents both. Objects the last session built are still
    // objects afterwards, because the process-wide tables that hold them by
    // weak reference read their class out of that memory and cannot be told
    // otherwise.
    void reset(uint32_t keep_addr = 0, uint32_t keep_size = 0);

    // Gives the space up entirely; only for tearing down the process.
    void release();

    uint8_t* base() const { return win_.base; }
    uint8_t* host(uint32_t addr) const { return win_.base + addr; }

    // The way back from host(): whether `p` is an address in the window --
    // a word of the guest's, widened -- and the word, which is how far it is
    // from the base. Never the address's low 32 bits: the base is wherever
    // the host's mmap put it, and nothing says those bits of it are zero. A
    // Mac's 4 GiB reservation has always happened to start on a 4 GiB
    // boundary, so a pointer cut to its low half came back as the guest's own
    // word there; a simulator on another kernel put the window at
    // 0x346928000, and every such pointer came back 0x46928000 too far on.
    // IOS32_GUEST_MEMORY_SKEW puts the base off the boundary on a Mac as
    // well, for the checks; see reserve(). False for everything while no
    // space is reserved.
    bool holds(const void* p) const {
        const uintptr_t at = reinterpret_cast<uintptr_t>(p);
        const uintptr_t from = reinterpret_cast<uintptr_t>(win_.base);
        return win_.base && at >= from && at - from < kAddressSpace;
    }
    // Only for an address holds() said yes to.
    uint32_t guestAddressOf(const void* p) const {
        return static_cast<uint32_t>(static_cast<const uint8_t*>(p) - win_.base);
    }
    // How far reserve() moved the base off the start of what it mapped:
    // IOS32_GUEST_MEMORY_SKEW's bytes, rounded up to whole host pages, or
    // nought.
    uint64_t skew() const { return skew_; }

    // Commits [addr, addr+size) with `prot`. Ranges are rounded outward to page
    // granularity and overlapping protections are unioned, because guest
    // segments are 4 KiB-aligned while arm64 hosts use 16 KiB pages.
    bool mapRange(uint32_t addr, uint32_t size, int prot, std::string* err);

    // Applies the accumulated page protections. Idempotent: mapRange leaves new
    // pages read-write so the loader can populate them, and commit tightens
    // every page to its final protection.
    bool commit(std::string* err);

    // Opens [addr, addr+size) read-write without listing it as a region, so
    // the guest can load from it and nothing on this side takes it for guest
    // memory: isMapped, isWritable and regionEnd go on answering as if it were
    // not there. For words the bridge writes into a range that is otherwise a
    // set of tokens -- see the isa word in ObjCBridge::handleFor. Pages cost
    // nothing until something writes one; reset() closes them again.
    bool openUnlisted(uint32_t addr, uint32_t size, std::string* err);

    // The host's page, which is what two guest ranges can share in: 16 KiB on
    // an Apple arm64 host where the guest is told 4 KiB.
    size_t hostPageSize() const { return static_cast<size_t>(win_.page_size); }
    // Makes [at, at+size) a second view of the pages at [from, from+size), so
    // a write through either is seen through the other -- vm_remap with copy
    // FALSE, which a ring buffer uses to make its end run on into its start.
    // Both ranges and the size must be whole host pages; false otherwise, or
    // when the host refuses.
    bool sharePages(uint32_t at, uint32_t from, uint32_t size);
    // The same of pages of the host's, outside the window. `from` starts one.
    bool shareHostPages(uint32_t at, const void* from, uint32_t size);
    // The pages of an open file, from `offset` on, in place of [at, at+size):
    // what is written here is in the file, and what anything else writes in
    // the file is here. Whole host pages, of the window and of the file; false
    // with errno otherwise, or when the host will not map it. freshPages ends
    // it.
    bool filePages(uint32_t at, int fd, uint64_t offset, uint32_t size, bool write);
    // Gives [addr, addr+size) fresh pages of its own, zeroed and read-write,
    // which is what ends a sharing made above. Whole host pages.
    bool freshPages(uint32_t addr, uint32_t size);

    // Closes [addr, addr+size) to every access, and opens it again: the host
    // protection behind a PROT_NONE mapping the guest means to fault on. See
    // GuestMappings::enforce for who asks and when. Whole host pages, and the
    // pages stay listed as the region they belong to -- what changes is what a
    // touch does, and a touch from guest code is the fault the interpreter
    // already turns into StopReason::MemoryFault. Remembered, because commit()
    // puts every page back to its region's protection and has to put these
    // back to none after it; forgotten by reset(). Opened pages are read-write,
    // which is what the bridge's arenas are.
    //
    // And answered for: while a page is closed, isMapped, isWritable,
    // regionEnd and readable all say it is not there, and a span that runs
    // into one ends at it. Bridge code runs with the guest fault handler
    // disarmed and bounds every guest pointer by those four before it follows
    // it, so a pointer into a closed page has to read to them as what it is
    // to the host -- a fault -- or the report of a guest's death, which prints
    // what its registers point at, takes the process instead. They ask one
    // counter first, which is zero for every guest that closed nothing.
    bool closePages(uint32_t addr, uint32_t size);
    bool openPages(uint32_t addr, uint32_t size);
    // Host pages closed above and not opened since.
    size_t closedPages() const;
    // Whether `addr` is in one of them. From any thread, without a lock.
    bool isClosed(uint32_t addr) const;

    bool isMapped(uint32_t addr) const;
    // Whether a write to `addr` would land somewhere the guest may write.
    //
    // Mapped is not enough. __TEXT is mapped and read-only, and a write there
    // is a bus error rather than a guest fault -- bridge code runs with the
    // guest's fault handler disarmed, so it ends the host outright.
    bool isWritable(uint32_t addr) const;
    // End of the mapped region containing `addr`, or `addr` itself if it is not
    // mapped. Bridge code runs with the guest fault handler disarmed, so a
    // guest pointer has to be bounded before it is dereferenced rather than
    // after. Regions that abut count as one, which is what makes this the end
    // of a *span* rather than of a region; see Book::rebuild (ios32-guest-memory).
    uint32_t regionEnd(uint32_t addr) const;
    // Whether [offset, offset+n) of the window lies inside one run of regions
    // the guest may read -- and so can be copied out with a plain load, with
    // no fault to fear. Lock-free and a binary search, like regionEnd, over a
    // table of the readable regions only: a region mapped with no access at
    // all (the null page) is mapped and still faults. Answers no for what was
    // opened unlisted, and for everything while reset() is taking the window
    // apart. See readIsa in objc_bridge.mm, which is what it is for.
    bool readable(uint64_t offset, size_t n) const;
    size_t pageSize() const { return static_cast<size_t>(win_.page_size); }
    size_t committedBytes() const;

    template <typename T>
    T read(uint32_t addr) const {
        T v;
        std::memcpy(&v, win_.base + addr, sizeof(T));
        return v;
    }

    template <typename T>
    void write(uint32_t addr, T v) {
        if (__builtin_expect(addr >= detail::g_mwatch_lo && addr < detail::g_mwatch_hi,
                             0)) {
            uint64_t wide = 0;
            std::memcpy(&wide, &v, sizeof(T));
            detail::reportWrite(addr, sizeof(T), wide);
        }
        std::memcpy(win_.base + addr, &v, sizeof(T));
    }

    // The store half of an exclusive pair: replaces the word at `addr` with
    // `desired` only if it still holds `expected`, atomically against every
    // other host thread. Returns whether it went through, which is what STREX
    // reports back to the guest.
    //
    // This is the whole of the process-wide monitor. ARM's monitor tags an
    // address; this tags the value that was read, which is the standard way to
    // build load-linked/store-conditional on a host that offers
    // compare-and-swap and nothing else -- it is what QEMU does for the same
    // instructions -- and it differs from hardware in exactly one direction: a
    // word written back to its original value between the LDREX and the STREX
    // breaks a real reservation and does not break this one. Code that can
    // tell the difference is code where ABA is already a bug on the guest's own
    // hardware, because a real reservation is also lost to any interrupt. What
    // guests actually build out of these -- a mutex owner word, a retain count,
    // __sync_fetch_and_add -- is a read-modify-write of one word, where the
    // value is the entirety of what the reservation was protecting.
    //
    // Sequential consistency rather than the guest's own weaker order: STREX
    // on ARMv7 is not a release, but being stronger than asked can only remove
    // interleavings, and at the rate these run the difference is unmeasurable.
    //
    // Alignment is not checked. An exclusive access to a misaligned address is
    // an Alignment fault on the guest's architecture, and the host's LDAXR/
    // STLXR pair takes one too -- which the guest fault handler already turns
    // into StopReason::MemoryFault. The faithful answer and the cheap one are
    // the same answer.
    template <typename T>
    bool compareExchange(uint32_t addr, T expected, T desired) {
        bool ok = __atomic_compare_exchange_n(
            reinterpret_cast<T*>(win_.base + addr), &expected, desired,
            /*weak=*/false, __ATOMIC_SEQ_CST, __ATOMIC_RELAXED);
        if (__builtin_expect(ok && addr >= detail::g_mwatch_lo &&
                                 addr < detail::g_mwatch_hi,
                             0)) {
            uint64_t wide = 0;
            std::memcpy(&wide, &desired, sizeof(T));
            detail::reportWrite(addr, sizeof(T), wide);
        }
        return ok;
    }

    // The unconditional half of the same idea, for SWP: read and replace in
    // one access, with no reservation and nothing to retry. Sequentially
    // consistent for the reason compareExchange gives above.
    template <typename T>
    T exchange(uint32_t addr, T desired) {
        T old = __atomic_exchange_n(reinterpret_cast<T*>(win_.base + addr), desired,
                                    __ATOMIC_SEQ_CST);
        if (__builtin_expect(addr >= detail::g_mwatch_lo &&
                                 addr < detail::g_mwatch_hi,
                             0)) {
            uint64_t wide = 0;
            std::memcpy(&wide, &desired, sizeof(T));
            detail::reportWrite(addr, sizeof(T), wide);
        }
        return old;
    }

    void writeBytes(uint32_t addr, const void* src, size_t n) {
        if (__builtin_expect(addr < detail::g_mwatch_hi &&
                                 addr + n > detail::g_mwatch_lo,
                             0)) {
            detail::reportWrite(addr, static_cast<unsigned>(n), 0);
        }
        std::memcpy(win_.base + addr, src, n);
    }

    // { addr, size, prot }, as mapRange was asked.
    using Region = Ios32GuestMemoryRegion;
    // The regions in the order they were mapped. A copy: the list is the
    // ledger's, which keeps it in Rust.
    std::vector<Region> regions() const;

private:
    // The window: the reservation's base, the host's page size, and what the
    // Rust ledger publishes for its questions. First, and so at offset zero:
    // a guest load is one add to a word loaded from the object's own address.
    Ios32GuestWindow win_{};
    // The ledger: which regions there are and everything worked out from them.
    // It is Rust's (rust/crates/ios32-guest-memory), made when the window's space is
    // reserved and freed when the space is given up: null for a window that
    // has no space, of which every question is answered no.
    //
    // book_mu_ is held around every call that takes the book. The questions
    // take the window alone and no lock, as they always have; what changes
    // the ledger has to be the only thing touching it, and this is what
    // makes that so whoever the callers are.
    Ios32GuestMemoryBook* book_ = nullptr;
    mutable std::mutex book_mu_;
    // What the mapping has in front of the base; see skew().
    uint64_t skew_ = 0;
    // IOS32_GUEST_MEMORY_TRACE. The number this window has in the file; twice the
    // changes of state written so far, and odd while one is being made, so
    // that an answer given across a change is known for one and left out; and
    // the questions asked since the last change, which is what the sample
    // counts by.
    uint32_t trace_id_ = 0;
    mutable std::atomic<uint64_t> trace_changes_{0};
    mutable std::atomic<uint64_t> trace_asked_{0};
    template <typename F>
    bool traceChange(const char* what, std::initializer_list<uint64_t> args, F&& change);
    uint64_t traceAsked(char what, uint64_t addr, uint64_t n) const;
};

}  // namespace ios32
