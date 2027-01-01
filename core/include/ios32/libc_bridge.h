// libSystem entry points, and the heap they allocate from.
#pragma once

#include <dirent.h>
#include <fcntl.h>

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <map>
#include <memory>
#include <random>
#include <set>
#include <mutex>
#include <string>
#include <string_view>
#include <array>
#include <deque>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "ios32/cpu.h"
#include "ios32/guest_memory.h"
#include "ios32/mach_exceptions.h"
#include "ios32/xml_bridge.h"

namespace ios32 {

namespace tz {
struct Tm;
}

// A guest pthread_mutexattr_t as the attribute shims lay it out: Darwin's own
// signature ('MTXA', _PTHREAD_MUTEX_ATTR_SIG) at +0 and the type
// pthread_mutexattr_settype was given at +4. Read back by pthread_mutex_init
// on the ObjC side, which is where the mutexes are.
constexpr uint32_t kMutexAttrSig = 0x4D545841u;

class ObjCBridge;
class Loader;

// One entry of a directory as the device's volume listed it: the name
// decomposed as HFS+ kept it, and the key its catalog ordered it by. See
// hfsListing (core/src/bridge/libc_bridge/heap_mmap.mm).
struct HfsDirEntry {
    std::string name;
    uint64_t ino = 0, seekoff = 0;
    uint8_t type = 0;
    std::u16string key;
};

// How many bytes of freed guest memory are held back before being handed out
// again. Default 48 MB; see GuestHeap::free, which says which two apps write
// through pointers they have already given up and what happens when the bytes
// underneath have moved on.
//
// A setting because the trade runs both ways and neither end is free. Deeper
// is safer -- a stale write lands somewhere nobody minds for longer -- and it
// is address space that stays out of the guest's arena -- 768 MB
// (kMallocHeapSize) and the 212 MB in front of it (kLowMallocSize) -- which one
// staged app has already exhausted on its own. So the launcher offers the
// default and a deeper step rather than a number: an arbitrarily deep
// quarantine does not make an app safer, it wedges it.
//
// Set at launch, before any guest code frees anything. 0 turns the hold-back
// off entirely, which is a thing the environment may ask for and the launcher
// does not offer. IOS32_QUARANTINE wins over it in bytes.
void setQuarantineBudget(uint64_t bytes);
uint64_t quarantineBudget();

// Whether malloc has its low part: blocks below 0x40000000 first, where a
// device's heap was, and the arena at kMallocHeapBase once that is full. On
// unless IOS32_LOW_MALLOC=0, which is the one arena every block came from
// before -- for telling whether a fault is about where a block is. Read once;
// see kLowMallocBase for what the low part is for.
bool lowMallocArena();

// A malloc for the guest. Host malloc is useless here: the guest holds 32-bit
// pointers, so every allocation has to come out of the guest window.
class GuestHeap {
public:
    // A block is its bytes and nothing else, as the device's were: the
    // size is kept out of band (sizes_), and a block starts where the one
    // before it ends. 32-bit iOS's malloc kept its books in its regions'
    // own tables, so sixteen blocks of 496 bytes asked one after another
    // were 496 bytes apart, of 512 512 apart and of a page a page apart (an
    // iPhone 5 on iOS 9.0.2, tools/devprobe/cases/libc_malloc.m,
    // libc.malloc.neighbours) -- where a sixteen-byte header in front of
    // each put them sixteen bytes further.
    //
    // The tiny sizes: requests up to 496 bytes, in sixteen-byte steps,
    // which is NUM_TINY_SLOTS - 1 of TINY_QUANTUM.
    static constexpr uint32_t kTinyLimit = 496;
    // Above this size a block is a page's, as iOS's large allocations were:
    // the 32-bit magazine allocator's LARGE_THRESHOLD, 15 KB, past which it
    // went to the VM system. See allocLocked.
    static constexpr uint32_t kLargeAlloc = 15 * 1024 + 1;
    // The small sizes' step and the boundary each small block starts on.
    static constexpr uint32_t kSmallQuantum = 512;
    static constexpr uint32_t kPage = 4096;
    // What a request of `size` bytes really gets, rounded as the device
    // rounded it: tiny blocks to 16 bytes up to 496, small ones to 512 up to
    // 15 KB, and anything larger to whole pages. Zero for a size that would
    // wrap. See allocLocked for why the slack matters.
    static uint32_t quantum(uint32_t size) {
        const uint32_t q = size <= kTinyLimit ? 16u : size < kLargeAlloc ? kSmallQuantum : kPage;
        const uint64_t r = (static_cast<uint64_t>(size) + q - 1) & ~static_cast<uint64_t>(q - 1);
        return r > 0xFFFFF000ull ? 0u : static_cast<uint32_t>(r);
    }
    // Where a block of a request of `size` bytes starts: on sixteen bytes
    // for a tiny one, on 512 for a small one -- the device's small region is
    // cut in 512-byte quanta from a boundary of its own, so every small
    // block it handed out was 512-aligned (libc.malloc.sizes) -- and on a
    // page for a large one.
    static uint32_t alignmentFor(uint32_t size) {
        return size <= kTinyLimit ? 16u : size < kLargeAlloc ? kSmallQuantum : kPage;
    }
    // malloc_good_size: what a request of `size` costs, nought included,
    // which the device answers sixteen for (szone_good_size makes a tiny
    // request of no bytes one quantum).
    static uint32_t goodSize(uint32_t size) { return quantum(size ? size : 1); }

    // IOS32_HEAPWATCH=lo:hi reports every block this heap hands out, takes
    // back or resizes that overlaps the range, with the guest return address
    // that asked. Blocks, not pointers: the question these answer is whether
    // two live blocks ever cover the same bytes, and a pointer alone cannot
    // say. Set from the shim, because only that side knows the caller.
    //
    // Per thread, because malloc and free are answered outside the bridge's
    // critical section now (see ObjCBridge::dispatch) and this is written on
    // the way into every one of them. The reader is watchBlock, on the same
    // thread and inside the same call, so a slot each is what it always meant.
    //
    // And written only when the watch is armed, which is why `watching()`
    // exists. Darwin reaches a thread_local through a call into
    // `__tlv_get_addr`, and this is on the way into every libc trap -- a
    // hundred and fifty thousand a second in the mix. A load of an immutable
    // bool and a branch the predictor gets right is cheaper than what was
    // there before the watch moved out of line, let alone a TLS lookup.
    //
    // IOS32_FREESITE=1 arms the same recording without naming a range, and
    // keeps what it records: the guest address that asked for a block and the
    // one that gave it back, kept for as long as the block is held back and
    // printed by describe(). A fault report that says a pointer is in a freed
    // block answers half the question -- the other half is which line freed
    // it, and a range cannot be given in advance because the heap lays out
    // differently every run.
    static thread_local uint32_t watch_lr;
    // And the two frames above it, read off r7 at the same moment: a block
    // freed inside a deleting destructor names the destructor, and the
    // question is who deleted.
    static thread_local uint32_t watch_up[2];
    static bool watching();
    void watchBlock(const char* what, uint32_t block, uint32_t size) const;

    // Bytes held back from reuse after being freed. A guest that writes
    // through a pointer it has already given up is only fatal if those bytes
    // now belong to somebody else, and handing a freed block straight back to
    // the next request is what guarantees they do. IOS32_QUARANTINE=N sets it
    // in bytes; 0 turns it off.
    uint64_t quarantineBytes() const;

    // How far into each arena the session's heap begins, the bytes in front
    // being zeros nobody is handed. A guest that takes element minus one of
    // the first table it allocates reads there, and on a device that is
    // memory: of an iPhone 5's first large blocks each had 396 KB or more in
    // front of it that could be read, malloc's own regions and what was mapped
    // below them (libc.malloc.below). Here the first block of the arena had
    // nothing in front of it, and a game died on the first frame of a level.
    static constexpr uint32_t kInFront = 256u << 10;

    // One arena, or two: `low_size` bytes at `low_base` that fresh blocks are
    // cut from first, and `size` at `base` for when those are used up. The
    // two are one heap -- one free list, one hold-back, one set of books --
    // and differ only in where a block that no hole fits is cut from. They
    // must not touch: a hole never spans the two, and a block grown in place
    // grows to the end of its own.
    void init(GuestMemory* memory, uint32_t base, uint32_t size) {
        init(memory, 0, 0, base, size);
    }
    void init(GuestMemory* memory, uint32_t low_base, uint32_t low_size,
              uint32_t base, uint32_t size) {
        memory_ = memory;
        arenas_[0] = Arena{low_base, low_base, low_size};
        arenas_[1] = Arena{base, base, size};
    }
    GuestMemory* memory() const { return memory_; }

    // Each of these takes lock_ and calls the *Locked half below.
    //
    // The heap has its own lock because it stopped being covered by somebody
    // else's. malloc and free are 15% of every trap the benchmark mix makes
    // and the only ones of the top eleven that touch bridge state at all --
    // see the histogram in ObjCBridge::reportSymbolHistogram -- so with the
    // other 85% answered outside the bridge's critical section, this is the
    // whole of what is left serialised. A lock here is what lets those two
    // leave it as well.
    uint32_t alloc(uint32_t size);
    void free(uint32_t addr);
    uint32_t realloc(uint32_t addr, uint32_t size);
    // The guest's own malloc and free, which know what this guest has just
    // given back: a request of the size of a block it freed, with nothing
    // called in between but the C library, is that block. See again.
    uint32_t alloc(uint32_t size, FreedJustNow& mine);
    void free(uint32_t addr, FreedJustNow& mine);
    // posix_memalign's and memalign's block, as the device's szone_memalign
    // made it: a block of its own, freeable and known to malloc_size, of
    // the size and alignment that allocator chose (see memalignBlock). An
    // alignment that is no power of two is the caller's to refuse. valloc
    // is the alignment of a page.
    uint32_t memalign(uint32_t alignment, uint32_t size);
    uint32_t valloc(uint32_t size);
    // What memalign makes of a request: the block's bytes and its alignment.
    // Zero bytes for one too large. For a check to ask without a heap.
    struct Placement {
        uint32_t bytes, alignment;
    };
    static Placement memalignBlock(uint32_t alignment, uint32_t size);

    // Bytes the bump pointers have passed, and bytes there are, over both
    // arenas: what mstats, the progress line and a failed malloc's line say.
    uint32_t used() const;
    uint32_t capacity() const { return arenas_[0].size + arenas_[1].size; }
    size_t freeBlocks() const;
    // Frees of memory that was already free, rejected. Anything above zero
    // means the guest is handing back a pointer twice; see GuestHeap::free.
    uint64_t doubleFrees() const;
    // Frees of a pointer this heap never handed out, ignored. Above zero means
    // either a guest allocator of its own or a pointer that has drifted.
    uint64_t strayFrees() const;
    // Calls that found the heap held by another host thread. See take().
    uint64_t collisions() const {
        return collisions_.load(std::memory_order_relaxed);
    }

    // Gives back the books: every block handed out, held back or waiting on
    // the free list is forgotten, and the host memory the tables took goes
    // with it. Answers how many entries that was.
    //
    // Only for a session that is over and whose guest code can no longer run
    // -- ObjCBridge::releaseGuestCode is the one caller, and it asks exactly
    // that question before it calls this. The arena itself is guest memory
    // and the next launch blanks it; what is given back here is host memory,
    // and nothing frees it otherwise, because the bridge that owns this heap
    // is kept for the life of the process.
    //
    // A late free after this is a stray one -- counted and ignored, which is
    // what it should be for a block in an arena the next app now owns.
    size_t forgetBlocks();

private:
    struct Block {
        uint32_t addr;
        uint32_t size;
        // Who asked for it and who gave it back, when the recording is armed;
        // zero when it is not. See watch_lr.
        uint32_t made = 0;
        uint32_t freed = 0;
        uint32_t freed_up[2] = {0, 0};
    };
    // Plain, not recursive, and that is why realloc calls the *Locked halves
    // rather than alloc and free: measured on this machine a recursive_mutex
    // lock/unlock pair is 22.2 ns against a plain one's 10.5, and malloc is
    // one trap in nine.
    mutable std::mutex lock_;
    mutable std::atomic<uint64_t> collisions_{0};
    // try_lock first, and count what it refuses. Not an optimisation -- an
    // uncontended try_lock and lock cost the same on this mutex -- but the
    // only way to answer whether two host threads were ever really in here at
    // once. A concurrency test whose threads never overlapped reports a
    // correct answer and proves nothing, which is a lesson this tree paid for
    // once already: see --excl's refused-store count.
    std::unique_lock<std::mutex> take() const {
        std::unique_lock<std::mutex> held(lock_, std::try_to_lock);
        if (!held) {
            collisions_.fetch_add(1, std::memory_order_relaxed);
            held.lock();
        }
        return held;
    }
    uint32_t allocLocked(uint32_t size);
    // One of the blocks in `mine` for a request of `size` bytes, out of the
    // hold-back, or 0 for none of them.
    uint32_t again(uint32_t size, FreedJustNow& mine);
    // A block of exactly `need` bytes whose address is a multiple of
    // `align`, from the best hole or the bump pointer. What allocLocked and
    // memalign come to.
    uint32_t placeLocked(uint32_t need, uint32_t align);
    void freeLocked(uint32_t addr);
    GuestMemory* memory_ = nullptr;
    // See the definition: what took the arena somewhere it has never been.
    void noteArenaMoved(const char* how, uint32_t need);
    // A range fresh blocks are cut from, bottom up: everything below `next`
    // has been a block at some time, and nothing at or above it has.
    struct Arena {
        uint32_t base = 0, next = 0, size = 0;
        // Where the memory ahead of `next` holds something. See usedAhead.
        uint32_t ahead = 0;
        bool holds(uint32_t addr) const { return addr >= base && addr - base < size; }
        uint32_t used() const { return next - base; }
    };
    // The low one first, which is the order they are tried in; a heap made
    // with one arena has it second and the first empty. See init.
    Arena arenas_[2];
    // A page of every byte value, kept a little way past the arena's last
    // block, and moved on as fresh blocks are cut: what is handed out is zero
    // as it was, and a read that runs off the end of the last block comes to
    // whatever byte it is looking for, as it did on a device.
    //
    // A device's heap is full of its frameworks' blocks, and its regions end
    // in their own books. Here it holds the guest's blocks alone, and past the
    // last of them there was nothing but zeros, two hundred megabytes at a
    // time. A guest splits a text whose last line has no newline by looking
    // for one: on a device that came to one in somebody else's memory, and
    // here to the end of the arena, where it died before its first picture.
    //
    // Never nearer to the last block than kUntouched: a read of a few elements
    // too many finds the zeros it always found.
    static constexpr uint32_t kUntouched = 64u << 10;
    void usedAhead(Arena& a) {
        if (static_cast<uint64_t>(a.next) + kUntouched > a.ahead) moveUsedAhead(a);
    }
    void moveUsedAhead(Arena& a);
    // The arena an address is in, or null for one in neither.
    const Arena* arenaOf(uint32_t addr) const {
        for (const Arena& a : arenas_)
            if (a.holds(addr)) return &a;
        return nullptr;
    }
    Arena* arenaOf(uint32_t addr) {
        return const_cast<Arena*>(static_cast<const GuestHeap*>(this)->arenaOf(addr));
    }
    uint32_t live_ = 0;
    uint64_t double_frees_ = 0, stray_frees_ = 0;
    // Block address -> total size, for every block currently handed out.
    //
    // Out of band, because the bytes around a block are guest memory and the
    // guest writes there: a size kept in front of a block was one byte past
    // the end of the block before it, and from then on freeing that block put
    // a wrong-sized range on the free list, which the next allocation handed
    // out on top of something still in use. iOS's own allocator keeps its
    // metadata elsewhere for exactly this reason, so the overflow that is
    // survivable on the device was fatal here. Nothing is written in front of
    // a block now: a block's first byte is the one malloc answers.
    std::unordered_map<uint32_t, uint32_t> sizes_;
    // Block address -> the guest address that asked for it, kept only while
    // the recording is armed. Beside sizes_ rather than in it, because every
    // live block pays for a wider value and almost no run ever reads this.
    std::unordered_map<uint32_t, uint32_t> made_by_;

public:
    uint32_t size() const { return capacity(); }
    // What malloc_size answers: the usable bytes of a block still handed out,
    // and zero for anything this heap did not give away -- which is what the
    // real one says about a pointer it does not own.
    uint32_t blockSize(uint32_t addr) const;
    // Bytes still unhanded-out. Ignores the free list, so it under-reports --
    // which is the right direction for a diagnostic.
    uint32_t available() const;

