// Reader for the .i32 flat guest image produced by tools/m32/image.py and
// rust/crates/ios32-core/src/build.rs. The format is described in docs/image-format.md.
//
// The runtime never parses Mach-O; everything was resolved offline. This is a
// zero-copy view over an mmap'd container.
#pragma once

#include <sys/types.h>

#include <atomic>
#include <cstdint>
#include <string>
#include <unordered_map>
#include <string_view>
#include <vector>

#include "ios32/guest_memory.h"

namespace ios32 {

#pragma pack(push, 1)
struct ImageHeader {
    char magic[8];  // "IOS32IMG"
    uint32_t version;
    uint32_t flags;
    uint32_t entry;
    uint32_t vm_base;
    uint32_t vm_size;
    uint32_t n_seg, off_seg;
    uint32_t n_sect, off_sect;
    uint32_t n_bind, off_bind;
    uint32_t n_func, off_func;
    uint32_t n_init, off_init;
    uint32_t off_str, sz_str;
    // IR produced offline by tools/m32/ir.py
    uint32_t n_code, off_code;
    // Dense map over __text at halfword granularity:
    //   index = (guest_addr - pcmap_base) / 2
    uint32_t pcmap_base;
    uint32_t n_pcmap, off_pcmap;
    // v3. A library is loaded beside others and has to say what it defines,
    // where it has to be slid, and what it calls itself; an executable is
    // loaded alone at the address it was built for and needs neither the
    // slide nor the name. It does need the exports, since v4: nothing links
    // against an executable, but a runtime that resolves its own entry points
    // by name asks its own image for them through dlsym.
    uint32_t n_export, off_export;
    uint32_t n_rebase, off_rebase;
    uint32_t off_install;
    // Which lowering built this image's IR. See kLoweringRevision.
    uint32_t lowering;
    // Which slice of the Mach-O this was built from -- the low byte of its
    // cpusubtype, so 9 for armv7, 11 for armv7s, 6 for armv6. Nothing reads it
    // to decide anything; it is here to be *said*. A fat binary offers more
    // than one and the choice is made once, at conversion, by a rule in
    // macho.cpp that nothing afterwards records -- so "which one is this app
    // actually running as" was a question with no answer short of rebuilding
    // the image and watching the converter's output.
    uint32_t cpu_subtype;
    // The word that was held back on purpose, now spent -- and spent the way
    // the note said the next one should be, on something that would otherwise
    // have cost a version bump and a re-conversion of every app on every
    // phone.
    //
    // It points at the substitution table: a uint32 count followed by that
    // many StandinEntry, naming guest functions this host has a stand-in for.
    // See ios32/standins.h. Zero in every image built before it existed, which
    // reads as "no table" and runs exactly as it did -- which is why this
    // needed no version at all.
    //
    // An offset rather than a count-and-offset pair so that one word does it,
    // and self-describing so whatever the next small thing is can be another
    // table hung off the same word rather than a bump.
    uint32_t off_standin;
};

// What a packed image's file begins with: the form a device keeps an image in,
// compressed block by block. See docs/image-format.md, "The packed form", and
// rust/crates/ios32-image/src/packed.rs, which writes and expands one.
struct PackedImageHeader {
    char magic[8];  // "IOS32PAK"
    uint32_t version;
    uint32_t block;      // how much of the image a block holds
    uint32_t image_size;
    uint32_t n_block;
    uint32_t n_standin;  // the count its substitution table begins with
    uint32_t spare;
    ImageHeader image;   // a copy of the image's own
};

struct ImageSegment {
    uint32_t vmaddr, vmsize, data_off, data_size, prot, name_off;
};
struct ImageSection {
    uint32_t addr, size, seg_name_off, sect_name_off;
};
struct ImageExport {
    uint32_t sym_off, addr;
};
struct ImageBind {
    uint32_t addr, sym_off, lib_off, flags;
};
#pragma pack(pop)

static_assert(sizeof(ImageHeader) == 128, "image header layout");
static_assert(sizeof(PackedImageHeader) == 160, "packed image header layout");
static_assert(sizeof(ImageSegment) == 24, "segment layout");
static_assert(sizeof(ImageSection) == 16, "section layout");
static_assert(sizeof(ImageBind) == 16, "bind layout");

// Version 5 is the cpusubtype and the spare word beside it. Every image built
// before this is unloadable and gets converted once, which is the cost the
// header's own comment about the spare word was avoiding -- paid deliberately
// here, and with a word left over so the next one is free.
constexpr uint32_t kImageVersion = 5;
// Which layout a packed image's file has, and what its blocks are compressed
// with. One of another is no image to this host, and its app is converted again.
constexpr uint32_t kPackedVersion = 1;

// Which lowering the IR in an image came from, which is not the same question
// as which *format* it is in.
//
// The version above says whether this host can read the image at all, and the
// loader refuses one that disagrees. That is the wrong instrument for a change
// to what the lowering produces: the format is unchanged, a stale image still
// loads, and it still carries the NEON_TODO slots that stop a guest thread
// where it stands -- the current converter would not emit one. So the launcher
// went on running images built before a gap was closed and the app went on
// failing exactly as it had.
//
// One NEON shift is the case. It was closed wholesale by the SIMD census; a
// phone that had already converted an app that stopped on it kept its old
// image, imageIsCurrent said it was fine because the format had not moved, and
// the app went on stopping through three host updates.
//
// Written into the header's spare word rather than by bumping the version,
// because bumping it makes every existing image unloadable and two of the test
// fixtures cannot be rebuilt from anything in the tree. An image from before
// this existed reads zero here, which is not the current revision, so it is
// re-converted once -- which is the right answer for it too.
//
// Raise this whenever tools/m32/ir.py changes what it lowers -- or what it
// reaches, which is the same thing from a guest's side. Revision 2 is the ARM
// jump table whose case count came from a `cmp` guard admitting one index more
// than the table has entries: the word after the table was read as an entry,
// marked as table data and never lowered, and it is the first case body.
// A Unity guest's -[UnityAppController startUnity:] stopped there on every
// launch, and the fix made thousands of instructions of such a guest
// reachable.
//
// Revision 3 is NEON VFMA and VFMS. Nothing staged here needs them -- no
// armv6 or armv7 slice can contain a VFPv4 instruction, so every image in
// the images' manifest is the same bytes but for this word -- and that is
// exactly why the bump matters: the app that does need them is an armv7s one
// converted by an older host, whose image would otherwise be kept and would
// otherwise still stop on a NEON_TODO this lowering no longer emits.
//
// The substitution table (off_standin, above) deliberately did *not* get a bump.
// It was written and taken back out: raising this marks every app on a phone
// as needing conversion, and of the staged corpus exactly two carry a name
// any stand-in claims. Twenty-three re-conversions, some of them hundreds of
// megabytes, to change nothing about twenty-three apps is the wrong trade.
//
// Silence is still not acceptable, so the table is written even when it is
// empty. An image whose off_standin is zero was converted before any of this
// existed; one with a count of zero was looked at and had nothing. The
// session says which, in one line, so an app that is missing a stand-in
// because its image is old says so rather than just running slowly.
// 4: an executable's export trie is kept. Nothing links against an
// executable, but a runtime that resolves its own entry points by name asks
// its own image for them through dlsym -- Corona does it for every plugin it
// loads -- and the table was empty for exactly the images that needed it.
// 5: VFP's short vectors. `vmsr fpscr, r0` used to be a hard stop and
// `vmrs r0, fpscr` used to be answered as if it named APSR, so the pair that
// turns a vector length on lowered to a stop and a lie. An image converted
// before this holds VFP_TODO where a Unity guest sets its length, and the
// pair-transfer `vmov sN, sN+1, rA, rB` beside it.
// 6: SWP and SWPB, ARM's pre-v6 atomic exchange. Only an armv6 slice has
// one, and a Unity guest's does -- Mono's spinlock. An image converted before
// this stops the guest thread on the first one.
// 7: `mcr p15, 0, Rt, c7, ...`, armv6's spelling of the three barriers and of
// cache maintenance. ARMv7 gave DMB, DSB and ISB mnemonics of their own and a
// binary built for armv6 has only this form; Mono's armv6 build opens its
// compare-and-swap with one.
// 8: ADR's backward form. Capstone spells it `subw rd, pc, #imm`, and only the
// forward `addw` was folded from Align(PC, 4); the backward one read pc + 4
// unaligned and pointed two bytes late at a 2-mod-4 address. A Unity guest's
// static initialiser can load a table through it and fault at the first touch.
// 9: a bind against a symbol the image defines itself keeps its addend. The
// slot of an external relocation holds one and dyld adds the symbol to it;
// the build wrote the bare symbol over it. Every entry of a VTT is such a
// bind, `construction vtable + 12`, so a base constructor of a class with a
// virtual base stored its vptr twelve bytes early, read the base's offset out
// of the vtable before, and wrote a vptr that far into somebody else's block.
// 10: a load into its own base register keeps what it loaded. `ldr r5, [r5],
// #0` carried a write-back, every engine wrote the base back after the load,
// and the register ended as the address it started with. An image converted
// before this holds the write-back on each such record.
// 11: what the walk takes for code. gcc's switch helpers are known by their
// machine code where the image has no name for them, a Thumb-2 switch through
// a table of `b.w` has every entry walked, a walked `it` in a word a load
// reads as a constant covers nothing, and the word behind a literal pool that
// an `adr` names is not the pool's exit. An image converted before this may
// hold Thumb records over ARM code, and a condition on the first instructions
// of a switch's arm that no `it` gave them.
// 12 is for what 11 got wrong: it took a block from a walked `it` on the word
// of a swept "load" that was a constant itself, or that sat in another
// function, and the instruction the `it` covered ran whatever the flags were.
// An image of revision 11 may hold such an instruction with no condition.
// 13: what an iPhone 5 runs and ARMv7 leaves to the processor, as the A6
// answered tools/devprobe (December 2026): SSAT16 and USAT16, MSR of a
// constant, a logical instruction's byte its encoding rotated, VCVTB and
// VCVTT, VCVT of a halfword's fixed point, VACGE and VACGT, VQRSHL, VRECPE.U32
// and VRSQRTE.U32 and TPIDRURW read and written are records, and VMRS of a
// register other than FPSCR is not taken. An image of revision 12 stops the
// guest on each of the first ten, and moves FPSCR's flags into APSR for the
// last.
// 14: a write to pc is a branch to the walk. `mov pc, r12`, `add pc, r12,
// #1` and Thumb's `ldr pc, [sp], #4` went on to the bytes after them in their
// own set, and where those were the other set's code -- the devprobe's
// changes of instruction set by a write to pc -- the branch arrived by its
// address's bit 0 on the walk's reading and was refused it, being no
// function (Interpreter::lowerOnDemand): the Thumb after ARM's `mov pc, r12`
// ran as ARM, and the ARM after Thumb's `ldr pc` as Thumb. An image of
// revision 13 may hold such bytes walked in the wrong set.
// 15 is for what 12 left: a walked `it` still lost its block to a swept "load"
// that was a constant no walked load names, in the same function -- which in a
// stripped binary can be a library long. It keeps it where the walk runs
// straight into its word. An image of revision 14 may hold an instruction that
// has lost its condition.
// A second stand-in was added and this was *not* raised for it, which is the
// same answer the note above gives for the first one and was checked rather
// than assumed this time. Raising it does not quietly re-convert anything: it
// marks every app on the device as needing conversion and refuses to launch
// one until a person presses the button, which on a corpus of twenty-odd apps
// -- some images are hundreds of megabytes -- is a great deal of somebody's
// evening to change one of them.
//
// What the silence needed instead was a line, and it has one now. An image
// whose table is present and empty used to print nothing at all, which reads
// exactly like a host that never looked; guest_runtime says which of the three
// states it is in, so an app that is missing a stand-in because the list grew
// after it was converted says so at every launch and can be converted again on
// purpose. See the three-way branch there.
constexpr uint32_t kLoweringRevision = 15;
constexpr uint32_t kFlagEntryThumb = 1u << 0;
// The image of a prebound binary whose self-binds were read the way dyld reads
// them: the slot less the symbol's n_value, not the slot whole (see
// MachO::prebindingAddend). Set only where that reading changes a word, so
// every other image is the same bytes it was. An image of such a binary
// without it was built by a host that put those pointers at twice their
// address, and imageIsCurrent converts it again -- such a binary and no
// other, which is why this is a flag and not a raised kLoweringRevision.
constexpr uint32_t kFlagPrebindingAddends = 1u << 1;
constexpr uint32_t kBindLazy = 1u << 0;
// Weak coalescing bind: the symbol is defined in this image and the pointer
// already holds that definition -- either because the linker left it there, or
// because the lowering resolved it against the image's own symbol table, which
// is what a classic image needs since its slots start empty. Overwriting it
// would break the guest's own C++ RTTI and virtual destructors.
constexpr uint32_t kBindWeakCoalesce = 1u << 1;
// Weak import: allowed to be missing, resolves to null.
constexpr uint32_t kBindWeakImport = 1u << 2;

// How much address space is being kept for the next image to be opened into,
// in bytes; zero before any image has been given back. See ImageRoom in
// image.cpp.
uint64_t imageRoomBytes();
// And where it starts; null when there is none.
const void* imageRoomBase();

class Image {
public:
    ~Image();
    // A packed image is expanded first, into a file with no name beside it.
    //
    // On failure errno is left saying why the expanding or the mapping failed,
    // when that is what failed: ENOSPC and ENOMEM there mean no room, not a
    // bad file.
    bool open(const std::string& path, std::string* err);

