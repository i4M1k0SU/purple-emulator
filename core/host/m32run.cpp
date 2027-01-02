// Host harness: load a .i32 guest image into the guest address space and
// report what came out. Until the interpreter lands this is the loader's
// verification tool.
#include <malloc/malloc.h>
#include <os/lock.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <dirent.h>
#include <filesystem>
#include <functional>

#include <cerrno>
#include <chrono>
#include <cinttypes>
#include <cstdio>
#include <cstring>
#include <map>
#include <atomic>
#include <dlfcn.h>
#include <memory>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#include <sys/attr.h>
#include <poll.h>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_set>

#include <algorithm>

#include "frozen.h"
#include "ios32/cpu.h"
#include "ios32/engine.h"
#include "ios32/fp_mode.h"
#include "ios32/generated_marshal.h"
#include "ios32/gles_bridge.h"
#include "ios32/glsl_msl.h"
#include "ios32/image.h"
#include "ios32/isa_class.h"
#include "ios32/standins.h"
// The block JIT is in build/m32run-jit and in nothing else: its Makefile rule
// compiles this file a second time with -DIOS32_JIT=1 and links core/src/jit.cpp
// beside it. Without the macro this file names nothing of the JIT's, and the
// binary it makes has no symbol of it.
#ifndef IOS32_JIT
#define IOS32_JIT 0
#endif
#if IOS32_JIT
#include "ios32/jit.h"
#include "ios32/rust/jit.h"
#endif
#include "ios32/rust/image.h"
#include "ios32/objc_bridge.h"
#include "ios32/guest_network.h"
#include "ios32/guest_sort.h"
#include "ios32/bonjour_types.h"

// core/host/coredata_probe.mm
int ios32CoreDataSeedProbe(ios32::ObjCBridge& bridge);
int ios32CoreDataSeedReplay(ios32::ObjCBridge& bridge, const std::vector<std::string>& args);
// core/host/websql_probe.mm
int ios32WebSqlScriptProbe(int argc, char** argv);
// core/host/storekit_probe.mm
int ios32StoreKitProbe();
int ios32StoreKitAppProbe(const char* directory);
// core/host/calendar_probe.mm
int ios32ArchivedCalendarProbe();
// core/host/public_api_probe.mm
int ios32RuntimeClassesProbe();
int ios32CfHashProbe(int argc, char** argv);

// core/host/eratext_probe.mm
int ios32EraTextProbe(ios32::ObjCBridge& bridge, ios32::GuestMemory& memory, uint32_t scratch,
                      uint32_t span,
                      const std::function<uint32_t(const char*, const std::vector<uint32_t>&)>& call);

// core/host/containers_probe.mm
int ios32ContainersProbe(ios32::ObjCBridge& bridge, ios32::GuestMemory& memory, uint32_t scratch,
                         uint32_t log, const uint32_t (&functions)[7],
                         const std::function<uint32_t(const char*, const std::vector<uint32_t>&)>& cf);

// core/host/kvc_probe.mm
bool ios32KvcProbeSet(void* object, const char* key, char type, double value, const char* text);
bool ios32KvcProbeGet(void* object, const char* key, double* value, char* type);
const char* ios32KvcProbeRaised();
bool ios32KvcProbeSetValue(void* object, const char* key, const void* bytes, const char* type);
bool ios32KvcProbeGetValue(void* object, const char* key, void* bytes, size_t size, char (&type)[64]);
void ios32KvcProbePoint(void* value, double (&point)[2]);

#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <AudioToolbox/AudioToolbox.h>
#include <objc/runtime.h>
#include <ffi.h>  // the recording stand-ins of --guestwidths
#include <Block.h>
#include <objc/objc-exception.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <zlib.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/resource.h>
// The send itself, which <objc/message.h> declares only for Objective-C: this
// file is C++, so the probes that message a host object cast this to the
// prototype the call really has. See --nocopy.
extern "C" void objc_msgSend(void);
// How a thread ends once its destructors have run; --turnwatch ends one
// without them. libsystem_kernel exports it and no header declares it.
extern "C" int __bsdthread_terminate(void*, size_t, uint32_t, uint32_t);

#include "ios32/recompiler_runtime.h"
#include "ios32/metal_gl.h"
#include "ios32/glk_effect.h"
#include "ios32/glsl_corpus.h"
#include "ios32/rust/unzip.h"
#include "ios32/rust/core.h"
#include "ios32/rust/image.h"
#include "ios32/rust/interpreter.h"
#include "ios32/rust/lower.h"
#include "ios32/rust/macho.h"
#include "../src/lower/capstone_abi.h"
#include "../src/lower/macho.h"

using namespace ios32;

// A run of bytes lowered into ios32::Record, as the probes ask for one: the
// library's ios32_lower_run, committing the fault --mutate asked for, which is
// the process's (ios32_lower_set_mutation).
static inline size_t lowerRun(const uint8_t* bytes, size_t n, uint32_t addr, bool thumb, Record* out,
                              size_t max) {
    return ios32_lower_run(bytes, n, addr, thumb, reinterpret_cast<Ios32Record*>(out), max);
}

#include "m32run/host_blocks.cpp"
#include "m32run/host_controller.cpp"

namespace {

void hdr(const char* t) { printf("\n\033[1m== %s ==\033[0m\n", t); }

std::string protString(int p) {
    std::string s;
    s += (p & kProtRead) ? 'r' : '-';
    s += (p & kProtWrite) ? 'w' : '-';
    s += (p & kProtExec) ? 'x' : '-';
    return s;
}

// Walks __objc_classlist straight out of guest memory. Cross-checking these
// names against tools/m32/analyze.py validates the whole pipeline: Mach-O
// parse -> image build -> segment mapping -> guest pointer arithmetic.
void dumpObjCClasses(const Image& img, GuestMemory& memory, int limit) {
    const ImageSection* list = img.findSection("__DATA", "__objc_classlist");
    if (!list) {
        printf("  (no __objc_classlist)\n");
        return;
    }
    uint32_t n = list->size / 4;
    printf("  %u classes in __objc_classlist at %#x\n", n, list->addr);

    int shown = 0, external_supers = 0;
    for (uint32_t i = 0; i < n; ++i) {
        uint32_t cls = memory.read<uint32_t>(list->addr + i * 4);
        if (!cls || !memory.isMapped(cls)) continue;
        // class_t: isa, superclass, cache, vtable, data
        uint32_t super = memory.read<uint32_t>(cls + 4);
        uint32_t ro = memory.read<uint32_t>(cls + 16) & ~3u;
        if (!memory.isMapped(ro)) continue;
        // class_ro_t (ILP32): flags, instanceStart, instanceSize, ivarLayout,
        //                     name, baseMethods, ...
        uint32_t inst_size = memory.read<uint32_t>(ro + 8);
        uint32_t name_p = memory.read<uint32_t>(ro + 16);
        uint32_t methods_p = memory.read<uint32_t>(ro + 20);
        uint32_t n_methods =
            (methods_p && memory.isMapped(methods_p)) ? memory.read<uint32_t>(methods_p + 4) : 0;

        // A superclass field pointing into the trap range means dyld would have
        // bound it to a framework class: this is a guest subclass of a native one.
        bool ext = Loader::isTrap(super);
        if (ext) external_supers++;

        if (shown < limit) {
            const char* name = memory.isMapped(name_p)
                                   ? reinterpret_cast<const char*>(memory.host(name_p))
                                   : "?";
            printf("    %-32s size=%-5u methods=%-4u%s\n", name, inst_size, n_methods,
                   ext ? "  [native superclass]" : "");
            shown++;
        }
    }
    if (n > (uint32_t)limit) printf("    ... (%u more)\n", n - limit);
    printf("  %d classes derive from a native class\n", external_supers);
}

// Guest stack: where the app puts its main stack, directly under the callback
// slices, so that what the pthread_get_stackaddr_np shim answers for a context
// standing on it is as true here as in the app; see kGuestStackTop. Sized like
// a real iOS main thread.
constexpr uint32_t kStackTop = ios32::kGuestStackTop;
constexpr uint32_t kStackSize = 1u << 20;
// Leave a gap below the top so the initial frame is inside the mapping.
constexpr uint32_t kInitialSp = kStackTop - 1024;

void dumpArgs(const Interpreter& interpreter, GuestMemory& memory, const ObjCBridge* bridge) {
    const CpuState& c = interpreter.cpu();
    for (int i = 0; i < 4; ++i) {
        uint32_t v = c.r[i];
        printf("      r%d = %#010x", i, v);
        if (Loader::isTrap(v)) printf("   [import trap]");
        else if (bridge && ObjCBridge::isHandle(v)) {
            std::string d = bridge->describe(v);
            printf("   [handle] %s", d.c_str());
        }
        else if (memory.isMapped(v)) {
            // Show it as a C string when the bytes look like one; ObjC
            // selectors are plain char* and make the check worthwhile.
            const char* p = reinterpret_cast<const char*>(memory.host(v));
            bool printable = true;
            size_t n = 0;
            for (; n < 32 && p[n]; ++n)
                if (p[n] < 0x20 || p[n] > 0x7e) { printable = false; break; }
            if (printable && n > 1) printf("   \"%.*s\"", (int)n, p);
        }
        printf("\n");
    }
}

void describeStop(const Interpreter& interpreter, const Loader& loader, StopReason r) {
    printf("    stopped: \033[33m%s\033[0m at %#x after %llu steps\n",
           stopReasonName(r), interpreter.stopPc(),
           static_cast<unsigned long long>(interpreter.steps()));
    if (r == StopReason::ImportTrap) {
        uint32_t idx = interpreter.stopImport();
        if (idx < loader.imports().size()) {
            const Import& imp = loader.imports()[idx];
            printf("      -> %s  (%s)\n", imp.symbol.c_str(), imp.library.c_str());
        }
    } else if (r == StopReason::MemoryFault) {
        printf("      -> faulting guest address %#x%s\n", interpreter.faultAddr(),
               nullPoisonNote(interpreter.faultAddr()));
    } else if (const Record* in = interpreter.stopRecord()) {
        printf("      -> %s  rd=%d rn=%d rm=%d imm=%#x\n", irOpName(in->op), in->rd,
               in->rn, in->rm, in->imm);
    }
}

// Runs each __mod_init_func entry far enough to see where it goes. These are
// C++ static constructors, so they exercise the loader, the IR and the
// interpreter together on real code before anything else is wired up.
void runInitialisers(const Image& img, GuestMemory& memory, const Loader& loader,
                     uint64_t budget, bool trace) {
    std::map<std::string, int> reasons;
    std::map<std::string, int> missing_imports;
    uint64_t total_steps = 0;
    int completed = 0;
    uint64_t stub_hops = 0, stub_instructions = 0;

    for (uint32_t i = 0; i < img.initialiserCount(); ++i) {
        uint32_t fn = img.initialisers()[i];
        Interpreter interpreter(img, memory, loader);
        interpreter.setTrace(trace);
        interpreter.cpu().sp() = kInitialSp;
        StopReason r = interpreter.call(fn, {}, budget);
        total_steps += interpreter.steps();
        stub_hops += interpreter.stubsTaken();
        stub_instructions += interpreter.stubInstructionsSaved();
        reasons[stopReasonName(r)]++;
        if (r == StopReason::Returned) completed++;
        if (r == StopReason::ImportTrap) {
            uint32_t idx = interpreter.stopImport();
            if (idx < loader.imports().size())
                missing_imports[loader.imports()[idx].symbol]++;
        }
        if (i < 6 || r == StopReason::Returned) {
            printf("  [%2u] %#010x  ", i, fn & ~1u);
            printf("%-22s %6llu steps\n", stopReasonName(r),
                   static_cast<unsigned long long>(interpreter.steps()));
        }
    }
    printf("\n  %d/%u initialisers ran to completion, %llu instructions total\n",
           completed, img.initialiserCount(),
           static_cast<unsigned long long>(total_steps));
    if (const uint64_t hops = stub_hops) {
        // Three instructions each, on the way into an import call. See
        // Interpreter::addStubs.
        printf("  %llu import stubs answered from their pointer (%llu "
               "instructions not run)\n",
               static_cast<unsigned long long>(hops),
               static_cast<unsigned long long>(stub_instructions));
    }
    printf("  outcomes:");
    for (const auto& [name, n] : reasons) printf("  %s x%d", name.c_str(), n);
    printf("\n");
    if (!missing_imports.empty()) {
        printf("  first imports needed:\n");
        int shown = 0;
        for (const auto& [sym, n] : missing_imports) {
            printf("    %-40s x%d\n", sym.c_str(), n);
            if (++shown == 8) break;
        }
    }
}

// The guest functions --bench-mix calls, and the probes that run a guest's
// own code rather than code written here: what the file --mix names says.
// They are an app's own -- a profile of it, IOS32_PC_PROFILE while it ran for
// real, read back with --pc-profile below -- so none is written here. The
// caller hands them over, and an arm that runs them, asked without them,
// says what it needs and stops.
//
// A line of the file is
//
//     ADDRESS CALLS [PART...] [-- WHY]
//
// ADDRESS with the Thumb bit, as the image's function table has it, and CALLS
// the number of calls that gives the function the share of a real run it
// held: its measured share divided by what one call costs, so that the mix
// comes out weighted the way the app runs rather than the way any one routine
// does. A # starts a comment. A PART is what a probe runs the function as:
//
//   trap-dense    one that calls into the bridge every few dozen instructions
//                 -- --parallel's trap-dense load and --bridge's polling
//                 callback, in the order the file has them;
//   compute-only  one that runs hundreds of instructions, calls nothing and
//                 compiles whole -- --parallel's compute-only load,
//                 --bridge's computing callback, and the function
//                 --jit-sessions and --jit-standins hold their JITs to;
//   paeth         PNG's Paeth predictor: three integers in, and whichever is
//                 nearest a + b - c out -- --gen's guest callee.
//
// WHY, after "--", says the function is one that two runs of one engine
// differ on when its imports are served, and why: --jit-slices does not run
// it that way, and --bench-jit says so beside its differential.
//
// A mix is a subset of its profile. A function reached from this host gets a
// zeroed scratch struct rather than the state the app spent its launch
// building, so the ones that walk a real object graph either fault at once or
// never terminate, and are left out. What is left is to land the numbers that
// decide an optimisation -- how much of what runs writes NZCV, how much is
// Thumb -- within a few points of the profile's, which a single function
// benchmarked alone does not: one function is its own instruction stream.
enum MixPart : unsigned {
    kMixTrapDense = 1u << 0,
    kMixComputeOnly = 1u << 1,
    kMixPaeth = 1u << 2,
};

struct MixEntry {
    uint32_t addr;    // thumb bit included, as in the image's function table
    uint32_t iters;
    unsigned parts;   // MixPart
    std::string why;  // why two runs of one engine differ on it, its imports served; or nothing
};

// What --mix read; nothing where it was not given.
std::vector<MixEntry> theMix;

// The mix's functions that play `part`, in the file's order; with no part,
// all of them.
std::vector<uint32_t> mixOf(unsigned part = 0) {
    std::vector<uint32_t> out;
    for (const MixEntry& e : theMix)
        if (!part || (e.parts & part)) out.push_back(e.addr);
    return out;
}

// The file --mix names, read into `out`; false with what is wrong, and where,
// in `err`.
bool readMix(const char* path, std::vector<MixEntry>* out, std::string* err) {
    FILE* f = fopen(path, "r");
    if (!f) {
        *err = std::string(path) + ": " + strerror(errno);
        return false;
    }
    std::vector<MixEntry> read;
    char buf[1024];
    int n = 0;
    bool good = true;
    auto refuse = [&](const std::string& why) {
        *err = std::string(path) + ":" + std::to_string(n) + ": " + why;
        good = false;
    };
    while (good && fgets(buf, sizeof buf, f)) {
        ++n;
        std::string line(buf);
        if (line.empty() || line.back() != '\n') {
            if (!feof(f)) { refuse("a line longer than " + std::to_string(sizeof buf - 2) + " characters"); break; }
        }
        if (const size_t hash = line.find('#'); hash != std::string::npos) line.erase(hash);
        std::string why;
        if (const size_t dash = line.find(" --"); dash != std::string::npos) {
            why = line.substr(dash + 3);
            line.erase(dash);
            const size_t a = why.find_first_not_of(" \t\r\n");
            const size_t b = why.find_last_not_of(" \t\r\n");
            why = a == std::string::npos ? std::string() : why.substr(a, b - a + 1);
            if (why.empty()) { refuse("\"--\" says why, and nothing follows it"); break; }
        }
        std::vector<std::string> words;
        for (size_t at = 0;;) {
            at = line.find_first_not_of(" \t\r\n", at);
            if (at == std::string::npos) break;
            const size_t end = line.find_first_of(" \t\r\n", at);
            words.push_back(line.substr(at, end - at));
            at = end;
        }
        if (words.empty()) {
            if (!why.empty()) refuse("a why with no function");
            continue;
        }
        if (words.size() < 2) { refuse("ADDRESS CALLS [PART...] [-- WHY], and this has no CALLS"); break; }
        auto number = [](const std::string& w, unsigned long* v) {
            char* end = nullptr;
            errno = 0;
            *v = strtoul(w.c_str(), &end, 0);
            return !w.empty() && *end == '\0' && errno == 0 && *v <= UINT32_MAX && w[0] != '-';
        };
        unsigned long addr = 0, calls = 0;
        if (!number(words[0], &addr) || !addr) { refuse(words[0] + " is no address"); break; }
        if (!number(words[1], &calls) || !calls) { refuse(words[1] + " is no number of calls"); break; }
        MixEntry e{static_cast<uint32_t>(addr), static_cast<uint32_t>(calls), 0, why};
        for (size_t w = 2; w < words.size() && good; ++w) {
            if (words[w] == "trap-dense") e.parts |= kMixTrapDense;
            else if (words[w] == "compute-only") e.parts |= kMixComputeOnly;
            else if (words[w] == "paeth") e.parts |= kMixPaeth;
            else refuse(words[w] + " is no part: trap-dense, compute-only or paeth");
        }
        read.push_back(e);
    }
    fclose(f);
    if (good && read.empty()) {
        *err = std::string(path) + ": no functions";
        good = false;
    }
    if (good) *out = std::move(read);
    return good;
}

// An arm that runs what the mix holds, asked without it: what it needs, said,
// and 2.
int needsMix(const char* arm, const char* what) {
    fprintf(stderr, "m32run: %s needs %s: --mix FILE, a guest's own functions a line "
                    "(ADDRESS CALLS [PART...] [-- WHY]; see MixEntry in core/host/m32run.cpp)\n",
            arm, what);
    return 2;
}

constexpr uint32_t kMixScratch = 0x50040000u;
constexpr uint32_t kMixScratchSize = 1u << 16;

// --pc-profile <dump>[ <later-dump>] reads what IOS32_PC_PROFILE wrote while the app
// ran for real and says what that run was made of. Two dumps subtract, which
// is the only way to read a window of play clear of the launch in front of it:
// the counts are cumulative and each snapshot is a whole-array copy.
//
// A mix file is one guest's, derived this way; nothing about it generalises
// to another app, and the difference is not small. This exists so
// the derivation is a command rather than an afternoon, because the first
// question about any new app is which of its own functions a frame is made of.
//
// Three things come out of one dump. Where the instructions go, by function --
// what a mix table is built from. What the opcode stream actually is, which is
// what decides whether an optimisation aimed at one form is aimed at anything.
// And how much of that stream the JIT emitter covers *dynamically*: static
// coverage counts an image's instructions once each, and an interpreter runs
// the hot ones a million times, so the two numbers answer different questions
// and only the second one prices a JIT.
//
// The last of those needs one more thing than a percentage. A declined form
// ends the block it is in, so what a JIT is worth here depends less on how
// many instructions are refused than on how far apart they are: the run
// lengths between refusals are the block sizes the emitter would get, and a
// mean of four says the dispatch loop would cost more than the compiled code
// saves. Measured over the executed stream in the guest's own address order,
// which is what a basic block is.
// What an arm that is the JIT's answers in the binary that has none.
int noJitHere(const char* arm) {
    fprintf(stderr, "m32run: %s is the JIT's, and this binary is built without it: "
                    "make build/m32run-jit\n", arm);
    return 2;
}

int pcProfileReport(const Image& img, const std::vector<std::string>& files) {
    const uint32_t n_code = img.header().n_code;
    std::vector<uint64_t> counts(n_code, 0);
    auto read = [&](const std::string& path, int sign) -> bool {
        FILE* f = fopen(path.c_str(), "r");
        if (!f) { fprintf(stderr, "error: cannot open %s\n", path.c_str()); return false; }
        char line[256];
        while (fgets(line, sizeof line, f)) {
            if (line[0] == '#') continue;
            unsigned long idx; unsigned long long n;
            if (sscanf(line, "%lu %llu", &idx, &n) != 2) continue;
            if (idx < n_code) counts[idx] += sign * (int64_t)n;
        }
        fclose(f);
        return true;
    };
    // The later dump first and negated, so the earlier one subtracts from it.
    if (!read(files.back(), +1)) return 1;
    if (files.size() > 1 && !read(files.front(), -1)) return 1;

    uint64_t total = 0;
    for (uint32_t i = 0; i < n_code; ++i) total += counts[i];
    hdr("pc_profile");
    printf("  %s%s%s: %llu instructions executed over %u IR records\n",
           files.front().c_str(), files.size() > 1 ? " -> " : "",
           files.size() > 1 ? files.back().c_str() : "",
           (unsigned long long)total, n_code);
    if (!total) { printf("  nothing ran in this window\n"); return 0; }

    // Record index -> the guest address it was lowered from, by inverting the
    // pcmap. Several halfword slots name one record; the lowest is its start.
    std::vector<uint32_t> addr_of(n_code, 0);
    const uint32_t* pm = img.pcmap();
    for (uint32_t slot = img.header().n_pcmap; slot-- > 0;) {
        const uint32_t r = pm[slot];
        if (r < n_code) addr_of[r] = img.header().pcmap_base + slot * 2;
    }

    // Which function each executed record belongs to: the last function start
    // at or below its address. The table carries the Thumb bit in bit 0.
    std::vector<uint32_t> starts;
    starts.reserve(img.functionCount());
    for (uint32_t i = 0; i < img.functionCount(); ++i)
        starts.push_back(img.functionStarts()[i] & ~1u);
    std::sort(starts.begin(), starts.end());

    std::map<uint32_t, uint64_t> by_fn;
    std::vector<uint64_t> by_op(OP_COUNT, 0);
    uint64_t covered = 0;
    for (uint32_t i = 0; i < n_code; ++i) {
        const uint64_t n = counts[i];
        if (!n) continue;
        by_op[img.code()[i].op] += n;
#if IOS32_JIT
        if (Jit::implemented(img.code()[i].op)) covered += n;
#endif
        const uint32_t a = addr_of[i];
        auto it = std::upper_bound(starts.begin(), starts.end(), a);
        by_fn[it == starts.begin() ? 0 : *(it - 1)] += n;
    }

    printf("\n  where the instructions go, by function:\n");
    std::vector<std::pair<uint64_t, uint32_t>> fns;
    for (const auto& [a, n] : by_fn) fns.push_back({n, a});
    std::sort(fns.rbegin(), fns.rend());
    double cum = 0;
    for (size_t i = 0; i < fns.size() && i < 30; ++i) {
        const double share = 100.0 * fns[i].first / total;
        cum += share;
        printf("    %#010x  %6.2f%%  (%6.2f%% cumulative)  %llu\n", fns[i].second,
               share, cum, (unsigned long long)fns[i].first);
    }
    printf("    %zu functions ran at all\n", fns.size());

    printf("\n  opcode mix of what ran:\n    ");
    std::vector<std::pair<uint64_t, uint16_t>> ops;
    for (uint16_t o = 0; o < OP_COUNT; ++o)
        if (by_op[o]) ops.push_back({by_op[o], o});
    std::sort(ops.rbegin(), ops.rend());
    for (size_t i = 0; i < ops.size() && i < 20; ++i)
        printf("%s %.1f%% ", irOpName(ops[i].second), 100.0 * ops[i].first / total);
    printf("\n    %zu distinct opcodes ran\n", ops.size());

#if IOS32_JIT
    // The JIT's dynamic coverage, and the run lengths it would compile.
    printf("\n  jit emitter over what ran: %.1f%% of executed instructions "
           "(%d opcodes of %d implemented)\n",
           100.0 * covered / total, [] {
               int k = 0;
               for (uint16_t o = 0; o < OP_COUNT; ++o) if (Jit::implemented(o)) ++k;
               return k;
           }(), (int)OP_COUNT);
    printf("    declined, by executed count:");
    int shown = 0;
    for (size_t i = 0; i < ops.size() && shown < 12; ++i) {
        if (Jit::implemented(ops[i].second)) continue;
        printf(" %s %.2f%%", irOpName(ops[i].second),
               100.0 * ops[i].first / total);
        ++shown;
    }
    printf("\n");

    // How long the blocks would be, which is the question a coverage
    // percentage cannot answer. A block ends at a branch in any engine; what
    // the emitter's gaps cost on top of that is the blocks a declined form
    // splits in two, and the only way to see it is to measure the same stream
    // both ways. Both are static lengths -- a block holds each record once --
    // weighted by how often the stretch actually ran, so a cold run of two
    // hundred does not outvote the hot one of six.
    //
    // Walked in index order over linearNext(), which is the image's own record
    // of address adjacency; sorting by address would join records either side
    // of a hole in __text into one imaginary block.
    auto blockLengths = [&](bool stop_at_declined, const char* what) {
        uint64_t weighted_len = 0, weighted_instructions = 0;
        uint64_t hist[6] = {};  // 1, 2-3, 4-7, 8-15, 16-63, 64+
        uint32_t len = 0;
        uint64_t instructions = 0;
        auto close = [&] {
            if (len) {
                const int b = len == 1 ? 0 : len < 4 ? 1 : len < 8 ? 2
                              : len < 16 ? 3 : len < 64 ? 4 : 5;
                hist[b] += instructions;
                weighted_len += (uint64_t)len * instructions;
                weighted_instructions += instructions;
            }
            len = 0;
            instructions = 0;
        };
        for (uint32_t i = 0; i < n_code; ++i) {
            const Record& in = img.code()[i];
            const bool declined = !Jit::implemented(in.op);
            if (stop_at_declined && declined) { close(); continue; }
            if (counts[i]) { ++len; instructions += counts[i]; }
            // The same five forms the emitter treats as terminators, plus the
            // two Thumb compare-and-branches.
            const bool branch =
                in.op == OP_B || in.op == OP_BX || in.op == OP_BL ||
                in.op == OP_BLX_IMM || in.op == OP_BLX_REG ||
                in.op == OP_CBZ || in.op == OP_CBNZ;
            const bool ends = branch ||
                              !(img.linearNext()[i >> 3] & (1u << (i & 7)));
            if (ends) close();
        }
        close();
        printf("    %-28s %6.1f records a block, weighted by how often it ran; "
               "by length:",
               what, weighted_instructions ? (double)weighted_len / weighted_instructions : 0.0);
        static const char* const names[6] = {"1", "2-3", "4-7",
                                             "8-15", "16-63", "64+"};
        for (int b = 0; b < 6; ++b)
            printf("  %s %.0f%%", names[b],
                   weighted_instructions ? 100.0 * hist[b] / weighted_instructions : 0.0);
        printf("\n");
    };
    blockLengths(false, "branches only:");
    blockLengths(true, "and the declined forms:");
#else
    (void)covered;
    printf("\n  the jit emitter's share of what ran is build/m32run-jit's to say: this "
           "binary has no JIT\n");
#endif
    return 0;
}

// The image builder that will run on the phone, driven from the command line
// so its output can be diffed against tools/m32/image.py's without a simulator
// in sight. That diff is the only check there is on it: the Python is the
// reference implementation, and agreeing with it byte for byte is what says
// the port of the loader, the binds and the payloads is right.
struct StderrProgress {
    // Redrawn in place, so only when there is a terminal to redraw on: the
    // tests capture this stream and compare what a rejection says.
    bool tty = isatty(fileno(stderr));

