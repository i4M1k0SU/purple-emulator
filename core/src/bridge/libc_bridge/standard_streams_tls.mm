// Part of core/src/bridge/libc_bridge.mm: the standard streams laid out for the guest, entrySection(), the Diffie-Hellman group's token, and thread-local destructors.
// See the header. The layout is the one every shim here already reads: the
// virtual-base offset three words in front of the vptr, and the basic_ios at
// that offset from `this`. Eight is this side's choice and nothing outside
// this file depends on the number -- the guest reaches the subobject only
// through the offset it is told.
void LibcBridge::layOutStandardStream(uint32_t addr, uint32_t vtable, int which) {
    if (which < 0 || which > 3 || !addr || !vtable) return;
    GuestMemory& memory = *memory_;
    constexpr uint32_t kVBase = 8;
    // vptr[-3] is the offset; the two words between it and the vptr are the
    // offset-to-top and the typeinfo pointer, neither of which anything here
    // reads. The slots behind the vptr stay zero: a standard stream is never
    // deleted and nothing calls a virtual on it.
    memory.write<uint32_t>(vtable, kVBase);
    memory.write<uint32_t>(vtable + 4, 0);
    memory.write<uint32_t>(vtable + 8, 0);
    const uint32_t vptr = vtable + 12;
    memory.write<uint32_t>(vptr, 0);
    memory.write<uint32_t>(addr, vptr);
    const uint32_t ios = addr + kVBase;
    memory.write<uint32_t>(ios + kIosState, 0);
    memory.write<uint32_t>(ios + kIosWidth, 0);
    memory.write<uint32_t>(ios + kIosFlags, kFmtSkipws | kFmtDec);
    memory.write<uint32_t>(ios + kIosPrecision, 6);
    memory.write<uint8_t>(ios + kIosFillInit, 0);
    // No streambuf: there is no console here to be the stream of. The insert
    // path answers these three by name instead; see flushStandardStream.
    memory.write<uint32_t>(ios + kIosStreambuf, 0);
    std_streams_[which] = addr;
}

void LibcBridge::flushStandardStream(int which) {
    if (which < 0 || which > 2) return;
    std::string& line = std_stream_line_[which];
    if (line.empty()) return;
    static const char* const kNames[3] = {"cout", "cerr", "clog"};
    if (++std_stream_lines_ <= 2000) {
        NSLog(@"ios32: guest %s: %s", kNames[which], line.c_str());
    }
    line.clear();
}

// See the header. A wostream is its vptr and the wide basic_ios four bytes
// in, over the standard wide ostream table, and its buffer is a
// basic_streambuf<wchar_t> of this side's whose overflow wideIostream sends to
// the log a line at a time; wcin is a wistream with no buffer at all, as cin
// is. The format state is basic_ios::init's.
void LibcBridge::layOutWideStandardStream(uint32_t addr, int which, const Loader& loader,
                                          ObjCBridge& objc) {
    if (which < 0 || which > 3 || !addr) return;
    GuestMemory& memory = *memory_;
    const bool in = which == 3;
    const uint32_t vt = iostreamTable(in ? "__ZTVSt13basic_istreamIwSt11char_traitsIwEE"
                                         : "__ZTVSt13basic_ostreamIwSt11char_traitsIwEE",
                                      loader, objc);
    const uint32_t sbvt = iostreamTable("__ZTVSt15basic_streambufIwSt11char_traitsIwEE", loader, objc);
    if (!vt || !sbvt) return;
    const uint32_t vb = in ? 8 : 4;
    memset(memory.host(addr), 0, kGuestWideStreamCell);
    memory.write<uint32_t>(addr, vt + 12);
    const uint32_t ios = addr + vb;
    memory.write<uint32_t>(ios, vt + 32);
    memory.write<uint32_t>(ios + kIosFlags, kFmtSkipws | kFmtDec);
    memory.write<uint32_t>(ios + kIosPrecision, 6);
    uint32_t sb = 0;
    if (!in && (sb = heap_.alloc(32))) {
        memset(memory.host(sb), 0, 32);
        memory.write<uint32_t>(sb, sbvt + 8);
        wide_std_bufs_[which] = sb;
    }
    memory.write<uint32_t>(ios + 124, sb);                 // _M_streambuf
    memory.write<uint32_t>(ios + kIosState, sb ? 0u : kBadBit);
}

