// Part of core/host/m32run.cpp: --interpreter-diff.
//
// The interpreter, held to its record. One interpreter over one guest window
// -- the Rust (rust/crates/ios32-interpreter), with the three records that are the
// host's answered by the host as a guest's are -- is given a thing to run one
// instruction at a time, and what each left goes into a digest: r0-r15, NZCV,
// d0-d31, FPSCR, GE, the exclusive monitor, where control goes next and in
// which instruction set, whether and where it faulted or stopped, the bytes it
// stored and what a memory watch was told of them. The digests are held to
// lines that were written down while there were two interpreters here: this
// mode ran the C++ interpreter, execute(), beside the Rust, compared the two
// after every instruction, and recorded what execute() answered while they
// agreed (tests/frozen/interpreter.txt, tests/vfp_oracle.txt,
// tests/neon_oracle.txt). execute() is deleted, and the mode keeps the name it
// had. A record cannot be made again here: `record` says where it can.
//
//   gen N SEED RECORD | list LINE    N instructions of real ARM and Thumb
//                                    machine code, assembled here and put
//                                    through the lowering an image is made by,
//                                    a thousand records a line against three
//                                    register files each
//   corpus IMAGE RECORD | list LINE  every distinct record of the image, a
//                                    thousand a line against eight
//   lockstep IMAGE [STEPS] RECORD | list LINE
//                                    every function of the image, or of a
//                                    Mach-O binary built into one here, from
//                                    made-up arguments through the
//                                    interpreter's own loop, eight a line
//   gen N [SEED]
//   corpus [-k K] IMAGE-or-RECORDS..
//   lockstep IMAGE [STEPS [FUNCS]]   the same runs with no record to hold them
//                                    to: how much ran, faulted and stopped, the
//                                    records that were the host's and the ones
//                                    no lowering makes by opcode, and whatever
//                                    a run shows wrong by itself
//   record HEX PC [SEED [K]]         one record, as a line of `list` gives it,
//                                    and what it answered from each register
//                                    file
//   vfp [RECORD | list G]            every scalar VFP instruction over chosen
//                                    inputs -- NaNs of each kind in each
//                                    operand, zeros, infinities, denormals --
//                                    a digest a group (tests/vfp_oracle.txt)
//   --blocks vfp [RECORD | list G]   the same cases, each record run as a block
//                                    the JIT's emitter makes of it alone
//                                    (m32run-jit): see vfpcases::Run::asBlock
//   --blocks neon [RECORD | list G]  NEON's cases likewise (below), each
//                                    record as a block of the JIT's
//   neon [RECORD | list G]           the same for every NEON instruction the
//                                    lowering takes, over lanes chosen as those
//                                    are (tests/neon_oracle.txt); see
//                                    probe_interpreter_neon.cpp
//   neon-edges [RECORD | list G | record]
//                                    the edges of the NEON forms unit 7j made
//                                    host instructions (tests/neon_edges_oracle.txt,
//                                    the Rust interpreter's own answers from
//                                    before those arms changed); `--blocks
//                                    neon-edges` runs them as blocks
//   integer [RECORD | list G | record]
//                                    the same for the integer forms a block
//                                    JIT makes by hand (tests/integer_oracle.txt,
//                                    which is the Rust interpreter's own
//                                    answers, and `record` prints it); see
//                                    probe_interpreter_integer.cpp
//   --blocks integer [RECORD | list G]
//                                    and those cases, each record as a block
//
//   mutations                        the names --mutate takes
//
// Before all of them: --seed N; --tamper WHAT, which spoils the answer once in
// a while -- reg, flag, next or memory, or told, which spoils only what the
// memory watch was told -- to show that a hold notices; --mutate KIND, which
// has the Rust side itself commit one of the mistakes built into its checked
// instantiation, each of which some hold has to fail for; --plain, which runs
// lockstep through the Rust loop as an app runs it rather than the checked
// instantiation of the same source; --instrumented, which runs lockstep
// through the loop the debug facilities have -- the C++ fetch and fusion, each
// record a step of the Rust's -- which is what a slice with a trace, a watch,
// the opcode count or the profile's window armed runs in; --watched, which
// runs lockstep with a memory watch over the whole space, as IOS32_MWATCH arms
// one over a range, so that it is in that loop and each store it makes is told
// to the watch; and --null-page, which runs any of them with a load from the
// null page the fault a device takes, as every process has it now. Without it
// the mode turns the switch off, which is what execute() ran with and the
// records were made with.
//
// On record, gen and corpus under --null-page and lockstep under --watched
// are records of their own (interpreter/null-page/..., interpreter/watched/lockstep/...),
// since each is other answers; --plain, --instrumented and --null-page hold
// lockstep's own lines through another loop or another fault. gen and corpus
// step under the watch always, and what it was told over a whole run is one
// line more, `told`.
namespace interpreter_diff {

using guestasm::Encoder;
using guestasm::mix;
using guestasm::Rng;
using guestasm::Unit;
namespace vfpasm = guestasm::vfpasm;

constexpr uint32_t kScratch = 0x50040000u, kScratchSize = 1u << 16;
// Where a record's folded pc-relative addresses usually point, for the modes
// that run records with no image under them: zero pages, the same in both.
constexpr uint32_t kLow = 0x1000u, kLowSize = 0x00FFF000u;
constexpr uint32_t kGenCode = 0x00200000u;

struct Options {
    uint64_t seed = 1;
    int tamper = 0;  // 1 reg, 2 flag, 3 next, 4 memory, 5 told
    uint32_t mutate = 0;
    const char* mutate_name = "";
    bool plain = false;
    bool instrumented = false;
    bool watched = false;
    // A load from the null page is the fault a device takes, as every process
    // has it; off, the mode reads the page as the records were made.
    bool null_page = false;
    // vfp: each case's record as a compiled block, where the JIT's emitter
    // takes it (m32run-jit), and a mistake for that emitter to commit, by
    // its number among ios32/jit.h's.
    bool blocks = false;
    uint32_t jit_mutate = 0;
};

// What --mutate takes: IOS32_MUTATE_*, in order.
const char* const kMutations[IOS32_MUTATE_COUNT] = {
    "",              "asr-carry",  "thumb-pattern", "cond-hi",    "rsc-carry",
    "ldm-db",        "thumb-lr",   "strex-width",   "umlal-high", "extend-rotate",
    "thumb-pc",      "fused-fall", "strb-wide",     "writeback",  "vadd-order",
    "vmla-order",    "vmla-fused", "vnmla-sign",    "vcmp-unordered", "vcvtr-mode",
    "vcvt-nan",      "vmov-quiet", "fldmx-word",    "vector-wrap", "fix-extend",
    "vn-add-order",  "vn-mla-fused", "vn-qadd-wrap", "vn-rshr-truncates", "vn-recpe-table",
    "vn-narrow-half", "vn-scalar-lane", "vn-load-writeback", "vn-rhadd-signed", "vn-zip-halves",
    "vn-widen-sign",  "vn-rshrn-amount",
};

// One window and what is loaded in it.
struct World {
    GuestMemory memory;
    Loader loader;
    bool open(const Image& img, bool with_low, std::string* err) {
        if (!memory.reserve(err) || !loader.load(img, memory, err)) return false;
        if (!memory.mapRange(kScratch, kScratchSize, kProtRead | kProtWrite, err)) return false;
        if (with_low && !memory.mapRange(kLow, kLowSize, kProtRead | kProtWrite, err)) return false;
        return memory.commit(err);
    }
};

// An image with nothing in it, for the modes that bring their own records: a
// header, and one byte of strings.
bool emptyImage(Image* img, std::string* err) {
    char path[512];
    const char* tmp = getenv("TMPDIR");
    snprintf(path, sizeof path, "%s/ios32-interpreter-diff-%d.i32", tmp && *tmp ? tmp : "/tmp", int(getpid()));
    ImageHeader h{};
    memcpy(h.magic, "IOS32IMG", 8);
    h.version = kImageVersion;
    h.lowering = kLoweringRevision;
    h.vm_base = 0x00F00000u;
    h.vm_size = 0x1000;
    h.pcmap_base = h.vm_base;
    const uint32_t end = sizeof h;
    h.off_seg = h.off_sect = h.off_bind = h.off_func = h.off_init = h.off_code = h.off_pcmap = end;
    h.off_export = h.off_rebase = end;
    h.off_str = end;
    h.sz_str = 1;
    FILE* f = fopen(path, "wb");
    if (!f) {
        *err = std::string("cannot write ") + path;
        return false;
    }
    const char nul = 0;
    fwrite(&h, sizeof h, 1, f);
    fwrite(&nul, 1, 1, f);
    fclose(f);
    const bool ok = img->open(path, err);
    unlink(path);
    return ok;
}

std::string hex(const void* p, size_t n) {
    static const char d[] = "0123456789abcdef";
    std::string out;
    const uint8_t* b = static_cast<const uint8_t*>(p);
    for (size_t i = 0; i < n; ++i) {
        out += d[b[i] >> 4];
        out += d[b[i] & 15];
    }
    return out;
}

std::string recText(const Record& r) {
    char b[256];
    snprintf(b, sizeof b,
             "%s cond=%x flags=%02x rd=%u rn=%u rm=%u rs=%u imm=%#x shift=%u/%u size=%u extra=%u "
             "record=%s",
             irOpName(r.op), r.cond, r.flags, r.rd, r.rn, r.rm, r.rs, r.imm, r.shift_type,
             r.shift_amt, r.size, r.extra, hex(&r, sizeof r).c_str());
    return b;
}

std::string regsText(const CpuState& c) {
    std::string out;
    char b[48];
    for (int i = 0; i < 16; ++i) {
        snprintf(b, sizeof b, "%sr%d=%x", i ? " " : "", i, c.r[i]);
        out += b;
    }
    snprintf(b, sizeof b, " nzcv=%d%d%d%d ge=%x", c.n, c.z, c.c, c.v, c.ge);
    out += b;
    if (c.excl_valid) {
        snprintf(b, sizeof b, " excl=%x/%u", c.excl_addr, c.excl_size);
        out += b;
    }
    return out;
}

// A float register to start from: half the time values an operation turns on
// -- a NaN of either kind, a zero, an infinity, a denormal, in each single or
// in the double -- and noise the rest. The values are the vfp mode's.
uint64_t floatStart(uint64_t x);

// A register file to start an instruction from: pointers into the scratch
// block, small numbers, shift counts, the two ends of the signed range and
// noise, with the flags, GE, the float registers and FPSCR made up too.
void fillStart(CpuState* c, Rng& rng) {
    *c = CpuState();
    for (int i = 0; i < 16; ++i) {
        const uint64_t x = rng.next();
        switch (x & 7) {
            case 0: case 1: case 2:
                c->r[i] = kScratch + 0x4000 + static_cast<uint32_t>((x >> 8) & 0x7FFF);
                break;
            case 3: c->r[i] = static_cast<uint32_t>(x >> 8) & 0xFF; break;
            case 4: c->r[i] = static_cast<uint32_t>(x >> 8) & 0x3F; break;
            case 5: c->r[i] = ((x >> 40) & 1 ? 0x80000000u : 0x7FFFFFFFu) + ((x >> 41) & 1); break;
            default: c->r[i] = static_cast<uint32_t>(x >> 16); break;
        }
    }
    const uint64_t f = rng.next();
    c->n = f & 1;
    c->z = (f >> 1) & 1;
    c->c = (f >> 2) & 1;
    c->v = (f >> 3) & 1;
    c->ge = (f >> 4) & 15;
    for (int i = 0; i < 32; ++i) c->d[i] = floatStart(rng.next());
    c->fn = (f >> 8) & 1;
    c->fz = (f >> 9) & 1;
    c->fc = (f >> 10) & 1;
    c->fv = (f >> 11) & 1;
    // FPSCR: one of the four rounding modes, and one time in sixteen a
    // length and a stride, under which one instruction is several.
    c->fpscr = static_cast<uint32_t>((f >> 12) & 3) << 22;
    if (((f >> 14) & 15) == 0)
        c->fpscr |= (static_cast<uint32_t>((f >> 18) & 7) << 16) | (((f >> 21) & 1) ? 3u << 20 : 0u);
}

struct Outcome {
    bool fault = false;
    uint32_t fault_addr = 0;
    bool ran = false;
    StopReason stop = StopReason::Running;
    uint32_t next = 0;
    uint8_t want = 0;
    // Whether the Rust answered it, or handed it to the host.
    bool own = true;
    // A record no lowering makes, which the Rust stops at.
    bool unmade = false;
    // Stopped at or handed over with something already changed.
    bool dirty = false;
    // Where the step stored, as it noted for itself; for a record the host
    // answered, as the watch was told.
    StoreLog stores;
    // What the memory watch was told of the Rust's stores: the watch is over
    // the whole space while it steps.
    bool told = false;
    StoreLog watched;
    // What the memory watch was told of this run's stores, whoever made them.
    const StoreLog& toldLog() const { return told ? watched : stores; }
    // What is wrong with a run by itself, with nothing to hold it to: a record
    // handed over or stopped at with something already changed, or a store the
    // step made and the watch was not told of. Empty when nothing.
    std::string wrongAlone() const {
        if (dirty)
            return own ? "stopped with the state already changed"
                       : "handed to the host with the state already changed";
        if (told && !fault && watched.stores != stores.stores) {
            char w[96];
            snprintf(w, sizeof w, "the watch was told of %u stores of %u", watched.stores, stores.stores);
            return w;
        }
        return "";
    }
};

struct HostStep {
    Interpreter* in;
    const Record* rec;
    uint32_t pc;
    Outcome* out;
};
StopReason hostStep(void* p) {
    HostStep* b = static_cast<HostStep*>(p);
    b->out->ran = b->in->stepRecord(*b->rec, b->pc, &b->out->next);
    return StopReason::Running;
}

// One record through the door a guest's record goes through,
// Interpreter::stepRecord, which is the Rust side and the host's answer to the
// three records that are the host's; its stores are written down by the watch.
void stepAsAGuests(Interpreter& in, const Record& rec, uint32_t pc, Outcome* out) {
    out->stores.stores = 0;
    setStoreLog(&out->stores);
    HostStep body{&in, &rec, pc, out};
    const StopReason r = in.runGuarded(hostStep, &body);
    setStoreLog(nullptr);
    out->fault = r == StopReason::MemoryFault;
    out->fault_addr = out->fault ? in.faultAddr() : 0;
    out->stop = out->fault ? StopReason::MemoryFault : in.lastStop();
    out->want = in.takeWantMode();
}

// One record through the Rust side. It answers every record but three -- SVC,
// BKPT and UDF, which are the host's, and go through the door a guest's go
// through, where the host answers them -- and a record no lowering makes,
// which it stops at as it stops at an unsupported one and which no record was
// made of. A record left alone has to have been left alone: anything changed
// before it was handed over or stopped at is wrong by itself.
//
// The memory watch is over the whole space while it steps, so each store it
// makes is told to the watch as it would be under IOS32_MWATCH, and what the
// watch was told is kept beside what the step noted for itself.
void step(Interpreter& in, const Record& rec, uint32_t pc, Outcome* out, Ios32InterpreterCheck* check) {
    check->stores = 0;
    const CpuState before = in.cpu();
    out->watched.stores = 0;
    // The records of --null-page were made with execute()'s switch, under
    // which a load from the null page faulted for the ten loads of one or two
    // registers alone and every other form read the page. A process asks it
    // of every load now (setNullPageFaults); the ten are held to the record
    // as they were, and every other record is stepped with the switch off, as
    // the record has it reading. That every form asks is the crate's test's
    // to hold, and m32run --nullfield's.
    const bool asked = detail::g_null_page_faults;
    const bool ten = rec.op == OP_LDR || rec.op == OP_LDRB || rec.op == OP_LDRH ||
                     rec.op == OP_LDRSB || rec.op == OP_LDRSH || rec.op == OP_LDRD;
    if (asked && !ten) setNullPageFaults(false);
    setStoreLog(&out->watched);
    const uint32_t r = in.stepRecordRust(rec, pc, &out->next);
    setStoreLog(nullptr);
    if (asked && !ten) setNullPageFaults(true);
    // Nothing but r15, which a record that did not run leaves as it read it.
    auto changed = [&] {
        CpuState after = in.cpu();
        after.r[15] = before.r[15];
        return memcmp(&after, &before, sizeof after) != 0 || check->stores != 0 || out->watched.stores != 0;
    };
    if (r == IOS32_STEP_HOST) {
        out->dirty = changed();
        in.cpu() = before;
        stepAsAGuests(in, rec, pc, out);
        out->own = false;
        return;
    }
    out->own = true;
    out->told = true;
    const bool stopped = r == IOS32_STEP_STOP || r == IOS32_STEP_UNMADE;
    out->unmade = r == IOS32_STEP_UNMADE;
    out->fault = r == IOS32_STEP_FAULT || r == IOS32_STEP_NULL_FAULT;
    out->ran = !stopped;
    out->fault_addr = out->fault ? in.faultAddr() : 0;
    out->stop = out->fault ? StopReason::MemoryFault : stopped ? in.lastStop() : StopReason::Running;
    if (stopped) out->dirty = changed();
    out->want = in.takeWantMode();
    out->stores.stores = check->stores;
    for (uint32_t k = 0; k < std::min<uint32_t>(check->stores, StoreLog::kStores); ++k)
        out->stores.store[k] = {check->store[k].addr, check->store[k].size, 0};
}

// The answer, spoiled: see --tamper. `told` is what the memory watch was told
// of the run, where that was written down: one value of it is spoiled, which
// changes nothing a guest sees and only what a watch would have printed.
void tamper(const Options& opt, Rng& rng, Interpreter& ib, Outcome* ob, World& B, uint32_t one_in,
            StoreLog* told = nullptr) {
    if (!opt.tamper) return;
    if (opt.tamper == 5) {
        // One store in three of those there are: most runs make none.
        if (told && told->stores && rng.one_in(3)) told->store[0].value ^= 0x100;
        return;
    }
    if (!rng.one_in(one_in)) return;
    switch (opt.tamper) {
        case 1: ib.cpu().r[rng.below(13)] ^= 1u << rng.below(32); break;
        case 2: ib.cpu().c = !ib.cpu().c; break;
        case 3:
            if (ob) ob->next ^= 4;
            else ib.cpu().pc() ^= 4;
            break;
        default: B.memory.host(kScratch)[0x4000 + rng.below(0x8000)] ^= 0x10; break;
    }
}

// A load or store of whole registers that faults partway -- its first byte
// mapped and a later one not -- is the one instruction whose leavings the C++
// interpreter did not decide: it moved the run with one memcpy, and what the C
// library's memcpy had copied when it faulted was its own affair, differently
// from one size and alignment to the next (some of a register, the middle one
// of three). The Rust reads the whole run before it writes a register, and
// stores a register at a time. So no record was made of what such a transfer
// was moving -- the registers of a load, the bytes of a store -- and none is
// held: gen and corpus refuse a run that meets one, which the recorded runs do
// not, and lockstep settles it (settlePartway). Everything else of it is on
// record as ever: that it faulted, where, and every other register.
bool partwayTransfer(const Record* rec, bool fault, uint32_t fault_addr, Interpreter& in) {
    if (!rec || !fault || (rec->op != OP_VN_LD1 && rec->op != OP_VN_ST1)) return false;
    const uint32_t base = in.cpu().r[rec->rn & 31], span = rec->shift_amt * 8u;
    return !(fault_addr <= base || fault_addr - base >= span || rec->imm + rec->shift_amt > 32);
}

// Where what a run left goes into lockstep's digests: what the transfer was
// moving is put to nought -- the registers of a load, the bytes of a store
// that were mapped -- as it was when the record was made, so that the record
// was of what the C++ did decide and a hold is of the same. The function it
// was in has ended, at the fault, and nothing reads them again but the
// digests.
bool settlePartway(const Record* rec, bool fault, uint32_t fault_addr, Interpreter& in, World& w) {
    if (!partwayTransfer(rec, fault, fault_addr, in)) return false;
    const uint32_t base = in.cpu().r[rec->rn & 31];
    if (rec->op == OP_VN_LD1) {
        memset(&in.cpu().d[rec->imm], 0, rec->shift_amt * 8u);
    } else {
        const uint32_t mapped = fault_addr - base;
        if (w.memory.readable(base, mapped)) memset(w.memory.host(base), 0, mapped);
    }
    return true;
}

struct Totals {
    // `left` are the host's records, and `differences` what runs showed wrong
    // by themselves.
    uint64_t runs = 0, own = 0, left = 0, unmade = 0, faults = 0, stops = 0, differences = 0;
    // Transfers of whole registers that faulted partway: see settlePartway.
    uint64_t partway = 0;
    std::map<std::string, uint64_t> left_ops, unmade_ops;
    std::vector<std::string> said;
    void differ(const std::string& line) {
        if (++differences <= 8) said.push_back(line);
    }
};

// The world a mode runs in, and its interpreter.
struct Engine {
    Image empty;
    const Image* img = nullptr;
    World w;
    std::unique_ptr<Interpreter> in;
    Ios32InterpreterCheck check{};
    bool open(const Image* image, const Options& opt, std::string* err) {
        static_assert(StoreLog::kStores == IOS32_INTERPRETER_CHECK_STORES, "one log is copied into the other");
        if (!image) {
            if (!emptyImage(&empty, err)) return false;
            image = &empty;
        }
        img = image;
        if (!w.open(*image, image == &empty, err)) return false;
        installFaultHandler(w.memory);
        in.reset(new Interpreter(*image, w.memory, w.loader));
        in->setUseRecompiler(false);
        in->setRecompilerInner(false);
        // When asked, lockstep through the loop the debug facilities have,
        // with each record a step of the Rust's: the opcode count is the
        // facility, which is its own and changes nothing a guest sees.
        if (opt.instrumented) in->setOpCounts(true);
        check.mutate = opt.mutate;
        in->setCheck(opt.plain ? nullptr : &check);
        // After the window is made: a window's reset puts the switch back on,
        // as every guest has it, and the records were made with it off but
        // where --null-page asks.
        setNullPageFaults(opt.null_page);
        // The scratch block starts as noise.
        Rng rng(mix(opt.seed, 0x5C7A7C4));
        uint8_t* a = w.memory.host(kScratch);
        for (uint32_t i = 0; i < kScratchSize; i += 8) {
            const uint64_t x = rng.next();
            memcpy(a + i, &x, 8);
        }
        return true;
    }
};

// What the exclusive stores need to have a chance of going through: a
// reservation on the address the record names, of some width, holding what is
// there.
void primeExclusive(const Record& rec, CpuState* c, Rng& rng, World& w) {
    const bool store = rec.op == OP_STREX || rec.op == OP_STREXB || rec.op == OP_STREXH ||
                       rec.op == OP_STREXD;
    if (!store || rng.one_in(4)) return;
    const uint32_t addr = c->r[rec.rn & 31] + rec.imm;
    c->excl_valid = true;
    c->excl_addr = rng.one_in(8) ? addr + 4 : addr;
    static const uint8_t kSizes[] = {1, 2, 4, 8};
    const uint8_t right = rec.op == OP_STREX ? 4 : rec.op == OP_STREXH ? 2 : rec.op == OP_STREXB ? 1 : 8;
    c->excl_size = rng.one_in(4) ? kSizes[rng.below(4)] : right;
    uint64_t held = rng.next();
    if (w.memory.readable(addr, 8) && !rng.one_in(4)) memcpy(&held, w.memory.host(addr), 8);
    const uint64_t mask = right == 8 ? ~0ull : (1ull << (8 * right)) - 1;
    c->excl_val = static_cast<uint32_t>(held & mask);
    c->excl_val_hi = static_cast<uint32_t>((held & mask) >> 32);
}

// ---- on record ---------------------------------------------------------------
//
// gen, corpus and lockstep each hold a run to its record (core/host/frozen.h,
// tests/frozen/interpreter.txt): a line a chunk of what was run, with how many
// runs, a digest of what was asked -- each record, its pc and the register
// file it started from -- and a digest of what was answered.
//
// The record is execute()'s answers, written down while this mode ran the C++
// interpreter beside the Rust and found no difference between them; a
// difference was no record. Here the Rust runs alone, with the host's answers
// to the three records that are the host's, and is held to those lines.
struct Frozen {
    frozen::Chunk chunk;
    // What no record was made of: a transfer of whole registers that faulted
    // partway, whose leavings the C++ did not decide, and a record no lowering
    // makes, which the Rust stops at and execute() ran.
    uint64_t partway = 0, unmade = 0;
    // What the memory watch was told over the whole of a mode's runs, a line
    // of its own (`told`): see toldDigest. `list_told` prints each run that
    // told of anything.
    uint64_t told = frozen::kSeed, told_runs = 0;
    bool list_told = false;
};

// Which lines a mode's runs are: `interpreter/MODE/`, with what the runs were made
// under in front of the mode where that is other answers and so a record of
// its own: the null-page switch for gen and corpus, the watch for lockstep,
// whose digests have what the watch was told in them.
//
// lockstep under the null-page switch has no lines of its own. The staged
// image's first page is not mapped, so a load from it faults at the same
// address whether the Rust says so before it reads or the handler does after:
// made with the switch on, execute()'s lines were the image's own, byte for
// byte, and `--null-page` in front of a hold of them holds the fault the Rust
// makes, and its landing in each loop, to the same lines.
std::string family(const Options& opt, const char* mode) {
    const bool lockstep = !strcmp(mode, "lockstep");
    return std::string("interpreter/") + (opt.null_page && !lockstep ? "null-page/" : "") +
           (opt.watched && lockstep ? "watched/" : "") + mode + "/";
}

// What a memory watch was told of one run's stores, into a number: how many
// there were, and of the ones a log keeps the address, the width and the
// value each, in the order they were told -- what IOS32_MWATCH prints a line
// of each of.
uint64_t toldDigest(uint64_t h, const StoreLog& log) {
    h = frozen::fnvOf(h, log.stores);
    const uint32_t n = std::min<uint32_t>(log.stores, StoreLog::kStores);
    for (uint32_t k = 0; k < n; ++k)
        h = frozen::fnvOf(frozen::fnvOf(frozen::fnvOf(h, log.store[k].addr), log.store[k].size), log.store[k].value);
    return h;
}

// A register file as a number: r0-r15, the flags of both kinds, d0-d31,
// FPSCR, GE and the exclusive monitor where it holds a reservation.
uint64_t cpuDigest(uint64_t h, const CpuState& c) {
    h = frozen::fnv(h, c.r, 16 * sizeof c.r[0]);
    const uint8_t flags[8] = {c.n, c.z, c.c, c.v, c.fn, c.fz, c.fc, c.fv};
    h = frozen::fnv(h, flags, sizeof flags);
    h = frozen::fnv(h, c.d, sizeof c.d);
    h = frozen::fnvOf(frozen::fnvOf(h, c.fpscr), c.ge);
    h = frozen::fnvOf(h, uint8_t(c.excl_valid));
    if (c.excl_valid) {
        h = frozen::fnvOf(frozen::fnvOf(frozen::fnvOf(h, c.excl_addr), c.excl_val), uint8_t(c.excl_size));
        if (c.excl_size == 8) h = frozen::fnvOf(h, c.excl_val_hi);
    }
    return h;
}

// What one record left, as a number: what two engines were compared by. A
// fault is its address, and otherwise whether it ran, why it stopped, where
// control goes and in which set; then the registers, and the bytes wherever
// it stored. The watch that noted the C++'s stores did not reach the space's
// last byte, so a store there, which faults, is no part of it.
uint64_t outcomeDigest(const Outcome& o, Interpreter& in, World& w) {
    uint64_t h = frozen::fnvOf(frozen::kSeed, uint8_t(o.fault));
    if (o.fault) {
        h = frozen::fnvOf(h, o.fault_addr);
    } else {
        h = frozen::fnvOf(frozen::fnvOf(h, uint8_t(o.ran)), uint32_t(o.stop));
        if (o.ran) h = frozen::fnvOf(frozen::fnvOf(h, o.next), o.want);
    }
    h = cpuDigest(h, in.cpu());
    const uint32_t n = std::min<uint32_t>(o.stores.stores, StoreLog::kStores);
    for (uint32_t k = 0; k < n; ++k) {
        const uint32_t at = o.stores.store[k].addr, len = std::min<uint32_t>(o.stores.store[k].size, 4096);
        if (at == 0xFFFFFFFFu) continue;
        h = frozen::fnvOf(frozen::fnvOf(h, at), len);
        if (w.memory.readable(at, len)) h = frozen::fnv(h, w.memory.host(at), len);
    }
    return h;
}

// One run of one record, into the line being made.
void onRecord(Frozen* f, const Record& rec, uint32_t pc, int file, const CpuState& start, const Outcome& o,
              Interpreter& in, World& w) {
    frozen::Chunk& c = f->chunk;
    // What was asked is the generator's alone: the value an exclusive store is
    // primed with is read from the window, which is what earlier runs left,
    // and is no part of it. A run that went wrong then moves the answers after
    // it and no input.
    CpuState asked = start;
    asked.excl_val = asked.excl_val_hi = 0;
    c.input = cpuDigest(frozen::fnvOf(frozen::fnv(c.input, &rec, sizeof rec), pc), asked);
    const uint64_t h = outcomeDigest(o, in, w);
    c.answer = frozen::fnvOf(c.answer, h);
    ++c.count;
    if (c.listed())
        printf("%s pc %#x file %d: %s | from %s | answered %016llx\n", c.name.c_str(), pc, file,
               recText(rec).c_str(), regsText(start).c_str(), (unsigned long long)h);
    // And what the watch was told of its stores, where it did not fault: a
    // transfer that faults partway has told of what it had moved, which the
    // C++ did not decide, and no record has a fault's.
    if (o.fault) return;
    const StoreLog& told = o.toldLog();
    f->told = toldDigest(f->told, told);
    ++f->told_runs;
    if (f->list_told && told.stores) {
        printf("%s pc %#x file %d: %s | told of %u:", c.name.c_str(), pc, file, recText(rec).c_str(), told.stores);
        for (uint32_t k = 0; k < std::min<uint32_t>(told.stores, StoreLog::kStores); ++k)
            printf(" %08x <- %llx (%u bytes)", told.store[k].addr, (unsigned long long)told.store[k].value,
                   told.store[k].size);
        printf("\n");
    }
}

// One record against `k` register files made from the seed and the record,
// each run counted and, with `f`, put into the line being held. Answers
// whether any run showed something wrong by itself, having said the first.
bool oneRecord(Engine& e, const Record& rec, uint32_t pc, int k, const Options& opt, Totals* t, const char* mode,
               const std::string& where, Frozen* f = nullptr, bool say = false) {
    bool wrong = false;
    for (int j = 0; j < k; ++j) {
        uint64_t h = mix(opt.seed, j);
        uint64_t words[2];
        memcpy(words, &rec, 16);
        h = mix(mix(h, words[0]), words[1]);
        Rng rng(h);
        CpuState start;
        fillStart(&start, rng);
        primeExclusive(rec, &start, rng, e.w);
        e.in->cpu() = start;
        Outcome o;
        step(*e.in, rec, pc, &o, &e.check);
        tamper(opt, rng, *e.in, &o, e.w, 97, o.told ? &o.watched : &o.stores);
        ++t->runs;
        if (o.unmade) {
            ++t->unmade;
            ++t->unmade_ops[irOpName(rec.op)];
        } else if (o.own) {
            ++t->own;
        } else {
            ++t->left;
            ++t->left_ops[irOpName(rec.op)];
        }
        if (o.fault) ++t->faults;
        else if (!o.ran) ++t->stops;
        if (f) {
            f->unmade += o.unmade;
            if (partwayTransfer(&rec, o.fault, o.fault_addr, *e.in)) ++f->partway;
        }
        const std::string alone = o.wrongAlone();
        if (!alone.empty()) {
            char line[1536];
            snprintf(line, sizeof line,
                     "WRONG %s%s pc %#x file %d: %s | %s | from %s | again: --interpreter-diff%s%s --seed %llu "
                     "record %s %#x",
                     mode, where.c_str(), pc, j, recText(rec).c_str(), alone.c_str(), regsText(start).c_str(),
                     opt.mutate ? " --mutate " : "", opt.mutate_name, (unsigned long long)opt.seed,
                     hex(&rec, sizeof rec).c_str(), pc);
            t->differ(line);
            wrong = true;
        }
        if (f) onRecord(f, rec, pc, j, start, o, *e.in, e.w);
        if (say) {
            // What it answered, in words: `record`.
            std::string how = o.fault ? "faulted at " : !o.ran ? "stopped: " : "ran, next ";
            char b[96];
            if (o.fault) snprintf(b, sizeof b, "%#x", o.fault_addr);
            else if (!o.ran) snprintf(b, sizeof b, "%s", stopReasonName(o.stop));
            else snprintf(b, sizeof b, "%#x mode %u", o.next, o.want);
            printf("file %d: %s%s%s | from %s | left %s | answered %016llx\n", j, how.c_str(), b,
                   o.own ? "" : " (the host's)", regsText(start).c_str(), regsText(e.in->cpu()).c_str(),
                   (unsigned long long)outcomeDigest(o, *e.in, e.w));
        }
    }
    return wrong;
}

// What a run with no record to hold it to has to say: how much ran and how it
// ended, whose the records were, and what was wrong by itself.
void sayTotals(const char* mode, const Totals& t, double seconds, const std::string& extra) {
    for (const std::string& s : t.said) printf("%s\n", s.c_str());
    char split[128] = "through the interpreter's loop";
    if (t.own || t.left || t.unmade)
        snprintf(split, sizeof split, "%llu by the Rust, %llu the host's, %llu no lowering makes",
                 (unsigned long long)t.own, (unsigned long long)t.left, (unsigned long long)t.unmade);
    char partway[96] = "";
    if (t.partway)
        snprintf(partway, sizeof partway, " (%llu of them a vector transfer partway)", (unsigned long long)t.partway);
    printf("interpreter-diff %s: %s%llu runs (%s), %llu faulted%s, %llu stopped; %llu wrong by themselves; %.2f s\n",
           mode, extra.c_str(), (unsigned long long)t.runs, split, (unsigned long long)t.faults, partway,
           (unsigned long long)t.stops, (unsigned long long)t.differences, seconds);
    for (const auto& [what, by] : {std::make_pair("the host's", &t.left_ops),
                                   std::make_pair("no lowering makes", &t.unmade_ops)}) {
        if (by->empty()) continue;
        std::vector<std::pair<uint64_t, std::string>> ops;
        for (const auto& [name, n] : *by) ops.push_back({n, name});
        std::sort(ops.rbegin(), ops.rend());
        printf("  %s:", what);
        for (size_t i = 0; i < ops.size() && i < 14; ++i)
            printf(" %s %llu", ops[i].second.c_str(), (unsigned long long)ops[i].first);
        printf("%s\n", ops.size() > 14 ? " ..." : "");
    }
}

double seconds() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

// ---- lockstep ----------------------------------------------------------------

// What `record` after a mode's arguments is told: a record is execute()'s
// answers, and there is no execute() to ask.
int noRecord(const char* mode) {
    fprintf(stderr,
            "interpreter-diff %s: a record is what the C++ interpreter, execute(), answered, and execute() is deleted: "
            "the record is held (give its path) and a line of it listed (list NAME), and can be made again only "
            "at the last commit that had execute() -- the parent of the commit that deleted "
            "core/src/interp/execute.cpp (git log --diff-filter=D -- core/src/interp/execute.cpp)\n",
            mode);
    return 2;
}

// The end of a mode that was holding a record, or listing a line of one.
int frozenEnd(const char* mode, const Totals& t, Frozen& f, const frozen::Ask& ask, const std::string& prefix,
              const std::string& extra, double seconds) {
    f.chunk.end();
    if (ask.list) {
        if (f.chunk.found()) return 0;
        fprintf(stderr, "interpreter-diff: no line %s\n", ask.list);
        return 2;
    }
    if (t.differences || f.partway || f.unmade) {
        for (const std::string& s : t.said) fprintf(stderr, "%s\n", s.c_str());
        fprintf(stderr,
                "interpreter-diff %s: this is not a run a record holds: %llu runs wrong by themselves, %llu transfers "
                "that faulted partway, whose leavings no record has, %llu records no lowering makes\n",
                mode, (unsigned long long)t.differences, (unsigned long long)f.partway,
                (unsigned long long)f.unmade);
        return 1;
    }
    printf("interpreter-diff %s: %s%llu runs by the Rust and the host, %llu of them the host's, %llu faulted, %llu "
           "stopped; %.2f s\n",
           mode, extra.c_str(), (unsigned long long)t.runs, (unsigned long long)t.left,
           (unsigned long long)t.faults, (unsigned long long)t.stops, seconds);
    return frozen::finish(ask, prefix, f.chunk.lines);
}

// The scratch block as a mode left it, a line of its own, and then a line
// for what the memory watch was told over all of the mode's runs that did not
// fault.
void scratchLine(Frozen* f, const std::string& prefix, World& w) {
    f->chunk.begin(prefix + "scratch", false);
    f->chunk.answer = frozen::fnv(f->chunk.answer, w.memory.host(kScratch), kScratchSize);
    f->chunk.count = 1;
    f->chunk.begin(prefix + "told", false);
    f->chunk.answer = f->told;
    f->chunk.count = f->told_runs;
}

// What lockstep is given, opened: an .i32 image, or a Mach-O binary, which is
// built into an image here as `m32run --build-image` builds one and is what
// the lines are named by -- a binary small enough to keep in the repository
// (tests/frozen/interpreter/) is then an input that a change of the image's format
// does not take away.
bool openLockstepImage(const char* path, Image* img, std::string* err) {
    char magic[8] = {};
    FILE* f = fopen(path, "rb");
    if (!f) {
        *err = "cannot open";
        return false;
    }
    const size_t got = fread(magic, 1, 8, f);
    if (got == 8 && !memcmp(magic, "IOS32IMG", 8)) {
        fclose(f);
        return img->open(path, err);
    }
    fseek(f, 0, SEEK_END);
    const long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    std::vector<uint8_t> macho(n > 0 ? size_t(n) : 0);
    const bool read = macho.empty() || fread(macho.data(), 1, macho.size(), f) == macho.size();
    fclose(f);
    if (!read) {
        *err = "short read";
        return false;
    }
    char built[512];
    const char* tmp = getenv("TMPDIR");
    snprintf(built, sizeof built, "%s/ios32-interpreter-diff-%d-built.i32", tmp && *tmp ? tmp : "/tmp", int(getpid()));
    const Ios32ImageBuild* made = ios32_image_build(macho.data(), macho.size(), built, nullptr, nullptr);
    if (made->status != 0) err->assign(reinterpret_cast<const char*>(made->error.ptr), made->error.len);
    const bool ok = made->status == 0 && img->open(built, err);
    ios32_image_build_free(made);
    unlink(built);
    return ok;
}

// The lines of a lockstep: its family, the SHA-256 of what it was given and
// how many steps a function -- `interpreter/lockstep/SHA-256/2000/` -- but for a
// run from another seed or of another length than the staged image's record
// has, whose family says both so that each such run has a prefix no other
// has from its start: `interpreter/lockstep-3000000-5/SHA-256/`.
std::string lockstepPrefix(const Options& opt, const char* path, uint64_t max_steps) {
    std::string fam = family(opt, "lockstep");
    if (opt.seed == 1 && max_steps == 2000) return fam + frozen::sha256(path) + "/" + std::to_string(max_steps) + "/";
    fam.pop_back();
    return fam + "-" + std::to_string(max_steps) + "-" + std::to_string(opt.seed) + "/" + frozen::sha256(path) + "/";
}

// lockstep: every function of the image through the interpreter's own loop --
// the Rust loop, or with --instrumented or --watched the loop the debug
// facilities have -- from the arguments and in the runs lockstep itself
// makes, eight functions a line: a digest of the register files they started
// from, and a digest of how each run of instructions ended, the registers
// after it and how many instructions had run, with the scratch block at each
// function's end; and at the end a line for every writable region. The record
// was made through the C++ interpreter's loop. A transfer of whole registers
// that faults partway, which gen and corpus hold no record of, is settled
// here (settlePartway): a function run for long enough meets one.
//
// A run is one instruction half the time and a short run of them the other
// half: a run of one never falls from a record into the next, and the
// straight line is most of what a loop does.
int lockstep(const char* path, uint64_t max_steps, uint32_t max_funcs, const Options& opt, const frozen::Ask& ask) {
    std::string err;
    Image img;
    if (!openLockstepImage(path, &img, &err)) {
        fprintf(stderr, "interpreter-diff: %s: %s\n", path, err.c_str());
        return 2;
    }
    Engine e;
    if (!e.open(&img, opt, &err)) {
        fprintf(stderr, "interpreter-diff: %s\n", err.c_str());
        return 2;
    }
    Interpreter& in = *e.in;
    World& w = e.w;
    const std::string prefix = lockstepPrefix(opt, path, max_steps);
    Frozen fz;
    fz.chunk.list = ask.list;
    std::vector<uint8_t> scratch0(kScratchSize);
    memcpy(scratch0.data(), w.memory.host(kScratch), kScratchSize);
    Totals t;
    uint64_t watch_told = 0, returned = 0, limited = 0, traps = 0;
    const uint32_t nf = std::min(img.functionCount(), max_funcs);
    const double t0 = seconds();
    for (uint32_t f = 0; f < nf; ++f) {
        if (f % 8 == 0) {
            char name[16];
            snprintf(name, sizeof name, "%04u", f / 8);
            fz.chunk.begin(prefix + name, true);
        }
        const uint32_t fn = img.functionStarts()[f];
        memcpy(w.memory.host(kScratch), scratch0.data(), kScratchSize);
        Rng rng(mix(opt.seed, fn));
        CpuState start;
        fillStart(&start, rng);
        for (int i = 0; i < 4; ++i)
            if (!rng.one_in(3)) start.r[i] = kScratch + 0x1000 * (i + 1) + (rng.below(64) & ~3u);
        start.r[13] = kScratch + kScratchSize - 4096;
        start.r[14] = kReturnSentinel;
        start.r[15] = fn & ~1u;
        in.cpu() = start;
        fz.chunk.input = cpuDigest(frozen::fnvOf(fz.chunk.input, fn), start);
        uint64_t h = frozen::kSeed;
        const char* how = "at the step limit";
        bool ended = false;
        for (uint64_t s = 0; s < max_steps && !ended; ++s) {
            const uint64_t n = rng.one_in(2) ? 1 : 2 + rng.below(7);
            e.check.stores = 0;
            const uint64_t ran_before = in.steps();
            StoreLog told;
            if (opt.watched) setStoreLog(&told);
            const StopReason r = in.run(n);
            if (opt.watched) setStoreLog(nullptr);
            t.runs += in.steps() - ran_before;
            tamper(opt, rng, in, nullptr, w, 997, opt.watched ? &told : nullptr);
            h = frozen::fnvOf(h, uint32_t(r));
            // Under the watch, what it was told of this run's stores, where
            // the run did not fault (see onRecord).
            if (opt.watched && r != StopReason::MemoryFault) {
                h = toldDigest(h, told);
                watch_told += told.stores;
            }
            if (r == StopReason::MemoryFault) {
                h = frozen::fnvOf(h, in.faultAddr());
                if (settlePartway(in.recordAt(in.stopPc()), true, in.faultAddr(), in, w)) ++t.partway;
            }
            if (r != StopReason::StepLimit) h = frozen::fnvOf(h, in.stopPc());
            h = frozen::fnvOf(cpuDigest(h, in.cpu()), in.steps());
            switch (r) {
                case StopReason::StepLimit:
                    break;
                case StopReason::ImportTrap:
                    // No bridge here: every import answers nought and returns.
                    ++traps;
                    in.cpu().r[0] = 0;
                    in.cpu().pc() = in.cpu().lr() & ~1u;
                    break;
                case StopReason::Returned: how = "returned"; ++returned; ended = true; break;
                case StopReason::MemoryFault: how = "faulted"; ++t.faults; ended = true; break;
                default: how = "stopped otherwise"; ++t.stops; ended = true; break;
            }
        }
        if (!ended) ++limited;
        h = frozen::fnv(h, w.memory.host(kScratch), kScratchSize);
        fz.chunk.answer = frozen::fnvOf(fz.chunk.answer, h);
        ++fz.chunk.count;
        if (fz.chunk.listed())
            printf("%s function %u at %#x: %s, from %s | answered %016llx\n", fz.chunk.name.c_str(), f, fn, how,
                   regsText(start).c_str(), (unsigned long long)h);
    }
    // And every writable region, whole, at the end.
    fz.chunk.begin(prefix + "end", false);
    for (const auto& r : w.memory.regions()) {
        if (!(r.prot & kProtWrite)) continue;
        fz.chunk.answer = frozen::fnv(frozen::fnvOf(frozen::fnvOf(fz.chunk.answer, r.addr), r.size),
                                      w.memory.host(r.addr), r.size);
        ++fz.chunk.count;
    }
    char watch[192] = "";
    if (opt.watched)
        snprintf(watch, sizeof watch, "%llu stores told to the memory watch, ", (unsigned long long)watch_told);
    if (t.partway)
        snprintf(watch + strlen(watch), sizeof watch - strlen(watch),
                 "%llu vector transfers that faulted partway with what they were moving put to nought, ",
                 (unsigned long long)t.partway);
    char extra[512];
    snprintf(extra, sizeof extra,
             "%u functions through %s (%llu returned, %llu faulted, %llu at the step limit, %llu stopped "
             "otherwise), %llu import returns, %s",
             nf,
             opt.watched ? "the loop the debug facilities have, under a memory watch"
             : opt.instrumented ? "the loop the debug facilities have"
             : opt.plain ? "the Rust loop as an app runs it" : "the Rust loop",
             (unsigned long long)returned, (unsigned long long)t.faults, (unsigned long long)limited,
             (unsigned long long)t.stops, (unsigned long long)traps, watch);
    if (ask.given) return frozenEnd("lockstep", t, fz, ask, prefix, extra, seconds() - t0);
    // Which record a step was is not something the loop says.
    sayTotals("lockstep", t, seconds() - t0, extra);
    return 0;
}

// ---- corpus ------------------------------------------------------------------

// The distinct records of a file: an .i32 image's code, or bare records one
// after another (what tools/compat/interpreter_corpus.py writes). The marker the
// linear sweep leaves in `cond` is not part of the record.
bool addRecords(const char* path, std::unordered_set<std::string>* seen, std::vector<Record>* out,
                uint64_t* total, std::string* err) {
    FILE* f = fopen(path, "rb");
    if (!f) {
        *err = std::string("cannot open ") + path;
        return false;
    }
    char magic[8] = {};
    const size_t got = fread(magic, 1, 8, f);
    fclose(f);
    auto add = [&](const Record* code, size_t n) {
        for (size_t i = 0; i < n; ++i) {
            Record rec = code[i];
            rec.cond &= kCondMask;
            ++*total;
            if (seen->insert(std::string(reinterpret_cast<const char*>(&rec), sizeof rec)).second)
                out->push_back(rec);
        }
    };
    if (got == 8 && !memcmp(magic, "IOS32IMG", 8)) {
        Image img;
        if (!img.open(path, err)) return false;
        add(img.code(), img.header().n_code);
        return true;
    }
    f = fopen(path, "rb");
    std::vector<Record> buf(65536);
    size_t n;
    while ((n = fread(buf.data(), sizeof(Record), buf.size(), f)) > 0) add(buf.data(), n);
    fclose(f);
    return true;
}

// Whether `path` is a record to hold to and not an image or a file of
// records: every record begins with a line for its reader.
bool isRecordFile(const char* path) {
    FILE* f = fopen(path, "rb");
    if (!f) return false;
    const int first = fgetc(f);
    fclose(f);
    return first == '#';
}

int corpus(int argc, char** argv, const Options& opt) {
    // `IMAGE list LINE`, `IMAGE RECORD`: one image, held to its record.
    frozen::Ask ask;
    if ((argc == 2 && (!strcmp(argv[1], "record") || isRecordFile(argv[1]))) ||
        (argc == 3 && !strcmp(argv[1], "list"))) {
        ask = frozen::ask(argc - 1, argv + 1);
        argc = 1;
    }
    if (ask.record) return noRecord("corpus");
    Frozen fz;
    Frozen* f = ask.given ? &fz : nullptr;
    fz.chunk.list = ask.list;
    const std::string prefix = ask.given ? family(opt, "corpus") + frozen::sha256(argv[0]) + "/" : "";
    fz.list_told = ask.list && prefix + "told" == ask.list;
    int k = 8;
    std::unordered_set<std::string> seen;
    std::vector<Record> records;
    uint64_t total = 0, files = 0;
    std::string err;
    for (int i = 0; i < argc; ++i) {
        if (!strcmp(argv[i], "-k") && i + 1 < argc) {
            k = atoi(argv[++i]);
            continue;
        }
        std::vector<std::string> paths;
        DIR* d = opendir(argv[i]);
        if (d) {
            while (dirent* e = readdir(d)) {
                const std::string name = e->d_name;
                if (name.size() > 4 && (name.rfind(".i32") == name.size() - 4 ||
                                        name.rfind(".rec") == name.size() - 4))
                    paths.push_back(std::string(argv[i]) + "/" + name);
            }
            closedir(d);
            std::sort(paths.begin(), paths.end());
        } else {
            paths.push_back(argv[i]);
        }
        for (const std::string& path : paths) {
            if (!addRecords(path.c_str(), &seen, &records, &total, &err)) {
                fprintf(stderr, "interpreter-diff: %s\n", err.c_str());
                return 2;
            }
            ++files;
        }
    }
    Engine p;
    if (!p.open(nullptr, opt, &err)) {
        fprintf(stderr, "interpreter-diff: %s\n", err.c_str());
        return 2;
    }
    Totals t;
    const double t0 = seconds();
    for (size_t i = 0; i < records.size() && t.differences < 8; ++i) {
        // A thousand distinct records a line.
        if (f && i % 1000 == 0) {
            char name[16];
            snprintf(name, sizeof name, "%04zu", i / 1000);
            f->chunk.begin(prefix + name, true);
        }
        // Where a record of its instruction set could be: even, and for ARM a
        // multiple of four.
        const uint32_t pc = kGenCode + ((records[i].flags & IF_THUMB) ? 0x9bde : 0x9bdc);
        oneRecord(p, records[i], pc, k, opt, &t, "corpus", "", f);
    }
    char extra[160];
    snprintf(extra, sizeof extra, "%llu files, %llu records, %zu distinct, %d register files each; ",
             (unsigned long long)files, (unsigned long long)total, records.size(), k);
    if (f) {
        scratchLine(f, prefix, p.w);
        return frozenEnd("corpus", t, fz, ask, prefix, extra, seconds() - t0);
    }
    sayTotals("corpus", t, seconds() - t0, extra);
    return t.differences ? 1 : 0;
}

// ---- gen ---------------------------------------------------------------------
//
// The encoder is guest_encoder.cpp's: --lower-diff draws from it too.

int gen(uint64_t n, const Options& opt, const frozen::Ask& ask = frozen::Ask()) {
    if (ask.record) return noRecord("gen");
    Frozen fz;
    Frozen* f = ask.given ? &fz : nullptr;
    fz.chunk.list = ask.list;
    const std::string prefix = family(opt, "gen") + std::to_string(opt.seed) + "/";
    fz.list_told = ask.list && prefix + "told" == ask.list;
    std::string err;
    Engine p;
    if (!p.open(nullptr, opt, &err)) {
        fprintf(stderr, "interpreter-diff: %s\n", err.c_str());
        return 2;
    }
    Totals t;
    Rng rng(mix(opt.seed, 0x6E6));
    Encoder enc(rng);
    std::map<std::string, uint64_t> ops;
    uint64_t units = 0, dropped = 0, records = 0, unsupported = 0, patterns = 0;
    const double t0 = seconds();
    while (records < n && t.differences < 8) {
        const Unit u = enc.make();
        if (u.bytes.empty()) continue;
        ++units;
        // Where the unit lives: its bytes in the window, at an address that
        // moves, so a literal load finds them and a branch has a target.
        const uint32_t at = kGenCode + (rng.below(0x4000) & ~3u);
        memcpy(p.w.memory.host(at), u.bytes.data(), u.bytes.size());
        Record out[8];
        const size_t got = lowerRun(u.bytes.data(), u.bytes.size(), at, u.thumb, out, 8);
        // All of it or none: an IT block cut short is not what was assembled.
        size_t bytes = 0;
        for (size_t i = 0; i < got; ++i) bytes += out[i].size;
        if (!got || bytes != u.bytes.size()) {
            ++dropped;
            continue;
        }
        uint32_t pc = at;
        for (size_t i = 0; i < got; ++i) {
            // A thousand records a line.
            if (f && records % 1000 == 0) {
                char name[16];
                snprintf(name, sizeof name, "%04llu", (unsigned long long)(records / 1000));
                f->chunk.begin(prefix + name, true);
            }
            ++records;
            ++ops[irOpName(out[i].op)];
            if (out[i].op == OP_UNSUPPORTED) ++unsupported;
            if ((out[i].flags & (IF_THUMB | IF_REG_OPERAND | IF_ABSOLUTE)) == IF_THUMB && out[i].imm > 0xff &&
                !immediateIsRotated(out[i].imm, true))
                ++patterns;
            char where[64];
            snprintf(where, sizeof where, " unit %llu (%s %s)", (unsigned long long)units,
                     u.thumb ? "thumb" : "arm", hex(u.bytes.data(), u.bytes.size()).c_str());
            oneRecord(p, out[i], pc, 3, opt, &t, "gen", where, f);
            pc += out[i].size;
        }
    }
    char extra[256];
    snprintf(extra, sizeof extra,
             "%llu units assembled (%llu the lowering would not take), %llu records of %zu opcodes, "
             "%llu unsupported, %llu Thumb byte-pattern constants; ",
             (unsigned long long)units, (unsigned long long)dropped, (unsigned long long)records, ops.size(),
             (unsigned long long)unsupported, (unsigned long long)patterns);
    if (f) {
        scratchLine(f, prefix, p.w);
        return frozenEnd("gen", t, fz, ask, prefix, extra, seconds() - t0);
    }
    sayTotals("gen", t, seconds() - t0, extra);
    if (getenv("IOS32_INTERPRETER_DIFF_OPS")) {
        for (const auto& [name, count] : ops) printf("  %s %llu\n", name.c_str(), (unsigned long long)count);
    }
    return t.differences ? 1 : 0;
}

int record(const char* hexrec, uint32_t pc, int k, const Options& opt) {
    Record rec;
    uint8_t raw[16];
    if (strlen(hexrec) != 32) return 2;
    for (int i = 0; i < 16; ++i) {
        unsigned b = 0;
        if (sscanf(hexrec + 2 * i, "%2x", &b) != 1) return 2;
        raw[i] = uint8_t(b);
    }
    memcpy(&rec, raw, 16);
    std::string err;
    Engine p;
    if (!p.open(nullptr, opt, &err)) {
        fprintf(stderr, "interpreter-diff: %s\n", err.c_str());
        return 2;
    }
    Totals t;
    const double t0 = seconds();
    printf("%s\n", recText(rec).c_str());
    oneRecord(p, rec, pc, k, opt, &t, "record", "", nullptr, /*say=*/true);
    sayTotals("record", t, seconds() - t0, "");
    return t.differences ? 1 : 0;
}

// ---- vfp: the scalar floating point, case by case -----------------------------
//
// What the interpreter answers for every scalar VFP instruction it runs, over
// inputs chosen rather than drawn: quiet and signalling NaNs with payloads
// that tell them apart, in every operand position at once; the two zeros and
// the two infinities; denormals; the ends of the finite range; the values a
// rounding or a saturation turns on. Each instruction is assembled here, put
// through the lowering as an image's is, and run from a register file that
// holds one combination; every register, flag and stored byte that comes out
// goes into a digest a group. The record tests/vfp_oracle.txt keeps is the
// C++ interpreter's digests -- what a NaN's payload and sign come out as was
// the host instruction its compiler chose and the order it gave the operands,
// which no source line said -- written down while it and the Rust agreed case
// by case, and the Rust is held to that record and not to a reading of any
// source.

namespace vfpcases {

// Singles, as bits. The first block is the set every pair of is run; kThree
// below is the smaller one every triple of is.
constexpr uint32_t kSingles[] = {
    0x00000000, 0x80000000,              // the zeros
    0x3F800000, 0xBFC00000, 0x40400000,  // 1, -1.5, 3
    0x3DCCCCCD,                          // 0.1
    0x3F800001, 0xBF800002,              // 1 + ulp, -(1 + 2 ulp): a product a fused sum keeps
    0x7F800000, 0xFF800000,              // the infinities
    0x7F7FFFFF, 0xFF7FFFFF,              // the largest finite
    0x00800000, 0x80800000,              // the smallest normal
    0x00000001, 0x80000001, 0x007FFFFF,  // denormals
    0x7FC00000, 0x7FC00001, 0x7FD23456, 0xFFC00ABC,  // quiet NaNs
    0x7F800001, 0x7FA54321, 0xFF801111,              // signalling NaNs
    0x3F000000, 0x3FC00000, 0x40200000, 0xBF000000, 0xC0200000,  // 0.5, 1.5, 2.5, -0.5, -2.5
    0x4F000000, 0xCF000000, 0x4F800000, 0x4EFFFFFF,  // 2^31, -2^31, 2^32, the single below 2^31
    0xCF000001, 0x4B800000, 0x5F000000, 0x33800000,  // below -2^31, 2^24, 2^63, 2^-24
};
constexpr uint32_t kSinglesThree[] = {
    0x00000000, 0x80000000, 0x3F800000, 0xBFC00000, 0x3F800001, 0xBF800002, 0x7F800000,
    0xFF800000, 0x7F7FFFFF, 0x00000001, 0x00800000,
    0x7FC00001, 0x7FD23456, 0xFFC00ABC, 0x7FE0BEEF,  // quiet, each its own payload
    0x7F800001, 0x7FA54321, 0xFF801111, 0x7F8F00D5,  // signalling, each its own
};
constexpr uint64_t kDoubles[] = {
    0x0000000000000000ull, 0x8000000000000000ull,
    0x3FF0000000000000ull, 0xBFF8000000000000ull, 0x4008000000000000ull,
    0x3FB999999999999Aull,
    0x3FF0000000000001ull, 0xBFF0000000000002ull,
    0x7FF0000000000000ull, 0xFFF0000000000000ull,
    0x7FEFFFFFFFFFFFFFull, 0xFFEFFFFFFFFFFFFFull,
    0x0010000000000000ull, 0x8010000000000000ull,
    0x0000000000000001ull, 0x8000000000000001ull, 0x000FFFFFFFFFFFFFull,
    0x7FF8000000000000ull, 0x7FF8000000000001ull, 0x7FF8123456789ABCull, 0xFFF80000DEADBEEFull,
    0x7FF0000000000001ull, 0x7FF4ABCDEF012345ull, 0xFFF0000011112222ull,
    0x3FE0000000000000ull, 0x3FF8000000000000ull, 0x4004000000000000ull, 0xBFE0000000000000ull,
    0xC004000000000000ull,
    0x41DFFFFFFFE00000ull, 0x41DFFFFFFFC00000ull,  // 2^31 - 0.5, 2^31 - 1
    0x41E0000000000000ull, 0xC1E0000000100000ull,  // 2^31, -(2^31 + 0.5)
    0x41EFFFFFFFF00000ull, 0x41F0000000000000ull,  // 2^32 - 0.5, 2^32
    0x7E37E43C8800759Cull,                         // 1e300
    0x47EFFFFFF0000000ull, 0x47F0000000000000ull,  // just over the largest single, 2^128
    0x3FF0000001000000ull, 0x3FF0000001000001ull,  // a tie between two singles, and just above it
    0x3690000000000000ull, 0x3690000000000001ull,  // half the smallest single denormal, and just above
    0x380FFFFFC0000000ull,                         // a double that is a denormal single
    0x7FF00000FFFFFFFFull,                         // signalling, payload below a single's reach
};
constexpr uint64_t kDoublesThree[] = {
    0x0000000000000000ull, 0x8000000000000000ull, 0x3FF0000000000000ull, 0xBFF8000000000000ull,
    0x3FF0000000000001ull, 0xBFF0000000000002ull, 0x7FF0000000000000ull, 0xFFF0000000000000ull,
    0x7FEFFFFFFFFFFFFFull, 0x0000000000000001ull, 0x0010000000000000ull,
    0x7FF8000000000001ull, 0x7FF8123456789ABCull, 0xFFF80000DEADBEEFull, 0x7FFC0000000000AAull,
    0x7FF0000000000001ull, 0x7FF4ABCDEF012345ull, 0xFFF0000011112222ull, 0x7FF00000FFFFFFFFull,
};
constexpr uint32_t kIntegers[] = {
    0x00000000, 0x00000001, 0xFFFFFFFF, 0x7FFFFFFF, 0x80000000, 0x80000001, 0x7FFFFF80,
    0x7FFFFFC0, 0x01000001, 0x01000003, 0xFFFFFE80, 0x00010000, 0x12345678, 0xFEDCBA98,
};
constexpr uint32_t kFractions[] = {1, 2, 8, 15, 16, 24, 31, 32};

}  // namespace vfpcases

uint64_t floatStart(uint64_t x) {
    using namespace vfpcases;
    switch (x & 3) {
        case 0:
            return kSingles[(x >> 8) % std::size(kSingles)] |
                   (static_cast<uint64_t>(kSingles[(x >> 24) % std::size(kSingles)]) << 32);
        case 1: return kDoubles[(x >> 8) % std::size(kDoubles)];
        case 2: {
            // Half of the rest, what an integer lane turns on at one of the
            // four widths: the ends of its range either way and what is next
            // to them, so that a saturation, a rounding and a narrowing each
            // meet their edge.
            if (x & 4) return x;
            const uint32_t width = 8u << ((x >> 8) & 3);
            const uint64_t top = 1ull << (width - 1);
            const uint64_t ends[] = {0, 1, top - 1, top, top + 1, top + top - 1, top + top - 2, top >> 1};
            uint64_t v = 0;
            for (uint32_t at = 0; at < 64; at += width) v |= ends[(x >> (16 + at / 8 * 3)) & 7] << at;
            return v;
        }
        default: return x;
    }
}

namespace vfpcases {

constexpr uint32_t kWindow = kScratch + 0x8000, kWindowSize = 256;
constexpr uint32_t kAt = kGenCode + 0x1000;

uint64_t fnv(uint64_t h, const void* p, size_t n) {
    const uint8_t* b = static_cast<const uint8_t*>(p);
    for (size_t i = 0; i < n; ++i) h = (h ^ b[i]) * 0x100000001B3ull;
    return h;
}

// Everything an instruction can have changed, into a digest: the registers
// by field, so that no padding is in it, and the window for the cases that
// store -- with the `below` bytes in front of it, for the cases that reach
// across the page the window begins.
uint64_t digest(uint64_t h, const CpuState& c, const Outcome& o, World* w, uint32_t below = 0) {
    h = fnv(h, c.r, 16 * 4);
    const uint8_t flags[] = {c.n, c.z, c.c, c.v, c.fn, c.fz, c.fc, c.fv};
    h = fnv(h, flags, sizeof flags);
    h = fnv(h, c.d, sizeof c.d);
    h = fnv(h, &c.fpscr, 4);
    const uint32_t how[] = {o.fault, o.ran, static_cast<uint32_t>(o.stop), o.next};
    h = fnv(h, how, sizeof how);
    if (w) h = fnv(h, w->memory.host(kWindow - below), kWindowSize + below);
    return h;
}

struct Group {
    std::string name;
    uint64_t cases = 0, own = 0;
    uint64_t answer = 0xCBF29CE484222325ull;
};

// What two engines were compared by after a case and a group's digest has no
// part of: the set a branch named, GE, the exclusive monitor, and what the
// memory watch was told of the case's stores where it did not fault -- how
// many, and the address, width and value of each in order.
uint64_t restDigest(uint64_t h, const CpuState& c, const Outcome& o) {
    h = frozen::fnvOf(frozen::fnvOf(h, o.want), c.ge);
    h = frozen::fnvOf(h, uint8_t(c.excl_valid));
    if (c.excl_valid) {
        h = frozen::fnvOf(frozen::fnvOf(frozen::fnvOf(h, c.excl_addr), c.excl_val), uint8_t(c.excl_size));
        if (c.excl_size == 8) h = frozen::fnvOf(h, c.excl_val_hi);
    }
    return o.fault ? h : toldDigest(h, o.toldLog());
}

struct Run {
    Engine& p;
    const Options& opt;
    // The group whose cases are printed one a line, or null.
    const char* list;
    Totals t;
    std::vector<Group> groups;
    // Every case's restDigest, one line after the groups'.
    Group rest{"what else two engines were compared by"};
    std::map<std::string, size_t> index;
    Rng rng;
    uint64_t not_lowered = 0;
    // Which mode's cases these are, for what it says of one.
    const char* mode = "vfp";
    // How many bytes in front of the window a case's memory reaches, filled
    // and digested with the window: nought but for the cases that cross the
    // page the window begins (neon-edges).
    uint32_t below = 0;
    // Whether a case's group digest has the cumulative flags it raised, and
    // its line in a listing says them: the groups of FPSCR's mode, which the
    // groups before them were made without (see modes()).
    bool flags_digested = false;

