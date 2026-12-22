// The block JIT's host side. See ios32/jit.h for what the JIT is for and what
// it is not; the emitter and the loop are rust/crates/ios32-jit, and the loop
// is entered from Interpreter::runRust (core/src/interpreter/run.cpp).
//
// On a host that gives out no executable memory the class still links and
// reports itself unavailable, so a call site needs no test of its own.
//
// The whole file is under IOS32_JIT: the app's project lists it among its
// sources, and a build without the JIT compiles it to nothing.
#if IOS32_JIT
#include "ios32/jit.h"

#include <cstdio>
#include <cstring>

#include "ios32/recompiler_runtime.h"
#include "ios32/rust/jit.h"

namespace ios32 {

// Where the guest's flags live in the state both engines share. Four separate
// bytes rather than a nibble because the generated C reads them by name, and
// the emitter has to write exactly what that reads: its library says where it
// writes them, and is not run if that is somewhere else.
static constexpr uint32_t kOffN = offsetof(RecompilerCpu, n);
static constexpr uint32_t kOffZ = offsetof(RecompilerCpu, z);
static constexpr uint32_t kOffC = offsetof(RecompilerCpu, c);
static constexpr uint32_t kOffV = offsetof(RecompilerCpu, v);
static_assert(offsetof(RecompilerCpu, r) == 0, "the register file must be first");
static_assert(kOffZ == kOffN + 1 && kOffC == kOffN + 2 && kOffV == kOffN + 3,
              "the four flag bytes must be one word, which the reload reads");

// ------------------------------------------------------------------- the JIT

namespace {
const char* const kMutationNames[] = {
    "",
#define X(name, text) text,
    IOS32_JIT_MUTATIONS(X)
#undef X
};
}  // namespace

const char* Jit::mutationName(JitMutation m) {
    return m < JitMutation::Count ? kMutationNames[uint32_t(m)] : "";
}

JitMutation Jit::mutationNamed(const char* name) {
    for (uint32_t k = 1; k < uint32_t(JitMutation::Count); ++k)
        if (!strcmp(name, kMutationNames[k])) return JitMutation(k);
    return JitMutation::None;
}

bool Jit::implemented(uint16_t op) {
    return ios32_jit_implemented(op) != 0;
}

Jit::Jit(const Loader& session, bool counted) : code_(JitCode::ofProcess()) {
    make(&session, JitMutation::None, counted);
}

Jit::Jit(Interpreter& interpreter, JitMutation mutation)
    : interpreter_(&interpreter), code_(JitCode::ofProcess()) {
    make(nullptr, mutation, true);
    // From here the interpreter's plain slices are the JIT's.
    if (rust_) interpreter.setJit(number_);
}

void Jit::make(const Loader* session, JitMutation mutation, bool counted) {
    if (!code_.available()) return;
    // The Rust JIT writes the guest's flags by their place in the state, and
    // was built with a list of opcodes: both are this binary's or it is not
    // run.
    const Ios32JitFormat format = ios32_jit_format();
    if (format.flags_offset != kOffN || format.opcodes != OP_COUNT) {
        why_not_ = "the Rust JIT was built for another CpuState or another list of opcodes";
        return;
    }
    // What it asks of this side is the code buffer, which is written here and
    // only here -- see JitCode::install. The records it compiles and the
    // interpreter it runs beside are the ones of the slice it is handed. It
    // asks from whichever thread came to a record first, under its own lock.
    Ios32JitHost host{};
    host.ctx = this;
    host.install = [](void* self, const uint32_t* words, size_t count) -> const void* {
        Jit* jit = static_cast<Jit*>(self);
        const void* at = jit->code_.install(words, count);
        if (at) jit->code_bytes_.fetch_add(count * 4, std::memory_order_relaxed);
        return at;
    };
    // A link, and its undoing: one word of a block this JIT installed,
    // written where the block's words were written. See JitCode::patch.
    host.patch = [](void* self, const void* at, uint32_t word) -> uint32_t {
        return static_cast<Jit*>(self)->code_.patch(at, word) ? 1u : 0u;
    };
    rust_ = ios32_jit_new(&host, uint32_t(mutation),
                          (counted ? IOS32_JIT_COUNTED : 0) | (links() ? 0 : IOS32_JIT_NO_LINKS));
    if (!rust_) {
        why_not_ = "the Rust JIT could not be made";
        return;
    }
    number_ = addJit(rust_, session);
    if (!number_) {
        ios32_jit_free(rust_);
        rust_ = nullptr;
        why_not_ = "the process has as many JITs as it keeps: the sessions held back at their "
                   "stop have theirs yet";
        return;
    }
    code_.take();
}

// Nothing can run this JIT's blocks again, by the caller's word: its number
// is free for the next one, what it compiled is forgotten, and the buffer is
// given back -- to be written over once no other JIT holds it.
Jit::~Jit() {
    if (!rust_) return;
    if (interpreter_) interpreter_->setJit(0);
    removeJit(number_);
    ios32_jit_free(rust_);
    code_.giveBack();
}

Jit::Stats Jit::stats() const {
    if (!rust_) return {};
    // One interpreter's: what that one has counted is asked for here, so
    // that a harness reads what its calls ran. A session's interpreters hand
    // theirs in as they end.
    if (interpreter_) interpreter_->handInTally();
    Stats s = statsOf(number_);
    s.code_bytes = code_bytes_.load(std::memory_order_relaxed);
    return s;
}

Jit::Stats Jit::statsOf(uint32_t number) {
    Stats s;
    const Ios32Jit* rust = jitNumbered(number);
    if (!rust) return s;
    takeHandedIn(number);
    const Ios32JitStats r = ios32_jit_stats(rust);
    s.blocks = r.blocks;
    s.rounds = r.rounds;
    s.records = r.records;
    s.words = r.words;
    s.loads = r.loads;
    s.stores = r.stores;
    s.emit_ns = r.emit_ns;
    s.entries = r.entries;
    s.interpreted = r.interpreted;
    s.faults = r.recovered;
    s.run_words = r.ran_words;
    s.run_loads = r.ran_loads;
    s.run_stores = r.ran_stores;
    s.run_records = r.ran_records;
    ios32_jit_declined(rust, s.refused, OP_COUNT);
    s.in_blocks = r.in_blocks;
    s.walked = r.walked;
    s.slices = r.slices;
    s.entered = r.entered;
    s.fallen_into = r.fallen_into;
    s.turns = r.turns;
    s.turns_cut = r.turns_cut;
    s.linked = r.linked;
    s.links = r.links;
    s.unlinked = r.unlinked;
    s.tabled = r.tabled;
    s.doors = r.doors;
    s.door_slots = r.door_slots;
    s.probed = r.probed;
    s.probes_missed = r.probes_missed;
    s.missed = r.missed;
    s.found_behind = r.found_behind;
    s.cache_slots = r.cache_slots;
    s.walks = r.walks;
    s.walks_arrived = r.walks_arrived;
    static_assert(sizeof s.walked_by == sizeof r.walked_by, "a count for every cause the library has");
    memcpy(s.walked_by, r.walked_by, sizeof s.walked_by);
    s.host_arrivals = r.host_arrivals;
    s.imports_answered = r.imports_answered;
    s.import_stops = r.import_stops;
    slicesElsewhere(number, s.slices_elsewhere);
    return s;
}

uint64_t Jit::Holding::charged() const {
    return cache_written + arrivals_written + made * made_each + tails * tail_each + by_key + installed + lines +
           links + lists;
}

uint64_t Jit::Holding::allocated() const {
    return arrivals_asked + made * made_each + tails * tail_each + by_key + installed + lines + links + lists;
}

Jit::Holding Jit::holding() const {
    Holding h;
    if (!rust_) return h;
    const Ios32JitHolding r = ios32_jit_holding(rust_);
    h.cache_written = r.cache_written;
    h.cache_span = r.cache_span;
    h.arrivals_written = r.arrivals_written;
    h.arrivals_asked = r.arrivals_asked;
    h.made = r.made;
    h.made_each = r.made_each;
    h.tails = r.tails;
    h.tail_each = r.tail_each;
    h.by_key = r.by_key;
    h.installed = r.installed;
    h.lines = r.lines;
    h.links = r.links;
    h.lists = r.lists;
    return h;
}

namespace {
// Bytes as the line says them: megabytes with one decimal, or kilobytes under
// a megabyte.
std::string bytesSaid(uint64_t bytes) {
    char text[32];
    if (bytes >= (1u << 20))
        snprintf(text, sizeof text, "%.1f MB", double(bytes) / double(1u << 20));
    else
        snprintf(text, sizeof text, "%.1f KB", double(bytes) / 1024.0);
    return text;
}
}  // namespace

std::string Jit::heldSaid(const Holding& h) {
    if (!h.charged()) return "";
    // The whole first, as the system charges it, and as the allocator counts
    // it, which is what the host heap of the launcher's line reads: the two
    // differ by the cache's pages, which are the system's, and by the table of
    // arrivals, which the allocator counts whole where the system charges its
    // pages written. Then the parts, the largest first as the JIT has them.
    std::string said = "; beside its code it held " + bytesSaid(h.charged()) + ", the allocator counting " +
                       bytesSaid(h.allocated()) + " of what it asked for as in use: the cache in front of the blocks " +
                       bytesSaid(h.cache_written) + " of pages written of the " + bytesSaid(h.cache_span) +
                       " its slots span, the table of arrivals " + bytesSaid(h.arrivals_written) +
                       " of pages written of the " + bytesSaid(h.arrivals_asked) + " asked of the allocator";
    char part[160];
    snprintf(part, sizeof part, ", what was made of %llu records %s (%llu bytes each)", (unsigned long long)h.made,
             bytesSaid(h.made * h.made_each).c_str(), (unsigned long long)h.made_each);
    said += part;
    snprintf(part, sizeof part, ", the ways out and counts of %llu blocks %s (%llu bytes each)",
             (unsigned long long)h.tails, bytesSaid(h.tails * h.tail_each).c_str(), (unsigned long long)h.tail_each);
    said += part;
    said += ", the map behind the cache " + bytesSaid(h.by_key) + ", the blocks by where their words are " +
            bytesSaid(h.installed) + ", the lines of their guest accesses " + bytesSaid(h.lines) + ", the links " +
            bytesSaid(h.links) + " and its other lists " + bytesSaid(h.lists);
    return said;
}

std::string Jit::walkedCause(size_t number) {
    char text[128];
    const size_t n = ios32_jit_walked(uint32_t(number), reinterpret_cast<uint8_t*>(text), sizeof text);
    return std::string(text, n < sizeof text ? n : sizeof text);
}

namespace {
const char* const kSliceReasons[] = {
#define R(name, text) text,
    IOS32_JIT_SLICE_REASONS(R)
#undef R
};
}  // namespace

const char* Jit::sliceReason(JitSliceReason why) {
    return why < JitSliceReason::Count ? kSliceReasons[size_t(why)] : "";
}

std::string Jit::ranSaid(const Stats& st) {
    std::string said;
    char part[512];
    // Of what its slices ran, how much its blocks did and how much the
    // interpreter walked for it. An arrival -- an import's stub, an import
    // answered in the loop, a stand-in -- runs no instruction by either
    // engine, so the two are the whole. Every share is of that whole.
    if (const uint64_t ran = st.in_blocks + st.walked) {
        const auto share = [ran](uint64_t n) { return 100.0 * double(n) / double(ran); };
        snprintf(part, sizeof part,
                 "; of the %llu guest instructions its %llu slices ran, %llu ran inside blocks (%.1f%%) and %llu "
                 "were interpreted (%.1f%%)",
                 (unsigned long long)ran, (unsigned long long)st.slices, (unsigned long long)st.in_blocks,
                 share(st.in_blocks), (unsigned long long)st.walked, share(st.walked));
        said += part;
        // How the loop came to the blocks, and how long they were: what a
        // block costs is the way to it, and that is paid a block.
        if (st.entered) {
            // A turn a block takes inside itself is a block entered: it is
            // one where the block leaves and the loop arrives, and the line
            // of a JIT that goes round reads beside one that does not.
            // And so is a block entered by a link, from another block's way
            // out, and one a way out by a register's value found in the table
            // of arrivals: the loop came to none of them.
            snprintf(part, sizeof part,
                     "; %llu blocks were entered, %llu of them fallen into from the instruction before, %llu "
                     "arrived at, %llu a turn taken inside a block that branched to its own start, %llu "
                     "entered from another block by a link and %llu from another block's way out by a register, "
                     "%.1f instructions a block",
                     (unsigned long long)st.entered, (unsigned long long)st.fallen_into,
                     (unsigned long long)(st.entered - st.fallen_into - st.turns - st.linked - st.probed),
                     (unsigned long long)st.turns, (unsigned long long)st.linked, (unsigned long long)st.probed,
                     double(st.in_blocks) / double(st.entered));
            said += part;
            // What was linked, and what of it was undone: by a memory watch
            // armed, by the null page's switch, or by an interpreter whose
            // arrivals are answered another way than those before it.
            if (st.links) {
                snprintf(part, sizeof part, "; %llu links were made between blocks", (unsigned long long)st.links);
                said += part;
                if (st.unlinked) {
                    snprintf(part, sizeof part, " and %llu of them undone", (unsigned long long)st.unlinked);
                    said += part;
                }
            } else if (!links()) {
                said += "; no link was made between blocks, no arrival answered from a table and no table asked "
                        "at a way out by a register, IOS32_JIT_LINKS being 0";
            }
            // What the table of arrivals did: how many of the loop's arrivals
            // were no arrival, the table having the answer by the address and
            // the instruction set; how often an answer was put there, and in
            // how large a table; and how often a block that left by a
            // register asked it and came back to the loop -- the blocks that
            // did not come back are in the sentence above.
            if (st.doors) {
                snprintf(part, sizeof part,
                         "; %llu of the arrivals were answered by the table of arrivals, in which an answer was "
                         "put %llu times, in %llu slots, and %llu ways out by a register found no block in it to "
                         "enter",
                         (unsigned long long)st.tabled, (unsigned long long)st.doors,
                         (unsigned long long)st.door_slots, (unsigned long long)st.probes_missed);
                said += part;
            }
            if (st.turns_cut) {
                snprintf(part, sizeof part, "; %llu times such a block left with less of the slice left than a turn",
                         (unsigned long long)st.turns_cut);
                said += part;
            }
        }
        // How often the cache in front of the blocks missed (a record's first
        // time is one), and found behind it what was made: a slot taken since.
        if (st.missed) {
            snprintf(part, sizeof part, "; the cache in front of the blocks missed %llu times in %llu slots, %llu of "
                     "them where something had been made of the record before", (unsigned long long)st.missed,
                     (unsigned long long)st.cache_slots, (unsigned long long)st.found_behind);
            said += part;
        }
        // And what was interpreted, by why: for a record the emitter would
        // not take, by what would have to be built for it to.
        if (st.walks || st.walked) {
            snprintf(part, sizeof part,
                     "; the interpreter walked %llu times, %llu of them from where the pc arrived, and of the "
                     "instructions it ran",
                     (unsigned long long)st.walks, (unsigned long long)st.walks_arrived);
            said += part;
            const char* lead = " ";
            for (size_t k = 0; k < IOS32_TALLY_WALKED; ++k) {
                if (!st.walked_by[k]) continue;
                snprintf(part, sizeof part, "%s%llu were for %s (%.1f%%)", lead, (unsigned long long)st.walked_by[k],
                         walkedCause(k).c_str(), share(st.walked_by[k]));
                said += part;
                lead = ", ";
            }
        }
        if (st.host_arrivals || st.imports_answered || st.import_stops) {
            snprintf(part, sizeof part,
                     "; the loop asked the host about %llu arrivals, %llu imports were answered without leaving "
                     "the loop and %llu arrivals were the stop at an import",
                     (unsigned long long)st.host_arrivals, (unsigned long long)st.imports_answered,
                     (unsigned long long)st.import_stops);
            said += part;
        }
    } else {
        said += "; no slice was run in it";
    }
    for (size_t k = 0; k < size_t(JitSliceReason::Count); ++k) {
        if (!st.slices_elsewhere[k]) continue;
        snprintf(part, sizeof part, "; %llu slice%s interpreted because %s", (unsigned long long)st.slices_elsewhere[k],
                 st.slices_elsewhere[k] == 1 ? " was" : "s were", kSliceReasons[k]);
        said += part;
    }
    return said;
}

void Jit::resetRunStats() {
    if (!rust_) return;
    // What the interpreters have handed in, and what the one interpreter
    // of a harness's JIT has counted, with what the JIT has.
    forgetHandedIn(number_);
    if (interpreter_) interpreter_->forgetTally();
    ios32_jit_reset_run_stats(rust_);
}

}  // namespace ios32

#endif  // IOS32_JIT