    // Whether this heap is internally consistent, in one line.
    //
    // Two live blocks that cover the same bytes is the fault that would
    // explain almost any corruption a guest can show, and the only way to
    // rule it out is to look. Cheap enough to be worth running whenever a
    // guest has died: it is O(n log n) in the blocks handed out, once.
    std::string selfCheck() const;

    // Whether an address is inside a block that is handed out now. A fault report asks this of an address it has changed -- see
    // the unmapped arm in ObjCBridge::callGuest -- where describe()'s other
    // answers would say nothing: any address at all can be made to fall in
    // heap that was freed or never handed out.
    bool inLiveBlock(uint32_t addr) const;

    // Where an address sits, in words, for a fault report.
    //
    // A register that holds a heap address says nothing on its own. What
    // decides whether a crash is a use-after-free is whether the bytes it
    // points at are still handed out, and this heap is the only thing that
    // knows. Empty for an address that is not in the arena at all, so the
    // caller can simply append what comes back.
    std::string describe(uint32_t addr) const;

private:
    // Freed blocks not yet returned to the free list, oldest first, with the
    // set used to reject a second free of something already in here.
    std::deque<Block> quarantine_;
    std::unordered_set<uint32_t> quarantined_;
    uint64_t quarantine_bytes_ = 0;
    // Puts a block on the free list and merges it with its neighbours.
    void release(Block b);

    // The holes: address -> size, in address order, which is the order a
    // freed block finds its neighbours in; and the same holes as (size,
    // address), which is the order best fit reads them in -- the first entry
    // at or past a size is the smallest hole that holds it, and the lowest
    // such one. The two always list the same holes: every change goes
    // through the four below.
    //
    // They were one vector sorted by address, and best fit read all of it for
    // every request no hole fitted exactly: a guest with ten thousand holes
    // -- a managed runtime's heap after its first scene -- spent an eighth of
    // its first frame in that loop, and a free moved half the vector to put
    // one hole in.
    using Holes = std::map<uint32_t, uint32_t>;
    Holes free_;
    std::set<std::pair<uint32_t, uint32_t>> by_size_;
    // A new hole, with the place in free_ it goes in front of.
    Holes::iterator holePut(Holes::iterator before, uint32_t addr, uint32_t size);
    // A hole used up; answers the one after it.
    Holes::iterator holeTake(Holes::iterator it);
    // A hole that keeps its address and changes its size.
    void holeResize(Holes::iterator it, uint32_t size);
    // A hole whose front was cut off: what is left of it, further up.
    Holes::iterator holeCut(Holes::iterator it, uint32_t addr, uint32_t size);
};

// The arena mmap hands out of, kept apart from malloc's because the two are
// asked for different things. malloc hands back bytes and is never asked to
// give a particular address; mmap hands back whole pages, is expected to honour
// MAP_FIXED over an address it gave out earlier, and has to answer with zeroed
// memory every time -- a garbage collector that gets its nursery back with the
// last generation's words still in it will trace them as live pointers.
//
// Nothing here enforces the protection the guest asks for. Every page of the
// arena is readable and writable from the moment it is reserved, so a PROT_NONE
// guard page reads as ordinary memory and mprotect is bookkeeping. That is the
// permissive direction: a guest that oversteps a boundary it set for itself
// gets memory instead of a fault, and the alternative -- a real host fault
// raised in the middle of bridge code, where the guest fault handler is
// disarmed -- takes the process down with no way to attribute it.
//
// With one exception, and it is the guest that asks for it. A runtime that
// binds its constants lazily maps a table's worth of PROT_NONE and points every
// unbound slot into it: the load through such a slot is meant to fault, and the
// fault -- a Mach EXC_BAD_ACCESS on a port the runtime set for it -- is where
// the constant is resolved. Read as ordinary memory, the slot gives zero and
// the guest goes on with a null it then dies of. So which pages the guest has
// asked to have no access to is kept, always, and while the guest has a port
// for the fault (see MachExceptions and enforce) the host pages wholly inside
// them are closed for real. The fault is then the interpreter's own and it
// knows what to do with it; see ObjCBridge::raiseGuardFault.
//
// And a file mapped shared is the file's own pages, as read-only as it was
// asked for: see mapFile.
//
// Whole host pages only, which are four of the guest's: a host page with one
// accessible guest page in it stays open, in the permissive direction as
// before. That is why a PROT_NONE mapping the guest lets this place is put on
// a host page boundary and padded to one -- see mapClosed -- so that a table
// of a thousand bytes is a page that can be closed without closing a
// neighbour's.
class GuestMappings {
public:
    // What the guest is told by getpagesize(), which is the granularity every
    // length and address it hands in here has already been rounded to.
    static constexpr uint32_t kPageSize = 4096;

    void init(GuestMemory* memory, uint32_t base, uint32_t size);

    // A span of `length` bytes, zeroed, or 0 if the arena cannot cover it. With
    // `at` nonzero the span is placed there, replacing whatever held those
    // pages, which is what MAP_FIXED means.
    uint32_t map(uint32_t at, uint32_t length, bool zeroed = true);
    // Gives pages back. Unmapping what was never mapped is not an error, as it
    // is not for the real one, so this only fails on a range outside the arena.
    bool unmap(uint32_t addr, uint32_t length);
    // Makes the pages at [at, at+length) a second view of those at
    // [from, from+length) -- both already this arena's -- and remembers both,
    // so that unmapping either gives that range pages of its own again rather
    // than leaving a later hand-out of the same addresses wired to the other.
    // Whole host pages only; false when they are not, or the host refuses.
    bool share(uint32_t at, uint32_t from, uint32_t length);

    // The host pages `length` bytes at `host` are on, seen in the arena as
    // well: a store through either is seen through the other. Answers where
    // those bytes are for the guest, or 0. unmapHost takes them out again,
    // and leaves the host's as they are.
    uint32_t mapHost(const void* host, uint32_t length);
    void unmapHost(uint32_t at, uint32_t length);

    // `length` bytes of an open file from `offset` on, a multiple of the
    // guest's page, as the file's own pages: two mappings of one file are one
    // memory, as they are to a kernel. The host's pages are larger than the
    // guest's, so the span is put where its bytes fall on the same place of a
    // host page as they do in the file, and what is over of its first and last
    // host page is nobody's until they are given back. 0 with `error` the
    // host's errno, or ENOMEM for an arena with no such room.
    uint32_t mapFile(int fd, uint64_t offset, uint32_t length, bool write, int* error);
    // msync over what of [addr, addr+length) is a file's. False with errno.
    bool syncFiles(uint32_t addr, uint32_t length, int flags);
    // Lets the guest write where it mapped a file without asking to. False
    // when the file was not opened for that, as mprotect is refused then.
    bool openFilesToWrites(uint32_t addr, uint32_t length);
    // Every file's pages out of the arena, for the end of a session.
    void dropFiles();

    // An anonymous span the guest asked to have no access to, wherever this
    // likes: map(0, length) on a host page boundary and padded to whole host
    // pages, and recorded as closed. The padding is the mapping's own and
    // goes back with it; see unmap.
    uint32_t mapClosed(uint32_t length);
    // What mprotect says about pages of the arena: closed with no access
    // asked for, open with any. Guest pages, rounded outward as mprotect
    // rounds them. Nothing outside the arena is ever recorded.
    void protect(uint32_t addr, uint32_t length, bool none);
    // Whether the record above is acted on. Off, every page is open, as it
    // has always been; on, the host pages wholly inside closed ranges are
    // closed, and each change to the record is applied as it is made.
    void enforce(bool on);
    bool enforcing() const { return enforce_; }
    // Whether a touch of `addr` faults because of the above, which is what
    // tells a fault the guest arranged from one it did not.
    bool closedAt(uint32_t addr) const;
    // Guest bytes recorded as closed, and host pages closed for them now.
    uint32_t closedBytes() const;
    size_t closedHostPages() const { return closed_pages_.size(); }

    bool owns(uint32_t addr) const {
        return addr >= base_ && addr < static_cast<uint64_t>(base_) + size_;
    }
    uint32_t base() const { return base_; }
    uint32_t capacity() const { return size_; }
    uint32_t used() const { return used_; }
    size_t liveCount() const { return live_.size(); }
    uint64_t exhaustions() const { return exhaustions_; }

private:
    struct Span {
        uint32_t addr, size;
    };
    // Carves [addr, addr+length) out of the free list, which must already
    // contain it in one piece.
    void take(uint32_t addr, uint32_t length);
    // Puts a span back and merges it with its neighbours.
    void give(uint32_t addr, uint32_t length);
    // The same of what an unmap took out of live_, but for the host pages that
    // show a file: one of those goes back whole, with pages of its own again,
    // when the last of the guest's pages on it is gone. Handed out before that
    // it would be zeroed, and the zeros would be the file's.
    void giveBack(uint32_t lo, uint32_t hi);
    // A file's host page on which the guest puts something else of its own: it
    // keeps the bytes it shows and is no longer the file's.
    void keepAsACopy(uint32_t page);
    // The lowest address on a host page that `length` bytes are free from, or 0.
    uint32_t holeOnAHostPage(uint64_t length) const;
    bool anyLive(uint64_t lo, uint64_t hi) const;

    GuestMemory* memory_ = nullptr;
    uint32_t base_ = 0, size_ = 0, used_ = 0;
    uint64_t exhaustions_ = 0;
    // Disjoint and sorted, both of them: free space, and every span currently
    // handed out. Handed-out spans are tracked separately rather than inferred
    // from the gaps because a partial munmap has to split one, and
    // mono_valloc_aligned does exactly that -- it over-allocates, then gives
    // back the head and the tail of what it got.
    std::vector<Span> free_;
    std::map<uint32_t, uint32_t> live_;
    // Ranges whose pages another range shares; see share(). Few, and only
    // ever looked at when there is one.
    std::vector<Span> shared_;
    // The host pages that show a file, and whether they may be written.
    std::map<uint32_t, bool> file_pages_;
    // The ranges the guest asked to have no access to, start to end, disjoint
    // and merged; the host pages closed for them; and where a mapClosed span's
    // padding runs to, by the end of what the guest was told it has.
    std::map<uint32_t, uint32_t> none_;
    std::set<uint32_t> closed_pages_;
    std::map<uint32_t, uint32_t> pads_;
    bool enforce_ = false;
    void addNone(uint32_t lo, uint32_t hi);
    void eraseNone(uint32_t lo, uint32_t hi);
    // Brings the host pages touching [lo, hi) into line with none_ and
    // enforce_.
    void applyClosed(uint64_t lo, uint64_t hi);
};

class LibcBridge {
public:
    // One kind of thing the guest has thrown, and how often. At the head of
    // the class because both the storage and the accessor for it are further
    // down and a member cannot use a type the class has not reached yet. See
    // noteThrow.
    struct ThrowKind {
        uint32_t tinfo = 0;
        uint64_t n = 0;
    };
    static constexpr unsigned kThrowKinds = 16;

    // Where each of Loader::images() was in the app's bundle, the executable
    // first: a file, or nothing for one that was not the app's. Said once,
    // before the guest runs. With it dlopen opens the app's own libraries by
    // their paths. See libc_bridge/own_libraries.mm.
    void setOwnLibraries(std::vector<std::string> files);

    // Open files, addressed by a handle rather than a host FILE*.
    //
    // A handle is the address of a slot of its own the size of a 32-bit FILE,
    // in zeroed guest memory. The host's stream is what does the reading; the
    // slot is there for the fields the guest's compiler reads in place. The
    // getc_unlocked and putc_unlocked macros decrement a count inside the FILE
    // before they call anything, and an unmapped handle made that a fault:
    // zero there means the count is always spent, so every character reaches
    // __srget or __swbuf, which put it back. And fileno's macro reads the
    // descriptor, `fp->_file`, a short at 14: handles used to be consecutive
    // numbers in one zeroed page, so every stream's descriptor read as 0, and
    // a game that sizes its files with fstat(fileno(fp)) was told its
    // configuration was empty and read -58 bytes of it. So each slot holds
    // its stream's descriptor there -- see addFile.
    static constexpr uint32_t kFileHandleBase = 0xF1100000u;
    // 88 bytes is a FILE on 32-bit Darwin; rounded up.
    static constexpr uint32_t kFileHandleStride = 0x60u;
    static constexpr uint32_t kFileHandleSlots = 1024u;
    // The room the slots take, all of it mapped.
    static constexpr uint32_t kFileHandlePage = kFileHandleStride * kFileHandleSlots;
    // FILE::_file, a short.
    static constexpr uint32_t kFileDescriptorAt = 14u;
    // The slot a handle names, or kFileHandleSlots for a word that is not one.
    static uint32_t fileIndex(uint32_t h) {
        const uint32_t d = h - kFileHandleBase;
        return d < kFileHandlePage && d % kFileHandleStride == 0 ? d / kFileHandleStride
                                                                  : kFileHandleSlots;
    }
    static uint32_t fileHandle(uint32_t i) { return kFileHandleBase + i * kFileHandleStride; }
    // Open directories, the same way and for the same reason: a handle is the
    // address of a slot the size of a 32-bit DIR, in zeroed guest memory clear
    // of the FILEs', and the slot's first word is the stream's descriptor.
    // dirfd is a macro in the SDK's dirent.h, `((dirp)->__dd_fd)`, and a guest
    // built with it loads that word out of the DIR without calling anything.
    // Handles were numbers in a range nothing mapped, so the load faulted; and
    // a mapped range of zeroes would have answered descriptor 0 for every
    // directory, which is the guest's stdin. See addDir.
    static constexpr uint32_t kDirHandleBase = 0xF1120000u;
    // 80 bytes is a DIR on 32-bit Darwin: eight words and a pthread_mutex_t.
    static constexpr uint32_t kDirHandleStride = 0x50u;
    static constexpr uint32_t kDirHandleSlots = 1024u;
    // The room the slots take, all of it mapped.
    static constexpr uint32_t kDirHandlePage = kDirHandleStride * kDirHandleSlots;
    static_assert(kFileHandleBase + kFileHandlePage + 0x100 <= kDirHandleBase,
                  "the DIR slots are clear of the FILE slots, so that a handle of one "
                  "kind handed to the other's calls is caught rather than acted on");
    // The slot a handle names, or kDirHandleSlots for a word that is not one.
    static uint32_t dirIndex(uint32_t h) {
        const uint32_t d = h - kDirHandleBase;
        return d < kDirHandlePage && d % kDirHandleStride == 0 ? d / kDirHandleStride
                                                               : kDirHandleSlots;
    }
    static uint32_t dirHandle(uint32_t i) { return kDirHandleBase + i * kDirHandleStride; }
    // The three the process starts with. Public because they are not reached
    // by fopen at all: __stdinp, __stdoutp and __stderrp are data symbols the
    // guest loads a FILE* out of, and the ObjC bridge binds each of them to a
    // guest word holding one of these -- see bindDataSymbols. Fixed slots, so
    // that the handle written into that word at bind time is still the same
    // stream after the guest has opened files of its own.
    static constexpr uint32_t kStdinHandle = kFileHandleBase + 0 * kFileHandleStride;
    static constexpr uint32_t kStdoutHandle = kFileHandleBase + 1 * kFileHandleStride;
    static constexpr uint32_t kStderrHandle = kFileHandleBase + 2 * kFileHandleStride;
    // How many of those there are, which is where a guest's own first file
    // lands and which fclose and the end-of-session sweep both stop above:
    // they are this process's streams, shared with the launcher, and closing
    // one takes the launcher's log with it.
    static constexpr uint32_t kStandardStreams = 3;