    Run(Engine& engine, const Options& o, const char* l) : p(engine), opt(o), list(l), rng(mix(o.seed, 0xF9)) {}

#if IOS32_JIT
    // --blocks: a case's record run as a compiled block and not stepped.
    //
    // The block is what the JIT's emitter makes of the one record at the
    // case's address (ios32_jit_emit, as --jit-diff asks it), put in the
    // process's code buffer once a record and called as the JIT's loop calls
    // a block: the state, and the guest window's base. What it left is
    // digested as a step's leavings are, so the groups are held to the same
    // record, tests/vfp_oracle.txt -- to what the interpreter answers, NaN
    // for NaN. Three things are not the block's and are put in as a step
    // leaves them: r15, which a step leaves reading as the record's own and
    // no block keeps; that the record ran and did not stop; and where
    // control goes next, which is what the block answered.
    //
    // A record is not run as a block, and is stepped, in two cases, each
    // counted apart so that neither passes as compiled: the emitter takes no
    // form of it (by opcode, in the totals), or the block answers that it was
    // not entered -- it holds arithmetic and FPSCR has a length or a stride
    // set, under which the interpreter makes several instructions of one.
    //
    // The last line of the record, what else two engines were compared by, is
    // of what a memory watch was told of a case's stores. A block tells no
    // watch -- the JIT runs none while one is armed -- so that line is not
    // made here.
    struct AsBlocks {
        // A record's sixteen bytes -> where its block is; null where the
        // emitter took none.
        std::map<std::string, const void*> made;
        uint64_t taken = 0, not_entered = 0, left = 0;
        std::map<std::string, uint64_t> left_ops;
        bool held = false;
    } blocks;

