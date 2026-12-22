// The block JIT's code buffer. See ios32/jit_host.h.
//
// Everything below assumes an arm64 Apple host. On anything else the buffer
// reports itself unavailable, and so does the JIT over it.
//
// The whole file is under IOS32_JIT: the app's project lists it among its
// sources, and a build without the JIT compiles it to nothing.
#if IOS32_JIT
#include "ios32/jit_host.h"

#include <sys/mman.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>

#include "ios32/jit.h"

#include "../host/jit_probe.h"

#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/vm_region.h>
#include <pthread.h>
#include <unistd.h>
#endif

namespace ios32 {

#if defined(__aarch64__) && defined(__APPLE__)
namespace {

// What IOS32_JIT_CODE_MEMORY asks for, read once a process.
enum class Asked { Nothing, Toggle, TwoViews, Prepared, Unknown };

Asked asked() {
    static const Asked a = [] {
        const char* v = getenv("IOS32_JIT_CODE_MEMORY");
        if (!v || !*v) return Asked::Nothing;
        if (!strcmp(v, "toggle")) return Asked::Toggle;
        if (!strcmp(v, "two-views")) return Asked::TwoViews;
        if (!strcmp(v, "prepared")) return Asked::Prepared;
        return Asked::Unknown;
    }();
    return a;
}

// Whether a prepared buffer's second view is made before the debugger is
// asked, and not after: IOS32_JIT_PREPARE_VIEWS=first. Which order a device
// wants is for a device to say; after is the order the region is known to be
// prepared in elsewhere, and the other is here for a log to ask for.
bool viewsFirst() {
    static const bool first = [] {
        const char* v = getenv("IOS32_JIT_PREPARE_VIEWS");
        return v && !strcmp(v, "first");
    }();
    return first;
}

// How many bytes of blocks the buffer takes: JitCode::kReserved, or what
// IOS32_JIT_CODE_MEMORY_BYTES says.
size_t room() {
    static const size_t bytes = [] {
        if (const char* v = getenv("IOS32_JIT_CODE_MEMORY_BYTES")) {
            const unsigned long long n = strtoull(v, nullptr, 0);
            if (n) return static_cast<size_t>(n);
        }
        return JitCode::kReserved;
    }();
    return bytes;
}

// What the kernel granted for the page at `addr`: its protection, and
// whether the entry is a JIT one. The answer a return value is not -- iOS
// gives back a writable mapping with no execute for a request it will not
// grant, and calls that success. See core/host/jit_probe.c, which asks the
// same way.
bool granted(const void* addr, vm_prot_t* prot, bool* jit) {
    vm_address_t a = reinterpret_cast<vm_address_t>(addr);
    vm_size_t size = 0;
    natural_t depth = 0;
    vm_region_submap_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
    if (vm_region_recurse_64(mach_task_self(), &a, &size, &depth,
                             reinterpret_cast<vm_region_recurse_info_t>(&info),
                             &count) != KERN_SUCCESS)
        return false;
    // Past the page asked about: nothing is mapped there.
    if (reinterpret_cast<vm_address_t>(addr) < a) return false;
    *prot = info.protection;
    *jit = (info.flags & VM_REGION_FLAG_JIT_ENABLED) != 0;
    return true;
}

}  // namespace
#endif

// One MAP_JIT region, read back: a real JIT entry with all three protections,
// which a thread then has writable or executable and never both.
bool JitCode::mapToggled() {
#if defined(__aarch64__) && defined(__APPLE__) && TARGET_OS_OSX
    void* p = mmap(nullptr, size_, PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (p == MAP_FAILED) {
        why_not_ = "mmap refused a MAP_JIT region";
        return false;
    }
    vm_prot_t prot = 0;
    bool jit = false;
    const vm_prot_t all = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
    if (!granted(p, &prot, &jit) || !jit || (prot & all) != all) {
        munmap(p, size_);
        why_not_ = "mmap answered MAP_JIT with a mapping that is not a JIT region";
        return false;
    }
    run_ = write_ = static_cast<uint8_t*>(p);
    toggled_ = true;
    mapping_ = "MAP_JIT rwx, written under the thread's toggle";
    return true;
#else
    why_not_ = "the MAP_JIT toggle is macOS's, and this is not macOS";
    return false;
#endif
}

// The same pages twice. The first mapping is made read-write and mapped
// again; then the first is made read-execute, and the second is what is
// left to write through. Both protections are read back, and a word written
// through the one is read through the other before either is believed.
//
// With a debugger, the buffer is a prepared one: the first view is made
// read-execute and read back, the debugger is asked to prepare it, the
// second view is made of what it prepared, and when both have been read
// back and found the same pages the debugger is sent away. Whatever comes
// of it, a debugger that was asked is sent away. A debugger that prepared
// nothing answers something that is not the address, and that is a refusal
// like any other step's: no word of the buffer is run.
bool JitCode::mapTwoViews(const Debugger* debugger) {
#if defined(__aarch64__) && defined(__APPLE__)
    void* first = mmap(nullptr, size_, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (first == MAP_FAILED) {
        why_not_ = "mmap refused the code buffer";
        return false;
    }
    vm_address_t second = 0;
    bool asked_debugger = false;
    auto give_up = [&](const char* why) {
        if (asked_debugger) debugger->detach();
        munmap(first, size_);
        if (second) munmap(reinterpret_cast<void*>(second), size_);
        why_not_ = why;
        return false;
    };
    // The second view. vm_remap, of mach/vm_map.h: mach_vm_remap's header
    // says "unsupported" in both iOS SDKs.
    auto view_again = [&] {
        vm_prot_t cur = 0, max = 0;
        return vm_remap(mach_task_self(), &second, size_, 0, VM_FLAGS_ANYWHERE, mach_task_self(),
                        reinterpret_cast<vm_address_t>(first), FALSE, &cur, &max,
                        VM_INHERIT_NONE) == KERN_SUCCESS;
    };
    const bool views_first = !debugger || viewsFirst();
    if (views_first && !view_again()) {
        second = 0;
        return give_up("vm_remap refused a second view of the code buffer");
    }
    // Read-execute and never read-write-execute: the latter is the request
    // iOS answers by leaving the execute out.
    if (mprotect(first, size_, PROT_READ | PROT_EXEC) != 0)
        return give_up("mprotect refused to make the code buffer read-execute");
    vm_prot_t run_prot = 0, write_prot = 0;
    bool jit = false;
    const vm_prot_t all = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
    if (!granted(first, &run_prot, &jit) || (run_prot & all) != (VM_PROT_READ | VM_PROT_EXECUTE))
        return give_up("the view of the code buffer to run through did not become read-execute");
    if (debugger) {
        asked_debugger = true;
        const uint64_t answer = debugger->prepare(first, size_);
        if (answer != reinterpret_cast<uint64_t>(first))
            return give_up(answer ? "the debugger answered another address than the code buffer's when asked to "
                                    "prepare it"
                                  : "no debugger prepared the code buffer");
    }
    if (!views_first) {
        if (!view_again()) {
            second = 0;
            return give_up("vm_remap refused a second view of the code buffer the debugger prepared");
        }
        // A view made of pages that are read-execute by now is read-execute
        // itself, and this one is the one to write through.
        if (mprotect(reinterpret_cast<void*>(second), size_, PROT_READ | PROT_WRITE) != 0)
            return give_up("mprotect refused to make the second view of the code buffer read-write");
    }
    if (!granted(reinterpret_cast<void*>(second), &write_prot, &jit) ||
        (write_prot & all) != (VM_PROT_READ | VM_PROT_WRITE))
        return give_up("the view of the code buffer to write through is not read-write");
    // The same pages, and not a copy of them.
    uint32_t* through = reinterpret_cast<uint32_t*>(second);
    const uint32_t* seen = static_cast<const uint32_t*>(first);
    *through = 0x600DF00Du;
    if (*seen != 0x600DF00Du) return give_up("the two views of the code buffer are not the same pages");
    *through = 0;
    if (asked_debugger) debugger->detach();
    run_ = static_cast<uint8_t*>(first);
    write_ = reinterpret_cast<uint8_t*>(second);
    mapping_ = debugger ? "two views of the same pages, prepared through the debugger, r-x to run and rw- to write"
                        : "two views of the same pages, r-x to run and rw- to write";
    return true;
#else
    (void)debugger;
    why_not_ = "not an arm64 Apple host";
    return false;
#endif
}

JitCode::JitCode(const Plan& plan) {
#if defined(__aarch64__) && defined(__APPLE__)
    // Whole pages are mapped, and no more of them filled than was asked for.
    room_ = room();
    const size_t page = static_cast<size_t>(getpagesize());
    size_ = (room_ + page - 1) / page * page;
    // A buffer is prepared by a debugger, and only the caller has one.
    const bool has_debugger = plan.debugger.prepare && plan.debugger.detach;
    auto prepared = [&] {
        if (has_debugger) return mapTwoViews(&plan.debugger);
        why_not_ = "a prepared code buffer is prepared by a debugger, and there is none to ask";
        return false;
    };
    bool mapped = false;
    // What the variable says, and with nothing said what the caller does.
    switch (asked()) {
    case Asked::Toggle:
        mapped = mapToggled();
        break;
    case Asked::TwoViews:
        mapped = mapTwoViews(nullptr);
        break;
    case Asked::Prepared:
        mapped = prepared();
        break;
    case Asked::Nothing:
        switch (plan.backing) {
        case Backing::AsAsked:
            // The toggle where there is one, which is macOS; the two views
            // where there is not, or where the region was not granted.
            mapped = mapToggled() || mapTwoViews(nullptr);
            break;
        case Backing::Toggle:
            mapped = mapToggled();
            break;
        case Backing::TwoViews:
            mapped = mapTwoViews(nullptr);
            break;
        case Backing::Prepared:
            mapped = prepared();
            break;
        }
        break;
    case Asked::Unknown:
        why_not_ = "IOS32_JIT_CODE_MEMORY is neither two-views nor toggle nor prepared";
        break;
    }
    if (!mapped) {
        run_ = write_ = nullptr;
        size_ = 0;
    }
#else
    (void)plan;
    why_not_ = "not an arm64 Apple host";
#endif
}

// Made once and never destroyed: blocks of a session that is over may be
// running yet, on a thread nothing waited for, when the process ends.
JitCode& JitCode::ofProcess(const Plan& plan) {
    static JitCode* const code = [&plan] {
        JitCode* made = new JitCode(plan);
        if (made->available()) noteJitCode(made->begin(), made->size());
        return made;
    }();
    return *code;
}

JitCode& JitCode::ofProcess() {
    return ofProcess(Plan());
}

// mov w0, #42; ret. Installed as a block is, run, and taken out again where
// nothing else is in the buffer: the next block is then at the start, as it
// would have been.
int JitCode::test() {
#if defined(__aarch64__) && defined(__APPLE__)
    static const uint32_t kBlock[] = {0x52800540u, 0xD65F03C0u};
    const void* at = install(kBlock, sizeof kBlock / sizeof kBlock[0]);
    if (!at) return -1;
    const int answered = reinterpret_cast<int (*)()>(const_cast<void*>(at))();
    std::lock_guard<std::mutex> hold(lock_);
    if (holders_ == 0) {
        used_ = 0;
        full_ = false;
    }
    return answered;
#else
    return -1;
#endif
}

void JitCode::take() {
    std::lock_guard<std::mutex> hold(lock_);
    ++holders_;
}

// The last JIT that held the buffer is gone, and with it every thread that
// could run what is here: the next block is written at the start, over what
// was. install tells the instruction cache of each range it writes, so a
// block that comes to an address another had is what runs there.
void JitCode::giveBack() {
    std::lock_guard<std::mutex> hold(lock_);
    if (holders_ == 0 || --holders_ != 0) return;
    used_ = 0;
    full_ = false;
}

size_t JitCode::used() const {
    std::lock_guard<std::mutex> hold(lock_);
    return used_;
}

const void* JitCode::install(const uint32_t* words, size_t count) {
#if defined(__aarch64__) && defined(__APPLE__)
    const size_t bytes = count * 4;
    if (!run_) return nullptr;
    std::lock_guard<std::mutex> hold(lock_);
    if (used_ + bytes > room_) {
        // Full. What has no block yet is interpreted from here on, which the
        // JIT remembers an address at a time; said once.
        if (!full_) {
            full_ = true;
            fprintf(stderr, "ios32: the JIT's code buffer is full at %zu of %zu bytes: what has no block "
                            "yet is interpreted\n", used_, room_);
        }
        return nullptr;
    }
    // The copy, through the view that is written through, and then the
    // instruction cache, told of the addresses the block runs at: the
    // processor may hold what those addresses held before, and running a
    // block before it is told otherwise runs that. Only then is the address
    // answered, which is what publishes the block: the JIT gives it to its
    // table after this returns, and a thread of the session finds it there.
    // A MAP_JIT region is writable or executable for this thread, never
    // both, so the copy is between the two halves of its toggle -- which is
    // this thread's alone: the region stays executable for every other
    // thread, whose blocks run on beside the copy. The two views need
    // nothing opened, and no other thread's code is taken from under it.
    uint8_t* dst = write_ + used_;
    void* at = run_ + used_;
#if TARGET_OS_OSX
    if (toggled_) {
        pthread_jit_write_protect_np(0);
        memcpy(dst, words, bytes);
        pthread_jit_write_protect_np(1);
    } else
#endif
    {
        memcpy(dst, words, bytes);
    }
    sys_icache_invalidate(at, bytes);
    used_ += bytes;
    return at;
#else
    (void)words;
    (void)count;
    return nullptr;
#endif
}

// IOS32_JIT_LINKS=0, read once: no JIT of the process links a block to
// another, and no word installed is ever written over. Anything else, or
// nothing, and they do. Here beside the write it turns off, with the rest of
// what the environment says of the code buffer.
bool Jit::links() {
    static const bool on = [] {
        const char* v = getenv("IOS32_JIT_LINKS");
        return !(v && !strcmp(v, "0"));
    }();
    return on;
}

// A link, or its undoing: one word of a block already installed, and maybe
// being run. See jit_host.h for why only a `b` over a `b`. The word goes the
// way a block's words went: through the view that is written through, under
// this thread's toggle where the buffer is one MAP_JIT region -- the region
// stays executable for every other thread meanwhile -- and then the
// instruction cache is told of the address the word runs at. A word of four
// bytes at an address that is a multiple of four is one store: no thread
// reads half of it.
bool JitCode::patch(const void* at, uint32_t word) {
#if defined(__aarch64__) && defined(__APPLE__)
    const auto is_b = [](uint32_t w) { return (w & 0xFC000000u) == 0x14000000u; };
    const uint8_t* where = static_cast<const uint8_t*>(at);
    if (!run_ || !is_b(word)) return false;
    std::lock_guard<std::mutex> hold(lock_);
    if (where < run_ || where + 4 > run_ + used_ || (where - run_) % 4 != 0) return false;
    uint32_t* dst = reinterpret_cast<uint32_t*>(write_ + (where - run_));
    uint32_t was;
    memcpy(&was, where, sizeof was);
    if (!is_b(was)) return false;
#if TARGET_OS_OSX
    if (toggled_) {
        pthread_jit_write_protect_np(0);
        __atomic_store_n(dst, word, __ATOMIC_RELAXED);
        pthread_jit_write_protect_np(1);
    } else
#endif
    {
        __atomic_store_n(dst, word, __ATOMIC_RELAXED);
    }
    sys_icache_invalidate(const_cast<void*>(at), 4);
    return true;
#else
    (void)at;
    (void)word;
    return false;
#endif
}

}  // namespace ios32

// The buffer as core/host/jit_probe.c asks for it, which is C and makes the
// app's one answer of its JIT: mapped the way it says, and then tried.
extern "C" const char* ios32_jit_code_map(JitBackend backend, const JitDebugger* debugger, const char** why_not) {
    ios32::JitCode::Plan plan;
    switch (backend) {
    case JitBackendAsAsked:
        plan.backing = ios32::JitCode::Backing::AsAsked;
        break;
    case JitBackendToggle:
        plan.backing = ios32::JitCode::Backing::Toggle;
        break;
    case JitBackendTwoViews:
        plan.backing = ios32::JitCode::Backing::TwoViews;
        break;
    case JitBackendPrepared:
        plan.backing = ios32::JitCode::Backing::Prepared;
        break;
    }
    if (debugger) {
        plan.debugger.prepare = debugger->prepare;
        plan.debugger.detach = debugger->detach;
    }
    ios32::JitCode& code = ios32::JitCode::ofProcess(plan);
    if (code.available()) return code.mapping();
    *why_not = code.whyNot();
    return nullptr;
}

extern "C" int ios32_jit_code_test(void) {
    ios32::JitCode& code = ios32::JitCode::ofProcess();
    return code.available() ? code.test() : -1;
}

#endif  // IOS32_JIT