// See the header. libc++'s ostream is its vptr with basic_ios four bytes in,
// over the table this side builds for a standalone one, and the buffer is a
// __stdoutbuf of this side's whose characters reach the log a line at a time
// -- see `sputn` in libcxxStreams. The format state is basic_ios::init's:
// skipws and dec, precision six, a fill not yet chosen; cerr is unitbuf.
void LibcBridge::layOutLibcxxStandardStream(uint32_t addr, int which, const Loader& loader,
                                            ObjCBridge& objc) {
    if (which < 0 || which > 4 || !addr) return;
    GuestMemory& memory = *memory_;
    // cin (4): an istream -- its vptr and __gc_, basic_ios eight bytes in --
    // with no buffer at all, so every extraction from it meets end-of-file and
    // badbit is set from the start, which is libc++'s state for a stream whose
    // rdbuf is null. A guest can import it.
    if (which == 4) {
        const uint32_t ivt = iostreamTable("__ZTVNSt3__113basic_istreamIcNS_11char_traitsIcEEEE",
                                           loader, objc);
        if (!ivt) return;
        memset(memory.host(addr), 0, 8 + 80);
        memory.write<uint32_t>(addr, ivt + 12);
        const uint32_t ios = addr + 8;
        memory.write<uint32_t>(ios, ivt + 32);
        memory.write<uint32_t>(ios + 4, kFmtSkipws | kFmtDec);
        memory.write<uint32_t>(ios + 8, 6);       // precision
        memory.write<uint32_t>(ios + 16, kBadBit);  // __rdstate_
        memory.write<uint32_t>(ios + 76, kEof);     // __fill_
        return;
    }
    const bool wide = which == 2;
    const uint32_t vt = iostreamTable(wide ? "__ZTVNSt3__113basic_ostreamIwNS_11char_traitsIwEEEE"
                                           : "__ZTVNSt3__113basic_ostreamIcNS_11char_traitsIcEEEE",
                                      loader, objc);
    const uint32_t sbvt = iostreamTable(wide ? "ios32 std::__1::__stdoutbuf<wchar_t> vtable"
                                             : "ios32 std::__1::__stdoutbuf<char> vtable",
                                        loader, objc);
    const uint32_t sb = vt && sbvt ? heap_.alloc(32) : 0;
    if (!sb) return;
    memset(memory.host(sb), 0, 32);
    memory.write<uint32_t>(sb, sbvt + 8);
    cxx_std_bufs_[sb] = which;
    memset(memory.host(addr), 0, 4 + 80);
    memory.write<uint32_t>(addr, vt + 12);
    const uint32_t ios = addr + 4;
    memory.write<uint32_t>(ios, vt + 32);
    memory.write<uint32_t>(ios + 4, kFmtSkipws | kFmtDec | (which == 1 ? 0x2000u : 0u));
    memory.write<uint32_t>(ios + 8, 6);             // precision
    memory.write<uint32_t>(ios + 24, sb);           // __rdbuf_
    memory.write<uint32_t>(ios + 76, kEof);         // __fill_, widened on first use
}

uint16_t LibcBridge::entrySection(const std::string& sym) {
    // A name the library answers has no case to enter at: see kEntryRust.
    if (ios32_import_kind(sym.c_str())) return kEntryRust;
    // The losing arm, kept because the claim this table makes -- that no case
    // before the one it names could have answered -- is only checkable by
    // running both. See the header.
    static const bool off = [] {
        const char* v = getenv("IOS32_SECTIONS");
        return v && strcmp(v, "0") == 0;
    }();
    if (off) return 0;
    size_t lo = 0, hi = sizeof kLibcEntry / sizeof kLibcEntry[0];
    while (lo < hi) {
        const size_t mid = (lo + hi) / 2;
        const int c = sym.compare(kLibcEntry[mid].name);
        if (c == 0) return kLibcEntry[mid].sec;
        if (c < 0) hi = mid; else lo = mid + 1;
    }
    return 0;  // not one of the names the chain spells out: walk it all
}

const char* LibcBridge::xmlAllocatorHookLike(std::string_view sym) {
    static const struct {
        const char* symbol;
        const char* like;
    } kAllocatorHooks[] = {
        {"_xmlFree", "_free"},
        {"_xmlMalloc", "_malloc"},
        {"_xmlMallocAtomic", "_malloc"},
        {"_xmlRealloc", "_realloc"},
        {"_xmlMemStrdup", "_strdup"},
    };
    for (const auto& h : kAllocatorHooks)
        if (sym == h.symbol) return h.like;
    return nullptr;
}