    bool asBlock(const Record& rec, Outcome* o) {
        if (!blocks.held) {
            JitCode::ofProcess().take();
            blocks.held = true;
        }
        const std::string key(reinterpret_cast<const char*>(&rec), sizeof rec);
        auto it = blocks.made.find(key);
        if (it == blocks.made.end()) {
            std::vector<uint32_t> words;
            const Ios32JitBlock b = ios32_jit_emit(
                [](void* r, uint32_t at, uint32_t* follows) -> const void* {
                    *follows = 0;
                    return at == kAt ? r : nullptr;
                },
                const_cast<Record*>(&rec), kAt, opt.jit_mutate,
                [](void* v, const uint32_t* w, size_t n) {
                    static_cast<std::vector<uint32_t>*>(v)->assign(w, w + n);
                },
                &words);
            // The function is the block's words from its entry on: in front of that is
            // the way in by a link from another block, which nothing here makes.
            const void* at = b.records == 1 ? JitCode::ofProcess().install(words.data(), words.size()) : nullptr;
            if (at) at = static_cast<const uint32_t*>(at) + b.entry;
            it = blocks.made.emplace(key, at).first;
        }
        if (!it->second) {
            ++blocks.left;
            ++blocks.left_ops[irOpName(rec.op)];
            return false;
        }
        CpuState& c = p.in->cpu();
        static_assert(offsetof(Ios32Interpreter, cpu) == 0, "a block is handed the state, which the registers begin");
        // With one instruction left of a slice, which is the block's one
        // record: it counts that in the state it is handed, as a block does.
        const uint64_t answer = reinterpret_cast<Ios32JitEntry>(const_cast<void*>(it->second))(
                                    reinterpret_cast<Ios32Interpreter*>(&c), 1, p.w.memory.base())
                                    .next;
        if (answer & IOS32_JIT_NOT_ENTERED) {
            ++blocks.not_entered;
            return false;
        }
        ++blocks.taken;
        o->ran = true;
        o->own = true;
        o->stop = StopReason::Running;
        // Where the block left by what a register held, bit 0 of that is the
        // instruction set and no part of the address: a step answers the
        // address.
        o->next = answer & IOS32_JIT_BY_VALUE ? uint32_t(answer) & ~1u : uint32_t(answer);
        c.r[15] = (kAt & ~1u) + ((rec.flags & IF_THUMB) ? 4 : 8);
        return true;
    }

