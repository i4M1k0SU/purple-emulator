// Part of core/host/m32run.cpp: `m32run-jit --jit-diff words|gen|fields|cases|mutations`, the block JIT's emitter held to its record.
//
// The emitter is a function: the records a fetch answers from an address on,
// in; a block's arm64 words and what was counted of them, out. It is the Rust
// one (rust/crates/ios32-jit, through ios32_jit_emit). While the C++ emitter
// it was written from was kept, each mode asked both and compared them word
// for word; what both answered is the record (core/host/frozen.h,
// tests/frozen/jit.txt), and each mode asks the one and holds it to that:
//
//   words IMAGE        every address of the image that has a record is where a
//                      block begins -- not the function starts alone: the
//                      loop enters wherever the last block left.
//                      4,096 starts a line, in the order of the image's
//                      addresses, named by the image's SHA-256.
//   words IMAGE PC     that one block, printed, and held to nothing.
//   gen N SEED         N records of real ARM and Thumb from guest_encoder.cpp's
//                      encoder, the one --interpreter-diff gen and --lower-diff gen
//                      draw from, lowered and laid out as runs of one to forty
//                      with a return after most; a block from every record of
//                      each run. 64 runs a line.
//   fields N SEED      N records nobody lowered, every field drawn within what
//                      it can hold: the branches of an emitter no image
//                      reaches. 256 runs a line.
//   cases              a few blocks of records made by hand, one for each
//                      mistake --mutate knows that an image may not show. A
//                      line a case.
//   mutations          the names --mutate takes.
//
// After a mode's arguments: `record` prints its lines, the path of a record
// holds the run to it, and `list NAME` prints a line's blocks. Before the
// mode: --mutate KIND has the emitter commit one mistake (ios32/jit.h,
// IOS32_JIT_MUTATIONS), and --tamper word spoils a word of its answer now and
// then; either fails the hold, or the record is not looking.
//
// What is digested of a block: whether there is one, its words, how many
// records went into it, its loads and stores of the guest's registers, and the opcode the
// emitter declined where that ended it; for gen, fields and cases a digest of
// the runs' records stands beside it. The line of totals carries a hash of
// all of it, so two builds can be held to each other by a line.
//
// The runs -- the interpreter and the JIT over the functions of an image, and
// the JIT's runs held to their record -- are the other half and are in
// bench.cpp: `m32run-jit IMAGE --jit-diff`.
namespace jitdiff {

using guestasm::Encoder;
using guestasm::Rng;
using guestasm::Unit;
using guestasm::mix;

struct Options {
    JitMutation mutate = JitMutation::None;
    bool tamper_word = false;
    // What the run is held to, printed as or listed from.
    frozen::Ask ask;
};

// A block as the emitter answers it: the records a fetch answers from `pc` on,
// in; the block's words and what was counted of them, out. A block is a
// stretch of one straight line, so a fetch says with each record whether the
// instruction after it is fallen into from it (`*follows`): an image's own
// table says so for its records, and a run of records made here is one line.
using Fetch = const Record* (*)(void* ctx, uint32_t pc, uint32_t* follows);
struct Emitted {
    // False when not even the first record could be emitted: there is no
    // block, and `words` is empty.
    bool block = false;
    std::vector<uint32_t> words;
    uint32_t records = 0;
    uint32_t loads = 0;
    uint32_t stores = 0;
    // The opcode that ended the block because the emitter declined it, or
    // OP_COUNT when it ended for any other reason.
    uint16_t refused = OP_COUNT;
    // Where the block goes round inside itself: the first word of a turn and
    // the word that branches back to it. Nought and nought where it does not.
    uint16_t round_top = 0, round_back = 0;
};

// Why the emitter declined what it declined, by ios32_jit_refusal's numbers:
// more than the opcode says.
std::map<uint16_t, uint64_t> g_reasons;

// The emitter's answer for a block.
Emitted emit(const Options& opt, Fetch fetch, void* ctx, uint32_t pc) {
    struct Source {
        Fetch fetch;
        void* ctx;
    } source{fetch, ctx};
    Emitted out;
    const Ios32JitBlock b = ios32_jit_emit(
        [](void* s, uint32_t at, uint32_t* follows) -> const void* {
            const Source* src = static_cast<const Source*>(s);
            return src->fetch(src->ctx, at, follows);
        },
        &source, pc, uint32_t(opt.mutate),
        [](void* v, const uint32_t* words, size_t count) {
            static_cast<std::vector<uint32_t>*>(v)->assign(words, words + count);
        },
        &out.words);
    out.block = b.records != 0;
    out.records = b.records;
    out.loads = b.loads;
    out.stores = b.stores;
    out.refused = b.declined == IOS32_JIT_NOTHING_DECLINED ? uint16_t(OP_COUNT) : b.declined;
    out.round_top = b.round_top;
    out.round_back = b.round_back;
    if (b.reason != IOS32_JIT_NOTHING_DECLINED) ++g_reasons[b.reason];
    return out;
}

// The two lists a mutation's number is read from, held to each other: the
// number crosses the ABI and the name does not.
bool mutationsAgree() {
    for (uint32_t k = 1; k <= uint32_t(JitMutation::Count); ++k) {
        char name[64] = {};
        const size_t n = ios32_jit_mutation(k, reinterpret_cast<uint8_t*>(name), sizeof name - 1);
        const char* ours = k < uint32_t(JitMutation::Count) ? Jit::mutationName(JitMutation(k)) : "";
        if (n != strlen(ours) || strcmp(name, ours)) {
            fprintf(stderr, "jit-diff: mutation %u is %s in jit.h and %s in ios32-jit\n", k, ours, name);
            return false;
        }
    }
    const Ios32JitFormat f = ios32_jit_format();
    uint32_t taken = 0;
    for (uint16_t o = 0; o < OP_COUNT; ++o) taken += Jit::implemented(o);
    if (f.flags_offset != offsetof(RecompilerCpu, n) || f.opcodes != OP_COUNT || f.implemented != taken) {
        fprintf(stderr, "jit-diff: ios32-jit was built for another state or another list of opcodes\n");
        return false;
    }
    return true;
}

struct Totals {
    uint64_t starts = 0, blocks = 0, records = 0, words = 0, loads = 0, stores = 0;
    // Of the blocks, those that go round inside themselves, and the records
    // and words of one turn of each.
    uint64_t rounds = 0, round_records = 0, round_words = 0;
    uint64_t tampered = 0;
    uint64_t hash = 1469598103934665603ull;
    std::map<uint16_t, uint64_t> refused;
    // Where the emitter's blocks go: the line being made.
    frozen::Chunk* chunk = nullptr;