// Writes nought over a secret the bridge is done with, through a volatile
// pointer so that the writes are not dropped as stores nothing reads.
static void wipeSecret(void* p, size_t n) {
    volatile uint8_t* b = static_cast<volatile uint8_t*>(p);
    for (size_t i = 0; i < n; ++i) b[i] = 0;
}

const void* LibcBridge::dhGroupToken() {
    // Its address is all that is asked of it.
    static const char group = 0;
    return &group;
}

bool LibcBridge::answersByName(const std::string& sym) {
    if (ios32_import_kind(sym.c_str())) return true;
    const LibcEntry* end = kLibcEntry + sizeof kLibcEntry / sizeof kLibcEntry[0];
    const LibcEntry* it = std::lower_bound(
        kLibcEntry, end, sym,
        [](const LibcEntry& e, const std::string& s) { return s.compare(e.name) > 0; });
    return it != end && sym == it->name;
}

bool LibcBridge::answersLibxml2(const std::string& sym) {
    return xmlAllocatorHookLike(sym) || answersByName(sym);
}

// A raise that came from a framework rather than from the guest.
//
// Spelled as the guest's own _objc_exception_throw rather than as a second
// unwinder, because there is only one right answer to "which of these frames
// catches an NSException" and it is already written: the personality routine
// is the guest's, the type match is against the guest's own
// _OBJC_EHTYPE_$_NSException -- which is bound to a record whose class word is
// this side's handle for NSException, so a host exception matches it -- and
// the landing is the same longjmp. The object arrives in r0 the way the guest
// would have put it there.
//
// The register is written over, which costs nothing: every path out of here
// either lands the guest somewhere else entirely or ends the send.
bool LibcBridge::raiseHostObjCException(uint32_t obj, Interpreter& interpreter,
                                        ObjCBridge& objc, std::string* err) {
    if (!obj) return false;
    CpuState& cpu = interpreter.cpu();
    const uint32_t saved = cpu.r[0];
    cpu.r[0] = obj;
    host_raise_ = true;
    std::string why;
    const bool landed = call("_objc_exception_throw", interpreter, objc, &why,
                             kEntryLookUp);
    host_raise_ = false;
    if (landed) return true;
    cpu.r[0] = saved;
    if (err) *err = why;
    return false;
}

// Where one pthread key's value lives for the context asking about it.
//
// A pthread key is thread-local by definition and this side kept one value per
// key for the whole guest, which is not a small inaccuracy: every context saw
// every other context's value, and the last write won. What that costs is not
// a wrong answer but a *missing* one -- a thread on its way out sets its own
// keys to null, and the null lands on every other thread at once.
//
// One measurement of it: eighty milliseconds after a guest thread exited,
// Mono's main thread read one of its own thread-locals through
// mono_native_tls_get_value, got null, and dereferenced it. Its own SIGSEGV
// handler aborts on a fault that is not in managed code, and the abort happened
// inside RepaintDisplayLink -- so Unity's loop flag was left set and every
// frame after it said "PlayerLoop called recursively!" and drew nothing.
//
// The context's identity, which is what pthread_self already answers with, and
// zero for the main context. A callback that borrows the main context's
// identity therefore reads the main context's keys, which is the same thing it
// borrows everywhere else; one that ran on a context of its own gets that
// context's, and an unset key answers null exactly as the real one does.
static uint64_t threadLocalSlot(uint32_t key) {
    return (static_cast<uint64_t>(ObjCBridge::currentContextIdentity()) << 32) |
           key;
}

// IOS32_TSDWATCH's record of the last value each context wrote to each key.
static std::mutex& tsdWatchMutex() {
    static std::mutex m;
    return m;
}
static std::unordered_map<uint64_t, uint32_t>& tsdWatchLast() {
    static std::unordered_map<uint64_t, uint32_t> m;
    return m;
}

// Where a key's value lives for the running context, when it fits in the
// context's TSD array: the word TPIDRURO's reader finds at the key's slot, so
// that IL2CPP's inline thread-locals and its calls to pthread_getspecific
// agree. Zero -- the map above, then -- for key 0, which is the thread's own
// pthread_t on Darwin and no key pthread_key_create hands out, and for a key
// past the array.
// What a calloc clears: the block the device's allocator would have handed
// out for the request, which is what its tiny and small zones memset -- the
// rounded size, never just the bytes asked for. See GuestHeap::quantum.
static uint32_t clearedBytes(uint32_t total) {
    const uint32_t q = GuestHeap::quantum(total ? total : 1);
    return q ? q : total;
}