    std::string blocksSaid() const {
        if (!opt.blocks) return "";
        char b[384];
        snprintf(b, sizeof b,
                 ", through blocks: %llu cases ran as a compiled block, %llu were walked because the block was not "
                 "entered (FPSCR's length or stride, or a mode NEON's float arithmetic is not run under), %llu were "
                 "the interpreter's because the emitter takes no form of "
                 "the record",
                 (unsigned long long)blocks.taken, (unsigned long long)blocks.not_entered,
                 (unsigned long long)blocks.left);
        std::string out = b;
        const char* sep = " (";
        for (const auto& [op, n] : blocks.left_ops) {
            snprintf(b, sizeof b, "%s%s %llu", sep, op.c_str(), (unsigned long long)n);
            out += b;
            sep = ", ";
        }
        if (!blocks.left_ops.empty()) out += ")";
        return out;
    }
#else
    bool asBlock(const Record&, Outcome*) { return false; }
    std::string blocksSaid() const { return ""; }
#endif

    // The register file a case starts from before its operands are put in:
    // the same for every case, with nothing in it that is nought by accident.
    static CpuState start() {
        CpuState c;
        for (int i = 0; i < 13; ++i) c.r[i] = 0x01010101u * static_cast<uint32_t>(i + 1);
        c.r[13] = kWindow + 128;
        c.r[14] = 0x00F00F01;
        for (int i = 0; i < 32; ++i) c.d[i] = mix(0x5EED, i) | 1;
        return c;
    }