    // `low_base` and `low_size` are the part of the heap that is used first,
    // and zero for a heap without one. See GuestHeap::init.
    void init(GuestMemory* memory, uint32_t heap_base, uint32_t heap_size,
              uint32_t mmap_base, uint32_t mmap_size, uint32_t low_base = 0,
              uint32_t low_size = 0) {
        memory_ = memory;
        constexpr uint32_t kFront = GuestHeap::kInFront;
        heap_.init(memory, low_size ? low_base + kFront : 0, low_size ? low_size - kFront : 0,
                   heap_base + kFront, heap_size - kFront);
        mappings_.init(memory, mmap_base, mmap_size);
        files_ = {stdin, stdout, stderr};
        for (uint32_t i = 0; i < kStandardStreams; ++i) writeFileSlot(i, static_cast<int>(i));
    }
    // A stream the guest is to hold: its slot, the descriptor written into
    // the slot, and the descriptor counted as the guest's -- it can read it
    // out of the FILE without asking, as fileno's macro does, and then use it
    // the way it would use one fileno answered. A closed stream's slot is
    // taken again, as libc takes a closed FILE again. 0 when every slot is
    // held.
    uint32_t addFile(FILE* f);
    // The slot's FILE as zeroes with `fd` as its descriptor; -1 is a stream
    // with none, which is what fclose leaves behind.
    void writeFileSlot(uint32_t i, int fd);
    // A directory stream the guest is to hold: its slot, the descriptor
    // written at the slot's first word, and the descriptor counted as the
    // guest's, so that fchdir and fstat take the number a guest read out of
    // the DIR as they take one dirfd answered. A closed stream's slot is
    // taken again. 0 when every slot is held.
    uint32_t addDir(DIR* d);
    // Closes the stream in slot `i`, gives its descriptor up and leaves the
    // slot zeroes.
    void closeDir(uint32_t i);
    // Whether a request for write access to [addr, addr + length) is one the
    // device refused: some page of it is mapped and not writable, which is an
    // image's __TEXT or __LINKEDIT (maximum protection r-x and r--) or the
    // null page. mprotect answered EACCES for it and vm_protect
    // KERN_PROTECTION_FAILURE. Everything the guest mapped itself, the heap
    // and the stacks are writable regions and are never refused; a page the
    // guest closed is not mapped as far as this asks.
    static bool refusesWrite(const GuestMemory& memory, uint32_t addr, uint32_t length);
    GuestHeap& heap() { return heap_; }
    const GuestHeap& heap() const { return heap_; }
    const GuestMappings& mappings() const { return mappings_; }
    // Bytes of a framework's that the guest is to read and write in place; see
    // GuestMappings::mapHost.
    uint32_t showHostBytes(const void* host, uint32_t length) { return mappings_.mapHost(host, length); }
    void hideHostBytes(uint32_t at, uint32_t length) { mappings_.unmapHost(at, length); }

    // Set when the guest asked to sleep or yield, or a shim parks the context
    // on its trap.
    //
    // Per host thread, for the reason ObjCBridge::current_thread_ is: a yield
    // is asked for by a shim running on some context's own host thread and
    // consumed by whatever is running that context, which is always the same
    // host thread -- dispatch reads it in the same trap that set it. What it
    // buys is that two contexts on two host threads cannot take each other's
    // parks, which is the whole of the park protocol: a shim asks for a yield
    // and leaves the pc on the trap, and the thread that reads the flag is the
    // one that has to stop.
    bool takeYield() {
        bool y = yield_;
        yield_ = false;
        return y;
    }
    void requestYield() { yield_ = true; }
    // Whether one has been asked for and not yet taken, without taking it.
    bool yieldAsked() const { return yield_; }
    // The guest's EXC_BAD_ACCESS ports and what has been raised on them; see
    // mach_exceptions.h. Its own lock, so the thread that faulted may wait on
    // it outside the bridge's section.
    MachExceptions& machExceptions() { return mach_exceptions_; }
    // Whether a touch of `addr` faults because the guest closed the page and
    // has a port for the fault, which is the one fault raised on that port.
    // Inside the bridge's section, like everything else about the mappings.
    bool closedByGuest(uint32_t addr) const { return mappings_.closedAt(addr); }

    // The next pthread key destructor the running context owes on its way
    // out: a key with a destructor whose value here is not null. The value is
    // cleared before it is handed over, as pthread's own exit does, so a
    // destructor that sets its key again is asked about on the next pass and
    // one that does not is done with. False once nothing is owed. See
    // ObjCBridge::hostedThreadMain, the one caller.
    bool takeThreadLocalDestructor(const ObjCBridge& objc, uint32_t* fn, uint32_t* value);
    // How many keys have one, which bounds how many passes an exit makes.
    size_t threadLocalDestructors() const { return pthread_destructors_.size(); }

    // Everything a context had filed under a pthread key, thrown away because
    // the context is about to be a different thread. A thread that starts in a
    // recycled slot must find its keys unset, exactly as a thread that starts
    // anywhere else does. See ObjCBridge::createThread, which keeps the slot's
    // identity and calls this in the same breath.
    void forgetThreadLocals(uint32_t context) {
        const uint64_t lo = static_cast<uint64_t>(context) << 32;
        pthread_values_.erase(pthread_values_.lower_bound(lo),
                              pthread_values_.lower_bound(lo + (1ull << 32)));
    }

    // Where the guest is to carry on, when that is not the instruction after
    // the call. Only longjmp asks: every other shim answers its caller, and the
    // dispatcher's own `pc = lr` is the whole of what they need.
    uint32_t takeResume() {
        uint32_t at = resume_;
        resume_ = 0;
        return at;
    }

    // A host framework raised where the guest has frames that may catch it.
    //
    // A guest of this era uses @catch as control flow, and a raise from
    // Foundation is one it wrote a handler for as readily as one of its own.
    // Muneris broadcasts a lifecycle selector to every plugin conforming to a
    // protocol and lets +[NSInvocation invocationWithMethodSignature:nil]
    // raise for each plugin that does not implement it; the executor catches
    // NSException and moves to the next plugin. That is how a shipped app skips
    // a plugin, and without this the first one ends the whole launch.
    //
    // `obj` is the guest's handle for the host exception. True having landed
    // the guest in its handler, and the caller then takes takeResume(). False
    // with *err empty when no frame catches -- nothing has changed and the
    // caller reports the raise the way it always has. False with *err set for
    // a deferral to an outer run, or a chain that is not walkable.
    bool raiseHostObjCException(uint32_t obj, Interpreter& interpreter,
                                ObjCBridge& objc, std::string* err);

    // C++ exceptions as an exception_ptr holds them, and as <future>'s calls
    // do, whose states hold one in a value's place: a std::future_error made
    // and not thrown, its one reference the caller's; another reference; a
    // throw of one, which takes the caller's; a reference the less; and the
    // end of one its last handler has left. For who has the section.
    uint32_t holdFutureError(uint32_t code, Interpreter& interpreter, ObjCBridge& objc,
                             std::string* err);
    void holdException(uint32_t obj) { ++exception_ptr_refs_[obj]; }
    bool throwHeldException(uint32_t obj, Interpreter& interpreter, ObjCBridge& objc,
                            std::string* err);
    bool releaseException(uint32_t obj, ObjCBridge& objc, std::string* err);
    bool endException(uint32_t exc, ObjCBridge& objc, std::string* err);

    // An exception raised in a nested run whose handler is out here. Asked
    // wherever a framework call that re-entered the guest returns, because
    // that is the first moment the outer run's stack is the live one again.
    bool hasPendingUnwind() const {
        return unwind_session_ == session_ && pending_exc_ != 0;
    }
    bool resumePendingUnwind(Interpreter& interpreter, GuestMemory& memory, ObjCBridge& objc,
                             std::string* err);
    // Everything the abandoned run registered and never unregistered. A run
    // that stops part way through leaves its frames on the chain -- the guest
    // code that would have popped them is exactly what did not run -- and the
    // next unwind walks into them.
    void dropUnwindFrames(uint32_t slice, GuestMemory& memory);

    // How many times this condition variable has been signalled. A guest
    // thread's wait is "park on the trap and re-enter until the count moves"
    // rather than a block inside the shim -- see ObjCBridge::dispatch.
    uint64_t condGeneration(uint32_t cond) const {
        auto it = cond_gen_.find(cond);
        return it == cond_gen_.end() ? 0 : it->second;
    }
    // How many signals and broadcasts there have been to any condition
    // variable at all. An atomic, unlike the map above, because a parked
    // hosted thread asks it from outside the bridge: see
    // ObjCBridge::parkHostedThread.
    uint64_t condSignals() const {
        return cond_signals_.load(std::memory_order_acquire);
    }
    // The same count for the conditions that share one of a few dozen cells
    // with this one, which is what a parked waiter listens to. The count
    // above moves for every signal in the process: a guest that posts a
    // semaphore of its own -- a mutex and a condition -- a hundred and eighty
    // thousand times a second had every thread parked on some *other*
    // condition back round its trap eighty thousand times a second, each
    // round a wait for the bridge's section, to find its own generation where
    // it left it. A cell rather than the generation itself because the park
    // reads it from outside the bridge, where the map cannot be read; two
    // conditions in one cell wake each other's waiters for nothing, as every
    // pair used to.
    uint64_t condSignalsNear(uint32_t cond) const {
        return cond_cells_[condCell(cond)].load(std::memory_order_acquire);
    }
    // The scheduling a pthread_attr_t was given, for the pthread_create that
    // is handed it. Nothing else of an attribute is kept but its detach
    // state -- a stack size changes nothing a guest thread here does -- but
    // a policy and a priority are what the thread is made with, and on the
    // one core of a device of the day they decided who ran. See
    // ObjCBridge::rtWait.
    // `inherit` is PTHREAD_INHERIT_SCHED (1), an attribute's default, under
    // which the new thread takes its maker's scheduling and the two fields
    // beside it mean nothing, or PTHREAD_EXPLICIT_SCHED (2). False for an
    // attribute nothing was ever set on, or for none.
    //
    // `detach` is the attribute's detach state beside them,
    // PTHREAD_CREATE_JOINABLE (1) or PTHREAD_CREATE_DETACHED (2): whether
    // the thread made with it is owed a pthread_join. See
    // ObjCBridge::GuestThread::joinable.
    struct SchedAttr {
        int32_t policy = 1 /* SCHED_OTHER */, priority = 31, inherit = 1;
        int32_t detach = 1 /* PTHREAD_CREATE_JOINABLE */;
    };
    bool schedAttr(uint32_t attr, SchedAttr* out) const {
        auto it = sched_attrs_.find(attr);
        if (it == sched_attrs_.end()) return false;
        *out = it->second;
        return true;
    }

    // Mach semaphores, held here because this is where the guest's other
    // synchronisation lives, but waited on from the ObjC bridge: a wait that
    // cannot be satisfied has to park the thread, and only that side knows
    // which thread is running and how to leave it parked on its trap.
    uint32_t semaphoreCreate(int32_t value) {
        uint32_t port = next_semaphore_++;
        semaphores_[port] = value;
        return port;
    }
    // The same count under a key the caller chose rather than the next port
    // number. A dispatch semaphore is a *pointer* as far as the guest is
    // concerned -- it stores one in an ivar, tests it against null and hands
    // it back -- so its handle is a guest cell, and the count has to be
    // findable by that cell rather than by a port this side invented. See
    // ObjCBridge's _dispatch_semaphore_create.
    void semaphoreCreateAt(uint32_t token, int32_t value) {
        semaphores_[token] = value;
    }
    bool semaphoreKnown(uint32_t port) const { return semaphores_.count(port) != 0; }
    // For the thread report only: what a waiter would find if it looked now.
    int32_t semaphoreValue(uint32_t port) const {
        auto it = semaphores_.find(port);
        return it == semaphores_.end() ? 0 : it->second;
    }
    void semaphoreDestroy(uint32_t port) {
        // A waiter parked on it goes round its trap and is told it is gone.
        if (semaphores_.erase(port))
            sem_cells_[semCell(port)].fetch_add(1, std::memory_order_seq_cst);
    }
    void semaphorePost(uint32_t port) {
        auto it = semaphores_.find(port);
        if (it != semaphores_.end()) {
            ++it->second;
            ++semaphore_posts_[port];
            sem_cells_[semCell(port)].fetch_add(1, std::memory_order_seq_cst);
        }
    }
    // Posts made to this semaphore or to one sharing its cell of a small
    // table, which is what a thread parked on it listens for: the counts
    // themselves are a map only the bridge's section may read, and a park is
    // outside it. Two semaphores in one cell wake each other's waiter for
    // nothing, as a condition's cell does; see condSignalsNear.
    uint64_t semaphorePostsNear(uint32_t port) const {
        return sem_cells_[semCell(port)].load(std::memory_order_seq_cst);
    }
    // Takes one if there is one, and says whether it did.
    bool semaphoreTake(uint32_t port) {
        auto it = semaphores_.find(port);
        if (it == semaphores_.end() || it->second <= 0) return false;
        --it->second;
        return true;
    }
    // Takes one whether or not there was one to take, leaving the count below
    // zero. For the one wait that is allowed to give up -- the main context's,
    // which cannot park -- because the guest walks into its critical section
    // regardless of what the wait answered and signals on the way out. A
    // give-up that did not charge itself would hand that signal back as a
    // spare count, and a semaphore used as a mutex would let everybody in for
    // the rest of the run.
    void semaphoreCharge(uint32_t port) {
        auto it = semaphores_.find(port);
        if (it != semaphores_.end()) --it->second;
    }
    size_t semaphoreCount() const { return semaphores_.size(); }