static uint32_t tsdSlot(const ObjCBridge& objc, uint32_t key) {
    const uint32_t base = objc.tsdBase();
    if (!base || !key || key >= ObjCBridge::kThreadTsdSlots) return 0;
    return base + key * 4;
}

bool LibcBridge::getSpecific(const ObjCBridge& objc, GuestMemory& memory, uint32_t key, uint32_t lr,
                             bool locked, uint32_t* value) {
    if (const uint32_t slot = tsdSlot(objc, key)) {
        const uint32_t v = memory.read<uint32_t>(slot);
        // Under IOS32_TSDWATCH, a read that does not answer what this
        // context last wrote: the slot was changed by something other
        // than pthread_setspecific.
        static const bool watch = getenv("IOS32_TSDWATCH") != nullptr;
        if (__builtin_expect(watch, 0)) {
            std::lock_guard<std::mutex> held(tsdWatchMutex());
            auto it = tsdWatchLast().find(threadLocalSlot(key));
            static int told = 0;
            if (it != tsdWatchLast().end() && it->second != v && told++ < 40) {
                NSLog(@"ios32: tsd get key %u in context %#x reads %#x at %#x, "
                      @"but %#x was written; from %#x",
                      key, ObjCBridge::currentContextIdentity(), v, slot, it->second, lr & ~1u);
            }
        }
        *value = v;
        return true;
    }
    // The map is the section's: the loop leaves a key that is in it to the
    // stop.
    if (!locked) return false;
    auto it = pthread_values_.find(threadLocalSlot(key));
    *value = it == pthread_values_.end() ? 0 : it->second;
    return true;
}

bool LibcBridge::setSpecific(const ObjCBridge& objc, GuestMemory& memory, uint32_t key, uint32_t value,
                             uint32_t lr, bool locked) {
    const uint32_t slot = tsdSlot(objc, key);
    if (!slot && !locked) return false;
    // IOS32_TSDWATCH=1: every write, with the context it lands in and the
    // guest code that made it. A thread-local that reads null on one
    // thread is usually somebody's teardown writing it on what this side
    // took to be the same thread.
    static const bool watch = getenv("IOS32_TSDWATCH") != nullptr;
    static std::atomic<int> said{0};
    if (__builtin_expect(watch, 0)) {
        if (said.fetch_add(1) < 600)
            NSLog(@"ios32: tsd set key %u = %#x in context %#x from %#x", key, value,
                  ObjCBridge::currentContextIdentity(), lr & ~1u);
        std::lock_guard<std::mutex> held(tsdWatchMutex());
        tsdWatchLast()[threadLocalSlot(key)] = value;
    }
    if (slot)
        memory.write<uint32_t>(slot, value);
    else
        pthread_values_[threadLocalSlot(key)] = value;
    return true;
}

uint32_t LibcBridge::errnoAddress(GuestMemory& memory, bool may_make) {
    // Read and written whole: the loop asks on its own thread, outside the
    // section the cell is made in.
    uint32_t cell = __atomic_load_n(&errno_cell_, __ATOMIC_ACQUIRE);
    if (cell || !may_make) return cell;
    cell = heap_.alloc(4);
    if (cell) memory.write<int32_t>(cell, 0);
    __atomic_store_n(&errno_cell_, cell, __ATOMIC_RELEASE);
    return cell;
}

bool LibcBridge::takeThreadLocalDestructor(const ObjCBridge& objc, uint32_t* fn,
                                           uint32_t* value) {
    GuestMemory* memory = heap_.memory();
    if (!memory) return false;
    for (const auto& [key, destructor] : pthread_destructors_) {
        uint32_t v = 0;
        if (const uint32_t slot = tsdSlot(objc, key)) {
            v = memory->read<uint32_t>(slot);
            if (!v) continue;
            memory->write<uint32_t>(slot, 0);
        } else {
            auto it = pthread_values_.find(threadLocalSlot(key));
            if (it == pthread_values_.end() || !it->second) continue;
            v = it->second;
            pthread_values_.erase(it);
        }
        *fn = destructor;
        *value = v;
        return true;
    }
    return false;
}