    // One ARM instruction, lowered. Not every word is one the lowering takes.
    bool lower(uint32_t word, Record* rec) {
        uint8_t bytes[4];
        memcpy(bytes, &word, 4);
        memcpy(p.w.memory.host(kAt), bytes, 4);
        Record out[8];
        if (lowerRun(bytes, 4, kAt, false, out, 8) != 1 || out[0].size != 4 || out[0].op == OP_UNSUPPORTED ||
            out[0].op == OP_VFP_TODO || out[0].op == OP_NEON_TODO) {
            ++not_lowered;
            return false;
        }
        *rec = out[0];
        return true;
    }

    // The window, put back to what every storing case starts from.
    void fillWindow() {
        uint8_t* a = p.w.memory.host(kWindow - below);
        for (uint32_t i = 0; i < kWindowSize + below; i += 8) {
            // Every third word a signalling NaN in both widths, so that a load
            // that quieted one would show.
            uint64_t x = mix(0xD00D, i);
            if (i % 24 == 8) x = 0x7FF4000000000000ull | (x & 0x0003FFFF7FA00000ull) | 0x7FA0000000000001ull;
            memcpy(a + i, &x, 8);
        }
    }

    static std::string changes(const CpuState& from, const CpuState& to) {
        std::string out;
        char b[64];
        // Not r15, which every instruction leaves reading as its own.
        for (int i = 0; i < 15; ++i)
            if (from.r[i] != to.r[i]) {
                snprintf(b, sizeof b, " r%d=%08x", i, to.r[i]);
                out += b;
            }
        for (int i = 0; i < 32; ++i)
            if (from.d[i] != to.d[i]) {
                snprintf(b, sizeof b, " d%d=%016llx", i, (unsigned long long)to.d[i]);
                out += b;
            }
        if (from.n != to.n || from.z != to.z || from.c != to.c || from.v != to.v) {
            snprintf(b, sizeof b, " nzcv=%d%d%d%d", to.n, to.z, to.c, to.v);
            out += b;
        }
        if (from.fpscrValue() != to.fpscrValue()) {
            snprintf(b, sizeof b, " fpscr=%08x", to.fpscrValue());
            out += b;
        }
        return out.empty() ? " nothing" : out;
    }