    void fold(uint64_t v) {
        for (int i = 0; i < 8; ++i) hash = (hash ^ ((v >> (8 * i)) & 0xFF)) * 1099511628211ull;
    }
    void fold(const Emitted& e) {
        fold(e.block ? 1 : 0);
        fold(e.words.size());
        for (uint32_t w : e.words) fold(w);
        fold((uint64_t(e.records) << 32) | e.loads);
        fold((uint64_t(e.stores) << 32) | declined(e.refused));
    }

    // The opcode a block ended at, as the record has it: its number, and for
    // none the count of opcodes there were when the record was made, which is
    // the number it holds for that -- an opcode appended since moves OP_COUNT
    // and no word of any block, and is not to move the record. An opcode
    // numbered from that count on is folded above every number the record
    // knows, so that it is no block's "none".
    static uint64_t declined(uint16_t refused) {
        constexpr uint64_t kOpcodesOfTheRecord = 285;
        if (refused >= OP_COUNT) return kOpcodesOfTheRecord;
        return refused >= kOpcodesOfTheRecord ? refused + 0x10000u : refused;
    }
};

std::string wordsText(const std::vector<uint32_t>& words) {
    std::string s;
    char one[16];
    for (uint32_t w : words) {
        snprintf(one, sizeof one, "%s%08x", s.empty() ? "" : " ", w);
        s += one;
    }
    return s.empty() ? "(none)" : s;
}

std::string blockText(const Emitted& e) {
    char line[240];
    int n = snprintf(line, sizeof line, "%s, %zu words, %u records, %u loads, %u stores, %s%s",
                     e.block ? "a block" : "no block", e.words.size(), e.records, e.loads, e.stores,
                     e.refused < OP_COUNT ? "declined " : "nothing declined",
                     e.refused < OP_COUNT ? irOpName(e.refused) : "");
    if (e.round_back)
        snprintf(line + n, sizeof line - size_t(n), ", goes round inside itself: a turn is words %u to %u",
                 e.round_top, e.round_back);
    return line;
}

// One block from the emitter, into the line being made: whether there is
// one, its words, its records, loads and stores, and what it declined.
void oneBlock(const Options& opt, Fetch fetch, void* ctx, uint32_t pc, Totals* t) {
    Emitted e = emit(opt, fetch, ctx, pc);
    ++t->starts;
    if (e.block) {
        ++t->blocks;
        t->records += e.records;
        t->words += e.words.size();
        t->loads += e.loads;
        t->stores += e.stores;
        if (e.round_back) {
            ++t->rounds;
            t->round_records += e.records;
            t->round_words += uint64_t(e.round_back - e.round_top) + 1;
        }
    }
    if (e.refused < OP_COUNT) ++t->refused[e.refused];
    // Every 997th block, a bit of its first word.
    if (opt.tamper_word && e.block && t->blocks % 997 == 1) {
        e.words[0] ^= 1u << 5;
        ++t->tampered;
    }
    const uint64_t before = t->hash;
    t->hash = 1469598103934665603ull;
    t->fold(e);
    const uint64_t h = t->hash;
    t->hash = before;
    t->fold(e);
    frozen::Chunk& c = *t->chunk;
    ++c.count;
    c.answer = frozen::fnvOf(c.answer, h);
    if (c.listed()) printf("%s block at %#x: %s, answered %016llx\n", c.name.c_str(), pc, blockText(e).c_str(),
                           (unsigned long long)h);
}

// The end of a mode: its lines printed, or held.
int frozenTotals(const Options& opt, const char* mode, const Totals& t, const std::string& what,
                 const std::string& prefix) {
    frozen::Chunk& c = *t.chunk;
    c.end();
    if (opt.ask.list) {
        if (c.found()) return 0;
        fprintf(stderr, "jit-diff: no line %s\n", opt.ask.list);
        return 2;
    }
    if (opt.ask.path) {
        printf("jit-diff %s: %s%llu starts, %llu blocks, %llu records -> %llu words, %llu loads, %llu stores; "
               "the emitter %016llx",
               mode, what.c_str(), (unsigned long long)t.starts, (unsigned long long)t.blocks,
               (unsigned long long)t.records, (unsigned long long)t.words, (unsigned long long)t.loads,
               (unsigned long long)t.stores, (unsigned long long)t.hash);
        if (opt.mutate != JitMutation::None) printf("; told to commit %s", Jit::mutationName(opt.mutate));
        if (t.tampered) printf("; %llu tampered with", (unsigned long long)t.tampered);
        printf("\n");
        // Said apart from the line of totals, which a check reads by its
        // words: the blocks whose last record branches to their first.
        printf("  blocks that go round inside themselves: %llu, a turn of which is %llu records in %llu words\n",
               (unsigned long long)t.rounds, (unsigned long long)t.round_records, (unsigned long long)t.round_words);
        std::vector<std::pair<uint64_t, uint16_t>> ref;
        for (const auto& [op, n] : t.refused) ref.push_back({n, op});
        std::sort(ref.rbegin(), ref.rend());
        printf("  blocks ended by a form the emitter declined:");
        for (size_t i = 0; i < ref.size() && i < 12; ++i)
            printf(" %s x%llu", irOpName(ref[i].second), (unsigned long long)ref[i].first);
        printf("%s\n", ref.empty() ? " none" : "");
        if (!g_reasons.empty()) {
            std::vector<std::pair<uint64_t, uint16_t>> why;
            for (const auto& [reason, n] : g_reasons) why.push_back({n, reason});
            std::sort(why.rbegin(), why.rend());
            printf("  and why, as the emitter says it:");
            for (const auto& [n, reason] : why) {
                char text[80] = {};
                ios32_jit_refusal(reason, reinterpret_cast<uint8_t*>(text), sizeof text - 1);
                printf(" %s x%llu;", text, (unsigned long long)n);
            }
            printf("\n");
        }
    }
    return frozen::finish(opt.ask, prefix, c.lines);
}

// ---- words ---------------------------------------------------------------------

const Record* imageRecord(void* ctx, uint32_t pc, uint32_t* follows) {
    const Image& img = *static_cast<const Image*>(ctx);
    const ImageHeader& h = img.header();
    if (pc < h.pcmap_base) return nullptr;
    const uint32_t slot = (pc - h.pcmap_base) / 2;
    if (slot >= h.n_pcmap) return nullptr;
    const uint32_t idx = img.pcmap()[slot];
    if (idx == kNoRecord || idx >= h.n_code) return nullptr;
    *follows = (img.linearNext()[idx >> 3] >> (idx & 7)) & 1;
    return &img.code()[idx];
}

int words(const char* path, const char* one, const Options& opt) {
    Image img;
    std::string err;
    if (!img.open(path, &err)) {
        fprintf(stderr, "jit-diff: %s: %s\n", path, err.c_str());
        return 2;
    }
    void* ctx = &img;
    if (one) {
        const uint32_t pc = strtoul(one, nullptr, 0);
        const Emitted e = emit(opt, imageRecord, ctx, pc);
        printf("block at %#x\n  %s\n  %s\n", pc, blockText(e).c_str(), wordsText(e.words).c_str());
        return 0;
    }
    Totals t;
    frozen::Chunk chunk;
    chunk.list = opt.ask.list;
    t.chunk = &chunk;
    const std::string prefix = "jit/words/" + frozen::sha256(path) + "/";
    const ImageHeader& h = img.header();
    for (uint32_t slot = 0; slot < h.n_pcmap; ++slot) {
        const uint32_t idx = img.pcmap()[slot];
        if (idx == kNoRecord || idx >= h.n_code) continue;
        const uint32_t pc = h.pcmap_base + slot * 2;
        if (t.starts % 4096 == 0) {
            char nth[16];
            snprintf(nth, sizeof nth, "%03llu", (unsigned long long)(t.starts / 4096));
            chunk.begin(prefix + nth, false);
        }
        oneBlock(opt, imageRecord, ctx, pc, &t);
    }
    return frozenTotals(opt, "words", t, "", prefix);
}

// ---- gen -----------------------------------------------------------------------

struct Run {
    std::vector<std::pair<uint32_t, Record>> records;  // by address, rising
};

const Record* runRecord(void* ctx, uint32_t pc, uint32_t* follows) {
    const Run& run = *static_cast<const Run*>(ctx);
    auto it = std::lower_bound(run.records.begin(), run.records.end(), pc,
                               [](const std::pair<uint32_t, Record>& r, uint32_t at) { return r.first < at; });
    if (it == run.records.end() || it->first != pc) return nullptr;
    // One line from end to end: every record but the last is followed.
    *follows = it + 1 != run.records.end() ? 1 : 0;
    return &it->second;
}

// A run about to be asked of the emitter: a new line every `per` runs, and
// the run's records -- each one's address and its sixteen bytes -- into the
// line's digest of what was asked.
void frozenRun(frozen::Chunk* chunk, const std::string& prefix, uint64_t runs, uint64_t per, const Run& run) {
    if (runs % per == 0) {
        char nth[16];
        snprintf(nth, sizeof nth, "%03llu", (unsigned long long)(runs / per));
        chunk->begin(prefix + nth, true);
    }
    for (const auto& [pc, rec] : run.records) {
        chunk->input = frozen::fnvOf(chunk->input, pc);
        chunk->input = frozen::fnv(chunk->input, &rec, sizeof rec);
    }
    if (chunk->listed()) printf("%s run %llu: %zu records from %#x\n", chunk->name.c_str(),
                                (unsigned long long)runs, run.records.size(), run.records.front().first);
}

int gen(uint64_t n, uint64_t seed, const Options& opt) {
    Totals t;
    Rng rng(mix(seed, 0x4A17));
    Encoder enc(rng);
    std::set<uint16_t> ops;
    uint64_t runs = 0, units = 0, dropped = 0, made = 0, returns = 0;
    frozen::Chunk chunk;
    char prefix[48];
    snprintf(prefix, sizeof prefix, "jit/gen/%llu/", (unsigned long long)seed);
    chunk.list = opt.ask.list;
    t.chunk = &chunk;
    while (made < n) {
        // One run: an instruction set, an address, a length, and most of the
        // time a return after it so that the last block has a way out.
        const bool thumb = rng.below(2) != 0;
        const uint32_t want = 1 + rng.below(40);
        const uint32_t at = 0x10000 + (rng.below(0x100000) & ~3u);
        Run run;
        uint32_t pc = at;
        while (run.records.size() < want) {
            const Unit u = enc.make();
            if (u.bytes.empty() || u.thumb != thumb) continue;
            ++units;
            Record out[8];
            const size_t got = lowerRun(u.bytes.data(), u.bytes.size(), pc, thumb, out, 8);
            size_t bytes = 0;
            for (size_t i = 0; i < got; ++i) bytes += out[i].size;
            // All of it or none: an IT block cut short is not what was assembled.
            if (!got || bytes != u.bytes.size()) {
                ++dropped;
                continue;
            }
            for (size_t i = 0; i < got; ++i) {
                run.records.push_back({pc, out[i]});
                ops.insert(out[i].op);
                pc += out[i].size;
            }
        }
        if (!rng.one_in(4)) {
            uint8_t ret[4] = {0x1e, 0xff, 0x2f, 0xe1};  // bx lr
            size_t size = 4;
            if (thumb) {
                ret[0] = 0x70;
                ret[1] = 0x47;
                size = 2;
            }
            Record out[2];
            if (lowerRun(ret, size, pc, thumb, out, 1) == 1) {
                run.records.push_back({pc, out[0]});
                ++returns;
            }
        }
        frozenRun(&chunk, prefix, runs, 64, run);
        ++runs;
        made += run.records.size();
        for (const auto& [start, rec] : run.records) {
            (void)rec;
            oneBlock(opt, runRecord, &run, start, &t);
        }
    }
    int taken = 0;
    for (uint16_t op : ops)
        if (Jit::implemented(op)) ++taken;
    char what[256];
    snprintf(what, sizeof what,
             "seed %llu, %llu runs of %llu units (%llu the lowering would not take), %llu with a return, "
             "%zu opcodes of which the emitter takes %d; ",
             (unsigned long long)seed, (unsigned long long)runs, (unsigned long long)units,
             (unsigned long long)dropped, (unsigned long long)returns, ops.size(), taken);
    return frozenTotals(opt, "gen", t, what, prefix);
}

// ---- cases ---------------------------------------------------------------------
//
// Records made by hand, a block a mistake: what each of --mutate's emitter
// mutations needs to show, where an image or the encoder may not have it. No
// lowering writes a register shifted right by nought -- the encoding's
// thirty-two is recorded as thirty-two -- and the staged image has no straight
// run of 193 records, so those three mutations show here and nowhere else.

struct Rec {
    Record in{};
    Rec(uint16_t op, uint8_t rd = 0, uint8_t rn = 0, uint8_t rm = 0) {
        in.op = op;
        in.cond = COND_AL;
        in.rd = rd;
        in.rn = rn;
        in.rm = rm;
        in.shift_type = SH_NONE;
        in.size = 4;
    }
    Rec& imm(uint32_t v) { in.imm = v; return *this; }
    Rec& reg() { in.flags |= IF_REG_OPERAND; return *this; }
    Rec& flags(uint8_t f) { in.flags |= f; return *this; }
    Rec& cond(uint8_t c) { in.cond = c; return *this; }
    Rec& shift(uint8_t type, uint8_t amt) { in.shift_type = type; in.shift_amt = amt; return *this; }
    Rec& extra(uint8_t e) { in.extra = e; return *this; }
    Rec& rs(uint8_t r) { in.rs = r; return *this; }
};

struct Case {
    const char* name;
    std::vector<Rec> records;
};

std::vector<Case> theCases() {
    const Rec ret = Rec(OP_BX, 0, 0, kRegLR);
    const Rec cmp = Rec(OP_CMP, 0, 0, 1).reg();
    std::vector<Case> cases = {
        {"a logical op that sets flags after a compare",
         {cmp, Rec(OP_AND, 2, 3, 4).reg().flags(IF_SETFLAGS), ret}},
        {"a flag-setting op of a rotated constant",
         {Rec(OP_AND, 0, 1).imm(0xff000000u).flags(IF_SETFLAGS), ret}},
        {"a flag-setting move of a rotated constant",
         {Rec(OP_MOV, 0).imm(0x00ff0000u).flags(IF_SETFLAGS), ret}},
        {"an add whose destination and operand are both new to the block",
         {Rec(OP_ADD, 0, 1, 2).reg(), ret}},
        {"a register first touched under a condition",
         {cmp, Rec(OP_MOV, 2, 0, 3).reg().cond(COND_NE), ret}},
        {"a branch", {Rec(OP_B).imm(0x2000)}},
        {"a conditional branch", {cmp, Rec(OP_B).imm(0x2000).cond(COND_NE)}},
        {"a pop of the pc under a condition",
         {cmp, Rec(OP_LDM, 0, kRegSP).imm(0x8080).flags(IF_WRITEBACK).extra(LDM_IA).cond(COND_NE), ret}},
        {"a call through a register", {Rec(OP_BLX_REG, 0, 0, 3)}},
        {"a call through lr", {Rec(OP_BLX_REG, 0, 0, kRegLR)}},
        {"a Thumb call", {Rec(OP_BL).imm(0x2000).flags(IF_THUMB)}},
        {"a Thumb call through a register", {Rec(OP_BLX_REG, 0, 0, 3).flags(IF_THUMB)}},
        {"an operand shifted right by a recorded nought",
         {Rec(OP_ADD, 0, 1, 2).reg().shift(SH_LSR, 0), ret}},
        {"an operand shifted right arithmetically by a recorded nought",
         {Rec(OP_ORR, 0, 1, 2).reg().shift(SH_ASR, 0), ret}},
        {"a block load, decrement before", {Rec(OP_LDM, 0, 0).imm(0x000e).extra(LDM_DB), ret}},
        {"a block store, decrement before, with write-back",
         {Rec(OP_STM, 0, kRegSP).imm(0x40f0).flags(IF_WRITEBACK).extra(LDM_DB), ret}},
        {"an add of a constant of 0x1000s", {Rec(OP_ADD, 0, 1).imm(0x3000), ret}},
        {"a load below its base",
         {Rec(OP_LDR, 0, 1).imm(8).flags(IF_PREINDEX | IF_SUBTRACT), ret}},
        {"a compare and a branch on zero", {Rec(OP_CBZ, 0, 2).imm(0x2000)}},
    };
    // Twelve registers, which is every host register that costs nothing, and
    // then an instruction that reads a thirteenth before it is refused, for
    // an operand that is rotated through the carry: what is rolled back is the
    // host register it took. (Thirteen and a fourteenth, while a block was not handed what is
    // left of the slice in a register of its own.)
    Case refused{"a refusal after a register was taken", {}};
    for (uint8_t r = 0; r < 12; ++r) refused.records.push_back(Rec(OP_ADD, r, r).imm(1));
    refused.records.push_back(Rec(OP_ADD, 0, kRegLR, 1).reg().shift(SH_RRX, 0));
    cases.push_back(refused);
    // All fifteen, so that the block saves and restores a pair.
    Case fifteen{"a block that uses every guest register", {}};
    for (uint8_t r = 0; r < 15; ++r) fifteen.records.push_back(Rec(OP_ADD, r, r).imm(1));
    fifteen.records.push_back(ret);
    cases.push_back(fifteen);
    // More records than a block takes, none of which ends one.
    Case run{"a straight run of two hundred records", {}};
    for (int i = 0; i < 200; ++i) run.records.push_back(Rec(OP_ADD, uint8_t(i % 8), uint8_t(i % 8)).imm(1));
    run.records.push_back(ret);
    cases.push_back(run);
    // The pc as an operand is a number the block is made with: four past a
    // Thumb record and eight past an ARM one. After the others, whose lines of
    // the record are older than these.
    cases.push_back({"an add of the pc in Thumb", {Rec(OP_ADD, 0, 0, kRegPC).reg().flags(IF_THUMB), ret}});
    cases.push_back({"a load from the pc and an index", {Rec(OP_LDR, 0, kRegPC, 1).reg().flags(IF_PREINDEX), ret}});
    cases.push_back({"a sum into the pc, which is a jump through a table",
                     {Rec(OP_ADD, kRegPC, kRegPC, 0).reg().shift(SH_LSL, 2), ret}});
    // The scalar floating point, in the interpreter's operand order: which
    // operand of a sum is first, a product rounded before it is added, and a
    // compare's four flags, taken by the vmrs after it and read by a branch.
    cases.push_back({"a sum of two doubles", {Rec(OP_VADD, 5, 2, 17).extra(FP_DOUBLE), ret}});
    cases.push_back({"a product of singles added to a third", {Rec(OP_VMLA, 5, 2, 9), ret}});
    cases.push_back({"a compare of doubles, its flags taken and branched on",
                     {Rec(OP_VCMP, 0, 2, 17).extra(FP_DOUBLE), Rec(OP_VMRS), Rec(OP_B).imm(0x2000).cond(COND_GT)}});
    // NEON on whole registers of singles, in the interpreter's instruction
    // order: a sum that is of singles and not of words, on a Q register the
    // unscaled load reaches and one it does not; a product rounded before the
    // accumulator is added to it; and a maximum that is a compare and a
    // select, whose NaN is the second operand's.
    const uint8_t singles_q = neonExtra(true, 2, NK_FLOAT), singles_d = neonExtra(false, 2, NK_FLOAT);
    cases.push_back({"a sum of single lanes on a Q register", {Rec(OP_VN_ADD, 4, 0, 18).extra(singles_q), ret}});
    cases.push_back({"a product of single lanes added to a third", {Rec(OP_VN_MLA, 5, 2, 9).extra(singles_d), ret}});
    cases.push_back({"a maximum of single lanes", {Rec(OP_VN_MAX, 5, 2, 9).extra(singles_d), ret}});
    // A block whose last record branches to its first, which goes round
    // inside itself: what is left of the slice asked before each turn, and
    // the flags where the turn before left them -- a move under a condition
    // as the first record asks them. The cases are laid from 0x1000.
    cases.push_back({"a count that runs down and a branch back to it",
                     {Rec(OP_ADD, 4, 4).imm(1), Rec(OP_SUB, 2, 2).imm(1).flags(IF_SETFLAGS),
                      Rec(OP_B).imm(0x1000).cond(COND_NE)}});
    cases.push_back({"a move under a condition, a compare and a branch back on it",
                     {Rec(OP_MOV, 2, 0, 3).reg().cond(COND_NE), cmp, Rec(OP_B).imm(0x1000).cond(COND_NE)}});
    // The forms a managed runtime's code is made of: a shift by a register,
    // whose amount is the low byte of the register whole.
    cases.push_back({"a shift by a register", {Rec(OP_LSL, 0, 0, 1).rs(2).flags(IF_SHIFT_BY_REG), ret}});
    // A load of two words whose first is the base's, which waits until both
    // are in.
    cases.push_back({"a load of two words whose first is the base's",
                     {Rec(OP_LDRD, 0, 0).rs(1).flags(IF_PREINDEX), ret}});
    // A call under a condition, which writes lr where it is made.
    cases.push_back({"a call under a condition", {cmp, Rec(OP_BL).imm(0x2000).cond(COND_NE)}});
    // A long multiply, its product's halves to two registers.
    cases.push_back({"a long multiply", {Rec(OP_UMULL, 0, 2, 3).rs(1), ret}});
    // The rest of NEON a phone's game was counted walking for (unit 7j): a
    // rounding halving add of unsigned bytes, an interleave of two D
    // registers, a widening add, a rounding narrow by two and a load of
    // structures of two into four registers.
    cases.push_back({"a rounding halving add of unsigned bytes",
                     {Rec(OP_VN_RHADD, 5, 2, 9).extra(neonExtra(true, 0, NK_UNSIGNED)), ret}});
    cases.push_back({"an interleave of two D registers", {Rec(OP_VN_ZIP, 4, kNoReg, 6).extra(neonExtra(false, 0, NK_INT)), ret}});
    cases.push_back({"a widening add of unsigned bytes", {Rec(OP_VN_ADDL, 4, 2, 3).extra(neonExtra(false, 0, NK_UNSIGNED)), ret}});
    cases.push_back({"a rounding narrow by two", {Rec(OP_VN_RSHRN, 5, 0, 4).imm(2).extra(neonExtra(false, 0, NK_INT)), ret}});
    cases.push_back({"a load of structures of two words into four registers",
                     {Rec(OP_VN_LDN, 0, 1, kNoReg).imm(8).rs(2).shift(2, 4).extra(neonExtra(false, 2, NK_INT)), ret}});
    // What is left of the integer forms (unit 7k): a shift with the flags, by
    // a constant, whose carry is the last bit shifted out.
    cases.push_back({"a shift right with the flags", {Rec(OP_LSR, 0, 0, 1).shift(SH_NONE, 11).flags(IF_SETFLAGS), ret}});
    // A logical operation with the flags of a register shifted, whose carry
    // is the shifter's, and a sum of a rotated register.
    cases.push_back({"an and with the flags of a register shifted right",
                     {Rec(OP_AND, 0, 1, 2).reg().shift(SH_LSR, 4).flags(IF_SETFLAGS), ret}});
    cases.push_back({"a sum of a rotated register", {Rec(OP_ADD, 0, 1, 2).reg().shift(SH_ROR, 27), ret}});
    // A table branch of halfwords after the record, which goes twice its
    // entry past the pc.
    cases.push_back({"a table branch of halfwords", {Rec(OP_TBH, 0, kRegPC, 2).flags(IF_THUMB)}});
    // The float cache (unit 7m): a sum into d4 that it keeps, an interleave
    // that writes d4 behind it, and a sum that reads d4 after; and the same
    // sum under a condition, with the one after it.
    cases.push_back({"a sum the float cache keeps, a permute of its register and a sum of it",
                     {Rec(OP_VN_ADD, 4, 0, 1).extra(singles_d), Rec(OP_VN_ZIP, 4, kNoReg, 6).extra(neonExtra(false, 0, NK_INT)),
                      Rec(OP_VN_ADD, 5, 4, 4).extra(singles_d), ret}});
    cases.push_back({"a sum under a condition and a sum of it",
                     {cmp, Rec(OP_VN_ADD, 4, 0, 1).extra(singles_d).cond(COND_NE), Rec(OP_VN_ADD, 5, 4, 4).extra(singles_d), ret}});
    // A guest's barriers, each a `dmb ish` of the block's: the three kinds
    // by the lowering's numbers (DMB 0, DSB 1, ISB 2; the CP15 writes of
    // ARMv6 are the same records), between loads and stores, the last under
    // a condition as an ARMv6 `mcrne` is. And CLREX between a load and a
    // store, which clears the reservation's byte of the state. The image has
    // neither, and the encoder no barrier.
    const Rec load = Rec(OP_LDR, 0, 1).flags(IF_PREINDEX), store = Rec(OP_STR, 0, 2).flags(IF_PREINDEX);
    cases.push_back({"a barrier of each kind between loads and stores, the last under a condition",
                     {load, Rec(OP_BARRIER).extra(0), store, Rec(OP_BARRIER).extra(1), load,
                      Rec(OP_BARRIER).extra(2).cond(COND_NE), store, ret}});
    cases.push_back({"a clear of the reservation between a load and a store", {load, Rec(OP_CLREX), store, ret}});
    return cases;
}

int cases(const Options& opt) {
    Totals t;
    const std::vector<Case> all = theCases();
    frozen::Chunk chunk;
    chunk.list = opt.ask.list;
    t.chunk = &chunk;
    uint64_t nth = 0;
    for (const Case& c : all) {
        Run run;
        uint32_t pc = 0x1000;
        for (const Rec& r : c.records) {
            run.records.push_back({pc, r.in});
            pc += r.in.size;
        }
        frozenRun(&chunk, "jit/cases/", nth++, 1, run);
        if (chunk.listed()) printf("%s is the case of %s\n", chunk.name.c_str(), c.name);
        for (const auto& [start, rec] : run.records) {
            (void)rec;
            oneBlock(opt, runRecord, &run, start, &t);
        }
    }
    char what[64];
    snprintf(what, sizeof what, "%zu cases; ", all.size());
    return frozenTotals(opt, "cases", t, what, "jit/cases/");
}

// ---- fields --------------------------------------------------------------------
//
// Records nobody lowered: every field drawn, within what a field can hold --
// sixteen registers, the five shifts and none, an amount up to sixty-three,
// any flags, any condition, a constant of a few shapes -- for the opcodes the
// emitter takes and a few it does not. A lowering writes a small part of
// that, and an emitter is two hundred branches on those fields; this walks
// the ones no image reaches, a right shift recorded as nought among them.

int fields(uint64_t n, uint64_t seed, const Options& opt) {
    Totals t;
    Rng rng(mix(seed, 0xF1E1D5));
    std::vector<uint16_t> ops;
    for (uint16_t o = 0; o < OP_COUNT; ++o)
        if (Jit::implemented(o)) ops.push_back(o);
    const uint16_t others[] = {OP_UMULL, OP_LDRD, OP_RRX, OP_UBFX, OP_SVC, OP_VADD};
    uint64_t runs = 0, made = 0;
    frozen::Chunk chunk;
    char prefix[48];
    snprintf(prefix, sizeof prefix, "jit/fields/%llu/", (unsigned long long)seed);
    chunk.list = opt.ask.list;
    t.chunk = &chunk;
    while (made < n) {
        Run run;
        uint32_t pc = 0x10000 + (rng.below(0x100000) & ~3u);
        const uint32_t want = 1 + rng.below(12);
        for (uint32_t i = 0; i < want; ++i) {
            Record in{};
            in.op = rng.one_in(24) ? others[rng.below(6)] : ops[rng.below(uint32_t(ops.size()))];
            in.cond = rng.one_in(4) ? uint8_t(rng.below(16)) : uint8_t(COND_AL);
            if (rng.one_in(64)) in.cond |= kCondUnverified;
            in.flags = uint8_t(rng.one_in(3) ? rng.below(256) : (rng.below(2) ? IF_REG_OPERAND : 0) |
                                                                    (rng.below(4) ? 0 : IF_SETFLAGS) |
                                                                    (rng.below(2) ? IF_THUMB : 0));
            // The pc now and then, wherever a register goes.
            auto reg = [&] { return uint8_t(rng.one_in(12) ? 15 : rng.below(15)); };
            in.rd = reg();
            in.rn = reg();
            in.rm = reg();
            in.rs = reg();
            switch (rng.below(6)) {
                case 0: in.imm = rng.below(0x1000); break;
                case 1: in.imm = rng.below(0x1000) << 12; break;
                case 2: in.imm = rng.below(256) << (2 * rng.below(13)); break;
                case 3: in.imm = rng.below(256) * 0x01010101u; break;
                case 4: in.imm = rng.below(0x10000); break;
                default: in.imm = rng.u32(); break;
            }
            static const uint8_t kShifts[] = {SH_NONE, SH_NONE, SH_LSL, SH_LSR, SH_ASR, SH_ROR, SH_RRX, 9};
            in.shift_type = kShifts[rng.below(8)];
            in.shift_amt = uint8_t(rng.one_in(4) ? 0 : rng.one_in(6) ? 32 + rng.below(32) : rng.below(32));
            in.size = (in.flags & IF_THUMB) && rng.below(2) ? 2 : 4;
            in.extra = uint8_t(rng.one_in(16) ? rng.below(256) : rng.below(4));
            run.records.push_back({pc, in});
            pc += in.size;
        }
        frozenRun(&chunk, prefix, runs, 256, run);
        ++runs;
        made += run.records.size();
        for (const auto& [start, rec] : run.records) {
            (void)rec;
            oneBlock(opt, runRecord, &run, start, &t);
        }
    }
    char what[96];
    snprintf(what, sizeof what, "seed %llu, %llu runs; ", (unsigned long long)seed, (unsigned long long)runs);
    return frozenTotals(opt, "fields", t, what, prefix);
}

}  // namespace jitdiff