// struct stat with a 64-bit inode, which is the only shape iOS ever had: each
// timespec a pair of guest longs, and st_size and st_blocks eight bytes apiece
// with nothing skipped in front of them, because a 64-bit member is four-byte
// aligned here and not eight. That is the difference between st_size at sixty
// and st_size at sixty-four, and st_size is the field a stat is usually made
// for -- read four bytes late it comes back multiplied by two to the
// thirty-two, which truncates to zero and turns a file that is there into one
// whose contents are empty. `out` is kGuestStatSize bytes the caller checked.
static constexpr uint32_t kGuestStatSize = 108;

// A guest's release callback for bytes it lent a host object, made with
// (info, bytes) once the object is let go -- which is the host's moment, not
// a bridge call's, so the record goes with the call.
struct GuestBytesRelease {
    ObjCBridge* bridge;
    uint32_t fn;
    uint32_t info;
    uint32_t bytes;
    static void deliver(void* record) {
        auto* r = static_cast<GuestBytesRelease*>(record);
        std::string why;
        if (!r->bridge->callGuestPointer(r->fn, {r->info, r->bytes}, {}, nullptr, &why))
            NSLog(@"ios32: a release callback for the guest's bytes FAILED: %s", why.c_str());
        delete r;
    }
};
static void writeGuestStat(GuestMemory& memory, uint32_t out, const struct stat& found) {
    memset(memory.host(out), 0, kGuestStatSize);
    memory.write<int32_t>(out, found.st_dev);
    memory.write<uint16_t>(out + 4, found.st_mode);
    memory.write<uint16_t>(out + 6, static_cast<uint16_t>(found.st_nlink));
    memory.write<uint64_t>(out + 8, found.st_ino);
    // The owner in the guest's own terms. It is told it is mobile, 501, by
    // getuid and getgid -- see below -- and what it makes in its container
    // was mobile's on a phone; here it is the host user's, and a guest that
    // checks a file it made against geteuid() finds a stranger's. A Win32
    // layer's file mapping does exactly that after creating a named share,
    // closes it unwritten as not its own, and the next caller maps the empty
    // header as the share's size. chown takes 501 back the other way.
    memory.write<uint32_t>(out + 16, found.st_uid == ::getuid() ? 501u : found.st_uid);
    memory.write<uint32_t>(out + 20, found.st_gid == ::getgid() ? 501u : found.st_gid);
    memory.write<int32_t>(out + 24, found.st_rdev);
    const struct timespec* stamps[4] = {&found.st_atimespec, &found.st_mtimespec,
                                        &found.st_ctimespec, &found.st_birthtimespec};
    for (uint32_t i = 0; i < 4; ++i) {
        memory.write<int32_t>(out + 28 + i * 8, static_cast<int32_t>(stamps[i]->tv_sec));
        memory.write<int32_t>(out + 32 + i * 8, static_cast<int32_t>(stamps[i]->tv_nsec));
    }
    memory.write<int64_t>(out + 60, found.st_size);
    memory.write<int64_t>(out + 68, found.st_blocks);
    memory.write<int32_t>(out + 76, found.st_blksize);
    memory.write<uint32_t>(out + 80, found.st_flags);
    memory.write<uint32_t>(out + 84, found.st_gen);
}

// ---- JavaScriptCore's class trampolines' helpers; see the JS section of
// call(). A class record is live while its session is: the set below says
// which, so a callback JavaScriptCore makes after a session has gone -- a
// finaliser in a context the guest never released -- reaches nothing.
namespace {
std::mutex g_js_live_mutex;
std::unordered_set<const void*> g_js_live;
void* jsEntryPoint(const char* name) {
    static void* lib = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_LAZY);
    return lib ? dlsym(lib, name) : nullptr;
}
}  // namespace

void LibcBridge::jsKeepAlive(JsGuestClass* c, bool live) {
    std::lock_guard<std::mutex> g(g_js_live_mutex);
    if (live) g_js_live.insert(c);
    else g_js_live.erase(c);
}

void* LibcBridge::jsRawPrivate(const void* o) {
    static auto get = reinterpret_cast<decltype(&JSObjectGetPrivate)>(jsEntryPoint("JSObjectGetPrivate"));
    return o && get ? get(static_cast<JSObjectRef>(const_cast<void*>(o))) : nullptr;
}

LibcBridge::JsPrivate* LibcBridge::jsPrivateOf(const void* o) {
    auto* p = static_cast<JsPrivate*>(jsRawPrivate(o));
    if (!p) return nullptr;
    std::lock_guard<std::mutex> g(g_js_live_mutex);
    return g_js_live.count(p->cls) ? p : nullptr;
}