    const ImageHeader& header() const { return *hdr_; }
    // The slice this was built from: "armv7", "armv7s", "armv6", or "arm?N"
    // for a subtype no name is known for. Empty for an image from before the
    // field existed, which cannot happen while the version check stands.
    std::string arch() const;
    uint32_t entry() const { return hdr_->entry; }
    bool entryIsThumb() const { return hdr_->flags & kFlagEntryThumb; }

    const ImageSegment* segments() const;
    const ImageSection* sections() const;
    const ImageBind* binds() const;
    const uint32_t* functionStarts() const;
    const uint32_t* initialisers() const;
    // (symbol offset, address) pairs, sorted by symbol offset -- which is not
    // sorted by name, so a lookup is a scan. Both kinds of image have these;
    // see ImageHeader for why an executable's are worth keeping.
    const ImageExport* exports() const;
    // Addresses inside this image holding a pointer into it, which is what a
    // slide has to be added to.
    const uint32_t* rebases() const;
    const struct Record* code() const;
    const uint32_t* pcmap() const;
    // One bit per IR record: set when the record after it in the array is the
    // instruction that follows it in the guest's address space. See open().
    const uint8_t* linearNext() const { return linear_.data(); }

    uint32_t segmentCount() const { return hdr_->n_seg; }
    uint32_t sectionCount() const { return hdr_->n_sect; }
    uint32_t bindCount() const { return hdr_->n_bind; }
    uint32_t functionCount() const { return hdr_->n_func; }
    uint32_t initialiserCount() const { return hdr_->n_init; }
    uint32_t exportCount() const { return hdr_->n_export; }
    uint32_t rebaseCount() const { return hdr_->n_rebase; }
    // The guest functions this image says a stand-in exists for, and how
    // many. Empty for an image built before the table did. See standins.h.
    const struct StandinEntry* substitutions() const;
    uint32_t substitutionCount() const;
    // Whether the converter that made this image looked at all. A count of
    // zero with a table means it looked and found nothing; no table means an
    // image from before the table existed, whose app may well have a stand-in
    // waiting for it. Two different things, and only one of them is worth
    // telling anyone about.
    bool hasSubstitutionTable() const { return hdr_->off_standin != 0; }
    // What the library calls itself, empty for an executable.
    std::string_view installName() const {
        return hdr_->off_install ? str(hdr_->off_install) : std::string_view();
    }
    bool isLibrary() const { return hdr_->off_install != 0; }

