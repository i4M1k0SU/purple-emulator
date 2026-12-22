// Minimal Mach-O reader for 32-bit ARM iOS executables.
//
// Scope is deliberately narrow: what the .i32 image build needs from an
// armv6/armv7/armv7s app binary. Not a general Mach-O library, and not a
// loader -- nothing here maps anything.
//
// Every field read is bounds-checked and every rejection is a thrown
// LowerError, because this parses a file the user chose rather than one the
// build produced. A truncated or hostile binary has to end as a sentence in
// the importer, not as a signal.
//
// The reader itself is rust/crates/ios32-macho. lower::MachO is what the image
// build and the disassembly go on reading: the same fields, filled from the
// Rust reader's view, and the same methods, answered by it. macho.cpp is that
// copying and nothing else: the C++ reader that stood in it while the part
// moved is deleted, and what it read of a binary is on record
// (tests/frozen/macho.txt).
#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <unordered_set>
#include <utility>
#include <vector>

// The Rust reader's handle on a binary; see ios32/rust/macho.h.
struct Ios32Macho;

namespace ios32 {
namespace lower {

// Every rejection, from a truncated header to an arm64-only .ipa, arrives as
// one of these. Threading a bool and an out-parameter through a recursive
// descent over a dozen tables would bury the parse in error plumbing; the
// build has exactly one caller and catches at its boundary.
struct LowerError {
    std::string msg;
};

[[noreturn]] void fail(const std::string& m);

// Guest pointer width. Everything Purple Emulator targets is ILP32.
constexpr uint32_t kPtrMask = 0xFFFFFFFFu;

constexpr uint32_t kMhMagic = 0xFEEDFACEu;
constexpr uint32_t kMhMagic64 = 0xFEEDFACFu;
// mach_header flags
constexpr uint32_t kMhPrebound = 0x10u;
constexpr uint32_t kFatMagic = 0xCAFEBABEu;
constexpr uint32_t kFatCigam = 0xBEBAFECAu;

constexpr int32_t kCpuTypeArm = 12;
constexpr uint32_t kCpuSubtypeArmV6 = 6;
constexpr uint32_t kCpuSubtypeArmV7 = 9;
constexpr uint32_t kCpuSubtypeArmV7S = 11;

constexpr uint32_t kLcReqDyld = 0x80000000u;
constexpr uint32_t kLcSegment = 0x01;
constexpr uint32_t kLcSymtab = 0x02;
constexpr uint32_t kLcUnixthread = 0x05;
constexpr uint32_t kLcDysymtab = 0x0B;
constexpr uint32_t kLcIdDylib = 0x0D;
constexpr uint32_t kLcLoadDylib = 0x0C;
constexpr uint32_t kLcLoadWeakDylib = 0x18 | kLcReqDyld;
constexpr uint32_t kLcUuid = 0x1B;
constexpr uint32_t kLcReexportDylib = 0x1F | kLcReqDyld;
constexpr uint32_t kLcEncryptionInfo = 0x21;
constexpr uint32_t kLcDyldInfo = 0x22;
constexpr uint32_t kLcDyldInfoOnly = 0x22 | kLcReqDyld;
constexpr uint32_t kLcVersionMinIphoneos = 0x25;
constexpr uint32_t kLcFunctionStarts = 0x26;
constexpr uint32_t kLcMain = 0x28 | kLcReqDyld;
constexpr uint32_t kLcDataInCode = 0x29;

// section type (flags & kSectionType)
constexpr uint32_t kSectionType = 0xFF;
constexpr uint32_t kSRegular = 0x0;
constexpr uint32_t kSZerofill = 0x1;
constexpr uint32_t kSNonLazySymbolPointers = 0x6;
constexpr uint32_t kSLazySymbolPointers = 0x7;
constexpr uint32_t kSSymbolStubs = 0x8;

// section attributes (flags & 0xFFFFFF00)
constexpr uint32_t kSAttrPureInstructions = 0x80000000u;

// nlist n_type
constexpr uint8_t kNStab = 0xE0;
constexpr uint8_t kNType = 0x0E;
constexpr uint8_t kNExt = 0x01;
constexpr uint8_t kNUndf = 0x0;
constexpr uint8_t kNSect = 0xE;
constexpr uint8_t kNPext = 0x10;

// nlist n_desc
constexpr uint16_t kNArmThumbDef = 0x0008;
constexpr uint16_t kNWeakRef = 0x0040;
constexpr uint16_t kNWeakDef = 0x0080;

constexpr uint32_t kIndirectSymbolLocal = 0x80000000u;
constexpr uint32_t kIndirectSymbolAbs = 0x40000000u;

constexpr uint32_t kBindTypePointer = 1;
constexpr uint32_t kBindSymbolFlagsWeakImport = 0x1;

struct Section {
    std::string sectname;
    std::string segname;
    uint32_t addr = 0, size = 0, offset = 0, align = 0;
    uint32_t flags = 0, reserved1 = 0, reserved2 = 0;