    // POSIX named semaphores, over those same counts. The name is what is
    // remembered because it is the whole difference from sem_init: one name is
    // one semaphore however many times it is opened, and a sem_open that
    // ignored it would hand two openers two counts that never post to each
    // other.
    //
    // O_EXCL is answered rather than ignored, and that is load-bearing.
    // FMOD_OS_Semaphore_Create names its semaphore after
    // FMOD_OS_Time_GetNs, whose value moves in steps of 256 ns here, and it
    // creates the file thread's semaphore and the File's own back to back --
    // close enough to land in one step. Measured: two creates of
    // "org.fmod.sem-a7599000" in a row. Handing the second opener the first's
    // port makes one semaphore out of two, and the guest then wedges at 100%
    // CPU, the file thread parked on the same port the main context is waiting
    // on. Failing is not a dead end for the caller: FMOD tests for SEM_FAILED
    // and branches back to re-read the clock and try a new name, which is
    // exactly what real POSIX asks of it. Returns 0 -- never a live port --
    // when the open must fail.
    uint32_t semaphoreOpen(const std::string& name, int32_t oflag, int32_t value) {
        const bool exists = named_semaphores_.count(name) != 0;
        if (exists) {
            // Creating exclusively over a name that is still linked is EEXIST;
            // any other open of it names the semaphore already there.
            if ((oflag & O_CREAT) && (oflag & O_EXCL)) return 0;
            return named_semaphores_[name];
        }
        if (!(oflag & O_CREAT)) return 0;  // ENOENT
        uint32_t port = semaphoreCreate(value);
        named_semaphores_[name] = port;
        return port;
    }
    // ---- what the guest asked to be told about
    //
    // sigaction and signal used to answer success and remember nothing, which
    // is the same to the guest as "installed" and not the same at all: a fault
    // the guest meant to catch ended the app instead.
    //
    // Two things do this and both matter. A crash reporter catches every fatal
    // signal so it can write a report and chain to whoever was there before
    // it, and a runtime that turns a null dereference into an exception does
    // it by catching SIGSEGV. A guest can have both and install handlers for
    // eleven, ten, eight, six, five, four, three and thirty, from two different
    // places, thirteen installs in all -- counted with IOS32_SIGWATCH, which
    // lifts the cap on the lines that say so.
    //
    // A conservative collector reading until it faults -- Boehm's
    // GC_find_limit -- is the third thing this would be for, and it is worth
    // saying that a guest with both is *not* it: none of those thirteen was a
    // collector's temporary handler, and the fault it died of was an ordinary
    // scan with a bound this side had given it. See the
    // pthread_get_stackaddr_np shim.
    //
    // Held here because sigaction is answered here; delivered from the ObjC
    // side, which is the only place that knows a guest run is in progress and
    // can put the handler in front of it. See ObjCBridge::deliverGuestSignal.
    struct GuestSignalHandler {
        uint32_t fn = 0;     // SIG_DFL is 0 and SIG_IGN is 1; neither is one
        uint32_t flags = 0;  // SA_SIGINFO is 0x40
    };
    //
    // What a handler is handed is what an iPhone 5 raises: SIGSEGV at a fault
    // -- a load from the null page among them, which faults for every guest
    // (setNullPageFaults), whatever it installed -- and SIGILL and SIGTRAP at
    // an instruction the processor refuses (ObjCBridge::guestSignalOf).
    void setSignalHandler(int signum, uint32_t fn, uint32_t flags) {
        signal_handlers_[signum] = {fn, flags};
    }
    GuestSignalHandler signalHandler(int signum) const {
        auto it = signal_handlers_.find(signum);
        return it == signal_handlers_.end() ? GuestSignalHandler{} : it->second;
    }
    // IOS32_SIGWATCH=1: every install, and every fault that went looking for
    // one. Both halves are needed together, which is why the switch is here
    // rather than beside either -- the install is answered in the libc bridge
    // and the delivery is decided in the ObjC one, and the question is always
    // which handler was current when the fault arrived. The refusals matter as
    // much as the deliveries: a fault that finds no handler leaves no line
    // anywhere else, and "nothing was installed" and "the guest is already in
    // its handler" are different faults with the same symptom.
    //
    // It lifts the cap of twelve on the install lines, because a guest can
    // spend all twelve before it draws anything -- Unity takes eleven, ten,
    // eight, six, four, three and thirty, and SmartBeat then installs over five
    // of those and takes a sixth. Whether a collector arms a temporary handler
    // of its own after that is exactly the question the twelfth line hides.
    static bool sigWatch() {
        static const bool on = getenv("IOS32_SIGWATCH") != nullptr;
        return on;
    }
    // errno, for a failure reported from the ObjC side: the POSIX semaphores
    // are answered there because only that side can park a thread, but the
    // cell the guest holds the address of belongs here.
    void setErrno(GuestMemory& memory, int e) {
        if (const uint32_t cell = errnoAddress(memory, true)) memory.write<int32_t>(cell, e);
    }
    // The address ___error answers: the session's errno cell, made out of the
    // guest's heap the first time it is asked for where `may_make` says the
    // caller may take from the heap, and nought otherwise until it is made.
    // The one body of ___error's arm, of every refusal's errno and of the
    // interpreter's loop (ObjCBridge::answerInLoop), which may not.
    uint32_t errnoAddress(GuestMemory& memory, bool may_make);
    // pthread_getspecific and pthread_setspecific, the one body each of the
    // arm and of the interpreter's loop: a key's value in the running
    // context's TSD array -- where TPIDRURO's reader finds it -- and, for a key
    // past it or a context with none, in pthread_values_, which only a caller
    // inside the bridge's section (`locked`) may touch; the loop is declined
    // there, false with nothing done. IOS32_TSDWATCH's lines are said here,
    // naming `lr`.
    bool getSpecific(const ObjCBridge& objc, GuestMemory& memory, uint32_t key, uint32_t lr, bool locked,
                     uint32_t* value);
    bool setSpecific(const ObjCBridge& objc, GuestMemory& memory, uint32_t key, uint32_t value, uint32_t lr,
                     bool locked);
    // Unlinking takes the *name* away and leaves the semaphore alone.
    //
    // That is what POSIX says -- "the semaphore name is removed immediately;
    // the semaphore itself is destroyed once every process that has it open
    // has closed it" -- and it is the whole of a very common idiom: open with
    // O_CREAT|O_EXCL, unlink at once, and go on using the descriptor. Unity's
    // Runtime/Threads/Semaphore.h does exactly that: destroying the semaphore
    // here left the port it had just been handed naming nothing, so every
    // sem_wait and sem_post on it answered SEM_FAILED -- "Failed to wait on a
    // semaphore" -- and the thread on the other side of the handshake was never
    // released.
    //
    // Nothing reference-counts the port afterwards, so it lives until the
    // session ends. A guest that unlinks a hundred of them leaks a hundred
    // counters of eight bytes; one that is waiting on a semaphore this side
    // has thrown away does not run at all.
    void semaphoreUnlink(const std::string& name) { named_semaphores_.erase(name); }
    // Which port a name is bound to, or zero. For the one caller that has to
    // ask before deciding whether the name can be taken back; see the sem_open
    // arm in ObjCBridge.
    uint32_t semaphoreNamed(const std::string& name) const {
        auto it = named_semaphores_.find(name);
        return it == named_semaphores_.end() ? 0 : it->second;
    }

    // ---- the libstdc++ iostreams tables, asked for at bind time
    //
    // A vtable is a data symbol, so it is bound rather than called, and the
    // binding happens in ObjCBridge before any shim here has run. These two
    // are the door: the bind loop asks whether a name is one of ours and then
    // asks for its address, exactly as it already does for the C++ exception
    // classes' vtables next door. See the iostreams block in libc_bridge.mm
    // for what is in each table and where each slot's contents were read from.
    //
    // Static, because the first half of the question is asked before anything
    // is built and from a free function that has no bridge to hand.
    static bool ownsIostreamTable(const std::string& sym);
    // Built on the first ask and never again, for the reason
    // ObjCBridge::cxxRuntimeSymbol is: the guest keeps these addresses -- a
    // vptr goes into every object of its class -- so a second copy of one
    // would be a second class as far as the guest's own dispatch is concerned.
    // `objc` is wanted only for the type_info vptr, which that side owns.
    uint32_t iostreamTable(const std::string& sym, const Loader& loader,
                           ObjCBridge& objc);

    // ---- libc++'s iostreams, which are a second library and not a second
    // spelling of the first.
    //
    // A function of its own rather than another few hundred arms in
    // LibcBridge::call's chain, because it needs its own set of field offsets
    // -- libc++ lays a streambuf and a basic_ios out differently from
    // libstdc++ -- and two sets of constants of the same names in one scope is
    // how one of them ends up read for the other. Every offset it uses was
    // read out of a guest's own armv7 slice; see the block comment above the
    // definition for which instruction gives which.
    //
    // Answers "was this one of mine": true when the name was claimed, with
    // `*ok` false if it was claimed and the shim could not carry it out.
    bool libcxxStreams(const std::string& sym, Interpreter& interpreter,
                       ObjCBridge& objc, std::string* err, bool* ok);
    // libstdc++'s wide iostreams, kept wholly in guest memory as libstdc++
    // keeps them -- the one model that can answer for a stream a guest
    // constructed inline. The same answer shape as libcxxStreams.
    bool wideIostream(const std::string& sym, Interpreter& interpreter,
                      ObjCBridge& objc, std::string* err, bool* ok);

    // ---- the standard streams, laid out rather than left as zeroes
    //
    // std::cout, std::cerr and std::clog are data imports, and an unbound one
    // is a cell of zeroes. A guest that writes to it survives that -- the
    // shims refuse a stream with no streambuf -- but a guest that ends the
    // line does not: `std::endl` is inlined, and what it inlines is "load the
    // vptr, take the word three in front of it, add that to this". A null
    // vptr makes that a read at -12, which is a fault that kills the thread it
    // is on. A camera-tracking SDK can log to std::cerr from the thread carrying
    // camera frames, and that is the thread it kills.
    //
    // So the cell is laid out as a real ostream: a vptr of this side's with
    // the virtual-base offset in front of it, and a basic_ios behind. What
    // goes in has nowhere to be printed on a phone, so it goes to the host's
    // log -- which is also the only place a guest's own diagnostics have ever
    // been readable from here.
    static constexpr uint32_t kGuestStreamCell = 8 + 136;  // head + basic_ios
    // The wide ones: an istream's head of eight and a wide basic_ios of 140.
    static constexpr uint32_t kGuestWideStreamCell = 8 + 140;
    // wcout, wcerr, wclog and wcin (0..3) at `addr`. See wideIostream.
    void layOutWideStandardStream(uint32_t addr, int which, const Loader& loader,
                                  ObjCBridge& objc);
    // Lays one out at `addr`, with `vtable` a block of at least 16 bytes whose
    // last word this makes the vptr. `which` is 0 cout, 1 cerr, 2 clog, 3 cin.
    void layOutStandardStream(uint32_t addr, uint32_t vtable, int which);
    // Gives back every notify(3) token of the guest's, as its process's end would.
    void endNotifications();
    // libc++'s cout, cerr, wcout and clog (0..3): the ostream at `addr`, its
    // basic_ios four bytes in, and a streambuf of this side's whose characters
    // reach the log. The tables are iostreamTable's.
    void layOutLibcxxStandardStream(uint32_t addr, int which, const Loader& loader,
                                    ObjCBridge& objc);
    // Whether `self` is one of the three, for the insert path.
    int standardStreamIndex(uint32_t self) const {
        for (int i = 0; i < 3; ++i)  // cin is not written to
            if (self && self == std_streams_[i]) return i;
        return -1;
    }

    // Frames copied into the pixel mirror, and how much that cost. A copy
    // count that outruns the frame count means the guest is locking the same
    // buffer more than once a frame.
    uint64_t pixelCopies() const { return pixel_copies_; }
    uint64_t pixelBytesCopied() const { return pixel_bytes_copied_; }

    uint64_t freads() const { return freads_; }
    uint64_t freadBytes() const { return fread_bytes_; }

    // Every condition variable that has ever been signalled, with its count.
    // A variable a thread is asleep on that is missing from this has never been
    // signalled at all, which is a different bug from one that is signalled and
    // not noticed.
    std::string condSummary() const {
        std::string s = "condvars signalled:";
        if (cond_gen_.empty()) return s + " none";
        char buf[96];
        for (const auto& [addr, gen] : cond_gen_) {
            // The count, and then who is doing the signalling and how often.
            //
            // A guest that paces itself signals a condition variable on a
            // clock, and what the pace actually comes out at is the whole
            // question when the thing being paced is audio: CRI's decode
            // servers are woken this way, and a sixty-hertz driver that
            // manages forty produces two thirds of the audio it means to.
            // The address of the caller is what says which of the guest's
            // loops that driver is.
            auto w = cond_who_.find(addr);
            if (w == cond_who_.end() || w->second.signals < 2) {
                snprintf(buf, sizeof buf, " %#x=%llu", addr,
                         (unsigned long long)gen);
            } else {
                const double span = w->second.last - w->second.first;
                snprintf(buf, sizeof buf, " %#x=%llu(from %#x, %.1f Hz)", addr,
                         (unsigned long long)gen, w->second.pc,
                         span > 0 ? (w->second.signals - 1) / span : 0.0);
            }
            s += buf;
        }
        return s;
    }

    // Every semaphore that exists, with its count. The companion to
    // condSummary, and read for the same reason: a thread asleep on one at
    // zero is waiting for a post that has not come, while a thread asleep on
    // one that is *not here at all* is waiting on a port nothing ever made --
    // and those are different bugs with the same symptom.
    // The largest of the signal counts, which for a guest that paces itself
    // is its tick counter: every variable its driver signals moves together,
    // so any one of them counts the ticks and the largest is the one the
    // driver owns. See ObjCBridge's vsync top-up, which is a deficit against
    // this.
    uint64_t maxCondSignals() const {
        uint64_t most = 0;
        for (const auto& [addr, gen] : cond_gen_) {
            (void)addr;
            if (gen > most) most = gen;
        }
        return most;
    }

    std::string semaphoreSummary() const {
        std::string s = "semaphores:";
        if (semaphores_.empty()) return s + " none";
        char buf[64];
        for (const auto& [port, count] : semaphores_) {
            // The count now and the posts ever, which are different questions
            // and only look alike at rest: a port at zero that has been posted
            // a hundred times is working, and a port at zero that has never
            // been posted is a waiter nobody is coming for. condSummary asks
            // its half the same way.
            auto p = semaphore_posts_.find(port);
            snprintf(buf, sizeof buf, " %u=%d/%llu", port, count,
                     p == semaphore_posts_.end()
                         ? 0ull
                         : (unsigned long long)p->second);
            s += buf;
        }
        return s;
    }

    // Returns false if `sym` is not one of ours; `err` is set only for a
    // recognised call that failed. The ObjC bridge comes along because a
    // CoreVideo buffer reaches the guest as a token from its handle table,
    // the same as every other native object.
    //
    // `entry` is where in call's switch to start, from entrySection below.
    // Zero is the whole chain, which is what an unrecognised name gets and
    // what every name got before there was a switch. The default is not zero
    // but kEntryLookUp, so that a caller which never heard of any of this --
    // the harness probes, anything reaching libc without an import index --
    // gets the same speed as the trap path and exercises the same table.
    static constexpr uint16_t kEntryLookUp = 0xFFFF;
    // And an import whose one body is the library's (ios32_import_kind):
    // answered by ios32_import_answer and by no case of the switch, which has
    // no arm for it. entrySection gives it to every such name, before the
    // table and whatever IOS32_SECTIONS says, because there is no chain to
    // walk for one.
    static constexpr uint16_t kEntryRust = 0xFFFE;
    // One of libxml2's, which has a table of its own: this and the place in
    // it (XmlBridge::indexOf).
    static constexpr uint16_t kEntryXml = 0xE000;
    bool call(const std::string& sym, Interpreter& interpreter, ObjCBridge& objc,
              std::string* err, uint16_t entry = kEntryLookUp);
    // Whether an import that enters there is malloc's own family -- malloc,
    // calloc, realloc, free, the zones', operator new and delete -- or one of
    // the library's answers, which allocate nothing: a call a device's guest
    // could make without anybody else asking malloc for a block. See
    // GuestHeap::again.
    static constexpr bool leavesTheHeapToTheGuest(uint16_t entry) {
        return (entry >= 8 && entry <= 12) || entry == 148 || entry == 151 || entry == kEntryRust;
    }

    // The lowest case in call's switch that could claim this name, or 0 for a
    // name the chain does not spell out. A bisection of a generated table --
    // cheap, but not trap-path cheap: ask it once per import at load and keep
    // the answer beside the route. See the table in libc_bridge.mm for how it
    // is derived and why 0 is always a safe answer.
    //
    // IOS32_SECTIONS=0 makes it answer 0 for everything, which puts the whole
    // chain back in front of every symbol. That is the losing arm and the way
    // the two are compared: a run with it set and a run without it have to
    // answer every symbol in the corpus identically, and --bench-import over
    // the two says what the difference is worth.
    static uint16_t entrySection(const std::string& sym);

    // One step of std::_Rb_tree_increment (`next`) or _Rb_tree_decrement along
    // a libstdc++ red-black tree in guest memory: the node arrived at in
    // `*out`, or false -- and nothing written -- when the node or a link the
    // walk follows is not mapped guest memory, with the link in `*bad_at`.
    // One body for LibcBridge::call's arm and for the interpreter's loop,
    // which answers these without stopping; see Interpreter::fastImport.
    static bool rbStep(GuestMemory& memory, uint32_t node, bool next, uint32_t* out,
                       uint32_t* bad_at = nullptr);

    // Whether the chain spells this name out at all: a row in the table,
    // whatever case the row names. entrySection cannot be asked that. Its 0
    // is both "not in the table" and "in it, entering at the top", which is
    // where the compiler's own helpers are answered -- ___udivdi3, ___divsi3
    // and twenty more -- and with IOS32_SECTIONS=0 it is 0 for every name.
    // dlsym asks this, as it asks XmlBridge::answers of libxml2's names, the
    // table and not the section.
    static bool answersByName(const std::string& sym);

    // The names an image binds to libxml2.2.dylib that nothing here answers.
    // The launch asks it of an app and the libraries it brought: with none,
    // the host's libxml2 serves the app, and with one the launcher's own copy
    // is loaded for it (see Ios32Runtime setHostLibxml2:). Asked before
    // anything runs, because an app cannot be moved from one to the other.
    static void unansweredLibxml2(const Image& image, std::set<std::string>& into);

    // The guest's address of one of libxml2's variables, which an image binds
    // as data (xmlLastError, xmlIndentTreeOutput); 0 for any other name. See
    // bindDataSymbols.
    uint32_t xmlVariable(const std::string& sym, const Loader& loader);

    // What the guest finds in kCCDHRFC3526Group5, as a host pointer the
    // bridge hands out a token for: an object of this side's own, which
    // CCDHCreate is given back and takes as the one group it answers. See
    // CommonCrypto's Diffie-Hellman in libc_bridge/call_later_javascriptcore_midi.mm.
    static const void* dhGroupToken();

