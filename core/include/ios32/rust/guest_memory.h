// The Rust core's C ABI: the guest window's ledger (rust/crates/ios32-guest-memory).
//
// Not called from where guest memory is used: ios32/guest_memory.h is what
// that includes, and ios32::GuestMemory comes here for its ledger, which is
// kept in Rust. Nothing here calls the system -- GuestMemory reserves, maps
// and protects, and asks here what to.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The window, as GuestMemory embeds it, first, so that `base` is at offset
// nought of the object and a guest load is one add to a word loaded from the
// object's own address.
//
// `base` and `page_size` are the C++'s: it writes them when it reserves the
// space and when it gives it up, with no reader anywhere, and reads them
// wherever it likes. Everything after them is the library's, written through
// the functions below and never from C++ -- most of it is atomic there, read by
// the five questions with no lock -- and is nought before ios32_guest_memory_book_new.
typedef struct Ios32GuestWindow {
    uint8_t* base;
    uint64_t page_size;
    uint32_t page_shift;
    uint32_t closed_count;
    uint32_t closed_lo;
    uint32_t closed_hi;
    void* spans;
    void* readable;
    void* writable;
    void* closed;
} Ios32GuestWindow;

// One window's ledger: the regions, every table made from them, the bitmap of
// closed pages. Every function that takes one is called with the lock
// GuestMemory keeps for it held.
typedef struct Ios32GuestMemoryBook Ios32GuestMemoryBook;

// A region as mapRange was asked for it; ios32::GuestMemory::Region.
typedef struct Ios32GuestMemoryRegion {
    uint32_t addr;
    uint32_t size;
    int32_t prot;
} Ios32GuestMemoryRegion;

// Host pages [first, end), and for a commit the protection they are to have:
// GuestProt bits, the union of what every region touching them asked for.
typedef struct Ios32GuestMemoryRun {
    uint64_t first;
    uint64_t end;
    int32_t prot;
} Ios32GuestMemoryRun;

// What ios32_guest_memory_map_range answers.
enum {
    IOS32_GUEST_MEMORY_MAPPED = 0,        // listed: open the pages it names
    IOS32_GUEST_MEMORY_NOT_RESERVED = 1,  // no space is reserved
    IOS32_GUEST_MEMORY_ESCAPES = 2,       // the range runs past the top of the space
    IOS32_GUEST_MEMORY_NOTHING = 3,       // a size of nought: a success that does nothing
};

// The ledger of a window whose `base` and `page_size` have just been set and
// whose other fields are nought. Null for a window with no base or a page size
// that is not a power of two between 4 KiB and 16 MiB.
Ios32GuestMemoryBook* ios32_guest_memory_book_new(Ios32GuestWindow* win);

// Withdraws every table from the window and frees them with the book. For when
// the space has been given up and no thread is asking the window anything.
void ios32_guest_memory_book_free(Ios32GuestMemoryBook* book, const Ios32GuestWindow* win);

// Lists [addr, addr + size) with `prot`. On IOS32_GUEST_MEMORY_MAPPED, `first_page` and
// `end_page` are the host pages to open read-write, the range rounded outward.
uint32_t ios32_guest_memory_map_range(Ios32GuestMemoryBook* book, const Ios32GuestWindow* win, uint32_t addr,
                             uint32_t size, int32_t prot, uint64_t* first_page,
                             uint64_t* end_page);

// What a commit applies, lowest page first, and after it the closed pages to
// close again, with a protection of nought. Each writes its runs to `out` if
// `cap` has room for all of them, and answers how many there are either way.
size_t ios32_guest_memory_commit_runs(const Ios32GuestMemoryBook* book, const Ios32GuestWindow* win,
                             Ios32GuestMemoryRun* out, size_t cap);
size_t ios32_guest_memory_closed_runs(const Ios32GuestMemoryBook* book, const Ios32GuestWindow* win,
                             Ios32GuestMemoryRun* out, size_t cap);

// The regions in the order they were listed, written and counted as the runs
// are; and the bytes of host pages they touch.
size_t ios32_guest_memory_regions(const Ios32GuestMemoryBook* book, Ios32GuestMemoryRegion* out, size_t cap);
uint64_t ios32_guest_memory_committed_bytes(const Ios32GuestMemoryBook* book, const Ios32GuestWindow* win);

// Closing pages: the bitmap is made before the host is told, and marked after;
// opening marks after the host is told. [addr, addr + size) is whole host
// pages inside the space, which GuestMemory has checked.
bool ios32_guest_memory_closed_prepare(Ios32GuestMemoryBook* book, const Ios32GuestWindow* win);
void ios32_guest_memory_closed_set(Ios32GuestMemoryBook* book, const Ios32GuestWindow* win, uint32_t addr,
                          uint32_t size);
void ios32_guest_memory_closed_clear(Ios32GuestMemoryBook* book, const Ios32GuestWindow* win, uint32_t addr,
                            uint32_t size);

// A reset: from _begin nothing is readable; _end, once everything outside the
// kept range has been blanked, leaves that range as the one region and no page
// closed. _begin is also how giving the space up starts.
void ios32_guest_memory_reset_begin(const Ios32GuestWindow* win);
void ios32_guest_memory_reset_end(Ios32GuestMemoryBook* book, const Ios32GuestWindow* win, uint32_t keep_addr,
                         uint32_t keep_size);

// The questions, from any thread with no lock. `win` is never null.
bool ios32_guest_memory_is_mapped(const Ios32GuestWindow* win, uint32_t addr);
bool ios32_guest_memory_is_writable(const Ios32GuestWindow* win, uint32_t addr);
uint32_t ios32_guest_memory_region_end(const Ios32GuestWindow* win, uint32_t addr);
bool ios32_guest_memory_readable(const Ios32GuestWindow* win, uint64_t offset, size_t n);
bool ios32_guest_memory_is_closed(const Ios32GuestWindow* win, uint32_t addr);
uint32_t ios32_guest_memory_closed_pages(const Ios32GuestWindow* win);

#ifdef __cplusplus
}  // extern "C"
#endif