    uint32_t type() const { return flags & kSectionType; }
};

struct Segment {
    std::string segname;
    uint32_t vmaddr = 0, vmsize = 0, fileoff = 0, filesize = 0;
    uint32_t maxprot = 0, initprot = 0, flags = 0;
};

struct Symbol {
    std::string name;
    uint8_t n_type = 0, n_sect = 0;
    uint16_t n_desc = 0;
    uint32_t value = 0;

    bool isUndefined() const { return (n_type & kNType) == kNUndf; }
    bool isExternal() const { return (n_type & kNExt) != 0; }
    bool isStab() const { return (n_type & kNStab) != 0; }
    bool isThumb() const { return (n_desc & kNArmThumbDef) != 0; }
    int32_t libraryOrdinal() const { return (n_desc >> 8) & 0xFF; }
};

struct DiceEntry {
    uint32_t offset;  // file offset
    uint16_t length;
    uint16_t kind;
};

struct BindEntry {
    uint32_t address = 0;
    std::string symbol;
    int32_t library_ordinal = 0;
    uint32_t type = 0;
    int64_t addend = 0;
    uint32_t flags = 0;
    bool lazy = false;
    bool weak = false;
    // A classic bind names its symbol by index, so the symbol itself is known
    // whatever its name is: whether the image defines it, and where, with the
    // Thumb bit a pointer to it carries. What answers a bind whose symbol has
    // no name left to look up. See localDefinitions in image.cpp.
    bool defined_here = false;
    uint32_t definition = 0;
};

// A bounds-checked window on the file. `slice` clamps rather than throwing,
// which is what a Mach-O needs: a segment may legitimately claim more file
// than a stripped-down copy still holds, and the image build carries the short
// payload forward the same way the reference implementation does.
class View {
public:
    View() = default;
    View(const uint8_t* p, size_t n) : p_(p), n_(n) {}

    const uint8_t* data() const { return p_; }
    size_t size() const { return n_; }

    uint8_t u8(size_t off) const;
    uint16_t u16(size_t off) const;
    uint32_t u32(size_t off) const;
    uint64_t u64(size_t off) const;
    // Fat headers are the one big-endian structure in the file.
    uint32_t be32(size_t off) const;

    View slice(size_t off, size_t len) const;
    // NUL-terminated string; throws when the terminator is not in the window.
    std::string cstr(size_t off) const;
    // Fixed-width NUL-padded field, as segment and section names are stored: a
    // name that fills the field has no terminator at all.
    std::string fixed(size_t off, size_t len) const;

private:
    const uint8_t* p_ = nullptr;
    size_t n_ = 0;
};

class MachO {
public:
    MachO(const uint8_t* data, size_t n);

    // The thin slice, which is the whole file unless it came out of a fat one.
    View data;
    // Every architecture the container held, in order, for the error message
    // when none of them is one we can run.
    std::vector<std::string> fat_archs;
    // Which slices of a universal binary were passed over and why, when the
    // preferred one could not be used: empty for a thin file and for a fat one
    // whose best slice was whole.
    std::string slice_note;

    uint32_t cputype = 0, cpusubtype = 0, filetype = 0;
    uint32_t ncmds = 0, sizeofcmds = 0, flags = 0;