    // Closes what the guest opened and did not close: its streams, its
    // directory scans, its descriptors and its SQLite connections. Called from
    // ObjCBridge::shutdown, because the handles die with the session's memory
    // and everything behind them is the process's. See the definition for what
    // was still open four sessions later.
    void closeOpenFiles();

    // Descriptors for the ObjC side, which reads and writes some on the
    // guest's behalf (dispatch_io). Whether one is the guest's, by the rule
    // read and write apply; open(2) with the path read as open() reads it and
    // the result remembered as the guest's, -1 with errno set on failure; and
    // its close.
    bool guestOwnsFd(int fd) const {
        return fd >= 0 && (fd <= 2 || fds_.count(static_cast<uint32_t>(fd)) != 0 ||
                           lentToGuest(static_cast<uint32_t>(fd)));
    }
    // A descriptor a framework object of the guest's holds and has told the
    // guest about -- -[NSFileHandle fileDescriptor] -- lent to it: read,
    // write, seek and stat reach it as they reach one of the guest's own, and
    // it is never closed from here, because the object that opened it closes
    // it. See lent_.
    void lendDescriptor(int fd) {
        if (fd > 2 && !fds_.count(static_cast<uint32_t>(fd))) lent_.insert(static_cast<uint32_t>(fd));
    }
    bool lentToGuest(uint32_t fd) const { return lent_.count(fd) && lent_.stillAsHandedOver(fd); }
    int openForGuest(const std::string& path, int flags, int mode);
    void closeForGuest(int fd);

private:
    // ---- file-backed shared mappings that are copies
    //
    // A shared mapping is the file's own pages (GuestMappings::mapFile). Two
    // kinds cannot be and are copies, written back by hand: one the guest puts
    // at an address of its own with MAP_FIXED, which is a 4K page inside a 16K
    // one of the host's with somebody else beside it, and one of something the
    // host reads but will not map. What it takes to put the bytes back
    // afterwards:
    struct FileMapping {
        uint32_t addr = 0, length = 0;
        // This side's dup of the guest's descriptor, not the guest's own
        // number. A mapping outlives the descriptor it was made from -- that
        // is what POSIX promises and what Realm relies on, since it closes the
        // lock file while the mapping of it is still live -- so holding the
        // guest's number would mean writing back through a descriptor the
        // guest had closed and the host had since handed to something else.
        int fd = -1;
        uint64_t offset = 0;
        // Only for the log; F_GETPATH at map time, empty when it failed.
        std::string path;
    };
    // Writes one mapping's arena bytes back to the file behind it, clamped to
    // the file's current size so that a mapping rounded up past the end does
    // not extend the file the way a real one never would. Returns the bytes
    // written, or -1.
    long flushFileMapping(const FileMapping& m);
    // Every live one of the file `fd` names, or every live one at all when it
    // is -1. This is what a second mapping of the same file has to see: the
    // copies are independent, so the only way the bytes one holds can reach
    // another is through the file they both came from. Mappings of other
    // files have nothing to say to it.
    unsigned flushFileMappings(int fd = -1);
    // Flushes and releases the ones overlapping [addr, addr+length).
    unsigned releaseFileMappings(uint32_t addr, uint32_t length);

    // ---- C++ RTTI, for __dynamic_cast and for matching a catch
    //
    // The vptr each of the five __cxxabiv1 type_info kinds carries, learned
    // once from the addresses this side bound their vtables to. Zero until
    // the first cast or throw asks, and zero afterwards for a guest that
    // imports none of them -- which is a guest carrying its own libstdc++, and
    // one that therefore has its own __dynamic_cast and never reaches this.
    //
    // The first three are the class kinds and their order is the one
    // findSubobject and dynamicCast read; pointer and enum are here so that a catch can tell
    // "a type this cannot decide about" from "a pointer, whose adjusted
    // pointer is the value and not its address".
    //
    // A sixth is the fundamental kind (`int`, `char`, `void`): a type that
    // converts to nothing, which a catch can therefore answer "no" about
    // rather than "cannot decide".
    uint32_t rtti_vptr_[6] = {0, 0, 0, 0, 0, 0};
    // The same six for the records this side builds for the guest
    // (ObjCBridge::cxxRuntimeSymbol -- std::exception's hierarchy, and the
    // type_infos of the fundamental types and of pointers to them, which live
    // in libstdc++ and are therefore imports). A guest binds the vtable of a
    // kind only when one of its *own* type_infos is of that kind: a program
    // that throws a `char*` and catches a `void*` imports both records and,
    // having no pointer type_info of its own, not the vtable they point at.
    // Those records then carry a stand-in vtable of this side's, one per kind,
    // and its vptr is here.
    //
    // Apart from rtti_vptr_, and read only by the catch matcher: __dynamic_cast
    // refuses a guest that bound none of the class vtables by looking at
    // rtti_vptr_, and the probes put vptrs of their own into it.
    uint32_t rtti_own_vptr_[6] = {0, 0, 0, 0, 0, 0};
    bool rtti_looked_up_ = false;
    void lookUpRtti(ObjCBridge& objc);
    // Where a subobject of type `want` sits inside the object of type
    // `node_type` that begins at `node`, following public bases only.
    // `found` counts the distinct addresses that answered, so that a base
    // reached two ways -- which the standard calls ambiguous and casts to
    // null -- can be told from one that is not there at all.
    void findSubobject(GuestMemory& memory, uint32_t node, uint32_t node_type,
                       uint32_t want, int depth, uint32_t* at, int* found) const;
    // What dynamic_cast answers for the pointer `src`, whose static type is
    // `src_type`, asked for as a `dst_type`: the subobject's address, or zero.
    // `src2dst` is the compiler's hint. Not findSubobject, because a cast down
    // the object does not ask for a public path from the whole object to the
    // type wanted -- only from that one to the pointer given. See the
    // definition.
    uint32_t dynamicCast(GuestMemory& memory, uint32_t src, uint32_t src_type,
                         uint32_t dst_type, int32_t src2dst) const;
    // Whether a catch naming `want` takes an exception of type `have` thrown
    // as the object at `obj`, and what the handler's reference then points at.
    //
    // Three answers, not two: 1 catches, 0 does not, and -1 is a pair this
    // cannot decide. The third exists because the two mistakes are not
    // symmetric. A catch wrongly refused sends the exception past the frame
    // that should have had it and out of the last frame, where it ends the
    // process -- somewhere with no relation to the type that was not
    // understood. So -1 is reported where it happens instead.
    int cxxCatchAt(GuestMemory& memory, uint32_t have, uint32_t want, uint32_t obj,
                   uint32_t* at) const;
    // The same question for two different pointer type_infos: qualifiers,
    // `void*`, and pointer-to-derived caught as pointer-to-base. `*at` is the
    // thrown pointer's value on the way in and the converted one on the way
    // out.
    int cxxPointerCatch(GuestMemory& memory, uint32_t have, uint32_t want,
                        uint32_t* at) const;
public:
    // For m32run --ehcatch and --dyncast, and nothing a session calls. A probe that builds
    // type_infos of its own has to say which vptr means which kind, because
    // the kinds are otherwise learned from the vtables the staged guest
    // happens to import -- and none of the staged ones imports the pointer
    // kind's, so no catch of a pointer could be asked about at all. After the
    // ordinary look-up, so that the first throw does not put the guest's
    // answers back over these.
    void setRttiVptrForProbe(ObjCBridge& objc, int kind, uint32_t vptr) {
        lookUpRtti(objc);
        if (kind >= 0 && kind < 5) rtti_vptr_[kind] = vptr;
    }
    // Said by ObjCBridge::cxxRuntimeSymbol when it gives its records a
    // stand-in vtable for a kind: 0 class, 1 single inheritance, 3 pointer,
    // 5 fundamental -- rtti_vptr_'s order. See rtti_own_vptr_.
    void setOwnRttiVptr(int kind, uint32_t vptr) {
        if (kind >= 0 && kind < 6) rtti_own_vptr_[kind] = vptr;
    }
private:
    // The stand-in personality routine: which of a frame's catches, if any,
    // takes the exception in flight, and where the frame resumes. A member
    // rather than a file-local function because deciding a C++ catch is a walk
    // of the RTTI graph above.
    uint32_t sjljPersonality(GuestMemory& memory, ObjCBridge& objc, uint32_t action,
                             uint32_t exc, uint32_t fc, std::string* err);

    // Databases and prepared statements, ranges apart for the same reason: the
    // guest passes both around as opaque pointers and nothing in one tells it
    // from the other, so the only place the mistake can be caught is here.
    static constexpr uint32_t kSqliteDbBase = 0xF1002000u;
    static constexpr uint32_t kSqliteStmtBase = 0xF1010000u;
    // And the two a user-defined SQL function is handed, which differ from the
    // pair above in how long they are worth anything: a connection lives until
    // the guest closes it, whereas a context and its arguments are SQLite's own
    // stack for the length of one call and are nothing at all afterwards. So
    // these are registered on the way into a callback and dropped on the way
    // out, and a handle the guest stashed and came back to later resolves to
    // nothing rather than to memory SQLite has moved on from.
    static constexpr uint32_t kSqliteCtxBase = 0xF1020000u;
    static constexpr uint32_t kSqliteValueBase = 0xF1030000u;
    // Incremental blob handles, in a range of their own.
    static constexpr uint32_t kSqliteBlobBase = 0xF1050000u;
    std::vector<void*> sqlite_blobs_;
    // sqlite3_backup handles, in a range of their own.
    static constexpr uint32_t kSqliteBackupBase = 0xF1040000u;

    // The guest's memory, for the few things that have to reach it outside a
    // call -- closeOpenFiles flushing a mapping the guest never unmapped.
    GuestMemory* memory_ = nullptr;
    GuestHeap heap_;
    GuestMappings mappings_;
    MachExceptions mach_exceptions_;
    // Live file-backed shared mappings, in the order they were made.
    std::vector<FileMapping> file_maps_;
    std::vector<FILE*> files_;
    std::vector<DIR*> dirs_;
    // Each stream's listing as the device's volume gave it, slot for slot
    // with dirs_: read whole at the first readdir and again after a
    // rewinddir, and handed out from `next`. See hfsListing.
    struct DirListing {
        bool read = false;
        size_t next = 0;
        std::vector<HfsDirEntry> entries;
    };
    std::vector<DirListing> dir_lists_;
    // The single struct dirent readdir keeps rewriting, as the real one does:
    // its caller is given a pointer into the DIR, not something it owns.
    uint32_t dirent_cell_ = 0;
    // getpwuid's and getgrgid's own storage, overwritten by the next call as
    // the real one's is. See the account database.
    uint32_t passwd_cell_ = 0, group_cell_ = 0;
    // basename's, dirname's and localeconv's own storage; and the mask umask
    // keeps for the guest instead of setting it on the launcher.
    uint32_t basename_cell_ = 0, dirname_cell_ = 0, lconv_cell_ = 0;
    // setlocale's six categories, LC_COLLATE to LC_MESSAGES as bits 0 to 5:
    // set where the category is "POSIX" rather than "C", the only two names
    // iOS 9 took. See the shim.
    uint8_t locale_posix_ = 0;
    uint32_t guest_umask_ = 022;
    // std::thread's thread-local slot: one pthread key, made the first time.
    uint32_t thread_local_data_ = 0;
    // What sqlite3_mprintf handed out, which sqlite3_free gives back; and
    // the blocks sqlite3_get_table answered, which sqlite3_free_table does.
    std::unordered_set<uint32_t> sqlite_printed_;
    std::unordered_set<uint32_t> sqlite_tables_;
    // Mach semaphores, by the port name the guest was given. Counts rather
    // than host semaphores because a guest thread waits by parking on its
    // trap, and the main context must never block in a shim; see the shim.
    std::map<uint32_t, int32_t> semaphores_;
    uint32_t next_semaphore_ = 1;
    // Names bound by sem_open until sem_unlink takes them back; the counts
    // themselves live in semaphores_ above.
    std::map<std::string, uint32_t> named_semaphores_;
    uint64_t mmaps_ = 0;
    // sbrk's break, in a span of the mmap arena set aside for it the first time
    // it is asked: [sbrk_base_, sbrk_end_), of which [sbrk_base_, sbrk_brk_) is
    // the guest's. See the shim.
    uint32_t sbrk_base_ = 0, sbrk_brk_ = 0, sbrk_end_ = 0;
    // Strings handed out by value and kept by their callers -- strerror's
    // message, setlocale's name. One cell per distinct answer, never taken
    // back, because the pointer outlives the call that produced it.
    std::map<std::string, uint32_t> string_cells_;
    // What dlerror() would say about the last dlopen or dlsym, and the guest
    // address it has been handed at, which stays valid until the next failure.
    std::string dl_error_;
    uint32_t dl_error_cell_ = 0;
    void setDlError(std::string why);
    // The app's own libraries as dlopen has them, by their place in
    // Loader::images(). See libc_bridge/own_libraries.mm.
    struct OwnLibrary {
        std::string file;      // in the bundle; empty for one that was not the app's
        int opens = 0;         // dlopens not yet undone by a dlclose
        bool everyones = false;  // opened RTLD_GLOBAL: dlsym finds what it exports by any handle
        bool stays = false;    // holds classes, or was opened RTLD_NODELETE: never let go of
        bool was_let_go = false;
        // Its writable segments before its first initialiser ran, without the
        // zeros they end in: what a second opening of one let go of begins with.
        struct Segment {
            uint32_t at = 0, size = 0;
            std::vector<uint8_t> bytes;
        };
        std::vector<Segment> as_loaded;
        // What it asked to have run as it goes, by __cxa_atexit or atexit.
        std::vector<std::pair<uint32_t, uint32_t>> at_exit;
        bool isLoaded() const { return opens || (stays && !as_loaded.empty()); }
    };
    std::vector<OwnLibrary> own_libraries_;
    // Handles: this and the library's place. Below every other value dlopen
    // answers with and above every address.
    static constexpr uint32_t kOwnLibraryHandle = 0xFFFFFC00u;
    size_t ownLibraryOfHandle(uint32_t handle) const {
        const uint32_t at = handle - kOwnLibraryHandle;
        return at < own_libraries_.size() && at < 0x300u ? at : 0;
    }
    size_t ownLibraryNamed(const std::string& path, uint32_t caller, const Loader& loader) const;
    size_t ownLibraryHolding(uint32_t addr, const Loader& loader) const;
    // Whether dlsym may find what images()[k] exports by a handle that is not
    // its own.
    bool ownLibraryIsSeen(size_t k, const Loader& loader) const {
        return k < loader.firstLater() ||
               (k < own_libraries_.size() && own_libraries_[k].isLoaded() && own_libraries_[k].everyones);
    }
    uint32_t ownLibraryExport(size_t k, const std::string& name, const Loader& loader,
                              std::vector<size_t>* asked = nullptr) const;
    void openOwnLibrary(size_t k, Interpreter& interpreter, ObjCBridge& objc);
    void closeOwnLibrary(size_t k, Interpreter& interpreter, ObjCBridge& objc);
    // Whether a function handed to atexit is a library's to run as it goes.
    void ownLibraryRunsAtItsEnd(uint32_t fn, uint32_t arg, const Loader& loader);
    // Descriptors opened on the guest's behalf. The number handed over is the
    // host's own -- there is nothing in an integer to translate -- but only
    // the ones in here are acted on, so a descriptor the guest arrived at by
    // accident cannot close a file the launcher is holding.
    //
    // Each one is kept with what it named when it was handed over. The guest
    // can give a descriptor to a framework that closes it where nothing here
    // sees: it opens a file, wraps the number in an NSFileHandle and sends it
    // -closeFile. The number stays listed, the kernel hands it to something of
    // the launcher's, and a sweep at the end of the session that closed it
    // would close that -- a descriptor SQLite had guarded, once, so the kernel
    // ended the process (EXC_GUARD). The sweep closes only a number that still
    // names what the guest was given.
    class GuestDescriptors {
    public:
        void insert(uint32_t fd);
        size_t erase(uint32_t fd) { return ids_.erase(fd); }
        size_t count(uint32_t fd) const { return ids_.count(fd); }
        void clear() { ids_.clear(); }
        // Whether `fd` is open and names the file, socket or pipe it named
        // when it was handed to the guest.
        bool stillAsHandedOver(uint32_t fd) const;
        template <class F>
        void forEach(F&& f) const {
            for (const auto& [fd, id] : ids_) f(fd);
        }