    static void told(void* ctx, const uint8_t* stage, size_t len, float fraction) noexcept {
        if (!static_cast<StderrProgress*>(ctx)->tty) return;
        fprintf(stderr, "\r\033[2K  %.*s %3.0f%%", int(len), reinterpret_cast<const char*>(stage),
                fraction * 100.0f);
        fflush(stderr);
    }
};

int buildImageMain(const char* macho_path, const char* out_path) {
    FILE* fh = fopen(macho_path, "rb");
    if (!fh) {
        fprintf(stderr, "open %s: %s\n", macho_path, strerror(errno));
        return 1;
    }
    fseek(fh, 0, SEEK_END);
    long n = ftell(fh);
    fseek(fh, 0, SEEK_SET);
    std::vector<uint8_t> buf(n > 0 ? static_cast<size_t>(n) : 0);
    size_t got = buf.empty() ? 0 : fread(buf.data(), 1, buf.size(), fh);
    fclose(fh);
    if (got != buf.size()) {
        fprintf(stderr, "read %s: short read\n", macho_path);
        return 1;
    }

    StderrProgress progress;
    const Ios32ImageBuild* built =
        ios32_image_build(buf.data(), buf.size(), out_path, &StderrProgress::told, &progress);
    if (progress.tty) fprintf(stderr, "\r\033[2K");
    if (built->status != 0) {
        fprintf(stderr, "\033[31mbuild-image failed:\033[0m %.*s\n", int(built->error.len),
                reinterpret_cast<const char*>(built->error.ptr));
        ios32_image_build_free(built);
        return 1;
    }
    ios32_image_build_free(built);
    printf("wrote %s\n", out_path);
    return 0;
}

// The .ipa unpacker, driven from the command line for the same reason the
// image builder is: what it has to get right -- an entry that would be written
// outside the destination, a zip64 header, a truncated stream -- is a property
// of archives that can be built here and compared against Python's zipfile,
// with no phone and no Files app in it. The refusal is printed by the name the
// extractor gives it, which is what tests/run_tests.py asks by, and so is each
// member that was installed damaged, a line apiece after the bundle's.
int unzipMain(const char* ipa_path, const char* dest_dir) {
    if (mkdir(dest_dir, 0755) != 0 && errno != EEXIST) {
        fprintf(stderr, "mkdir %s: %s\n", dest_dir, strerror(errno));
        return 1;
    }
    const Ios32UnzipResult* r = ios32_unzip_extract(ipa_path, dest_dir, nullptr, nullptr);
    if (r->status != IOS32_UNZIP_OK) {
        fprintf(stderr, "\033[31munzip failed:\033[0m %s %s\n",
                ios32_unzip_status_name(r->status), r->detail.text);
        ios32_unzip_result_free(r);
        return 1;
    }
    printf("extracted %s\n", r->name.text);
    for (size_t i = 0; i < r->damaged_count; ++i) printf("damaged %s\n", r->damaged[i].text);
    for (size_t i = 0; i < r->shadowed_count; ++i) printf("shadowed %s\n", r->shadowed[i].text);
    ios32_unzip_result_free(r);
    return 0;
}

#include "m32run/unzip_diff.cpp"

// Where images are mapped as one launch follows another. See ImageRoom in
// image.cpp, which this drives through the order a launcher meets: an image
// opened, given back, and the next one opened.
//
// A large image is why. On the phone one was launched after five sessions of
// other apps in one process and could not be mapped -- a 159 MB image needs one
// run of address space that long, and a phone has little enough left once the
// guest's own 4 GiB is reserved that what the sessions before had taken was the
// difference. The room is the answer: the range an image was given is kept when
// it goes, and the next image goes back into it.
//
// The lines below are facts about the mapping, not timings, so the test can
// hold them exactly: whether each image went into the room, whether it landed
// at the address the earlier one had, and how much is being kept.
int imageRoomMain(const char* small_path, const char* big_path, bool hemmed) {
    std::string err;
    auto open = [&](const char* path) -> std::unique_ptr<Image> {
        auto img = std::make_unique<Image>();
        if (!img->open(path, &err)) {
            fprintf(stderr, "error: %s\n", err.c_str());
            return nullptr;
        }
        return img;
    };
    auto say = [](const char* what, const std::string& v) {
        printf("  %-38s %s\n", what, v.c_str());
    };
    auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
    auto mb = [](uint64_t bytes) { return std::to_string(bytes >> 20) + " MB"; };
    hdr("image room");
    say("kept before any image", mb(ios32::imageRoomBytes()));

    // The first image of a process has nothing to go back into.
    auto a = open(small_path);
    if (!a) return 1;
    say("small, first, in the room", yes(a->inRoom()));
    a.reset();
    say("kept once small is given back", mb(ios32::imageRoomBytes()));

    // A room too short for the next image is lengthened where it stands when
    // the address space beside it is free, and given up before that image is
    // mapped when it is not -- so the fresh mapping the image then needs has
    // the more to choose from. Which of the two a process gets is decided by
    // its neighbours, so each is set up rather than hoped for: --imageroom
    // makes sure the run after the room is free, and --imageroom-hemmed takes
    // both sides with mappings of its own. A hint that lands anywhere else is
    // not a neighbour, and the case says it was not set up.
    struct stat st {};
    if (stat(big_path, &st) != 0) return 1;
    const size_t page = static_cast<size_t>(getpagesize());
    const size_t big_whole =
        (static_cast<size_t>(st.st_size) + page - 1) & ~(page - 1);
    uint8_t* const room_at =
        static_cast<uint8_t*>(const_cast<void*>(ios32::imageRoomBase()));
    const size_t room_has = ios32::imageRoomBytes();
    const size_t extra = big_whole > room_has ? big_whole - room_has : 0;
    auto take = [&](uint8_t* where) -> bool {
        if (!room_at || !extra) return false;
        void* p = mmap(where, extra, PROT_NONE,
                       MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
        if (p == where) return true;
        if (p != MAP_FAILED) munmap(p, extra);
        return false;
    };
    const void* small_at = room_at;
    if (hemmed) {
        const bool after = take(room_at + room_has);
        const bool before = take(room_at - extra);
        say("both sides of the room taken", yes(after && before));
        auto b = open(big_path);
        if (!b) return 1;
        say("big, hemmed in, in the room", yes(b->inRoom()));
        say("kept while big is open", mb(ios32::imageRoomBytes()));
        b.reset();
        say("kept once big is given back", mb(ios32::imageRoomBytes()));
        if (after) munmap(room_at + room_has, extra);
        if (before) munmap(room_at - extra, extra);
        return 0;
    }
    // Free after the room: taken and given straight back, which on one thread
    // with nothing allocating between is as good as a promise.
    const bool free_after = take(room_at + room_has);
    if (free_after) munmap(room_at + room_has, extra);
    say("the run after the room is free", yes(free_after));
    auto b = open(big_path);
    if (!b) return 1;
    const void* big_at = &b->header();
    say("big, after small, in the room", yes(b->inRoom()));
    say("big, after small, where small was", yes(big_at == small_at));
    say("kept while big is open", mb(ios32::imageRoomBytes()));
    b.reset();
    say("kept once big is given back", mb(ios32::imageRoomBytes()));

    // And the next goes back where the last one was. This is the case the
    // phone needed: whatever the sessions between have taken, the range the
    // largest image had is still there for the next.
    auto c = open(small_path);
    if (!c) return 1;
    say("small again, in the room", yes(c->inRoom()));
    say("small again, where big was", yes(&c->header() == big_at));
    // A second image while the first holds the room finds space of its own,
    // exactly as every image did before there was a room.
    auto d = open(small_path);
    if (!d) return 1;
    say("a second while the room is held", yes(d->inRoom()));
    d.reset();
    c.reset();
    say("kept once both are given back", mb(ios32::imageRoomBytes()));

    auto e = open(big_path);
    if (!e) return 1;
    say("big again, in the room", yes(e->inRoom()));
    say("big again, where it was", yes(&e->header() == big_at));
    e.reset();
    say("kept at the end", mb(ios32::imageRoomBytes()));
    return 0;
}

}  // namespace

#include "m32run/glsl_sets.cpp"
#include "m32run/glsl_diff.cpp"
#include "m32run/probe_machodiff.cpp"
#include "m32run/probe_guest_memory_bench.cpp"
#include "m32run/probe_guest_memory_diff.cpp"
#include "m32run/probe_interpreter_format.cpp"
#include "m32run/guest_encoder.cpp"
#include "m32run/probe_interpreter_diff.cpp"
#include "m32run/probe_interpreter_neon.cpp"
#include "m32run/probe_interpreter_integer.cpp"
#include "m32run/probe_guestframes.cpp"
#include "m32run/probe_fpwatch.cpp"
#include "m32run/probe_ownanswers.cpp"
#include "m32run/probe_lowerformat.cpp"
#include "m32run/probe_lowerdiff.cpp"
#if IOS32_JIT
#include "m32run/probe_jitdiff.cpp"
#include "m32run/probe_jitslices.cpp"
#include "m32run/probe_jitthreads.cpp"
#include "m32run/probe_jitsessions.cpp"
#include "m32run/probe_jitfaults.cpp"
#include "m32run/probe_jitstandins.cpp"
#include "m32run/probe_jitlinks.cpp"
#include "m32run/probe_jitfences.cpp"
#endif
#if IOS32_JIT
#include "m32run/probe_standinloop.cpp"
#include "m32run/probe_importloop.cpp"
#endif
#include "m32run/probe_fpcrboundary.cpp"
#include "m32run/probe_devicehelpers.cpp"
#include "m32run/probe_devicedirs.cpp"
#include "m32run/probe_devicetime.cpp"
#include "m32run/probe_gksession.cpp"
#include "m32run/probe_cameraframes.cpp"
#include "m32run/probe_privacystandins.cpp"
#include "m32run/probe_importcases.cpp"
#include "m32run/probe_cgdevice.cpp"
#include "m32run/probe_audiodevice.cpp"
#include "m32run/probe_audiosession.cpp"
#include "m32run/probe_importfault.cpp"
#include "m32run/probe_aldiff.cpp"
#include "m32run/probe_alvisit.cpp"
#include "m32run/probe_alinterrupt.cpp"
#include "m32run/probe_alsound.cpp"
#include "m32run/probe_almix.cpp"

static int run(int argc, char** argv);

// Ends without taking anything down: a thread of the guest's may still be in
// the bridge, asleep or at work, and would be there when it is destroyed. So
// run()'s image, memory, loader and bridge are never destroyed either.
int main(int argc, char** argv) {
    const int code = run(argc, argv);
    fflush(nullptr);
    _exit(code);
}

static int run(int argc, char** argv) {
    // Checked before anything else because it takes a Mach-O where every other
    // invocation takes an .i32.
    if (argc >= 4 && !strcmp(argv[1], "--build-image")) {
        return buildImageMain(argv[2], argv[3]);
    }
    // --macho-frozen [fuzz] <macho> record | <record> | list <line>: the
    // Mach-O reader, and what it answers held to a record.
    if (argc >= 3 && !strcmp(argv[1], "--macho-frozen")) {
        return machoFrozenMain(argc, argv);
    }
    // --guest-memory-bench [RUNS [ROUNDS]]: what the guest window's four questions cost
    // on a window laid out as a session's is, with no page closed and with
    // some closed, and what mapping a session's regions and committing them
    // costs. See probe_guest_memory_bench.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--guest-memory-bench")) {
        return guestMemoryBenchMain(argc, argv);
    }
    // --guest-memory-diff [--tamper answer] <trace>...: what each IOS32_GUEST_MEMORY_TRACE file
    // says was done to a window, done to one, and whether it answers as the
    // file says it did. See probe_guest_memory_diff.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--guest-memory-diff")) {
        return guestMemoryDiffMain(argc, argv);
    }
    // --guest-memory-fuzz N SEED record | <record> | list <line>: N sequences of
    // changes made up from a seed, each made to one window, whose answers are
    // the record's lines (tests/frozen/guest_memory.txt).
    if (argc >= 3 && !strcmp(argv[1], "--guest-memory-fuzz")) {
        return guestMemoryFuzzMain(argc, argv);
    }
    // --interpreter-diff <mode> ...: the interpreter run an instruction at a time
    // and held to the record of what the C++ one answered. See
    // probe_interpreter_diff.cpp.
    // The three differentials hold records of execute()'s and of the
    // lowering and the JIT as they were made against it: they run with the
    // processor's answers execute()'s (ios32/cpu.h, setDeviceAnswers), and
    // check_the_processor_answers_as_the_iphone_did holds the iPhone's.
    if (argc >= 2 && (!strcmp(argv[1], "--interpreter-diff") || !strcmp(argv[1], "--jit-diff") ||
                      !strcmp(argv[1], "--lower-diff"))) {
        setDeviceAnswers(false);
    }
    if (argc >= 2 && !strcmp(argv[1], "--interpreter-diff")) {
        return interpreterDiffMain(argc, argv);
    }
    // --guest-frames JOB OUT: guest functions a file brings, called on what it
    // hands them, and what each left, by the interpreter and by the JIT. See
    // probe_guestframes.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--guest-frames")) {
        return guestframes::run(argc, argv);
    }
    // --fpwatch-births: the records IOS32_FPWATCH has something to say of,
    // through the door a guest's record goes through. See probe_fpwatch.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--fpwatch-births")) {
        return fpwatchprobe::run();
    }
    // --dh, --nfc: what the libc bridge answers by itself for CommonCrypto's
    // Diffie-Hellman and for ICU's normalisation to NFC, where it used to hand
    // the guest's call to a library of Apple's no header publishes, beside what
    // that library answers. See probe_ownanswers.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--dh")) {
        return ownanswers::dh();
    }
    if (argc >= 2 && !strcmp(argv[1], "--nfc")) {
        return ownanswers::nfc();
    }
    // --interpreter-format: the layout of the state the interpreter's two sides
    // share, as the Rust library has it and as the header does.
    if (argc >= 2 && !strcmp(argv[1], "--interpreter-format")) {
        return interpreterFormatMain(argc, argv);
    }
    // --jit-diff words|gen|fields|cases ...: the JIT's emitter held to its
    // record, by its words. See probe_jitdiff.cpp. The runs are `IMAGE
    // --jit-diff`.
    if (argc >= 2 && !strcmp(argv[1], "--jit-diff")) {
#if IOS32_JIT
        return jitDiffMain(argc, argv);
#else
        return noJitHere(argv[1]);
#endif
    }
    // --lower-diff <mode> ...: the same bytes through two lowerings, and every
    // record compared. See probe_lowerdiff.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--lower-diff")) {
        return lowerDiffMain(argc, argv);
    }
    // --lower-format: capstone's structures and numbers as the Rust lowering's
    // binding has them and as capstone's headers do, and a few decodes read
    // both ways. See probe_lowerformat.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--lower-format")) {
        return lowerFormatMain();
    }
    // --image-open <image> ...: what opening each image says. See
    // probe_machodiff.cpp.
    if (argc >= 3 && !strcmp(argv[1], "--image-open")) {
        return imageOpenMain(argc, argv);
    }
    // --image-pack <image> <packed>, --image-unpack <packed> <image>: the form
    // a device keeps an image in. See probe_machodiff.cpp.
    if (argc >= 4 && (!strcmp(argv[1], "--image-pack") || !strcmp(argv[1], "--image-unpack"))) {
        return imagePackMain(argv[2], argv[3], !strcmp(argv[1], "--image-pack"));
    }
    // --image-expanded <packed> <file>: what a packed image is expanded into,
    // and what becomes of it. See probe_machodiff.cpp.
    if (argc >= 4 && !strcmp(argv[1], "--image-expanded")) {
        return imageExpandedMain(argv[2], argv[3]);
    }
    // --image-format: the .i32 format's numbers as the Rust library has them
    // and as the C++ does.
    if (argc >= 2 && !strcmp(argv[1], "--image-format")) {
        return imageFormatMain();
    }
    // --image-of <image> <macho> ...: whether the image's header is of each
    // executable -- the slice the converter picks, its entry and the span of
    // its segments -- "its own" or "another's". What the launcher asks of an
    // image with no record of its source; see ios32_image_header_is_of.
    if (argc >= 4 && !strcmp(argv[1], "--image-of")) {
        ImageHeader hdr;
        FILE* f = fopen(argv[2], "rb");
        // A packed image's is behind the packed one.
        const bool read = f && fread(&hdr, sizeof hdr, 1, f) == 1 &&
                          (memcmp(hdr.magic, "IOS32PAK", 8) != 0 ||
                           (fseek(f, offsetof(PackedImageHeader, image), SEEK_SET) == 0 &&
                            fread(&hdr, sizeof hdr, 1, f) == 1));
        if (f) fclose(f);
        if (!read) {
            fprintf(stderr, "error: cannot read an image header from %s\n", argv[2]);
            return 1;
        }
        for (int i = 3; i < argc; ++i) {
            std::vector<uint8_t> macho;
            if (FILE* m = fopen(argv[i], "rb")) {
                uint8_t buf[1 << 16];
                for (size_t got; (got = fread(buf, 1, sizeof buf, m)) > 0;)
                    macho.insert(macho.end(), buf, buf + got);
                fclose(m);
            }
            printf("%s\t%s\n", argv[i],
                   ios32_image_header_is_of(hdr.cpu_subtype, hdr.entry, hdr.vm_base, hdr.vm_size,
                                            macho.data(), macho.size())
                       ? "its own" : "another's");
        }
        return 0;
    }
    // ...and this one takes the hex bytes of one instruction, `thumb` or
    // `arm`, and prints the record this side lowers it to: the C++ half of a
    // check whose Python half is ir.lower on the same bytes. An image build
    // compares the two only on what the staged apps happen to contain. A
    // fourth argument, in hex, is the address the instruction sits at: a
    // pc-relative one folds differently two bytes past a word.
    if (argc >= 4 && !strcmp(argv[1], "--lower-bytes")) {
        std::vector<uint8_t> bytes;
        for (const char* p = argv[2]; p[0] && p[1]; p += 2) {
            unsigned v = 0;
            if (sscanf(p, "%2x", &v) != 1) return 1;
            bytes.push_back(static_cast<uint8_t>(v));
        }
        Record rec{};
        const bool thumb = strcmp(argv[3], "arm") != 0;
        const bool decoded =
            argc >= 5 ? lowerRun(bytes.data(), bytes.size(),
                                 static_cast<uint32_t>(strtoul(argv[4], nullptr, 16)), thumb,
                                 &rec, 1) == 1
                      : lowerRun(bytes.data(), bytes.size(), 0x1000, thumb, &rec, 1) == 1;
        if (!decoded) {
            fprintf(stderr, "error: nothing decodes there\n");
            return 1;
        }
        printf("op %u rd %u rn %u rm %u rs %u imm 0x%x shift %u/%u flags 0x%x\n", rec.op,
               rec.rd, rec.rn, rec.rm, rec.rs, rec.imm, rec.shift_type, rec.shift_amt,
               rec.flags);
        return 0;
    }
    // --rust: the Rust core this binary links, by the library's own word
    // against the number the headers were written for. There is nothing to
    // say of which parts run in it: every part that moved does, and nothing
    // chooses.
    if (argc >= 2 && !strcmp(argv[1], "--rust")) {
        printf("rust core ABI %u, headers %u\n", ios32_rust_abi_version(), IOS32_RUST_ABI_VERSION);
        return ios32_rust_abi_version() == IOS32_RUST_ABI_VERSION ? 0 : 1;
    }
    // ...and this one takes an .ipa, which is the file the Mach-O above comes
    // out of.
    if (argc >= 4 && !strcmp(argv[1], "--unzip")) {
        return unzipMain(argv[2], argv[3]);
    }
    // --unzip-frozen <directory | ipa> record | <record> | list <line>: what
    // the reader left of each archive, held to a record. See
    // core/host/m32run/unzip_diff.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--unzip-frozen")) {
        return unzipFrozenMain(argc - 2, argv + 2);
    }
    // ...and this one takes two images, a smaller and a larger, and runs no
    // guest: it is about where an image is mapped, which a launcher running
    // one app after another decides once per launch. See ImageRoom.
    if (argc >= 4 && !strcmp(argv[1], "--imageroom")) {
        return imageRoomMain(argv[2], argv[3], /*hemmed=*/false);
    }
    if (argc >= 4 && !strcmp(argv[1], "--imageroom-hemmed")) {
        return imageRoomMain(argv[2], argv[3], /*hemmed=*/true);
    }
    // ...and this one takes two ordinary files and no guest at all. The
    // stb_image stand-in rests on one inflate, and the only way to know that
    // inflate is right is to compare it against another implementation of RFC
    // 1951 that shares nothing with it -- which the test suite has, in
    // Python. Reading the guest's data is what the stand-in does; getting the
    // bytes out of it is what this checks. See ios32/standins.h.
    if (argc >= 4 && !strcmp(argv[1], "--inflate")) {
        FILE* in = fopen(argv[2], "rb");
        if (!in) { fprintf(stderr, "open %s\n", argv[2]); return 1; }
        std::vector<uint8_t> data;
        uint8_t buf[65536];
        size_t got;
        while ((got = fread(buf, 1, sizeof buf, in)) > 0)
            data.insert(data.end(), buf, buf + got);
        fclose(in);
        std::vector<uint8_t> out;
        const char* why = "";
        if (!ios32::standinInflate(data.data(), data.size(), out, &why)) {
            fprintf(stderr, "inflate: %s\n", why);
            return 2;
        }
        FILE* o = fopen(argv[3], "wb");
        if (!o) { fprintf(stderr, "create %s\n", argv[3]); return 1; }
        if (!out.empty()) fwrite(out.data(), 1, out.size(), o);
        fclose(o);
        printf("%zu -> %zu\n", data.size(), out.size());
        return 0;
    }
    // ...and this one takes no file at all. Whether a method encoding gets a
    // trampoline is decided entirely by the string, so the encodings a real
    // app was seen to refuse can be checked here rather than on a phone.
    // The Web SQL a page in a web view is given, run in JavaScriptCore; see
    // core/host/websql_probe.mm. A directory for the databases, then scripts.
    if (argc >= 4 && !strcmp(argv[1], "--websql-js")) {
        return ios32WebSqlScriptProbe(argc, argv);
    }
    // The StoreKit a guest is answered with, asked for products and paid; see
    // core/host/storekit_probe.mm.
    if (argc >= 2 && !strcmp(argv[1], "--storekit")) {
        return ios32StoreKitProbe();
    }
    if (argc >= 3 && !strcmp(argv[1], "--storekit-app")) {
        return ios32StoreKitAppProbe(argv[2]);
    }
    // An NSCalendar as iPhone OS 2 archived one, decoded through the class a
    // nib's unarchiver is given in NSCalendar's place; see
    // core/host/calendar_probe.mm.
    if (argc >= 2 && !strcmp(argv[1], "--archivedcalendar")) {
        return ios32ArchivedCalendarProbe();
    }
    // The classes the bridge finds through what the SDK publishes, beside the
    // classes of the names it no longer asks for; and CoreFoundation's two
    // byte hashes as the bridge computes them, beside CoreFoundation's own.
    // See core/host/public_api_probe.mm.
    if (argc >= 2 && !strcmp(argv[1], "--runtime-classes")) {
        return ios32RuntimeClassesProbe();
    }
    if (argc >= 2 && !strcmp(argv[1], "--cf-hash")) {
        return ios32CfHashProbe(argc, argv);
    }
    // --written-constants SYMBOL...: the bytes bindSizedConstant writes for a
    // constant it does not read from the host, in hex as this host lays them
    // out, or "none" for a name that is not one. See writtenSizedConstant.
    if (argc >= 3 && !strcmp(argv[1], "--written-constants")) {
        for (int i = 2; i < argc; ++i) {
            const std::string bytes = ObjCBridge::writtenSizedConstant(argv[i]);
            std::string hex;
            for (unsigned char c : bytes) {
                static const char kDigits[] = "0123456789abcdef";
                hex += kDigits[c >> 4];
                hex += kDigits[c & 15];
            }
            printf("%s\t%s\n", argv[i], bytes.empty() ? "none" : hex.c_str());
        }
        return 0;
    }
    // ...and the host half alone: one JSON request a line, as the script
    // sends them, answered for an origin. --websql <dir> <origin> <json>...
    if (argc >= 5 && !strcmp(argv[1], "--websql")) {
        ios32::setWebSqlDirectory(argv[2]);
        for (int i = 4; i < argc; ++i)
            printf("%s\n", ios32::webSqlAnswer(argv[3], argv[i]).c_str());
        ios32::setWebSqlDirectory("");
        return 0;
    }
    // --ffshaders <dir>: the pair of every fixed-function variant word, as
    // files of the kind IOS32_GLSL_CORPUS keeps. See m32run/glsl_sets.cpp.
    if (argc >= 3 && !strcmp(argv[1], "--ffshaders")) {
        return ffShadersArm(argv[2]);
    }
    // --glsl-frozen <set> record | <record> | list <line>: the pairs of one
    // set through the one translator the switch chooses, held to a record.
    if (argc >= 2 && !strcmp(argv[1], "--glsl-frozen")) {
        return glslFrozenArm(argc, argv);
    }
    // --glsl-say <set>...: pairs through the GLSL translator, each answer
    // counted and on request printed. See m32run/glsl_diff.cpp.
    if (argc >= 2 && !strcmp(argv[1], "--glsl-say")) {
        return glslSayArm(argc, argv);
    }
    // --glkshaders <dir> <features>...: the two shaders a GLKBaseEffect draws
    // with for each features word (see ios32/glk_effect.h), written to
    // <dir>/<features>_vs.glsl and _fs.glsl for the translator to be run on.
    // The word is printed as asked and as the stand-in would key it.
    if (argc >= 4 && !strcmp(argv[1], "--glkshaders")) {
        mkdir(argv[2], 0755);
        for (int i = 3; i < argc; ++i) {
            const uint32_t asked = static_cast<uint32_t>(strtoul(argv[i], nullptr, 0));
            const uint32_t features = glkEffectCanonical(asked);
            std::string vs, fs;
            glkEffectShaderSource(features, &vs, &fs);
            const std::string stem = std::string(argv[2]) + "/" + std::to_string(features);
            const std::string* text[2] = {&vs, &fs};
            const char* suffix[2] = {"_vs.glsl", "_fs.glsl"};
            for (int k = 0; k < 2; ++k) {
                FILE* fp = fopen((stem + suffix[k]).c_str(), "w");
                if (!fp) {
                    fprintf(stderr, "error: cannot write %s%s\n", stem.c_str(), suffix[k]);
                    return 1;
                }
                fputs(text[k]->c_str(), fp);
                fclose(fp);
            }
            printf("%u\t%u\n", asked, features);
        }
        return 0;
    }
    if (argc >= 3 && !strcmp(argv[1], "--encoding")) {
        for (int i = 2; i < argc; ++i) {
            printf("%s\t%s\n", argv[i], describeEncoding(argv[i]).c_str());
        }
        return 0;
    }
    // ...nor this. Which selectors hand their caller a reference it owns is
    // decided by the name alone, and the guest's ledger is written from it.
    if (argc >= 3 && !strcmp(argv[1], "--family")) {
        for (int i = 2; i < argc; ++i) {
            printf("%s\t%s\t%s\t%s\n", argv[i], describeSelectorFamily(argv[i]),
                   followsCreateRule(argv[i]) ? "create" : "-", describeTypedRefcount(argv[i]));
        }
        return 0;
    }
    // --archived-view <w>x<h>@<screen w>x<screen h>/<sdk>/<bar|nobar>[/<word>...]
    // ...: the size a controller's view out of its nib is set to as it is
    // loaded, on the screen the guest is told (see fitArchivedViewToScreen),
    // "kept" when it is left as the nib made it. "bar" is a guest that shows
    // its status bar, "nobar" one that hides it; then "side" an upright screen
    // told to a guest that runs the long side across, "full" a controller that
    // wants full-screen layout, "off" one whose
    // autoresizesArchivedViewToFullSize is off, "child" one a container or a
    // popover sizes (see archivedViewBar, which IOS32_ARCHIVED_FRAME=0 answers
    // no for every view), "pinned" a view whose mask lets neither side follow.
    if (argc >= 3 && !strcmp(argv[1], "--archived-view")) {
        for (int i = 2; i < argc; ++i) {
            double w = 0, h = 0, sdk = 0;
            unsigned sw = 0, sh = 0;
            char said[8] = {0};
            int used = 0;
            bool ok = sscanf(argv[i], "%lfx%lf@%ux%u/%lf/%7[a-z]%n", &w, &h, &sw, &sh, &sdk, said,
                             &used) == 6 &&
                      (!strcmp(said, "bar") || !strcmp(said, "nobar"));
            bool side = false, full = false, resizes = true, child = false, pinned = false;
            for (const char* p = argv[i] + used; ok && *p;) {
                if (*p++ != '/') { ok = false; break; }
                const char* word_end = strchr(p, '/');
                const std::string word(p, word_end ? word_end - p : strlen(p));
                p += word.size();
                if (word == "side") side = true;
                else if (word == "pinned") pinned = true;
                else if (word == "full") full = true;
                else if (word == "off") resizes = false;
                else if (word == "child") child = true;
                else ok = false;
            }
            if (!ok) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const double bar = archivedViewBar(resizes, child, !strcmp(said, "bar"), full, sdk);
            const ArchivedViewSize fit = archivedViewSize(w, h, sw, sh, bar, side, pinned);
            if (fit.changed) printf("%s\t%.0fx%.0f\n", argv[i], fit.width, fit.height);
            else printf("%s\tkept\n", argv[i]);
        }
        return 0;
    }
    // --made-view <w>x<h>@<screen w>x<screen h>/<bar|nobar>[/full][/child]
    // ...: the size a controller's view that UIKit's own -loadView made is
    // given (see fitMadeViewToScreen), "kept" when it is left as UIKit made
    // it. "bar" is a guest that shows its status bar, "nobar" one that hides
    // it; then "full" a controller that wants full-screen layout, "child" one
    // a container or a popover sizes (see madeViewGrowth, which
    // IOS32_LOADVIEW_FRAME=0 answers no for every view).
    if (argc >= 3 && !strcmp(argv[1], "--made-view")) {
        for (int i = 2; i < argc; ++i) {
            // Whole points, read in base ten: "0x0" read as a double is a
            // hexadecimal nought.
            unsigned w = 0, h = 0, sw = 0, sh = 0;
            char said[8] = {0};
            int used = 0;
            bool ok = sscanf(argv[i], "%ux%u@%ux%u/%7[a-z]%n", &w, &h, &sw, &sh, said,
                             &used) == 5 &&
                      (!strcmp(said, "bar") || !strcmp(said, "nobar"));
            bool full = false, child = false;
            for (const char* p = argv[i] + used; ok && *p;) {
                if (*p++ != '/') { ok = false; break; }
                const char* word_end = strchr(p, '/');
                const std::string word(p, word_end ? word_end - p : strlen(p));
                p += word.size();
                if (word == "full" && !full) full = true;
                else if (word == "child" && !child) child = true;
                else ok = false;
            }
            if (!ok) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const MadeViewSize fit =
                madeViewSize(w, h, sw, sh, madeViewGrowth(child, !strcmp(said, "bar"), full));
            if (fit.changed) printf("%s\t%.0fx%.0f\n", argv[i], fit.width, fit.height);
            else printf("%s\tkept\n", argv[i]);
        }
        return 0;
    }
    // --plain-view <plain|own>/<sdk>/<upright|surface> ...: whether the view
    // UIKit made for a controller is given the upright screen the guest is
    // told -- "upright" -- or the surface's size, "surface": for a controller
    // of the framework's own class or of a class of the guest's, in a guest
    // built against that SDK, whose screen answers upright or as the surface
    // is. See aPlainControllersViewIsUpright.
    if (argc >= 3 && !strcmp(argv[1], "--plain-view")) {
        for (int i = 2; i < argc; ++i) {
            char cls[8] = {0}, screen[12] = {0};
            double sdk = 0;
            if (sscanf(argv[i], "%7[a-z]/%lf/%11[a-z]", cls, &sdk, screen) != 3 ||
                (strcmp(cls, "plain") && strcmp(cls, "own")) ||
                (strcmp(screen, "upright") && strcmp(screen, "surface"))) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   aPlainControllersViewIsUpright(!strcmp(cls, "plain"), sdk,
                                                  !strcmp(screen, "upright"))
                       ? "upright" : "surface");
        }
        return 0;
    }
    // --never-turned <plain|own>/<sdk> ...: whether a view controller is one
    // the UIKit of its guest's day never turned -- "never" -- or one whose
    // own answer decides, "asked": for a controller of the framework's own
    // class or of a class of the guest's, in a guest built against that SDK.
    // See aControllerUIKitNeverTurned.
    if (argc >= 3 && !strcmp(argv[1], "--never-turned")) {
        for (int i = 2; i < argc; ++i) {
            char cls[8] = {0};
            double sdk = 0;
            if (sscanf(argv[i], "%7[a-z]/%lf", cls, &sdk) != 2 ||
                (strcmp(cls, "plain") && strcmp(cls, "own"))) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   aControllerUIKitNeverTurned(!strcmp(cls, "plain"), sdk) ? "never" : "asked");
        }
        return 0;
    }
    // --left-upright <sdk>/<turned|none>/<own|held>/<accepts|refuses> ...:
    // whether a later controller's view is left upright in a landscape app
    // -- "upright" -- or "turned". See aLaterControllersViewIsLeftUpright.
    // And --left-upright at <quarter>/<w>x<h>/<x>,<y>,<w>,<h> ...: a place of
    // the upright window in the landscape one, and that one back again.
    if (argc >= 3 && !strcmp(argv[1], "--left-upright")) {
        const bool places = !strcmp(argv[2], "at");
        for (int i = places ? 3 : 2; i < argc; ++i) {
            double sdk = 0, w = 0, h = 0;
            int quarter = 0;
            UprightPlace p{0, 0, 0, 0};
            char one[8] = {0}, own[8] = {0}, says[8] = {0};
            if (places && sscanf(argv[i], "%d/%lfx%lf/%lf,%lf,%lf,%lf", &quarter, &w, &h, &p.x,
                                 &p.y, &p.w, &p.h) == 7) {
                const UprightPlace there = placeInATurnedWindow(p, quarter, w, h);
                const UprightPlace back = placeInTheUprightWindow(there, quarter, w, h);
                printf("%s\t%g,%g,%g,%g\t%g,%g,%g,%g\n", argv[i], there.x, there.y, there.w,
                       there.h, back.x, back.y, back.w, back.h);
            } else if (!places && sscanf(argv[i], "%lf/%7[a-z]/%7[a-z]/%7[a-z]", &sdk, one, own,
                                         says) == 4) {
                printf("%s\t%s\n", argv[i],
                       aLaterControllersViewIsLeftUpright(sdk, !strcmp(one, "turned"),
                                                          !strcmp(own, "own"),
                                                          !strcmp(says, "accepts"))
                           ? "upright" : "turned");
            } else {
                printf("%s\t?\n", argv[i]);
            }
        }
        return 0;
    }
    // --later-turn <sdk>/<shown>/<held>/<accepts>/<turned|began> ...: the orientation an app is
    // turned to for the controller whose view is the one left in its window, 0 for none:
    // <accepts> the orientations it takes, as digits, "-" for none. See turnForALaterController.
    if (argc >= 3 && !strcmp(argv[1], "--later-turn")) {
        for (int i = 2; i < argc; ++i) {
            double sdk = 0;
            int shown = 0, held = 0;
            char accepts[8] = {0}, turned[8] = {0};
            unsigned mask = 0;
            if (sscanf(argv[i], "%lf/%d/%d/%7[-0-9]/%7[a-z]", &sdk, &shown, &held, accepts, turned) != 5) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            for (const char* c = accepts; *c; ++c)
                if (*c != '-') mask |= 1u << (*c - '0');
            printf("%s\t%d\n", argv[i],
                   turnForALaterController(sdk, shown, held, mask, !strcmp(turned, "turned")));
        }
        return 0;
    }
    // --touch-callback <selector>=<encoding> ...: whether a guest's method of
    // that name and encoding is one of UIKit's touch callbacks. See
    // isATouchCallback.
    if (argc >= 3 && !strcmp(argv[1], "--touch-callback")) {
        for (int i = 2; i < argc; ++i) {
            const std::string one = argv[i];
            const size_t at = one.find('=');
            const bool is = at != std::string::npos &&
                            isATouchCallback(one.substr(0, at).c_str(), one.c_str() + at + 1);
            printf("%s\t%s\n", argv[i], is ? "touches" : "another");
        }
        return 0;
    }
    // --turned-for-upright <sdk>/<orientation>/<a>,<b>,<c>,<d>/<w>x<h>@<ww>x<wh>
    // ...: whether a view in a landscape window was turned for the upright one
    // -- "upright" -- or "left". "/there" at the end: given its turn in the
    // window. See aViewIsTurnedForTheUprightWindow.
    if (argc >= 3 && !strcmp(argv[1], "--turned-for-upright")) {
        for (int i = 2; i < argc; ++i) {
            double sdk = 0, m[4] = {0}, w = 0, h = 0, ww = 0, wh = 0;
            int told = 0;
            if (sscanf(argv[i], "%lf/%d/%lf,%lf,%lf,%lf/%lfx%lf@%lfx%lf", &sdk, &told, &m[0], &m[1],
                       &m[2], &m[3], &w, &h, &ww, &wh) == 10)
                printf("%s\t%s\n", argv[i],
                       aViewIsTurnedForTheUprightWindow(sdk, told, m[0], m[1], m[2], m[3], w, h, ww, wh,
                                                        strstr(argv[i], "/there") != nullptr)
                           ? "upright" : "left");
            else
                printf("%s\t?\n", argv[i]);
        }
        return 0;
    }
    // --slant <radians> ... | --slant a,b,c,d,tx,ty ...: whether a root view's
    // transform is a slant UIKit's turn would have taken off (see
    // tellControllerWhichWayUp). Radians alone are a plain rotation.
    if (argc >= 3 && !strcmp(argv[1], "--slant")) {
        for (int i = 2; i < argc; ++i) {
            double m[6] = {0, 0, 0, 0, 0, 0};
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf,%lf,%lf", &m[0], &m[1], &m[2], &m[3], &m[4],
                       &m[5]) != 6) {
                const double angle = strtod(argv[i], nullptr);
                m[0] = cos(angle);
                m[1] = sin(angle);
                m[2] = -sin(angle);
                m[3] = cos(angle);
            }
            printf("%s\t%s\n", argv[i],
                   isASlantNoTurnMeant(m[0], m[1], m[2], m[3], m[4], m[5]) ? "slant" : "-");
        }
        return 0;
    }
    // --eagl-scale <0|1>/<sdk>@<scale> ...: the scale a guest's GL view comes
    // up at when the guest never chose one -- whether its class overrides
    // -drawRect:, the SDK the guest was built against, and the scale its
    // screen is told. See eaglDefaultScale.
    if (argc >= 3 && !strcmp(argv[1], "--eagl-scale")) {
        for (int i = 2; i < argc; ++i) {
            int draws = 0;
            double sdk = 0, told = 0;
            if (sscanf(argv[i], "%d/%lf@%lf", &draws, &sdk, &told) != 3) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%g\n", argv[i],
                   eaglDefaultScale(draws != 0, sdk, static_cast<float>(told)));
        }
        return 0;
    }
    // --turned-bounds <a,b,c,d,tx,ty>/<w>x<h>@<window w>x<window h>/<orientation>
    // ...: the bounds a window of the day gave the view of the controller it
    // rotated, for a view the guest turned itself -- "<w>x<h>" where the
    // window's size is transposed for it, "kept" where the view is left as
    // the guest made it. See boundsOfAViewTurnedInItsWindow.
    if (argc >= 3 && !strcmp(argv[1], "--turned-bounds")) {
        for (int i = 2; i < argc; ++i) {
            double m[6] = {0, 0, 0, 0, 0, 0};
            double w = 0, h = 0, ww = 0, wh = 0;
            int orientation = 0;
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf,%lf,%lf/%lfx%lf@%lfx%lf/%d", &m[0], &m[1],
                       &m[2], &m[3], &m[4], &m[5], &w, &h, &ww, &wh, &orientation) != 11) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const TurnedViewBounds to = boundsOfAViewTurnedInItsWindow(
                m[0], m[1], m[2], m[3], m[4], m[5], w, h, ww, wh, orientation);
            if (to.transposed) printf("%s\t%.0fx%.0f\n", argv[i], to.width, to.height);
            else printf("%s\tkept\n", argv[i]);
        }
        return 0;
    }
    // --turn-too-many <a,b,c,d,tx,ty>/<w>x<h>@<window w>x<window h> ...:
    // whether a quarter turn the guest put on its window's content view comes
    // off now that the window is the long side across -- "off", or "kept"
    // where the view is left as the guest made it. See
    // isAQuarterTurnOneTooMany.
    if (argc >= 3 && !strcmp(argv[1], "--turn-too-many")) {
        for (int i = 2; i < argc; ++i) {
            double m[6] = {0, 0, 0, 0, 0, 0};
            double w = 0, h = 0, ww = 0, wh = 0;
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf,%lf,%lf/%lfx%lf@%lfx%lf", &m[0], &m[1], &m[2],
                       &m[3], &m[4], &m[5], &w, &h, &ww, &wh) != 10) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   isAQuarterTurnOneTooMany(m[0], m[1], m[2], m[3], m[4], m[5], w, h, ww, wh)
                       ? "off" : "kept");
        }
        return 0;
    }
    // --overlay-turn [<told>:]<a,b,c,d,tx,ty>/<w>x<h>@<window w>x<window h>[/gl] ...:
    // what is done with a turned view as the guest adds it to its window --
    // "fills" or "transposed" where the turn comes off, "kept" where the
    // view is left as the guest made it. See overlayTurnInItsWindow.
    if (argc >= 3 && !strcmp(argv[1], "--overlay-turn")) {
        for (int i = 2; i < argc; ++i) {
            double m[6] = {0, 0, 0, 0, 0, 0};
            double w = 0, h = 0, ww = 0, wh = 0;
            const int told = argv[i][0] && argv[i][1] == ':' ? argv[i][0] - '0' : 0;
            if (sscanf(argv[i] + (told ? 2 : 0), "%lf,%lf,%lf,%lf,%lf,%lf/%lfx%lf@%lfx%lf", &m[0],
                       &m[1], &m[2], &m[3], &m[4], &m[5], &w, &h, &ww, &wh) != 10) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const size_t n = strlen(argv[i]);
            const bool gl = n > 3 && !strcmp(argv[i] + n - 3, "/gl");
            const OverlayTurn turn =
                overlayTurnInItsWindow(m[0], m[1], m[2], m[3], w, h, ww, wh, gl, told);
            printf("%s\t%s\n", argv[i],
                   turn == kOverlayTurnFills ? "fills"
                   : turn == kOverlayTurnTransposed ? "transposed" : "kept");
        }
        return 0;
    }
    // --turn-takes-back-shape <a,b,c,d>/<w>x<h>/<had w>x<had h>@<window w>x<window h>
    // ...: whether a view the launcher gave its upright window's shape takes
    // back the shape it had as the guest sends it that transform -- "back",
    // or "kept" where the view stays as it is. See
    // aGuestTurnTakesBackItsShape.
    if (argc >= 3 && !strcmp(argv[1], "--turn-takes-back-shape")) {
        for (int i = 2; i < argc; ++i) {
            double m[4] = {0, 0, 0, 0};
            double w = 0, h = 0, hw = 0, hh = 0, ww = 0, wh = 0;
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf/%lfx%lf/%lfx%lf@%lfx%lf", &m[0], &m[1], &m[2],
                       &m[3], &w, &h, &hw, &hh, &ww, &wh) != 10) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   aGuestTurnTakesBackItsShape(m[0], m[1], m[2], m[3], w, h, hw, hh, ww, wh)
                       ? "back" : "kept");
        }
        return 0;
    }
    // --upright-window <sdk>/<screen w>x<screen h>/<window w>x<window h>@<orientation>
    // /<a,b,c,d>/<view w>x<view h>[/controlled] ...: whether a window of a
    // guest built against <sdk>, handed a screen of that size and told that
    // orientation, is kept upright and turned as a whole for a view straight
    // in it of that turn and size -- "upright", or "laid" where it is laid the
    // long side across as every other window is. "/controlled" is a window
    // with a root controller or a controller's view in it. See
    // aWindowStaysUpright.
    if (argc >= 3 && !strcmp(argv[1], "--upright-window")) {
        for (int i = 2; i < argc; ++i) {
            double sdk = 0, sw = 0, sh = 0, ww = 0, wh = 0, vw = 0, vh = 0;
            double m[4] = {0, 0, 0, 0};
            int orientation = 0;
            if (sscanf(argv[i], "%lf/%lfx%lf/%lfx%lf@%d/%lf,%lf,%lf,%lf/%lfx%lf", &sdk, &sw, &sh,
                       &ww, &wh, &orientation, &m[0], &m[1], &m[2], &m[3], &vw, &vh) != 12) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const size_t n = strlen(argv[i]);
            const char* const tail = "/controlled";
            const size_t t = strlen(tail);
            const bool controlled = n > t && !strcmp(argv[i] + n - t, tail);
            printf("%s\t%s\n", argv[i],
                   aWindowStaysUpright(sdk, sw, sh, controlled, ww, wh, orientation, m[0], m[1],
                                       m[2], m[3], vw, vh)
                       ? "upright" : "laid");
        }
        return 0;
    }
    // --orientation-name <value> ...: whether the value of an Info.plist's
    // UIInterfaceOrientation names an orientation -- "named", or "none" where
    // the key is read as absent. See isAnOrientationName. An argument with a
    // comma in it is a UISupportedInterfaceOrientations array instead, and
    // the answer is the entry a guest with no UIInterfaceOrientation is
    // launched in. See launchOrientationAmong.
    if (argc >= 3 && !strcmp(argv[1], "--orientation-name")) {
        for (int i = 2; i < argc; ++i) {
            if (strchr(argv[i], ',')) {
                std::vector<std::string> names;
                const std::string all = argv[i];
                for (size_t at = 0; at <= all.size();) {
                    const size_t end = std::min(all.find(',', at), all.size());
                    names.push_back(all.substr(at, end - at));
                    at = end + 1;
                }
                printf("%s\t%s\n", argv[i], names[launchOrientationAmong(names)].c_str());
                continue;
            }
            printf("%s\t%s\n", argv[i], isAnOrientationName(argv[i]) ? "named" : "none");
        }
        return 0;
    }
    // --orientation-number <name> ...: the UIInterfaceOrientation number an
    // orientation's name in an Info.plist stands for -- 4 for LandscapeLeft,
    // 3 for LandscapeRight, 2 for PortraitUpsideDown, 1 otherwise. See
    // interfaceOrientationNamed.
    if (argc >= 3 && !strcmp(argv[1], "--orientation-number")) {
        for (int i = 2; i < argc; ++i)
            printf("%s\t%d\n", argv[i], interfaceOrientationNamed(argv[i]));
        return 0;
    }
    // --controller-told <follows>/<told>/<ahead> ...: what a guest asking a
    // controller its -interfaceOrientation is answered, for a guest given the
    // landscape screen (<follows> 1) or one whose window the launcher turns
    // (0), told <told> everywhere else, with a turn of the host on its way to
    // <ahead> (0 for none): the orientation, or "uikit" where UIKit answers.
    // For an app linked before iOS 6 with any of these after it: "/era", "/spoken"
    // once it has set the bar, "/turned=N", "/entered=N" and "/accepts=NNN", the
    // orientations its controller accepts, 0 for none.
    // See interfaceOrientationAControllerIsTold.
    if (argc >= 3 && !strcmp(argv[1], "--controller-told")) {
        for (int i = 2; i < argc; ++i) {
            int follows = 0, told = 0, ahead = 0;
            if (sscanf(argv[i], "%d/%d/%d", &follows, &told, &ahead) != 3) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            AskedController asked;
            asked.screen_follows = follows != 0;
            asked.told = told;
            asked.ahead = ahead;
            asked.sdk = strstr(argv[i], "/era") ? 4.3 : 6.0;
            asked.spoken = strstr(argv[i], "/spoken") != nullptr;
            if (const char* v = strstr(argv[i], "/turned=")) asked.turned = atoi(v + 8);
            if (const char* v = strstr(argv[i], "/entered=")) asked.entered = atoi(v + 9);
            std::function<bool(int)> accepts;
            if (const char* v = strstr(argv[i], "/accepts=")) {
                const std::string those(v + 9, strcspn(v + 9, "/"));
                accepts = [those](int o) { return those.find(char('0' + o)) != std::string::npos; };
            }
            const int to = interfaceOrientationAControllerIsTold(asked, accepts);
            if (to) printf("%s\t%d\n", argv[i], to);
            else printf("%s\tuikit\n", argv[i]);
        }
        return 0;
    }
    // --host-hears <orientation> ...: whether the orientation a guest says
    // it is drawing for, a UIInterfaceOrientation number, is one the host is
    // turned by -- "heard", or "unheard". See aGuestOrientationIsHeard.
    // <orientation>@<mask> is the same asked of a guest whose window's root
    // controller, set by the guest, answers -supportedInterfaceOrientations
    // with <mask>, and <orientation>@<mask>/5 of one linked before iOS 6.
    // See aRootRefusesTheBarOrientation. <orientation>/<started>/<sdk> is the
    // set itself, of a guest started in <started>. See aSetOfTheBarDoesNothing.
    if (argc >= 3 && !strcmp(argv[1], "--host-hears")) {
        for (int i = 2; i < argc; ++i) {
            char* end = nullptr;
            const long orientation = strtol(argv[i], &end, 10);
            bool refused = false;
            int started = 0;
            double sdk = 0;
            if (end != argv[i] && sscanf(end, "/%d/%lf", &started, &sdk) == 2) {
                refused = aSetOfTheBarDoesNothing(static_cast<int>(orientation), sdk, started);
                end += strlen(end);
            }
            if (end != argv[i] && *end == '@') {
                char* after = nullptr;
                const unsigned long allows = strtoul(end + 1, &after, 0);
                const bool before_6 = after != end + 1 && !strcmp(after, "/5");
                if (after == end + 1 || (*after && !before_6)) {
                    printf("%s\t?\n", argv[i]);
                    continue;
                }
                refused = aRootRefusesTheBarOrientation(static_cast<int>(orientation), before_6,
                                                        allows);
                end = after + strlen(after);
            }
            if (end == argv[i] || *end) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   aGuestOrientationIsHeard(static_cast<int>(orientation)) && !refused
                       ? "heard" : "unheard");
        }
        return 0;
    }
    // --turn-rule <key>:<value>,... ...: the orientations a running guest is
    // turned to with the device, as a UIInterfaceOrientationMask in hex. The
    // keys are TurnRule's: sdk, plist, told, own (its window is turned by the
    // launcher), listens, ctl (a controller to ask), accepts, supported,
    // rotates, window and pad; what is not named is TurnRule's default. See
    // orientationsTheGuestTurnsTo.
    if (argc >= 3 && !strcmp(argv[1], "--turn-rule")) {
        for (int i = 2; i < argc; ++i) {
            TurnRule r;
            bool bad = false;
            std::string spec = argv[i];
            size_t at = 0;
            while (at < spec.size() && !bad) {
                size_t end = spec.find(',', at);
                if (end == std::string::npos) end = spec.size();
                const std::string kv = spec.substr(at, end - at);
                at = end + 1;
                const size_t colon = kv.find(':');
                if (colon == std::string::npos) {
                    bad = true;
                    break;
                }
                const std::string k = kv.substr(0, colon);
                const char* v = kv.c_str() + colon + 1;
                const unsigned u = static_cast<unsigned>(strtoul(v, nullptr, 0));
                if (k == "sdk") r.sdk = strtod(v, nullptr);
                else if (k == "plist") r.plist = u;
                else if (k == "told") r.told = static_cast<int>(u);
                else if (k == "own") r.turned_by_launcher = u != 0;
                else if (k == "listens") r.listens = u != 0;
                else if (k == "ctl") r.has_controller = u != 0;
                else if (k == "accepts") r.accepts = u;
                else if (k == "supported") r.supported = u;
                else if (k == "rotates") r.autorotates = u != 0;
                else if (k == "window") r.for_window = u;
                else if (k == "pad") r.pad = u != 0;
                else bad = true;
            }
            if (bad) printf("%s\t?\n", argv[i]);
            else printf("%s\t0x%x\n", argv[i], orientationsTheGuestTurnsTo(r));
        }
        return 0;
    }
    // --turn-steps <allowed>/<own>/<from>/<to>/<sdk> ...: what a turn of the device
    // from <from> to <to> delivers to the guest, its steps in order, or
    // "none". <allowed> is whether <to> is in its rule's answer, <own>
    // whether the launcher turns its window. See stepsOfATurn.
    if (argc >= 3 && !strcmp(argv[1], "--turn-steps")) {
        static const char* const kNames[] = {"device", "question", "will-rotate", "will-bar",
                                             "bar", "shape", "did-bar", "will-animate",
                                             "device-note", "did-rotate"};
        for (int i = 2; i < argc; ++i) {
            int allowed = 0, own = 0, from = 0, to = 0;
            double sdk = 0;
            if (sscanf(argv[i], "%d/%d/%d/%d/%lf", &allowed, &own, &from, &to, &sdk) != 5) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            std::string out;
            for (TurnStep s : stepsOfATurn(allowed != 0, own != 0, from, to, sdk)) {
                if (!out.empty()) out += ' ';
                out += kNames[static_cast<int>(s)];
            }
            printf("%s\t%s\n", argv[i], out.empty() ? "none" : out.c_str());
        }
        return 0;
    }
    // --launch-turn <plist>/<all_four>/<first>/<held>/<as_pad>/<host_pad> ...:
    // the orientation an app is turned to at once after its launch, 0 for
    // none. <plist> its supported orientations as a mask, <first> the one it
    // starts in, <held> the way the device is held (0 for not said). See
    // turnAtTheLaunchFor.
    if (argc >= 3 && !strcmp(argv[1], "--launch-turn")) {
        for (int i = 2; i < argc; ++i) {
            unsigned plist = 0;
            int all_four = 0, first = 0, held = 0, as_pad = 0, host_pad = 0;
            if (sscanf(argv[i], "%i/%d/%d/%d/%d/%d", (int*)&plist, &all_four, &first, &held,
                       &as_pad, &host_pad) != 6) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%d\n", argv[i],
                   turnAtTheLaunchFor(plist, all_four != 0, first, held, as_pad != 0,
                                      host_pad != 0));
        }
        return 0;
    }
    // --accel-half-turn <told>/<scene> ...: whether the accelerometer a guest
    // told <told> is handed, with the device held in <scene>, is turned half
    // round -- "turned" -- or as it is. See accelerationIsTurnedHalfRound.
    if (argc >= 3 && !strcmp(argv[1], "--accel-half-turn")) {
        for (int i = 2; i < argc; ++i) {
            int told = 0, scene = 0;
            if (sscanf(argv[i], "%d/%d", &told, &scene) != 2) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   accelerationIsTurnedHalfRound(told, scene) ? "turned" : "as it is");
        }
        return 0;
    }
    // --told-after-turns <steps> ...: what a guest is answered about which
    // way up it is around turns of the device after its launch. Each argument
    // is one launch, its steps in order: `p<n>` its plist starts it in <n>
    // (the launcher's seed), `s<n>` it sets the status bar to <n>, `t<n>` a
    // turn UIKit would have made turns the bar to <n>, `d<n>` the device
    // alone is told it turned to <n>, `@<n>` the scene is now in <n> (it
    // starts in 1), `n` the next launch begins; `?` prints <bar>/<device>:
    // what -statusBarOrientation and -[UIDevice orientation] are answered
    // from. See noteTheGuestWasTurnedTo.
    if (argc >= 3 && !strcmp(argv[1], "--told-after-turns")) {
        for (int i = 2; i < argc; ++i) {
            auto launch = [] {
                setScreenOverride("320x480");
                forgetWhatTheLastGuestSaid();
                setGuestDeclaredOrientation(0);
            };
            launch();
            int scene = 1;
            std::string out;
            bool bad = false;
            for (const char* p = argv[i]; *p && !bad; ++p) {
                if (*p == '?') {
                    if (!out.empty()) out += ' ';
                    const int bar = interfaceOrientationTold(scene);
                    const int device = deviceOrientationToldFor(scene);
                    out += std::to_string(bar) + "/" + std::to_string(device);
                    continue;
                }
                if (*p == 'n') {
                    launch();
                    continue;
                }
                const char what = *p;
                const int n = p[1] >= '0' && p[1] <= '9' ? p[1] - '0' : -1;
                if (n < 0 || !strchr("pstd@", what)) {
                    bad = true;
                    break;
                }
                ++p;
                if (what == 'p') setGuestDeclaredOrientation(n);
                else if (what == 's') noteGuestOrientation(n);
                else if (what == 't') noteTheGuestWasTurnedTo(n);
                else if (what == 'd') noteTheDeviceWasTurnedTo(n);
                else scene = n;
            }
            printf("%s\t%s\n", argv[i], bad ? "?" : out.c_str());
        }
        return 0;
    }
    // --turn-screen <spec>/<orientation>/<before 8> ...: the screen a guest
    // told <spec> is given for a turn to <orientation>, and whether it then
    // follows its orientation and answers -[UIScreen bounds] upright:
    // <screen> <follows> <upright> <swapped>. See giveTheGuestTheScreenOf.
    if (argc >= 3 && !strcmp(argv[1], "--turn-screen")) {
        for (int i = 2; i < argc; ++i) {
            char spec[32] = {0};
            int orientation = 0, pre8 = 0;
            if (sscanf(argv[i], "%31[^/]/%d/%d", spec, &orientation, &pre8) != 3) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            setScreenOverride(spec);
            const bool swapped = giveTheGuestTheScreenOf(orientation, pre8 != 0);
            const char* now = screenOverride();
            printf("%s\t%s %d %d %d\n", argv[i], now ? now : "-", screenFollowsOrientation() ? 1 : 0,
                   screenBoundsUpright() ? 1 : 0, swapped ? 1 : 0);
        }
        return 0;
    }
    // --said-orientation <said>/<plist> ...: what a guest is told about which
    // way up it is at its launch, in a process whose last guest set the bar
    // to <said>, where its own plist starts it in <plist> (0 for a guest the
    // launcher seeds with none) -- the UIInterfaceOrientation number
    // hostInterfaceOrientation answers, after the calls a launch makes in
    // the order it makes them. A second column says what the last guest was
    // told after it spoke. See forgetWhatTheLastGuestSaid.
    if (argc >= 3 && !strcmp(argv[1], "--said-orientation")) {
        for (int i = 2; i < argc; ++i) {
            int said = 0, plist = 0;
            if (sscanf(argv[i], "%d/%d", &said, &plist) != 2) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            // The guest before: launched, and it sets the bar.
            setScreenOverride("320x480");
            forgetWhatTheLastGuestSaid();
            setGuestDeclaredOrientation(0);
            noteGuestOrientation(said);
            const int was_told = hostInterfaceOrientation();
            // The next launch, as +launch: makes it.
            setScreenOverride("320x480");
            forgetWhatTheLastGuestSaid();
            setGuestDeclaredOrientation(plist);
            printf("%s\t%d\t%d\n", argv[i], hostInterfaceOrientation(), was_told);
        }
        return 0;
    }
    // --sideways-early <steps> ...: what a guest is answered about which way
    // up it is around a turn of the host the launcher decided and queued.
    // Each argument is one launch, its steps in order: `d<n>` the launcher
    // decides to hold the app sideways in orientation <n>, as its arm does
    // it (the screen's settings, then the turn said); `v<n>` it says the turn
    // alone, as a view goes into its window; `s<n>` the guest sets
    // the status bar to <n>; `p<n>` its plist starts it in <n>; `@<n>` the
    // scene is now in <n> (it starts in 1); `n` the next launch begins; `?`
    // the guest asks. Each `?` prints <bar>/<controller>/<said>: what
    // -statusBarOrientation and -[UIDevice orientation] are answered from,
    // what a controller's -interfaceOrientation is answered ahead of the
    // scene (`u` where it is left to UIKit), and whether the guest counts as
    // having said landscape itself. See noteTheHostIsBeingTurnedTo.
    if (argc >= 3 && !strcmp(argv[1], "--sideways-early")) {
        for (int i = 2; i < argc; ++i) {
            setScreenOverride("320x480");
            forgetWhatTheLastGuestSaid();
            setGuestDeclaredOrientation(0);
            int scene = 1;
            std::string out;
            bool bad = false;
            for (const char* p = argv[i]; *p && !bad; ++p) {
                if (*p == '?') {
                    const int bar = interfaceOrientationTold(scene);
                    const int ahead = orientationOfTheTurnOnItsWay(scene);
                    if (!out.empty()) out += ' ';
                    out += std::to_string(bar) + "/" +
                           (ahead ? std::to_string(ahead) : std::string("u")) + "/" +
                           (guestSaidLandscape() ? "1" : "0");
                    continue;
                }
                if (*p == 'n') {
                    setScreenOverride("320x480");
                    forgetWhatTheLastGuestSaid();
                    setGuestDeclaredOrientation(0);
                    continue;
                }
                const char what = *p;
                const int n = p[1] >= '0' && p[1] <= '9' ? p[1] - '0' : -1;
                if (n < 0 || !strchr("dvsp@", what)) {
                    bad = true;
                    break;
                }
                ++p;
                if (what == 'd') {
                    // The held-sideways arm's order: the landscape screen,
                    // which clears the launch's state, what the guest had
                    // said put back, and then the turn.
                    const bool said = guestSaidLandscape();
                    setScreenOverride("480x320");
                    setScreenFollowsOrientation(true);
                    keepGuestSaidLandscape(said);
                    noteTheHostIsBeingTurnedTo(n);
                } else if (what == 'v') {
                    // As a view goes into its window: the turn alone.
                    noteTheHostIsBeingTurnedTo(n);
                } else if (what == 's') {
                    noteGuestOrientation(n);
                } else if (what == 'p') {
                    setGuestDeclaredOrientation(n);
                } else {
                    scene = n;
                }
            }
            printf("%s\t%s\n", argv[i], bad ? "?" : out.c_str());
        }
        return 0;
    }
    // --root-turn <a,b,c,d,tx,ty>/<w>x<h>@<window w>x<window h> ...: whether
    // a quarter turn on the view of a root controller that accepted its
    // window's landscape is one UIKit's turn wrote over -- "off", or "kept"
    // where the view is left as the guest made it. See
    // isARootTurnUIKitSetOutright.
    if (argc >= 3 && !strcmp(argv[1], "--root-turn")) {
        for (int i = 2; i < argc; ++i) {
            double m[6] = {0, 0, 0, 0, 0, 0};
            double w = 0, h = 0, ww = 0, wh = 0;
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf,%lf,%lf/%lfx%lf@%lfx%lf", &m[0], &m[1], &m[2],
                       &m[3], &m[4], &m[5], &w, &h, &ww, &wh) != 10) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   isARootTurnUIKitSetOutright(m[0], m[1], m[2], m[3], m[4], m[5], w, h, ww,
                                               wh)
                       ? "off" : "kept");
        }
        return 0;
    }
    // --popover <w>x<h>@<room w>x<room h>[s] ...: the scale a popover's content
    // of that size is drawn at in that room, with an s where it scrolls. See
    // popoverContentScale.
    if (argc >= 3 && !strcmp(argv[1], "--popover")) {
        for (int i = 2; i < argc; ++i) {
            double w = 0, h = 0, rw = 0, rh = 0;
            char s = 0;
            const int n = sscanf(argv[i], "%lfx%lf@%lfx%lf%c", &w, &h, &rw, &rh, &s);
            if (n < 4) printf("%s\t?\n", argv[i]);
            else printf("%s\t%.3f\n", argv[i], popoverContentScale(w, h, rw, rh, s == 's'));
        }
        return 0;
    }
    // --transitions <sdk> ...: whether an app linked against that SDK has a
    // screen presented or dismissed by the time the call returns -- "at once"
    // -- or at the end of the turn, "later". See transitionsAreMadeAtOnce.
    if (argc >= 3 && !strcmp(argv[1], "--transitions")) {
        for (int i = 2; i < argc; ++i)
            printf("%s\t%s\n", argv[i], transitionsAreMadeAtOnce(atof(argv[i])) ? "at once" : "later");
        return 0;
    }
    // --first-view <a,b,c,d,tx,ty>/<w>x<h>@<window w>x<window h> ...: whether
    // UIKit's turn gave the first controller's view another size and turn as it
    // went into its window -- "set" -- or the turn alone, to a level one of the
    // landscape's size in an upright window -- "turned" -- or "kept". See
    // aFirstViewIsSetOutright and aLevelViewLiesAcross.
    if (argc >= 3 && !strcmp(argv[1], "--first-view")) {
        for (int i = 2; i < argc; ++i) {
            double m[6] = {0, 0, 0, 0, 0, 0};
            double w = 0, h = 0, ww = 0, wh = 0;
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf,%lf,%lf/%lfx%lf@%lfx%lf", &m[0], &m[1], &m[2],
                       &m[3], &m[4], &m[5], &w, &h, &ww, &wh) != 10) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   aFirstViewIsSetOutright(m[0], m[1], m[2], m[3], m[4], m[5], w, h, ww, wh) ? "set"
                   : m[0] > 0.5 && aLevelViewLiesAcross(w, h, ww, wh) ? "turned" : "kept");
        }
        return 0;
    }
    // --turn-echo <n>/<call><o>,... ...: a controller turned to orientation <n>
    // as its view went into its window, and which of the calls after that it is
    // told of: w4 is -willRotate to 4, a4 -willAnimate, d1 -didRotate from 1.
    // A call it is told of is said as it is, one kept from it as "-". See
    // isATurnToldAlready.
    if (argc >= 3 && !strcmp(argv[1], "--turn-echo")) {
        for (int i = 2; i < argc; ++i) {
            char* at = nullptr;
            long turned = strtol(argv[i], &at, 10);
            printf("%s\t", argv[i]);
            while (*at == '/' || *at == ',') {
                const char* began = at + 1;
                if (!*began) break;
                const long to = strtol(began + 1, &at, 10);
                if (ios32::isATurnToldAlready(&turned, *began, to)) printf("- ");
                else printf("%.*s ", (int)(at - began), began);
            }
            printf("\n");
        }
        return 0;
    }
    // --is-handle <word> ...: whether the bridge takes a word of the guest's for one of its
    // handles.
    if (argc >= 3 && !strcmp(argv[1], "--is-handle")) {
        for (int i = 2; i < argc; ++i)
            printf("%s\t%s\n", argv[i],
                   ios32::ObjCBridge::isHandle((uint32_t)strtoul(argv[i], nullptr, 16)) ? "handle" : "none");
        return 0;
    }
    // --turn-teller <step>,<step>,... ...: which calls of a turn reach a controller, as
    // TurnTeller has it. "follow" and "heard" are its own, "tell" and "told" begin and end
    // the launcher's telling, and any other step is a call of a turn: its letter, the
    // controller's, and "!" for one inside the guest's own send. A call that does not
    // reach the controller is said as "-".
    if (argc >= 3 && !strcmp(argv[1], "--turn-teller")) {
        for (int i = 2; i < argc; ++i) {
            ios32::TurnTeller teller;
            std::vector<std::unique_ptr<ios32::TurnTeller::Telling>> tellings;
            printf("%s\t", argv[i]);
            std::stringstream steps(argv[i]);
            for (std::string step; std::getline(steps, step, ',');) {
                if (step == "follow") teller.follow();
                else if (step == "heard") teller.heard();
                else if (step == "tell") tellings.push_back(std::make_unique<ios32::TurnTeller::Telling>(teller));
                else if (step == "told" && !tellings.empty()) tellings.pop_back();
                else if (step.size() >= 2)
                    printf("%s ", teller.keeps(reinterpret_cast<const void*>(static_cast<uintptr_t>(step[1])), step[0],
                                               step.back() == '!') ? "-" : step.c_str());
            }
            printf("\n");
        }
        return 0;
    }
    // --told-size <w>x<h>/<w>x<h> ...: whether the size a controller's
    // -willRotateToInterfaceOrientation:duration: left on its view (the
    // second) is put back to the one the view had before it (the first), as
    // UIKit's turn wrote over it -- "put back" -- or "stands". See
    // isASizeUIKitsTurnWroteOver. With the view's centre after each size,
    // <w>x<h>@<x>,<y>/<w>x<h>@<x>,<y>, its place is asked with its size: see
    // isAFrameUIKitsTurnWroteOver.
    if (argc >= 3 && !strcmp(argv[1], "--told-size")) {
        for (int i = 2; i < argc; ++i) {
            double bw = 0, bh = 0, aw = 0, ah = 0;
            double bx = 0, by = 0, ax = 0, ay = 0;
            if (sscanf(argv[i], "%lfx%lf@%lf,%lf/%lfx%lf@%lf,%lf", &bw, &bh, &bx, &by, &aw,
                       &ah, &ax, &ay) == 8) {
                printf("%s\t%s\n", argv[i],
                       isAFrameUIKitsTurnWroteOver(bw, bh, bx, by, aw, ah, ax, ay)
                           ? "put back" : "stands");
                continue;
            }
            if (sscanf(argv[i], "%lfx%lf/%lfx%lf", &bw, &bh, &aw, &ah) != 4) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   isASizeUIKitsTurnWroteOver(bw, bh, aw, ah) ? "put back" : "stands");
        }
        return 0;
    }
    // --upright-frame <w>x<h>@<holder w>x<holder h> ...: whether a frame a
    // guest gives its window's content view is the upright screen in a holder
    // that is the long side across -- "turned", and the view is given the
    // holder's shape -- or "kept" as the guest set it. See
    // isTheUprightScreenOfALandscapeHolder.
    if (argc >= 3 && !strcmp(argv[1], "--upright-frame")) {
        for (int i = 2; i < argc; ++i) {
            double w = 0, h = 0, hw = 0, hh = 0;
            if (sscanf(argv[i], "%lfx%lf@%lfx%lf", &w, &h, &hw, &hh) != 4) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   isTheUprightScreenOfALandscapeHolder(w, h, hw, hh) ? "turned" : "kept");
        }
        return 0;
    }
    // --content-frame <bounds w>x<bounds h>@<holder w>x<holder h>[+<dx>,<dy>]
    // ...: what -frame answers for a controller's view that is the content of
    // its window on the landscape screen, with those bounds in a holder of
    // that size, its centre <dx>,<dy> from the holder's middle -- "upright
    // WxH", the box a device's turned root view answered, or "UIKit's". See
    // theUprightBoxOfALevelContentView.
    if (argc >= 3 && !strcmp(argv[1], "--content-frame")) {
        for (int i = 2; i < argc; ++i) {
            double w = 0, h = 0, hw = 0, hh = 0, dx = 0, dy = 0;
            const int got = sscanf(argv[i], "%lfx%lf@%lfx%lf+%lf,%lf", &w, &h, &hw, &hh, &dx, &dy);
            if (got != 4 && got != 6) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            float box[4] = {0, 0, 0, 0};
            if (theUprightBoxOfALevelContentView(w, h, hw, hh, dx, dy, box))
                printf("%s\tupright %gx%g at %g,%g\n", argv[i], box[2], box[3], box[0], box[1]);
            else
                printf("%s\tUIKit's\n", argv[i]);
        }
        return 0;
    }
    // --content-holder <holder w>x<holder h>@<window w>x<window h> ...: whether
    // that holder is its window's size, either way up -- "its window's" or
    // "another's". See aHolderIsItsWindowsSize.
    if (argc >= 3 && !strcmp(argv[1], "--content-holder")) {
        for (int i = 2; i < argc; ++i) {
            double hw = 0, hh = 0, ww = 0, wh = 0;
            if (sscanf(argv[i], "%lfx%lf@%lfx%lf", &hw, &hh, &ww, &wh) != 4) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   aHolderIsItsWindowsSize(hw, hh, ww, wh) ? "its window's" : "another's");
        }
        return 0;
    }
    // --guest-recognizers <Class/Superclass/.../NSObject> ...: whether
    // -gestureRecognizers, sent by the guest to a view of that class, is
    // answered with the recognizers the guest added and no others -- "own" --
    // or with the view's whole list, "all". See
    // answersOnlyTheGuestsRecognizers.
    if (argc >= 3 && !strcmp(argv[1], "--guest-recognizers")) {
        for (int i = 2; i < argc; ++i) {
            std::vector<std::string> held;
            const std::string chain = argv[i];
            for (size_t at = 0; at <= chain.size();) {
                const size_t end = std::min(chain.find('/', at), chain.size());
                held.push_back(chain.substr(at, end - at));
                at = end + 1;
            }
            std::vector<const char*> names;
            for (const std::string& n : held) names.push_back(n.c_str());
            printf("%s\t%s\n", argv[i],
                   answersOnlyTheGuestsRecognizers(names.data(), names.size()) ? "own" : "all");
        }
        return 0;
    }
    // --no-way-up <supported>/<orientation> ...: whether a controller whose
    // supported orientations are the mask leaves out the interface
    // orientation its scene is in -- "stands", and a controller the guest
    // presented is shown as things are -- or "left alone". And --modal-wait <ms>
    // ...: whether a queued modal change that has waited that long for the
    // one before it goes on regardless, "goes on" or "waits". See
    // presentationHasNoWayUp and modalTurnHasWaitedLongEnough.
    if (argc >= 3 && !strcmp(argv[1], "--no-way-up")) {
        for (int i = 2; i < argc; ++i) {
            unsigned long supported = 0;
            long orientation = 0;
            if (sscanf(argv[i], "%li/%li", (long*)&supported, &orientation) != 2) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   presentationHasNoWayUp(supported, orientation) ? "stands" : "left alone");
        }
        return 0;
    }
    // --turned-from <previous>/<now> ...: the orientation a controller that
    // is turned to <now> is handed by -didRotateFromInterfaceOrientation:,
    // where <previous> is the orientation the bridge turned it to last or
    // `-` for a controller never turned. See orientationTurnedFrom.
    if (argc >= 3 && !strcmp(argv[1], "--turned-from")) {
        for (int i = 2; i < argc; ++i) {
            long previous = 0, now = 0;
            const bool never = argv[i][0] == '-' && argv[i][1] == '/';
            if (never ? sscanf(argv[i] + 2, "%ld", &now) != 1
                      : sscanf(argv[i], "%ld/%ld", &previous, &now) != 2) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%ld\n", argv[i], orientationTurnedFrom(!never, previous, now));
        }
        return 0;
    }
    // --own-turn <a,b,c,d>/<m><w><r><f><p><c>[<u>] ...: whether a controller is
    // sent the era's rotation callbacks -- "told" -- or is one whose view
    // the guest turned itself because its window turned another, "left".
    // The transform's four numbers, then six digits, 1 or 0: the turn is the
    // bridge's own and marked, the view lies in its window, the
    // controller is the window's root, the first controller-backed view's,
    // presented, a container's child; and a seventh, the turn came off as the
    // view went in. See aSelfTurnedViewIsToldTheTurn.
    if (argc >= 3 && !strcmp(argv[1], "--own-turn")) {
        for (int i = 2; i < argc; ++i) {
            double t[4] = {0, 0, 0, 0};
            char f[8] = "";
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf/%7s", &t[0], &t[1], &t[2], &t[3], f) != 5 ||
                strlen(f) < 6 || strspn(f, "01") != strlen(f)) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   aSelfTurnedViewIsToldTheTurn(t[0], t[1], t[2], t[3], f[0] == '1', f[6] == '1',
                                                f[1] == '1', f[2] == '1', f[3] == '1',
                                                f[4] == '1', f[5] == '1')
                       ? "told" : "left");
        }
        return 0;
    }
    // --other-landscape <named>/<o><u> ...: the landscape an app is held in
    // whose root controller refuses the landscape its plist names, <named>,
    // a UIInterfaceOrientation; two digits, 1 or 0, say whether it accepts
    // the other landscape and whether it accepts a portrait. The orientation,
    // or "-" where the app turns its own world as before. See
    // landscapeARefusingControllerIsHeldIn.
    if (argc >= 3 && !strcmp(argv[1], "--other-landscape")) {
        for (int i = 2; i < argc; ++i) {
            long named = 0;
            char f[4] = "";
            if (sscanf(argv[i], "%ld/%3s", &named, f) != 2 || strlen(f) != 2 ||
                strspn(f, "01") != 2) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const long held = landscapeARefusingControllerIsHeldIn(named, f[0] == '1', f[1] == '1');
            if (held) printf("%s\t%ld\n", argv[i], held);
            else printf("%s\t-\n", argv[i]);
        }
        return 0;
    }
    // --laid-on-their-side [<orientation>:]<a,b,c,d,w,h>[/<a,b,c,d,w,h>...] ...:
    // whether a guest laid everything in a controller's view, 320 wide, on its
    // side by hand, from the transform and the size of each subview; "-" is a
    // view with none, and the orientation the one it is told, 0 without. See
    // subviewsAreLaidOnTheirSide.
    if (argc >= 3 && !strcmp(argv[1], "--laid-on-their-side")) {
        for (int i = 2; i < argc; ++i) {
            double turns[16][6];
            size_t n = 0;
            const int told = argv[i][0] && argv[i][1] == ':' ? argv[i][0] - '0' : 0;
            const char* const given = told ? argv[i] + 2 : argv[i];
            for (const char* at = strcmp(given, "-") ? given : nullptr; at && n < 16;) {
                double* const t = turns[n];
                if (sscanf(at, "%lf,%lf,%lf,%lf,%lf,%lf", &t[0], &t[1], &t[2], &t[3], &t[4], &t[5]) == 6) ++n;
                at = strchr(at, '/');
                if (at) ++at;
            }
            printf("%s\t%s\n", argv[i], subviewsAreLaidOnTheirSide(turns, n, 320, told) ? "laid" : "not");
        }
        return 0;
    }
    // --portrait-modal <orientation>/<r>/<a,b,c,d,tx,ty>/<w>x<h>@<holder w>x<holder h>
    // ...: the shape a presented controller's view is given on a landscape
    // screen. <orientation> is the guest's UIInterfaceOrientation, <r> 1
    // where the controller supports neither landscape, then the view's
    // transform, its size and the size of what holds it. The answer is the
    // size and the turn in quarter turns, or "kept". See
    // aPortraitModalOnALandscapeScreen.
    if (argc >= 3 && !strcmp(argv[1], "--portrait-modal")) {
        for (int i = 2; i < argc; ++i) {
            long orientation = 0;
            int refuses = 0;
            double m[6] = {0, 0, 0, 0, 0, 0};
            double w = 0, h = 0, hw = 0, hh = 0;
            if (sscanf(argv[i], "%ld/%d/%lf,%lf,%lf,%lf,%lf,%lf/%lfx%lf@%lfx%lf", &orientation,
                       &refuses, &m[0], &m[1], &m[2], &m[3], &m[4], &m[5], &w, &h, &hw,
                       &hh) != 12) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const UprightModal to = aPortraitModalOnALandscapeScreen(
                orientation, refuses != 0, m[0], m[1], m[2], m[3], m[4], m[5], w, h, hw, hh);
            if (to.turned) printf("%s\t%gx%g %+d\n", argv[i], to.width, to.height, to.quarter);
            else printf("%s\tkept\n", argv[i]);
        }
        return 0;
    }
    // --root-holds <plist>/<root> ...: the landscape a root controller's
    // -supportedInterfaceOrientations holds an app to under its plist's
    // array, both as UIInterfaceOrientationMask numbers -- the mask in hex,
    // or "-" where the root holds it to none. See
    // landscapeARootHoldsItsAppTo.
    if (argc >= 3 && !strcmp(argv[1], "--root-holds")) {
        for (int i = 2; i < argc; ++i) {
            unsigned long plist = 0, root = 0;
            if (sscanf(argv[i], "%li/%li", (long*)&plist, (long*)&root) != 2) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const unsigned long held = landscapeARootHoldsItsAppTo(plist, root);
            if (held) printf("%s\t0x%lx\n", argv[i], held);
            else printf("%s\t-\n", argv[i]);
        }
        return 0;
    }
    // --own-picture <6><u><s><p><o> ...: whether a guest whose root controller
    // said yes to the landscape it is in turns its own picture all the same.
    // Five digits, 1 or 0: it was linked before iOS 6, its plist started it
    // upright, it set the bar to a landscape itself, the controller accepts
    // Portrait, the controller accepts the other landscape. The answer is
    // "its own" or "uikit's". See aGuessedLandscapeIsTheGuestsOwnTurn.
    if (argc >= 3 && !strcmp(argv[1], "--own-picture")) {
        for (int i = 2; i < argc; ++i) {
            const char* a = argv[i];
            if (strlen(a) != 5 || strspn(a, "01") != 5) {
                printf("%s\t?\n", a);
                continue;
            }
            printf("%s\t%s\n", a,
                   aGuessedLandscapeIsTheGuestsOwnTurn(a[0] == '1', a[1] == '1', a[2] == '1',
                                                       a[3] == '1', a[4] == '1')
                       ? "its own" : "uikit's");
        }
        return 0;
    }
    // --presenter-turn <a,b,c,d>/<w>x<h>=<a,b,c,d>/<w>x<h>[/set] ...: whether
    // the quarter turn a presenter's view had is put back once what was
    // presented over it is gone. The view as it was kept -- its transform
    // and the size of its bounds -- then as it is now; "/set" where the
    // guest has set its shape since. The answer is "put back" or "left". See
    // aPresentersTurnIsPutBack.
    if (argc >= 3 && !strcmp(argv[1], "--presenter-turn")) {
        for (int i = 2; i < argc; ++i) {
            double k[4] = {0, 0, 0, 0}, n[4] = {0, 0, 0, 0};
            double kw = 0, kh = 0, nw = 0, nh = 0;
            if (sscanf(argv[i], "%lf,%lf,%lf,%lf/%lfx%lf=%lf,%lf,%lf,%lf/%lfx%lf", &k[0], &k[1],
                       &k[2], &k[3], &kw, &kh, &n[0], &n[1], &n[2], &n[3], &nw, &nh) != 12) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const size_t len = strlen(argv[i]);
            const bool set = len > 4 && !strcmp(argv[i] + len - 4, "/set");
            printf("%s\t%s\n", argv[i],
                   aPresentersTurnIsPutBack(k[0], k[1], k[2], k[3], kw, kh, n[0], n[1], n[2],
                                            n[3], nw, nh, set)
                       ? "put back" : "left");
        }
        return 0;
    }
    // --uikit-turned <6><8><r><a><p> ...: whose the turn of a controller's
    // view is, below a window whose interface is in a landscape. Five
    // digits, 1 or 0: the guest was linked before iOS 6, before iOS 8, the
    // controller is its window's root, that root is one the launcher adopted,
    // another
    // controller presented it. The answer is "UIKit" (it turned the view),
    // "nobody" (the view stayed upright), "asked" (the controller's answer
    // to -shouldAutorotateToInterfaceOrientation: decides) or "asked since"
    // (its answer to -shouldAutorotate does). See
    // whoseTurnAControllersViewIs.
    if (argc >= 3 && !strcmp(argv[1], "--uikit-turned")) {
        for (int i = 2; i < argc; ++i) {
            const char* a = argv[i];
            if (strlen(a) != 5 || strspn(a, "01") != 5) {
                printf("%s\t?\n", a);
                continue;
            }
            const ViewsTurn whose = whoseTurnAControllersViewIs(
                a[0] == '1', a[1] == '1', a[2] == '1', a[3] == '1', a[4] == '1');
            printf("%s\t%s\n", a,
                   whose == ViewsTurn::kUIKits ? "UIKit"
                   : whose == ViewsTurn::kNobodys ? "nobody"
                   : whose == ViewsTurn::kTheLaterQuestion ? "asked since" : "asked");
        }
        return 0;
    }
    // --given-back <presents>:<seconds>:<v><s><p><n> ...: whether a guest that
    // draws portrait into a surface turned to its window has its view given
    // the old shape back yet. The presents it has made that way in a row, the
    // seconds since the first, and four digits, 1 or 0: its viewport is the
    // drawable's transpose, the drawable is its layer's transpose, its
    // face-on projection swaps the axes, the shape noted on the layer is the
    // surface. The answer is "given back" or "waits". See
    // aTurnedDrawingIsGivenBack.
    if (argc >= 3 && !strcmp(argv[1], "--given-back")) {
        for (int i = 2; i < argc; ++i) {
            const char* a = argv[i];
            int presents = 0, read = 0;
            double seconds = 0;
            char how[8] = {0};
            if (sscanf(a, "%d:%lf:%4[01]%n", &presents, &seconds, how, &read) != 3 ||
                strlen(how) != 4 || a[read]) {
                printf("%s\t?\n", a);
                continue;
            }
            printf("%s\t%s\n", a,
                   aTurnedDrawingIsGivenBack(presents, seconds, how[0] == '1', how[1] == '1',
                                             how[2] == '1', how[3] == '1')
                       ? "given back" : "waits");
        }
        return 0;
    }
    // --shown-turns <t><g><n><6> ...: whether the rotation question is put as
    // a guest shows its window, and for which app. Four digits, 1 or 0: the
    // launcher turns the app's window, its landscape is a guess, its plist
    // names no orientation, it was linked before iOS 6. The answer is
    // "guess", "held sideways", "in its turned window" or "waits" for the
    // settle. See aShownWindowIsTurnedNow. And after it, whether its
    // controller is asked as its view goes into the window: see
    // aViewIsTurnedAsItGoesIntoItsWindow, and aViewIsTurnedUnlessItTakesPortrait
    // for the one that is asked for portrait first.
    if (argc >= 3 && !strcmp(argv[1], "--shown-turns")) {
        for (int i = 2; i < argc; ++i) {
            const char* a = argv[i];
            if (strlen(a) != 4 || strspn(a, "01") != 4) {
                printf("%s\t?\n", a);
                continue;
            }
            const ShownTurn turn = aShownWindowIsTurnedNow(a[0] == '1', a[1] == '1',
                                                           a[2] == '1', a[3] == '1');
            printf("%s\t%s\t%s\n", a,
                   turn == ShownTurn::kGuess ? "guess"
                   : turn == ShownTurn::kHeldSideways ? "held sideways"
                   : turn == ShownTurn::kInItsTurnedWindow ? "in its turned window" : "waits",
                   aViewIsTurnedAsItGoesIntoItsWindow(a[0] == '1', a[1] == '1', a[2] == '1',
                                                      a[3] == '1')
                       ? "asked as its view goes in"
                   : aViewIsTurnedUnlessItTakesPortrait(a[0] == '1', a[2] == '1', a[3] == '1')
                       ? "asked for portrait first" : "not asked then");
        }
        return 0;
    }
    if (argc >= 3 && !strcmp(argv[1], "--modal-wait")) {
        for (int i = 2; i < argc; ++i) {
            printf("%s\t%s\n", argv[i],
                   modalTurnHasWaitedLongEnough(strtoull(argv[i], nullptr, 10)) ? "goes on"
                                                                               : "waits");
        }
        return 0;
    }
    // --later-views <before>/<now> ...: which of a window's views go back
    // above a presentation that waited its turn. Each side is the window's
    // subviews by name, bottom to top, with commas between; in <now> the
    // presentation's container is marked `*` and a view of UIKit's own `~`.
    // The answer is the names to bring to the front, in order, or "none".
    // See viewsToBringBackAbove.
    if (argc >= 3 && !strcmp(argv[1], "--later-views")) {
        auto names = [](const std::string& list) {
            std::vector<std::string> out;
            for (size_t at = 0; at < list.size();) {
                const size_t end = std::min(list.find(',', at), list.size());
                if (end > at) out.push_back(list.substr(at, end - at));
                at = end + 1;
            }
            return out;
        };
        for (int i = 2; i < argc; ++i) {
            const std::string arg = argv[i];
            const size_t cut = arg.find('/');
            if (cut == std::string::npos) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            const std::vector<std::string> before = names(arg.substr(0, cut));
            std::vector<std::string> now = names(arg.substr(cut + 1));
            // A view is its name here: the same name on both sides is the
            // same view.
            std::vector<std::string> known = before;
            auto idOf = [&](const std::string& name) {
                for (size_t k = 0; k < known.size(); ++k)
                    if (known[k] == name) return static_cast<uintptr_t>(k + 1);
                known.push_back(name);
                return static_cast<uintptr_t>(known.size());
            };
            std::vector<uintptr_t> was, is;
            for (const std::string& n : before) was.push_back(idOf(n));
            size_t container = now.size();
            std::unique_ptr<bool[]> furniture(new bool[now.size() + 1]());
            for (size_t k = 0; k < now.size(); ++k) {
                if (now[k][0] == '*') container = k;
                furniture[k] = now[k][0] == '~';
                if (now[k][0] == '*' || now[k][0] == '~') now[k].erase(0, 1);
                is.push_back(idOf(now[k]));
            }
            std::vector<size_t> back(now.size() + 1);
            const size_t count =
                viewsToBringBackAbove(was.data(), was.size(), is.data(), furniture.get(),
                                      is.size(), container, back.data());
            std::string said;
            for (size_t k = 0; k < count; ++k) said += (k ? "," : "") + now[back[k]];
            printf("%s\t%s\n", argv[i], count ? said.c_str() : "none");
        }
        return 0;
    }
    // --film-done <control style>/<control mode>/<own window 0|1> ...:
    // whether a tap on a playing film with those settings brought up Done on
    // a device, "done" or "none". See filmTapShowsDone.
    if (argc >= 3 && !strcmp(argv[1], "--film-done")) {
        for (int i = 2; i < argc; ++i) {
            long style = 0, mode = 0;
            int own = 0;
            if (sscanf(argv[i], "%ld/%ld/%d", &style, &mode, &own) != 3) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i], filmTapShowsDone(style, mode, own != 0) ? "done" : "none");
        }
        return 0;
    }
    // --film-fullscreen <sdk>:<asked 0|1>:<held 0|1>:<own window 0|1> ...:
    // where a film is shown once its guest has asked for fullscreen or not --
    // "screen", put up over the guest's window, or "inline", left in the view
    // the guest put it in. <sdk> is major * 100 + minor. See
    // filmTakesTheScreen.
    if (argc >= 3 && !strcmp(argv[1], "--film-fullscreen")) {
        for (int i = 2; i < argc; ++i) {
            int sdk = 0, asked = 0, held = 0, own = 0;
            char rest = 0;
            if (sscanf(argv[i], "%d:%d:%d:%d%c", &sdk, &asked, &held, &own, &rest) != 4) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%s\n", argv[i],
                   filmTakesTheScreen(sdk, asked != 0, held != 0, own != 0) ? "screen"
                                                                            : "inline");
        }
        return 0;
    }
    // --film-landscape <sdk>:<host orientation>:<guest turn, degrees>[:<named>] ...:
    // the turn a film in a film's own window is given on the display, in
    // degrees, 0 for upright. <sdk> is major * 100 + minor, the orientation a
    // UIInterfaceOrientation number, the turn what the guest gave the film's
    // window, and <named> the orientation it gave the player. See
    // filmTurnInItsWindow.
    if (argc >= 3 && !strcmp(argv[1], "--film-landscape")) {
        for (int i = 2; i < argc; ++i) {
            int sdk = 0, host = 0, named = 0;
            double turn = 0;
            char rest = 0;
            if (sscanf(argv[i], "%d:%d:%lf:%d%c", &sdk, &host, &turn, &named, &rest) != 4 &&
                (named = 0, sscanf(argv[i], "%d:%d:%lf%c", &sdk, &host, &turn, &rest)) != 3) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            printf("%s\t%d\n", argv[i], filmTurnInItsWindow(sdk, host, turn, named));
        }
        return 0;
    }
    // What NSGetSizeAndAlignment answers a guest: the width and alignment of
    // one type in *its* address space, and where the next one begins. Every
    // number here differs from the host's own answer for the same string,
    // which is why the guest cannot simply be forwarded to it.
    // --floatcmp <helper> <x> <y> ...: what each comparison helper answers,
    // through floatCompare -- the one function LibcBridge and the
    // interpreter's own loop both answer with. A double or a float by the
    // helper's name; "nan" is a NaN.
    if (argc >= 5 && !strcmp(argv[1], "--floatcmp")) {
        for (int i = 2; i + 2 < argc; i += 3) {
            ios32::FloatCmp kind;
            bool vfp = false, single = false;
            if (!ios32::floatCompareFor(argv[i], &kind, &vfp, &single)) {
                printf("%s\t?\n", argv[i]);
                continue;
            }
            auto num = [](const char* t) {
                return !strcmp(t, "nan") ? NAN : strtod(t, nullptr);
            };
            double x = num(argv[i + 1]), y = num(argv[i + 2]);
            if (single) {
                x = static_cast<float>(x);
                y = static_cast<float>(y);
            }
            printf("%s\t%s\t%s\t%d\n", argv[i], argv[i + 1], argv[i + 2],
                   ios32::floatCompare(kind, vfp, x, y));
        }
        return 0;
    }
    if (argc >= 3 && !strcmp(argv[1], "--typewalk")) {
        for (int i = 2; i < argc; ++i) {
            const char* p = argv[i];
            // Walked to the end rather than asked once, because a caller uses
            // this to step through a whole encoding and the interesting
            // failure is a step that does not move.
            for (int guard = 0; *p && guard < 64; ++guard) {
                uint32_t size = 0, align = 0;
                const char* next = ios32::guestTypeExtent(p, &size, &align);
                if (!next || next == p) {
                    printf("%s\t?\n", argv[i]);
                    break;
                }
                printf("%s\t%.*s\t%u\t%u\n", argv[i],
                       static_cast<int>(next - p), p, size, align);
                p = next;
                // The offset a method encoding carries after each type.
                while (*p >= '0' && *p <= '9') ++p;
            }
        }
        return 0;
    }
    // Which encoding a guest method is registered under, which is what decides
    // how a framework reads its result. The guest's own metadata is a 32-bit
    // ABI's reading of the declaration -- CGFloat is `f` there and `d` here --
    // and registering that reading is how a list comes out with every row zero
    // high: UIKit reads a CGFloat out of the register libffi has not written.
    //
    // A protocol declared here rather than a framework's, so this asks the
    // same question on any host: what the process has loaded is what gets
    // consulted, and one registered in this process is loaded. Pairs of
    // selector and the guest's encoding follow.
    if (argc >= 4 && !strcmp(argv[1], "--protoenc")) {
        Protocol* proto = objc_allocateProtocol("Ios32EncodingProbe");
        if (proto) {
            // A CGFloat, an NSInteger and an object, spelled the way this
            // side spells them.
            protocol_addMethodDescription(
                proto, sel_registerName("ios32ProbeHeight:"), "d24@0:8@16", true, true);
            protocol_addMethodDescription(
                proto, sel_registerName("ios32ProbeCount:"), "q24@0:8@16", true, true);
            protocol_addMethodDescription(
                proto, sel_registerName("ios32ProbeObject:"), "@24@0:8@16", true, true);
            // And a delegate's object answer: the caller, then a row.
            protocol_addMethodDescription(
                proto, sel_registerName("ios32ProbeView:titleForRow:"), "@32@0:8@16q24", true,
                true);
            objc_registerProtocol(proto);
        }
        for (int i = 2; i + 1 < argc; i += 2) {
            printf("%s %s\t%s\n", argv[i], argv[i + 1],
                   ObjCBridge::methodEncodingToRegister(argv[i + 1], argv[i]).c_str());
        }
        return 0;
    }
    // --gl-entries NAME...: where GlesBridge::call's switch enters for each
    // name, as the bridge works it out at load (GlesBridge::entrySection): a
    // case number, `prelude`, or 0 for the whole chain. The GL bridge itself is
    // the phone's and has no chain here, but the table and its bisection are
    // built on both, and the suite asks this for every name the chain spells
    // out and holds the answers to the chain's own text
    // (check_a_gl_name_enters_at_its_arm).
    // --cgdevice asks what the CoreGraphics bridge answers where an iPhone of
    // iOS 9 and this host's CoreGraphics differ: the pixel formats a bitmap
    // context is made in, colour spaces by name, decoded and encoded PNGs,
    // and the geometry's denormals. See the probe.
    if (argc >= 2 && !strcmp(argv[1], "--cgdevice")) return cgdeviceprobe::run();
    // --audiodevice asks the rules the audio bridge puts in front of
    // AudioToolbox where an iPhone of iOS 9 and this host's answer
    // differently: the queue formats it makes, the session's property sizes,
    // the system sound's status and the Ogg file refused. See the probe.
    if (argc >= 2 && !strcmp(argv[1], "--audiodevice")) return audiodeviceprobe::run();
    // --audiosession puts what tools/devprobe's fw_audiosession.m asks an
    // iPhone 5 to the guest's audio session as the audio bridge keeps it:
    // whether AVAudioSession made it, and the rate it runs at once a rate is
    // preferred. See the probe.
    if (argc >= 2 && !strcmp(argv[1], "--audiosession")) return audiosessionprobe::run();
    if (argc >= 2 && !strcmp(argv[1], "--gl-entries")) {
        for (int i = 2; i < argc; ++i) {
            const uint16_t e = GlesBridge::entrySection(argv[i]);
            if (e == GlesBridge::kEntryPrelude) printf("%s prelude\n", argv[i]);
            else printf("%s %u\n", argv[i], e);
        }
        return 0;
    }
    // --mach-ports <bundle id>...: the ports a guest of each identifier is
    // given, as the launch decides it -- once with an image that carries no
    // collector that stops threads by port and once with one that does --
    // as "constant" or "own" each. See setMachThreadsForGuest.
    if (argc >= 2 && !strcmp(argv[1], "--mach-ports")) {
        for (int i = 2; i < argc; ++i) {
            ios32::setMachThreadsForGuest(argv[i], false);
            const bool without = ios32::machThreadsHonest();
            ios32::setMachThreadsForGuest(argv[i], true);
            const bool with = ios32::machThreadsHonest();
            printf("%s %s %s\n", argv[i], without ? "own" : "constant", with ? "own" : "constant");
        }
        return 0;
    }
    if (argc < 2) {
        fprintf(stderr,
                "usage: m32run <image.i32> [--imports] [--classes N]\n"
                "       m32run --build-image <macho> <out.i32>\n"
                "       m32run --macho-frozen [--tamper field|table|launcher] [fuzz] <macho> record | <record> | list <line>\n"
                "       m32run --image-format\n"
                "       m32run --image-open <image.i32>...\n"
                "       m32run --image-pack <image.i32> <packed.i32>\n"
                "       m32run --image-unpack <packed.i32> <image.i32>\n"
                "       m32run --image-expanded <packed.i32> <file>\n"
                "       m32run --interpreter-format [refusal [<row>=<value>]]\n"
                "       m32run --fpwatch-births\n"
                "       m32run --lower-format\n"
                "       m32run --lower-diff gen|words <records> <seed> record | <record> | list <line>\n"
                "       m32run --lower-diff frozen-image <macho> record | <record> | list <line>\n"
                "       m32run --lower-diff decode <image.i32 | macho>... | bytes <hex> arm|thumb <address>\n"
                "       m32run --interpreter-diff lockstep <image.i32> | corpus <image.i32> | gen <records> <seed>\n"
                "                            then <record> | list <line>\n"
                "       m32run --interpreter-diff record <32 hex digits> <pc> [seed [K]]\n"
                "       m32run --interpreter-diff vfp [<record> | list <group>]\n"
                "       m32run --interpreter-diff neon [<record> | list <group>]\n"
                "       m32run --guest-memory-bench [runs [rounds]]\n"
                "       m32run --guest-memory-diff [--tamper answer] <trace>...\n"
                "       m32run --guest-memory-fuzz [--tamper map|close|prot] <sequences> <seed> record | <record> | list <line>\n"
                "       m32run --glsl-frozen [--fuzz N] [--tamper] ff | glk | <dir> record | <record> | list <line>\n"
                "       m32run --glsl-say [--fuzz N] [--kinds] [--lines] ff | glk | <dir> ...\n"
                "       m32run --unzip <app.ipa> <dest-dir>\n"
                "       m32run --unzip-frozen [--tamper tree|bar|result] <directory | app.ipa> record | <record> | list <line>\n"
                "       m32run --encoding <type-encoding>...\n"
                "       m32run --gl-entries <name>...\n"
                "       m32run --mach-ports <bundle id>...\n"
                "       m32run --cgdevice\n"
                "       m32run --audiodevice\n"
                "       m32run --audiosession\n"
                "       m32run --runtime-classes\n"
                "       m32run --cf-hash [list]\n"
                "       m32run --written-constants <symbol>...\n"
                "       m32run <image.i32> --neon-registers <addr>\n");
        return 2;
    }
    bool show_imports = false, do_run = false, trace = false, use_bridge = true;
    // --regions asks GuestMemory what bound every bridge shim would put on a
    // pointer into each of the regions listed below. The answer is not the end
    // of the region the address is in but the end of the whole run of regions
    // that abut it, and nothing else in the output shows that: a shim either
    // rejects an object straddling __DATA and __BSS or follows a pointer into
    // a hole, and both look like a fault somewhere else entirely.
    bool show_regions = false;
    // --dispatch drives the libdispatch shims with no guest of its own. The
    // queues are worth pinning and cannot be reached any other way: the app
    // the cross-validation tests run against imports nothing of libdispatch,
    // so there is no trap that leads to them. The blocks are literals built
    // here, and their invoke is an import trap that does nothing, because the
    // interpreter runs the image's own lowered code and not bytes written at
    // run time -- what is under test is the order they are run in, which the
    // bridge's own log reports.
    bool do_dispatch = false;
    bool do_sources = false;
    bool do_uuid = false;
    // --blocks asks what a native block this bridge builds for the guest
    // actually stands for. The whole difficulty is a lifetime: the guest builds
    // its literal in a frame, hands it to a framework, and the framework calls
    // it whenever it likes -- which on a phone was long after the frame had
    // been written over by the next callback, twice, in two different apps. So
    // what has to be checked is not that a block runs but that what it would
    // run against survives the frame being reused, and that a wrapper is not
    // spent per call for the privilege. Every literal here is built by hand at
    // the address the crash log named; the invoke is never branched to.
    bool do_blocks = false;
    // --digest checks the incremental CommonCrypto shims against the shape of
    // frame a real caller gives them. A guest can lay out one
    // context and a twenty-byte digest immediately behind it, and live with
    // its saved registers behind that; a shim that writes a whole context
    // where the digest goes is silent until the caller returns into whatever
    // landed in its spill slot. So the probe keeps a poisoned guard past the
    // digest and reports it alongside the answer.
    bool do_digest = false;
    // --iostreams drives the libstdc++ string and file streams with no guest
    // of its own, which is the only way to see them: the guests that want
    // them reach a stream from inside a song or a shader compile, and what is
    // under test is an ABI the guest reads rather than a value it prints. So
    // the probe builds each stream at a known address, reads its vptrs back
    // the way a guest's own inlined code does -- load the vptr, take the word
    // three in front of it, add that to `this` -- and reports what it found,
    // along with the characters that came back out.
    bool do_iostreams = false;
    // --dsp runs the signed most-significant-word multiplies one record at a
    // time on chosen registers, which no staged image may contain all of.
    bool do_dsp = false;
    // --loads lists the image's +load methods in the order the launcher runs
    // them, by the class each is on.
    bool do_loads = false;
    bool do_isawords = false;
    bool do_superwalk = false;
    // --identity asks the C bridges who they say the guest is and what
    // machine it is on. Nothing else can see it: the answers are read by an
    // SDK compiled into the guest, compared against something it was built
    // with, and never printed -- a licence is signed for one process name and
    // an engine that checks it simply throws when the name it reads is not
    // that. The probe asks through every route at once, because the finding is
    // nearly always that two of them disagree.
    bool do_identity = false;
    // --device-facts asks sysctl, uname, host_info, sysconf, getrlimit,
    // sigaction and the rest what the machine and the system are, call for call
    // as tools/devprobe asks them on a phone, and prints each answer as the
    // probe's own JSON: tests/checks/objc_standins.py lays it beside what an
    // iPhone 5 on iOS 9.0.2 said. See core/host/m32run/probe_devicefacts.cpp.
    bool do_device_facts = false;
    // --netnames asks if_nametoindex, if_indextoname, if_nameindex,
    // getifaddrs, the route table's interface list and SIOCGIFCONF what the
    // network interfaces are, call for call as tools/devprobe's
    // net_ifname.m asks them on a phone, and prints each answer as the
    // case's own line; and then binds a socket to an interface by the
    // guest's number (IP_BOUND_IF), which the case does not ask. See
    // core/host/m32run/probe_netnames.cpp.
    bool do_netnames = false;
    // --scanf drives fscanf over a real file the way a guest does, and
    // prints what the host's own libc answers beside it. The
    // second half is the point: what is under test is not whether the shim
    // returns something sensible but whether it returns *the same thing*, and
    // the difference that mattered was between 0 and EOF on the last read of
    // a file that ends, as text files do, with a newline.
    bool do_scanf = false;
    // --format lays a guest's own variadic argument area out by hand and asks
    // what the bridge reads back out of it. Nothing else can: a conversion that
    // takes the wrong number of words does not fail, it prints the neighbouring
    // one -- and a neighbouring word inside a sentence the guest composed is a
    // number that looks like an answer. A guest that posts its score can post
    // a neighbouring word instead, and the only witness is the person reading
    // it.
    //
    // Each --format is one case: the format string, then the words the guest
    // pushed, up to the next flag. The first goes in r3 and the rest on the
    // stack, which is where a caller of stringWithFormat: leaves them.
    std::vector<std::vector<std::string>> format_cases;
    // --cfnet asks the CFNetwork group what it answers, which is the only way
    // to see it: a guest that imports it can reach these behind a download it
    // takes minutes of gameplay to start, and what is under test is a set of
    // constants nothing downstream prints. Two of them decide whether a
    // refused download ends as an error or as a wait -- a stream status of
    // "not open" and a read of zero bytes are both things a caller settles
    // down to poll on -- so they are worth a check that does not need a phone.
    // The percent-escaping shims ride along because they are the other half of
    // the same import list and the only part of it that has a right answer.
    bool do_cfnet = false;
    // --nocopy drives the four "NoCopy" initialisers with a pointer into the
    // guest window. Their contract is that the object keeps the pointer and
    // then frees it, and the second half cannot be kept for a guest address:
    // the block came out of the guest's own arena, libmalloc never saw it, and
    // the free aborts the process inside Foundation's initialiser. Nothing
    // downstream reports that, because there is no downstream -- the app is
    // gone. Sixteen of the staged apps ask for one of these four, and the only
    // way to see the answer without a phone is to make the call here.
    bool do_nocopy = false;
    bool do_coredata = false;
    std::vector<std::string> coredata_args;
    bool do_callslices = false;
    // --heapbooks fills the guest heap's books the way a Mono app does -- a
    // great many small blocks, half of them given back -- and then forgets
    // them the way a retired session does, and says what that gave back. See
    // GuestHeap::forgetBlocks.
    bool do_heapbooks = false;
    // --heapleftovers frees a large block and a small one and says what the
    // next owner of each one's bytes finds there. See GuestHeap::release.
    bool do_heapleftovers = false;
    // --heap-holes gives a heap of its own and a model that reads every hole
    // the same requests, and says whether the blocks landed in the same
    // places and how long twenty thousand of them took with twenty thousand
    // holes to choose from. See GuestHeap::allocLocked.
    bool do_heapholes = false;
    // --runloops turns run loops the way a guest's own thread does -- through
    // ObjCBridge::turnGuestRunLoop, on threads of this harness's -- and then
    // stops them the way a session's end does. Google Analytics' GAIThread is
    // -[NSRunLoop run] for ever, and a session with it inside kept its whole
    // image mapped on the phone; what has to be seen is that the turning
    // still answers what NSRunLoop answers, and that the stop reaches it.
    bool do_runloops = false;
    // --threads runs one guest thread through its whole life: created, run
    // on a host thread of its own, exited from inside itself, and joined. The
    // exit is the part that cannot be seen any other way -- a thread that
    // ends by returning proves nothing about pthread_exit, which reaches the
    // same end from a frame that will never be unwound -- and a thread still
    // running after it would go on into code it has already left, which from
    // outside the guest looks like nothing at all until it faults.
    bool do_threads = false;
    // --excl drives the exclusive monitor from the app's own LDREX/STREX, and
    // then from two host threads at once. The last case is the only one that
    // can see what the monitor is for: a lost increment there is two guest
    // threads that both believed they held the same word, which is what an
    // unconditional STREX gives every guest mutex built on these. Only an app
    // whose own code contains the instructions can be asked -- of the four
    // staged here that is one alone, because the other three reach every
    // atomic they need through libSystem, which is bridged.
    bool do_excl = false;
    // --parallel drives the bridge from several host threads at once, which
    // is the arrangement guest threads on host threads of their own will be.
    // See the block itself for what it asserts.
    bool do_gmutex = false;
    // --turnwatch asks who the stall watch may take the turn from, and what
    // it calls a guest that only ever traps. See the block.
    bool do_turnwatch = false;
    // --pumplend lends the turn from inside what the audio pump runs the
    // guest's callbacks as, to a holder that gives it back only by offering:
    // whether it comes back. IOS32_PUMP_HERE=0 is the arm that has to see it
    // not come back.
    bool do_pumplend = false;
    // --slowcalls holds the turn in a guest loop whose every call takes the
    // host fifteen milliseconds, and asks whether the main thread gets in.
    bool do_slowcalls = false;
    // --renderwakes posts a semaphore a guest thread is parked on from inside
    // a watch, as the audio pump watches a render callback, and asks whether
    // the post is written down and when the thread reads as having answered
    // it. IOS32_RENDER_SETTLE=0 is the arm that has to see the pump not ask.
    bool do_renderwakes = false;
    // --streamwait makes a stream write that has to wait for its reader,
    // through the generated forward and with the turn held, and asks whether
    // a framework thread can get into the bridge meanwhile.
    // IOS32_GEN_SECTION=1 is the arm that has to see it shut out.
    // --streamfamily asks the same of the rest of what a stream or a socket
    // is asked -- open, close, status, properties, scheduling -- each made to
    // wait as it would for a lock the framework's own thread holds.
    // --aliasblocks asks whether a perform that waits for the main thread is
    // still one when it is sent under the alias a displaced original is
    // given; IOS32_ALIAS_BLOCKS=0 is the arm in which it is not.
    bool do_streamwait = false;
    bool do_streamfamily = false;
    bool do_aliasblocks = false;
    // --lockblocks asks whether -lock waits outside the guest when it is
    // sent to a managed object context or a persistent store coordinator, as
    // it does sent to an NSLock; IOS32_CONTEXT_LOCK=0 is the arm in which it
    // does not.
    bool do_lockblocks = false;
    bool do_tokens = false;
    bool do_signals = false;
    // --sjlj drives the setjmp/longjmp exception chain through both doors it
    // can be reached by -- the bridge, and the interpreter loop that now
    // answers the pair without stopping -- and checks they are one chain.
    bool do_sjlj = false;
    // --ehcatch throws C++ pointers at a frame whose table it wrote, and says
    // which catches took them. See the probe.
    bool do_ehcatch = false;
    // --dyncast asks __dynamic_cast about objects and type_infos it wrote:
    // which subobject a downcast or a cross-cast lands on, and which are null.
    bool do_dyncast = false;
    // --hthreads is the scheduler itself: guest threads created through the
    // guest's own pthread_create, each running on a host thread of its own,
    // and *the harness never pumps*: a hosted thread must finish with no pump
    // anywhere. See the block for the two bodies it runs and what each of
    // them proves.
    bool do_hthreads = false;
    // --guardfault is a lazy bind's fault, run as the guest runs it: a page
    // mapped with no access, a Mach exception port for EXC_BAD_ACCESS, a guest
    // thread receiving on it, and a guest load through the page that the
    // thread answers. See the block.
    bool do_guardfault = false;
    // --loadbase is a load whose destination is the base register it writes
    // back to, in ARM and in Thumb, through the interpreter and the JIT, with
    // the loads beside it whose write-back must still happen. See the block.
    bool do_loadbase = false;
    // --nullfield is a field read out of a null object and then followed, and
    // every other form of load from the null page: where each faults, what a
    // SIGSEGV handler of the guest's own is told of it, and what the fault
    // report says of the address. See the block.
    bool do_nullfield = false;
    // --sigill [unhandled|unsupported] is an instruction the processor
    // refuses -- UDF, BKPT, a read of CP15, AESE -- run behind sigsetjmp with a
    // SIGILL and SIGTRAP handler of the guest's own, which leaves by
    // siglongjmp or returns past the instruction; or with no handler, or at an
    // instruction the interpreter does not run. See the block.
    bool do_sigill = false;
    const char* sigill_mode = nullptr;
    // --sigleave is a guest's SIGSEGV handler that leaves neither by
    // sigreturn nor by longjmp -- it raises its signal again, raises an
    // exception, or faults itself -- and the fault after it on the same
    // thread, in the same session and in the next. See the block.
    bool do_sigleave = false;
    // --heapbits is where malloc's blocks are: that the first of them have
    // bits 30 and 31 clear, as a device's did, that a routine which clears
    // bit 30 of a heap pointer still reads through it, and that the heap
    // answers alike for a block of either arena once the low one is used up.
    // With IOS32_LOW_MALLOC=0 it is the one arena above. See the block.
    bool do_heapbits = false;
    // --backtrace is the guest's backtrace(): frame records written on the
    // main context's stack, r7 and lr set as a caller leaves them, and what
    // the call puts in the buffer for each -- the chain, a buffer too small
    // for it, a record below the one before, a misaligned one, a chain on
    // some other stack. With IOS32_GUEST_BACKTRACE=0 it is no frames. See the
    // block.
    bool do_backtrace = false;
    // --sourceloop is a guest run loop source: what its schedule and cancel
    // callbacks are given for the loop and the mode, and whether a source
    // signalled and woken through that loop is performed by a guest thread
    // inside CFRunLoopRun. See the block.
    bool do_sourceloop = false;
    // --cfcontext is the retain and release of the context a guest gives a
    // CoreFoundation timer, observer, file descriptor, run loop source, and a
    // stream's, a host's and a net service's client: when each is called, on
    // what, and what the callbacks are given. See the block.
    bool do_cfcontext = false;
    // --callbackwords is where the words past the fourth go of a call made
    // into the guest. See the block.
    bool do_callbackwords = false;
    // --bonjour-nobody is what a guest is told of a search for a Bonjour
    // type the launcher's NSBonjourServices does not list. See probe_bonjournobody.cpp.
    bool do_bonjournobody = false;
    // --shown-images is when the bytes are read of an image over a buffer
    // the guest goes on writing. See probe_shownimages.cpp.
    bool do_shownimages = false;
    // --faultstacks is the cost of the above, counted. Every host thread that
    // runs guest code arms an alternate signal stack of half a megabyte, and
    // those used to be allocated once per thread and never freed -- which is
    // free when threads are made at launch and ruinous when a queue makes one
    // per frame. So: many threads, one after another, and the number of
    // alternate stacks the process has ever allocated has to stay near the
    // number alive at once rather than the number that have ever run.
    bool do_faultstacks = false;
    // --tstacks asks where a guest thread's stack is: below the main context's
    // stacks and in the order a device lays them out, which a guest's
    // collector can depend on without knowing it. See kGuestThreadStackTop.
    bool do_tstacks = false;
    // --rtsched is a guest thread at a real-time priority and the context
    // below it: what that context is made to wait for, as one core made it.
    // Each thread it makes is held short of its first instruction until the
    // bridge stands aside for it (ObjCBridge::holdThreadStartsForProbe);
    // IOS32_RT_HANDOFF=0 is the arm that loses.
    bool do_rtsched = false;
    // --launchturn asks when the host is told that a guest turned the main
    // run loop inside its launch: once, at the first turn, and never for a
    // turn outside one. See the block.
    bool do_launchturn = false;
    // --firstdisplay asks which layers of a tree are given their picture when
    // the host draws what a launch's commit would have: the ones that need
    // one, parents first, nothing hidden. See the block.
    bool do_firstdisplay = false;
    // --plaincf fills containers made with null callbacks through the C
    // functions and asks them through sends, with the same words: the two
    // have to agree about what a key is. See the probe.
    bool do_plaincf = false;
    // --containers fills and asks containers made with callbacks of a guest's
    // own, and says which each call ran. See core/host/containers_probe.mm.
    bool do_containers = false;
    // --viewstore keeps the context a view's -drawRect: was handed and draws
    // into it afterwards, as a game of the era did: whether the next display
    // of the view shows it. See the probe.
    bool do_viewstore = false;
    // --contextbytes asks where the bytes of a bitmap context CoreGraphics
    // allocated are for the guest, and reads and writes them from both sides.
    bool do_contextbytes = false;
    // --skippad makes images from frames in pixel formats that skip a byte,
    // through the guest's own C calls, and reads back what the host was
    // handed: whether the skipped byte is 0xFF there. See the probe.
    bool do_skippad = false;
    // --cgrelease makes an image a frame from one provider over a guest
    // buffer and releases each, five hundred times: whether the host still
    // holds them at the end of the turn. See the probe.
    bool do_cgrelease = false;
    // --dyinghandle hands an animation over from inside its own -dealloc and
    // ends a turn there: how many releases the handle table sends an object
    // it could take no reference to. See the probe.
    bool do_dyinghandle = false;
    // --staleentry <signed|plain|object|subclass> leaves the table an entry whose
    // object went without emptying it and hands over what has the address
    // next: a block that is no object, or an object of another class. See
    // the same probe.
    const char* stale_entry = nullptr;
    // --lastheld makes a data provider, a colour space and an image from them
    // a turn, as a guest does, and lets them go: how many entries of the
    // handle table are left naming what CoreGraphics has freed.
    bool do_lastheld = false;
    // --viewbytes asks for the image a view's bytes are drawn from, for a
    // frame whose fourth byte is zero, partial and 0xFF: whether an opaque
    // view's is made without alpha and that byte 0xFF. See the probe.
    bool do_viewbytes = false;
    // --ownmain is a guest NSThread subclass sent -start and a guest
    // NSOperation subclass handed to a queue: whether the -main each
    // overrides is run as a thread's body, and whether the state a queue
    // reads of an operation is answered. IOS32_OWN_THREAD_MAIN=0 is the arm
    // that has to see both declined.
    bool do_ownmain = false;
    // --startsbehind is a guest NSThread sent -start by a main context that goes on
    // working, that stops for a wait, and whose run loop sleeps; see
    // ObjCBridge::startBehindMain.
    bool do_startsbehind = false;
    // --kernelsources DIR makes dispatch sources of a file and a directory in DIR,
    // of processes and of signals, and prints what each is told.
    std::string kernel_sources_dir;
    // --onceperform is a perform the guest queued for the main thread coming
    // due while another thread has the guest for longer than a callback
    // waits: whether it waits for the guest, as a delivery made once does.
    // IOS32_ONCE_PERFORM_WAITS=0 is the arm that has to see it declined.
    bool do_onceperform = false;
    // --mainhops is a guest thread's UI send while the main context waits
    // for that thread's mutex, or sleeps: whether the wait takes the send.
    // IOS32_MUTEX_WAIT_HOPS=0 and IOS32_MAIN_SLEEP_HOPS=0 are the arms that
    // have to see it wait.
    bool do_mainhops = false;
    // --mainsleep is the main context's libc sleeps: two hundred of a
    // millisecond while a worker sends to the main thread, a hundred thousand
    // of a microsecond, and one long one with a send part of the way in --
    // how long each lasted and what became of the sends.
    // IOS32_MAIN_SLEEPS=0 is the arm in which they all come back at once.
    bool do_mainsleep = false;
    // --hotwindow <addr> runs one long guest call in slices and says how
    // many of its instructions the instrumented loop ran for the profile the
    // interpreter arms itself: a window of each report period, where it was
    // every instruction from the arming on. IOS32_HOTARM lowers the trigger
    // so the call can reach it, and IOS32_HOTWINDOW=1 is the whole period.
    uint32_t hotwindow_fn = 0;
    // --hotthreads <addr> runs a guest function on two host threads, an
    // interpreter each, and arms and reports the frame's profile on one
    // across a call that arms its own on the other, in each order: it says
    // how many instructions each thread ran in the instrumented loop on a
    // profile's account at each step. See probe_hotthreads.cpp.
    uint32_t hotthreads_fn = 0;
    // --cpucensus <addr> takes the census of host threads the app logs every
    // ten seconds, by hand, over threads whose spending is known: a guest
    // thread going round the function at <addr>, a named host thread, a
    // queue's block, and this thread asleep; and before them the process
    // asleep, for what the line says the process did. See
    // probe_cpucensus.cpp.
    uint32_t cpucensus_fn = 0;
    // --step-unverified has Interpreter::stepOne run the first record of the
    // image that nobody has verified and that only computes, and says what
    // became of the record and of the step. See probe_stepunverified.cpp.
    bool do_stepunverified = false;
    // --condsignal is a signal sent to a condition the guest waits on while
    // the signaller holds the condition's lock across the end of one of the
    // wait's passes: whether the wait returns for it. IOS32_COND_OWED=0 is
    // the arm that has to see it lost.
    bool do_condsignal = false;
    // --oneatatime is six answers that have to keep a second guest thread
    // out while a first is inside: a stream held with flockfile (and a
    // plain stdio call on it), the mutex shared_ptr's atomic functions take,
    // @synchronized, an atomic C++ property's copy, std::call_once and a
    // function-local static's guard. IOS32_GUEST_MUTEX=0 is the arm in which
    // the first four have to be seen to let it in. See
    // probe_oneatatime.cpp.
    bool do_oneatatime = false;
    // --mainwaits is what a wait for another thread's work answers, on the
    // main context and on a thread: a dispatch group's, and a dispatch, a
    // Mach and a POSIX semaphore's. See probe_mainwaits.cpp.
    bool do_mainwaits = false;
    // --setwaitname is three more of the same kind: <future>'s set, which
    // has to take the shared state's mutex so as not to land between a
    // waiter's look and its wait (a probe-only hold puts a waiter there),
    // dispatch_block_wait on a block out on a thread of its own, and a
    // thread's name, which is each thread's. See probe_setwaitname.cpp.
    bool do_setwaitname = false;
    // --piperead is a read of a pipe of the guest's own, made by one thread
    // before another has written it: whether the writer gets into the bridge
    // while the reader waits. IOS32_PIPE_READS_LENT=0 is the arm that has to
    // see it kept out.
    bool do_piperead = false;
    // --pipeclose is a close of a pipe's write end while a stream made of it
    // with fdopen still holds bytes: whether they are written, to a reader or
    // to nobody, which is a SIGPIPE.
    bool do_pipeclose = false;
    // --cfsocket is a CFSocket made with no callbacks: whether it is made,
    // connects to a listener on 127.0.0.1, sends and receives through its
    // descriptor, and gives the descriptor back when it is invalidated.
    // IOS32_CFSOCKET_PLAIN=0 is the arm that answers NULL.
    bool do_cfsocket = false;
    // --threadstate is thread_get_state about a parked guest thread, asked
    // with flavour 1 and room for 17 words, for 70 and for 144, and with
    // flavour 9: the count answered, the first two words, where sp sits and
    // what is behind the registers; then thread_set_state in the unified
    // form. IOS32_THREAD_STATE_UNIFIED=0 is the arm with no unified form.
    bool do_threadstate = false;
    // --stopbound is a thread_suspend that outlasts the bound on it: a guest
    // thread that stops another and goes on running for three bounds, and
    // one that stops another and ends. IOS32_LONGEST_STOP is the bound in
    // seconds; IOS32_STOP_WHILE_ASKED=0 is the arm in which it runs from the
    // stop whoever is still at work.
    bool do_stopbound = false;
    // --rbwalk is a libstdc++ red-black tree of seven nodes walked both ways
    // through the app's own imports of std::_Rb_tree_increment and
    // _Rb_tree_decrement: the order, and how many steps left the loop.
    // IOS32_ARITH_FAST=0 is the arm in which each one does.
    bool do_rbwalk = false;
    // --import-cases [write] FILE: what the bridge answers for each import
    // the loop answers itself, on a corpus of inputs, held to FILE or written
    // to it. See probe_importcases.cpp.
    std::string importcases_path;
    bool importcases_write = false;
    // --import-fault: each import the loop answers itself that writes, into a
    // read-only page, by the bridge's door and from a guest routine on each
    // engine. See probe_importfault.cpp.
    bool do_importfault = false;
    // --lateimport asks _dlsym for two functions the app does not import and
    // calls them: whether a trap made after the load is answered in the
    // interpreter's loop, and where it enters LibcBridge::call.
    bool do_lateimport = false;
    // --emptypackets is a compressed audio queue handed buffers whose packet
    // descriptions are all of no bytes, and started: whether the start
    // returns, which it does not if AudioToolbox is given them.
    bool do_emptypackets = false;
    // --threadshell is a guest with a thread class of its own that keeps a
    // word in the main thread's NSThread, at its class's ivar: whether the
    // word is still there when it is read. IOS32_THREAD_SHELL=0 is the arm
    // that has to see it gone.
    bool do_threadshell = false;
    // --containerkind is a guest view controller whose -navigationController
    // answers an object that is no UINavigationController: who is handed
    // that answer. IOS32_CONTAINER_KIND=0 is the arm that hands it to a
    // framework.
    bool do_containerkind = false;
    // --lentbuffers sends a guest's own NSString and NSData the methods that
    // fill a buffer of the caller's, with buffers of this side's. See
    // core/host/m32run/probe_lentbuffers.cpp.
    bool do_lentbuffers = false;
    // --initialises makes classes with a +initialize of a guest's code and
    // asks to whom it is sent, by whose first message, and what a second
    // thread finds while it runs. See core/host/m32run/probe_initialises.cpp.
    bool do_initialises = false;
    // --relaunchorder is a class listed before the one it descends from, made
    // by two bridges in turn: whether the second launch has the class above
    // before it looks at the one below. See the probe.
    bool do_relaunchorder = false;
    // --relaunchprefix is one app launched twice by two bridges in turn: the
    // prefix its classes are registered under, and whether a framework
    // controller's class and the app's own are taken for the app's, on each
    // launch. See the probe.
    bool do_relaunchprefix = false;
    // --levelclock is the time a stand-in accelerometer reading is stamped
    // with, on a host that has been up ten days: what a guest that starts its
    // last reading's time at zero takes the first interval to be.
    // IOS32_LEVEL_CLOCK=0 is the arm that has to see the ten days.
    bool do_levelclock = false;
    // --unitformat sets a render callback on an output unit the guest set no
    // stream format on, and asks what format the callback is asked in: the
    // unit's own, a buffer per channel. And what an iPhone OS 2 guest's unit
    // answers, and the rate a guest's unit starts at and is initialised at:
    // its session's. IOS32_ERA_AU_FORMAT=0 is the arm that has to see that
    // guest given today's Float32, IOS32_UNIT_FORMAT_SYNC=0 the one in which
    // no channel asks, and IOS32_UNIT_SESSION_RATE=0 the one in which the
    // unit keeps its own rate while the session's moves.
    bool do_unitformat = false;
    // --blockscope is a framework calling a method of the guest's with a
    // block of its own, in its frame or on the heap: whether a reference to
    // the block is left when the call returns, by a guest that only called
    // it and by one that kept it. IOS32_BLOCK_SCOPE=0 is the arm that takes
    // one on arrival; IOS32_BLOCK_POLYFILL=0 hands a framework the guest's
    // class method.
    bool do_blockscope = false;
    // --ptrreturn is a framework calling methods of the guest's that return
    // a pointer -- -bytes of a class under NSData, a C string, a token, a
    // selector -- and reading through what it is handed: the window's base
    // plus the guest's word, the token's object, the selector registered.
    // And the guest's own sends of them, which get the word back.
    bool do_ptrreturn = false;
    // --pointervalue is the other way: a word of the guest's that went out
    // as a pointer into the window, coming back -- -pointerValue and
    // -getValue: of what +valueWithPointer: made, a struct's pointer field,
    // an invocation's argument, a `void **` filled and a pointer answered
    // through NSInvocation -- as the word, the address's distance from the
    // window's base, and a host pointer outside it as its low half. Run it
    // with IOS32_GUEST_MEMORY_SKEW as well, which puts the base where its
    // low half is not zero. See core/host/m32run/probe_pointervalue.cpp.
    bool do_pointervalue = false;
    // --literals asks every short constant string of the image whether it is
    // an object of its own: not a tagged pointer, its own address again from a
    // copy, and not what a substring with the same text reaches the guest as.
    // See core/host/m32run/probe_literals.cpp.
    bool do_literals = false;
    // --kvcscalars sets and reads a guest class's scalar ivars by key from
    // this side -- a float, a BOOL, each integer width -- and reads the
    // guest's bytes where its own code reads them; then nil, a key with no
    // ivar, a struct, an object, and a class that answers NO to
    // +accessInstanceVariablesDirectly. See
    // core/host/m32run/probe_kvcscalars.cpp.
    bool do_kvcscalars = false;
    // --observations asks what is held of an object the guest observes by
    // key path and of a camera's sample-buffer delegate: Foundation's and
    // AVFoundation's answers, measured here, and then the bridge's record of
    // an observation and its camera delegate, with instances of a class the
    // guest's way. See core/host/m32run/probe_observations.cpp.
    bool do_observations = false;
    // --dyld-versions is what dyld_get_program_sdk_version and its three
    // kin answer, through their traps: of headers made in guest memory with
    // LC_VERSION_MIN_IPHONEOS and without, and of the executable with and
    // without the SDK its Info.plist says; and dlsym of each. See the block.
    bool do_dyldversions = false;
    // --fixedlayout asks what is counted of an instance laid out the guest's
    // way -- a class whose chain up to NSObject is the guest's own, in an app
    // built by Xcode 11 or later -- and when it is freed: two classes laid out
    // as an image lays them out under a bundle that says Xcode 15, and an
    // instance of each let go of by every road a guest has. See
    // core/host/m32run/probe_fixedlayout.cpp.
    bool do_fixedlayout = false;
    // --holdblocks is a guest's block that carries no signature, as a receiver
    // and as an object an NSInvocation holds: -methodSignatureForSelector:
    // sent to the literal, -setTarget: of it, and -invoke from this side
    // reaching a method a category put on NSObject with the literal as self.
    // See core/host/m32run/probe_holdblocks.cpp.
    bool do_holdblocks = false;
    // --blockcounts lays guest blocks out as clang does for armv7 -- copy
    // and dispose helpers of guest code, __block variables with and without
    // helpers, a block that captured a block, captured objects whose
    // -dealloc counts itself -- and asks how the heap copies are counted:
    // _Block_copy and _Block_release, the ARC calls and the messages, a
    // release where the guest may not be entered and one from a host thread,
    // and dispatch_async's and dispatch_after's copy. See
    // core/host/m32run/probe_blockcounts.cpp.
    bool do_blockcounts = false;
    // --suspend asks what dispatch_suspend holds back and what its resume
    // lets go, through the guest's imports: a serial queue's async, barrier
    // and after blocks, a nested suspend and an over-resume, a block that was
    // already running, a queue aimed at a suspended one, a group's block and
    // its notify, a timer and a data source before their first resume, a
    // source cancelled before it, a dispatch_sync another thread's resume lets
    // go, and the main and a global queue, which libdispatch does not
    // suspend. See core/host/m32run/probe_suspend.cpp.
    bool do_suspend = false;
    // --audioinfo asks the host's AudioToolbox for a file's info dictionary as
    // a caller whose pointers are four bytes asks it, through the rule the
    // audio bridge applies (ios32::audioReferenceAtGuestWidth), and says what
    // the bridge then does with the reference. See
    // core/host/m32run/probe_audioinfo.cpp.
    bool do_audioinfo = false;
    // --aldiff [CYCLES] asks Apple's OpenAL and the AVAudioEngine backend the
    // same calls, each through an AlBridge of its own, prints the two answers
    // to every step side by side with DIFF where they differ, and then the
    // memory each keeps over CYCLES screen-like cycles (8 by default). It
    // makes no sound. See core/host/m32run/probe_aldiff.cpp.
    bool do_aldiff = false;
    int aldiff_cycles = 8;
    // --alvisit [ROUNDS] destroys, through the bridge on Apple's OpenAL, a
    // context after another has been made current in its place, ROUNDS times
    // (20 by default), and says "survived" -- under libgmalloc the old way
    // (IOS32_AL_DESTROY_DETACH=0) dies on the device's IO thread instead. See
    // core/host/m32run/probe_alvisit.cpp.
    bool do_alvisit = false;
    int alvisit_rounds = 20;
    // --alclose [ROUNDS] closes, through the bridge, a device whose context is
    // still current and whose source plays, ROUNDS times (20 by default) on
    // each backend, and says "survived": libgmalloc catches a write into what
    // the close freed. See core/host/m32run/probe_alvisit.cpp.
    bool do_alclose = false;
    int alclose_rounds = 20;
    // --alinterrupt [ROUNDS] puts the AVAudioEngine OpenAL backend through
    // what the system does to audio -- interruptions, changes of
    // configuration, the media services reset, the background, a stop nothing
    // announces -- with the era's ways of answering them, another thread
    // asking the engine all the while, and then ROUNDS interruptions and
    // ROUNDS new engines with the footprint after each (10 by default). See
    // core/host/m32run/probe_alinterrupt.cpp.
    bool do_alinterrupt = false;
    int alinterrupt_rounds = 10;
    // --alsound plays sound: one script of scenes on Apple's OpenAL and on the
    // AVAudioEngine backend, each through an AlBridge of its own, heard through
    // the framework's output capturer and a tap on the engine's mixer, with
    // this process made inaudible first (and nothing played unless it reads
    // so), and prints what each made heard side by side. See
    // core/host/m32run/probe_alsound.cpp.
    bool do_alsound = false;
    // --almix renders the AVAudioEngine backend offline, through the engine's
    // own graph in AVAudioEngine's manual rendering mode, at 512, 1024 and
    // 2048 frames a render, and prints what it made of a script sample for
    // sample: the onset, the offsets, loops, a stream's processed count, a
    // queue of mixed formats, no click at a stop. Nothing reaches a device.
    // See core/host/m32run/probe_almix.cpp.
    bool do_almix = false;
    // --trampgaps calls guest methods whose encodings have a long double, an
    // array parameter, a struct with bitfields or a union by value from this
    // side, each through its trampoline, and compares the registers and the
    // stack the guest's code was entered with. See
    // core/host/m32run/probe_trampgaps.cpp.
    bool do_trampgaps = false;
    // --smallstret calls guest methods that return a struct of four bytes or
    // fewer from this side -- two shorts, two chars, a float, which the guest
    // returns through a pointer in r0, and an int, a short and three bits,
    // which it returns in r0 -- and asks encodingReturnsStret of each shape.
    // See core/host/m32run/probe_smallstret.cpp.
    bool do_smallstret = false;
    // --ffenable asks the rule ES 1.1's state queries are answered by --
    // es1Enabled and es1ArrayQuery -- whether each client array is on and
    // what it was described as, with the state a guest would have left, and
    // plays an engine's save and restore over it. See
    // core/host/m32run/probe_ffenable.cpp.
    bool do_ffenable = false;
    // --boolreturn is a framework calling methods of the guest's that return
    // a BOOL -- 2, 0, a word whose low byte is zero -- spelled `B` and `c`,
    // and reading the byte each trampoline hands back: 0 or 1 for a `B`, the
    // guest's own for a `c`. IOS32_GUEST_BOOL=0 is the arm in which the `B`
    // is the guest's word. See core/host/m32run/probe_boolreturn.cpp.
    bool do_boolreturn = false;
    // --statusbar asks the rule -[UIApplication statusBarFrame] is answered
    // by, guestStatusBarFrame, for the screens of the era each way up, the
    // bar shown and hidden. IOS32_STATUS_BAR_FRAME=0 is the arm in which it
    // answers nothing. See core/host/m32run/probe_statusbar.cpp.
    bool do_statusbar = false;
    // --ffshader reads the fixed-function fragment shader ffFragmentSource
    // generates, for one texture unit and for two: the rows of GL_REPLACE,
    // GL_DECAL and GL_ADD for a texture that has no colour and for one that
    // has no alpha, and whether the pair translates for Metal. See
    // core/host/m32run/probe_ffshader.cpp.
    bool do_ffshader = false;
    // --bridge asks the one question the scheduler could not answer: while the
    // main context is inside a callback, can a guest context on a host thread
    // of its own reach the bridge at all? That is what the section boundary
    // decides, and IOS32_BRIDGE_WIDE=1 is the arm that has to lose.
    bool do_bridge = false;
    bool do_parallel = false;
    // --slices runs a guest function twice, once in one go and once cut into
    // pieces, and compares where it ended up.
    //
    // ObjCBridge::callGuest runs every callback in kGuestSlice pieces so that
    // a decode which never calls out still reaches a point where the turn can
    // be given away, and the whole of that rests on a run boundary being
    // invisible to the guest. It is not obviously invisible: run() re-enters
    // runInner, which re-arms the fault handler and clears the two flags the
    // compiled-entry gate reads. Cut at every single instruction, which is the
    // harshest cut there is, the answer has to be the one the uncut run gave.
    bool do_slices = false;
    // --libm calls the maths shims the way a guest does: doubles split across
    // two core registers, floats in one, and modf's integral part written back
    // through a pointer. A missing one of these is not a wrong answer, it is a
    // dead guest thread -- a Mono worker stopped on `no bridge for
    // _exp2` -- and a right answer arrived at through the wrong registers is
    // indistinguishable from a missing one until something audible depends on
    // it. So the probe asks for the answers AND for whether each symbol was
    // answered at all.
    bool do_libm = false;
    // --strings drives the string shims over the cases their bound is for. They
    // read the guest's bytes where they lie now rather than through a copy, so
    // what has to be checked is not the ordinary answer -- the staged apps make
    // thousands of those -- but the three that were the copy's doing: a string
    // with no terminator before the end of its region, one longer than the cap,
    // and a destination overlapping its own source.
    bool do_strings = false;
    // --libcformat: printf, scanf, strtod, strtol, setlocale and nl_langinfo
    // through the bridge, over what tools/devprobe asked of iOS 9 on a device;
    // see check_libc_formats_answer_as_ios_9_did.
    bool do_libcformat = false;
    // --fpanswers: the floats, doubles and CGFloats the frameworks answer a
    // guest with, sent and called through the bridge under FPSCR with FZ and
    // without; see check_framework_floats_answer_as_ios_9_left_them.
    bool do_fpanswers = false;
    // --sqlite drives the SQLite bridge over a database in memory. Two things
    // are being asked, and neither is whether SQLite works: whether a handle
    // means the same thing on both sides for exactly as long as it should, and
    // whether a callback the guest registered is really entered. The second is
    // new -- exec used to drop the row callback on the floor -- and it is the
    // half a wrong answer is invisible in, because a query that silently
    // visited no rows returns SQLITE_OK like any other.
    bool do_sqlite = false;
    // --dataconst reads the framework constants whose width is not the same on
    // both sides back out of guest memory, as the guest would read them. Bound
    // and right are different claims and only the second is worth anything
    // here: an import trap is a fault with a name attached, and a constant
    // bound to the wrong number is a wrong number with nothing attached, which
    // is the worse of the two by a long way.
    //
    // Three groups, and the differences between them matter. The first is read
    // out of this host's own frameworks -- m32run links CoreGraphics and
    // Foundation -- so what CGRectNull and CGRectInfinite print is the
    // framework's own value narrowed, which is the whole claim. The second is
    // UIKit's, and this host has no UIKit at all: the doubles handed in are
    // what the simulator's UIKit holds, measured through dlsym, so for those
    // what is under test is the narrowing and not the lookup. The third is the
    // running image's own import sites, which is where the address of what was
    // written has to end up for a guest to read any of it.
    bool do_dataconst = false;
    bool do_survey = false;
    // --lib <image.i32> loads a library beside the executable, the way the
    // launcher loads one the app shipped or one the launcher ships for it; may
    // be given more than once. --xml [file] then drives the libxml2 the
    // launcher ships through its own exports and, given a file, times it.
    //
    // --opens <image.i32>=<file> loads one the app opens itself with dlopen,
    // by the path <file>. --begins runs the +load methods and initialisers of
    // every image there at the launch, in dyld's order, ahead of --guestcall.
    bool do_begins = false;
    std::vector<std::string> lib_paths, opened_files;
    bool do_xml = false;
    bool do_end = false;  // --end: see where the run is over
    std::string xml_file;
    // --protos asks the protocol runtime calls about the image's own
    // protocols, which is the only material that can answer the question they
    // raise. A protocol reaches those calls in one of two shapes -- an opaque
    // token for one this side found, and a raw guest address for the
    // protocol_t that @protocol(Foo) compiles to -- and the second is a
    // structure being read out of guest memory by hand, so every offset in it
    // is a place a wrong constant reads a plausible-looking word. A fixture
    // built here could not catch that: it would be laid out from the same
    // constants the reader uses and agree with itself whatever they were. So
    // the records driven below are the ones the loaded image actually carries,
    // named from __objc_protolist, and each expected value is one that can be
    // read straight off the binary with otool.
    bool do_protos = false;
    // --guestpaths asks for what a guest does arithmetic on, spelled as the
    // guest reads it: a path in its own bundle under the short link it was
    // told, by every NSBundle lookup, and a file URL's string with the
    // "localhost" the systems before iOS 7 wrote. See the probe.
    bool do_guestpaths = false;
    // --glkit speaks to GLKBaseEffect as a guest does: the class by its name,
    // matrices and vectors by value in and out, and the features of the
    // program it would draw with. See the probe.
    bool do_glkit = false;
    // --plainstruct sends a class made here the messages a guest asks a
    // picture and a view -- -size, -frame, -transform -- through
    // objc_msgSend_stret, and says what came back, which way the send went and
    // what one costs. See the probe.
    bool do_plainstruct = false;
    // --realdoubles sends a class made here the selectors GLKit and CoreMotion
    // answer with an NSTimeInterval, and one a CGFloat's, and says which
    // registers the answer came back in. See the probe.
    bool do_realdoubles = false;
    // --numberwidths calls CFNumberCreate, CFNumberGetValue and the other
    // calls whose value's type another argument names, sends NSNumber's
    // constructors and -getValue:, each into a fence, and says whether what
    // was read and written is the guest's width of the type. See the probe.
    bool do_numberwidths = false;
    // --guestwidths FILE sends each method the file names, as the guest's own
    // encoding of it has its arguments, to a class whose method stands in
    // for the framework's and records what arrived, and says what arrived,
    // what was written back into the guest's memory and what came back. See
    // the probe and tests/checks/guest_widths.py, which writes the file.
    const char* guestwidths_file = nullptr;
    // --typedfloat sends a class made here methods with floats, doubles,
    // geometry structs and ranges in them, as a guest sends them, and says
    // the bits that arrived and came back, how many of the sends were an
    // NSInvocation, and what one costs. See the probe.
    bool do_typedfloat = false;
    // --stringbytes asks host strings for their bytes over a range that runs
    // past their end, as a guest that reads every short string with one range
    // does, and says what came back. See the probe.
    bool do_stringbytes = false;
    // --databytes asks host datas for their bytes over a range that runs past
    // their end, as a guest that takes a length from a file of its own does,
    // and says what came back. See the probe.
    bool do_databytes = false;
    // --widecstring asks a host string for -cStringUsingEncoding: in encodings
    // of one, two and four bytes a character and says what the guest can read
    // where it was pointed. See the probe.
    bool do_widecstring = false;
    // --stringencodings sends +[NSString availableStringEncodings] as a guest does
    // and walks the list it was handed. See the probe.
    bool do_stringencodings = false;
    // --guestbytes lays out classes as an image holds them and sends bytes
    // that carry one of them what a guest sends its own blocks runtime's
    // literals: the class's own methods, NSObject's, a property store and
    // _Block_copy. See the probe.
    bool do_guestbytes = false;
    // --isawrite writes a guest class over the first four bytes of the isa of
    // an instance the guest made, as 32-bit code's `self->isa = X` did, and
    // sends the instance what a guest sends next. See the probe.
    bool do_isawrite = false;
    // --sendwalks sends instances and classes laid out as an image holds
    // them their own methods, as guest code sends them, and counts how often
    // the guest's method lists were walked for it. See the probe.
    bool do_sendwalks = false;
    // --allocators reads CoreFoundation's allocator constants as a guest
    // reads them and hands kCFAllocatorNull back as a deallocator and as an
    // allocator, to hand-written bridges and to generated ones. See the probe.
    bool do_allocators = false;
    // --homelinks makes a guest's home of links in a directory of its own,
    // asks the bridge to move, rename and remove the links as a guest would,
    // and then leaves something that is not a link where one belongs and
    // makes the home again. See the probe.
    bool do_homelinks = false;
    // --overlaylinks makes a small bundle overlay the way the launcher makes
    // one and asks what its entries are, as a guest asks: readdir_r's d_type,
    // lstat's mode and the file manager's NSFileType. See the probe.
    bool do_overlaylinks = false;
    // --dladdr asks dladdr about addresses that stand for a framework's code,
    // as a guest asks: the IMP of a framework method and an imported C
    // function. See the probe.
    bool do_dladdr = false;
    // --kvstore asks for NSUbiquitousKeyValueStore by name and writes and
    // reads each kind of value through the store the guest is given, then
    // points it at a file and reads that back. See the probe.
    bool do_kvstore = false;
    // --systemstores looks up the classes of the person's stores, as a guest of
    // the launcher's and as an app of its own. See the probe.
    bool do_systemstores = false;
    // --runtimeasks asks which addresses are classes and what the protocols say
    // of a method, and counts what the runtime was asked for it. See the probe.
    bool do_runtimeasks = false;
    // --keychain asks the four _SecItem calls of a keychain handed over as the
    // system's is to a standalone app. See the probe.
    bool do_keychain = false, do_keychain_refs = false, do_mainqueue = false, do_nillist = false, do_outslots = false,
         do_takendown = false, do_handleturn = false, do_invocationwords = false, do_threadends = false, do_keyed = false,
         do_lookalike = false, do_ownstream = false;
    // --shared asks what an app shares with others and other devices: its
    // preference suites, its group's directory and its store in iCloud, which
    // --shared-icloud says iCloud keeps. See the probe.
    bool do_shared = false, shared_icloud = false;
    // --eratext asks the text, names and conversions where iOS 9's Foundation
    // answered otherwise than today's, as a guest asks them. See the probe.
    bool do_eratext = false;
    // --guestinfo makes a bundle whose Info.plist has keys written for one
    // device or platform and asks for them as a guest does, told it is an
    // iPad and then a phone. See the probe.
    bool do_guestinfo = false;
    // --imageslack asks what is mapped directly above the main image and
    // reads a byte a quarter of that span past its end. See the probe.
    bool do_imageslack = false;
    // --retiredfont opens a font file of the iPhone OS 2 and 3 system's by
    // its path, as a guest does through fopen and through a data provider's
    // URL, and says what Core Graphics and a reader of the file's first face
    // each make of the answer. See the probe.
    bool do_retiredfont = false;
    // --uikitsound asks UIKit's own bundle for the keyboard's click as an app
    // of the guest's years did, by its identifier and Tock.aiff, and opens
    // the answer as a guest does. See the probe.
    bool do_uikitsound = false;
    // --tzdatabase lists /usr/share/zoneinfo and stats, opens and reads what
    // is in it as a guest does, under whatever system root the run is given.
    // IOS32_TZ_HOST=0 is the arm that has to see the directory missing.
    bool do_tzdatabase = false;
    // --showglyphs draws glyphs with the three shows CoreGraphics had before
    // CoreText, as the bridge draws them and as this host's CoreGraphics
    // does, under four text matrices, and says whether the ink and the text
    // position are in the same place. See the probe.
    bool do_showglyphs = false;
    // --oldglyphs makes a guest's calls of the same three shows through the
    // bridge twice -- once as they are answered, by the OS's own functions,
    // and once with IOS32_OLD_GLYPHS=ours, by the CoreText drawing -- and
    // says what each drew and where, and what each makes of a character
    // spacing, a font restored with the graphics state and a font selected
    // by name. --oldglyphs-one is one of the two. See the probe.
    bool do_oldglyphs = false;
    bool do_oldglyphs_one = false;
    // --handlesleft stops a session whose handle table has three hundred
    // thousand entries with a stop that runs out of time, and says what
    // became of the entries it left: given back as the run loop turns
    // (turns, the default), by what a launch calls first (launch), or let go
    // of because a bridge was made since (since). See the probe.
    bool do_handlesleft = false;
    std::string handlesleft_mode = "turns";
    // --sendoutside ends a session while a thread of the guest's waits in a
    // framework for a request's answer, and says what became of the request.
    bool do_sendoutside = false;
    // --gen drives the generated C bridges through the same two steps dispatch
    // takes: look the symbol up in the table, then hand the resolved handler a
    // frame. Nothing here is hand-written, so what is under test is the
    // marshalling and not any particular function -- and the cases chosen are
    // one of each thing the marshaller has to decide. A CGFloat that is four
    // bytes over there and eight here, a CFIndex that is four and eight for a
    // completely different reason, a double that is eight in both, an opaque
    // token, a buffer the guest owns, an out-parameter, an answer of nothing,
    // and an argument list long enough to run off the registers and onto the
    // stack. Every expected value below is arithmetic or a published string,
    // not this emulator's opinion of itself.
    bool do_gen = false;
    // --matfn <addr> --matarg <float> ... calls a guest member function whose
    // only job is to fill a 4x4 matrix, and prints what it wrote. The point is
    // that the answer is checkable by hand: an emulator that gets floating
    // point subtly wrong shows it here and nowhere else, because everything
    // downstream is geometry that either appears or does not.
    // Each entry is "addr" or "addr:a,b,c" and they run in order on the same
    // matrix, because these functions modify one rather than building it --
    // Scaling multiplies the diagonal in place, so probing it on uninitialised
    // memory measures the memory, not the emulator.
    std::vector<std::string> matcalls;
    // --peek addr[:len], dumped once the initialisers have run.
    std::vector<std::string> peeks;
    // --sendsel CLASS SEL: one guest-shaped send of SEL to [[CLASS alloc] init]
    // made on the host, after the image's classes and categories are
    // registered, with zero arguments -- what a guest's send would find.
    const char* send_class = nullptr;
    const char* send_sel = nullptr;
    // --dlsym NAME: what the bridge's dlsym answers for NAME through the
    // handle dlopen gives for a /System/Library framework, and what that
    // answer holds. --guestcall ADDR: one guest function, called with no
    // arguments, its imports answered by the bridge, and what it returned.
    // Both after binding, in the order given -- a runtime that resolves a
    // framework by name does both, and a call to one of its getters is the
    // whole path: the once, the dlopen, the dlsym and the read through it.
    // --linked-sdk N: the SDK the guest is told to have been linked against,
    // for those and for any other call made after binding.
    std::vector<std::pair<bool, std::string>> dl_asks;
    // --methods-back CLASS[,CLASS...]: the session ended after those calls,
    // and which of the methods these classes had before them are not what
    // they were.
    const char* methods_back = nullptr;
    // --bench <addr>[:iters] calls one guest function over and over and splits
    // the wall clock between executing guest instructions and arriving at the
    // bridge. A staged app does not reach its own main loop on this host --
    // it stops on UIKit inside a hundred instructions -- so throughput has to
    // be measured on a function called directly. A sampling profiler cannot
    // make this split: it attributes an import to whichever shim it lands in,
    // and the cost in question is the trap-and-dispatch that got there.
    std::vector<std::string> benchcalls;
    // --bench-import <symbol>[:iters] prices one trap on its own. The device
    // log's "200000 bridge calls without returning ... at _strcmp" is the
    // shape this exists to measure.
    std::vector<std::string> benchimports;
    // --mix FILE: the guest's own functions the arms below run -- a mix of
    // them weighted by a real run's profile, and what part some of them play.
    // See MixEntry. An arm that runs them asked without it says so and stops.
    const char* mix_path = nullptr;
    // --bench-mix [<addr>[:iters]] runs the mix (--mix) -- many of the
    // guest's own functions, weighted by the share of a real run each one
    // holds. What it exists for is that --bench on a single function measures
    // that function: a routine's own stream can be a fifth halfword stores
    // and write NZCV on a few per cent of what it runs, where the app it is
    // part of, playing for real, writes NZCV on several times that and is
    // mostly Thumb. An optimisation weighed against one routine is weighed
    // against the wrong instruction stream.
    // With a spec it runs that one entry instead, under the same convention,
    // and needs no --mix: that is how a new mix is derived when the image
    // changes.
    bool do_benchmix = false;
    std::string benchmix_one;
    // --bench-recompiler leaves the generated C switched on for the two benchmarks
    // above, which otherwise force it off. The question it answers is not "how
    // fast is the engine" but "what would translating this app be worth": the
    // same mix, over the same image, timed through both engines, is the only
    // honest way to price recompiling an app that today can only be added on
    // the phone and therefore can only be interpreted. Needs a host linked with
    // RECOMPILER=1, and reports 1.0x on one that is not.
    bool bench_recompiler = false;
    // --bench-jit <addr>[:iters] times the same call through all three
    // engines and checks that they agree on what it left behind.
    // The three-way
    // agreement is the point: the interpreter is the reference, the generated
    // C is a second opinion, and a JIT that disagrees with both over the same
    // IR has a bug neither of them can hide. It does not rescue the case both
    // existing engines share -- they read the same offline IR and so share its
    // mistakes -- but a disagreement between three is still the strongest
    // signal there is here.
    std::vector<std::string> benchjit;
    // --bench-callback FN[:N[:STANDIN]]: see m32run/bench_callback.cpp.
    std::vector<std::string> benchcallbacks;
    // --sorts VIA:CMP2:CMP3:NEST:PLAIN and --bench-sorts VIA:CMP2: see
    // m32run/probe_sorts.cpp.
    std::string sorts_spec, bench_sorts_spec;
    // --neon-registers <addr> calls a function once and prints d0-d31 as it left
    // them, so a test can hold the interpreter to values worked out somewhere
    // else: no app carries recompiled C any more, so every guest on a phone
    // runs its NEON here, and the census forms were only ever checked as
    // emitted C. Each function is expected to load the registers it needs
    // itself. (--neon-diff and --vfp-diff, which ran a function down two
    // routes of the C++ interpreter and compared, went with the switches
    // that chose a route: tests/neon_oracle.txt and tests/vfp_oracle.txt
    // hold what either route answered.)
    std::vector<uint32_t> neonregs;
    // --haar-diff answers the one question a stand-in cannot answer about
    // itself: does it give the same answer as the function it replaces.
    //
    // standins.h says there is no differential mode and gives the reason -- the
    // oracle is the guest's own function, and calling it from inside the
    // stand-in means re-entering the interpreter and catching its return.
    // That is true of doing it at run time. It is not true here: a harness can
    // call the guest's function directly, with substitutions off, and get the
    // answer the app would have got. The same binary one flag apart, exactly
    // as IOS32_NO_STANDINS is meant to be used.
    //
    // It exists for IcvEvalHidHaarClassifier in particular, because that
    // stand-in claims a struct layout read out of one build's instructions
    // rather than a published format. The cases are synthetic -- a made-up
    // integral image and a made-up tree -- which is the point: they reach the
    // corners a camera frame would not, and every one of them is answered by
    // the guest's own machine code as well as by this side's C++.
    bool do_haardiff = false;
    // --resample-diff is the same idea for the stand-in that is matched by the
    // hash of its own machine code rather than by a name. It has to find its
    // own entry -- there is no symbol -- so it walks the image's function
    // starts and hashes each one, which is what the builders will do too.
    bool do_resamplediff = false;
    // --planes-diff [FILE] is the same for the plane test, matched by its hash
    // too, and compares everything the function leaves rather than r0; with
    // FILE it writes the guest's own answers there. See probe_planesdiff.cpp.
    bool do_planesdiff = false;
    std::string planesdiff_file;
    // --hash-diff [FILE] is the same for the hash lookup, compared on every
    // register and on the whole window it may write; --hash-bench [N] prices
    // it, called by a routine of the guest's and by the host. See
    // probe_hashdiff.cpp.
    bool do_hashdiff = false;
    std::string hashdiff_file;
    uint32_t hashbench_calls = 0;
    // --jit-diff [mix|all|<function>] runs the whole of the mix (--mix) and
    // then the image's function table (its first 1,500; `all` is every one, `mix` the
    // profile's alone) through the interpreter, the generated C where there
    // is any and the JIT, and compares the JIT with the interpreter, which is
    // how an emitter bug in an opcode the one benchmarked function never
    // reaches is found. With --frozen the JIT runs each function alone and
    // what it left is held to a record; --mutate KIND has it commit one
    // mistake there and --tamper reg|memory|stat spoils its answer now and then,
    // and either has to fail the hold. The emitter alone, by its words, is
    // `m32run-jit --jit-diff words|gen|fields|cases`.
    bool do_jitdiff = false;
    uint32_t jitdiff_one = 0;