    std::string_view str(uint32_t off) const;
    const uint8_t* payload(uint32_t off) const { return data_ + off; }

    const ImageSection* findSection(std::string_view seg, std::string_view sect) const;

    // What this image is called in a table that outlives it.
    //
    // Not its address. A process-wide cache keyed on `this`, or on anything
    // inside the mapping, is a cache that answers for whoever is allocated
    // there next -- and the next session's image is exactly that, because the
    // one before it was freed moments earlier and the allocator reuses a block
    // of the same size by preference. See Interpreter::addStubs, where a
    // recycled ImageSection* handed the second app of a run the first app's
    // decoded stub table.
    uint64_t serial() const { return serial_; }

    // Whether open() put this image into the address space an earlier one
    // left. See ImageRoom in image.cpp -- and note that this is exactly why
    // serial() above exists: a new image at the very address of the one
    // before it is no longer a coincidence of the allocator but the rule.
    bool inRoom() const { return in_room_; }

private:
    static uint64_t nextSerial();
    int expand(int packed, const std::string& path, std::string* err);
    void giveUpExpanded();
    void unmap();

    const uint8_t* data_ = nullptr;
    size_t size_ = 0;
    bool in_room_ = false;
    // What a packed image was expanded into, and which file that is. Open for
    // as long as the image is mapped; see expand().
    int expanded_ = -1;
    dev_t expanded_dev_ = 0;
    ino_t expanded_ino_ = 0;
    const ImageHeader* hdr_ = nullptr;
    std::vector<uint8_t> linear_;
    const uint64_t serial_ = nextSerial();
};

// One entry per distinct imported symbol. The loader plants a unique trap
// address for each; branching to it means the guest called an import the
// bridge has not implemented yet, which surfaces as a named failure instead of
// a jump into hyperspace.
struct Import {
    std::string symbol;
    std::string library;
    uint32_t trap_addr;
    // Every pointer dyld would have filled in. Kept so a bridge can replace
    // the trap with a real value later -- class references in particular need
    // to become working receivers rather than trap addresses.
    std::vector<uint32_t> sites;
    // What each site held before the trap went over it. dyld adds a data
    // bind's addend to the symbol, and this format keeps the addend in the
    // slot rather than in the bind record -- so the value has to be taken
    // before it is overwritten or it is gone. Every C++ type_info's vptr is
    // such a bind: `__ZTVN10__cxxabiv120__si_class_type_infoE + 8`, because a
    // vptr points past the two words every vtable begins with.
    //
    // For a function import the slot holds its lazy helper's address instead,
    // which is not an addend and must never be added to anything; only the
    // data binding path uses these.
    std::vector<uint32_t> addends;
    bool weak_import;  // may legitimately be absent, resolves to null

