#include "macho.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <iterator>

#include "code.h"
#include "ios32/rust/lower.h"
#include "ios32/rust/macho.h"
#include "ir.h"

namespace ios32 {
namespace lower {

void fail(const std::string& m) { throw LowerError{m}; }

// The fault --mutate asked the lowering for, as m32run's probes say it; the
// lowering itself is told with ios32_lower_set_mutation.
uint32_t g_lower_mutate = 0;

namespace {

std::string hex(uint64_t v) {
    char b[24];
    snprintf(b, sizeof(b), "%#llx", static_cast<unsigned long long>(v));
    return b;
}

const char* subtypeName(uint32_t sub) {
    switch (sub) {
        case kCpuSubtypeArmV6: return "armv6";
        case kCpuSubtypeArmV7: return "armv7";
        case kCpuSubtypeArmV7S: return "armv7s";
        default: return nullptr;
    }
}

}  // namespace

// ------------------------------------------------------------------- View

uint8_t View::u8(size_t off) const {
    if (off >= n_) fail("read past end of file at " + hex(off));
    return p_[off];
}

uint16_t View::u16(size_t off) const {
    if (off + 2 > n_ || off + 2 < off) fail("read past end of file at " + hex(off));
    return static_cast<uint16_t>(p_[off] | (p_[off + 1] << 8));
}

uint32_t View::u32(size_t off) const {
    if (off + 4 > n_ || off + 4 < off) fail("read past end of file at " + hex(off));
    return static_cast<uint32_t>(p_[off]) | (static_cast<uint32_t>(p_[off + 1]) << 8) |
           (static_cast<uint32_t>(p_[off + 2]) << 16) |
           (static_cast<uint32_t>(p_[off + 3]) << 24);
}

uint64_t View::u64(size_t off) const {
    return static_cast<uint64_t>(u32(off)) | (static_cast<uint64_t>(u32(off + 4)) << 32);
}

uint32_t View::be32(size_t off) const {
    if (off + 4 > n_ || off + 4 < off) fail("read past end of file at " + hex(off));
    return (static_cast<uint32_t>(p_[off]) << 24) |
           (static_cast<uint32_t>(p_[off + 1]) << 16) |
           (static_cast<uint32_t>(p_[off + 2]) << 8) | static_cast<uint32_t>(p_[off + 3]);
}

View View::slice(size_t off, size_t len) const {
    if (off >= n_) return View(p_ + n_, 0);
    return View(p_ + off, std::min(len, n_ - off));
}

std::string View::cstr(size_t off) const {
    if (off > n_) fail("string offset " + hex(off) + " past end of file");
    const void* nul = memchr(p_ + off, 0, n_ - off);
    if (!nul) fail("unterminated string at " + hex(off));
    return std::string(reinterpret_cast<const char*>(p_ + off),
                       static_cast<const uint8_t*>(nul) - (p_ + off));
}

std::string View::fixed(size_t off, size_t len) const {
    if (off + len > n_ || off + len < off) fail("name field past end of file");
    while (len && p_[off + len - 1] == 0) --len;
    return std::string(reinterpret_cast<const char*>(p_ + off), len);
}

// ------------------------------------------------------------------ MachO

// The reader is rust/crates/ios32-macho: every field below is copied from its
// view of the bytes, and every table is asked of its handle. A refusal is
// its sentence, thrown.
MachO::MachO(const uint8_t* p, size_t n) {
    readInRust(p, n);
}

std::string MachO::arch() const {
    const char* n = subtypeName(cpusubtype & 0xFF);
    if (n) return n;
    return "arm?" + std::to_string(cpusubtype);
}

// ------------------------------------------------------------ the facade

namespace {

std::string text(const Ios32MachoBytes& b) {
    return std::string(reinterpret_cast<const char*>(b.ptr), b.len);
}

std::vector<std::string> texts(const Ios32MachoBytes* list, size_t n) {
    std::vector<std::string> out;
    out.reserve(n);
    for (size_t i = 0; i < n; ++i) out.push_back(text(list[i]));
    return out;
}

// The words function_starts_source has held, by what the Rust reader calls
// each: the three stand-ins for LC_FUNCTION_STARTS are a bit apiece.
const char* const kStartsSources[] = {
    "none",
    "LC_SYMTAB",
    "ObjC metadata",
    "LC_SYMTAB + ObjC metadata",
    "local pointers",
    "LC_SYMTAB + local pointers",
    "ObjC metadata + local pointers",
    "LC_SYMTAB + ObjC metadata + local pointers",
};

// The two sides are compiled apart, and this is what holds one's idea of a
// record to the other's: rust/crates/ios32-core/src/macho.rs asserts the same
// numbers.
static_assert(sizeof(Ios32MachoBytes) == 16 && sizeof(Ios32MachoSegment) == 48 &&
                  sizeof(Ios32MachoSection) == 64 && sizeof(Ios32MachoSymbol) == 24 &&
                  sizeof(Ios32MachoDice) == 8 && sizeof(Ios32MachoRebase) == 8 &&
                  sizeof(Ios32MachoExport) == 24 && sizeof(Ios32MachoBind) == 48 &&
                  sizeof(Ios32MachoView) == 504,
              "the Rust reader's records");
// What a view or a table says of itself, by the numbers
// rust/crates/ios32-core/src/macho.rs holds its enum to on its side.
static_assert(IOS32_MACHO_OK == 0 && IOS32_MACHO_REFUSED == 1 && IOS32_MACHO_GUARDED == 2,
              "Ios32MachoStatus has these numbers");

}  // namespace

void MachO::readInRust(const uint8_t* p, size_t n) {
    rust_.reset(ios32_macho_open(p, n), ios32_macho_free);
    const Ios32MachoView& v = *ios32_macho_view(rust_.get());
    if (v.status != IOS32_MACHO_OK) fail(text(v.error));

    data = View(v.data.ptr, v.data.len);
    fat_archs = texts(v.fat_archs, v.fat_arch_count);
    slice_note = text(v.slice_note);
    cputype = v.cputype;
    cpusubtype = v.cpusubtype;
    filetype = v.filetype;
    ncmds = v.ncmds;
    sizeofcmds = v.sizeofcmds;
    flags = v.flags;

    segments.reserve(v.segment_count);
    for (size_t i = 0; i < v.segment_count; ++i) {
        const Ios32MachoSegment& s = v.segments[i];
        Segment seg;
        seg.segname = text(s.segname);
        seg.vmaddr = s.vmaddr;
        seg.vmsize = s.vmsize;
        seg.fileoff = s.fileoff;
        seg.filesize = s.filesize;
        seg.maxprot = s.maxprot;
        seg.initprot = s.initprot;
        seg.flags = s.flags;
        segments.push_back(std::move(seg));
    }
    sections.reserve(v.section_count);
    for (size_t i = 0; i < v.section_count; ++i) {
        const Ios32MachoSection& s = v.sections[i];
        Section sec;
        sec.sectname = text(s.sectname);
        sec.segname = text(s.segname);
        sec.addr = s.addr;
        sec.size = s.size;
        sec.offset = s.offset;
        sec.align = s.align;
        sec.flags = s.flags;
        sec.reserved1 = s.reserved1;
        sec.reserved2 = s.reserved2;
        sections.push_back(std::move(sec));
    }
    dylibs = texts(v.dylibs, v.dylib_count);
    install_name = text(v.install_name);
    symbols.reserve(v.symbol_count);
    for (size_t i = 0; i < v.symbol_count; ++i) {
        const Ios32MachoSymbol& s = v.symbols[i];
        Symbol sym;
        if (s.name.len) sym.name = text(s.name);
        sym.n_type = s.n_type;
        sym.n_sect = s.n_sect;
        sym.n_desc = s.n_desc;
        sym.value = s.value;
        symbols.push_back(std::move(sym));
    }
    indirect_symbols.assign(v.indirect_symbols, v.indirect_symbols + v.indirect_symbol_count);
    function_starts.assign(v.function_starts, v.function_starts + v.function_start_count);
    thumb_functions.insert(v.thumb_functions, v.thumb_functions + v.thumb_function_count);
    function_starts_source = (v.function_starts_source & IOS32_MACHO_STARTS_FUNCTION_STARTS)
                                 ? "LC_FUNCTION_STARTS"
                                 : kStartsSources[v.function_starts_source & 7];
    objc_seed_note = text(v.objc_seed_note);
    objc_unreadable_classes = texts(v.objc_unreadable_classes, v.objc_unreadable_class_count);
    dice.reserve(v.dice_count);
    for (size_t i = 0; i < v.dice_count; ++i)
        dice.push_back({v.dice[i].offset, v.dice[i].length, v.dice[i].kind});
    memcpy(uuid, v.uuid, sizeof uuid);
    has_uuid = v.has_uuid;
    entry = v.entry;
    min_os = text(v.min_os);
    sdk = text(v.sdk);

    has_symtab_ = v.has_symtab;
    memcpy(symtab_, v.symtab, sizeof symtab_);
    has_dysymtab_ = v.has_dysymtab;
    memcpy(dysymtab_, v.dysymtab, sizeof dysymtab_);
    has_dyld_info_ = v.has_dyld_info;
    memcpy(dyld_info_, v.dyld_info, sizeof dyld_info_);
    memcpy(func_starts_cmd_, v.func_starts_cmd, sizeof func_starts_cmd_);
    memcpy(dice_cmd_, v.dice_cmd, sizeof dice_cmd_);
    has_dice_cmd_ = v.has_dice_cmd;
    has_encryption_ = v.has_encryption;
    cryptid_ = v.cryptid;
}

// ----------------------------------------------------------- dyld opcodes


std::vector<std::pair<std::string, uint32_t>> MachO::exports() const {
    std::vector<std::pair<std::string, uint32_t>> out;
    const Ios32MachoExports& t = *ios32_macho_exports(rust_.get());
    if (t.status != IOS32_MACHO_OK) fail(text(t.error));
    out.reserve(t.count);
    for (size_t i = 0; i < t.count; ++i) out.emplace_back(text(t.items[i].name), t.items[i].address);
    return out;
}

std::vector<std::pair<uint32_t, uint32_t>> MachO::rebases() const {
    std::vector<std::pair<uint32_t, uint32_t>> out;
    const Ios32MachoRebases& t = *ios32_macho_rebases(rust_.get());
    if (t.status != IOS32_MACHO_OK) fail(text(t.error));
    out.reserve(t.count);
    for (size_t i = 0; i < t.count; ++i) out.emplace_back(t.items[i].address, t.items[i].type);
    return out;
}

std::vector<BindEntry> MachO::binds() const {
    const Ios32MachoBinds& t = *ios32_macho_binds(rust_.get());
    if (t.status != IOS32_MACHO_OK) fail(text(t.error));
    std::vector<BindEntry> out;
    out.reserve(t.count);
    for (size_t i = 0; i < t.count; ++i) {
        const Ios32MachoBind& from = t.items[i];
        BindEntry b;
        b.address = from.address;
        b.symbol = text(from.symbol);
        b.library_ordinal = from.library_ordinal;
        b.type = from.type;
        b.addend = from.addend;
        b.flags = from.flags;
        b.lazy = from.lazy;
        b.weak = from.weak;
        b.defined_here = from.defined_here;
        b.definition = from.definition;
        out.push_back(std::move(b));
    }
    return out;
}

uint32_t MachO::prebindingFixes() const {
    const Ios32MachoCount& t = *ios32_macho_prebinding_fixes(rust_.get());
    if (t.status != IOS32_MACHO_OK) fail(text(t.error));
    return t.count;
}

// ----------------------------------------------------------------- lookup

const Segment* MachO::segment(const std::string& name) const {
    for (const Segment& s : segments)
        if (s.segname == name) return &s;
    return nullptr;
}

const Section* MachO::section(const std::string& seg, const std::string& sect) const {
    for (const Section& s : sections)
        if (s.segname == seg && s.sectname == sect) return &s;
    return nullptr;
}

std::vector<uint8_t> MachO::sectionData(const Section& s) const {
    if (s.type() == kSZerofill) return std::vector<uint8_t>(s.size, 0);
    View v = data.slice(s.offset, s.size);
    return std::vector<uint8_t>(v.data(), v.data() + v.size());
}

std::vector<const Section*> MachO::stubSections() const {
    std::vector<const Section*> out;
    for (const Section& s : sections)
        if (s.type() == kSSymbolStubs && s.reserved2) out.push_back(&s);
    return out;
}

bool MachO::read(uint32_t addr, uint32_t size, uint8_t* dst) const {
    for (const Segment& seg : segments) {
        if (seg.segname == "__PAGEZERO") continue;
        if (addr < seg.vmaddr || addr - seg.vmaddr >= seg.vmsize) continue;
        uint32_t delta = addr - seg.vmaddr;
        uint32_t avail = delta < seg.filesize ? seg.filesize - delta : 0;
        if (avail > size) avail = size;
        View v = data.slice(static_cast<size_t>(seg.fileoff) + delta, avail);
        memcpy(dst, v.data(), v.size());
        memset(dst + v.size(), 0, size - v.size());
        return true;
    }
    return false;
}

// ------------------------------------------------- the code, for m32run

// The sections of __TEXT that hold code the linker records function starts in:
// ios32_lower's code_ranges, which the build asks; this is the C++ view of it
// that m32run's lowering differential walks.
std::vector<std::pair<uint32_t, uint32_t>> codeRanges(const MachO& mo) {
    static const char* const kNames[] = {"__text",         "__StaticInit",
                                         "__textcoal_nt",  "__text_startup",
                                         "__constructor",  "__destructor",
                                         "s3e_code"};
    std::vector<std::pair<uint32_t, uint32_t>> out;
    for (const char* name : kNames) {
        if (const Section* sec = mo.section("__TEXT", name)) {
            if (sec->size) out.push_back({sec->addr, sec->addr + sec->size});
        }
    }
    if (const Section* sec = mo.section("__TEXT", "__symbolstub1")) {
        if (sec->size && (sec->flags & 0xffu) == 0 && mo.section("__S3E_DATA", "s3e_data"))
            out.push_back({sec->addr, sec->addr + sec->size});
    }
    std::sort(out.begin(), out.end());
    return out;
}

}  // namespace lower

// What ios32_lower_code answers, by the numbers rust/crates/ios32-core/src/lower.rs
// holds its enum to on its side.
static_assert(IOS32_LOWER_CODE_OK == 0 && IOS32_LOWER_CODE_REFUSED == 1 &&
                  IOS32_LOWER_CODE_OUT_OF_MEMORY == 2,
              "Ios32LowerStatus has these numbers");

// The code map, the records and the pc map of a binary, copied out of what
// ios32_lower_code made: what `m32run --lower-diff frozen-image` records.
bool lowerCodeOf(const uint8_t* macho, size_t n, lower::LoweredCode* out, std::string* err) {
    try {
        lower::MachO mo(macho, n);
        *out = lower::LoweredCode();
        if (!mo.section("__TEXT", "__text")) return true;
        std::unique_ptr<Ios32LowerCode, void (*)(Ios32LowerCode*)> code(
            ios32_lower_code(mo.rust(), nullptr, nullptr), ios32_lower_code_free);
        const Ios32LowerCodeView& v = *ios32_lower_code_view(code.get());
        if (v.status == IOS32_LOWER_CODE_OUT_OF_MEMORY) throw std::bad_alloc();
        if (v.status != IOS32_LOWER_CODE_OK)
            lower::fail(std::string(reinterpret_cast<const char*>(v.error.ptr), v.error.len));
        out->has_text = true;
        out->lo = v.lo;
        out->hi = v.hi;
        const std::pair<const Ios32LowerWords*, std::vector<uint64_t>*> bitmaps[] = {
            {&v.code, &out->code_bits},
            {&v.thumb, &out->thumb_bits},
            {&v.size4, &out->size4_bits},
            {&v.unverified, &out->unverified_bits}};
        for (const auto& [from, to] : bitmaps) to->assign(from->words, from->words + from->count);
        static_assert(sizeof(Ios32LowerStats) == sizeof(lower::CodeStats), "the walk's counts, field for field");
        memcpy(&out->stats, &v.stats, sizeof out->stats);
        const Record* recs = reinterpret_cast<const Record*>(v.records);
        out->code.assign(recs, recs + v.record_count);
        out->pcmap.assign(v.pcmap, v.pcmap + v.pcmap_count);
        return true;
    } catch (const lower::LowerError& e) {
        if (err) *err = e.msg;
        return false;
    } catch (const std::bad_alloc&) {
        if (err) *err = "out of memory building image";
        return false;
    }
}

}  // namespace ios32