#if IOS32_JIT
    int jitdiff_scope = 0;   // 0 the mix and 1,500 of the table, 1 the mix, 2 all of both
    int jitdiff_tamper = 0;  // 1 reg, 2 memory, 3 stat
    JitMutation jitdiff_mutate = JitMutation::None;
    // --frozen record | FILE | list NAME: the JIT's runs as a record's lines.
    // See bench.cpp.
    frozen::Ask jitdiff_frozen;
    // --jit-slices N SEED [mix|all|<function>]: the same functions by the
    // interpreter and by the JIT in slices of 1 to N instructions, with what
    // each slice left compared. See probe_jitslices.cpp.
    uint64_t jitslices_n = 0, jitslices_seed = 0;
    int jitslices_scope = 2;  // 1 the mix, 2 the mix and all of the table
    uint32_t jitslices_one = 0;
    // --jit-threads THREADS N SEED [mix|all|COUNT]: one JIT, a session's, run
    // by several host threads at once and in turn. See probe_jitthreads.cpp.
    uint32_t jitthreads = 0;
    uint64_t jitthreads_count = UINT64_MAX;  // of the table, after the mix
#endif
    // --jit-faults: every guest access the JIT's emitter makes, faulting, by
    // the interpreter and by the JIT. See probe_jitfaults.cpp.
    bool do_jitfaults = false;
    // --jit-sessions: the JITs of sessions that end and begin in one process,
    // their numbers and the one code buffer, held to what the mix's
    // compute-only function left (--mix). See probe_jitsessions.cpp.
    bool do_jitsessions = false;
    // --jit-standins: interpreters with one, two and three stand-ins, by the
    // interpreter and by a JIT, around the mix's compute-only function
    // (--mix). See probe_jitstandins.cpp.
    bool do_jitstandins = false;
    // --standin-loop [N]: a stand-in called N times from a guest loop, by the
    // interpreter and by a JIT, and the arrivals that asked the C++. See
    // probe_standinloop.cpp.
    bool do_standinloop = false;
    uint32_t standinloop_n = 200000;
    // --import-loop [N]: an import called N times from a guest loop, by the
    // interpreter and by a JIT, the stops and the arrivals that asked the C++.
    // See probe_importloop.cpp.
    bool do_importloop = false;
    uint32_t importloop_n = 200000;
    // --fpcr-boundary: FPSCR's mode where control crosses between the guest
    // and the host, in the interpreter and through a JIT. See
    // probe_fpcrboundary.cpp; --fp-mutate KIND has the mode make a mistake.
    bool do_fpcrboundary = false;
    // --device-helpers: the compiler's helpers as a guest calls them, under
    // the FPSCR it sets, a line a call for a check to hold to an iPhone 5's
    // answers. See probe_devicehelpers.cpp.
    bool do_devicehelpers = false;
    // --device-dirs: a directory listed every way a guest lists one, for a
    // check to hold to an iPhone 5's answers. See probe_devicedirs.cpp.
    bool do_devicedirs = false;
    // --device-time: libc's time conversions in the guest's zone, for a check
    // to hold to an iPhone 5's answers. See probe_devicetime.cpp.
    bool do_devicetime = false;
    // --gksession: GKSession's Bonjour type, a guest's empty session ID made
    // its bundle identifier, and the lines that say whether the launcher's
    // NSBonjourServices lists a type. See probe_gksession.cpp.
    bool do_gksession = false;
    // --camera-frames: a camera's frame in each format a guest may ask its
    // video data output for, asked what a delegate asks of one. See
    // probe_cameraframes.cpp.
    bool do_cameraframes = false;
    // --privacy-standins: a guest's sends to the stores the launcher carries no
    // usage string for, answered as an iPhone 5 whose owner said no. See
    // probe_privacystandins.cpp.
    bool do_privacystandins = false;
    // --jit-links: blocks that go to each other, and a switch thrown by one
    // thread while another is among them. See probe_jitlinks.cpp.
    bool do_jitlinks = false;
    // --jit-fences [TURNS [ROUNDS]]: a guest's barriers as a block makes them,
    // in its words and between two host threads in one JIT. See
    // probe_jitfences.cpp.
    bool do_jitfences = false;
    uint32_t jitfences_turns = 1000000, jitfences_rounds = 20;
    // --pc-profile <dump>[ <later-dump>] reads IOS32_PC_PROFILE's output back against
    // this image. See pcProfileReport: it runs no guest and needs no simulator.
    std::vector<std::string> pc_profile_files;
    int class_limit = 10;
    uint64_t budget = 2000000;
    for (int i = 2; i < argc; ++i) {
        if (!strcmp(argv[i], "--imports")) show_imports = true;
        else if (!strcmp(argv[i], "--regions")) show_regions = true;
        else if (!strcmp(argv[i], "--peek") && i + 1 < argc) {
            do_run = true;
            peeks.push_back(argv[++i]);
        }
        else if (!strcmp(argv[i], "--dlsym") && i + 1 < argc) {
            do_run = true;
            dl_asks.emplace_back(true, argv[++i]);
        }
        else if (!strcmp(argv[i], "--begins")) do_begins = true;
        else if (!strcmp(argv[i], "--guestcall") && i + 1 < argc) {
            do_run = true;
            dl_asks.emplace_back(false, argv[++i]);
        }
        else if (!strcmp(argv[i], "--methods-back") && i + 1 < argc) {
            methods_back = argv[++i];
        }
        else if (!strcmp(argv[i], "--linked-sdk") && i + 1 < argc)
            ios32::setGuestLinkedSdk(atof(argv[++i]));
        else if (!strcmp(argv[i], "--sendsel") && i + 2 < argc) {
            do_run = true;
            send_class = argv[++i];
            send_sel = argv[++i];
        }
        else if (!strcmp(argv[i], "--run")) do_run = true;
        else if (!strcmp(argv[i], "--end")) { do_run = true; do_end = true; }
        else if (!strcmp(argv[i], "--no-bridge")) { do_run = true; use_bridge = false; }
        else if (!strcmp(argv[i], "--trace")) { do_run = true; trace = true; }
        else if (!strcmp(argv[i], "--classes") && i + 1 < argc) class_limit = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--budget") && i + 1 < argc) budget = strtoull(argv[++i], nullptr, 0);
        else if (!strcmp(argv[i], "--matfn") && i + 1 < argc) matcalls.push_back(argv[++i]);
        else if (!strcmp(argv[i], "--dispatch")) { do_run = true; do_dispatch = true; }
        else if (!strcmp(argv[i], "--sources")) { do_run = true; do_sources = true; }
        else if (!strcmp(argv[i], "--uuid")) { do_run = true; do_uuid = true; }
        else if (!strcmp(argv[i], "--blocks")) { do_run = true; do_blocks = true; }
        else if (!strcmp(argv[i], "--digest")) { do_run = true; do_digest = true; }
        else if (!strcmp(argv[i], "--iostreams")) { do_run = true; do_iostreams = true; }
        else if (!strcmp(argv[i], "--dsp")) { do_run = true; do_dsp = true; }
        else if (!strcmp(argv[i], "--loads")) { do_run = true; do_loads = true; }
        else if (!strcmp(argv[i], "--isawords")) { do_run = true; do_isawords = true; }
        else if (!strcmp(argv[i], "--superwalk")) { do_run = true; do_superwalk = true; }
        else if (!strcmp(argv[i], "--identity")) { do_run = true; do_identity = true; }
        else if (!strcmp(argv[i], "--device-facts")) { do_run = true; do_device_facts = true; }
        else if (!strcmp(argv[i], "--netnames")) { do_run = true; do_netnames = true; }
        else if (!strcmp(argv[i], "--scanf")) { do_run = true; do_scanf = true; }
        else if (!strcmp(argv[i], "--format") && i + 1 < argc) {
            do_run = true;
            std::vector<std::string> one;
            while (i + 1 < argc && strncmp(argv[i + 1], "--", 2) != 0) {
                one.push_back(argv[++i]);
            }
            format_cases.push_back(one);
        }
        else if (!strcmp(argv[i], "--cfnet")) { do_run = true; do_cfnet = true; }
        else if (!strcmp(argv[i], "--nocopy")) { do_run = true; do_nocopy = true; }
        else if (!strcmp(argv[i], "--coredata")) {
            do_run = true;
            do_coredata = true;
            // A seed and its models may follow; see ios32CoreDataSeedReplay.
            while (i + 1 < argc && strncmp(argv[i + 1], "--", 2) != 0)
                coredata_args.push_back(argv[++i]);
        }
        else if (!strcmp(argv[i], "--callslices")) { do_run = true; do_callslices = true; }
        else if (!strcmp(argv[i], "--heapbooks")) { do_run = true; do_heapbooks = true; }
        else if (!strcmp(argv[i], "--heapleftovers")) { do_run = true; do_heapleftovers = true; }
        else if (!strcmp(argv[i], "--heap-holes")) { do_run = true; do_heapholes = true; }
        else if (!strcmp(argv[i], "--runloops")) { do_run = true; do_runloops = true; }
        else if (!strcmp(argv[i], "--threads")) { do_run = true; do_threads = true; }
        else if (!strcmp(argv[i], "--excl")) { do_run = true; do_excl = true; }
        else if (!strcmp(argv[i], "--gmutex")) { do_run = true; do_gmutex = true; }
        else if (!strcmp(argv[i], "--turnwatch")) { do_run = true; do_turnwatch = true; }
        else if (!strcmp(argv[i], "--pumplend")) { do_run = true; do_pumplend = true; }
        else if (!strcmp(argv[i], "--slowcalls")) { do_run = true; do_slowcalls = true; }
        else if (!strcmp(argv[i], "--renderwakes")) { do_run = true; do_renderwakes = true; }
        else if (!strcmp(argv[i], "--streamwait")) { do_run = true; do_streamwait = true; }
        else if (!strcmp(argv[i], "--streamfamily")) { do_run = true; do_streamfamily = true; }
        else if (!strcmp(argv[i], "--aliasblocks")) { do_run = true; do_aliasblocks = true; }
        else if (!strcmp(argv[i], "--lockblocks")) { do_run = true; do_lockblocks = true; }
        else if (!strcmp(argv[i], "--tokens")) { do_run = true; do_tokens = true; }
        else if (!strcmp(argv[i], "--signals")) { do_run = true; do_signals = true; }
        else if (!strcmp(argv[i], "--sjlj")) { do_run = true; do_sjlj = true; }
        else if (!strcmp(argv[i], "--ehcatch")) { do_run = true; do_ehcatch = true; }
        else if (!strcmp(argv[i], "--dyncast")) { do_run = true; do_dyncast = true; }
        else if (!strcmp(argv[i], "--hthreads")) { do_run = true; do_hthreads = true; }
        else if (!strcmp(argv[i], "--guardfault")) { do_run = true; do_guardfault = true; }
        else if (!strcmp(argv[i], "--loadbase")) { do_run = true; do_loadbase = true; }
        else if (!strcmp(argv[i], "--nullfield")) { do_run = true; do_nullfield = true; }
        else if (!strcmp(argv[i], "--sigill")) {
            do_run = true;
            do_sigill = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') sigill_mode = argv[++i];
        }
        else if (!strcmp(argv[i], "--sigleave")) { do_run = true; do_sigleave = true; }
        else if (!strcmp(argv[i], "--heapbits")) { do_run = true; do_heapbits = true; }
        else if (!strcmp(argv[i], "--backtrace")) { do_run = true; do_backtrace = true; }
        else if (!strcmp(argv[i], "--sourceloop")) { do_run = true; do_sourceloop = true; }
        else if (!strcmp(argv[i], "--cfcontext")) { do_run = true; do_cfcontext = true; }
        else if (!strcmp(argv[i], "--callbackwords")) { do_run = true; do_callbackwords = true; }
        else if (!strcmp(argv[i], "--bonjour-nobody")) { do_run = true; do_bonjournobody = true; }
        else if (!strcmp(argv[i], "--shown-images")) { do_run = true; do_shownimages = true; }
        else if (!strcmp(argv[i], "--faultstacks")) { do_run = true; do_faultstacks = true; }
        else if (!strcmp(argv[i], "--tstacks")) { do_run = true; do_tstacks = true; }
        else if (!strcmp(argv[i], "--rtsched")) { do_run = true; do_rtsched = true; }
        else if (!strcmp(argv[i], "--launchturn")) { do_run = true; do_launchturn = true; }
        else if (!strcmp(argv[i], "--plaincf")) { do_run = true; do_plaincf = true; }
        else if (!strcmp(argv[i], "--containers")) { do_run = true; do_containers = true; }
        else if (!strcmp(argv[i], "--viewstore")) { do_run = true; do_viewstore = true; }
        else if (!strcmp(argv[i], "--contextbytes")) { do_run = true; do_contextbytes = true; }
        else if (!strcmp(argv[i], "--skippad")) { do_run = true; do_skippad = true; }
        else if (!strcmp(argv[i], "--cgrelease")) { do_run = true; do_cgrelease = true; }
        else if (!strcmp(argv[i], "--dyinghandle")) { do_run = true; do_dyinghandle = true; }
        else if (!strcmp(argv[i], "--lastheld")) { do_run = true; do_lastheld = true; }
        else if (!strcmp(argv[i], "--staleentry") && i + 1 < argc) {
            do_run = true; do_dyinghandle = true; stale_entry = argv[++i];
        }
        else if (!strcmp(argv[i], "--viewbytes")) { do_run = true; do_viewbytes = true; }
        else if (!strcmp(argv[i], "--firstdisplay")) { do_run = true; do_firstdisplay = true; }
        else if (!strcmp(argv[i], "--ownmain")) { do_run = true; do_ownmain = true; }
        else if (!strcmp(argv[i], "--startsbehind")) { do_run = true; do_startsbehind = true; }
        else if (!strcmp(argv[i], "--kernelsources") && i + 1 < argc) { do_run = true; kernel_sources_dir = argv[++i]; }
        else if (!strcmp(argv[i], "--onceperform")) { do_run = true; do_onceperform = true; }
        else if (!strcmp(argv[i], "--mainhops")) { do_run = true; do_mainhops = true; }
        else if (!strcmp(argv[i], "--mainsleep")) { do_run = true; do_mainsleep = true; }
        else if (!strcmp(argv[i], "--step-unverified")) {
            do_run = true;
            do_stepunverified = true;
        }
        else if (!strcmp(argv[i], "--hotwindow") && i + 1 < argc) {
            do_run = true;
            hotwindow_fn = static_cast<uint32_t>(strtoul(argv[++i], nullptr, 0));
        }
        else if (!strcmp(argv[i], "--hotthreads") && i + 1 < argc) {
            do_run = true;
            hotthreads_fn = static_cast<uint32_t>(strtoul(argv[++i], nullptr, 0));
        }
        else if (!strcmp(argv[i], "--cpucensus") && i + 1 < argc) {
            do_run = true;
            cpucensus_fn = static_cast<uint32_t>(strtoul(argv[++i], nullptr, 0));
        }
        else if (!strcmp(argv[i], "--condsignal")) { do_run = true; do_condsignal = true; }
        else if (!strcmp(argv[i], "--oneatatime")) { do_run = true; do_oneatatime = true; }
        else if (!strcmp(argv[i], "--mainwaits")) { do_run = true; do_mainwaits = true; }
        else if (!strcmp(argv[i], "--setwaitname")) { do_run = true; do_setwaitname = true; }
        else if (!strcmp(argv[i], "--piperead")) { do_run = true; do_piperead = true; }
        else if (!strcmp(argv[i], "--pipeclose")) { do_run = true; do_pipeclose = true; }
        else if (!strcmp(argv[i], "--cfsocket")) { do_run = true; do_cfsocket = true; }
        else if (!strcmp(argv[i], "--threadstate")) { do_run = true; do_threadstate = true; }
        else if (!strcmp(argv[i], "--stopbound")) { do_run = true; do_stopbound = true; }
        else if (!strcmp(argv[i], "--rbwalk")) { do_run = true; do_rbwalk = true; }
        else if (!strcmp(argv[i], "--import-cases") && i + 1 < argc) {
            do_run = true;
            if (!strcmp(argv[i + 1], "write") && i + 2 < argc) {
                importcases_write = true;
                ++i;
            }
            importcases_path = argv[++i];
        }
        else if (!strcmp(argv[i], "--import-fault")) { do_run = true; do_importfault = true; }
        else if (!strcmp(argv[i], "--lateimport")) { do_run = true; do_lateimport = true; }
        else if (!strcmp(argv[i], "--emptypackets")) { do_run = true; do_emptypackets = true; }
        else if (!strcmp(argv[i], "--threadshell")) { do_run = true; do_threadshell = true; }
        else if (!strcmp(argv[i], "--containerkind")) { do_run = true; do_containerkind = true; }
        else if (!strcmp(argv[i], "--lentbuffers")) { do_run = true; do_lentbuffers = true; }
        else if (!strcmp(argv[i], "--initialises")) { do_run = true; do_initialises = true; }
        else if (!strcmp(argv[i], "--relaunchorder")) { do_run = true; do_relaunchorder = true; }
        else if (!strcmp(argv[i], "--relaunchprefix")) { do_run = true; do_relaunchprefix = true; }
        else if (!strcmp(argv[i], "--levelclock")) { do_run = true; do_levelclock = true; }
        else if (!strcmp(argv[i], "--unitformat")) { do_run = true; do_unitformat = true; }
        else if (!strcmp(argv[i], "--blockscope")) { do_run = true; do_blockscope = true; }
        else if (!strcmp(argv[i], "--ptrreturn")) { do_run = true; do_ptrreturn = true; }
        else if (!strcmp(argv[i], "--pointervalue")) { do_run = true; do_pointervalue = true; }
        else if (!strcmp(argv[i], "--literals")) { do_run = true; do_literals = true; }
        else if (!strcmp(argv[i], "--kvcscalars")) { do_run = true; do_kvcscalars = true; }
        else if (!strcmp(argv[i], "--observations")) { do_run = true; do_observations = true; }
        else if (!strcmp(argv[i], "--dyld-versions")) { do_run = true; do_dyldversions = true; }
        else if (!strcmp(argv[i], "--fixedlayout")) { do_run = true; do_fixedlayout = true; }
        else if (!strcmp(argv[i], "--holdblocks")) { do_run = true; do_holdblocks = true; }
        else if (!strcmp(argv[i], "--blockcounts")) { do_run = true; do_blockcounts = true; }
        else if (!strcmp(argv[i], "--suspend")) { do_run = true; do_suspend = true; }
        else if (!strcmp(argv[i], "--audioinfo")) { do_run = true; do_audioinfo = true; }
        else if (!strcmp(argv[i], "--aldiff")) {
            do_run = true;
            do_aldiff = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') aldiff_cycles = atoi(argv[++i]);
        }
        else if (!strcmp(argv[i], "--alvisit")) {
            do_run = true;
            do_alvisit = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') alvisit_rounds = atoi(argv[++i]);
        }
        else if (!strcmp(argv[i], "--alclose")) {
            do_run = true;
            do_alclose = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') alclose_rounds = atoi(argv[++i]);
        }
        else if (!strcmp(argv[i], "--alsound")) { do_run = true; do_alsound = true; }
        else if (!strcmp(argv[i], "--almix")) { do_run = true; do_almix = true; }
        else if (!strcmp(argv[i], "--alinterrupt")) {
            do_run = true;
            do_alinterrupt = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') alinterrupt_rounds = atoi(argv[++i]);
        }
        else if (!strcmp(argv[i], "--trampgaps")) { do_run = true; do_trampgaps = true; }
        else if (!strcmp(argv[i], "--smallstret")) { do_run = true; do_smallstret = true; }
        else if (!strcmp(argv[i], "--ffenable")) { do_run = true; do_ffenable = true; }
        else if (!strcmp(argv[i], "--boolreturn")) { do_run = true; do_boolreturn = true; }
        else if (!strcmp(argv[i], "--statusbar")) { do_run = true; do_statusbar = true; }
        else if (!strcmp(argv[i], "--ffshader")) { do_run = true; do_ffshader = true; }
        else if (!strcmp(argv[i], "--bridge")) { do_run = true; do_bridge = true; }
        else if (!strcmp(argv[i], "--parallel")) { do_run = true; do_parallel = true; }
        else if (!strcmp(argv[i], "--slices")) { do_run = true; do_slices = true; }
        else if (!strcmp(argv[i], "--libm")) { do_run = true; do_libm = true; }
        else if (!strcmp(argv[i], "--strings")) { do_run = true; do_strings = true; }
        else if (!strcmp(argv[i], "--libcformat")) { do_run = true; do_libcformat = true; }
        else if (!strcmp(argv[i], "--fpanswers")) { do_run = true; do_fpanswers = true; }
        else if (!strcmp(argv[i], "--sqlite")) { do_run = true; do_sqlite = true; }
        else if (!strcmp(argv[i], "--dataconst")) { do_run = true; do_dataconst = true; }
        else if (!strcmp(argv[i], "--survey")) { do_run = true; do_survey = true; }
        else if (!strcmp(argv[i], "--lib") && i + 1 < argc) lib_paths.push_back(argv[++i]);
        else if (!strcmp(argv[i], "--opens") && i + 1 < argc) opened_files.push_back(argv[++i]);
        else if (!strcmp(argv[i], "--xml")) {
            do_run = true;
            do_xml = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') xml_file = argv[++i];
        }
        else if (!strcmp(argv[i], "--protos")) { do_run = true; do_protos = true; }
        else if (!strcmp(argv[i], "--guestpaths")) { do_run = true; do_guestpaths = true; }
        else if (!strcmp(argv[i], "--glkit")) { do_run = true; do_glkit = true; }
        else if (!strcmp(argv[i], "--plainstruct")) { do_run = true; do_plainstruct = true; }
        else if (!strcmp(argv[i], "--realdoubles")) { do_run = true; do_realdoubles = true; }
        else if (!strcmp(argv[i], "--numberwidths")) { do_run = true; do_numberwidths = true; }
        else if (!strcmp(argv[i], "--guestwidths") && i + 1 < argc) {
            do_run = true;
            guestwidths_file = argv[++i];
        }
        else if (!strcmp(argv[i], "--typedfloat")) { do_run = true; do_typedfloat = true; }
        else if (!strcmp(argv[i], "--stringbytes")) { do_run = true; do_stringbytes = true; }
        else if (!strcmp(argv[i], "--databytes")) { do_run = true; do_databytes = true; }
        else if (!strcmp(argv[i], "--widecstring")) { do_run = true; do_widecstring = true; }
        else if (!strcmp(argv[i], "--stringencodings")) { do_run = true; do_stringencodings = true; }
        else if (!strcmp(argv[i], "--guestbytes")) { do_run = true; do_guestbytes = true; }
        else if (!strcmp(argv[i], "--isawrite")) { do_run = true; do_isawrite = true; }
        else if (!strcmp(argv[i], "--sendwalks")) { do_run = true; do_sendwalks = true; }
        else if (!strcmp(argv[i], "--fpcr-boundary")) { do_run = true; do_fpcrboundary = true; }
        else if (!strcmp(argv[i], "--device-helpers")) { do_run = true; do_devicehelpers = true; }
        else if (!strcmp(argv[i], "--device-dirs")) { do_run = true; do_devicedirs = true; }
        else if (!strcmp(argv[i], "--device-time")) { do_run = true; do_devicetime = true; }
        else if (!strcmp(argv[i], "--gksession")) { do_run = true; do_gksession = true; }
        else if (!strcmp(argv[i], "--camera-frames")) { do_run = true; do_cameraframes = true; }
        else if (!strcmp(argv[i], "--privacy-standins")) { do_run = true; do_privacystandins = true; }
        else if (!strcmp(argv[i], "--fp-mutate") && i + 1 < argc) {
            const FpMutation kind = fpMutationNamed(argv[++i]);
            if (kind == FpMutation::None) {
                fprintf(stderr, "--fp-mutate is exit, pad, bracket, question, start, svc, vmsr, inherit, live or enter\n");
                return 2;
            }
            setFpMutation(kind);
        }
        else if (!strcmp(argv[i], "--allocators")) { do_run = true; do_allocators = true; }
        else if (!strcmp(argv[i], "--homelinks")) { do_run = true; do_homelinks = true; }
        else if (!strcmp(argv[i], "--overlaylinks")) { do_run = true; do_overlaylinks = true; }
        else if (!strcmp(argv[i], "--dladdr")) { do_run = true; do_dladdr = true; }
        else if (!strcmp(argv[i], "--kvstore")) { do_run = true; do_kvstore = true; }
        else if (!strcmp(argv[i], "--systemstores")) { do_run = true; do_systemstores = true; }
        else if (!strcmp(argv[i], "--runtimeasks")) { do_run = true; do_runtimeasks = true; }
        else if (!strcmp(argv[i], "--keychain")) { do_run = true; do_keychain = true; }
        else if (!strcmp(argv[i], "--keychain-refs")) { do_run = true; do_keychain_refs = true; }
        else if (!strcmp(argv[i], "--mainqueue")) { do_run = true; do_mainqueue = true; }
        else if (!strcmp(argv[i], "--nillist")) { do_run = true; do_nillist = true; }
        else if (!strcmp(argv[i], "--outslots")) { do_run = true; do_outslots = true; }
        else if (!strcmp(argv[i], "--takendown")) { do_run = true; do_takendown = true; }
        else if (!strcmp(argv[i], "--handleturn")) { do_run = true; do_handleturn = true; }
        else if (!strcmp(argv[i], "--invocation-words")) { do_run = true; do_invocationwords = true; }
        else if (!strcmp(argv[i], "--threadends")) { do_run = true; do_threadends = true; }
        else if (!strcmp(argv[i], "--keyed")) { do_run = true; do_keyed = true; }
        else if (!strcmp(argv[i], "--lookalike")) { do_run = true; do_lookalike = true; }
        else if (!strcmp(argv[i], "--host-controller")) makeHostController();
        else if (!strcmp(argv[i], "--ownstream")) { do_run = true; do_ownstream = true; }
        else if (!strcmp(argv[i], "--shared")) { do_run = true; do_shared = true; }
        else if (!strcmp(argv[i], "--shared-icloud")) { do_run = do_shared = shared_icloud = true; }
        else if (!strcmp(argv[i], "--eratext")) { do_run = true; do_eratext = true; }
        else if (!strcmp(argv[i], "--guestinfo")) { do_run = true; do_guestinfo = true; }
        else if (!strcmp(argv[i], "--imageslack")) { do_run = true; do_imageslack = true; }
        else if (!strcmp(argv[i], "--retiredfont")) { do_run = true; do_retiredfont = true; }
        else if (!strcmp(argv[i], "--uikitsound")) { do_run = true; do_uikitsound = true; }
        else if (!strcmp(argv[i], "--tzdatabase")) { do_run = true; do_tzdatabase = true; }
        else if (!strcmp(argv[i], "--showglyphs")) { do_run = true; do_showglyphs = true; }
        else if (!strcmp(argv[i], "--oldglyphs")) { do_run = true; do_oldglyphs = true; }
        else if (!strcmp(argv[i], "--oldglyphs-one")) { do_run = true; do_oldglyphs_one = true; }
        else if (!strcmp(argv[i], "--handlesleft")) {
            do_run = true;
            do_handlesleft = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') handlesleft_mode = argv[++i];
        }
        else if (!strcmp(argv[i], "--sendoutside")) { do_run = true; do_sendoutside = true; }
        else if (!strcmp(argv[i], "--gen")) { do_run = true; do_gen = true; }
        else if (!strcmp(argv[i], "--bench") && i + 1 < argc) {
            do_run = true;
            benchcalls.push_back(argv[++i]);
        } else if (!strcmp(argv[i], "--bench-import") && i + 1 < argc) {
            do_run = true;
            benchimports.push_back(argv[++i]);
        } else if (!strcmp(argv[i], "--bench-callback") && i + 1 < argc) {
            do_run = true;
            benchcallbacks.push_back(argv[++i]);
        } else if (!strcmp(argv[i], "--sorts") && i + 1 < argc) {
            do_run = true;
            sorts_spec = argv[++i];
        } else if (!strcmp(argv[i], "--bench-sorts") && i + 1 < argc) {
            do_run = true;
            bench_sorts_spec = argv[++i];
        } else if (!strcmp(argv[i], "--mix") && i + 1 < argc) {
            mix_path = argv[++i];
        } else if (!strcmp(argv[i], "--bench-mix")) {
            do_run = true;
            do_benchmix = true;
            if (i + 1 < argc && argv[i + 1][0] != '-') benchmix_one = argv[++i];
        } else if (!strcmp(argv[i], "--bench-recompiler")) {
            bench_recompiler = true;
        } else if (!strcmp(argv[i], "--bench-jit") && i + 1 < argc) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            benchjit.push_back(argv[++i]);
        } else if (!strcmp(argv[i], "--haar-diff")) {
            do_run = true;
            do_haardiff = true;
        } else if (!strcmp(argv[i], "--resample-diff")) {
            do_run = true;
            do_resamplediff = true;
        } else if (!strcmp(argv[i], "--planes-diff")) {
            do_run = true;
            do_planesdiff = true;
            if (i + 1 < argc && strncmp(argv[i + 1], "--", 2) != 0) planesdiff_file = argv[++i];
        } else if (!strcmp(argv[i], "--hash-diff")) {
            do_run = true;
            do_hashdiff = true;
            if (i + 1 < argc && strncmp(argv[i + 1], "--", 2) != 0) hashdiff_file = argv[++i];
        } else if (!strcmp(argv[i], "--hash-bench")) {
            do_run = true;
            hashbench_calls = 20000;
            if (i + 1 < argc && strncmp(argv[i + 1], "--", 2) != 0) hashbench_calls = strtoul(argv[++i], nullptr, 0);
        } else if (!strcmp(argv[i], "--neon-registers") && i + 1 < argc) {
            do_run = true;
            neonregs.push_back(strtoul(argv[++i], nullptr, 0));
        } else if (!strcmp(argv[i], "--pc-profile") && i + 1 < argc) {
            while (i + 1 < argc && strncmp(argv[i + 1], "--", 2) != 0)
                pc_profile_files.push_back(argv[++i]);
        } else if (!strcmp(argv[i], "--jit-diff")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitdiff = true;
            // A record of the JIT's as it was made: see the differentials above.
            setDeviceAnswers(false);
#if IOS32_JIT
            if (i + 1 < argc && !strcmp(argv[i + 1], "mix")) { jitdiff_scope = 1; ++i; }
            else if (i + 1 < argc && !strcmp(argv[i + 1], "all")) { jitdiff_scope = 2; ++i; }
            else
#endif
            if (i + 1 < argc && argv[i + 1][0] != '-')
                jitdiff_one = strtoul(argv[++i], nullptr, 0);
        } else if (!strcmp(argv[i], "--jit-faults")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitfaults = true;
        } else if (!strcmp(argv[i], "--jit-sessions")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitsessions = true;
        } else if (!strcmp(argv[i], "--jit-standins")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitstandins = true;
        } else if (!strcmp(argv[i], "--standin-loop")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_standinloop = true;
            if (i + 1 < argc && isdigit(static_cast<unsigned char>(argv[i + 1][0])))
                standinloop_n = static_cast<uint32_t>(strtoul(argv[++i], nullptr, 10));
        } else if (!strcmp(argv[i], "--import-loop")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_importloop = true;
            if (i + 1 < argc && isdigit(static_cast<unsigned char>(argv[i + 1][0])))
                importloop_n = static_cast<uint32_t>(strtoul(argv[++i], nullptr, 10));
        } else if (!strcmp(argv[i], "--jit-links")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitlinks = true;
        } else if (!strcmp(argv[i], "--jit-fences")) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitfences = true;
            if (i + 1 < argc && isdigit(static_cast<unsigned char>(argv[i + 1][0])))
                jitfences_turns = static_cast<uint32_t>(strtoul(argv[++i], nullptr, 10));
            if (i + 1 < argc && isdigit(static_cast<unsigned char>(argv[i + 1][0])))
                jitfences_rounds = static_cast<uint32_t>(strtoul(argv[++i], nullptr, 10));
            if (!jitfences_turns || !jitfences_rounds) {
                fprintf(stderr, "m32run-jit: --jit-fences [TURNS [ROUNDS]], neither of them nought\n");
                return 2;
            }
        } else if (!strcmp(argv[i], "--jit-slices") && i + 2 < argc) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitdiff = true;