    private:
        struct Identity {
            uint64_t dev = 0, ino = 0;
            uint32_t type = 0;
            bool known = false;
        };
        static Identity identify(uint32_t fd);
        std::unordered_map<uint32_t, Identity> ids_;
    };
    GuestDescriptors fds_;
    // The notify(3) tokens the guest was given, each with the descriptor it
    // writes to, or -1.
    std::unordered_map<int, int> notify_tokens_;
    // Descriptors lent to the guest by a framework object that owns them; see
    // lendDescriptor. Kept apart from fds_ because they are not the guest's to
    // close: the end of the session forgets them and closes nothing, as a
    // guest's close() forgets one and leaves it to its owner. The identity is
    // checked at each use, so a number the owner closed and the kernel gave to
    // something of the launcher's is not reached through an old loan.
    GuestDescriptors lent_;
    // What the guest believes about a descriptor of its own that is a socket.
    // Sockets are in fds_ as well -- they are descriptors and close, read,
    // write, fcntl and select all reach them by number -- and this holds the
    // two facts the number cannot carry.
    //
    // `blocking` is the guest's view and not the host's. Every socket this
    // side opens is O_NONBLOCK underneath from birth, because a host call that
    // really blocks holds the guest turn and the bridge across a wait only the
    // network can end; a guest that never asked for O_NONBLOCK gets the wait
    // put back around the call instead, where it can be given up. So F_SETFL
    // writes here and F_GETFL answers from here.
    //
    // The timeouts are the guest's own SO_RCVTIMEO and SO_SNDTIMEO, and they
    // start at kSocketTimeoutSeconds rather than at zero: a socket with no
    // timeout at all is one this side would have to wait on for ever, and the
    // wait is inside a shim. See the shims for what that default buys.
    struct GuestSocket {
        bool blocking = true;
        double rcvtimeo = 0.0, sndtimeo = 0.0;
    };
    std::unordered_map<uint32_t, GuestSocket> sockets_;
    // Head of an addrinfo chain handed to getaddrinfo -> every block that went
    // into building it, for the same reason ifaddr_lists_ below exists: the
    // guest gives freeaddrinfo only the head and the links behind it are guest
    // memory the guest could have moved.
    std::map<uint32_t, std::vector<uint32_t>> addrinfo_lists_;
    // gethostbyname's answer, which the real one hands back out of storage of
    // its own that the next call overwrites. The blocks behind it -- the name,
    // the alias vector, the address vector and the addresses -- are freed and
    // built again on each call, which is the same promise.
    uint32_t hostent_cell_ = 0;
    std::vector<uint32_t> hostent_blocks_;
    // Where the resolver's own error code lives, for the same reason
    // errno_cell_ does: h_errno is a macro over the address __h_errno()
    // answers, and the guest keeps that address.
    uint32_t h_errno_cell_ = 0;
    // guest std::ifstream address -> the host stream shadowing it
    std::map<uint32_t, FILE*> streams_;
    // A FILE closed through the stream's filebuf rather than through the
    // stream: whatever streams_ entry shares it is emptied, so the session's
    // end does not fclose it a second time. See closeOpenFiles.
    void forgetStreamFile(FILE* f) {
        if (!f) return;
        for (auto& entry : streams_)
            if (entry.second == f) entry.second = nullptr;
    }
    // Stand-in vtable for guest ifstream objects; see the constructor shim.
    // One per direction, because the two carry different destructors. See
    // openFileStream. [2] and [3] are fstream's: basic_ios at `this`, and the
    // laid-out stream's. Four more for the same under the other compiler's
    // layout, whose virtual-base offsets differ; see fileStreamLayout.
    uint32_t stream_vtable_[8] = {0, 0, 0, 0, 0, 0, 0, 0};
    // Which layout this guest's file streams have: -1 not yet asked, 0
    // clang's, 1 gcc's. See fileStreamLayout in libc_bridge.mm.
    int stream_layout_ = -1;
    int fileStreamLayout(ObjCBridge& objc);
    // libstdc++'s classic locale::_Impl, made the first time it is asked for;
    // and the locale a constructed basic_ios has, for each arm that constructs
    // one, written only inside the `room` the caller knows it has. See the
    // definitions.
    uint32_t classicLocaleImpl(Interpreter& interpreter, ObjCBridge& objc, std::string* err);
    void seatIosLocale(Interpreter& interpreter, ObjCBridge& objc, std::string* err, uint32_t ios,
                       uint32_t room);
    // ---- libstdc++ iostreams
    //
    // What a string stream's characters are, kept on this side. See the
    // iostreams block in libc_bridge.mm: the guest object carries a real
    // vtable and libstdc++'s field layout, but all six of basic_streambuf's
    // buffer pointers are left zero so that every inlined operation falls
    // through to a virtual this side answers, and nothing has to keep a guest
    // buffer and this string in step.
    struct CxxStreamBuf {
        std::string text;
        // Read and write heads, as offsets into `text`. Separate because a
        // stringstream has both and they move independently -- ios::ate moves
        // only the write head, seekg only the read one.
        size_t gpos = 0, ppos = 0;
        uint32_t mode = 0;  // _Ios_Openmode, as the guest passed it
        // For a filebuf rather than a stringbuf: the host file behind it.
        FILE* file = nullptr;
        // A filebuf, whether or not anything is open on it yet -- which is
        // what tells a closed one from a stringbuf with no characters.
        bool is_file = false;
    };
    // streambuf subobject address -> its characters.
    std::map<uint32_t, CxxStreamBuf> cxx_bufs_;
    // funopen's streams: the guest's cookie and its four callbacks, which the
    // host FILE* reaches through the record. Kept for the session -- the
    // stream may outlive any one call, and the host closes it at the end.
    struct GuestFunopen {
        LibcBridge* self = nullptr;
        ObjCBridge* objc = nullptr;
        uint32_t cookie = 0, readfn = 0, writefn = 0, seekfn = 0, closefn = 0;
    };
    std::deque<GuestFunopen> funopens_;
    // A wide file stream's host file, by its filebuf's address. Everything
    // else a wide stream has lives in its own guest memory; see wideIostream.
    struct WideFile {
        FILE* f = nullptr;
        uint32_t mode = 0;
        uint32_t buf = 0;  // the get area: a run of the file, a character a byte
    };
    std::map<uint32_t, WideFile> wide_files_;
    // wcout, wcerr and wclog's buffers, and the line each is composing.
    uint32_t wide_std_bufs_[3] = {0, 0, 0};
    std::string wide_std_line_[3];
    // basic_ios subobject address -> the streambuf init() tied to it. Kept
    // here as well as written into the guest's _M_streambuf field so that the
    // link never depends on this side having got that field's offset right.
    std::map<uint32_t, uint32_t> cxx_ios_buf_;
    // ios_base::sync_with_stdio's setting, which starts on.
    bool cxx_sync_with_stdio_ = true;
    // The tables above, by symbol. One copy of each for the session.
    std::map<std::string, uint32_t> cxx_iostream_tables_;
    // libstdc++'s classic locale: its _Impl, a cell holding a locale that
    // names it (what locale::classic() returns a reference to), and the count
    // locale::id::_M_id hands indices out of. See the table builder.
    uint32_t gnu_classic_impl_ = 0, gnu_classic_cell_ = 0, gnu_locale_ids_ = 0;
    // Every locale::_Impl this side has built and not yet taken apart, by
    // address: the only words a locale's reference count is kept in. And
    // whether a word that is none of them has been reported this session.
    std::unordered_set<uint32_t> gnu_impls_;
    bool gnu_locale_refused_ = false;
    // What std::set_unexpected was last given, which it hands back.
    uint32_t unexpected_handler_ = 0;
    // libc++'s locales: the classic __imp, the one locale::global last set, a
    // cell holding the classic one for locale::classic() to hand out, and the
    // count locale::id::__get draws indices from. ios_base::xalloc's count.
    uint32_t cxx_classic_impl_ = 0, cxx_global_impl_ = 0, cxx_classic_cell_ = 0;
    uint32_t cxx_locale_ids_ = 0, cxx_xalloc_ = 0;
    // libc++'s standard streams' buffers, by address, and the line each is
    // composing: 0 cout, 1 cerr, 2 wcout, 3 clog.
    std::map<uint32_t, int> cxx_std_bufs_;
    std::string cxx_std_line_[4];
    // random_shuffle's default generator, which libc++ keeps as one mt19937.
    std::mt19937 cxx_rs_engine_;
    // Cells for strings a libc function hands out as its own: getlogin's,
    // zError's per code, sqlite3_sql's per statement.
    std::map<std::string, uint32_t> libc_text_cells_;
    // <aio.h>'s outcomes by control block: the byte count and the errno of a
    // request that was carried out when it was made, until aio_return reads it.
    std::map<uint32_t, std::pair<int32_t, int>> aio_results_;
    // libgcc's key manager's process-wide pointers, by key.
    std::map<uint32_t, uint32_t> keymgr_;
    // The guest-heap copies of audio CMSampleBufferGetAudioBufferList... gave
    // out, the oldest freed as a ninth is made.
    std::array<uint32_t, 8> cm_audio_copies_{};
    uint32_t cm_audio_next_ = 0;
    // An IOSurface's bytes as the guest sees them, and how it last locked it.
    struct IoSurfaceMirror {
        uint32_t at = 0;
        bool locked = false;
        bool read_only = false;
    };
    std::unordered_map<const void*, IoSurfaceMirror> io_surfaces_;
public:
    // The mirror of a surface that has gone; see ObjCBridge::dropRecordsOfTheGone.
    void forgetSurface(const void* surface) {
        if (io_surfaces_.empty()) return;
        const auto it = io_surfaces_.find(surface);
        if (it == io_surfaces_.end()) return;
        heap_.free(it->second.at);
        io_surfaces_.erase(it);
    }
private:
    // ICU break iterators, by handle, each with the copy of the text ICU is
    // left pointing into -- the arrangement uregex_setText's has.
    static constexpr uint32_t kIcuBreakBase = 0xF1009000u;
    struct IcuBreak {
        void* bi = nullptr;
        std::vector<uint16_t> text;
    };
    std::vector<IcuBreak*> icu_breaks_;
    // ICU bidi objects the same way: the paragraph's text is ICU's to keep
    // pointing into while it is set.
    static constexpr uint32_t kIcuBidiBase = 0xF100A000u;
    std::vector<IcuBreak*> icu_bidis_;
    // CommonCrypto's Diffie-Hellman keys, each by the token CCDHCreate handed
    // out for it: the private key, big-endian, nought until the first
    // CCDHGenerateKey as CommonCrypto's own is. Only these are released, and
    // whatever the guest never released goes with the session, cleared.
    struct DhKey {
        std::array<uint8_t, 192> private_key{};
    };
    std::unordered_set<DhKey*> dh_keys_;
    // bzip2 streams by the guest's bz_stream: the host's own, whose pointers
    // are aimed at the guest's buffers for the length of each call.
    std::unordered_map<uint32_t, void*> bz_streams_;
    std::unordered_set<uint32_t> bz_compressing_;  // which of those compress
    // bzip2's BZFILEs, by the guest token that stands for each.
    std::unordered_map<uint32_t, void*> bz_files_;
    // How long the digest of each streamed HMAC is, by the guest's context:
    // CCHmacFinal is told nothing but the context and where to write, and
    // the caller's buffer is sized for the algorithm it chose at
    // CCHmacInit. See case 123 in libc_bridge.mm.
    std::unordered_map<uint32_t, uint32_t> hmac_digest_len_;
    // DNS-SD queries by the guest's handle, each with its reply callback and
    // context, entered from DNSServiceProcessResult.
    struct DnsQuery {
        LibcBridge* self = nullptr;
        ObjCBridge* objc = nullptr;
        void* ref = nullptr;  // DNSServiceRef
        uint32_t fn = 0, context = 0, handle = 0;
        // A browse for a type the system would refuse (bonjour_types.h,
        // bonjourSearchFindsNobody) has no ref: a pair of sockets instead,
        // the first of them the guest's, which never has anything to read.
        int nobody[2] = {-1, -1};
        int socket() const;
        void letGo();
    };
    std::vector<DnsQuery*> dns_queries_;
    // A VideoToolbox compression session's output, which VideoToolbox makes
    // on its own thread: queued there and handed to the guest's callback
    // from inside the guest's own encode or complete call.
    struct VtEncoder {
        void* session = nullptr;
        uint32_t fn = 0, refcon = 0;
        std::mutex lock;
        struct Out {
            uint32_t frame_refcon;
            int32_t status;
            uint32_t flags;
            void* sample;  // CMSampleBufferRef, retained
        };
        std::vector<Out> pending;
    };
    std::deque<VtEncoder> vt_encoders_;
    // fts walks by handle, each with the guest mirrors of the entries it has
    // answered with -- kept for the walk, as fts keeps its own, so that what
    // the guest wrote into fts_number at a directory's preorder visit is
    // still there at its postorder one.
    struct FtsWalk {
        void* fts = nullptr;  // FTS*
        std::unordered_map<const void*, uint32_t> entries;
        std::vector<uint32_t> blocks;
    };
    std::vector<FtsWalk*> fts_walks_;
    static constexpr uint32_t kFtsBase = 0xF100C000u;
    static constexpr uint32_t kDnsQueryBase = 0xF100B000u;
    // os_log's handles, one cell per subsystem and category.
    std::map<std::string, uint32_t> os_logs_;
    // exception_ptr's owners of each thrown object, by the object's address.
    // GCC 4.2's __cxa_exception has no count of its own, and an object an
    // exception_ptr still holds must outlive the catch that last handled it.
    std::map<uint32_t, uint32_t> exception_ptr_refs_;
    // The one std::__1::__sp_mut every atomic shared_ptr operation is handed.
    // libc++ hands out one of sixteen, chosen by hashing the pointer; this
    // side hands out the same one for every pointer, because locking it is
    // nothing here -- see the shim, and the std::mutex decision it follows.
    uint32_t sp_mut_ = 0;
    // The two handlers std::set_new_handler and std::set_terminate remember.
    // Kept so that the call can answer with the previous one, which is what
    // those functions are for; nothing on this side ever branches to either.
    // See the shims for why that is a difference the guest can only notice in
    // the loud direction.
    uint32_t new_handler_ = 0;
    uint32_t terminate_handler_ = 0;
    // The fixed strings std::exception::what() and std::bad_alloc::what()
    // answer with, in guest memory. One copy each for the session: what()
    // promises a pointer that outlives the call, and a fresh allocation per
    // call would leak one every time a guest logged the same exception.
    std::map<std::string, uint32_t> cxx_what_;
    // pthread_key_create hands these out in order; the value behind one is
    // kept per guest context, which is what makes it thread-local at all. The
    // map key is the context's identity in the high word and the pthread key
    // in the low one -- see the shim, and the fault that came of sharing them.
    uint32_t pthread_keys_ = 0;
    std::map<uint64_t, uint32_t> pthread_values_;
    // The destructor each key was made with, where it was given one: a guest
    // function of one argument, run for a thread's non-null value when that
    // thread ends. See takeThreadLocalDestructor.
    std::map<uint32_t, uint32_t> pthread_destructors_;
    // The struct tm localtime and gmtime hand back a pointer to; one cell,
    // rewritten each call, which is what the real ones do too.
    uint32_t tm_cell_ = 0;
    // The zone the guest converts in: the one its TZ names, read apart from
    // the process's, or the process's own while it names none. Read again
    // when the guest's TZ is not what it was, and at each tzset. See
    // libc_bridge/guest_time.mm and ios32/guest_time_zone.h.
    struct GuestZone;
    std::shared_ptr<GuestZone> guest_zone_;
    const GuestZone& guestZone();
    // Each abbreviation a tm_zone or tzname has pointed the guest at, put in
    // guest memory once: the C library's own names stay where they are, and
    // a guest keeps the pointer.
    std::map<std::string, uint32_t> zone_names_;
    uint32_t zoneName(const std::string& abbr);
    // localtime and mktime in the guest's zone; mktime's answer is false
    // where there is none (and *t is then -1).
    bool guestLocaltime(int64_t t, tz::Tm* out);
    bool guestMktime(tz::Tm* tm, int64_t* t);
    // struct tm at a guest address: nine ints, then tm_gmtoff and tm_zone,
    // whose pointer *zone_at is given (0 for none, or where the tm stops
    // short of it).
    bool readGuestTm(uint32_t at, tz::Tm* out, uint32_t* zone_at);
    void writeGuestTm(uint32_t at, const tz::Tm& tm);
    // A strftime format with the conversions that read a zone -- %Z, %z, %s
    // and %+ -- written out as the guest's libc writes them from this tm, so
    // that the host's strftime has nothing left of its own zone to read.
    std::string guestTimeFormat(const std::string& fmt, const tz::Tm& tm, uint32_t zone_at);
    // strptime as the guest's libc read text: where the text stopped, or
    // nullptr where the format did not match.
    const char* guestStrptime(const char* text, const std::string& fmt, uint32_t tp);
    // Where the guest's errno lives. __error() hands out its address and the
    // guest keeps it, so it has to be one cell for the life of the session
    // rather than something handed out afresh per call.
    uint32_t errno_cell_ = 0;
    std::map<int, GuestSignalHandler> signal_handlers_;
    // inet_ntoa's static buffer, the same one every call, as the real one has.
    uint32_t inet_ntoa_cell_ = 0;
    // The guest's environment: variable name -> the guest address of its
    // value. Values live here rather than in the host's environment because a
    // path the guest sets is the guest's own, and they are never taken back
    // once handed out, because getenv's caller keeps the pointer.
    std::map<std::string, uint32_t> env_;
    // libxml2, answered by the host's; made when the guest first asks for it.
    std::unique_ptr<XmlBridge> xml_;
    XmlBridge& xml();
    // A JavaScriptCore class the guest defined: its callbacks and its static
    // values and functions, all guest code. The host class it stands for has
    // one set of trampolines for every guest class, which find the guest's
    // through the object's private data -- a JsPrivate, whose data word is
    // what JSObjectGetPrivate answers the guest.
    struct JsGuestClass {
        LibcBridge* self = nullptr;
        ObjCBridge* objc = nullptr;
        uint32_t cb[11] = {};  // initialize .. convertToType, in the header's order
        struct Value {
            std::string name;
            uint32_t get = 0, set = 0;
        };
        struct Function {
            std::string name;
            uint32_t call = 0;
        };
        std::vector<Value> values;
        std::vector<Function> functions;
        std::string name;
        void* host = nullptr;  // JSClassRef
    };
    struct JsPrivate {
        JsGuestClass* cls = nullptr;
        uint32_t data = 0;
    };
    std::deque<JsGuestClass> js_classes_;
    // The function objects made for a class's static functions, and the guest
    // function each stands for.
    std::unordered_map<const void*, std::pair<JsGuestClass*, uint32_t>> js_functions_;
    // Enters a guest JS callback with an exception cell after `args`, and
    // hands what the guest put in the cell back through `exception`; and the
    // rest of what the class trampolines need. See libc_bridge.mm.
    static uint64_t jsEnter(JsGuestClass* c, uint32_t fn, std::vector<uint32_t> args, void** exception, bool with_exc);
    static void jsKeepAlive(JsGuestClass* c, bool live);
    static void* jsRawPrivate(const void* object);
    static JsPrivate* jsPrivateOf(const void* object);
    static uint32_t jsToken(JsGuestClass* c, const void* p);
    static const void* jsValue(JsGuestClass* c, uint64_t token);
    static const JsGuestClass::Value* jsStaticValue(JsGuestClass* c, const void* name);
    static const JsGuestClass::Function* jsStaticFunction(JsGuestClass* c, const void* name);
    static void jsAddStaticNames(JsGuestClass* c, void* accumulator);
    static const void* jsFunctionObject(JsGuestClass* c, const void* ctx, const void* name, uint32_t guest_fn);
    static const void* jsCallWithArgs(JsGuestClass* c, uint32_t fn, const void* ctx, const void* callee, const void* self,
                                      bool constructor, size_t argc, const void* const* argv, void* exception);
    // ICU's name for an error code -> the guest's copy of it. u_errorName
    // answers a static string of ICU's, which the caller may keep and which
    // the guest cannot hold, so each distinct name is copied into the guest's
    // heap once and the same address handed out from then on. A member and not
    // one of the statics beside the regex table, because these are guest
    // addresses: the next session's heap is not this one's, and a table that
    // outlived the session would hand it addresses that mean nothing there.
    std::map<std::string, uint32_t> icu_error_names_;
    // The same arrangement for mach_error_string, keyed by the code rather
    // than by the text because the text is built from the code.
    std::map<uint32_t, uint32_t> mach_error_names_;
    // Head of an interface list handed to getifaddrs -> every block that went
    // into building it. freeifaddrs is given only the head, and walking the
    // list to free it would mean trusting links the guest could have moved.
    std::map<uint32_t, std::vector<uint32_t>> ifaddr_lists_;
    // Head of the guest's setjmp/longjmp exception frame list.
    //
    // One per thread, which is what a device has: the chain lives in TLS
    // there, and so does __cxa_eh_globals below it.
    //
    // This used to be one shared list, on the reasoning that guest threads
    // register and unregister in balanced pairs and so a list they share comes
    // back to the same shape either way. That is true only while one thread
    // raises at a time. In a guest where two do -- Google Analytics throws on
    // the thread its batching dispatcher runs on while the main thread is part
    // way through the try block in Unity's repaintDisplayLink -- the raise
    // walks out of its own frames and into the main thread's, dies there on a
    // table it can make no sense of, and leaves the main thread's head pointing
    // at a frame that was never its own. The next display tick reads a call
    // site out of it that means nothing and the whole app stops, with Unity
    // saying "PlayerLoop called recursively!" once a frame for as long as it is
    // left running.
    //
    // Per host thread rather than per guest thread, because that is what a
    // host thread already gives for free -- and the two are the same thing,
    // every guest context having a host thread of its own. (The cooperative
    // scheduler, which ran several on one, swapped the whole record across a
    // turn; it is gone.)
    static thread_local uint32_t sjlj_top_;
    uint64_t throws_ = 0, unwind_frames_ = 0;
    ThrowKind throw_kinds_[kThrowKinds] = {};

public:
    // Push and pop of the SjLj chain, which is the whole of
    // _Unwind_SjLj_Register and _Unwind_SjLj_Unregister. Here rather than in
    // call() so the fast path can reach them without walking the chain of
    // symbol comparisons that answer everything else; see
    // ObjCBridge::dispatchUnlocked.
    //
    // These are the hottest traps a C++ guest makes -- one pair per function
    // with a try block -- and one Mono class walk made a hundred and twelve
    // million of them in one frame. They used to carry a mutex of their own for
    // the shared head; a thread-local one needs no lock at all.
    void sjljPush(GuestMemory& memory, uint32_t frame) {
        freshUnwind();
        memory.write<uint32_t>(frame, sjlj_top_);
        sjlj_top_ = frame;
    }
    void sjljPop(GuestMemory& memory, uint32_t frame) {
        freshUnwind();
        sjlj_top_ = memory.read<uint32_t>(frame);
    }