uint32_t LibcBridge::jsToken(JsGuestClass* c, const void* p) {
    return p ? c->objc->opaqueHandle(p) : 0;
}

const void* LibcBridge::jsValue(JsGuestClass* c, uint64_t token) {
    return c->objc->opaqueFor(static_cast<uint32_t>(token));
}

const LibcBridge::JsGuestClass::Value* LibcBridge::jsStaticValue(JsGuestClass* c, const void* name) {
    static auto eq = reinterpret_cast<decltype(&JSStringIsEqualToUTF8CString)>(jsEntryPoint("JSStringIsEqualToUTF8CString"));
    for (const auto& v : c->values)
        if (eq && eq(static_cast<JSStringRef>(const_cast<void*>(name)), v.name.c_str())) return &v;
    return nullptr;
}

const LibcBridge::JsGuestClass::Function* LibcBridge::jsStaticFunction(JsGuestClass* c, const void* name) {
    static auto eq = reinterpret_cast<decltype(&JSStringIsEqualToUTF8CString)>(jsEntryPoint("JSStringIsEqualToUTF8CString"));
    for (const auto& f : c->functions)
        if (eq && eq(static_cast<JSStringRef>(const_cast<void*>(name)), f.name.c_str())) return &f;
    return nullptr;
}

void LibcBridge::jsAddStaticNames(JsGuestClass* c, void* acc) {
    static auto add = reinterpret_cast<decltype(&JSPropertyNameAccumulatorAddName)>(jsEntryPoint("JSPropertyNameAccumulatorAddName"));
    static auto mk = reinterpret_cast<decltype(&JSStringCreateWithUTF8CString)>(jsEntryPoint("JSStringCreateWithUTF8CString"));
    static auto rel = reinterpret_cast<decltype(&JSStringRelease)>(jsEntryPoint("JSStringRelease"));
    if (!add || !mk || !rel) return;
    auto names = [&](const std::string& n) {
        JSStringRef s0 = mk(n.c_str());
        add(static_cast<JSPropertyNameAccumulatorRef>(acc), s0);
        rel(s0);
    };
    for (const auto& v : c->values) names(v.name);
    for (const auto& f : c->functions) names(f.name);
}

// A function object standing for one of a class's static functions; its
// calls come back through js_functions_ to the guest function it names.
const void* LibcBridge::jsFunctionObject(JsGuestClass* c, const void* ctx, const void* name, uint32_t guest_fn) {
    static auto make = reinterpret_cast<decltype(&JSObjectMakeFunctionWithCallback)>(jsEntryPoint("JSObjectMakeFunctionWithCallback"));
    if (!make) return nullptr;
    JSObjectRef f = make(static_cast<JSContextRef>(ctx), static_cast<JSStringRef>(const_cast<void*>(name)),
                         [](JSContextRef c0, JSObjectRef fn, JSObjectRef self_obj, size_t argc, const JSValueRef argv[],
                            JSValueRef* exc) -> JSValueRef {
                             std::pair<JsGuestClass*, uint32_t> target{nullptr, 0};
                             {
                                 std::lock_guard<std::mutex> g(g_js_live_mutex);
                                 for (const void* live : g_js_live) {
                                     auto* cls = static_cast<JsGuestClass*>(const_cast<void*>(live));
                                     auto it = cls->self->js_functions_.find(fn);
                                     if (it != cls->self->js_functions_.end()) target = it->second;
                                 }
                             }
                             return target.first ? static_cast<JSValueRef>(jsCallWithArgs(target.first, target.second, c0, fn, self_obj,
                                                                                         false, argc, (const void* const*)argv, exc))
                                                 : nullptr;
                         });
    if (f) c->self->js_functions_[f] = {c, guest_fn};
    return f;
}

// (ctx, function, this, argc, argv, &exception) for a call, (ctx,
// constructor, argc, argv, &exception) for a constructor: the arguments a
// guest array of tokens for the length of the call.
const void* LibcBridge::jsCallWithArgs(JsGuestClass* c, uint32_t fn, const void* ctx, const void* callee, const void* self,
                                       bool constructor, size_t argc, const void* const* argv, void* exception) {
    GuestHeap& heap = c->self->heap_;
    const uint32_t list = argc ? heap.alloc(static_cast<uint32_t>(4 * argc)) : 0;
    for (size_t i = 0; list && i < argc; ++i)
        heap.memory()->write<uint32_t>(list + 4 * static_cast<uint32_t>(i), jsToken(c, argv[i]));
    std::vector<uint32_t> args = {jsToken(c, ctx), jsToken(c, callee)};
    if (!constructor) args.push_back(jsToken(c, self));
    args.push_back(static_cast<uint32_t>(argc));
    args.push_back(list);
    const uint64_t r = jsEnter(c, fn, args, static_cast<void**>(exception), true);
    if (list) heap.free(list);
    return jsValue(c, r);
}