    uint32_t bindSites() const { return static_cast<uint32_t>(sites.size()); }
    uint32_t addend(size_t i) const {
        return i < addends.size() ? addends[i] : 0;
    }
};

// Guest addresses [kTrapBase, kTrapBase + kTrapCount*4) are reserved for import
// traps. Chosen high and page-aligned so it can never collide with a real image
// mapping (32-bit iOS images live near the bottom of the address space).
constexpr uint32_t kTrapBase = 0xF0000000u;
constexpr uint32_t kTrapStride = 4;

// What the guest's null page holds, for the part of it a host page forces the
// loader to map. No guest load reads it -- every one faults at the null page
// first (setNullPageFaults) -- so it is what the host's own reads of guest
// memory find there. Chosen to sit in the gap between the mmap arena and the
// handle tokens, so that the poison plus any field offset a guest can add to
// it is still unmapped and still recognisable in a fault address.
constexpr uint32_t kNullPoison = 0xDEAD0000u;
// Whether an address is that word plus an offset: a pointer read out of a null
// object and then followed. A device faulted one load earlier, on the null
// object itself, so the instruction to look for is the one that loaded the
// register this address was reached through.
constexpr bool isNullPoison(uint32_t a) { return (a & 0xFFFF0000u) == kNullPoison; }
// The same, as the words a line that reports a fault address ends with.
inline const char* nullPoisonNote(uint32_t a) {
    return isNullPoison(a) ? ", a field of a null object, followed" : "";
}

// Where the libraries an image was linked against are put. Below the call
// stacks and clear of every arena; the main image is at 0x1000 and the largest
// staged apps end below 0x7000000, so nothing reaches this from underneath.
constexpr uint32_t kLibraryBase = 0x10000000u;
constexpr uint32_t kLibrarySize = 256u << 20;
// Whether an address is above every image there can be: the main image is
// below kLibraryBase and Loader::load refuses a library that would end past
// the range. What is here was made at run time -- by malloc, mmap or the
// object heap -- so the address names nothing from one launch to the next.
constexpr bool pastEveryImage(uint32_t addr) { return addr >= kLibraryBase + kLibrarySize; }
// How much zeroed, writable memory Loader::load maps directly above the main
// image; see Loader::imageSlack. A megabyte: the read this was found on was
// 150 KB past the image's end, and a megabyte is what the smallest of a
// device's malloc regions was.
constexpr uint32_t kImageSlackSize = 1u << 20;

class Loader {
public:
    bool load(const Image& img, GuestMemory& memory, std::string* err) {
        return load(img, nullptr, 0, memory, err);
    }
    // The image and the libraries it was linked against, which are loaded
    // beside it and bound to it. Each library is slid to a base of its own --
    // it was built at zero -- and what it exports is what the others' binds
    // resolve against; anything nothing here defines still becomes a trap for
    // a bridge to answer, which is every system symbol.
    // `n_injected` of the libraries, at the front, are somebody's injection
    // rather than the app's own. They are mapped and initialised first -- that
    // is what makes them an injection -- but their exports are consulted
    // *last*, and the difference matters more than it sounds.
    //
    // A bind is answered by the library it names, where that is one of these
    // and defines it; any other by the first definition of the name in the
    // list. A library at the front would stand in front of everything. Two
    // stock Swift dylibs dropped into a guest's mods directory were
    // enough to change which selector one of its call sites resolved to:
    // `[[NSAutoreleasePool alloc] init]` became `[... retain]`, Foundation
    // raised "Cannot retain an autorelease pool", and the launcher went with
    // it. Nothing in the guest or those libraries is at fault -- the guest
    // simply bound a name to a definition it had never seen before.
    //
    // So an injected library adds; it does not silently displace. Interposing
    // is a different feature and would need saying out loud, in the directory
    // or the file's name, so that a person gets it when they mean it rather
    // than when they happen to ship a symbol somebody else already had.
    //
    // `n_later` of the libraries, at the end, are the app's own to open by
    // dlopen as it runs. They are mapped and bound here with the rest, for the
    // list of images is read by every guest thread and is not to grow under
    // one. What they export is nobody's until they are opened, and then only
    // dlsym's: nothing linked is bound to it. Their own binds are asked of
    // themselves where they name themselves, since the modules of one game all
    // define the same entry point, then of a later one they link, then as the
    // others' are. See LibcBridge::openOwnLibrary.
    //
    // A bind of any library's that names the executable is asked of it, and
    // one that names nobody, of the executable first and of the library last.
    bool load(const Image& img, const Image* const* libs, size_t n_libs,
              GuestMemory& memory, std::string* err, size_t n_injected = 0, size_t n_later = 0);
    // The memory mapped directly above the main image's last segment, as
    // [first, second): zeroed and read-write, kImageSlackSize of it from the
    // first host page boundary at or above the image's end. Empty when there
    // is none.
    //
    // On a device an image did not end at the edge of the address space's
    // contents. dyld's own data and the first malloc regions were placed in
    // the megabytes above it, so a load a little way past the image's end
    // read somebody's bytes and went on. Here nothing was mapped between the
    // main image and kLibraryBase, and the same load was a fault. A guest can
    // index a table of ten-byte records by a sound's number before it checks
    // the number is not "none", 0xffff: the byte it reads is then far past its
    // image and is never used.
    //
    // Nothing else is ever placed there: every arena is above the libraries,
    // and the libraries start at kLibraryBase, which the span stays below.
    // From a page boundary of the host's, so that the image's last segment
    // keeps the protection it asked for on the page it ends in.
    //
    // IOS32_IMAGE_SLACK=0 maps nothing, as before.
    std::pair<uint32_t, uint32_t> imageSlack() const { return image_slack_; }
    // Where a library ended up, by install name. Empty if it was not loaded.
    uint32_t libraryBase(std::string_view install_name) const;
    // The slide each library was given, in the order they were handed over.
    const std::vector<std::pair<std::string, uint32_t>>& libraryBases() const {
        return library_bases_;
    }
    // Every image that was loaded, the executable first, each with its slide.
    // Kept here because every Interpreter is given the loader and none of them
    // is given the libraries -- and a nested one that does not know about them
    // stops on "no IR at pc" the moment a callback lands in one.
    const std::vector<std::pair<const Image*, uint32_t>>& images() const {
        return images_;
    }