    // The whole of the two calls, bounds check included, as one body.
    //
    // Two callers now: ObjCBridge::dispatchUnlocked, and the interpreter's own
    // loop, which answers these without stopping at all (see
    // Interpreter::fastImport). One body rather than two, because a second copy
    // of a chain operation is precisely the bug this file already carries a
    // note about -- the chain is what every guest @try and every C++ throw
    // unwinds through, and two versions of it that drift apart is an app that
    // unwinds into a frame that was never its own.
    //
    // The bounds check is not optional. The frame is a guest address the caller
    // chose and the chain word is its first, so a guest that hands over
    // something that is not a frame would otherwise have this side write
    // through it. A refusal here is silent for the same reason the unlocked arm
    // refused silently: both calls are void, the guest is given no way to be
    // told, and the frame it did not register simply is not on the chain.
    //
    // freshUnwind() is inside sjljPush/sjljPop rather than repeated here, so
    // that no caller can skip the session stamp: a host thread that ran guest
    // code in a previous session still carries that session's chain head, and
    // following it would walk into whatever the next session put at that
    // address.
    void sjljOp(GuestMemory& memory, uint32_t frame, bool push) {
        if (!frame || (frame & 3) != 0 ||
            memory.regionEnd(frame) < static_cast<uint64_t>(frame) + 4) {
            return;
        }
        if (push) sjljPush(memory, frame);
        else sjljPop(memory, frame);
    }

    // The head of this thread's chain. For the harness only -- nothing in the
    // emulator reads it from outside -- and it exists because "the interpreter
    // reaches the same storage the bridge does" is the claim the in-loop answer
    // rests on, and a claim no test can see is a claim nobody is checking. Not
    // stamped: a reader asking about a chain is asking what is there now.
    uint32_t sjljTop() const { return sjlj_top_; }

    // What the guest has thrown, and what each throw cost to walk.
    //
    // A guest can throw twenty thousand C++ exceptions a second while its
    // loading screen stands still. The trap histogram can say that much; it
    // cannot say which twenty thousand, and it cannot say whether the cost is
    // the number of throws or the length of the chain each one searches -- the
    // search calls the guest's own personality routine once per frame, so a
    // deep chain makes one throw arbitrarily expensive. Both numbers together
    // answer it, and neither costs anything on the hot path: a counter and a
    // linear scan of at most sixteen type pointers.
    //
    // Keyed by the guest's type_info pointer, not by its name -- see
    // ThrowKind at the head of the class. Reading the name means two loads
    // and a string out of guest memory, and that belongs in the report rather
    // than in the throw.
    uint64_t throws() const { return throws_; }
    uint64_t unwindFrames() const { return unwind_frames_; }
    const ThrowKind* throwKinds() const { return throw_kinds_; }
    void noteThrow(uint32_t tinfo) {
        ++throws_;
        for (unsigned i = 0; i < kThrowKinds; ++i) {
            if (throw_kinds_[i].tinfo == tinfo || throw_kinds_[i].n == 0) {
                throw_kinds_[i].tinfo = tinfo;
                ++throw_kinds_[i].n;
                return;
            }
        }
        // Past sixteen distinct types nothing more is recorded by kind. The
        // count above still counts them, so the total and the sum of the
        // kinds disagreeing is itself the answer to "were there more".
    }

private:
    // The exceptions the guest is inside a handler for, innermost last. This
    // is __cxa_eh_globals::caughtExceptions, kept here rather than in guest
    // memory because __cxa_get_globals is not bridged and the guest therefore
    // never sees it; __cxa_rethrow is the one caller that needs it.
    static thread_local std::vector<uint32_t> caught_exceptions_;
    // The Objective-C ones, which are a different list because they are a
    // different allocation: libobjc's exception carries the guest's object
    // rather than a copy of a C++ one, and this side frees it when the last
    // handler holding it lets go.
    static thread_local std::vector<uint32_t> objc_exceptions_;
    // An exception whose handler is in an outer run, waiting for that run to
    // come back. See the deferral in the raise driver.
    static thread_local uint32_t pending_exc_;
    static thread_local uint32_t pending_handler_;
    // Which session the four above belong to. They outlive one, because host
    // threads do: a framework's own thread that ran guest code in one session
    // is still there for the next, and a chain head left over from a torn-down
    // address space is not a frame any more -- it is whatever the next session
    // put at that address. Stamped rather than cleared at teardown because
    // teardown cannot reach a thread that is not running.
    static thread_local uint64_t unwind_session_;
    // Every LibcBridge ever made, so that a number is never handed out twice
    // in one process. Zero is what a thread that has never run guest code
    // carries, so the first session is one.
    static std::atomic<uint64_t> sessions_;
    const uint64_t session_ = ++sessions_;
    // Cheap enough for the push/pop pair: one compare against a thread-local
    // word, and the rest never runs twice on a thread.
    void freshUnwind() {
        if (__builtin_expect(unwind_session_ == session_, 1)) return;
        unwind_session_ = session_;
        sjlj_top_ = 0;
        pending_exc_ = 0;
        pending_handler_ = 0;
        caught_exceptions_.clear();
        objc_exceptions_.clear();
    }
    // See takeYield. Per host thread, and therefore shared by every LibcBridge
    // a thread ever talks to -- there is one per session and a thread that
    // carried a stale yield across a teardown would lose one slice of the next
    // session, which is what a spurious yield always costs.
    static thread_local bool yield_;
    uint32_t resume_ = 0;
    // Set for the length of one raiseHostObjCException. What it changes is the
    // end of the road: a raise of the guest's own that nothing catches is the
    // app's death, and a raise of a framework's that nothing catches is only a
    // failed send, which is what it has always been reported as.
    bool host_raise_ = false;
    // Bounded, and atomic because malloc is answered without the bridge lock:
    // two threads exhausting the heap at once would otherwise lose one of the
    // eight reports or print a ninth, neither of which matters, both of which
    // are a data race.
    std::atomic<uint32_t> oom_reports_{0};
    uint32_t fopen_reports_ = 0;
    // Failed fopens said after fopen_reports_ ran out, and stdio calls on a
    // stream this side never issued. Each bounded like the above.
    uint32_t fopen_failures_said_ = 0;
    uint32_t unissued_stream_reports_ = 0;
    // Names a guest asked the environment for that a phone would not have had.
    // Bounded: an app that probes for twenty of them would otherwise say so
    // twenty times, and the first few are the ones worth reading.
    uint32_t getenv_reports_ = 0;
    // Whether the executable's LC_VERSION_MIN_IPHONEOS and its Info.plist were
    // found to name different SDKs, said once a session; see
    // dyld_get_program_sdk_version.
    bool linked_sdk_said_ = false;
    // Reads and seeks on a file stream, under IOS32_ERRNOWATCH. A file that
    // opened and read nothing is indistinguishable from one that was
    // never there by the time the guest has turned it into a verdict.
    // Enough for an engine's start-up: an engine can read forty files before
    // the texture that fails.
    static constexpr uint32_t kStreamReports = 400;
    uint32_t fread_reports_ = 0;
    // The filebuf virtuals' own share of that: a seek and a block read are a
    // file's structure, and a guest that reads its settings a byte at a time
    // through an fstream first spends the whole budget before its archive is
    // opened.
    uint32_t filebuf_reports_ = 0;
    // How many more C++ calls IOS32_STREAMWATCH names; see LibcBridge::call.
    uint32_t stream_watch_left_ = 0;
    // Arms the watch for a stream whose path has IOS32_STREAMWATCH in it, and
    // says how big the file is as it opens -- the size a reader finds is the
    // question a save that does not load back asks first.
    void watchStream(const std::string& path, const char* mode, bool opened);
    // How much the guest has read. A load that is making progress and a load
    // that is looping over the same bytes look identical from outside.
    uint64_t freads_ = 0;
    uint64_t fseeks_ = 0;
    uint64_t fread_bytes_ = 0;
    // Guest condvar storage address -> how many times it has been signalled.
    std::map<uint32_t, uint64_t> cond_gen_;
public:
    // getopt's variables, where the guest imports them; a cell is made for
    // any it does not. See _getopt.
    struct OptCells {
        uint32_t optind = 0, opterr = 0, optopt = 0, optarg = 0, optreset = 0;
    };
    OptCells opt_cells_;
    // tzname, timezone and daylight, where the guest imports them: every cell
    // a bind made of each. writeZoneCells reads the guest's zone again and
    // writes tzset's three answers into all of them, and a change of zone
    // writes them too.
    struct ZoneCells {
        std::vector<uint32_t> tzname, timezone, daylight;
    };
    ZoneCells zone_cells_;
    void writeZoneCells();
private:
    // How far into the current argument getopt has read; 0 between them.
    size_t opt_pos_ = 0;
    std::atomic<uint64_t> cond_signals_{0};
    // condSignalsNear's cells. Sixty-four, because a guest has a handful of
    // conditions busy at once and a shared cell only costs a wake.
    static constexpr uint32_t kCondCells = 64;
    static uint32_t condCell(uint32_t cond) {
        // Conditions are words apart at the least, and a table of them is a
        // stride apart: the multiply spreads either over the cells.
        return ((cond >> 2) * 2654435761u) >> 26;
    }
    std::atomic<uint64_t> cond_cells_[kCondCells] = {};
    // semaphorePostsNear's cells. A semaphore is a small port number, or the
    // guest cell a dispatch semaphore's handle is: the multiply spreads
    // either over the cells.
    static constexpr uint32_t kSemCells = 64;
    static uint32_t semCell(uint32_t port) { return (port * 2654435761u) >> 26; }
    std::atomic<uint64_t> sem_cells_[kSemCells] = {};
    // schedAttr's table, by the attribute's guest address. An entry is made
    // by the first scheduling setter and goes with pthread_attr_init or
    // _destroy, so an attribute on a stack frame since reused owes nothing to
    // the one before it.
    std::map<uint32_t, SchedAttr> sched_attrs_;
    // Who signals each of those, and at what rate. See condSummary: the count
    // alone cannot tell a driver that is keeping its pace from one that is
    // being given a turn less often than it asked for.
    struct CondWho {
        uint32_t pc = 0;
        uint64_t signals = 0;
        double first = 0.0, last = 0.0;
    };
    std::unordered_map<uint32_t, CondWho> cond_who_;
    // Posts ever made to each semaphore, which its current count cannot say.
    std::map<uint32_t, uint64_t> semaphore_posts_;