    // One case: `rec` from `from`. `suffix` names the group
    // after the opcode; `window` says the case stores, or loads what the
    // window holds; `what` is the case in words, for the listing.
    void one(const Record& rec, const char* suffix, const CpuState& from, bool window, const char* what) {
        oneNamed(std::string(irOpName(rec.op)) + suffix, rec, from, window, what);
    }
    void oneNamed(const std::string& name, const Record& rec, const CpuState& from, bool window, const char* what) {
        auto it = index.find(name);
        if (it == index.end()) {
            it = index.emplace(name, groups.size()).first;
            groups.push_back({name});
        }
        Group& g = groups[it->second];
        if (window) fillWindow();
        p.in->cpu() = from;
        Outcome o;
        // The case runs as the guest's code does: under its FPSCR's mode,
        // which is the host's FPCR's while it runs (ios32/fp_mode.h), and with
        // no flag raised when it begins. The host's FPCR is back after it.
        uint32_t raised = 0;
        {
            FpGuestScope fp(*p.in);
            clearGuestFlags();
            // A record the interpreter steps puts the mode in itself, as it
            // does in a run, and one that does not where it should answers
            // under the host's FPCR and moves its group. A block is entered
            // by its own door here, with no loop to put the mode in for it.
            if (opt.blocks) fp.live();
            if (!opt.blocks || !asBlock(rec, &o)) step(*p.in, rec, kAt, &o, &p.check);
            if (fpMode()) raised = static_cast<uint32_t>(fpsrRead()) & kFpscrFlags;
        }
        tamper(opt, rng, *p.in, &o, p.w, 997, o.told ? &o.watched : &o.stores);
        ++t.runs;
        ++g.cases;
        if (o.unmade) {
            ++t.unmade;
            ++t.unmade_ops[irOpName(rec.op)];
        } else if (o.own) {
            ++t.own;
            ++g.own;
        } else {
            ++t.left;
            ++t.left_ops[irOpName(rec.op)];
        }
        if (o.fault) ++t.faults;
        else if (!o.ran) ++t.stops;
        g.answer = digest(g.answer, p.in->cpu(), o, window ? &p.w : nullptr, below);
        if (flags_digested) g.answer = fnv(g.answer, &raised, sizeof raised);
        ++rest.cases;
        rest.own += o.own;
        rest.answer = restDigest(rest.answer, p.in->cpu(), o);
        if (list && name == list) {
            std::string line = name + ": " + what + " ->" + changes(from, p.in->cpu());
            if (window) line += " window " + hex(p.w.memory.host(kWindow + 96), 64);
            if (flags_digested) {
                char f[16];
                snprintf(f, sizeof f, " flags=%02x", raised);
                line += f;
            }
            printf("%s\n", line.c_str());
        }
        const std::string alone = o.wrongAlone();
        if (!alone.empty()) {
            char line[1024];
            snprintf(line, sizeof line, "WRONG %s %s: %s | %s | %s | again: --interpreter-diff%s%s %s list '%s'", mode,
                     name.c_str(), what, recText(rec).c_str(), alone.c_str(), opt.mutate ? " --mutate " : "",
                     opt.mutate_name, mode, name.c_str());
            t.differ(line);
        }
    }

    static const char* precision(bool dbl) { return dbl ? ".f64" : ".f32"; }

    // ---- the arithmetic: two operands, or two and what is accumulated into ----
    void arithmetic() {
        char what[160];
        for (int k = 0; k < vfpasm::ARITH_COUNT; ++k) {
            for (int dbl = 0; dbl < 2; ++dbl) {
                // An odd single, so that the half of a double it lives in is
                // the high one, and a double past the sixteen singles alias.
                const uint32_t rd = 5, rn = 2, rm = dbl ? 17 : 9;
                Record rec;
                if (!lower(vfpasm::arith(14, k, dbl, rd, rn, rm), &rec)) continue;
                const size_t two = dbl ? std::size(kDoubles) : std::size(kSingles);
                const size_t three = dbl ? std::size(kDoublesThree) : std::size(kSinglesThree);
                auto put = [&](CpuState* c, uint32_t r, size_t i, bool small) {
                    if (dbl) c->d[r] = small ? kDoublesThree[i] : kDoubles[i];
                    else c->setSBits(r, small ? kSinglesThree[i] : kSingles[i]);
                };
                auto bits = [&](size_t i, bool small) -> unsigned long long {
                    return dbl ? (small ? kDoublesThree[i] : kDoubles[i])
                               : (small ? kSinglesThree[i] : kSingles[i]);
                };
                if (vfpasm::accumulates(k)) {
                    for (size_t a = 0; a < three; ++a)
                        for (size_t b = 0; b < three; ++b)
                            for (size_t c3 = 0; c3 < three; ++c3) {
                                CpuState c = start();
                                put(&c, rn, a, true);
                                put(&c, rm, b, true);
                                put(&c, rd, c3, true);
                                snprintf(what, sizeof what, "n=%llx m=%llx d=%llx", bits(a, true), bits(b, true),
                                         bits(c3, true));
                                one(rec, precision(dbl), c, false, what);
                            }
                } else {
                    for (size_t a = 0; a < two; ++a)
                        for (size_t b = 0; b < two; ++b) {
                            CpuState c = start();
                            put(&c, rn, a, false);
                            put(&c, rm, b, false);
                            snprintf(what, sizeof what, "n=%llx m=%llx", bits(a, false), bits(b, false));
                            one(rec, precision(dbl), c, false, what);
                        }
                }
                // The same with the registers shared: the destination one of
                // the operands, the operands each other, and all three one.
                static const uint8_t kShared[][3] = {{2, 2, 9}, {9, 2, 9}, {5, 2, 2}, {2, 2, 2}};
                for (const auto& s : kShared) {
                    if (!lower(vfpasm::arith(14, k, dbl, s[0], s[1], s[2]), &rec)) continue;
                    for (size_t a = 0; a < three; ++a)
                        for (size_t b = 0; b < three; ++b) {
                            CpuState c = start();
                            put(&c, 5, 3, true);
                            put(&c, 9, b, true);
                            put(&c, 2, a, true);
                            snprintf(what, sizeof what, "d=%s%u n=%s%u m=%s%u: %s2=%llx %s9=%llx", dbl ? "d" : "s",
                                     s[0], dbl ? "d" : "s", s[1], dbl ? "d" : "s", s[2], dbl ? "d" : "s",
                                     bits(a, true), dbl ? "d" : "s", bits(b, true));
                            one(rec, dbl ? ".f64 shared" : ".f32 shared", c, false, what);
                        }
                }
            }
        }
    }

    void unaries() {
        char what[96];
        for (int k = 0; k < vfpasm::UNARY_COUNT; ++k)
            for (int dbl = 0; dbl < 2; ++dbl) {
                Record rec;
                if (!lower(vfpasm::unary(14, k, dbl, 5, dbl ? 17 : 9), &rec)) continue;
                const size_t count = dbl ? std::size(kDoubles) : std::size(kSingles);
                for (size_t a = 0; a < count; ++a) {
                    CpuState c = start();
                    if (dbl) c.d[17] = kDoubles[a];
                    else c.setSBits(9, kSingles[a]);
                    snprintf(what, sizeof what, "m=%llx", dbl ? (unsigned long long)kDoubles[a] : kSingles[a]);
                    one(rec, precision(dbl), c, false, what);
                }
            }
    }

    void compares() {
        char what[96];
        for (int dbl = 0; dbl < 2; ++dbl)
            for (int e = 0; e < 2; ++e) {
                const size_t count = dbl ? std::size(kDoubles) : std::size(kSingles);
                auto bits = [&](size_t i) -> unsigned long long { return dbl ? kDoubles[i] : kSingles[i]; };
                auto begin = [&](size_t a) {
                    CpuState c = start();
                    if (dbl) c.d[2] = kDoubles[a];
                    else c.setSBits(2, kSingles[a]);
                    // The flags a compare has to overwrite, each way round.
                    c.fn = c.fc = a & 1;
                    c.fz = c.fv = !(a & 1);
                    c.n = c.v = true;
                    return c;
                };
                Record rec;
                const char* const names[] = {".f32", ".f32 signalling", ".f64", ".f64 signalling"};
                const char* const zeros[] = {".f32 with nought", ".f32 signalling with nought", ".f64 with nought",
                                             ".f64 signalling with nought"};
                if (lower(vfpasm::cmp(14, dbl, e, 2, dbl ? 17 : 9), &rec))
                    for (size_t a = 0; a < count; ++a)
                        for (size_t b = 0; b < count; ++b) {
                            CpuState c = begin(a);
                            if (dbl) c.d[17] = kDoubles[b];
                            else c.setSBits(9, kSingles[b]);
                            snprintf(what, sizeof what, "n=%llx m=%llx", bits(a), bits(b));
                            one(rec, names[dbl * 2 + e], c, false, what);
                        }
                if (lower(vfpasm::cmpZero(14, dbl, e, 2), &rec))
                    for (size_t a = 0; a < count; ++a) {
                        const CpuState c = begin(a);
                        snprintf(what, sizeof what, "n=%llx", bits(a));
                        one(rec, zeros[dbl * 2 + e], c, false, what);
                    }
            }
    }

    // FPSCR: its flags into APSR, the whole of it into a core register, and a
    // core register into it.
    void status() {
        char what[96];
        static const uint32_t kWords[] = {0x00000000, 0xFFFFFFFF, 0xF0000000, 0x0FFFFFFF, 0x00370000,
                                          0x00C00000, 0x03000000, 0x9000009F, 0x60400000, 0x00030000};
        Record rec;
        if (lower(vfpasm::mrs(14, 15), &rec))
            for (uint32_t f = 0; f < 32; ++f) {
                CpuState c = start();
                c.fn = f & 8;
                c.fz = f & 4;
                c.fc = f & 2;
                c.fv = f & 1;
                c.n = c.z = c.c = c.v = f & 16;
                snprintf(what, sizeof what, "fpscr flags %x, apsr %s", f & 15, f & 16 ? "set" : "clear");
                one(rec, "", c, false, what);
            }
        if (lower(vfpasm::mrs(14, 3), &rec))
            for (uint32_t w : kWords) {
                CpuState c = start();
                c.setFpscr(w);
                // Not a length: this is one instruction that does not look.
                snprintf(what, sizeof what, "fpscr=%08x", w);
                one(rec, "", c, false, what);
            }
        if (lower(vfpasm::msr(14, 3), &rec))
            for (uint32_t w : kWords) {
                CpuState c = start();
                c.r[3] = w;
                c.fn = c.fv = true;
                snprintf(what, sizeof what, "r3=%08x", w);
                one(rec, "", c, false, what);
            }
    }

    void conversions() {
        char what[128];
        Record rec;
        // Between the precisions.
        if (lower(vfpasm::cvtPrecision(14, false, 5, 9), &rec))
            for (uint32_t v : kSingles) {
                CpuState c = start();
                c.setSBits(9, v);
                snprintf(what, sizeof what, "m=%x", v);
                one(rec, " f32 to f64", c, false, what);
            }
        if (lower(vfpasm::cvtPrecision(14, true, 5, 17), &rec))
            for (uint64_t v : kDoubles) {
                CpuState c = start();
                c.d[17] = v;
                snprintf(what, sizeof what, "m=%llx", (unsigned long long)v);
                one(rec, " f64 to f32", c, false, what);
            }
        // To an integer, toward zero and by each of FPSCR's four modes; and
        // from one, under each mode too, which the conversion does not read.
        for (int dbl = 0; dbl < 2; ++dbl)
            for (int is_signed = 0; is_signed < 2; ++is_signed) {
                for (int by_fpscr = 0; by_fpscr < 2; ++by_fpscr) {
                    if (!lower(vfpasm::cvtToInt(14, dbl, is_signed, by_fpscr, 5, dbl ? 17 : 9), &rec)) continue;
                    char suffix[64];
                    snprintf(suffix, sizeof suffix, " %s to %s%s", dbl ? "f64" : "f32", is_signed ? "s32" : "u32",
                             by_fpscr ? " by FPSCR" : "");
                    const size_t count = dbl ? std::size(kDoubles) : std::size(kSingles);
                    for (uint32_t mode = 0; mode < 4; ++mode)
                        for (size_t a = 0; a < count; ++a) {
                            CpuState c = start();
                            c.fpscr = mode << 22;
                            if (dbl) c.d[17] = kDoubles[a];
                            else c.setSBits(9, kSingles[a]);
                            snprintf(what, sizeof what, "mode %u m=%llx", mode,
                                     dbl ? (unsigned long long)kDoubles[a] : kSingles[a]);
                            one(rec, suffix, c, false, what);
                        }
                }
                if (!lower(vfpasm::cvtFromInt(14, dbl, is_signed, 5, 9), &rec)) continue;
                char suffix[64];
                snprintf(suffix, sizeof suffix, " %s to %s", is_signed ? "s32" : "u32", dbl ? "f64" : "f32");
                for (uint32_t mode = 0; mode < 4; ++mode)
                    for (uint32_t v : kIntegers) {
                        CpuState c = start();
                        c.fpscr = mode << 22;
                        c.setSBits(9, v);
                        snprintf(what, sizeof what, "mode %u m=%x", mode, v);
                        one(rec, suffix, c, false, what);
                    }
            }
        // Fixed point, each way, at each number of fraction bits.
        for (int dbl = 0; dbl < 2; ++dbl)
            for (int is_unsigned = 0; is_unsigned < 2; ++is_unsigned)
                for (uint32_t frac : kFractions) {
                    char suffix[64];
                    if (lower(vfpasm::cvtFixed(14, dbl, true, is_unsigned, 5, frac), &rec)) {
                        snprintf(suffix, sizeof suffix, " %s to %s fixed", dbl ? "f64" : "f32",
                                 is_unsigned ? "u32" : "s32");
                        const size_t count = dbl ? std::size(kDoubles) : std::size(kSingles);
                        for (size_t a = 0; a < count; ++a) {
                            CpuState c = start();
                            if (dbl) c.d[5] = kDoubles[a];
                            else c.setSBits(5, kSingles[a]);
                            snprintf(what, sizeof what, "%u fraction bits, d=%llx", frac,
                                     dbl ? (unsigned long long)kDoubles[a] : kSingles[a]);
                            one(rec, suffix, c, false, what);
                        }
                    }
                    if (lower(vfpasm::cvtFixed(14, dbl, false, is_unsigned, 5, frac), &rec)) {
                        snprintf(suffix, sizeof suffix, " %s fixed to %s", is_unsigned ? "u32" : "s32",
                                 dbl ? "f64" : "f32");
                        for (uint32_t v : kIntegers) {
                            CpuState c = start();
                            // The fixed side of a double's conversion is its low word.
                            if (dbl) c.d[5] = 0xABCDEF0100000000ull | v;
                            else c.setSBits(5, v);
                            snprintf(what, sizeof what, "%u fraction bits, d=%x", frac, v);
                            one(rec, suffix, c, false, what);
                        }
                    }
                }
    }

    // The moves, which are bits and stay bits: a signalling NaN goes through
    // every one of them as it is.
    void moves() {
        char what[96];
        Record rec;
        for (int dbl = 0; dbl < 2; ++dbl)
            for (uint32_t imm = 0; imm < 256; ++imm) {
                if (!lower(vfpasm::movImm(14, dbl, 5, imm), &rec)) continue;
                snprintf(what, sizeof what, "imm8=%02x", imm);
                one(rec, precision(dbl), start(), false, what);
            }
        for (uint32_t v : kSingles) {
            snprintf(what, sizeof what, "%x", v);
            CpuState c = start();
            c.setSBits(9, v);
            c.setSBits(10, ~v);
            if (lower(vfpasm::movCoreSingle(14, true, 3, 9), &rec)) one(rec, "", c, false, what);
            if (lower(vfpasm::movCoresSingles(14, true, 3, 4, 9), &rec)) one(rec, "", c, false, what);
            c = start();
            c.r[3] = v;
            c.r[4] = ~v;
            if (lower(vfpasm::movCoreSingle(14, false, 3, 9), &rec)) one(rec, "", c, false, what);
            if (lower(vfpasm::movCoresSingles(14, false, 3, 4, 9), &rec)) one(rec, "", c, false, what);
        }
        for (uint64_t v : kDoubles) {
            snprintf(what, sizeof what, "%llx", (unsigned long long)v);
            CpuState c = start();
            c.d[17] = v;
            if (lower(vfpasm::movCoresDouble(14, true, 3, 4, 17), &rec)) one(rec, "", c, false, what);
            c = start();
            c.r[3] = static_cast<uint32_t>(v);
            c.r[4] = static_cast<uint32_t>(v >> 32);
            if (lower(vfpasm::movCoresDouble(14, false, 3, 4, 17), &rec)) one(rec, "", c, false, what);
        }
    }

