// Part of core/host/m32run.cpp: --macho-frozen, the Mach-O reader held to its
// record, and --image-format.
//
// The Mach-O reader is rust/crates/ios32-macho, reached through lower::MachO
// as the image build reaches it. While the C++ reader it was written from was
// kept, --macho-diff read each file with one and then the other and compared
// every field, each table, and what the launcher asks of a binary without
// wanting the fields, and --macho-fuzz did the same for a few thousand
// damaged copies of a binary. What both answered is on record
// (core/host/frozen.h, tests/frozen/macho.txt):
//
// --macho-frozen FILE record | RECORD | list NAME is the reader, and
// everything --macho-diff compared of it as digests held to the record. A
// binary is named by the SHA-256 of its bytes and has a line for its fields,
// one for each of the three tables with how many entries it has, and one for
// what the launcher asks; or one line that says it was refused, or guarded,
// with a digest of the sentence. A guard is the reader's own word for an
// input it refuses for its size or its shape before it reads further: the
// C++ answered those by running out of memory or of stack, and was not asked.
// --macho-frozen fuzz FILE ... is the damaged copies through the same, 64
// copies of a kind of damage a line. `--tamper field|table|launcher` in front
// spoils what one binary in three answers, to see the record notice.

#include <array>

namespace ios32 {
namespace lower {

// Named a friend by lower::MachO, for the fields a caller has no use for and a
// record does.
struct MachODiff {
    // Every field of one reading, the private ones too, as a digest: what two
    // readings were compared in, field by field, while there were two
    // readers. `file` is where the bytes the reading was made of begin.
    static uint64_t digest(const MachO& a, const uint8_t* file);
};

namespace {

std::string num(uint64_t v) { return std::to_string(v); }

}  // namespace

uint64_t MachODiff::digest(const MachO& a, const uint8_t* file) {
    using frozen::fnvOf;
    using frozen::fnvText;
    uint64_t h = frozen::kSeed;
    auto texts = [&](const std::vector<std::string>& list) {
        h = fnvOf(h, uint64_t(list.size()));
        for (const std::string& s : list) h = fnvText(h, s);
    };
    auto words = [&](const std::vector<uint32_t>& list) {
        h = fnvOf(h, uint64_t(list.size()));
        if (!list.empty()) h = frozen::fnv(h, list.data(), list.size() * 4);
    };
    // The slice: where it begins in the file, and how long it is.
    h = fnvOf(h, uint64_t(a.data.data() - file));
    h = fnvOf(h, uint64_t(a.data.size()));
    texts(a.fat_archs);
    h = fnvText(h, a.slice_note);
    for (uint32_t v : {a.cputype, a.cpusubtype, a.filetype, a.ncmds, a.sizeofcmds, a.flags}) h = fnvOf(h, v);
    h = fnvOf(h, uint64_t(a.segments.size()));
    for (const Segment& x : a.segments) {
        h = fnvText(h, x.segname);
        for (uint32_t v : {uint32_t(x.vmaddr), uint32_t(x.vmsize), uint32_t(x.fileoff), uint32_t(x.filesize),
                           uint32_t(x.maxprot), uint32_t(x.initprot), uint32_t(x.flags)})
            h = fnvOf(h, v);
    }
    h = fnvOf(h, uint64_t(a.sections.size()));
    for (const Section& x : a.sections) {
        h = fnvText(h, x.sectname);
        h = fnvText(h, x.segname);
        for (uint32_t v : {uint32_t(x.addr), uint32_t(x.size), uint32_t(x.offset), uint32_t(x.align),
                           uint32_t(x.flags), uint32_t(x.reserved1), uint32_t(x.reserved2)})
            h = fnvOf(h, v);
    }
    texts(a.dylibs);
    h = fnvText(h, a.install_name);
    h = fnvOf(h, uint64_t(a.symbols.size()));
    for (const Symbol& x : a.symbols) {
        h = fnvText(h, x.name);
        for (uint32_t v : {uint32_t(x.n_type), uint32_t(x.n_sect), uint32_t(x.n_desc), uint32_t(x.value)})
            h = fnvOf(h, v);
    }
    words(a.indirect_symbols);
    words(a.function_starts);
    std::vector<uint32_t> thumb(a.thumb_functions.begin(), a.thumb_functions.end());
    std::sort(thumb.begin(), thumb.end());
    words(thumb);
    h = fnvText(h, a.function_starts_source);
    h = fnvText(h, a.objc_seed_note);
    texts(a.objc_unreadable_classes);
    h = fnvOf(h, uint64_t(a.dice.size()));
    for (const DiceEntry& x : a.dice)
        for (uint32_t v : {uint32_t(x.offset), uint32_t(x.length), uint32_t(x.kind)}) h = fnvOf(h, v);
    h = frozen::fnv(h, a.uuid, sizeof a.uuid);
    h = fnvOf(h, uint8_t(a.has_uuid));
    h = fnvOf(h, a.entry);
    h = fnvText(h, a.min_os);
    h = fnvText(h, a.sdk);
    for (bool v : {a.has_symtab_, a.has_dysymtab_, a.has_dyld_info_, a.has_dice_cmd_, a.has_encryption_})
        h = fnvOf(h, uint8_t(v));
    h = fnvOf(h, uint32_t(a.cryptid_));
    h = frozen::fnv(h, a.symtab_, sizeof a.symtab_);
    h = frozen::fnv(h, a.dysymtab_, sizeof a.dysymtab_);
    h = frozen::fnv(h, a.dyld_info_, sizeof a.dyld_info_);
    h = frozen::fnv(h, a.func_starts_cmd_, sizeof a.func_starts_cmd_);
    h = frozen::fnv(h, a.dice_cmd_, sizeof a.dice_cmd_);
    h = fnvText(h, a.arch());
    h = fnvOf(h, uint8_t(a.isEncrypted()));
    // What the helpers left in C++ make of the fields.
    h = fnvOf(h, uint64_t(a.stubSections().size()));
    for (const Section& s : a.sections) {
        uint8_t x[8] = {};
        const bool rx = a.read(s.addr, sizeof x, x);
        h = fnvOf(h, uint8_t(rx));
        h = frozen::fnv(h, x, sizeof x);
    }
    return h;
}

}  // namespace lower

namespace {

bool readWhole(const char* path, std::vector<uint8_t>* out) {
    FILE* f = fopen(path, "rb");
    if (!f) return false;
    uint8_t buf[1 << 16];
    for (size_t got; (got = fread(buf, 1, sizeof buf, f)) > 0;)
        out->insert(out->end(), buf, buf + got);
    fclose(f);
    return true;
}

// What one engine made of a question: an answer, a refusal in the reader's
// words, or an exception that is no refusal of the reader's.
template <typename T>
struct Said {
    bool ok = false;
    std::string refusal;
    T value{};
};

std::string bytesText(const Ios32MachoBytes& b) {
    return std::string(reinterpret_cast<const char*>(b.ptr), b.len);
}

// ---- one reader against its record

enum class MachoTamper { None, Field, Table, Launcher };

// What the reader makes of a binary: a line for each part of what the two
// readers were compared in, named `name` and the part.
struct MachoFrozen {
    MachoTamper tamper = MachoTamper::None;
    uint64_t asked = 0, tampered = 0;
    // What the reader's guards said, and of how many readings.
    std::map<std::string, uint64_t> guards;
    bool spoil(MachoTamper what) {
        if (tamper != what || asked % 3 != 1) return false;
        ++tampered;
        return true;
    }
};

struct MachoPart {
    std::string part;
    uint64_t count, digest;
};

// One reading: an answer, or the sentence it was refused with.
template <typename T, typename F>
Said<T> askMine(F f) {
    Said<T> said;
    try {
        said.value = f();
        said.ok = true;
    } catch (const lower::LowerError& e) {
        said.refusal = e.msg;
    } catch (const std::exception& e) {
        said.refusal = std::string("[not a LowerError] ") + e.what();
    }
    return said;
}

std::vector<MachoPart> machoFrozenOne(const std::vector<uint8_t>& file, bool launcher, MachoFrozen* z,
                                      std::string* summary) {
    using frozen::fnvOf;
    using frozen::fnvText;
    using lower::MachO;
    ++z->asked;
    std::vector<MachoPart> out;
    std::vector<std::string> guarded;
    // The reader's guards first, by its own handle: a guarded binary is a
    // line that says so, and is put to nothing else.
    {
        std::unique_ptr<Ios32Macho, void (*)(Ios32Macho*)> h(ios32_macho_open(file.data(), file.size()),
                                                             ios32_macho_free);
        const Ios32MachoView& v = *ios32_macho_view(h.get());
        if (v.status == IOS32_MACHO_GUARDED) {
            *summary = "guarded: " + bytesText(v.error);
            ++z->guards[bytesText(v.error)];
            out.push_back({"guarded", 1, fnvText(frozen::kSeed, bytesText(v.error))});
            return out;
        }
        if (v.status == IOS32_MACHO_OK) {
            const Ios32MachoRebases& r = *ios32_macho_rebases(h.get());
            const Ios32MachoExports& e = *ios32_macho_exports(h.get());
            const Ios32MachoBinds& b = *ios32_macho_binds(h.get());
            if (r.status == IOS32_MACHO_GUARDED) guarded.push_back("rebases: " + bytesText(r.error));
            if (e.status == IOS32_MACHO_GUARDED) guarded.push_back("exports: " + bytesText(e.error));
            if (b.status == IOS32_MACHO_GUARDED) guarded.push_back("binds: " + bytesText(b.error));
            for (const Ios32MachoBytes* why : {r.status == IOS32_MACHO_GUARDED ? &r.error : nullptr,
                                               e.status == IOS32_MACHO_GUARDED ? &e.error : nullptr,
                                               b.status == IOS32_MACHO_GUARDED ? &b.error : nullptr})
                if (why) ++z->guards[bytesText(*why)];
        }
    }
    auto guard = [&](const char* table) -> const std::string* {
        for (const std::string& g : guarded)
            if (g.compare(0, strlen(table), table) == 0) return &g;
        return nullptr;
    };
    const auto mine =
        askMine<std::shared_ptr<MachO>>([&] { return std::make_shared<MachO>(file.data(), file.size()); });
    if (!mine.ok) {
        *summary = "refused: " + mine.refusal;
        out.push_back({"refused", 1, fnvText(frozen::kSeed, mine.refusal)});
    } else {
        const MachO& a = *mine.value;
        uint64_t fields = lower::MachODiff::digest(a, file.data());
        if (z->spoil(MachoTamper::Field)) fields ^= 1;
        out.push_back({"fields", a.symbols.size(), fields});
        *summary = a.arch() + " " + lower::num(a.symbols.size()) + " symbols " +
                   lower::num(a.function_starts.size()) + " starts (" + a.function_starts_source + ")";
        using Rebases = std::vector<std::pair<uint32_t, uint32_t>>;
        using Exports = std::vector<std::pair<std::string, uint32_t>>;
        using Binds = std::vector<lower::BindEntry>;
        // A table: its entries, or the sentence it was refused or guarded with.
        auto table = [&](const char* name, bool ok, const std::string& refusal, uint64_t count, uint64_t h) {
            if (const std::string* g = guard(name)) {
                out.push_back({name, 0, fnvText(fnvText(frozen::kSeed, "guarded"), *g)});
                *summary += std::string("; ") + *g;
                return;
            }
            if (!ok) h = fnvText(fnvText(frozen::kSeed, "refused"), refusal);
            if (z->spoil(MachoTamper::Table)) h ^= 1;
            out.push_back({name, ok ? count : 0, h});
            *summary += " " + (ok ? lower::num(count) : "no") + " " + name;
        };
        {
            const auto x = guard("rebases") ? Said<Rebases>() : askMine<Rebases>([&] { return a.rebases(); });
            uint64_t h = frozen::kSeed;
            for (const auto& p : x.value) h = fnvOf(fnvOf(h, p.first), p.second);
            table("rebases", x.ok, x.refusal, x.value.size(), h);
        }
        {
            const auto x = guard("exports") ? Said<Exports>() : askMine<Exports>([&] { return a.exports(); });
            uint64_t h = frozen::kSeed;
            for (const auto& p : x.value) h = fnvOf(fnvText(h, p.first), p.second);
            table("exports", x.ok, x.refusal, x.value.size(), h);
        }
        {
            const auto x = guard("binds") ? Said<Binds>() : askMine<Binds>([&] { return a.binds(); });
            uint64_t h = frozen::kSeed;
            for (const lower::BindEntry& m : x.value) {
                h = fnvText(fnvOf(h, m.address), m.symbol);
                h = fnvOf(fnvOf(fnvOf(fnvOf(h, m.library_ordinal), m.type), m.addend), m.flags);
                h = fnvOf(fnvOf(fnvOf(fnvOf(h, uint8_t(m.lazy)), uint8_t(m.weak)), uint8_t(m.defined_here)),
                          m.definition);
            }
            const auto fixes = askMine<uint32_t>([&] { return a.prebindingFixes(); });
            h = fnvText(fnvOf(fnvOf(h, uint8_t(fixes.ok)), fixes.value), fixes.refusal);
            table("binds", x.ok, x.refusal, x.value.size(), h);
            if (fixes.ok && fixes.value) *summary += " " + lower::num(fixes.value) + " prebinding fixes";
        }
    }
    if (launcher) {
        uint64_t h = frozen::kSeed;
        auto number = [&](const Said<uint32_t>& s) { h = fnvText(fnvOf(fnvOf(h, uint8_t(s.ok)), s.value), s.refusal); };
        number(askMine<uint32_t>([&] {
            const uint32_t n = ios32_image_substitution_count_for(file.data(), file.size());
            // A file that does not parse is said in the reader's own words, as it was thrown.
            if (n == UINT32_MAX) MachO(file.data(), file.size());
            return n;
        }));
        number(askMine<uint32_t>([&] { return ios32_image_prebinding_fixes_for(file.data(), file.size()); }));
        uint32_t sub = 0, entry = 0, base = 0, size = 0;
        if (mine.ok) {
            const MachO& b = *mine.value;
            sub = b.cpusubtype & 0xFF;
            entry = b.entry & ~1u;
            bool any = false;
            uint32_t end = 0;
            for (const lower::Segment& seg : b.segments) {
                if (seg.segname == "__PAGEZERO" || !seg.vmsize) continue;
                if (!any || seg.vmaddr < base) base = seg.vmaddr;
                if (!any || seg.vmaddr + seg.vmsize > end) end = seg.vmaddr + seg.vmsize;
                any = true;
            }
            size = end - base;
        }
        const uint32_t asked[][4] = {
            {sub, entry, base, size},          {0, entry, base, size},
            {sub ^ 2, entry, base, size},      {sub, entry + 2, base, size},
            {sub, entry, base + 0x1000, size}, {sub, entry, base, size + 4},
        };
        std::string answers;
        for (const auto& q : asked) {
            const auto u = askMine<bool>(
                [&] { return ios32_image_header_is_of(q[0], q[1], q[2], q[3], file.data(), file.size()); });
            answers += !u.ok ? '!' : u.value ? 'y' : 'n';
            h = fnvText(h, u.refusal);
        }
        h = fnvText(h, answers);
        const size_t head = file.size() < 4096 ? file.size() : 4096;
        h = fnvOf(h, uint64_t(ios32_image_code_hash(file.data(), head)));
        if (z->spoil(MachoTamper::Launcher)) h ^= 1;
        out.push_back({"launcher", 1, h});
        *summary += "; the launcher's header questions " + answers;
    }
    return out;
}

int machoFuzzRun(const std::vector<const char*>& paths, MachoFrozen* z, frozen::Chunk* chunk);

// m32run --macho-frozen [--tamper field|table|launcher] [fuzz] FILE record | RECORD | list NAME
int machoFrozenMain(int argc, char** argv) {
    MachoFrozen z;
    int i = 2;
    if (i + 1 < argc && !strcmp(argv[i], "--tamper")) {
        const std::string what = argv[i + 1];
        z.tamper = what == "field" ? MachoTamper::Field : what == "table" ? MachoTamper::Table
                   : what == "launcher" ? MachoTamper::Launcher : MachoTamper::None;
        if (z.tamper == MachoTamper::None) i = argc;
        i += 2;
    }
    const bool fuzz = i < argc && !strcmp(argv[i], "fuzz");
    if (fuzz) ++i;
    const frozen::Ask ask = i + 1 < argc ? frozen::ask(argc - i - 1, argv + i + 1) : frozen::Ask();
    if (!ask.given) {
        fprintf(stderr, "usage: m32run --macho-frozen [--tamper field|table|launcher] [fuzz] <macho> "
                        "record | <record> | list <line>\n");
        return 2;
    }
    const char* path = argv[i];
    std::vector<uint8_t> file;
    if (!readWhole(path, &file)) {
        fprintf(stderr, "open %s: %s\n", path, strerror(errno));
        return 2;
    }
    frozen::Chunk chunk;
    chunk.list = ask.list;
    const std::string prefix = std::string(fuzz ? "macho-fuzz/" : "macho/") + frozen::sha256(path) + "/";
    std::string summary;
    if (fuzz) {
        const int r = machoFuzzRun({path}, &z, &chunk);
        if (r) return r;
        chunk.end();
    } else {
        for (const MachoPart& p : machoFrozenOne(file, /*launcher=*/true, &z, &summary)) {
            // One binary asked alone is the one --tamper spoils.
            chunk.lines.add(prefix + p.part, p.count, p.digest ^ (z.tamper != MachoTamper::None && !z.tampered));
            if (ask.list && prefix + p.part == ask.list)
                printf("%s: %s (%llu, %016llx)\n", ask.list, summary.c_str(), (unsigned long long)p.count,
                       (unsigned long long)p.digest);
        }
    }
    if (ask.list) {
        if (chunk.found()) return 0;
        fprintf(stderr, "macho-frozen: no line %s\n", ask.list);
        return 2;
    }
    if (ask.path) {
        printf("macho-frozen: %llu readings", (unsigned long long)z.asked);
        if (!fuzz) printf(": %s", summary.c_str());
        if (z.tamper != MachoTamper::None) printf("; tampered with");
        printf("\n");
        for (const auto& g : z.guards)
            printf("guarded\t%llu\t%s\n", (unsigned long long)g.second, g.first.c_str());
    }
    return frozen::finish(ask, prefix, chunk.lines);
}

// The damaged copies of a binary.
//
// A reader of files the user chose meets files nobody wrote on purpose: cut
// short by a failed copy, patched by a tool that got an offset wrong, glued
// into a universal binary by hand. What is on record is not only every binary
// there is but every sentence a broken one ends in, so the damage is made
// here, where it can be made by the thousand without a file each:
//
//   - cut at every load command's start and a few bytes past it, at each
//     table the commands point at, and at each segment's end;
//   - one bit flipped, in the header and the commands, in each table and each
//     opcode stream, and in the Objective-C metadata;
//   - a count or a size or an offset made enormous, or nought: every word of
//     the commands that is one;
//   - the opcode streams begun with a repeat of 2^40, and the export trie
//     with a child that is its own parent;
//   - the binary wrapped into universal ones whose slices overlap, coincide,
//     hold their own container, run past the end, or are no Mach-O.
//
// The same damage every time: the bits come from a generator seeded with the
// file's length.

// The kind of damage `what` names, which is the line a copy's answer goes to.
std::string fuzzKind(const std::string& what) {
    if (what == "as it is") return "whole";
    if (what.compare(0, 7, "cut to ") == 0) return "cut";
    if (what.compare(0, 4, "bit ") == 0) return "bit";
    if (what.compare(0, 5, "fat: ") == 0) return "fat";
    if (what.find(" begun with a repeat without end") != std::string::npos) return "endless";
    return "word";
}

// The reader's answer for a damaged copy, into the line of its kind.
struct FuzzFrozen {
    MachoFrozen* z = nullptr;
    frozen::Chunk* chunk = nullptr;
    std::string prefix, kind;
    uint64_t in_kind = 0;
};

void fuzzFrozenOne(const std::string& what, const std::vector<uint8_t>& bytes, bool launcher, FuzzFrozen* f) {
    const std::string kind = fuzzKind(what);
    if (kind != f->kind || f->in_kind % 64 == 0) {
        if (kind != f->kind) f->in_kind = 0;
        f->kind = kind;
        char nth[16];
        snprintf(nth, sizeof nth, "/%03llu", (unsigned long long)(f->in_kind / 64));
        f->chunk->begin(f->prefix + kind + nth, false);
    }
    ++f->in_kind;
    std::string summary;
    uint64_t h = frozen::kSeed;
    for (const MachoPart& p : machoFrozenOne(bytes, launcher, f->z, &summary))
        h = frozen::fnvOf(frozen::fnvOf(frozen::fnvText(h, p.part), p.count), p.digest);
    ++f->chunk->count;
    f->chunk->answer = frozen::fnvOf(f->chunk->answer, h);
    if (f->chunk->listed())
        printf("%s %s: %s, answered %016llx\n", f->chunk->name.c_str(), what.c_str(), summary.c_str(),
               (unsigned long long)h);
}

}  // namespace

namespace lower {

struct MachOFuzz {
    // (what it is, where it starts in the slice, how long it is)
    struct Region {
        std::string name;
        size_t off, len;
    };
    // Every word of the commands that is a count, a size or an offset.
    static void words(const std::vector<uint8_t>& file,
                      std::vector<std::pair<std::string, size_t>>* out);
    static std::vector<Region> regions(const MachO& mo);
};

void MachOFuzz::words(const std::vector<uint8_t>& file,
                      std::vector<std::pair<std::string, size_t>>* out) {
    View v(file.data(), file.size());
    if (file.size() < 28 || v.u32(0) != kMhMagic) return;
    out->push_back({"sizeofcmds", 20});
    size_t pos = 28;
    const uint32_t ncmds = v.u32(16);
    for (uint32_t i = 0; i < ncmds && pos + 8 <= file.size(); ++i) {
        const uint32_t cmd = v.u32(pos), size = v.u32(pos + 4);
        if (size < 8 || pos + size > file.size()) break;
        const std::string at = "command " + std::to_string(i) + " ";
        out->push_back({at + "cmdsize", pos + 4});
        auto run = [&](const char* name, size_t first, size_t count) {
            for (size_t k = 0; k < count && first + k * 4 + 4 <= size; ++k)
                out->push_back({at + name + "[" + std::to_string(k) + "]", pos + first + k * 4});
        };
        if (cmd == kLcSegment) {
            run("segment", 24, 8);
            const uint32_t nsects = size >= 56 ? v.u32(pos + 48) : 0;
            for (uint32_t s = 0; s < nsects && 56 + (s + 1) * 68 <= size; ++s)
                run(("section " + std::to_string(s)).c_str(), 56 + s * 68 + 32, 9);
        } else if (cmd == kLcSymtab) {
            run("symtab", 8, 4);
        } else if (cmd == kLcDysymtab) {
            run("dysymtab", 8, 18);
        } else if (cmd == kLcDyldInfo || cmd == kLcDyldInfoOnly) {
            run("dyld_info", 8, 10);
        } else if (cmd == kLcFunctionStarts || cmd == kLcDataInCode) {
            run("linkedit_data", 8, 2);
        } else if (cmd == kLcIdDylib || cmd == kLcLoadDylib || cmd == kLcLoadWeakDylib) {
            run("dylib", 8, 1);
        } else if (cmd == kLcEncryptionInfo) {
            run("encryption", 8, 3);
        } else if (cmd == kLcMain || cmd == kLcUnixthread) {
            run("entry", 8, 2);
        }
        pos += size;
    }
}

std::vector<MachOFuzz::Region> MachOFuzz::regions(const MachO& mo) {
    std::vector<Region> out;
    out.push_back({"the commands", 0, 28 + static_cast<size_t>(mo.sizeofcmds)});
    if (mo.has_symtab_) {
        out.push_back({"the symbols", mo.symtab_[0], static_cast<size_t>(mo.symtab_[1]) * 12});
        out.push_back({"the strings", mo.symtab_[2], mo.symtab_[3]});
    }
    if (mo.has_dysymtab_) {
        out.push_back(
            {"the indirect symbols", mo.dysymtab_[12], static_cast<size_t>(mo.dysymtab_[13]) * 4});
        out.push_back({"the external relocations", mo.dysymtab_[14],
                       static_cast<size_t>(mo.dysymtab_[15]) * 8});
    }
    if (mo.has_dyld_info_) {
        const char* const names[] = {"the rebase stream", "the bind stream", "the weak bind stream",
                                     "the lazy bind stream", "the export trie"};
        for (int k = 0; k < 5; ++k)
            out.push_back({names[k], mo.dyld_info_[k * 2], mo.dyld_info_[k * 2 + 1]});
    }
    if (mo.func_starts_cmd_[1])
        out.push_back({"the function starts", mo.func_starts_cmd_[0], mo.func_starts_cmd_[1]});
    if (mo.has_dice_cmd_) out.push_back({"the data in code", mo.dice_cmd_[0], mo.dice_cmd_[1]});
    for (const Section& s : mo.sections) {
        const bool objc = s.sectname.compare(0, 6, "__objc") == 0;
        const bool pointers =
            s.type() == kSNonLazySymbolPointers || s.type() == kSLazySymbolPointers;
        if ((objc || pointers) && s.type() != kSZerofill)
            out.push_back({s.segname + "," + s.sectname, s.offset, s.size});
    }
    for (const Segment& s : mo.segments)
        out.push_back({"segment " + s.segname, s.fileoff, s.filesize});
    return out;
}

}  // namespace lower

namespace {

void put32le(std::vector<uint8_t>& b, size_t at, uint32_t v) {
    if (at + 4 > b.size()) return;
    for (int k = 0; k < 4; ++k) b[at + k] = static_cast<uint8_t>(v >> (8 * k));
}

void push32be(std::vector<uint8_t>& b, uint32_t v) {
    for (int k = 3; k >= 0; --k) b.push_back(static_cast<uint8_t>(v >> (8 * k)));
}

// A universal binary of the slices given: (cputype, cpusubtype, offset, size),
// over `body`, which begins where the header of `room` bytes ends.
std::vector<uint8_t> fatOf(const std::vector<std::array<uint32_t, 4>>& slices, uint32_t count,
                           size_t room, const std::vector<uint8_t>& body) {
    std::vector<uint8_t> out;
    push32be(out, lower::kFatMagic);
    push32be(out, count);
    for (const auto& s : slices) {
        for (uint32_t w : s) push32be(out, w);
        push32be(out, 0);
    }
    out.resize(room > out.size() ? room : out.size(), 0);
    out.insert(out.end(), body.begin(), body.end());
    return out;
}

// The damaged copies of each binary through the reader, into `chunk`'s lines.
int machoFuzzRun(const std::vector<const char*>& paths, MachoFrozen* z, frozen::Chunk* chunk) {
    using lower::MachOFuzz;
    for (const char* path : paths) {
        std::vector<uint8_t> file;
        if (!readWhole(path, &file)) {
            fprintf(stderr, "open %s: %s\n", path, strerror(errno));
            return 2;
        }
        int made = 0;
        FuzzFrozen one;
        one.z = z;
        one.chunk = chunk;
        one.prefix = "macho-fuzz/" + frozen::sha256(path) + "/";
        auto run = [&](const std::string& what, const std::vector<uint8_t>& bytes) {
            // The launcher's questions read the file five times over, so they
            // are asked of one copy in sixteen.
            fuzzFrozenOne(what, bytes, made++ % 16 == 0, &one);
        };
        uint64_t rng = 0x9E3779B97F4A7C15ull ^ file.size();
        auto next = [&] {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            return rng;
        };

        run("as it is", file);

        // The slice the readers take, for where its tables are. A universal
        // binary is damaged as a whole and through its first readable slice.
        std::vector<MachOFuzz::Region> regions;
        size_t slice_off = 0;
        // Where the tables are is the reader's to say.
        try {
            lower::MachO mo(file.data(), file.size());
            regions = MachOFuzz::regions(mo);
            slice_off = static_cast<size_t>(mo.data.data() - file.data());
        } catch (const lower::LowerError&) {
            regions.push_back({"the file", 0, file.size() < 4096 ? file.size() : 4096});
        }
        const std::vector<uint8_t> thin(file.begin() + static_cast<long>(slice_off), file.end());
        std::vector<std::pair<std::string, size_t>> words;
        MachOFuzz::words(thin, &words);

        // Cut short.
        std::set<size_t> cuts = {0, 4, 27, 28, 29, file.size() - (file.empty() ? 0 : 1)};
        for (const auto& w : words) {
            if (w.first.find("cmdsize") == std::string::npos) continue;
            for (size_t more : {0u, 2u, 4u, 8u, 12u, 24u, 56u})
                cuts.insert(slice_off + w.second - 4 + more);
        }
        for (const auto& r : regions) {
            for (size_t at :
                 {r.off, r.off + 1, r.off + r.len / 2, r.off + r.len - 1, r.off + r.len})
                cuts.insert(slice_off + at);
        }
        for (size_t cut : cuts) {
            if (cut >= file.size()) continue;
            run("cut to " + std::to_string(cut) + " bytes",
                std::vector<uint8_t>(file.begin(), file.begin() + static_cast<long>(cut)));
        }

        // One bit flipped.
        for (const auto& r : regions) {
            const size_t len = r.len < 8192 ? r.len : 8192;
            if (!len || slice_off + r.off >= file.size()) continue;
            const bool commands = r.name == "the commands";
            const bool segment = r.name.compare(0, 8, "segment ") == 0;
            const int flips = commands ? 700 : segment ? 12 : 60;
            for (int k = 0; k < flips; ++k) {
                const uint64_t pick = next();
                const size_t at = slice_off + r.off + (segment ? pick % r.len : pick % len);
                const unsigned bit = static_cast<unsigned>((pick >> 40) & 7);
                // The upper half of ncmds is left alone: past the commands
                // there are noughts, a command of no size, which the C++ reads
                // once for each command the header claims -- for thousands of
                // millions of them, for minutes.
                if (at >= file.size() ||
                    (commands && r.off == 0 && (at - slice_off == 18 || at - slice_off == 19)))
                    continue;
                std::vector<uint8_t> bytes = file;
                bytes[at] ^= static_cast<uint8_t>(1u << bit);
                run("bit " + std::to_string(bit) + " of byte " + std::to_string(at) + " (" +
                        r.name + ") flipped",
                    bytes);
            }
        }

        // A count, a size or an offset made enormous, or nought.
        for (const auto& w : words) {
            for (uint32_t v : {0xFFFFFFFFu, 0x7FFFFFFFu, 0x10000000u, 0u}) {
                std::vector<uint8_t> bytes = file;
                put32le(bytes, slice_off + w.second, v);
                char hex[16];
                snprintf(hex, sizeof hex, "%#x", v);
                run(w.first + " = " + hex, bytes);
            }
        }
        for (uint32_t more : {1u, 1000u, 1u << 20}) {
            std::vector<uint8_t> bytes = file;
            if (thin.size() >= 28) {
                const uint32_t ncmds =
                    static_cast<uint32_t>(thin[16]) | static_cast<uint32_t>(thin[17]) << 8;
                put32le(bytes, slice_off + 16, ncmds + more);
                run("ncmds + " + std::to_string(more), bytes);
            }
        }

        // The opcode streams begun with a repeat of 2^40, and a trie whose
        // child is its own parent.
        for (const auto& r : regions) {
            std::vector<uint8_t> begun;
            if (r.name == "the rebase stream")
                begun = {0x21, 0x00, 0x60, 0x80, 0x80, 0x80, 0x80, 0x80, 0x40};
            if (r.name == "the bind stream" || r.name == "the weak bind stream" ||
                r.name == "the lazy bind stream")
                begun = {0x71, 0x00, 0xC0, 0x80, 0x80, 0x80, 0x80, 0x80, 0x40, 0x00};
            if (r.name == "the export trie") begun = {0x00, 0x01, 'a', 0x00, 0x00};
            if (begun.empty() || r.len < begun.size() ||
                slice_off + r.off + begun.size() > file.size())
                continue;
            std::vector<uint8_t> bytes = file;
            memcpy(bytes.data() + slice_off + r.off, begun.data(), begun.size());
            run(r.name + " begun with a repeat without end", bytes);
        }

        // Wrapped into universal binaries. `v6` is the same slice under the
        // other subtype's name, so which one was read shows.
        if (thin.size() >= 28) {
            const uint32_t arm = 12, n = static_cast<uint32_t>(thin.size());
            const uint32_t room = 4096;
            std::vector<uint8_t> two = thin;
            two.insert(two.end(), thin.begin(), thin.end());
            put32le(two, 8, 6);
            run("fat: armv6 then armv7",
                fatOf({{arm, 6, room, n}, {arm, 9, room + n, n}}, 2, room, two));
            run("fat: two slices that are the same bytes",
                fatOf({{arm, 9, room, n}, {arm, 11, room, n}}, 2, room, thin));
            run("fat: the second slice begins inside the first",
                fatOf({{arm, 9, room, n}, {arm, 6, room + n / 2, n - n / 2}}, 2, room, thin));
            run("fat: the best slice is cut short and the other overlaps it",
                fatOf({{arm, 9, room, n / 3}, {arm, 6, room, n}}, 2, room, thin));
            run("fat: a slice one byte past the end",
                fatOf({{arm, 9, room, n + 1}}, 1, room, thin));
            run("fat: a slice whose end wraps",
                fatOf({{arm, 9, room, 0xFFFFFFFFu}}, 1, room, thin));
            run("fat: a slice of nothing at the end",
                fatOf({{arm, 9, room + n, 0}}, 1, room, thin));
            run("fat: a slice that is the whole container",
                fatOf({{arm, 9, 0, room + n}}, 1, room, thin));
            run("fat: a slice that begins in the container's header",
                fatOf({{arm, 9, 4, room + n - 4}, {arm, 6, room, n}}, 2, room, thin));
            run("fat: a count of thousands of millions",
                fatOf({{arm, 9, room, n}}, 0xFFFFFFFFu, room, thin));
            run("fat: no slice at all", fatOf({}, 0, room, thin));
            run("fat: a subtype with no name beside a 64-bit slice",
                fatOf({{0x0100000Cu, 0, room, n}, {arm, 0x80000063u, room, n}}, 2, room, thin));
            run("fat: only slices nothing here runs", fatOf({{0x0100000Cu, 2, room, n},
                                                             {7, 3, room, n},
                                                             {0x12345678u, 0x9ABCDEF0u, room, n}},
                                                            3, room, thin));
            const std::vector<uint8_t> inner = fatOf({{arm, 9, room, n}}, 1, room, thin);
            run("fat: a universal binary in a slice",
                fatOf({{arm, 9, room, static_cast<uint32_t>(inner.size())}}, 1, room, inner));
            std::vector<uint8_t> little = fatOf({{arm, 9, room, n}}, 1, room, thin);
            std::swap(little[0], little[3]);
            std::swap(little[1], little[2]);
            run("fat: the magic the other way round", little);
        }

    }
    return 0;
}

// --image-open <image> ...: what Image::open says of each file -- how many
// records it has and how many of them the next one follows in the array, with
// a digest of those bits, or the sentence it was refused with. A line a file.
// The check and the bits are rust/crates/ios32-image's; while the C++ of
// both was kept, --load-diff opened each image both ways and compared.
int imageOpenMain(int argc, char** argv) {
    for (int i = 2; i < argc; ++i) {
        Image img;
        std::string err;
        if (!img.open(argv[i], &err)) {
            printf("%s\trefused: %s\n", argv[i], err.c_str());
            continue;
        }
        const ImageHeader& h = img.header();
        const size_t bytes = (h.n_code + 7) / 8;
        size_t set = 0;
        for (size_t k = 0; k < bytes; ++k) set += static_cast<size_t>(__builtin_popcount(img.linearNext()[k]));
        printf("%s\topened: %u records, %zu linear, bits %016llx\n", argv[i], h.n_code, set,
               (unsigned long long)frozen::fnv(frozen::kSeed, img.linearNext(), bytes));
    }
    return 0;
}

// --image-pack <image> <packed> and --image-unpack <packed> <image>: an image as
// a device keeps it, and back. What crawl.py stages a kept image with, and what
// turns one taken off a device into the .i32 the tools read.
int imagePackMain(const char* from, const char* to, bool pack) {
    uint8_t why[1024];
    size_t said = 0;
    int error = 0;
    if (pack) {
        std::vector<uint8_t> image;
        if (!readWhole(from, &image)) {
            fprintf(stderr, "%s: could not be read\n", from);
            return 1;
        }
        said = ios32_image_pack(image.data(), image.size(), to, why, sizeof why);
    } else {
        const int in = open(from, O_RDONLY);
        const int out = in < 0 ? -1 : open(to, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (out < 0) {
            fprintf(stderr, "%s: %s\n", in < 0 ? from : to, strerror(errno));
            if (in >= 0) close(in);
            return 1;
        }
        said = ios32_image_expand(in, out, &error, why, sizeof why);
        close(in);
        close(out);
    }
    if (said) {
        fprintf(stderr, "%s: %.*s\n", from, int(std::min(said, sizeof why)), reinterpret_cast<const char*>(why));
        unlink(to);
        return 1;
    }
    return 0;
}

// --image-expanded <packed> <other>: what becomes of the file a packed image is
// expanded into. Asked of the process's descriptors, since the file has no name.
// `other` is any file, which takes the number of one a guest closed.
int imageExpandedMain(const char* packed, const char* other) {
    auto num = [](const char* what, bool v) { printf("%s\t%d\n", what, v ? 1 : 0); };
    // The open file with no name that begins as the image does, or -1; `but` is
    // one that another image has.
    auto found = [](const Image& img, int but) {
        const ImageHeader& h = img.header();
        for (int fd = 3; fd < 256; ++fd) {
            struct stat st {};
            ImageHeader at{};
            if (fd != but && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_nlink == 0 &&
                pread(fd, &at, sizeof at, 0) == ssize_t(sizeof at) && !memcmp(&at, &h, sizeof at))
                return fd;
        }
        return -1;
    };
    // Each of the three is taken down by a way of its own: the first leaves the
    // room the second is opened into, and the third finds that one taken.
    int number = -1, others = -1;
    std::unique_ptr<Image> in_the_room;
    for (const char* which : {"the first", "one in its room", "one opened while that is taken"}) {
        std::string err;
        if (number >= 0 && !strncmp(which, "one opened", 10)) {
            in_the_room = std::make_unique<Image>();
            if (!in_the_room->open(packed, &err)) return 1;
            others = found(*in_the_room, -1);
        }
        auto img = std::make_unique<Image>();
        if (!img->open(packed, &err)) {
            printf("refused: %s\n", err.c_str());
            return 1;
        }
        number = found(*img, others);
        printf("%s\t%d\n", which, img->inRoom() ? 1 : 0);
        num("...is in a file with no name", number >= 0);
        img.reset();
        num("...which is closed with it", number >= 0 && fcntl(number, F_GETFD) == -1);
    }
    // A guest that closed the number, and a file that was opened on it since.
    std::string err;
    auto img = std::make_unique<Image>();
    if (!img->open(packed, &err)) return 1;
    number = found(*img, others);
    const int opened = open(other, O_RDWR);
    const int theirs = dup2(opened, number);
    close(opened);
    struct stat before {}, after {};
    fstat(theirs, &before);
    img.reset();
    num("another file on its number is left alone",
        theirs == number && fstat(theirs, &after) == 0 && after.st_size == before.st_size &&
            before.st_size > 0);
    return 0;
}

// --image-format: the numbers of the .i32 format as the Rust library has
// them, against the C++'s own. One line each, and the status says whether they
// are the same.
int imageFormatMain() {
    const Ios32ImageFormat& f = *ios32_image_format();
    const uint32_t rust[] = {f.version,      f.lowering,  f.header_size, f.segment_size,
                             f.section_size, f.bind_size, f.export_size, f.standin_entry_size,
                             f.record_size,    f.no_record,   f.if_thumb,    f.op_count,
                             f.packed_version, f.packed_header_size};
    const uint32_t cxx[] = {kImageVersion,
                            kLoweringRevision,
                            sizeof(ImageHeader),
                            sizeof(ImageSegment),
                            sizeof(ImageSection),
                            sizeof(ImageBind),
                            sizeof(ImageExport),
                            sizeof(StandinEntry),
                            sizeof(Record),
                            kNoRecord,
                            IF_THUMB,
                            OP_COUNT,
                            kPackedVersion,
                            sizeof(PackedImageHeader)};
    const char* const names[] = {"version",      "lowering",  "header_size", "segment_size",
                                 "section_size", "bind_size", "export_size", "standin_entry_size",
                                 "record_size",    "no_record",   "if_thumb",    "op_count",
                                 "packed_version", "packed_header_size"};
    bool same = true;
    for (size_t i = 0; i < sizeof names / sizeof names[0]; ++i) {
        printf("%s\trust %u\tc++ %u\n", names[i], rust[i], cxx[i]);
        same = same && rust[i] == cxx[i];
    }
    return same ? 0 : 1;
}

}  // namespace
}  // namespace ios32