    // The guest's copy of a locked CVPixelBuffer.
    //
    // CVPixelBufferGetBaseAddress hands back a host pointer, which is the
    // -[NSData bytes] problem again: the guest cannot read one, and the
    // truncated address lands in a page that holds nothing. So the bytes are
    // mirrored into guest memory at every lock -- and into the same block each
    // time, because a camera delivers one frame at a time and a fresh
    // allocation per frame is 37 MB a second of leak at 640x480.
    //
    // `planes` holds each plane's offset into the mirror, so that the planar
    // accessors answer out of the same block the non-planar ones do.
    uint32_t pixel_mirror_ = 0, pixel_mirror_size_ = 0;
    const void* pixel_mirrored_ = nullptr;
    uint32_t pixel_lock_depth_ = 0;
    std::vector<uint32_t> pixel_planes_;
    // Where each plane of the locked buffer is, and how many bytes, for a
    // write lock's copy to go back into at the unlock; see
    // CVPixelBufferUnlockBaseAddress.
    std::vector<std::pair<void*, uint32_t>> pixel_spans_;
    bool pixel_writable_ = false;
    uint64_t pixel_copies_ = 0, pixel_bytes_copied_ = 0;
    // cout, cerr and clog: where each one's object is in guest memory, and
    // what it has streamed since its last newline. Held rather than written
    // through immediately because a guest composes a line in several
    // insertions and a log line per insertion is not a line.
    uint32_t std_streams_[4] = {0, 0, 0, 0};
    std::string std_stream_line_[3];
    // Bounded, like every other guest-facing trace: a guest that logs per
    // frame would otherwise be the whole of the log.
    uint64_t std_stream_lines_ = 0;
    // Written out and emptied. Public would be tidier; it is here because the
    // only callers are the insert path and the flush beside it.
    void flushStandardStream(int which);

    // The host's SQLite, one slot per handle the guest is holding. Void, so
    // that a header shared with everything else does not drag sqlite3.h in;
    // a closed slot is left null and reused rather than shifting the ones
    // after it, because the guest keeps the handle it was given.
    std::vector<void*> sqlite_dbs_;
    std::vector<void*> sqlite_stmts_;
    std::vector<void*> sqlite_backups_;
    // A connection's open files, as SQLITE_FCNTL_FILE_POINTER hands them to the
    // guest: a two-word stand-in in guest memory -- the method table, then the
    // index into sqlite_files_ -- whose methods are traps that call the host
    // file's own. One stand-in per host file, and one table for them all.
    std::vector<void*> sqlite_files_;
    std::map<const void*, uint32_t> sqlite_file_standins_;
    uint32_t sqlite_io_methods_ = 0;
    // The same, for the length of one callback. Emptied where they are filled
    // rather than at the end of a session, so nothing in either outlives the
    // call SQLite made it for.
    std::vector<void*> sqlite_ctxs_;
    std::vector<void*> sqlite_values_;
    // What SQLite gives a callback to find its way back here with.
    //
    // A registered function is called through a plain C pointer and handed
    // nothing but the void* it was registered with, so that word has to carry
    // everything: which guest routine to enter, the word the guest wants
    // passed back to it, and the two halves of the bridge the re-entry goes
    // through. Held for the session rather than freed when a name is
    // registered again, because SQLite does not say when it has finished with
    // one -- sqlite3_create_function has no destructor argument -- and a guest
    // registers a handful of these at most.
    struct SqliteGuestFn {
        uint32_t fn = 0;   // the guest's function pointer, Thumb bit and all
        uint32_t arg = 0;  // the guest word it expects to be given back
        LibcBridge* self = nullptr;
        ObjCBridge* objc = nullptr;
        // An aggregate's xFinal; `fn` is then its xStep.
        uint32_t fn_final = 0;
    };
    std::deque<SqliteGuestFn> sqlite_guest_fns_;
    // The guest's word each connection's commit, rollback and update hook was
    // last registered with, which is what registering the next one answers.
    // Keyed by the connection and the hook (0 commit, 1 rollback, 2 update).
    std::map<std::pair<const void*, int>, uint32_t> sqlite_hook_args_;
    // The three shapes of callback SQLite enters guest code through. Declared
    // with void* rather than SQLite's own types so that a header shared with
    // everything else still does not have to include sqlite3.h; every one of
    // those types is a pointer either way, and the registration casts.
    static void sqliteScalarCall(void* ctx, int argc, void** argv);
    // An aggregate's two halves: xStep is entered exactly as a scalar is, and
    // xFinal with the context alone, after which the block
    // sqlite3_aggregate_context handed the guest is given back.
    static void sqliteFinalCall(void* ctx);
    // sqlite3_progress_handler's callback: (arg), non-zero interrupts.
    static int sqliteProgressCall(void* fn);
    static int sqliteBusyCall(void* fn, int tries);
    static void sqliteTraceCall(void* fn, const char* sql);
    // The transaction and row hooks. `long long` is sqlite3_int64, spelled so
    // that this header still does not need sqlite3.h.
    static int sqliteCommitCall(void* fn);
    static void sqliteRollbackCall(void* fn);
    static void sqliteUpdateCall(void* fn, int op, const char* db, const char* table,
                                 long long rowid);
    static int sqliteExecRow(void* fn, int argc, char** argv, char** names);
    // A collation's comparison: two runs of text SQLite holds, copied into
    // the guest's heap for the guest's own xCompare. The record is a
    // SqliteGuestFn, the same as a scalar's.
    static int sqliteCollationCall(void* fn, int n1, const void* s1, int n2, const void* s2);
    // What the SQLite block's own lambdas do, out where the callbacks above
    // can reach them too. A closed slot is filled again rather than dropped,
    // so that a handle the guest is still holding can never come to mean
    // something else; a cell is one buffer per handle and kind, rewritten in
    // place so a pointer the guest reads twice stays the same.
    uint32_t sqliteKeep(std::vector<void*>& table, uint32_t base, void* p);
    uint32_t sqliteCell(uint64_t key, const void* data, size_t n);
    void sqliteDropCells(uint32_t handle);
    // Where a value SQLite hands back by pointer is put so the guest can read
    // it. Column text and blobs are promised to stay valid until the statement
    // moves on, which is exactly the life of one cell per statement, column and
    // kind: rewriting it in place each step keeps that promise, and the guest
    // reading the pointer twice sees what it saw the first time.
    struct SqliteCell {
        uint32_t addr = 0, cap = 0;
    };
    std::map<uint64_t, SqliteCell> sqlite_cells_;
    // Which of these the guest has actually reached for. The corpus imports 58
    // SQLite entry points between it, and a single guest can import every one
    // of them; what any single run touches is a fraction of that, and the
    // difference is worth knowing.
    std::unordered_set<std::string> sqlite_used_;
};

// Where a guest's absolute path really is, when the harness is the simulator.
//
// A simulator process is not chrooted. `/usr/sbin/sshd` resolves against the
// developer's Mac, where it exists, and it exists on no iPhone -- so a guest
// that asks about the system is told about the machine Purple Emulator happens
// to be running on. That is not hypothetical: a guest may test twenty-one such
// paths through -[NSFileManager fileExistsAtPath:] and conclude the phone is
// jailbroken, on the strength of `/usr/sbin/sshd` and
// `/usr/libexec/sftp-server` alone.
//
// The iOS system volume answers instead. The simulator has one and names it in
// IPHONE_SIMULATOR_ROOT. It is authoritative only where it models the question:
// if the path's own directory exists under it then a file missing there is a
// file iOS does not have, and if it does not model that directory at all --
// /dev, /tmp and /var are none of them carried -- there is nothing better than
// the host's answer and the path is left alone. That is also what keeps the
// paths this side handed the guest untouched: they are absolute macOS paths
// under the device's own data container, which the system volume models no
// part of.
//
// But for the time zone database, /usr/share/zoneinfo, which every device
// has and a system volume may leave to its host: where the volume has no such
// directory the whole tree is the host's, the directory as well as the files
// in it, and not a directory /usr/share is missing with files that open all
// the same. IOS32_TZ_HOST=0 leaves the directory to the volume. See
// systemRootPath.
//
// And, on any host, a path through the guest's home with `..` in it is
// collapsed as text first, because the bundle in that home is a link and the
// kernel would take `..` from its target. See foldThroughHome.
//
// And, on any host and before either, a font file the system of the guest's
// years kept under /System/Library/Fonts and today's does not. An app opened
// one by its path -- a data provider and CGFontCreateWithDataProvider for the
// drawing, its own FreeType for the character map -- because the system's
// Japanese face was nowhere in its bundle. The face is still on the system,
// inside a collection of another name, so the path is answered with a file
// that has that face first: the collection itself where it is, and otherwise
// the one face written out once to a directory of this process's own. Both
// readers take the first face of what they are given, so both read the same
// tables and a glyph number means the same glyph to each. Only the file names
// in the table beside the code, only where no such file is there, and
// IOS32_RETIRED_FONT_FILES=0 answers none of them.
//
// Returns false, and leaves `out` alone, whenever the path should be used as
// it stands -- including on a device, where the variable is unset and the
// guest's / is already iOS's, unless the path goes through the home or names
// such a font file.
bool guestSystemPath(const std::string& path, std::string* out);
// The same for a file URL (a CFURLRef): a new one, the caller's to release,
// for where guestSystemPath says its path is, and null for a URL to use as it
// stands -- one that is not a file's, or whose path is not moved.
void* guestSystemFileURL(const void* url);
// A sound UIKit's own bundle held in the guest's years and holds no longer,
// by the name and the type a guest asks -[NSBundle pathForResource:ofType:]
// for: the path of the file today's system keeps that sound in, or empty.
//
// UIKit.framework carried the keyboard's click as Tock.aiff, and an app that
// wanted the click for its own buttons took it from there:
// [[NSBundle bundleWithIdentifier:@"com.apple.UIKit"] pathForResource:@"Tock"
// ofType:@"aiff"], a file URL of the answer, and
// AudioServicesCreateSystemSoundID. The framework holds no sounds now and the
// answer was nil; the app made its URL of nil and raised before its first
// screen. The click is still on the system, as
// /System/Library/Audio/UISounds/Tock.caf -- linear PCM, which the system
// sound services take as they took the AIFF.
//
// The path is one the host can open as it stands, so that a framework handed
// it (or a URL of it) needs nothing moved: under the simulator's iOS root
// there, which a guest's own fopen leaves alone as well (see guestSystemPath),
// and the plain path on a device. Empty for a name that is not in the table
// beside the code, and where the system has no such file.
std::string eraUIKitSoundFile(const std::string& name, const std::string& type);
// `path` with its `.` and `..` taken out as text, when it is under `home` and
// stays there; false when it is not, or has nothing to take out. The half of
// guestSystemPath that runs on every host, for the guest's home of links.
bool foldThroughHome(const std::string& home, const std::string& path, std::string* out);
// That half alone, over this process's own home of links: what a call that
// makes, moves or removes a path asks, where guestSystemPath is what a call
// that reads one asks. The directory a guest makes at `<bundle>/../Documents/x`
// has to be the one its fopen of `<bundle>/../Documents/x/file` is then looked
// for in, and nothing a guest makes or removes is moved to the system's root
// or to a font of this side's writing. False when there is nothing to fold.
//
// And a path that reaches the bundle by another way than the home's name for
// it: relative to where the guest has changed to, or by the directory the
// link leads to. An app of these years changes to its bundle once and opens
// "../Documents/settings.dat" ever after, which the kernel takes from the real
// bundle's parent: the directory every app's bundle is in, where one app's
// settings.dat was the next one's, or in an app of its own a directory it may
// not write in. Such a path is folded where its `..` climb out of the link it
// starts in (setGuestHomeLinks); one that stays inside is the kernel's.
bool guestHomeFoldedPath(const std::string& path, std::string* out);
// Where the running guest's home is, and what each link in it leads to -- the
// resolved directory, then the link -- longest first, the home itself among
// them. Set with the home; see setGuestContainer. Empty for none.
void setGuestHomeLinks(const std::string& home,
                       const std::vector<std::pair<std::string, std::string>>& links);
// Whether `path` is one of the well-known directories of a device's data
// partition that this host does not have: /var, /var/mobile, and Media,
// Library and Applications under it, with /private in front or not. Every
// device had them, on the volume mounted at /private/var with the apps'
// containers, and an app asks one of them how much room the device has left:
// statfs, or the file manager's -attributesOfFileSystemForPath:error:. Here
// there is no such directory to ask -- the simulator's root has no
// /var/mobile and nor has a Mac -- so the question failed, and a guest that
// reads no answer as no room waits for room for ever.
//
// `out` is the directory that answers for them: this process's home, which
// is on the volume the guest's own files are on, as a device's /var/mobile
// was. For questions about the file system only. Nothing is at these paths
// and nothing is made there: a guest that asks whether one exists, lists it
// or opens a file in it is told what the host says, as before.
bool deviceDataDirectory(const std::string& path, std::string* out);
// The device's media directory, /var/mobile/Media, as this guest has it.
//
// Every device had one, with DCIM in it, on the data partition, and iPhone OS
// 2 let an app read and write there: an app of that year could keep a library
// of its own under DCIM, make the directory at its first launch, copy its
// samples in and list them. No host has the directory, so every step fails
// and such an app indexes an empty list. Each guest gets one of its own instead,
// beside its Documents and Library in its data directory
// (Documents/data/<id>/Media), and a path that starts at /var/mobile/Media or
// /private/var/mobile/Media is read as the same path under it:
// guestDeviceMediaPath answers true and the path to use. It is asked wherever
// a guest's path becomes the host's -- guestSystemPath and
// guestHomeFoldedPath, so every C call that names a file, and
// ObjCBridge::bindConstantStrings, where a constant string of the guest's
// becomes a host string -- and nowhere else reads the switch.
//
// Media and nothing beside it. /var/mobile/Library is where a jailbreak
// check looks for what only a jailbroken device had, and it has to stay as
// absent as it was on a device; so has a path that climbs out of Media with
// "..". The directory and its DCIM are made the first time a guest names
// one, not for every guest.
//
// setGuestDeviceMediaDirectory says where it is for the guest about to run
// (ObjCBridge::setGuestContainer), and an empty path that there is none --
// the harness without a container -- which leaves every path as it stands.
// IOS32_DEVICE_MEDIA=0 leaves every path as it stands too.
void setGuestDeviceMediaDirectory(const std::string& dir);
bool guestDeviceMediaPath(const std::string& path, std::string* out);

// The directory the guest's one-character links are made in -- /var/tmp/i32-xxxx
// in the simulator -- or empty where there are none. Every path the guest is
// handed starts there, so it and the way to it are this process's own. See
// guestLinkRoot in objc_bridge.mm.
std::string guestLinkDirectory();

}  // namespace ios32
