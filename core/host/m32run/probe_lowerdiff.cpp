// Part of core/host/m32run.cpp: --lower-diff, the lowering held to its record.
//
// The lowering is rust/crates/ios32-lower. While the C++ lowering it was
// written from was kept, every mode here put the same bytes through both and
// compared what came back, a record's sixteen bytes at a time. What both
// answered is on record (core/host/frozen.h, tests/frozen/lower.txt), and
// the modes that are left ask the one lowering and hold it to that; the
// Python (tools/m32/ir.py, tools/m32/disassembler.py) is still the reference an
// image's bytes are compared with.
//
//   gen N SEED record | RECORD | list NAME
//                    machine code from the encoder --interpreter-diff gen draws
//                    from (guest_encoder.cpp), a unit at a time through
//                    lowerRun: the records of 1,024 runs a line, beside a
//                    digest of the bytes the runs were made of
//                    (lower/gen/SEED/).
//   words N SEED record | RECORD | list NAME
//                    words nobody assembled: random ARM words and runs of
//                    random Thumb halfwords (lower/words/SEED/).
//   frozen-image MACHO record | RECORD | list NAME
//                    the build's own path: the lowering's code map, records
//                    and pc map of a binary, named by the SHA-256 of its
//                    bytes -- a line for the map's span, one for each of its
//                    four bitmaps, one for what the walk counted, one for
//                    the records and one for the pc map -- or the sentence
//                    the build refused it with, or the reader guarded it
//                    with before any build.
//   decode FILE...   not the lowering but the reading under it: every code
//                    section decoded by the Rust binding to capstone and by
//                    cs_disasm here, and every field of every instruction
//                    compared (see probe_lowerformat.cpp). Both sides of
//                    that stay.
//   bytes HEX arm|thumb ADDR [MAX]
//                    one run, its records printed.
//   mutations        the names --mutate takes.
//
// --mutate KIND has the lowering commit one fault, and --tamper
// record|count|map|pcmap spoils its answer now and then; either fails a hold,
// or the record is not looking.

#include "../src/lower/code.h"
#include "../src/lower/ir.h"