    // Loads and stores, one register and a run of them. The window holds
    // signalling NaNs and so do the registers.
    void memory() {
        char what[128];
        Record rec;
        auto begin = [&](uint32_t rn) {
            CpuState c = start();
            c.r[rn] = kWindow + 128;
            for (int i = 0; i < 32; i += 3) c.d[i] = 0x7FF4000000000000ull | (0x7FA0000000000000ull >> 32) |
                                                     (static_cast<uint64_t>(i + 1) << 36) | (i + 1);
            return c;
        };
        for (int load = 0; load < 2; ++load)
            for (int dbl = 0; dbl < 2; ++dbl) {
                for (int up = 0; up < 2; ++up)
                    for (uint32_t imm8 : {0u, 1u, 7u, 30u})
                        for (uint32_t rd : {0u, 5u, dbl ? 17u : 30u}) {
                            if (!lower(vfpasm::loadStore(14, load, dbl, up, rd, 6, imm8), &rec)) continue;
                            snprintf(what, sizeof what, "%s%u at [r6, #%s%u]", dbl ? "d" : "s", rd, up ? "" : "-",
                                     imm8 * 4);
                            one(rec, precision(dbl), begin(6), true, what);
                        }
                // A literal: the address was folded when the instruction was lowered.
                if (load && lower(vfpasm::loadStore(14, true, dbl, true, 5, 15, 2), &rec)) {
                    const uint64_t lit = 0x7FF4ABCD7FA51234ull;
                    memcpy(p.w.memory.host(kAt + 16), &lit, 8);
                    one(rec, dbl ? ".f64 literal" : ".f32 literal", begin(6), false, "the pc's own");
                }
                // The block moves: increment-after with and without writeback,
                // decrement-before, off the stack pointer (VPUSH and VPOP) and
                // off another register, and the deprecated forms of a double's.
                for (int form = 0; form < 3; ++form)  // 0 IA, 1 IA with writeback, 2 DB with writeback
                    for (uint32_t rn : {6u, 13u})
                        for (uint32_t count : {1u, 2u, 3u, 5u, 12u})
                            for (uint32_t first : {0u, 3u, dbl ? 14u : 20u})
                                for (int extra_word = 0; extra_word <= dbl; ++extra_word) {
                                    if (!lower(vfpasm::multi(14, load, dbl, form == 2, form != 0, rn, first, count,
                                                             extra_word), &rec))
                                        continue;
                                    snprintf(what, sizeof what, "%u from %s%u at r%u, %s%s", count, dbl ? "d" : "s",
                                             first, rn,
                                             form == 0 ? "after" : form == 1 ? "after, written back"
                                                                             : "before, written back",
                                             extra_word ? ", a word further" : "");
                                    one(rec, precision(dbl), begin(rn), true, what);
                                }
            }
    }

    // FPSCR's length and stride: one instruction over up to eight registers,
    // for the instructions it applies to, and one register for the rest
    // whatever it says.
    void shortVectors() {
        char what[128];
        Record rec;
        auto begin = [&](uint32_t len, uint32_t stride) {
            CpuState c = start();
            c.fpscr = (len << 16) | (stride << 20);
            for (int i = 0; i < 32; ++i) {
                const uint64_t lo = kSingles[(i * 7 + 3) % std::size(kSingles)];
                const uint64_t hi = kSingles[(i * 5 + 11) % std::size(kSingles)];
                c.d[i] = i < 16 ? lo | (hi << 32) : kDoubles[(i * 3 + 1) % std::size(kDoubles)];
            }
            return c;
        };
        struct Regs {
            uint8_t d, n, m;
        };
        // A destination in the scalar bank, one that wraps inside its bank,
        // and a second operand in the scalar bank, which does not step.
        static const Regs kS[] = {{8, 16, 24}, {14, 22, 2}, {3, 16, 24}, {30, 9, 17}, {12, 12, 13}};
        static const Regs kD[] = {{4, 8, 12}, {7, 10, 1}, {2, 8, 12}, {13, 5, 9}, {6, 6, 7}};
        for (uint32_t len = 0; len < 8; ++len)
            for (uint32_t stride : {0u, 3u}) {
                if (!len && !stride) continue;
                for (int dbl = 0; dbl < 2; ++dbl)
                    for (const Regs& r : dbl ? kD : kS) {
                        snprintf(what, sizeof what, "len %u stride %u d=%u n=%u m=%u", len + 1, stride == 3 ? 2 : 1,
                                 r.d, r.n, r.m);
                        const char* suffix = dbl ? ".f64 under a length" : ".f32 under a length";
                        for (int k = 0; k < vfpasm::ARITH_COUNT; ++k)
                            if (lower(vfpasm::arith(14, k, dbl, r.d, r.n, r.m), &rec))
                                one(rec, suffix, begin(len, stride), false, what);
                        for (int k = 0; k < vfpasm::UNARY_COUNT; ++k)
                            if (lower(vfpasm::unary(14, k, dbl, r.d, r.m), &rec))
                                one(rec, suffix, begin(len, stride), false, what);
                        if (lower(vfpasm::movImm(14, dbl, r.d, 0x70), &rec))
                            one(rec, suffix, begin(len, stride), false, what);
                        if (lower(vfpasm::cmp(14, dbl, false, r.d, r.m), &rec))
                            one(rec, suffix, begin(len, stride), false, what);
                        if (lower(vfpasm::cvtToInt(14, dbl, true, false, r.d, r.m), &rec))
                            one(rec, suffix, begin(len, stride), false, what);
                        if (lower(vfpasm::cvtFixed(14, dbl, true, false, r.d, 16), &rec))
                            one(rec, suffix, begin(len, stride), false, what);
                        if (lower(vfpasm::loadStore(14, true, dbl, true, r.d, 13, 1), &rec))
                            one(rec, suffix, begin(len, stride), true, what);
                        if (lower(vfpasm::multi(14, false, dbl, true, true, 13, r.d, 2, false), &rec))
                            one(rec, suffix, begin(len, stride), true, what);
                        if (!dbl && lower(vfpasm::movCoreSingle(14, false, 3, r.d), &rec))
                            one(rec, suffix, begin(len, stride), false, what);
                    }
            }
    }

    // ---- FPSCR's mode ----
    //
    // The arithmetic, the compares and the conversions again under each of
    // the fifteen modes that are not the one every group above is run under
    // -- FZ and DN each set or clear and the four roundings -- over operands
    // that include what tools/devprobe/cases/floating_point.m asked an iPhone
    // 5 of: denormals in and out, products that underflow, NaNs of both kinds,
    // sums and conversions that round. A group is named for its mode, "VADD.f32
    // under FZ1DN1 RN", and its digest has the cumulative flags each case
    // raised, which its listing says (" flags=10"). Made where the mode is the
    // host's FPCR's, and not with IOS32_FP_MODE=0.
    static constexpr uint32_t kModeSingles[] = {
        0x00000000, 0x80000000, 0x3F800000, 0xBF800000, 0x3FC00000, 0x40200000, 0xC0200000,
        0xBF000000, 0x40000000, 0x33800000, 0xB3800000, 0x33C00000, 0xB3C00000,  // 2^-24, 3*2^-25
        0x1F800000, 0x1F800001,                                                  // 2^-64 and above
        0x00000010, 0x80000010, 0x00000001, 0x80000001, 0x00400000,              // denormals
        0x00800000, 0x7F7FFFFF, 0x7F800000,                                      // normal ends, infinity
        0x7FC00001, 0xFFC00002, 0x7F800001, 0x7F800002,                          // NaNs
    };
    static constexpr uint32_t kModeSinglesThree[] = {0x00000000, 0x3F800000, 0xBF800000, 0x33C00000, 0x1F800000,
                                                     0x00000010, 0x80000001, 0x7F7FFFFF, 0x7FC00001, 0x7F800001};
    static constexpr uint64_t kModeDoubles[] = {
        0x0000000000000000ull, 0x8000000000000000ull, 0x3FF0000000000000ull, 0xBFF0000000000000ull,
        0x3FF8000000000000ull, 0x4004000000000000ull, 0xC004000000000000ull, 0xBFE0000000000000ull,
        0x3CA0000000000000ull, 0xBCA0000000000000ull, 0x3CA8000000000000ull, 0xBCA8000000000000ull,  // 2^-53, 3*2^-54
        0x1FF0000000000000ull, 0x1FF0000000000001ull,                                                // 2^-512 and above
        0x0000000000000010ull, 0x8000000000000010ull, 0x0008000000000000ull, 0x8000000000000001ull,  // denormals
        0x0010000000000000ull, 0x7FEFFFFFFFFFFFFFull, 0x7FF0000000000000ull,
        0x3730000000000000ull, 0x380FFFFFC0000000ull,  // 2^-140 and a denormal single, narrowed
        0x7FF8000000000001ull, 0xFFF8000000000002ull, 0x7FF0000000000001ull,
    };
    static constexpr uint64_t kModeDoublesThree[] = {
        0x0000000000000000ull, 0x3FF0000000000000ull, 0xBFF0000000000000ull, 0x3CA8000000000000ull,
        0x1FF0000000000000ull, 0x0000000000000010ull, 0x8000000000000001ull, 0x7FEFFFFFFFFFFFFFull,
        0x7FF8000000000001ull, 0x7FF0000000000001ull,
    };

    void modes() {
        flags_digested = true;
        char what[160];
        Record rec;
        for (uint32_t m = 1; m < 16; ++m) {
            const uint32_t fz = m & 1, dn = (m >> 1) & 1, rmode = m >> 2;
            char under[32];
            snprintf(under, sizeof under, " under FZ%uDN%u R%c", fz, dn, "NPMZ"[rmode]);
            const std::string u = under;
            const auto begin = [&] {
                CpuState c = start();
                c.fpscr = (fz << 24) | (dn << 25) | (rmode << 22);
                return c;
            };
            for (int dbl = 0; dbl < 2; ++dbl) {
                const size_t two = dbl ? std::size(kModeDoubles) : std::size(kModeSingles);
                const size_t three = dbl ? std::size(kModeDoublesThree) : std::size(kModeSinglesThree);
                auto bits = [&](size_t i, bool small) -> unsigned long long {
                    return dbl ? (small ? kModeDoublesThree[i] : kModeDoubles[i])
                               : (small ? kModeSinglesThree[i] : kModeSingles[i]);
                };
                auto put = [&](CpuState* c, uint32_t r, size_t i, bool small) {
                    if (dbl) c->d[r] = bits(i, small);
                    else c->setSBits(r, static_cast<uint32_t>(bits(i, small)));
                };
                const std::string precision_under = std::string(precision(dbl)) + u;
                for (int k = 0; k < vfpasm::ARITH_COUNT; ++k) {
                    if (!lower(vfpasm::arith(14, k, dbl, 5, 2, dbl ? 17 : 9), &rec)) continue;
                    if (vfpasm::accumulates(k)) {
                        for (size_t a = 0; a < three; ++a)
                            for (size_t b = 0; b < three; ++b)
                                for (size_t c3 = 0; c3 < three; ++c3) {
                                    CpuState c = begin();
                                    put(&c, 2, a, true);
                                    put(&c, dbl ? 17 : 9, b, true);
                                    put(&c, 5, c3, true);
                                    snprintf(what, sizeof what, "n=%llx m=%llx d=%llx", bits(a, true), bits(b, true),
                                             bits(c3, true));
                                    one(rec, precision_under.c_str(), c, false, what);
                                }
                    } else {
                        for (size_t a = 0; a < two; ++a)
                            for (size_t b = 0; b < two; ++b) {
                                CpuState c = begin();
                                put(&c, 2, a, false);
                                put(&c, dbl ? 17 : 9, b, false);
                                snprintf(what, sizeof what, "n=%llx m=%llx", bits(a, false), bits(b, false));
                                one(rec, precision_under.c_str(), c, false, what);
                            }
                    }
                }
                for (int k = vfpasm::ABS; k < vfpasm::UNARY_COUNT; ++k) {
                    if (!lower(vfpasm::unary(14, k, dbl, 5, dbl ? 17 : 9), &rec)) continue;
                    for (size_t a = 0; a < two; ++a) {
                        CpuState c = begin();
                        put(&c, dbl ? 17 : 9, a, false);
                        snprintf(what, sizeof what, "m=%llx", bits(a, false));
                        one(rec, precision_under.c_str(), c, false, what);
                    }
                }
                for (int e = 0; e < 2; ++e) {
                    if (!lower(vfpasm::cmp(14, dbl, e, 2, dbl ? 17 : 9), &rec)) continue;
                    const std::string name = std::string(precision(dbl)) + (e ? " signalling" : "") + u;
                    for (size_t a = 0; a < two; ++a)
                        for (size_t b = 0; b < two; ++b) {
                            CpuState c = begin();
                            put(&c, 2, a, false);
                            put(&c, dbl ? 17 : 9, b, false);
                            snprintf(what, sizeof what, "n=%llx m=%llx", bits(a, false), bits(b, false));
                            one(rec, name.c_str(), c, false, what);
                        }
                }
                // Between the precisions, from this one.
                if (lower(vfpasm::cvtPrecision(14, dbl, 5, dbl ? 17 : 9), &rec)) {
                    const std::string name = std::string(dbl ? " f64 to f32" : " f32 to f64") + u;
                    for (size_t a = 0; a < two; ++a) {
                        CpuState c = begin();
                        put(&c, dbl ? 17 : 9, a, false);
                        snprintf(what, sizeof what, "m=%llx", bits(a, false));
                        one(rec, name.c_str(), c, false, what);
                    }
                }
                // To an integer, toward nought and by the mode, and back.
                for (int is_signed = 0; is_signed < 2; ++is_signed) {
                    for (int by_fpscr = 0; by_fpscr < 2; ++by_fpscr) {
                        if (!lower(vfpasm::cvtToInt(14, dbl, is_signed, by_fpscr, 5, dbl ? 17 : 9), &rec)) continue;
                        char name[64];
                        snprintf(name, sizeof name, " %s to %s%s%s", dbl ? "f64" : "f32", is_signed ? "s32" : "u32",
                                 by_fpscr ? " by FPSCR" : "", under);
                        for (size_t a = 0; a < two; ++a) {
                            CpuState c = begin();
                            put(&c, dbl ? 17 : 9, a, false);
                            snprintf(what, sizeof what, "m=%llx", bits(a, false));
                            one(rec, name, c, false, what);
                        }
                    }
                    if (lower(vfpasm::cvtFromInt(14, dbl, is_signed, 5, 9), &rec)) {
                        char name[64];
                        snprintf(name, sizeof name, " %s to %s%s", is_signed ? "s32" : "u32", dbl ? "f64" : "f32",
                                 under);
                        for (uint32_t v : kIntegers) {
                            CpuState c = begin();
                            c.setSBits(9, v);
                            snprintf(what, sizeof what, "m=%x", v);
                            one(rec, name, c, false, what);
                        }
                    }
                    // Fixed point, each way, at two fraction widths.
                    for (uint32_t frac : {16u, 31u}) {
                        char name[64];
                        if (lower(vfpasm::cvtFixed(14, dbl, true, !is_signed, 5, frac), &rec)) {
                            snprintf(name, sizeof name, " %s to %s fixed%s", dbl ? "f64" : "f32",
                                     is_signed ? "s32" : "u32", under);
                            for (size_t a = 0; a < two; ++a) {
                                CpuState c = begin();
                                put(&c, 5, a, false);
                                snprintf(what, sizeof what, "%u fraction bits, d=%llx", frac, bits(a, false));
                                one(rec, name, c, false, what);
                            }
                        }
                        if (lower(vfpasm::cvtFixed(14, dbl, false, !is_signed, 5, frac), &rec)) {
                            snprintf(name, sizeof name, " %s fixed to %s%s", is_signed ? "s32" : "u32",
                                     dbl ? "f64" : "f32", under);
                            for (uint32_t v : kIntegers) {
                                CpuState c = begin();
                                if (dbl) c.d[5] = 0xABCDEF0100000000ull | v;
                                else c.setSBits(5, v);
                                snprintf(what, sizeof what, "%u fraction bits, d=%x", frac, v);
                                one(rec, name, c, false, what);
                            }
                        }
                    }
                }
            }
        }
        flags_digested = false;
    }