    const std::vector<Import>& imports() const { return imports_; }
    // How many of images() are somebody's injection rather than the app's own.
    // The main image is images()[0] and the injected ones follow it, so
    // `images().size() > 1 + injected()` is "the app brought libraries of its
    // own" -- which is a different question from "there is more than one image
    // here" the moment anything is injected, and the bridge asks the first one
    // to decide whether a guest can read a class as memory.
    size_t injected() const { return injected_; }
    // Which of images() is the first the app opens as it runs: their number
    // where there is none. And how many the app brought that were there at its
    // launch, neither injected nor opened later.
    size_t firstLater() const { return first_later_; }
    size_t brought() const { return first_later_ > 1 + injected_ ? first_later_ - 1 - injected_ : 0; }
    // Whether image `of` has a bind that names library `on` by what it calls
    // itself; both are places in images().
    bool links(size_t of, size_t on) const;
    // Which of images() begin at the launch, in dyld's order: what a person
    // injected, the app's linked libraries, each after what it links itself,
    // and the executable last. Of each, its +load methods go before its
    // initialisers. Swift's runtime is not among them: its objects are read
    // as memory and its classes are answered by the bridge, and nothing of it
    // waits for a beginning.
    std::vector<size_t> beginnings() const;
    // A symbol a library defines that this side answers anyway, and the
    // library's own address for it. The bridge needs both: it decides what a
    // guest handed it, and for anything that really is the guest's it hands
    // the work back to the implementation it displaced.
    uint32_t overriddenAddress(const std::string& sym) const {
        auto it = overridden_.find(sym);
        return it == overridden_.end() ? 0 : it->second;
    }
    uint32_t importIndexForTrap(uint32_t addr) const;
    // A function pointer the guest asks for at runtime -- alcGetProcAddress,
    // dlsym -- still has to be an address it can branch to. It gets a trap of
    // its own, indistinguishable from a linked import once it exists. Returns
    // 0 if the trap page is full.
    uint32_t trapForSymbol(const std::string& sym) const;
    // Weak coalescing binds that were deliberately left as-is.
    uint32_t coalescedBinds() const { return coalesced_; }
    // Weak imports answered as absent -- bound to null, which is what the
    // guest's own `!= NULL` test is asking about. See the bind loop.
    uint32_t absentBinds() const { return absent_; }
    // Binds another loaded image satisfied, which never became imports.
    uint32_t resolvedBinds() const { return resolved_; }
    static bool isTrap(uint32_t addr) {
        return addr >= kTrapBase && addr < kTrapBase + (1u << 20);
    }
    // See Image::serial. A loader is allocated and freed once per session and
    // the one after it lands on the same address often enough to matter.
    uint64_t serial() const { return serial_; }
    // Everything a finished session's loader still holds, once nothing can
    // run its guest code: every import's name, library and bind sites, the
    // images it was handed -- which the session has deleted by then -- and
    // where each library went. The loader itself stays; see reclaimSession,
    // which says why and which is the caller. An app's imports run to a few
    // hundred kilobytes, and every session left its own behind.
    void releaseTables();

private:
    static uint64_t nextSerial();
    const uint64_t serial_ = nextSerial();