uint64_t LibcBridge::jsEnter(JsGuestClass* c, uint32_t fn, std::vector<uint32_t> args, void** exception, bool with_exc) {
    if (!c || !fn) return 0;
    GuestHeap& heap = c->self->heap_;
    const uint32_t cell = with_exc ? heap.alloc(4) : 0;
    if (cell) {
        heap.memory()->write<uint32_t>(cell, 0);
        args.push_back(cell);
    } else if (with_exc) {
        args.push_back(0);
    }
    uint64_t r = 0;
    std::string why;
    if (!c->objc->callGuestPointer(fn, args, {}, &r, &why))
        NSLog(@"ios32: a JavaScriptCore callback did not run: %s", why.c_str());
    if (cell) {
        if (exception) {
            if (const uint32_t e = heap.memory()->read<uint32_t>(cell))
                *exception = const_cast<void*>(c->objc->opaqueFor(e));
        }
        heap.free(cell);
    }
    return r;
}

// The SAX message callbacks, which are variadic and so cannot be lambdas: the
// message formatted here and handed to the guest behind a "%s".
static void xmlSaxWarning(void* c, const char* msg, ...) {
    va_list ap;
    va_start(ap, msg);
    char text[1024];
    vsnprintf(text, sizeof text, msg, ap);
    va_end(ap);
    LibcBridge::xmlPushSay(c, 21, text);
}
static void xmlSaxError(void* c, const char* msg, ...) {
    va_list ap;
    va_start(ap, msg);
    char text[1024];
    vsnprintf(text, sizeof text, msg, ap);
    va_end(ap);
    LibcBridge::xmlPushSay(c, 22, text);
}
static void xmlSaxFatalError(void* c, const char* msg, ...) {
    va_list ap;
    va_start(ap, msg);
    char text[1024];
    vsnprintf(text, sizeof text, msg, ap);
    va_end(ap);
    LibcBridge::xmlPushSay(c, 23, text);
}

void LibcBridge::xmlPushSay(void* rec, int slot, const char* text) {
    auto* p = static_cast<XmlPush*>(rec);
    if (!p || !p->sax[slot]) return;
    const size_t n = strlen(text) + 1;
    const uint32_t fmt = p->self->heap_.alloc(3), at = p->self->heap_.alloc(static_cast<uint32_t>(n));
    if (fmt && at) {
        memcpy(p->self->heap_.memory()->host(fmt), "%s", 3);
        memcpy(p->self->heap_.memory()->host(at), text, n);
        std::string why;
        if (!p->objc->callGuestPointer(p->sax[slot], {p->user, fmt, at}, {}, nullptr, &why))
            NSLog(@"ios32: a SAX message callback did not run: %s", why.c_str());
    }
    if (fmt) p->self->heap_.free(fmt);
    if (at) p->self->heap_.free(at);
}

// A 4x4 inverse by cofactors, in GLKit's column-major order; false, and the
// identity, for a matrix with no inverse -- which is what GLKit answers.
static bool glkInvert4(const float m[16], float r[16]) {
    double inv[16];
    inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
    inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
    inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
    inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
    inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
    inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
    inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
    inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
    inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
    inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
    inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
    inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
    inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
    inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
    inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
    inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
    const double det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
    const bool invertible = det != 0.0 && std::isfinite(det);
    for (int i = 0; i < 16; ++i)
        r[i] = invertible ? static_cast<float>(inv[i] / det) : (i % 5 == 0 ? 1.0f : 0.0f);
    return invertible;
}

// Which of the two file-stream layouts the guest's code was compiled against:
// 1 for gcc's (basic_ios at 524 in an ifstream or ofstream, 528 in an
// fstream), 0 for clang's (528 and 536). See kFileStreamIos for where each
// number was measured. Asked once per session; IOS32_STREAM_LAYOUT=gcc or
// clang overrides the guess, for a guest whose Info.plist names the wrong
// compiler and for the probes that have no guest at all.
void LibcBridge::watchStream(const std::string& path, const char* mode, bool opened) {
    const char* w = getenv("IOS32_STREAMWATCH");
    if (!w || !*w || path.find(w) == std::string::npos) return;
    stream_watch_left_ = 200;
    struct stat st {};
    NSLog(@"ios32: stream watch: %s opened %s (%s), %lld bytes there", path.c_str(), mode,
          opened ? "ok" : "FAILED", ::stat(path.c_str(), &st) == 0 ? static_cast<long long>(st.st_size) : -1LL);
}