    std::vector<Segment> segments;
    std::vector<Section> sections;
    std::vector<std::string> dylibs;  // index 0 == library ordinal 1
    // What a library calls itself, from LC_ID_DYLIB. Empty for an executable,
    // and the name a bind in another image uses to say which library it wants.
    std::string install_name;
    std::vector<Symbol> symbols;
    std::vector<uint32_t> indirect_symbols;
    std::vector<uint32_t> function_starts;      // thumb bit stripped
    std::unordered_set<uint32_t> thumb_functions;
    const char* function_starts_source = "none";
    // Why the Objective-C metadata answered nothing, when it was asked and
    // could not be read at all -- which is not the same as an image that has
    // none. Empty otherwise.
    std::string objc_seed_note;
    // Entries in the class and category lists that do not point at one. Empty
    // for every well-formed image; see objc.rs of rust/crates/ios32-macho.
    std::vector<std::string> objc_unreadable_classes;
    std::vector<DiceEntry> dice;
    uint8_t uuid[16] = {};
    bool has_uuid = false;
    uint32_t entry = 0;
    std::string min_os, sdk;

    std::string arch() const;
    bool isEncrypted() const { return has_encryption_ && cryptid_ != 0; }

    // [(address, type)] from the rebase opcode stream.
    std::vector<std::pair<uint32_t, uint32_t>> rebases() const;
    // [(symbol, address)] out of the export trie -- which is where a library
    // publishes, and not its symbol table. libswiftCore has 413 global
    // symbols and 12,016 exports, and every Swift name an app binds to is
    // among the second set only.
    //
    // An image with no LC_DYLD_INFO at all predates the trie, and its symbol
    // table is where it publishes: the external symbols defined in a section,
    // less the private externs, which is what dyld's classic loader searched.
    // Addresses are relative to the image's first segment, as the trie's are,
    // with the thumb bit from N_ARM_THUMB_DEF.
    std::vector<std::pair<std::string, uint32_t>> exports() const;
    // All binds: regular + weak + lazy, flattened.
    std::vector<BindEntry> binds() const;
    // How many external relocations of a prebound image point at a symbol it
    // defines itself and read differently as dyld's addend than as the
    // slot whole. Zero for an image that is not prebound.
    uint32_t prebindingFixes() const;

    const Segment* segment(const std::string& name) const;
    const Section* section(const std::string& seg, const std::string& sect) const;
    std::vector<uint8_t> sectionData(const Section& s) const;

    // Every symbol-stub section, whatever the linker chose to call it. The
    // name has changed across toolchains -- __symbolstub1, __symbol_stub4,
    // __picsymbolstub4 -- while the section type never has.
    std::vector<const Section*> stubSections() const;

    // `size` bytes at guest address `addr`, into `dst`. False when nothing
    // maps the address; a segment whose vmsize outruns its file payload
    // zero-fills the tail, which is how __bss reads.
    bool read(uint32_t addr, uint32_t size, uint8_t* dst) const;

    // The Rust reader's handle on these bytes, never null: the tables above
    // are asked of it, and so is what the image build asks of a binary
    // without wanting the fields.
    const Ios32Macho* rust() const { return rust_.get(); }

private:
    // m32run --macho-frozen, which digests every field of one of these, and
    // its fuzz, which damages a binary where its tables are.
    friend struct MachODiff;
    friend struct MachOFuzz;
    // Every field from the Rust reader's view. Throws its refusal.
    void readInRust(const uint8_t* data, size_t n);
    // Shared, because a MachO is copied and the handle is not: it is freed
    // with the last copy.
    std::shared_ptr<Ios32Macho> rust_;

    // What the reader noted of the load commands, as its view has it. Nothing
    // here reads a table by them any more -- the handle is asked -- and they
    // are kept because the record of a binary's fields has them in it.
    bool has_symtab_ = false;
    uint32_t symtab_[4] = {};
    bool has_dysymtab_ = false;
    uint32_t dysymtab_[18] = {};
    bool has_dyld_info_ = false;
    uint32_t dyld_info_[10] = {};
    uint32_t func_starts_cmd_[2] = {};
    uint32_t dice_cmd_[2] = {};
    bool has_dice_cmd_ = false;
    bool has_encryption_ = false;
    uint32_t cryptid_ = 0;
};

}  // namespace lower
}  // namespace ios32