    // How many traps beyond the image's own binds trapForSymbol may hand out.
    // Reserved at load so the vector never reallocates afterwards; see there.
    // OpenAL's extension list and the handful of dlsym lookups a guest makes
    // were a few dozen between them -- until Unity 5, which fills its GLES
    // function table through dlsym and is answered a trap for each of several
    // hundred names, on top of the facet vtables and the hook aliases that
    // take theirs from here too. A guest that ran out was handed a null
    // for MTLCreateSystemDefaultDevice, which Unity calls unchecked. The refusal
    // past it is the one the trap page itself already had.
    static constexpr uint32_t kRuntimeTraps = 8192;

    // Mutable because trapForSymbol() extends it: the table is a directory of
    // guest-visible thunks, not part of the loaded image's identity.
    // The slide each library was given, by install name, so that anything
    // asking where a library went can be told.
    std::vector<std::pair<const Image*, uint32_t>> images_;
    size_t injected_ = 0;
    size_t first_later_ = 0;
    std::pair<uint32_t, uint32_t> image_slack_{0, 0};
    uint32_t resolved_ = 0;
    std::vector<std::pair<std::string, uint32_t>> library_bases_;
    mutable std::vector<Import> imports_;
    // The published length of the above. imports_.size() is read from the
    // interpreter's stop path on one thread while trapForSymbol appends on
    // another, and a plain member read there is a data race; this is the same
    // number with an ordering on it.
    mutable std::atomic<uint32_t> import_count_{0};
    uint32_t coalesced_ = 0;
    uint32_t absent_ = 0;
    std::unordered_map<std::string, uint32_t> overridden_;
};

// Whether an image's entry point reads as no code at all: sixteen zero bytes
// where crt's start (or main) should be. A decrypted dump whose __text was
// written at the wrong offset has its code somewhere after where the header
// says and zeroes at the front, and run as it is the interpreter spends the
// session translating whatever follows without one call ever reaching the
// bridge -- the launcher stood still under its progress bar, with nothing in the
// log. No device could run it either. No compiler begins a function with four
// `andeq r0, r0, r0`, so the launcher says that the file is damaged and does not
// start it.
constexpr uint32_t kEntryBytesRead = 16;
inline bool entryReadsAsDamaged(const GuestMemory& memory, uint32_t entry) {
    entry &= ~1u;
    if (memory.regionEnd(entry) < uint64_t(entry) + kEntryBytesRead) return false;
    for (uint32_t i = 0; i < kEntryBytesRead; ++i)
        if (memory.read<uint8_t>(entry + i)) return false;
    return true;
}

}  // namespace ios32