#if IOS32_JIT
            jitslices_n = strtoull(argv[++i], nullptr, 0);
            jitslices_seed = strtoull(argv[++i], nullptr, 0);
            if (!jitslices_n) {
                fprintf(stderr, "m32run-jit: --jit-slices N SEED [mix|all|<function>], with N the longest slice\n");
                return 2;
            }
            if (i + 1 < argc && !strcmp(argv[i + 1], "mix")) { jitslices_scope = 1; ++i; }
            else if (i + 1 < argc && !strcmp(argv[i + 1], "all")) { jitslices_scope = 2; ++i; }
            else if (i + 1 < argc && argv[i + 1][0] != '-') jitslices_one = strtoul(argv[++i], nullptr, 0);
#endif
        } else if (!strcmp(argv[i], "--jit-threads") && i + 3 < argc) {
            if (!IOS32_JIT) return noJitHere(argv[i]);
            do_run = true;
            do_jitdiff = true;
#if IOS32_JIT
            jitthreads = uint32_t(strtoul(argv[++i], nullptr, 0));
            jitslices_n = strtoull(argv[++i], nullptr, 0);
            jitslices_seed = strtoull(argv[++i], nullptr, 0);
            if (!jitthreads || !jitslices_n) {
                fprintf(stderr, "m32run-jit: --jit-threads THREADS N SEED [mix|all|COUNT], with N the longest slice\n");
                return 2;
            }
            if (i + 1 < argc && !strcmp(argv[i + 1], "mix")) { jitthreads_count = 0; ++i; }
            else if (i + 1 < argc && !strcmp(argv[i + 1], "all")) { ++i; }
            else if (i + 1 < argc && argv[i + 1][0] != '-') jitthreads_count = strtoull(argv[++i], nullptr, 0);
#endif
#if IOS32_JIT
        } else if (!strcmp(argv[i], "--mutate") && i + 1 < argc) {
            jitdiff_mutate = Jit::mutationNamed(argv[++i]);
            if (jitdiff_mutate == JitMutation::None) {
                fprintf(stderr, "m32run-jit: --mutate does not know %s (m32run-jit --jit-diff mutations)\n",
                        argv[i]);
                return 2;
            }
        } else if (!strcmp(argv[i], "--frozen") && i + 1 < argc) {
            const int words = !strcmp(argv[i + 1], "list") ? 2 : 1;
            jitdiff_frozen = frozen::ask(i + words < argc ? words : 0, argv + i + 1);
            if (!jitdiff_frozen.given) {
                fprintf(stderr, "m32run-jit: --frozen record, the path of a record, or list NAME\n");
                return 2;
            }
            i += words;
        } else if (!strcmp(argv[i], "--tamper") && i + 1 < argc) {
            static const char* const kinds[] = {"reg", "memory", "stat"};
            ++i;
            for (int k = 0; k < 3; ++k)
                if (!strcmp(argv[i], kinds[k])) jitdiff_tamper = k + 1;
            if (!jitdiff_tamper) {
                fprintf(stderr, "m32run-jit: --tamper is reg, memory or stat\n");
                return 2;
            }
#endif
        }
    }

    // The guest's own functions the arms below run, which only the caller
    // knows (MixEntry): read, and an arm asked without what it runs refused
    // here, before an image is opened.
    {
        std::string mix_err;
        if (mix_path && !readMix(mix_path, &theMix, &mix_err)) {
            fprintf(stderr, "m32run: --mix %s\n", mix_err.c_str());
            return 2;
        }
        const bool any = !theMix.empty();
        const bool trap_dense = !mixOf(kMixTrapDense).empty();
        const bool compute_only = !mixOf(kMixComputeOnly).empty();
        if (do_benchmix && benchmix_one.empty() && !any)
            return needsMix("--bench-mix", "the functions of a mix, or one ADDR[:CALLS] after it");
        if (do_slices && !any) return needsMix("--slices", "the functions of a mix");
        if (do_parallel && !(trap_dense && compute_only))
            return needsMix("--parallel", "a mix with trap-dense functions and a compute-only one");
        if (do_bridge && !(trap_dense && compute_only))
            return needsMix("--bridge", "a mix with trap-dense functions and a compute-only one");
        if (do_gen && mixOf(kMixPaeth).empty()) return needsMix("--gen", "a mix with a paeth function");
#if IOS32_JIT
        if (jitthreads && !any) return needsMix("--jit-threads", "the functions of a mix");
        if (jitslices_n && !jitthreads && !jitslices_one && !any)
            return needsMix("--jit-slices", "the functions of a mix, or one function after N SEED");
        if (do_jitdiff && !jitslices_n && !jitdiff_one && !any)
            return needsMix("--jit-diff", "the functions of a mix, or one function after it");
        if ((do_jitsessions || do_jitstandins) && !compute_only)
            return needsMix(do_jitsessions ? "--jit-sessions" : "--jit-standins", "a mix with a compute-only function");
#endif
    }

    // The oracle in the differentials is the guest's own machine code, so the
    // interpreter must not take the stand-in for it. It did once the image
    // carried the entry, and the harness reported "0 guest instructions" and
    // a ratio of 1.0 -- this side against itself. Set here rather than
    // asked of the caller: ios32_standins_enabled() reads the environment once,
    // on its first call, and that call comes from addImage below -- so this is
    // the last moment at which saying so still means anything, and a harness
    // whose answer depended on how it was launched would be no oracle at all.
    if (do_haardiff || do_resamplediff || do_planesdiff || do_hashdiff) setenv("IOS32_NO_STANDINS", "1", 1);
    setvbuf(stdout, nullptr, _IONBF, 0);  // keep output if the guest faults hard

    std::string err;
    Image& img = *new Image;
    if (!img.open(argv[1], &err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }

    if (!pc_profile_files.empty()) {
        return pcProfileReport(img, pc_profile_files);
    }

    GuestMemory& memory = *new GuestMemory;
    if (!memory.reserve(&err)) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }

    std::vector<std::unique_ptr<Image>> lib_images;
    std::vector<const Image*> libs;
    // Where each image was in the app: nowhere, for a --lib.
    std::vector<std::string> own_files(1 + lib_paths.size());
    for (const std::string& opened : opened_files) {
        const size_t cut = opened.find('=');
        lib_paths.push_back(opened.substr(0, cut));
        own_files.push_back(cut == std::string::npos ? "" : opened.substr(cut + 1));
        // The app's directory is where the first of them is.
        if (own_files[0].empty())
            own_files[0] = own_files.back().substr(0, own_files.back().rfind('/') + 1) + "app";
    }
    for (const std::string& path : lib_paths) {
        lib_images.push_back(std::make_unique<Image>());
        if (!lib_images.back()->open(path.c_str(), &err)) {
            fprintf(stderr, "error: %s: %s\n", path.c_str(), err.c_str());
            return 1;
        }
        libs.push_back(lib_images.back().get());
    }

    Loader& loader = *new Loader;
    if (!loader.load(img, libs.data(), libs.size(), memory, &err, 0, opened_files.size())) {
        fprintf(stderr, "error: %s\n", err.c_str());
        return 1;
    }

    // IOS32_MWATCH=lo:hi:budget, read as the launcher reads it when a session
    // starts and said in the launcher's words: whatever this goes on to run
    // of the image is under the watch, and each store of a guest's the watch
    // covers is a line on stderr.
    {
        uint32_t lo = 0, hi = 0;
        uint64_t stores = 0;
        if (armMemoryWatchFromEnvironment(&lo, &hi, &stores))
            fprintf(stderr, "ios32: watching writes to %#x..%#x for %u writes\n", lo, hi,
                    static_cast<unsigned>(stores));
    }

    // IOS32_ENGINE=jit|interpreter, read as the launcher reads it when a
    // session starts and said in the launcher's words, where it is set at
    // all. In m32run-jit `jit` gives the run one JIT, the session's: every
    // interpreter made over the loader from here on runs its plain slices in
    // it -- a probe's own, the one the bridge makes for each callback into
    // the guest, each guest thread's, on whatever host thread it is -- which
    // is how the suite's thread probes are run through the JIT. m32run has
    // no JIT and says the variable is ignored.
    struct SessionJit {
#if IOS32_JIT
        std::unique_ptr<Jit> jit;
        // What the JIT came to, where the run ends by leaving main.
        ~SessionJit() {
            if (!jit) return;
            const Jit::Stats st = jit->stats();
            fprintf(stderr, "ios32: the session's JIT compiled %llu blocks of %llu guest instructions into %llu "
                            "bytes of code, and put %llu faults inside a block back to their instruction%s%s\n",
                    (unsigned long long)st.blocks, (unsigned long long)st.records,
                    (unsigned long long)st.code_bytes, (unsigned long long)st.faults,
                    Jit::heldSaid(jit->holding()).c_str(), Jit::ranSaid(st).c_str());
        }
#endif
    } session_jit;
    if (getenv("IOS32_ENGINE")) {
        const EngineChoice chosen = chooseEngine(IOS32_JIT, [](const char** why_not) -> const char* {
#if IOS32_JIT
            const JitCode& code = JitCode::ofProcess();
            if (code.available()) return code.mapping();
            *why_not = code.whyNot();
#else
            *why_not = "";
#endif
            return nullptr;
        });
        fprintf(stderr, "ios32: engine: %s\n", chosen.said().c_str());
#if IOS32_JIT
        if (chosen.jit) {
            session_jit.jit.reset(new Jit(loader));
            if (!session_jit.jit->available()) {
                fprintf(stderr, "ios32: engine: the interpreter after all: %s\n", session_jit.jit->whyNot());
                session_jit.jit.reset();
            }
        }
#endif
    }

    hdr("image");
    printf("  entry     : %#x (%s)\n", img.entry(), img.entryIsThumb() ? "Thumb" : "ARM");
    printf("  vm        : %#x + %u\n", img.header().vm_base, img.header().vm_size);
    printf("  segments  : %u   sections: %u\n", img.segmentCount(), img.sectionCount());
    printf("  binds     : %u   functions: %u   initialisers: %u\n", img.bindCount(),
           img.functionCount(), img.initialiserCount());

    hdr("guest address space");
    printf("  host base : %p   page size: %zu\n", (void*)memory.base(), memory.pageSize());
    printf("  committed : %.1f KB\n", memory.committedBytes() / 1024.0);
    for (const auto& r : memory.regions()) {
        printf("    %#010x + %-9u %s\n", r.addr, r.size, protString(r.prot).c_str());
    }
    if (show_regions) {
        // Three probes per region, because the interesting answers are all at
        // the edges: the first byte, the last byte, and the first byte past
        // the end -- which is inside the next region when the two abut and
        // outside everything when they do not.
        for (const auto& r : memory.regions()) {
            const uint32_t last = r.addr + r.size - 1, past = r.addr + r.size;
            printf("  span %#010x -> %#010x   %#010x -> %#010x   %#010x -> %#010x\n",
                   r.addr, memory.regionEnd(r.addr), last, memory.regionEnd(last), past,
                   memory.regionEnd(past));
        }
    }
    // Read back rather than restated, because the question this answers is
    // what a guest gets when it dereferences null, and that depends on the
    // host's page size as much as on the image.
    const uint32_t guard_lo =
        img.header().vm_base - img.header().vm_base % (uint32_t)memory.pageSize();
    if (guard_lo < img.header().vm_base) {
        printf("  null page : %#x..%#x poisoned, reads %#x\n", guard_lo,
               img.header().vm_base, memory.read<uint32_t>(guard_lo));
    } else {
        printf("  null page : unmapped\n");
    }

    if (!matcalls.empty()) {
        Interpreter probe(img, memory, loader);
        // Somewhere mapped and otherwise unused. armv7 iOS is softfp, so the
        // float arguments travel in the core registers after `this`.
        const uint32_t scratch = 0x50000000u;
        std::string merr;
        if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &merr) ||
            !memory.commit(&merr)) {
            fprintf(stderr, "error: %s\n", merr.c_str());
            return 1;
        }
        for (int i = 0; i < 64; ++i) memory.write<uint8_t>(scratch + i, 0xCD);
        hdr("matrix probe");
        for (const std::string& spec : matcalls) {
            size_t colon = spec.find(':');
            uint32_t fn = strtoul(spec.substr(0, colon).c_str(), nullptr, 0);
            std::vector<float> fargs;
            if (colon != std::string::npos) {
                std::string rest = spec.substr(colon + 1);
                size_t pos = 0;
                while (pos < rest.size()) {
                    size_t comma = rest.find(',', pos);
                    if (comma == std::string::npos) comma = rest.size();
                    fargs.push_back(strtof(rest.substr(pos, comma - pos).c_str(), nullptr));
                    pos = comma + 1;
                }
            }
            // armv7 iOS is softfp: the floats travel in the core registers
            // after `this`, and the fifth onward go on the stack.
            std::vector<uint32_t> args{scratch};
            std::vector<uint32_t> spill;
            for (size_t i = 0; i < fargs.size(); ++i) {
                uint32_t bits;
                memcpy(&bits, &fargs[i], 4);
                if (args.size() < 4) args.push_back(bits);
                else spill.push_back(bits);
            }
            uint32_t sp = (scratch + 3072) & ~7u;
            sp -= static_cast<uint32_t>(spill.size() * 4);
            sp &= ~7u;
            for (size_t i = 0; i < spill.size(); ++i) {
                memory.write<uint32_t>(sp + static_cast<uint32_t>(i * 4), spill[i]);
            }
            probe.cpu().sp() = sp;
            StopReason r = probe.call(fn, args, budget);
            printf("  %#x(", fn);
            for (size_t i = 0; i < fargs.size(); ++i) {
                printf("%s%g", i ? ", " : "", fargs[i]);
            }
            printf(") -> %s\n", stopReasonName(r));
        }
        for (int row = 0; row < 4; ++row) {
            printf("   ");
            for (int col = 0; col < 4; ++col) {
                uint32_t bits = memory.read<uint32_t>(scratch + (row * 4 + col) * 4);
                float f;
                memcpy(&f, &bits, 4);
                printf(" %12g", f);
            }
            printf("\n");
        }
        return 0;
    }

    hdr("entry point");
    printf("  first 8 bytes at %#x:", img.entry());
    for (int i = 0; i < 8; ++i) printf(" %02x", memory.read<uint8_t>(img.entry() + i));
    printf("\n");
    // What the launcher says before it runs such an image.
    if (entryReadsAsDamaged(memory, img.entry()))
        printf("  this dump looks damaged: the %u bytes at its entry point are zero\n",
               kEntryBytesRead);

    hdr("initialisers");
    for (uint32_t i = 0; i < img.initialiserCount(); ++i) {
        uint32_t a = img.initialisers()[i];
        printf("  [%2u] %#010x%s\n", i, a & ~1u, (a & 1) ? " (Thumb)" : "");
        if (i >= 4 && img.initialiserCount() > 6) {
            printf("  ... (%u more)\n", img.initialiserCount() - i - 1);
            break;
        }
    }

    hdr("imports");
    std::map<std::string, int> by_lib;
    uint32_t sites = 0;
    for (const auto& imp : loader.imports()) {
        by_lib[imp.library]++;
        sites += imp.bindSites();
    }
    printf("  %zu distinct symbols across %zu libraries, %u bind sites\n",
           loader.imports().size(), by_lib.size(), sites);
    printf("  %u weak coalescing binds left untouched (in-image C++ definitions)\n",
           loader.coalescedBinds());
    if (loader.absentBinds()) {
        // The guest asked whether this system has something, and was told no.
        // Worth a line: the answer changes which of two code paths it takes,
        // and the path it does not take is the one nothing here would see.
        printf("  %u weak imports answered as absent (the guest tests the "
               "address)\n",
               loader.absentBinds());
    }
    for (const auto& [lib, n] : by_lib) printf("    %4d  %s\n", n, lib.c_str());
    if (by_lib.count("libxml2.2.dylib")) {
        // What the launch asks before it leaves the launcher's own libxml2 out
        // and the host's in (runtime_launch.mm).
        std::set<std::string> unanswered;
        LibcBridge::unansweredLibxml2(img, unanswered);
        printf("  libxml2: %s", unanswered.empty() ? "the host's answers every name it binds" : "not answered by the host's:");
        for (const std::string& name : unanswered) printf(" %s", name.c_str());
        printf("\n");
    }
    if (show_imports) {
        printf("\n");
        for (const auto& imp : loader.imports()) {
            printf("    %#010x  %-4u  %-22s %s%s\n", imp.trap_addr, imp.bindSites(),
                   imp.library.c_str(), imp.symbol.c_str(),
                   imp.weak_import ? "  (weak import)" : "");
        }
    }

    hdr("code");
    printf("  IR records: %u   pc map: %u slots from %#x\n", img.header().n_code,
           img.header().n_pcmap, img.header().pcmap_base);

    hdr("objective-c (read back from guest memory)");
    dumpObjCClasses(img, memory, class_limit);

    if (do_run) {
        installFaultHandler(memory);
        ios32_guest_base = memory.base();
        recompilerInit();
        std::string merr;
        // Plus the headroom above the top, as the app maps it. See
        // kGuestStackHeadroom.
        if (!memory.mapRange(kStackTop - kStackSize,
                          kStackSize + ios32::kGuestStackHeadroom,
                          kProtRead | kProtWrite, &merr) ||
            !memory.commit(&merr)) {
            fprintf(stderr, "stack: %s\n", merr.c_str());
            return 1;
        }
        hdr("running __mod_init_func");
        if (!do_begins) runInitialisers(img, memory, loader, budget, trace);

        // --peek addr[:len]: guest memory, read after the initialisers have
        // run, which is the only moment a static constructor's work exists and
        // nothing has used it yet.
        //
        // What asked for it was a guest whose engine builds the names of its
        // configuration files in a static initialiser -- out of five
        // std::strings -- and which opened "" on the phone instead, so the
        // strings were the suspect. They were not: the name is built correctly
        // and the empty string is what pathForResource: answers for a resource
        // the bundle does not have. The answer this gave was still the one that
        // mattered, because it took the guest's std::string off the list -- and
        // reading a global a constructor has just filled, before anything has
        // used it, is a question a person can only ask of memory.
        for (const std::string& spec : peeks) {
            const size_t colon = spec.find(':');
            const uint32_t addr = (uint32_t)strtoul(spec.c_str(), nullptr, 0);
            const uint32_t len =
                colon == std::string::npos ? 32u
                                           : (uint32_t)strtoul(spec.c_str() + colon + 1,
                                                               nullptr, 0);
            printf("  %#010x + %u:", addr, len);
            if (memory.regionEnd(addr) < (uint64_t)addr + len) {
                printf(" not mapped\n");
                continue;
            }
            const uint8_t* p8 = memory.host(addr);
            printf("\n   ");
            for (uint32_t k = 0; k < len; ++k) {
                printf(" %02x", p8[k]);
                if ((k & 15) == 15 && k + 1 < len) printf("\n   ");
            }
            printf("\n    \"");
            for (uint32_t k = 0; k < len; ++k)
                putchar(p8[k] >= 32 && p8[k] < 127 ? p8[k] : '.');
            printf("\"\n");
        }

        hdr("objective-c bridge");
        ObjCBridge& bridge = *new ObjCBridge(memory, loader);
        recompilerSetBridge(&bridge);
        if (!opened_files.empty()) bridge.libc().setOwnLibraries(own_files);
        int bound = use_bridge ? bridge.bindClasses() : 0;
        if (use_bridge) bridge.bindDataSymbols();
        if (use_bridge) bridge.bindConstantStrings(img);
        int made = use_bridge ? bridge.registerGuestClasses(img) : 0;
        if (!use_bridge) printf("  disabled (--no-bridge)\n");
        printf("  %d imported classes resolved to native objects\n", bound);
        printf("  %d guest classes registered natively, %u ivar offsets relocated\n",
               made, bridge.ivarsRelocated());
        printf("  %u IMP trampolines installed (%u methods not marshallable yet)\n",
               bridge.trampolines(), bridge.trampolinesFailed());
        printf("  %u recompiled functions available\n", recompilerFunctionCount());
        if (!bridge.unregisteredClasses().empty()) {
            printf("  %zu without a resolvable superclass on this host:\n",
                   bridge.unregisteredClasses().size());
            printf("   ");
            for (const auto& n : bridge.unregisteredClasses()) printf(" %s", n.c_str());
            printf("\n");
        }

        if (send_class && send_sel && use_bridge) {
            hdr("one send");
            using Make = void* (*)(void*, SEL);
            void* made_obj = reinterpret_cast<Make>(objc_msgSend)(
                reinterpret_cast<Make>(objc_msgSend)((void*)objc_getClass(send_class),
                                                     sel_registerName("alloc")),
                sel_registerName("init"));
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0500000u;
            std::string perr;
            if (made_obj && memory.mapRange(scratch, 0x4000, kProtRead | kProtWrite, &perr) &&
                memory.commit(&perr)) {
                probe.cpu().sp() = scratch + 0x3000;
                probe.cpu().r[0] = bridge.handleFor(made_obj);
                probe.cpu().r[1] = bridge.guestSelector(send_sel);
                probe.cpu().r[2] = 0;
                probe.cpu().r[3] = 0;
                probe.cpu().lr() = 0;
                const uint32_t send =
                    loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
                BridgeResult br = bridge.dispatch(probe, send);
                printf("  -[%s %s] on a %s: %s, pc %#x\n", send_class, send_sel,
                       object_getClassName((id)made_obj),
                       br.handled ? "handled" : br.error.c_str(), probe.cpu().pc());
            } else {
                printf("  could not make a %s\n", send_class);
            }
        }

#include "m32run/probes_dlsym_to_dsp.cpp"

#include "m32run/probe_devicefacts.cpp"

#include "m32run/probe_netnames.cpp"

#include "m32run/probe_iostreams.cpp"

#include "m32run/probes_callslices_to_dataconst.cpp"

#include "m32run/probe_strings.cpp"

#include "m32run/probe_libcformat.cpp"

#include "m32run/probe_fpanswers.cpp"

#include "m32run/probe_survey_1.cpp"
#include "m32run/probe_survey_2.cpp"

#include "m32run/probes_xml_sqlite.cpp"

#include "m32run/probe_protos.cpp"

#include "m32run/probe_guestpaths.cpp"

#include "m32run/probe_glkit.cpp"

#include "m32run/probe_plainstruct.cpp"

#include "m32run/probe_realdoubles.cpp"

#include "m32run/probe_numberwidths.cpp"

#include "m32run/probe_guestwidths.cpp"

#include "m32run/probe_typedfloat.cpp"

#include "m32run/probe_stringbytes.cpp"

#include "m32run/probe_databytes.cpp"

#include "m32run/probe_widecstring.cpp"

#include "m32run/probe_stringencodings.cpp"

#include "m32run/probe_guestbytes.cpp"

#include "m32run/probe_isawrite.cpp"

#include "m32run/probe_sendwalks.cpp"

#include "m32run/probe_homelinks.cpp"

#include "m32run/probe_overlaylinks.cpp"

#include "m32run/probe_dladdr.cpp"

#include "m32run/probe_kvstore.cpp"

#include "m32run/probe_systemstores.cpp"
#include "m32run/probe_runtimeasks.cpp"
#include "m32run/probe_keychain.cpp"
#include "m32run/probe_keychain_refs.cpp"
#include "m32run/probe_mainqueue.cpp"
#include "m32run/probe_nillist.cpp"

#include "m32run/probe_outslots.cpp"
#include "m32run/probe_takendown.cpp"
#include "m32run/probe_handleturn.cpp"
#include "m32run/probe_invocationwords.cpp"
#include "m32run/probe_threadends.cpp"
#include "m32run/probe_keyed.cpp"
#include "m32run/probe_lookalike.cpp"
#include "m32run/probe_ownstream.cpp"
#include "m32run/probe_shared.cpp"

#include "m32run/probe_eratext.cpp"

#include "m32run/probe_guestinfo.cpp"

#include "m32run/probe_imageslack.cpp"

#include "m32run/probe_retiredfont.cpp"

#include "m32run/probe_uikitsound.cpp"

#include "m32run/probe_tzdatabase.cpp"

#include "m32run/probe_showglyphs.cpp"

#include "m32run/probe_oldglyphs.cpp"

#include "m32run/probe_sendoutside.cpp"
#include "m32run/probe_handlesleft.cpp"

#include "m32run/probes_gen_dispatch_sources.cpp"

#include "m32run/probes_uuid_to_sjlj.cpp"

#include "m32run/probe_dyncast.cpp"

#include "m32run/probes_hthreads_to_tokens.cpp"

#include "m32run/probe_rtsched.cpp"

#include "m32run/probe_launchturn.cpp"

#include "m32run/probe_firstdisplay.cpp"

#include "m32run/probe_plaincf.cpp"
#include "m32run/probe_containers.cpp"

#include "m32run/probe_viewstore.cpp"
#include "m32run/probe_contextbytes.cpp"

#include "m32run/probe_skippad.cpp"

#include "m32run/probe_cgrelease.cpp"

#include "m32run/probe_dyinghandle.cpp"

#include "m32run/probe_lastheld.cpp"

#include "m32run/probe_viewbytes.cpp"

#include "m32run/probe_ownmain.cpp"
#include "m32run/probe_startsbehind.cpp"
#include "m32run/probe_kernelsources.cpp"

#include "m32run/probe_onceperform.cpp"

#include "m32run/probe_mainhops.cpp"

#include "m32run/probe_hotwindow.cpp"

#include "m32run/probe_hotthreads.cpp"

#include "m32run/probe_cpucensus.cpp"

#include "m32run/probe_stepunverified.cpp"

#include "m32run/probe_mainsleep.cpp"

#include "m32run/probe_condsignal.cpp"

#include "m32run/probe_oneatatime.cpp"
#include "m32run/probe_mainwaits.cpp"

#include "m32run/probe_setwaitname.cpp"

#include "m32run/probe_piperead.cpp"

#include "m32run/probe_cfsocket.cpp"

#include "m32run/probe_threadstate.cpp"

#include "m32run/probe_stopbound.cpp"

#include "m32run/probe_rbwalk.cpp"
        if (!importcases_path.empty())
            return importcases::run(bridge, memory, img, loader, importcases_write, importcases_path);
        if (do_importfault) return importfault::run(img, memory, loader, bridge);
        if (do_aldiff) return aldiff::run(img, memory, loader, aldiff_cycles);
        if (do_alvisit) return alvisit::run(img, memory, loader, alvisit_rounds);
        if (do_alclose) return alvisit::closeCurrent(img, memory, loader, alclose_rounds);
        if (do_alinterrupt) return alinterrupt::run(img, memory, loader, alinterrupt_rounds);
        if (do_alsound) return alsound::run(img, memory, loader);
        if (do_almix) return almix::run(img, memory, loader);

#include "m32run/probe_lateimport.cpp"

#include "m32run/probe_emptypackets.cpp"

#include "m32run/probe_threadshell.cpp"

#include "m32run/probe_containerkind.cpp"
#include "m32run/probe_lentbuffers.cpp"
#include "m32run/probe_initialises.cpp"

#include "m32run/probe_relaunchorder.cpp"

#include "m32run/probe_relaunchprefix.cpp"

#include "m32run/probe_levelclock.cpp"

#include "m32run/probe_unitformat.cpp"

#include "m32run/probe_blockscope.cpp"

#include "m32run/probe_ptrreturn.cpp"

#include "m32run/probe_pointervalue.cpp"

#include "m32run/probe_literals.cpp"

#include "m32run/probe_kvcscalars.cpp"

#include "m32run/probe_observations.cpp"

#include "m32run/probe_dyldversions.cpp"
#include "m32run/probe_fixedlayout.cpp"

#include "m32run/probe_holdblocks.cpp"

#include "m32run/probe_blockcounts.cpp"

#include "m32run/probe_suspend.cpp"

#include "m32run/probe_audioinfo.cpp"

#include "m32run/probe_trampgaps.cpp"

#include "m32run/probe_smallstret.cpp"

#include "m32run/probe_guardfault.cpp"

#include "m32run/probe_allocators.cpp"

#include "m32run/probe_loadbase.cpp"
        if (do_fpcrboundary) return fpcrboundary::run(img, memory, loader, bridge);
        if (do_devicehelpers) return devicehelpers::run(img, memory, loader, bridge);
        if (do_devicedirs) return devicedirs::run(img, memory, loader, bridge);
        if (do_devicetime) return devicetime::run(img, memory, loader, bridge);
        if (do_gksession) return gksession::run(img, memory, loader, bridge);
        if (do_cameraframes) return cameraframes::run(img, memory, loader, bridge);
        if (do_privacystandins) return privacystandins::run(img, memory, loader, bridge);
#if IOS32_JIT
        if (do_jitfaults) return jitfaults::run(img, memory, loader, jitdiff_mutate);
        if (do_jitsessions) return jitsessions::run(img, memory, loader);
        if (do_jitstandins) return jitstandins::run(img, memory, loader, jitdiff_mutate);
        if (do_standinloop) return standinloop::run(img, memory, loader, standinloop_n);
        if (do_importloop) return importloop::run(img, memory, loader, bridge, importloop_n);
        if (do_jitlinks) return jitlinks::run(img, memory, loader, jitdiff_mutate);
        if (do_jitfences)
            return jitfences::run(img, memory, loader, jitdiff_mutate, jitfences_turns, jitfences_rounds);
#else
        (void)do_jitfaults;
        (void)do_jitsessions;
        (void)do_jitstandins;
        (void)do_standinloop;
        (void)standinloop_n;
        (void)do_importloop;
        (void)importloop_n;
        (void)do_jitlinks;
        (void)do_jitfences;
        (void)jitfences_turns;
        (void)jitfences_rounds;
#endif

#include "m32run/probe_nullfield.cpp"

#include "m32run/probe_sigill.cpp"

#include "m32run/probe_sigleave.cpp"

#include "m32run/probe_heapbits.cpp"

#include "m32run/probe_heapholes.cpp"

#include "m32run/probe_backtrace.cpp"

#include "m32run/probe_sourceloop.cpp"

#include "m32run/probe_callbackwords.cpp"
#include "m32run/probe_bonjournobody.cpp"
#include "m32run/probe_shownimages.cpp"
#include "m32run/probe_cfcontext.cpp"

#include "m32run/probe_turnwatch.cpp"

#include "m32run/probe_pumplend.cpp"
#include "m32run/probe_slowcalls.cpp"

#include "m32run/probe_renderwakes.cpp"

#include "m32run/probe_streamwait.cpp"

#include "m32run/probe_ffenable.cpp"

#include "m32run/probe_boolreturn.cpp"

#include "m32run/probe_statusbar.cpp"

#include "m32run/probe_ffshader.cpp"

#include "m32run/probes_gmutex_to_slices.cpp"

#include "m32run/probes_resamplediff_haardiff.cpp"

#include "m32run/probe_planesdiff.cpp"

#include "m32run/probe_hashdiff.cpp"

#include "m32run/bench_callback.cpp"

#include "m32run/probe_sorts.cpp"

#include "m32run/bench.cpp"

        if (!matcalls.empty()) {
        Interpreter probe(img, memory, loader);
        // Somewhere mapped and otherwise unused. armv7 iOS is softfp, so the
        // float arguments travel in the core registers after `this`.
        const uint32_t scratch = 0x50000000u;
        std::string merr;
        if (!memory.mapRange(scratch, 4096, kProtRead | kProtWrite, &merr) ||
            !memory.commit(&merr)) {
            fprintf(stderr, "error: %s\n", merr.c_str());
            return 1;
        }
        for (int i = 0; i < 64; ++i) memory.write<uint8_t>(scratch + i, 0xCD);
        hdr("matrix probe");
        for (const std::string& spec : matcalls) {
            size_t colon = spec.find(':');
            uint32_t fn = strtoul(spec.substr(0, colon).c_str(), nullptr, 0);
            std::vector<float> fargs;
            if (colon != std::string::npos) {
                std::string rest = spec.substr(colon + 1);
                size_t pos = 0;
                while (pos < rest.size()) {
                    size_t comma = rest.find(',', pos);
                    if (comma == std::string::npos) comma = rest.size();
                    fargs.push_back(strtof(rest.substr(pos, comma - pos).c_str(), nullptr));
                    pos = comma + 1;
                }
            }
            // armv7 iOS is softfp: the floats travel in the core registers
            // after `this`, and the fifth onward go on the stack.
            std::vector<uint32_t> args{scratch};
            std::vector<uint32_t> spill;
            for (size_t i = 0; i < fargs.size(); ++i) {
                uint32_t bits;
                memcpy(&bits, &fargs[i], 4);
                if (args.size() < 4) args.push_back(bits);
                else spill.push_back(bits);
            }
            uint32_t sp = (scratch + 3072) & ~7u;
            sp -= static_cast<uint32_t>(spill.size() * 4);
            sp &= ~7u;
            for (size_t i = 0; i < spill.size(); ++i) {
                memory.write<uint32_t>(sp + static_cast<uint32_t>(i * 4), spill[i]);
            }
            probe.cpu().sp() = sp;
            StopReason r = probe.call(fn, args, budget);
            printf("  %#x(", fn);
            for (size_t i = 0; i < fargs.size(); ++i) {
                printf("%s%g", i ? ", " : "", fargs[i]);
            }
            printf(") -> %s\n", stopReasonName(r));
        }
        for (int row = 0; row < 4; ++row) {
            printf("   ");
            for (int col = 0; col < 4; ++col) {
                uint32_t bits = memory.read<uint32_t>(scratch + (row * 4 + col) * 4);
                float f;
                memcpy(&f, &bits, 4);
                printf(" %12g", f);
            }
            printf("\n");
        }
        return 0;
    }

    hdr("entry point");
        Interpreter interpreter(img, memory, loader);
        interpreter.setTrace(trace);
        interpreter.cpu().sp() = kInitialSp;
        // crt start reads argc at [sp] and treats sp+4 as argv[]
        memory.write<uint32_t>(kInitialSp, 1);
        memory.write<uint32_t>(kInitialSp + 4, 0);
        memory.write<uint32_t>(kInitialSp + 8, 0);

        // UIApplicationDidFinishLaunchingNotification, heard as anything in
        // the process hears it: how often it was posted, and how many calls
        // into the guest were under way at the first -- one at least while
        // the delegate's launch callback has not returned.
        struct LaunchHeard {
            ObjCBridge* bridge;
            int times = 0, calls_then = 0;
        } launch_heard{&bridge};
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetLocalCenter(), &launch_heard,
            [](CFNotificationCenterRef, void* observer, CFNotificationName, const void*,
               CFDictionaryRef) {
                auto* heard = static_cast<LaunchHeard*>(observer);
                if (heard->times++ == 0) heard->calls_then = heard->bridge->callDepth();
            },
            CFSTR("UIApplicationDidFinishLaunchingNotification"), nullptr,
            CFNotificationSuspensionBehaviorDeliverImmediately);

        // --end closes the files as the launcher does when a session ends, and
        // libxml2's documents, parsers and writers with them, and says how
        // many blocks of the host's the run left before and after. The guest
        // heap's list of what the guest never freed goes too, as it does
        // there, or it would be most of what is counted.
        if (do_end) HostBlocks::watch();

        StopReason r = interpreter.call(img.entry(), {}, budget);
        // Every import trap the bridge can service resumes the guest at lr,
        // so the loop only exits on something genuinely unhandled.
        while (use_bridge && r == StopReason::ImportTrap) {
            BridgeResult br = bridge.dispatch(interpreter, interpreter.stopImport());
            if (!br.handled) {
                printf("  bridge: \033[33m%s\033[0m\n", br.error.c_str());
                break;
            }
            r = interpreter.run(budget);
        }
        describeStop(interpreter, loader, r);
        if (r == StopReason::ImportTrap) dumpArgs(interpreter, memory, &bridge);
        printf("  %llu messages sent, %zu native object handles\n",
               (unsigned long long)bridge.messagesSent(), bridge.liveHandles() - 1);
        printf("  %llu guest-class instances allocated in the guest window "
               "(%u bytes)\n",
               (unsigned long long)bridge.guestAllocations(), bridge.heapUsed());
        if (bridge.guestSteps()) {
            printf("  %llu instructions executed inside native -> guest callbacks"
                   " (deepest %llu, ended at %#x)\n",
                   (unsigned long long)bridge.guestSteps(),
                   (unsigned long long)bridge.deepestCall(), bridge.deepestStop());
        }
        if (bridge.launched()) {
            printf("  delegate launch callback returned %d\n", bridge.launchResult());
            printf("  launch notification posted %d time(s), with %d guest call(s) under way\n",
                   launch_heard.times, launch_heard.calls_then);
        }
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetLocalCenter(),
                                                &launch_heard);
        if (do_end) {
            const ptrdiff_t at_end = HostBlocks::left();
            bridge.libc().closeOpenFiles();
            bridge.libc().heap().forgetBlocks();
            const ptrdiff_t once_over = HostBlocks::left();
            HostBlocks::stop();
            printf("  the run left %td blocks of the host's, and %td once the session was over\n", at_end, once_over);
            printf("  the most of those by size: %s bytes\n", HostBlocks::sizes(8).c_str());
        }
    }

    printf("\n\033[32mloaded ok\033[0m\n");
    return 0;
}