int LibcBridge::fileStreamLayout(ObjCBridge& objc) {
    if (stream_layout_ >= 0) return stream_layout_;
    if (const char* forced = getenv("IOS32_STREAM_LAYOUT")) {
        stream_layout_ = strcmp(forced, "gcc") == 0 ? 1 : 0;
    } else {
        stream_layout_ = objc.guestBuiltBeforeClang() ? 1 : 0;
    }
    NSLog(@"ios32: the guest's file streams are laid out as %s builds them",
          stream_layout_ ? "gcc 4.2" : "clang");
    return stream_layout_;
}

// The classic locale's _Impl for an arm that is not among the locale's own.
// Those make it where they need it; the file streams are constructed in a
// case of their own, in front of them, and ask here. locale::classic() is
// what makes it, so that is what is called, once a session, and the registers
// it answers in are put back for the arm that asked.
uint32_t LibcBridge::classicLocaleImpl(Interpreter& interpreter, ObjCBridge& objc,
                                       std::string* err) {
    if (gnu_classic_impl_) return gnu_classic_impl_;
    CpuState& cpu = interpreter.cpu();
    const uint32_t kept[4] = {cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]};
    call("__ZNSt6locale7classicEv", interpreter, objc, err);
    for (int i = 0; i < 4; ++i) cpu.r[i] = kept[i];
    return gnu_classic_impl_;
}

// The locale of a basic_ios this side has constructed, or finished for a
// guest that began it: the word basic_ios::init's _M_init sets to the global
// locale, which is the classic one here, and the ctype<char> init caches out
// of it. The object is the guest's own stack or heap and nothing clears it,
// so a word no arm writes is whatever was there before, and this one is a
// pointer whose target is counted in -- see gnuLocaleRef for what counting in
// a stale one did.
//
// `room` is how much of the basic_ios at `ios` is certainly the guest's
// object, and nothing is written at or beyond it. For a basic_ios the guest
// handed over, or one whose stream this side sized, that is all of it. For a
// file stream it is not: where its basic_ios sits is the session's guess at
// the compiler (see fileStreamLayout), the guess is four or eight bytes late
// for a guest whose filebuf is four-aligned, and the words behind such a
// stream are the guest's next variable. The first form of this function wrote
// all of basic_ios::init's fields, through the two null facets at +128 and
// +132: under the late guess those were the two words after a 664-byte
// fstream, and the first of them was the pointer of the std::string a file
// reader keeps its path in, which its destructor then disposed as a _Rep at
// -12. So the caller says how far the smallest stream of its kind reaches,
// and the locale, which ends at +112, is inside every one of them.
//
// The rest of what init leaves -- the null num_put and num_get, the fill, and
// ios_base's callback and iword/pword words -- stays as each arm had it:
// nothing on this side reads them, and no guest has been seen to.
//
// The word the locale replaces is not given up. It is the classic one or zero
// after any constructor of this side's, and after none it is not a locale at
// all. IOS32_IOS_LOCALE=0 leaves both words as the arms left them before.
void LibcBridge::seatIosLocale(Interpreter& interpreter, ObjCBridge& objc, std::string* err,
                               uint32_t ios, uint32_t room) {
    static const bool seated = [] {
        const char* v = getenv("IOS32_IOS_LOCALE");
        return !(v && v[0] == '0');
    }();
    if (!seated || !ios || room < kIosLocale + 4) return;
    GuestMemory& memory = *heap_.memory();
    room = std::min(room, kIosSize);
    if (memory.regionEnd(ios) < static_cast<uint64_t>(ios) + room || !memory.isWritable(ios) ||
        !memory.isWritable(ios + room - 1))
        return;
    const uint32_t classic = classicLocaleImpl(interpreter, objc, err);
    if (!classic) return;
    memory.write<uint32_t>(ios + kIosLocale, classic);
    if (room >= kIosCtype + 4) {
        memory.write<uint32_t>(ios + kIosCtype,
                            iostreamTable("ios32 std::ctype<char>", interpreter.loaderRef(), objc));
    }
}