    void all() {
        arithmetic();
        unaries();
        compares();
        status();
        conversions();
        moves();
        memory();
        shortVectors();
        if (fpMode()) modes();
    }
};

}  // namespace vfpcases

// The record's lines: a group, how many cases, the digest of what the C++
// interpreter answered. Lines that begin with # are for the reader.
bool readOracle(const char* path, std::map<std::string, std::pair<uint64_t, uint64_t>>* out, std::string* err) {
    FILE* f = fopen(path, "r");
    if (!f) {
        *err = std::string("cannot open ") + path;
        return false;
    }
    char line[512];
    while (fgets(line, sizeof line, f)) {
        if (line[0] == '#' || line[0] == '\n') continue;
        // The digest is the last word and the count the one before it; a
        // group's name has spaces in it.
        std::string s(line);
        while (!s.empty() && (s.back() == '\n' || s.back() == ' ')) s.pop_back();
        const size_t b = s.rfind(' ');
        const size_t a = b == std::string::npos ? b : s.rfind(' ', b - 1);
        if (a == std::string::npos) {
            fclose(f);
            *err = std::string(path) + ": not a line of the record: " + s;
            return false;
        }
        (*out)[s.substr(0, a)] = {strtoull(s.c_str() + a + 1, nullptr, 10), strtoull(s.c_str() + b + 1, nullptr, 16)};
    }
    fclose(f);
    return true;
}

// With nothing after it, a line a group; with `list GROUP`, that group's
// cases one a line; with a path, the record there held to. `record` made the
// record while there was a C++ interpreter to make it of, and says so -- but
// for a mode whose record is the Rust interpreter's own answers
// (`rust_made`), where it prints the record's lines: a group, how many cases,
// the digest. `RunT` is the mode's cases and `more` what the mode has to say
// of the run besides.
template <typename RunT, typename More>
int oracle(const char* mode, int argc, char** argv, const Options& opt, More more, bool rust_made = false) {
    const bool record = argc >= 1 && !strcmp(argv[0], "record");
    if (record && !rust_made) return noRecord(mode);
    if (record && (opt.blocks || opt.mutate || opt.tamper)) {
        fprintf(stderr,
                "interpreter-diff %s: a record is what the interpreter answers as it is: not through blocks, and "
                "not with a mistake or a spoiled answer asked for\n",
                mode);
        return 2;
    }
    const char* list = argc >= 2 && !strcmp(argv[0], "list") ? argv[1] : nullptr;
    const char* held_to = argc >= 1 && !list && !record ? argv[0] : nullptr;
    std::string err;
    std::map<std::string, std::pair<uint64_t, uint64_t>> oracle;
    if (held_to && !readOracle(held_to, &oracle, &err)) {
        fprintf(stderr, "interpreter-diff: %s\n", err.c_str());
        return 2;
    }
    Engine p;
    if (!p.open(nullptr, opt, &err)) {
        fprintf(stderr, "interpreter-diff: %s\n", err.c_str());
        return 2;
    }
    RunT run(p, opt, list);
    const double t0 = seconds();
    run.all();
    run.index.emplace(run.rest.name, run.groups.size());
    // Through blocks that line is not made: see vfpcases::Run::asBlock.
    if (!opt.blocks) run.groups.push_back(run.rest);
    uint64_t wrong = 0;
    if (record) {
        // A run with something wrong by itself is no record: what it would print is said and not held.
        if (run.t.differences) {
            for (const std::string& s : run.t.said) fprintf(stderr, "%s\n", s.c_str());
            fprintf(stderr, "interpreter-diff %s: %llu cases wrong by themselves: not a run a record holds\n", mode,
                    (unsigned long long)run.t.differences);
            return 1;
        }
        for (const auto& g : run.groups)
            printf("%s %llu %016llx\n", g.name.c_str(), (unsigned long long)g.cases, (unsigned long long)g.answer);
        return 0;
    }
    if (!list)
        for (const auto& g : run.groups) {
            printf("%s %s: %llu cases, %016llx (%llu the Rust's own)", mode, g.name.c_str(),
                   (unsigned long long)g.cases, (unsigned long long)g.answer, (unsigned long long)g.own);
            if (held_to) {
                const auto it = oracle.find(g.name);
                const char* said = "the record's";
                if (it == oracle.end()) said = "NOT IN THE RECORD";
                else if (it->second.first != g.cases) said = "NOT THE RECORD'S CASES";
                else if (it->second.second != g.answer) said = "NOT THE RECORD'S ANSWER";
                if (said[0] != 't') ++wrong;
                printf(": %s", said);
            }
            printf("\n");
        }
    if (held_to)
        for (const auto& [name, v] : oracle)
            if (!run.index.count(name)) {
                printf("%s %s: in the record and not run\n", mode, name.c_str());
                ++wrong;
            }
    // What a mode says more of itself is as long as its list of opcodes is.
    char head[96];
    snprintf(head, sizeof head, "%zu groups, %llu encodings the lowering would not take", run.groups.size(),
             (unsigned long long)run.not_lowered);
    const std::string extra = std::string(head) + more(run) + (held_to ? ", " : "") +
                              (held_to ? (wrong ? "NOT what the record holds" : "all as the record holds") : "") + "; ";
    sayTotals(mode, run.t, seconds() - t0, extra);
    return run.t.differences || wrong ? 1 : 0;
}

int vfp(int argc, char** argv, const Options& opt) {
    return oracle<vfpcases::Run>("vfp", argc, argv, opt, [](const vfpcases::Run& run) { return run.blocksSaid(); });
}

// probe_interpreter_neon.cpp.
int neon(int argc, char** argv, const Options& opt);
int neonEdges(int argc, char** argv, const Options& opt);
// probe_interpreter_integer.cpp.
int integer(int argc, char** argv, const Options& opt);

}  // namespace interpreter_diff

int interpreterDiffMain(int argc, char** argv) {
    using namespace interpreter_diff;
    Options opt;
    int i = 2;
    for (; i + 1 < argc && argv[i][0] == '-'; i += 2) {
        if (!strcmp(argv[i], "--seed")) {
            opt.seed = strtoull(argv[i + 1], nullptr, 0);
        } else if (!strcmp(argv[i], "--mutate")) {
            for (uint32_t k = 1; k < IOS32_MUTATE_COUNT; ++k)
                if (!strcmp(argv[i + 1], kMutations[k])) {
                    opt.mutate = k;
                    opt.mutate_name = kMutations[k];
                }
            if (!opt.mutate) {
                fprintf(stderr, "interpreter-diff: --mutate does not know %s (m32run --interpreter-diff mutations)\n",
                        argv[i + 1]);
                return 2;
            }
        } else if (!strcmp(argv[i], "--blocks")) {
            if (!IOS32_JIT) {
                fprintf(stderr, "interpreter-diff: --blocks is build/m32run-jit's: this binary has no JIT\n");
                return 2;
            }
            opt.blocks = true;
            --i;
        } else if (!strcmp(argv[i], "--jit-mutate")) {
#if IOS32_JIT
            opt.jit_mutate = uint32_t(Jit::mutationNamed(argv[i + 1]));
#endif
            if (!opt.jit_mutate) {
                fprintf(stderr, "interpreter-diff: --jit-mutate does not know %s (m32run-jit --jit-diff mutations)\n",
                        argv[i + 1]);
                return 2;
            }
        } else if (!strcmp(argv[i], "--fp-mutate")) {
            const FpMutation kind = fpMutationNamed(argv[i + 1]);
            if (kind == FpMutation::None) {
                fprintf(stderr, "interpreter-diff: --fp-mutate is exit, pad, bracket, question, start, svc, vmsr or inherit\n");
                return 2;
            }
            setFpMutation(kind);
        } else if (!strcmp(argv[i], "--plain")) {
            opt.plain = true;
            --i;
        } else if (!strcmp(argv[i], "--instrumented")) {
            opt.instrumented = true;
            --i;
        } else if (!strcmp(argv[i], "--watched")) {
            opt.watched = true;
            --i;
        } else if (!strcmp(argv[i], "--null-page")) {
            // The null page's switch on, as a process has it.
            opt.null_page = true;
            --i;
        } else if (!strcmp(argv[i], "--tamper")) {
            static const char* const kinds[] = {"reg", "flag", "next", "memory", "told"};
            for (int k = 0; k < 5; ++k)
                if (!strcmp(argv[i + 1], kinds[k])) opt.tamper = k + 1;
            if (!opt.tamper) {
                fprintf(stderr, "interpreter-diff: --tamper is reg, flag, next, memory or told\n");
                return 2;
            }
        } else {
            break;
        }
    }
    const int left = argc - i;
    if (left >= 1 && !strcmp(argv[i], "mutations")) {
        for (uint32_t k = 1; k < IOS32_MUTATE_COUNT; ++k) printf("%s\n", kMutations[k]);
        return 0;
    }
    // What gen, corpus and lockstep hold to is execute()'s answers
    // (tests/frozen/interpreter.txt), which had no FPSCR mode: their register
    // files draw FPSCR's rounding mode for VCVTR's sake, and every other
    // instruction rounded to nearest. They are held with the mode no part of
    // the host's FPCR, as IOS32_FP_MODE=0 runs.
    if (left >= 1 && (!strcmp(argv[i], "lockstep") || !strcmp(argv[i], "corpus") || !strcmp(argv[i], "gen") ||
                      !strcmp(argv[i], "record")))
        setFpMode(false);
    if (left >= 2 && !strcmp(argv[i], "lockstep")) {
        // After the image, how many steps a function if a number says, and
        // then either how many functions or the record: `record`, `list
        // LINE`, or the file to hold to.
        auto number = [](const char* a) {
            char* end = nullptr;
            strtoull(a, &end, 0);
            return *a && *end == 0;
        };
        int at = i + 2;
        const uint64_t steps = at < argc && number(argv[at]) ? strtoull(argv[at++], nullptr, 0) : 2000;
        if (at < argc && !number(argv[at])) {
            const frozen::Ask ask = frozen::ask(argc - at, argv + at);
            if (ask.record) return noRecord("lockstep");
            if (ask.given) return lockstep(argv[i + 1], steps, 0xFFFFFFFFu, opt, ask);
        }
        return lockstep(argv[i + 1], steps, at < argc ? strtoul(argv[at], nullptr, 0) : 0xFFFFFFFFu, opt,
                        frozen::Ask());
    }
    if (left >= 2 && !strcmp(argv[i], "corpus")) return corpus(left - 1, argv + i + 1, opt);
    if (left >= 2 && !strcmp(argv[i], "gen")) {
        if (left >= 3) opt.seed = strtoull(argv[i + 2], nullptr, 0);
        const frozen::Ask ask = left >= 4 ? frozen::ask(left - 3, argv + i + 3) : frozen::Ask();
        if (left >= 4 && !ask.given) {
            fprintf(stderr, "interpreter-diff: after gen's seed: list LINE, or the record to hold to\n");
            return 2;
        }
        return interpreter_diff::gen(strtoull(argv[i + 1], nullptr, 0), opt, ask);
    }
    if (left >= 1 && !strcmp(argv[i], "vfp")) return vfp(left - 1, argv + i + 1, opt);
    if (left >= 1 && !strcmp(argv[i], "neon")) return neon(left - 1, argv + i + 1, opt);
    if (left >= 1 && !strcmp(argv[i], "neon-edges")) return neonEdges(left - 1, argv + i + 1, opt);
    if (left >= 1 && !strcmp(argv[i], "integer")) return integer(left - 1, argv + i + 1, opt);
    if (left >= 3 && !strcmp(argv[i], "record")) {
        if (left >= 4) opt.seed = strtoull(argv[i + 3], nullptr, 0);
        return record(argv[i + 1], strtoul(argv[i + 2], nullptr, 0), left >= 5 ? atoi(argv[i + 4]) : 8, opt);
    }
    fprintf(stderr,
            "usage: m32run --interpreter-diff [--seed N] [--tamper reg|flag|next|memory|told] [--mutate KIND] [--null-page]\n"
            "                            [--plain | --instrumented | --watched]\n"
            "                            lockstep <image.i32 | macho> [steps] <record> | list <line>\n"
            "       m32run --interpreter-diff [...] gen <records> <seed> <record> | list <line>\n"
            "       m32run --interpreter-diff [...] corpus <image.i32> <record> | list <line>\n"
            "       m32run --interpreter-diff [...] lockstep <image.i32 | macho> [steps [functions]]\n"
            "       m32run --interpreter-diff [...] corpus [-k K] <image.i32 | records.rec | directory>...\n"
            "       m32run --interpreter-diff [...] gen <records> [seed]\n"
            "       m32run --interpreter-diff [...] record <32 hex digits> <pc> [seed [K]]\n"
            "       m32run --interpreter-diff [...] vfp [<record> | list <group>]\n"
            "       m32run-jit --interpreter-diff --blocks [--jit-mutate KIND] vfp|neon|neon-edges|integer [<record> | list <group>]\n"
            "       m32run --interpreter-diff [...] neon [<record> | list <group>]\n"
            "       m32run --interpreter-diff [...] neon-edges [<record> | list <group> | record]\n"
            "       m32run --interpreter-diff [...] integer [<record> | list <group> | record]\n"
            "       m32run --interpreter-diff mutations\n");
    return 2;
}