int jitDiffMain(int argc, char** argv) {
    jitdiff::Options opt;
    int i = 2;
    for (; i < argc && !strncmp(argv[i], "--", 2); ++i) {
        if (!strcmp(argv[i], "--mutate") && i + 1 < argc) {
            opt.mutate = Jit::mutationNamed(argv[++i]);
            if (opt.mutate == JitMutation::None) {
                fprintf(stderr, "jit-diff: --mutate does not know %s (m32run-jit --jit-diff mutations)\n", argv[i]);
                return 2;
            }
        } else if (!strcmp(argv[i], "--tamper") && i + 1 < argc) {
            if (strcmp(argv[++i], "word")) {
                fprintf(stderr, "jit-diff: --tamper is word here; reg, memory and stat are the runs' "
                                "(m32run-jit IMAGE --jit-diff --tamper ...)\n");
                return 2;
            }
            opt.tamper_word = true;
        } else {
            fprintf(stderr, "jit-diff: %s is no option\n", argv[i]);
            return 2;
        }
    }
    if (!jitdiff::mutationsAgree()) return 2;
    const int left = argc - i;
    if (left >= 1 && !strcmp(argv[i], "mutations")) {
        for (uint32_t k = 1; k < uint32_t(JitMutation::Count); ++k) printf("%s\n", Jit::mutationName(JitMutation(k)));
        return 0;
    }
    // The emitter and its record: what is left after a mode's own arguments,
    // which for words are the image and for gen and fields the count and the
    // seed, both said.
    if (left >= 1) {
        const int own = !strcmp(argv[i], "cases") ? 1 : !strcmp(argv[i], "words") ? 2 : 3;
        const bool mode = !strcmp(argv[i], "cases") || !strcmp(argv[i], "words") || !strcmp(argv[i], "gen") ||
                          !strcmp(argv[i], "fields");
        char* end = nullptr;
        const bool a_pc = !strcmp(argv[i], "words") && left == 3 && (strtoul(argv[i + 2], &end, 0), *end == 0);
        if (a_pc) return jitdiff::words(argv[i + 1], argv[i + 2], opt);
        if (mode && left > own) {
            opt.ask = frozen::ask(left - own, argv + i + own);
            if (!opt.ask.given) {
                fprintf(stderr, "jit-diff: after %s and its arguments, record, the path of a record or list NAME\n",
                        argv[i]);
                return 2;
            }
            if (own == 1) return jitdiff::cases(opt);
            if (own == 2) return jitdiff::words(argv[i + 1], nullptr, opt);
            const uint64_t n = strtoull(argv[i + 1], nullptr, 0), seed = strtoull(argv[i + 2], nullptr, 0);
            return !strcmp(argv[i], "gen") ? jitdiff::gen(n, seed, opt) : jitdiff::fields(n, seed, opt);
        }
    }
    fprintf(stderr,
            "usage: m32run-jit --jit-diff [--mutate KIND] [--tamper word] words <image.i32> | gen <records> <seed> |\n"
            "                  fields <records> <seed> | cases   and then   record | <record> | list <line>\n"
            "       m32run-jit --jit-diff [--mutate KIND] words <image.i32> <pc>\n"
            "       m32run-jit --jit-diff mutations\n"
            "       m32run-jit <image.i32> --classes 0 --jit-diff mix|all [--mutate KIND] [--tamper reg|memory|stat]\n"
            "                  --frozen record | <record> | list <line>\n"
            "       m32run-jit <image.i32> --classes 0 --jit-diff [mix|all|<function>]\n");
    return 2;
}