namespace lowerdiff {

using guestasm::Encoder;
using guestasm::mix;
using guestasm::Rng;
using guestasm::Unit;
using interpreter_diff::hex;
using interpreter_diff::recText;
using interpreter_diff::seconds;

// How many instructions a run lowered while the guest runs may be: kMaxRun of
// Interpreter::lowerOnDemand.
constexpr size_t kWindow = 1024;

struct Options {
    uint64_t seed = 1;
    int tamper = 0;  // 1 record, 2 count, 3 map, 4 pcmap
    // decode: how many bytes of each section are read (0 for all of them).
    uint32_t span = 0;
    // What a run is held to, printed as or listed from.
    frozen::Ask ask;
    // The fault the lowering commits, by its number: lower::g_lower_mutate is
    // set to it once, from the command line.
    uint32_t mutate = 0;
};

const char* const kTampers[] = {"", "record", "count", "map", "pcmap"};

struct Totals {
    uint64_t runs = 0, records = 0, unsupported = 0;
    std::set<uint16_t> ops;
    // Where the runs go, and the names their lines begin with.
    frozen::Chunk* chunk = nullptr;
    std::string prefix;
    void count(const Record* recs, size_t n) {
        ++runs;
        records += n;
        for (size_t i = 0; i < n; ++i) {
            ops.insert(recs[i].op);
            unsupported += recs[i].op == OP_UNSUPPORTED;
        }
    }
};

// What capstone calls the `index`th instruction of a run, and where it is.
struct Named {
    uint32_t addr = 0, offset = 0, size = 0;
    std::string text = "(no instruction)";
};

Named nameOf(const uint8_t* bytes, size_t n, uint32_t addr, bool thumb, size_t index) {
    Named out;
    out.addr = addr;
    std::vector<Ios32LowerDecoded> d(index + 1);
    const size_t got = lowerformat::decodeCxx(bytes, n, addr, thumb, false, d.data(), index + 1);
    for (size_t i = 0; i < got && i < index; ++i) out.offset += d[i].size;
    out.addr = addr + out.offset;
    if (index < got) {
        out.size = d[index].size;
        out.text = std::string((const char*)d[index].mnemonic) + " " + (const char*)d[index].op_str;
    }
    return out;
}

// Spoils the answer, now and then.
void tamperRun(const Options& opt, Rng& rng, Record* recs, size_t* n, uint32_t one_in) {
    if (!*n || !rng.one_in(one_in)) return;
    if (opt.tamper == 1) {
        Record& r = recs[rng.below(uint32_t(*n))];
        switch (rng.below(4)) {
            case 0: r.imm ^= 1u << rng.below(32); break;
            case 1: r.flags ^= IF_SETFLAGS; break;
            case 2: r.rd ^= 1; break;
            default: r.op = r.op == OP_NOP ? OP_MOV : OP_NOP;
        }
    } else if (opt.tamper == 2) {
        --*n;
    }
}

// One run through the lowering, into the line being made: a new line every
// 1,024 runs, the run's set, address and bytes into
// its digest of what was asked, and how many records came back and each one's
// sixteen bytes into its digest of what was answered.
bool frozenRun(const uint8_t* bytes, size_t n, uint32_t addr, bool thumb, size_t max, const Options& opt, Rng& rng,
               uint32_t tamper_one_in, Totals* t, std::vector<Record>* a, size_t* advanced) {
    frozen::Chunk& c = *t->chunk;
    if (t->runs % 1024 == 0) {
        char nth[16];
        snprintf(nth, sizeof nth, "%03llu", (unsigned long long)(t->runs / 1024));
        c.begin(t->prefix + nth, true);
    }
    if (a->size() < max) a->resize(max);
    size_t got = lowerRun(bytes, n, addr, thumb, a->data(), max);
    t->count(a->data(), got);
    if (advanced) {
        *advanced = 0;
        for (size_t i = 0; i < got; ++i) *advanced += (*a)[i].size;
    }
    if (opt.tamper == 1 || opt.tamper == 2) tamperRun(opt, rng, a->data(), &got, tamper_one_in);
    c.input = frozen::fnv(frozen::fnvOf(frozen::fnvOf(frozen::fnvOf(c.input, addr), uint8_t(thumb)), uint64_t(n)),
                          bytes, n);
    const uint64_t h = frozen::fnv(frozen::fnvOf(frozen::kSeed, uint64_t(got)), a->data(), got * sizeof(Record));
    ++c.count;
    c.answer = frozen::fnvOf(c.answer, h);
    if (c.listed()) {
        printf("%s %s 0x%x %s: %zu records", c.name.c_str(), thumb ? "thumb" : "arm", addr, hex(bytes, n).c_str(),
               got);
        for (size_t i = 0; i < got; ++i) printf(" | %s", recText((*a)[i]).c_str());
        printf(", answered %016llx\n", (unsigned long long)h);
    }
    return true;
}

// The end of gen or words: its lines printed, or held.
int frozenTotals(const char* mode, Totals& t, const frozen::Ask& ask, const std::string& extra) {
    t.chunk->end();
    if (ask.list) {
        if (t.chunk->found()) return 0;
        fprintf(stderr, "lower-diff: no line %s\n", ask.list);
        return 2;
    }
    if (ask.path)
        printf("lower-diff %s: %s%llu runs, %llu records of %zu opcodes, %llu unsupported%s\n",
               mode, extra.c_str(), (unsigned long long)t.runs, (unsigned long long)t.records, t.ops.size(),
               (unsigned long long)t.unsupported, lower::g_lower_mutate ? "; told to commit a fault" : "");
    return frozen::finish(ask, t.prefix, t.chunk->lines);
}

// ---- the code of a file ---------------------------------------------------------

struct Section {
    std::string name;
    uint32_t addr = 0;
    std::vector<uint8_t> bytes;
};

bool readFile(const char* path, std::vector<uint8_t>* out) {
    FILE* f = fopen(path, "rb");
    if (!f) return false;
    uint8_t buf[1 << 16];
    for (size_t got; (got = fread(buf, 1, sizeof buf, f)) > 0;) out->insert(out->end(), buf, buf + got);
    fclose(f);
    return true;
}

// The sections of an image that hold a record: what was lowered when it was
// built. Read from the file's own tables with every offset checked, and not
// through Image::open, which maps the image where a guest would run it.
bool imageSections(const std::vector<uint8_t>& file, std::vector<Section>* out, std::string* err) {
    ImageHeader h;
    if (file.size() < sizeof h) return *err = "shorter than an image's header", false;
    memcpy(&h, file.data(), sizeof h);
    const auto within = [&](uint64_t off, uint64_t count, uint64_t each) {
        return off <= file.size() && count * each <= file.size() - off;
    };
    if (!within(h.off_seg, h.n_seg, sizeof(ImageSegment)) || !within(h.off_sect, h.n_sect, sizeof(ImageSection)) ||
        !within(h.off_pcmap, h.n_pcmap, 4) || !within(h.off_str, h.sz_str, 1))
        return *err = "a table of the image runs past its end", false;
    const auto name = [&](uint32_t off) {
        std::string s;
        for (uint64_t i = off; i < h.sz_str && file[h.off_str + i]; ++i) s += char(file[h.off_str + i]);
        return s;
    };
    for (uint32_t i = 0; i < h.n_sect; ++i) {
        ImageSection sec;
        memcpy(&sec, file.data() + h.off_sect + i * sizeof sec, sizeof sec);
        if (!sec.size) continue;
        // Whether any address of the section has a record.
        bool has_code = false;
        for (uint64_t a = sec.addr; a < uint64_t(sec.addr) + sec.size && !has_code; a += 2) {
            if (a < h.pcmap_base) continue;
            const uint64_t slot = (a - h.pcmap_base) / 2;
            if (slot >= h.n_pcmap) break;
            uint32_t index;
            memcpy(&index, file.data() + h.off_pcmap + slot * 4, 4);
            has_code = index != kNoRecord;
        }
        if (!has_code) continue;
        for (uint32_t k = 0; k < h.n_seg; ++k) {
            ImageSegment seg;
            memcpy(&seg, file.data() + h.off_seg + k * sizeof seg, sizeof seg);
            if (sec.addr < seg.vmaddr || sec.addr - seg.vmaddr >= seg.data_size) continue;
            const uint64_t off = uint64_t(seg.data_off) + (sec.addr - seg.vmaddr);
            const uint64_t len = std::min<uint64_t>(sec.size, seg.data_size - (sec.addr - seg.vmaddr));
            if (!within(off, len, 1)) return *err = "a segment of the image runs past its end", false;
            Section s;
            s.name = name(sec.seg_name_off) + "," + name(sec.sect_name_off);
            s.addr = sec.addr;
            s.bytes.assign(file.begin() + off, file.begin() + off + len);
            out->push_back(std::move(s));
            break;
        }
    }
    return true;
}

// The sections of a binary the build lowers: its code ranges and its stubs.
bool machoSections(const std::vector<uint8_t>& file, std::vector<Section>* out, std::string* err) {
    try {
        lower::MachO mo(file.data(), file.size());
        std::vector<std::pair<uint32_t, uint32_t>> ranges = lower::codeRanges(mo);
        for (const lower::Section* stub : mo.stubSections())
            if (stub->size) ranges.push_back({stub->addr, stub->addr + stub->size});
        std::sort(ranges.begin(), ranges.end());
        ranges.erase(std::unique(ranges.begin(), ranges.end()), ranges.end());
        for (const auto& [lo, hi] : ranges) {
            Section s;
            char label[40];
            snprintf(label, sizeof label, "0x%x-0x%x", lo, hi);
            s.name = label;
            s.addr = lo;
            s.bytes.resize(hi - lo);
            if (!mo.read(lo, hi - lo, s.bytes.data())) continue;
            out->push_back(std::move(s));
        }
        return true;
    } catch (const lower::LowerError& e) {
        *err = e.msg;
        return false;
    } catch (const std::bad_alloc&) {
        *err = "out of memory reading the binary";
        return false;
    }
}

bool codeOf(const char* path, std::vector<Section>* out, std::string* err) {
    std::vector<uint8_t> file;
    if (!readFile(path, &file)) return *err = std::string("open: ") + strerror(errno), false;
    if (file.size() >= 8 && !memcmp(file.data(), "IOS32IMG", 8)) return imageSections(file, out, err);
    return machoSections(file, out, err);
}

// ---- gen and words --------------------------------------------------------------

constexpr uint32_t kGenCode = 0x00200000u;

int gen(uint64_t n, const Options& opt) {
    Totals t;
    frozen::Chunk chunk;
    chunk.list = opt.ask.list;
    t.chunk = &chunk;
    t.prefix = "lower/gen/" + std::to_string(opt.seed) + "/";
    Rng rng(mix(opt.seed, 0x6E6));
    Rng spoil(mix(opt.seed, 0x7A3));
    Encoder enc(rng);
    std::vector<Record> a;
    uint64_t units = 0, dropped = 0;
    while (t.records < n) {
        const Unit u = enc.make();
        if (u.bytes.empty()) continue;
        ++units;
        const uint32_t at = kGenCode + (rng.below(0x4000) & ~3u);
        size_t advanced = 0;
        frozenRun(u.bytes.data(), u.bytes.size(), at, u.thumb, 8, opt, spoil, 40, &t, &a, &advanced);
        if (advanced != u.bytes.size()) ++dropped;
    }
    // What the encoder never made, so that a form left out of it is said and not
    // passed over: the records of what nothing takes are among them by design.
    std::string never;
    for (uint16_t op = 0; op < OP_COUNT; ++op)
        if (!t.ops.count(op)) never += std::string(" ") + irOpName(op);
    if (!opt.ask.record && !opt.ask.list)
        printf("lower-diff gen: no unit was lowered to%s\n", never.empty() ? " (every opcode was made)" : never.c_str());
    char extra[128];
    snprintf(extra, sizeof extra, "%llu units assembled (%llu the lowering did not take whole); ",
             (unsigned long long)units, (unsigned long long)dropped);
    return frozenTotals("gen", t, opt.ask, extra);
}

int words(uint64_t n, const Options& opt) {
    Totals t;
    frozen::Chunk chunk;
    chunk.list = opt.ask.list;
    t.chunk = &chunk;
    t.prefix = "lower/words/" + std::to_string(opt.seed) + "/";
    Rng rng(mix(opt.seed, 0x30D5));
    Rng spoil(mix(opt.seed, 0x7A3));
    std::vector<Record> a;
    uint64_t arm = 0, thumb = 0;
    while (t.records < n) {
        uint8_t bytes[16];
        for (uint8_t& byte : bytes) byte = uint8_t(rng.u32());
        const bool is_thumb = rng.below(2);
        // An address that is two past a word as often as not: a pc-relative
        // form folds differently there.
        const uint32_t at = kGenCode + (rng.below(0x4000) & (is_thumb ? ~1u : ~3u));
        if (!is_thumb) {
            // Half of the words run always, as most code does: the space
            // under 0xF is where the unconditional encodings are.
            const uint32_t pick = rng.below(4);
            if (pick == 0) bytes[3] = uint8_t(0xE0 | (bytes[3] & 0x0F));
            else if (pick == 1) bytes[3] = uint8_t(0xF0 | (bytes[3] & 0x0F));
            ++arm;
            frozenRun(bytes, 4, at, false, 1, opt, spoil, 40, &t, &a, nullptr);
        } else {
            // Eight halfwords, so that an `it` drawn by chance has something
            // to cover; now and then one is put in front on purpose.
            if (rng.one_in(6)) {
                const uint32_t mask = 1 + rng.below(15);
                bytes[0] = uint8_t((rng.below(14) << 4) | mask);
                bytes[1] = 0xBF;
            }
            ++thumb;
            frozenRun(bytes, sizeof bytes, at, true, 8, opt, spoil, 40, &t, &a, nullptr);
        }
    }
    char extra[96];
    snprintf(extra, sizeof extra, "%llu ARM words and %llu runs of Thumb halfwords; ", (unsigned long long)arm,
             (unsigned long long)thumb);
    return frozenTotals("words", t, opt.ask, extra);
}

int bytesMode(const char* hexed, const char* set, uint32_t addr, size_t max, const Options& opt) {
    std::vector<uint8_t> bytes;
    for (const char* p = hexed; p[0] && p[1]; p += 2) {
        unsigned v = 0;
        if (sscanf(p, "%2x", &v) != 1) return 2;
        bytes.push_back(uint8_t(v));
    }
    const bool thumb = strcmp(set, "arm") != 0;
    std::vector<Record> a(max);
    const size_t na = lowerRun(bytes.data(), bytes.size(), addr, thumb, a.data(), max);
    for (size_t i = 0; i < na; ++i) {
        const Named named = nameOf(bytes.data(), bytes.size(), addr, thumb, i);
        printf("0x%x %s\n  %s\n", named.addr, named.text.c_str(), recText(a[i]).c_str());
    }
    printf("lower-diff bytes: %zu records\n", na);
    return 0;
}

// ---- image ----------------------------------------------------------------------

// frozen-image MACHO record | RECORD | list NAME: what the lowering builds of
// a binary, everything the two lowerings' builds were compared in, a line a
// part of it.
int frozenImage(const char* path, const frozen::Ask& ask, const Options& opt) {
    std::vector<uint8_t> file;
    if (!readFile(path, &file)) {
        fprintf(stderr, "lower-diff: open %s: %s\n", path, strerror(errno));
        return 2;
    }
    const std::string prefix = "lower/image/" + frozen::sha256(path) + "/";
    lower::LoweredCode a;
    std::string err;
    bool ok = false, guarded = false;
    // What the reader guards is not put to a build, and is a line that says
    // so: the record has it that way.
    {
        std::unique_ptr<Ios32Macho, void (*)(Ios32Macho*)> h(ios32_macho_open(file.data(), file.size()),
                                                             ios32_macho_free);
        const Ios32MachoView& v = *ios32_macho_view(h.get());
        if (v.status == IOS32_MACHO_GUARDED) {
            guarded = true;
            err.assign(reinterpret_cast<const char*>(v.error.ptr), v.error.len);
        }
    }
    if (!guarded) ok = lowerCodeOf(file.data(), file.size(), &a, &err);
    frozen::Lines lines;
    std::string said;
    if (!ok) {
        lines.add(prefix + (guarded ? "guarded" : "refused"), 1, frozen::fnvText(frozen::kSeed, err));
        said = (guarded ? "guarded: " : "refused: ") + err;
    } else {
        Rng rng(mix(opt.seed, 0x1A6E));
        if (opt.tamper == 1 && !a.code.empty()) a.code[rng.below(uint32_t(a.code.size()))].imm ^= 0x100;
        if (opt.tamper == 2 && !a.code.empty()) a.code.pop_back();
        if (opt.tamper == 3 && !a.thumb_bits.empty())
            a.thumb_bits[rng.below(uint32_t(a.thumb_bits.size()))] ^= 1ull << rng.below(64);
        if (opt.tamper == 4 && !a.pcmap.empty()) a.pcmap[rng.below(uint32_t(a.pcmap.size()))] ^= 1;
        uint64_t h = frozen::fnvOf(frozen::fnvOf(frozen::fnvOf(frozen::kSeed, uint8_t(a.has_text)), a.lo), a.hi);
        lines.add(prefix + "span", 1, h);
        const struct {
            const char* name;
            const std::vector<uint64_t>* bits;
        } maps[] = {{"code", &a.code_bits}, {"thumb", &a.thumb_bits}, {"size4", &a.size4_bits},
                    {"unverified", &a.unverified_bits}};
        for (const auto& m : maps) {
            // A bitmap's words past the last one that has a bit say nothing.
            size_t n = m.bits->size();
            while (n && !(*m.bits)[n - 1]) --n;
            uint64_t set = 0;
            for (size_t i = 0; i < n; ++i) set += uint64_t(__builtin_popcountll((*m.bits)[i]));
            lines.add(prefix + "map-" + m.name, set, frozen::fnv(frozen::kSeed, m.bits->data(), n * 8));
        }
        h = frozen::kSeed;
#define IOS32_STAT(F) h = frozen::fnvOf(h, a.stats.F);
        IOS32_STAT(instructions) IOS32_STAT(verified) IOS32_STAT(code_bytes) IOS32_STAT(unverified) IOS32_STAT(undefined)
        IOS32_STAT(it_blocks) IOS32_STAT(mode_conflicts) IOS32_STAT(jump_tables) IOS32_STAT(unresolved_tables)
        IOS32_STAT(absent_tables) IOS32_STAT(literal_words)
#undef IOS32_STAT
        lines.add(prefix + "counted", 11, h);
        lines.add(prefix + "records", a.code.size(),
                  frozen::fnv(frozen::kSeed, a.code.data(), a.code.size() * sizeof(Record)));
        lines.add(prefix + "pcmap", a.pcmap.size(), frozen::fnv(frozen::kSeed, a.pcmap.data(), a.pcmap.size() * 4));
        char buf[200];
        snprintf(buf, sizeof buf, "%zu records over 0x%x-0x%x, %u found by the walk and %u by the sweep, %u tables, "
                                  "%u IT blocks, %u literal words",
                 a.code.size(), a.lo, a.hi, a.stats.verified, a.stats.unverified, a.stats.jump_tables,
                 a.stats.it_blocks, a.stats.literal_words);
        said = buf;
    }
    if (ask.list) {
        for (const frozen::Line& l : lines.lines)
            if (l.name == ask.list) {
                printf("%s: %s (%llu, %016llx)\n", ask.list, said.c_str(), (unsigned long long)l.count,
                       (unsigned long long)l.answer);
                return 0;
            }
        fprintf(stderr, "lower-diff: no line %s\n", ask.list);
        return 2;
    }
    if (ask.path)
        printf("lower-diff frozen-image%s: %s\n", lower::g_lower_mutate ? ", told to commit a fault" : "",
               said.c_str());
    return frozen::finish(ask, prefix, lines);
}

// ---- decode ---------------------------------------------------------------------

int decode(int argc, char** argv, const Options& opt) {
    uint64_t sessions = 0, instructions = 0, differences = 0;
    int unread = 0;
    std::vector<Ios32LowerDecoded> cxx(kWindow), rust(kWindow);
    const double t0 = seconds();
    for (int i = 0; i < argc; ++i) {
        std::vector<Section> sections;
        std::string err;
        if (!codeOf(argv[i], &sections, &err)) {
            printf("%s\tunread\t%s\n", argv[i], err.c_str());
            ++unread;
            continue;
        }
        const uint64_t before = differences, instructions_before = instructions;
        for (const Section& s : sections) {
            const size_t len = opt.span ? std::min<size_t>(opt.span, s.bytes.size()) : s.bytes.size();
            for (int form = 0; form < 4; ++form) {
                const bool thumb = form & 1, filler = form & 2;
                const uint32_t unit = thumb ? 2 : 4;
                for (size_t off = 0; off + unit <= len && differences < 8;) {
                    const size_t room = std::min<size_t>(len - off, kWindow * 4);
                    const uint32_t addr = s.addr + uint32_t(off);
                    const size_t a = lowerformat::decodeCxx(s.bytes.data() + off, room, addr, thumb, filler,
                                                            cxx.data(), kWindow);
                    size_t b = ios32_lower_decode(s.bytes.data() + off, room, addr, thumb, filler, rust.data(),
                                                  kWindow);
                    if (opt.tamper == 1 && b && (sessions % 7) == 3) rust[b - 1].ops[0].word ^= 4;
                    if (opt.tamper == 2 && b && (sessions % 7) == 3) --b;
                    ++sessions;
                    instructions += a;
                    std::string diff;
                    size_t at = 0;
                    if (a != b) {
                        diff = "c++ decodes " + std::to_string(a) + " and rust " + std::to_string(b);
                        at = std::min(a, b);
                    }
                    while (diff.empty() && at < a) {
                        diff = lowerformat::decodedDiff(cxx[at], rust[at]);
                        if (diff.empty()) ++at;
                    }
                    if (!diff.empty() && differences++ < 8) {
                        printf("DIFF decode %s %s %s%s session at 0x%x, instruction %zu (%s %s): %s\n", argv[i],
                               s.name.c_str(), thumb ? "thumb" : "arm", filler ? " filler" : "", addr, at,
                               at < a ? (const char*)cxx[at].mnemonic : "-",
                               at < a ? (const char*)cxx[at].op_str : "-", diff.c_str());
                    }
                    size_t advanced = 0;
                    for (size_t k = 0; k < a; ++k) advanced += cxx[k].size;
                    off += advanced ? advanced : unit;
                }
            }
        }
        printf("%s\t%s\t%zu sections: %llu instructions\n", argv[i], differences == before ? "same" : "differs",
               sections.size(), (unsigned long long)(instructions - instructions_before));
    }
    printf("lower-diff decode: %d files (%d unread), in ARM and in Thumb, with and without the filler; "
           "%llu sessions, %llu instructions; %llu differences; %.2f s\n",
           argc, unread, (unsigned long long)sessions, (unsigned long long)instructions, (unsigned long long)differences,
           seconds() - t0);
    return differences ? 1 : unread ? 2 : 0;
}

}  // namespace lowerdiff

int lowerDiffMain(int argc, char** argv) {
    using namespace lowerdiff;
    Options opt;
    int i = 2;
    for (; i + 1 < argc && argv[i][0] == '-'; i += 2) {
        if (!strcmp(argv[i], "--seed")) {
            opt.seed = strtoull(argv[i + 1], nullptr, 0);
        } else if (!strcmp(argv[i], "--span")) {
            opt.span = uint32_t(strtoul(argv[i + 1], nullptr, 0));
        } else if (!strcmp(argv[i], "--mutate")) {
            uint8_t name[40];
            for (uint32_t k = 1;; ++k) {
                const size_t len = ios32_lower_mutation(k, name, sizeof name - 1);
                if (!len) break;
                name[std::min(len, sizeof name - 1)] = 0;
                if (!strcmp(argv[i + 1], (const char*)name)) opt.mutate = k;
            }
            if (!opt.mutate) {
                fprintf(stderr, "lower-diff: --mutate does not know %s (m32run --lower-diff mutations)\n",
                        argv[i + 1]);
                return 2;
            }
            lower::g_lower_mutate = opt.mutate;
            ios32_lower_set_mutation(opt.mutate);
        } else if (!strcmp(argv[i], "--tamper")) {
            for (int k = 1; k < 5; ++k)
                if (!strcmp(argv[i + 1], kTampers[k])) opt.tamper = k;
            if (!opt.tamper) {
                fprintf(stderr, "lower-diff: --tamper is record, count, map or pcmap\n");
                return 2;
            }
        } else {
            break;
        }
    }
    const int left = argc - i;
    if (left >= 1 && !strcmp(argv[i], "mutations")) {
        uint8_t name[40];
        for (uint32_t k = 1;; ++k) {
            const size_t len = ios32_lower_mutation(k, name, sizeof name - 1);
            if (!len) break;
            printf("%.*s\n", int(std::min(len, sizeof name - 1)), (const char*)name);
        }
        return 0;
    }
    if (left >= 3 && !strcmp(argv[i], "frozen-image")) {
        const frozen::Ask ask = frozen::ask(left - 2, argv + i + 2);
        if (ask.given) return frozenImage(argv[i + 1], ask, opt);
    }
    if (left >= 2 && (!strcmp(argv[i], "gen") || !strcmp(argv[i], "words"))) {
        // The lowering and its record: after the count and the seed, both said.
        opt.ask = left >= 4 ? frozen::ask(left - 3, argv + i + 3) : frozen::Ask();
        if (!opt.ask.given) {
            fprintf(stderr, "lower-diff: after %s, its count and its seed: record, the path of a record or "
                            "list NAME\n", argv[i]);
            return 2;
        }
        opt.seed = strtoull(argv[i + 2], nullptr, 0);
        const uint64_t n = strtoull(argv[i + 1], nullptr, 0);
        return !strcmp(argv[i], "gen") ? lowerdiff::gen(n, opt) : words(n, opt);
    }
    if (left >= 2 && !strcmp(argv[i], "decode")) return decode(left - 1, argv + i + 1, opt);
    if (left >= 4 && !strcmp(argv[i], "bytes")) {
        return bytesMode(argv[i + 1], argv[i + 2], uint32_t(strtoul(argv[i + 3], nullptr, 0)),
                         left >= 5 ? strtoul(argv[i + 4], nullptr, 0) : 8, opt);
    }
    fprintf(stderr,
            "usage: m32run --lower-diff [--tamper record|count] [--mutate KIND] gen|words <records> <seed> "
            "record | <record> | list <line>\n"
            "       m32run --lower-diff [--tamper record|count|map|pcmap] [--mutate KIND] frozen-image <macho> "
            "record | <record> | list <line>\n"
            "       m32run --lower-diff [--span BYTES] decode <image.i32 | macho>...\n"
            "       m32run --lower-diff bytes <hex> arm|thumb <address> [instructions]\n"
            "       m32run --lower-diff mutations\n");
    return 2;
}
