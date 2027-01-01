// Part of core/src/bridge/libc_bridge.mm: the SjLj personality routine, the printf and scanf families against guest memory, and the list and tree nodes libstdc++ leaves out of line.
// __objc_personality_v0 and __gxx_personality_sj0, for a guest that imports
// one rather than carrying its own.
//
// The driver above already does everything a real unwinder does -- walks the
// registered frame list, runs both phases, installs the context -- and calls
// this once per frame to ask the only question it cannot answer itself: does
// *this* frame catch, and where does it land. libgcc supplied that loop on the
// device and libstdc++ or libobjc supplied this; a guest that needs the loop
// can bring its own copy of both, which is why the loop existed before this
// did.
//
// A guest that imports the pair and defines neither needs them answered here:
// without them every exception it throws for itself reaches a landing pad
// nobody finds, and the screen that raised it waits for a reply that is never
// coming.
//
// The table is the one the ARM SjLj model writes: the call site is an index
// rather than an address range, so there is no sorting and no searching, only
// counting. Reading it is bounded by the section it lives in, because a
// truncated table is the guest being wrong and walking off it is this side
// being wrong.
// Which of the nested call slices an address is on, or 0 for anywhere else.
// Every re-entry into the guest gets a slice of its own -- see kCallStackBase
// -- so this is what says whether two frames belong to the same run.
//
// Indifferent to which end the slices are counted from, and so not routed
// through callSlotTopLive: either expression cuts the region into the same
// one-megabyte bands and every caller compares two of these for equality. What
// changes under IOS32_SLICESUP is which band is called 1, which nothing reads.
uint32_t stackOf(uint32_t addr) {
    // main()'s own frames, which are no slice's: the main stack above the
    // outermost slice's top. That top is the main stack's bottom until
    // UIApplicationMain and the frame under it from then on -- see
    // setMainFrameFloor -- and either way a host frame stands between the two,
    // so they are not one run.
    const uint32_t floor = mainFrameFloor();
    if (addr >= (floor ? floor : kCallStackTop) && addr < kGuestStackTop) return 0;
    // The outermost slice, which then reaches up into the main stack's range.
    if (addr >= kCallStackTop - kCallStackSlice && addr < kGuestStackTop) return 1;
    if (addr >= kCallStackBase && addr < kCallStackBase + kCallStackSize)
        return (callSlotTop(0) - 1 - addr) / kCallStackSlice + 1;
    return 0;
}

// A type_info's name, for a diagnostic. Still mangled: what the guest keeps in
// the second word is the mangling and nothing here has to undo it to say which
// two types a refusal was about. Bounded by hand because the pointer is the
// guest's and a type_info that is not one would otherwise be read to the end
// of the window.
std::string rttiName(const GuestMemory& memory, uint32_t t) {
    if (!t || memory.regionEnd(t) < static_cast<uint64_t>(t) + 8) return "?";
    uint32_t p = memory.read<uint32_t>(t + 4);
    std::string out;
    for (int i = 0; i < 96 && p && memory.regionEnd(p) > p; ++i, ++p) {
        const char c = static_cast<char>(memory.read<uint8_t>(p));
        if (!c) break;
        out.push_back(c);
    }
    return out.empty() ? "?" : out;
}

}  // namespace

// Out of the anonymous namespace, because deciding whether a C++ catch takes
// the exception in flight is a walk of the RTTI graph and that graph is read
// by members of this class. Everything above is still in scope.
uint32_t LibcBridge::sjljPersonality(GuestMemory& memory, ObjCBridge& objc,
                                     uint32_t action, uint32_t exc, uint32_t fc,
                                     std::string* err) {
    // The call site the frame is parked on. What the guest stores there is a
    // **one-based** row of the table below: the compiler numbers the regions
    // from one and keeps -1 for "in no region at all", so the first call
    // inside a @try stores 1 and the table's first row describes it.
    //
    // Read as zero-based -- one row too far -- this walks past a handler that
    // is the table's first row. A @try of two calls with one @catch stores 1
    // and 2; row 1 is the catch and row 2 a cleanup with no action at all,
    // which is what the search answers "nobody wants it" from -- so a throw
    // from the second call kills the app rather than reaching the failure path
    // it was written with. Measured rather than remembered: one method that
    // stores 1 through 13 has a table of exactly thirteen rows, and the rethrow
    // it stores 4 for has to land on row 3, which is a cleanup, and not on row
    // 4, which is a @catch (...) that would catch the frame's own rethrow
    // forever.
    const int32_t site =
        static_cast<int32_t>(memory.read<uint32_t>(fc + kSjLjCallSite));
    // -1 is "in no region"; 0 is the must-not-throw region, which nothing in
    // the census emits and which has no row to read either way.
    if (site <= 0) return kUrcContinueUnwind;
    const uint32_t ip = static_cast<uint32_t>(site);
    const uint32_t lsda = memory.read<uint32_t>(fc + kSjLjLsda);
    if (!lsda) return kUrcContinueUnwind;
    const uint64_t region_end = memory.regionEnd(lsda);
    if (region_end <= lsda) {
        if (err) {
            char buf[112];
            snprintf(buf, sizeof buf,
                     "guest frame %#x names its exception table at %#x, which "
                     "is not mapped", fc, lsda);
            *err = buf;
        }
        return kUrcFatalPhase1Error;
    }
    LebReader r{&memory, lsda, static_cast<uint32_t>(region_end), false};

    const uint8_t lp_enc = r.byte();
    if (lp_enc != kDwEhPeOmit) {
        // Every table these compilers emit omits it, and the landing pads are
        // indices rather than addresses in this model, so a base would have
        // nothing to be a base of.
        if (err) *err = "guest exception table gives a landing-pad base, which "
                        "the SjLj model has no use for";
        return kUrcFatalPhase1Error;
    }
    const uint8_t tt_enc = r.byte();
    uint32_t tt_base = 0;
    if (tt_enc != kDwEhPeOmit) {
        const uint32_t off = r.uleb();
        tt_base = r.at + off;
    }
    r.byte();  // the call-site encoding, which this model does not vary
    const uint32_t cs_len = r.uleb();
    const uint32_t cs_end = r.at + cs_len;
    const uint32_t action_table = cs_end;

    // Count to the call site. The table is in index order and every entry is
    // two variable-length numbers, so there is nothing to do but read them.
    uint32_t landing_pad = 0, cs_action = 0;
    for (uint32_t i = 0; i < ip; ++i) {
        if (r.at >= cs_end) { r.bad = true; break; }
        landing_pad = r.uleb();
        cs_action = r.uleb();
    }
    if (r.bad) {
        if (err) {
            char buf[128];
            snprintf(buf, sizeof buf,
                     "guest exception table at %#x ends before call site %u",
                     lsda, ip);
            *err = buf;
        }
        return kUrcFatalPhase1Error;
    }
    // libgcc adds one and the driver takes it off again when it stores the
    // call site back; kept in the same shape so the two agree.
    ++landing_pad;

    // No action means a frame that registered only so that something further
    // out could be reached through it.
    if (!cs_action) {
        if (action & kUaSearchPhase) return kUrcContinueUnwind;
        // A cleanup with no action record still has to run: it is where the
        // frame's own destructors and @finally live.
        memory.write<uint32_t>(fc + kSjLjData, exc);
        memory.write<uint32_t>(fc + kSjLjData + 4, 0);
        memory.write<uint32_t>(fc + kSjLjCallSite, landing_pad - 1);
        return kUrcInstallContext;
    }

    // Which runtime raised this, and therefore what is behind the pointer. The
    // two allocations have nothing in common past the twenty bytes every
    // unwinder agrees on: a C++ exception keeps a std::type_info and the
    // handler count at exc-44 and the object after the header, and an
    // Objective-C one keeps the guest's object at exc+20. Both are made by the
    // raise driver below, so the class word is a tag this side wrote itself
    // and can rely on -- and reading the wrong one of the two is not a wrong
    // answer that shows up, it is a std::runtime_error asked whether it is a
    // kind of NSException.
    const bool cxx = memory.read<uint32_t>(exc + kUnwindExcClass) == kCxxExcClassLo &&
                     memory.read<uint32_t>(exc + kUnwindExcClass + 4) == kCxxExcClassHi;
    // The header is behind the pointer, so a raise that came from the guest --
    // _Unwind_SjLj_Resume takes whatever it is given -- could name an address
    // with nothing forty-four bytes in front of it. Reading it is a host fault
    // and not a guest one, so the span is asked for before it is touched.
    if (cxx && (exc < kCxaHeaderSize ||
                memory.regionEnd(exc - kCxaHeaderSize) < exc)) {
        if (err) {
            char buf[112];
            snprintf(buf, sizeof buf,
                     "guest unwound a C++ exception at %#x with no header in "
                     "front of it", exc);
            *err = buf;
        }
        return kUrcFatalPhase1Error;
    }
    const uint32_t thrown_type =
        cxx ? memory.read<uint32_t>(exc - kCxaHeaderSize + kCxaExceptionType) : 0;
    const uint32_t thrown_object = cxx ? thrownObject(memory, exc) : exc + kUnwindExcSize;
    if (cxx) lookUpRtti(objc);
    const uint32_t thrown_handle =
        cxx ? 0 : memory.read<uint32_t>(exc + kObjcExcObject);
    id thrown = (id)objc.objectFor(thrown_handle);
    bool cleanup = false;
    int32_t caught_filter = 0;
    // Where the handler's own reference points, which for a catch by base
    // class is not the start of the object. __cxa_begin_catch answers with it.
    uint32_t caught_at = thrown_object;
    // The type_info a type-table index names: the same table, read the same
    // way, whether a catch clause names the index or an exception
    // specification lists it. False is a table this side cannot read, with
    // the reason in *err.
    auto typeAt = [&](uint32_t index, uint32_t* type_word_out) -> bool {
        // The type this catch names, or nothing at all -- a zero entry is
        // `@catch (...)`, and DWARF says a stored zero is a null pointer
        // rather than an address relative to anything.
        *type_word_out = 0;
        uint32_t type_word = 0;
        const uint32_t slot = tt_base - index * 4;
        if (tt_base && memory.regionEnd(slot) >= static_cast<uint64_t>(slot) + 4) {
            const int32_t stored =
                static_cast<int32_t>(memory.read<uint32_t>(slot));
            if (stored) {
                // The table says what its entries are relative to, and
                // it is not always the slot: a program built without
                // PIC stores the type_info's address outright (encoding
                // 0), and adding the slot to that names nothing at all.
                const uint8_t fmt = tt_enc & kDwEhPeFormatMask;
                const uint8_t appl = tt_enc & kDwEhPeApplMask;
                if ((fmt != kDwEhPeAbsptr && fmt != kDwEhPeUdata4 &&
                     fmt != kDwEhPeSdata4) ||
                    (appl != 0 && appl != kDwEhPePcrel)) {
                    if (err) {
                        char buf[112];
                        snprintf(buf, sizeof buf,
                                 "guest exception table at %#x encodes its "
                                 "catch types as %#x, which nothing here "
                                 "reads", lsda, tt_enc);
                        *err = buf;
                    }
                    return false;
                }
                uint32_t at = appl == kDwEhPePcrel
                                  ? slot + static_cast<uint32_t>(stored)
                                  : static_cast<uint32_t>(stored);
                if (tt_enc & kDwEhPeIndirect) {
                    if (memory.regionEnd(at) < static_cast<uint64_t>(at) + 4) {
                        if (err) *err = "guest catch type points outside "
                                        "the image";
                        return false;
                    }
                    at = memory.read<uint32_t>(at);
                }
                type_word = at;
            }
        }
        *type_word_out = type_word;
        return true;
    };
    r.at = action_table + cs_action - 1;
    for (;;) {
        const int32_t filter = r.sleb();
        const uint32_t next_at = r.at;
        const int32_t disp = r.sleb();
        if (r.bad) {
            if (err) *err = "guest exception table runs off its action list";
            return kUrcFatalPhase1Error;
        }
        if (filter == 0) {
            cleanup = true;
        } else if (filter > 0) {
            uint32_t type_word = 0;
            if (!typeAt(static_cast<uint32_t>(filter), &type_word))
                return kUrcFatalPhase1Error;
            bool matches = false;
            if (!type_word) {
                matches = true;  // catch (...), @catch (...)
                caught_at = thrown_object;
            } else if (cxx) {
                // A C++ catch, decided against the guest's own RTTI graph
                // rather than by asking the guest's runtime -- there is no
                // guest runtime here, which is the reason __cxa_throw needed
                // writing at all.
                uint32_t at = thrown_object;
                const int verdict =
                    cxxCatchAt(memory, thrown_type, type_word, thrown_object, &at);
                if (verdict < 0) {
                    if (err) {
                        char buf[144];
                        snprintf(buf, sizeof buf,
                                 "guest threw a %s and frame %#x catches a %s, "
                                 "and this side cannot tell whether that is a "
                                 "catch",
                                 rttiName(memory, thrown_type).c_str(), fc,
                                 rttiName(memory, type_word).c_str());
                        *err = buf;
                    }
                    return kUrcFatalPhase1Error;
                }
                matches = verdict == 1;
                if (matches) caught_at = at;
            } else if (id cls = (id)objc.catchClassFor(type_word)) {
                // Not the class: what a modern Objective-C `@catch (Foo *)`
                // names is Foo's `_OBJC_EHTYPE_$_` record, and the class is
                // a word inside it. catchClassFor is what knows the shapes;
                // here the question is the ordinary one.
                //
                // The record a guest names this way may be one its own image
                // defines.
                //
                // A thrown object this side cannot name is libobjc's nil: no
                // class catches it, and the walk goes on to the frames above.
                // It used to be told as this catch's class being unknown,
                // which sent the question to the record rather than to the
                // throw.
                matches = thrown && [thrown isKindOfClass:(Class)cls] != NO;
                if (!thrown) {
                    static std::atomic<int> told{0};
                    if (told.fetch_add(1) < 5) {
                        NSLog(@"ios32: guest threw %#x, which names no object, past a "
                              @"@catch of %s in frame %#x; no class catches it",
                              thrown_handle, class_getName((Class)cls), fc);
                    }
                }
            } else {
                if (err) {
                    char buf[128];
                    snprintf(buf, sizeof buf,
                             "guest catch names %#x, which this side cannot "
                             "resolve to a class", type_word);
                    *err = buf;
                }
                return kUrcFatalPhase1Error;
            }
            if (matches) { caught_filter = filter; break; }
        } else {
            // An exception specification -- `void f() throw(A, B)`, whose
            // action record lists the types that may leave rather than the
            // ones a handler takes. The filter is minus one more than the
            // list's distance past the type table's base, and the list is
            // type-table indices, each an unsigned LEB128, ended by a zero.
            //
            // libstdc++'s rule (check_exception_spec): the specification is
            // satisfied when the thrown type would be caught by any type on
            // the list, by the rules a catch clause is decided by. Satisfied,
            // the frame is not a handler and the walk goes on to the next
            // action, as past a catch that does not apply -- which is every
            // call of a C library's `at(key) throw(std::out_of_range)` whose
            // caller catches the out_of_range. An exception the C++ runtime
            // did not make has no type to look up and satisfies any list that
            // is not empty; a forced unwind satisfies them all.
            //
            // Not satisfied -- `throw()` included -- the frame *is* the
            // handler on a device: its landing pad calls
            // __cxa_call_unexpected, which calls std::unexpected and, unless
            // the program installed a handler that throws something the list
            // allows, std::terminate. That is the end of the process there
            // and it stays a refusal here, said as what it is.
            //
            // Which frame and which filter, because a guest can reach this
            // line without having brought a specification at all: a raise
            // that walked into another thread's frames while the chain was
            // shared decoded whatever was there. A recurrence has to be told
            // apart from that, and the way to tell is whether the frame is on
            // the raising thread's own stack.
            bool satisfied = (action & kUaForceUnwind) != 0;
            bool listed = false;
            if (!satisfied && !tt_base) {
                if (err) *err = "guest exception table names an exception "
                                "specification and has no type table";
                return kUrcFatalPhase1Error;
            }
            LebReader spec{&memory, tt_base + static_cast<uint32_t>(-filter - 1),
                           static_cast<uint32_t>(region_end), false};
            while (!satisfied) {
                const uint32_t index = spec.uleb();
                if (spec.bad) {
                    if (err) *err = "guest exception table runs off its "
                                    "exception specification";
                    return kUrcFatalPhase1Error;
                }
                if (!index) break;
                listed = true;
                if (!cxx) { satisfied = true; break; }
                uint32_t type_word = 0;
                if (!typeAt(index, &type_word)) return kUrcFatalPhase1Error;
                if (!type_word) continue;
                uint32_t at = thrown_object;
                const int verdict =
                    cxxCatchAt(memory, thrown_type, type_word, thrown_object, &at);
                if (verdict < 0) {
                    if (err) {
                        char buf[176];
                        snprintf(buf, sizeof buf,
                                 "guest threw a %s and frame %#x's exception "
                                 "specification lists a %s, and this side "
                                 "cannot tell whether that allows it",
                                 rttiName(memory, thrown_type).c_str(), fc,
                                 rttiName(memory, type_word).c_str());
                        *err = buf;
                    }
                    return kUrcFatalPhase1Error;
                }
                if (verdict == 1) satisfied = true;
            }
            if (!satisfied) {
                if (err) {
                    char buf[256];
                    snprintf(buf, sizeof buf,
                             "guest threw %s%s through frame %#x (slice %u), "
                             "whose exception specification (table %#x, filter "
                             "%d) %s; a device calls std::unexpected there, "
                             "which ends the program",
                             cxx ? "a " : "an Objective-C object",
                             cxx ? rttiName(memory, thrown_type).c_str() : "", fc,
                             stackOf(fc), lsda, filter,
                             listed ? "does not list it" : "is throw()");
                    *err = buf;
                }
                return kUrcFatalPhase1Error;
            }
        }
        if (!disp) break;
        r.at = next_at + static_cast<uint32_t>(disp);
    }

    if (caught_filter) {
        // The one thing the search leaves behind. __cxa_begin_catch answers
        // with this word and the handler binds its variable to what it gets,
        // so it has to be the address the *catch* names and not the address of
        // the object: a catch by base class is a base subobject somewhere
        // inside it, and a catch of a pointer is the pointer's value rather
        // than where the value is kept. cxxCatchAt is what worked it out; this
        // is only where it is put, which is where __cxa_get_exception_ptr
        // reads it from too.
        if (cxx) {
            memory.write<uint32_t>(exc - kCxaHeaderSize + kCxaAdjustedPtr, caught_at);
        }
        if (action & kUaSearchPhase) return kUrcHandlerFound;
        memory.write<uint32_t>(fc + kSjLjData, exc);
        memory.write<uint32_t>(fc + kSjLjData + 4,
                            static_cast<uint32_t>(caught_filter));
        memory.write<uint32_t>(fc + kSjLjCallSite, landing_pad - 1);
        return kUrcInstallContext;
    }
    if (cleanup && !(action & kUaSearchPhase)) {
        memory.write<uint32_t>(fc + kSjLjData, exc);
        memory.write<uint32_t>(fc + kSjLjData + 4, 0);
        memory.write<uint32_t>(fc + kSjLjCallSite, landing_pad - 1);
        return kUrcInstallContext;
    }
    return kUrcContinueUnwind;
}

namespace {

void ret32(CpuState& cpu, uint32_t v) { cpu.r[0] = v; }
void ret64(CpuState& cpu, uint64_t v) {
    cpu.r[0] = static_cast<uint32_t>(v);
    cpu.r[1] = static_cast<uint32_t>(v >> 32);
}
void retf(CpuState& cpu, float f) { memcpy(&cpu.r[0], &f, 4); }
void retd(CpuState& cpu, double d) {
    uint64_t bits;
    memcpy(&bits, &d, 8);
    ret64(cpu, bits);
}

// A guest string, bounded before it is read: bridge code runs with the guest
// fault handler disarmed, so a pointer the guest worked out itself has to be
// stopped at the end of whatever region it lands in rather than followed until
// a zero byte turns up.
std::string guestText(GuestMemory& memory, uint32_t g, size_t cap = 4096) {
    if (!g) return {};
    uint32_t end = memory.regionEnd(g);
    if (end <= g) return {};
    const char* p = reinterpret_cast<const char*>(memory.host(g));
    size_t room = std::min<size_t>(cap, end - g);
    return std::string(p, strnlen(p, room));
}

// One entry point of the host's SQLite, or null if it has none by that name.
//
// Opened rather than linked. Neither build file names libsqlite3 and adding it
// to both would make every app pay for a library that few of them open a
// database with; asking dyld for it the first time a guest calls sqlite3_open
// costs one lookup and nothing at all to an app that never does. A missing
// library is then indistinguishable from a call that failed, which is the
// answer SQLite itself gives for a database it cannot provide.
void* sqliteEntry(const char* name) {
    static void* lib = [] {
        void* h = dlopen("libsqlite3.dylib", RTLD_LAZY);
        if (!h) h = dlopen("/usr/lib/libsqlite3.dylib", RTLD_LAZY);
        if (!h) NSLog(@"ios32: the host has no SQLite: %s", dlerror());
        return h;
    }();
    return lib ? dlsym(lib, name) : nullptr;
}

// And one of libiconv's, opened the same way and for the same reason: the
// character-set tables are a library few of these apps convert anything
// with, and naming it in both build files would make every other app carry
// it. A host with no libiconv is then a host where iconv_open fails, which is
// what a system without the encoding the caller asked for answers anyway.
void* iconvEntry(const char* name) {
    static void* lib = [] {
        void* h = dlopen("libiconv.dylib", RTLD_LAZY);
        if (!h) h = dlopen("/usr/lib/libiconv.dylib", RTLD_LAZY);
        if (!h) NSLog(@"ios32: the host has no libiconv: %s", dlerror());
        return h;
    }();
    return lib ? dlsym(lib, name) : nullptr;
}

// And one of ICU's, opened for the third time for the third version of the
// same reason: it is a library few apps match anything with, and
// naming it in both build files would make every other app carry it. Asked for
// by the plain, unversioned name, which is what the guest's own import table
// says and what libicucore exports -- it publishes each entry point once, with
// no version glued on, which is why the guest could be linked against it in
// 2011 and this can reach the same names now.
void* icuEntry(const char* name) {
    static void* lib = [] {
        void* h = dlopen("libicucore.dylib", RTLD_LAZY);
        if (!h) h = dlopen("/usr/lib/libicucore.A.dylib", RTLD_LAZY);
        if (!h) NSLog(@"ios32: the host has no ICU: %s", dlerror());
        return h;
    }();
    return lib ? dlsym(lib, name) : nullptr;
}

// ICU's normalisation to NFC, answered with what the SDK publishes.
//
// unorm2.h is not one of the SDK's headers, and a guest that imports
// unorm2_getNFCInstance, unorm2_normalize, unorm2_hasBoundaryBefore or
// unorm2_spanQuickCheckYes is answered here, by three things that are: the
// normalisation by CFStringTransform with the transform "Any-NFC", which is
// ICU's NFC normaliser reached through Core Foundation's public call; and the
// two questions of a character by the properties uchar.h publishes --
// u_getCombiningClass, u_getIntPropertyValue and u_hasBinaryProperty, called
// as the guest's own u_charType is, through icuEntry. The instance is a token
// of this side's. m32run --nfc holds each to ICU's own unorm2: every code
// point alone, and strings made of the characters normalisation acts on.
namespace icunfc {

constexpr int32_t kQuickCheck = 0x100E;  // UCHAR_NFC_QUICK_CHECK
constexpr int32_t kLeadCombiningClass = 0x1010;  // UCHAR_LEAD_CANONICAL_COMBINING_CLASS
constexpr int32_t kInert = 39;  // UCHAR_NFC_INERT
constexpr int32_t kNo = 0, kYes = 1, kMaybe = 2;  // UNormalizationCheckResult

struct Properties {
    uint8_t (*combining)(int32_t) = nullptr;
    int32_t (*value)(int32_t, int32_t) = nullptr;
    int8_t (*binary)(int32_t, int32_t) = nullptr;
};

// The three, or null where the host has no ICU.
const Properties* properties() {
    static const Properties found = [] {
        Properties p;
        p.combining = (uint8_t (*)(int32_t))icuEntry("u_getCombiningClass");
        p.value = (int32_t (*)(int32_t, int32_t))icuEntry("u_getIntPropertyValue");
        p.binary = (int8_t (*)(int32_t, int32_t))icuEntry("u_hasBinaryProperty");
        return p;
    }();
    return found.combining && found.value && found.binary ? &found : nullptr;
}

// What the guest is handed for the NFC instance. Its address is all that is
// asked of it.
const void* instance() {
    static const char nfc = 0;
    return &nfc;
}

// The NFC form of the n units at s, ill-formed UTF-16 passed through as ICU
// passes it; false if Core Foundation would not make it.
bool normalize(const IcuChar* s, int32_t n, std::vector<IcuChar>* out) {
    out->clear();
    CFMutableStringRef m = CFStringCreateMutable(kCFAllocatorDefault, 0);
    if (!m) return false;
    CFStringAppendCharacters(m, s, n);
    const bool made = n == 0 || CFStringTransform(m, nullptr, CFSTR("Any-NFC"), false);
    if (made) {
        out->resize(static_cast<size_t>(CFStringGetLength(m)));
        CFStringGetCharacters(m, CFRangeMake(0, CFStringGetLength(m)), out->data());
    }
    CFRelease(m);
    return made;
}

// ICU's Normalizer2Impl::hasCompBoundaryBefore, from the properties: a
// character that passes the quick check with no combining class, or one
// that fails it -- it has a decomposition -- whose decomposition begins with
// a character of no combining class. One that may combine with what comes
// before has none. This answers as ICU does for every code point, and for
// the numbers either side of them.
bool boundaryBefore(const Properties& p, int32_t c) {
    const int32_t quick = p.value(c, kQuickCheck);
    if (quick == kYes) return p.combining(c) == 0;
    if (quick == kNo) return p.value(c, kLeadCombiningClass) == 0;
    return false;
}

// The code point at s[i] onwards, and i moved past it; a lone surrogate is
// a code point of its own.
int32_t nextPoint(const IcuChar* s, int32_t& i, int32_t n) {
    int32_t c = s[i++];
    if ((c & 0xFC00) == 0xD800 && i < n && (s[i] & 0xFC00) == 0xDC00)
        c = 0x10000 + ((c - 0xD800) << 10) + (s[i++] - 0xDC00);
    return c;
}

// The code point that ends at s[i], not reading before `start`, and i moved
// back over it.
int32_t previousPoint(const IcuChar* s, int32_t start, int32_t& i) {
    int32_t c = s[--i];
    if ((c & 0xFC00) == 0xDC00 && i > start && (s[i - 1] & 0xFC00) == 0xD800) {
        --i;
        c = 0x10000 + ((s[i] - 0xD800) << 10) + (c - 0xDC00);
    }
    return c;
}

// ICU's Normalizer2Impl::composeQuickCheck as spanQuickCheckYes calls it
// (not contiguous, no result asked for), with each of its questions of a
// character's normalisation data asked of the published properties: a
// character that passes the quick check and has no combining class is one
// the scan goes over; one that may combine with what comes before, or that
// has a combining class, is a "maybe or non-zero ccc"; a boundary before one
// is boundaryBefore; and a boundary after a character that passed is
// whether it is NFC-inert, which for such a character is ICU's own test.
int32_t spanQuickCheckYes(const Properties& p, const IcuChar* s, int32_t n) {
    auto passes = [&](int32_t c) { return p.value(c, kQuickCheck) == kYes && p.combining(c) == 0; };
    int32_t prev_boundary = 0, i = 0;
    for (;;) {
        int32_t prev_at = 0, c = 0;
        for (;;) {
            if (i == n) return i;
            prev_at = i;
            c = nextPoint(s, i, n);
            if (!passes(c)) break;
        }
        if (prev_boundary != prev_at) {
            if (boundaryBefore(p, c)) {
                prev_boundary = prev_at;
            } else {
                int32_t back = prev_at;
                const int32_t before = previousPoint(s, prev_boundary, back);
                prev_boundary = p.binary(before, kInert) ? prev_at : back;
            }
        }
        int32_t quick = p.value(c, kQuickCheck);
        int32_t cc = p.combining(c);
        if (quick != kMaybe && !(quick == kYes && cc != 0)) return prev_boundary;
        // In-order combining marks that pass may follow; one that only may
        // combine, or one out of order, ends the span at the boundary.
        int32_t next_at = i, next = 0;
        bool starter_follows = false;
        for (;;) {
            if (quick == kMaybe) return prev_boundary;
            if (i == n) return i;
            const int32_t prev_cc = cc;
            next_at = i;
            next = nextPoint(s, next_at, n);
            const int32_t next_quick = p.value(next, kQuickCheck);
            const int32_t next_cc = p.combining(next);
            if (next_quick == kMaybe || (next_quick == kYes && next_cc != 0)) {
                cc = next_cc;
                if (!(prev_cc <= cc || cc == 0)) break;
            } else {
                starter_follows = next_quick == kYes && next_cc == 0;
                break;
            }
            quick = next_quick;
            i = next_at;
        }
        if (!starter_follows) return prev_boundary;
        prev_boundary = i;
        i = next_at;
    }
}

}  // namespace icunfc

// printf, in guest terms.
//
// The format is read twice. The first reading takes it apart and says which
// argument each conversion, star width and star precision takes, and how many
// guest words each argument is -- a double two, a long long and an intmax_t
// two, everything else one, as the guest's compiler passed them. Arguments are
// taken in order, or at the position `%2$d` names, the way FreeBSD's
// __find_arguments counts them: a position sets the count the next unnamed one
// goes on from, and an argument nothing names is read as an int. Then the words
// are read in that order, and the second reading writes each conversion.
//
// What a conversion means is left to the host's own snprintf where the two
// libraries agree -- widths, precisions and flags, the digits of a number --
// with the spec rebuilt in front of it at the guest's widths. Where they do not,
// it is written here the way iOS 9's libc wrote it on a device (tools/devprobe,
// cases/libc_format.m): %hhd and %hd cut the int they were passed to the char
// or the short; %n writes the count so far at the width its length says; %s
// and %ls of NULL are "(null)"; %p takes its flags and width; %5% and a letter
// that is no conversion are that character in the field; a wide character, %lc
// %C %ls %S, is a byte of the C locale -- the only one iOS 9 took, see
// setlocale -- and one that has no byte there ends the call with EILSEQ and
// nothing written; and with FZ in the caller's FPSCR a subnormal double is the
// zero of its sign, which is what libc's gdtoa takes it for under FZ.
//
// `word` is where the arguments come from, which differs between the two
// families: the variadic forms read them out of registers and off the stack,
// the v- forms out of a va_list, which on this platform is a plain pointer
// into the caller's frame.
// Defined with the wide stdio below; %S and %ls are wide strings wherever the
// format is read.
static std::string utf8OfWide(GuestMemory& memory, uint32_t ws, size_t most);

// A code point as UTF-8, for %C and %lc of the wide printfs.
static std::string utf8OfPoint(uint32_t c) {
    std::string out;
    if (c < 0x80) {
        out.push_back(static_cast<char>(c));
    } else if (c < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (c >> 6)));
        out.push_back(static_cast<char>(0x80 | (c & 0x3F)));
    } else if (c < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (c >> 12)));
        out.push_back(static_cast<char>(0x80 | ((c >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (c & 0x3F)));
    } else if (c < 0x110000) {
        out.push_back(static_cast<char>(0xF0 | (c >> 18)));
        out.push_back(static_cast<char>(0x80 | ((c >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((c >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (c & 0x3F)));
    } else {
        out.push_back('?');
    }
    return out;
}

// How one printf is to come out, beside its format and its words.
struct GuestFormat {
    // The caller makes the text wide again -- swprintf and the rest of the
    // wide family -- so %ls, %S, %lc and %C go in as UTF-8, as every other
    // character this side writes does, and not as bytes of the C locale.
    bool wide = false;
    // FZ in the caller's FPSCR, which every thread of an armv7 iPhone starts
    // with: a subnormal double is written as the zero it is taken for.
    bool flushToZero = false;
    // Out: a wide character with no byte in the C locale. libc answers -1 and
    // EILSEQ and has written nothing; the caller says so.
    bool failed = false;
};

// FZ in the guest's FPSCR, as the thread that called has it. The libc these
// answer for ran under the caller's FPSCR; the host's code here does not, so
// what FZ would have made of a result is made of it by hand.
inline bool flushesToZero(const CpuState& cpu) { return (cpu.fpscr & 0x01000000u) != 0; }

// Whether `s` is a hexadecimal float, "0x1p-1074": what gdtoa reads by
// building the bits, where a decimal one is scaled into place by a multiply.
static bool hexFloatText(const char* s) {
    while (isspace(static_cast<unsigned char>(*s))) ++s;
    if (*s == '+' || *s == '-') ++s;
    return s[0] == '0' && (s[1] == 'x' || s[1] == 'X');
}

// A double read under the caller's FPSCR, as gdtoa read one: with FZ a
// decimal number whose value is subnormal is the zero of its sign, the last
// multiply that scales it flushed (1e-310 is 0, with ERANGE all the same),
// and a hexadecimal one keeps its bits (0x1p-1074 is the least subnormal on
// a device, as strtof's floats are).
static double underCallersFz(double v, const char* text, bool flush_to_zero) {
    if (flush_to_zero && std::fpclassify(v) == FP_SUBNORMAL && !hexFloatText(text))
        v = std::copysign(0.0, v);
    return v;
}

// strtod as libc answered it: the host's parse and the errno it set, and the
// caller's FZ (see above).
static double strtodGuest(const char* s, char** end, bool flush_to_zero, int* err) {
    errno = 0;
    const double v = strtod(s, end);
    *err = errno;
    return underCallersFz(v, s, flush_to_zero);
}

// strtol (`is_signed`) and strtoul at the guest's width, where a long is four
// bytes: the host's 64-bit parse, held to 32 bits the way the 32-bit library
// holds its own -- LONG_MAX or LONG_MIN past the ends, and ULONG_MAX for a
// number whose magnitude is past 32 bits, before or after strtoul's negation
// of a "-" -- with ERANGE. EINVAL, for a base out of range or nothing to
// convert, is the host's, which is the same FreeBSD code's. `err` is 0 where
// nothing went wrong, which libc leaves errno alone for.
static uint32_t strtolGuest(const char* s, char** end, int base, bool is_signed, int* err) {
    char* stop = nullptr;
    errno = 0;
    if (is_signed) {
        long long v = strtoll(s, &stop, base);
        int e = errno;
        if (e == ERANGE || v > INT32_MAX || v < INT32_MIN) {
            e = ERANGE;
            v = v < 0 ? INT32_MIN : INT32_MAX;
        }
        if (end) *end = stop;
        *err = e;
        return static_cast<uint32_t>(static_cast<int32_t>(v));
    }
    const unsigned long long v = strtoull(s, &stop, base);
    const int e = errno;
    if (end) *end = stop;
    const char* p = s;
    while (isspace(static_cast<unsigned char>(*p))) ++p;
    const bool negative = stop != s && *p == '-';
    const unsigned long long magnitude = negative ? 0ull - v : v;
    if (e == ERANGE || magnitude > UINT32_MAX) {
        *err = ERANGE;
        return UINT32_MAX;
    }
    *err = e;
    return negative ? 0u - static_cast<uint32_t>(magnitude) : static_cast<uint32_t>(magnitude);
}

// The guest's wchar_t text at `ws`, four bytes a character, up to its
// terminator or the end of its region and at most `most` characters.
static std::vector<uint32_t> pointsOfWide(GuestMemory& memory, uint32_t ws, size_t most) {
    std::vector<uint32_t> out;
    for (uint32_t p = ws; out.size() < most && memory.regionEnd(p) >= static_cast<uint64_t>(p) + 4; p += 4) {
        const uint32_t c = memory.read<uint32_t>(p);
        if (!c) break;
        out.push_back(c);
    }
    return out;
}

// %ls in the C locale, as Apple's __wcsconv made it: each character is its one
// byte, and one past 0xFF has none, which fails the whole call. A precision
// under 128 is taken as the bytes to convert, so a character with no byte
// inside it fails even where what comes before it would fit (iOS 9: %.2ls of
// é日 is -1); a larger one is measured first and stops short of such a
// character.
static bool cLocaleBytesOfWide(const std::vector<uint32_t>& w, int prec, std::string& out) {
    size_t n = w.size();
    if (prec >= 128) {
        size_t k = 0;
        while (k < w.size() && k < static_cast<size_t>(prec) && w[k] <= 0xFF) ++k;
        n = k;
    } else if (prec >= 0) {
        n = std::min(w.size(), static_cast<size_t>(prec));
    }
    out.clear();
    for (size_t k = 0; k < n; ++k) {
        if (w[k] > 0xFF) return false;
        out.push_back(static_cast<char>(w[k]));
    }
    return true;
}

template <typename Word>
std::string formatGuest(GuestMemory& memory, const std::string& fmt, Word word,
                        GuestFormat* how = nullptr) {
    GuestFormat plain;
    GuestFormat& as = how ? *how : plain;
    as.failed = false;

    // ---- the first reading: the conversions, and what each argument is
    struct Conv {
        size_t from = 0, to = 0;  // the conversion's text: [from, to) of the format
        std::string flags;
        int width = -1, prec = -1;  // -1 for none
        uint32_t width_arg = 0, prec_arg = 0;  // a star's argument, 0 for none
        char size = 0;  // 'H' hh, 'h', 'l', 'q' (ll, q), 'j', 'z', 't', 'L'
        char conv = 0;  // 0 where the format ended inside the conversion
        uint32_t arg = 0;  // the value's argument, 0 for %% and no conversion
    };
    std::vector<Conv> convs;
    // Words an argument takes, by its number from 1.
    constexpr uint32_t kMostArguments = 1024;
    std::vector<uint8_t> widths(1, 0);
    uint32_t next = 1;
    auto takeAt = [&](uint32_t at, uint8_t words) -> uint32_t {
        if (at == 0 || at >= kMostArguments) return 0;
        if (widths.size() <= at) widths.resize(at + 1, 0);
        widths[at] = std::max(widths[at], words);
        return at;
    };
    auto take = [&](uint8_t words) { return takeAt(next++, words); };
    auto digits = [&](size_t& k, uint32_t& n) {
        const size_t from = k;
        n = 0;
        while (k < fmt.size() && isdigit(static_cast<unsigned char>(fmt[k]))) {
            if (n < 100000000u) n = n * 10 + static_cast<uint32_t>(fmt[k] - '0');
            ++k;
        }
        return k > from;
    };
    // A star's argument: the next, or the one `*3$` names.
    auto star = [&](size_t& k) -> uint32_t {
        size_t d = k;
        uint32_t n = 0;
        if (digits(d, n) && d < fmt.size() && fmt[d] == '$') {
            k = d + 1;
            return takeAt(n, 1);
        }
        return take(1);
    };
    for (size_t i = 0; i < fmt.size();) {
        if (fmt[i] != '%') {
            ++i;
            continue;
        }
        Conv c;
        c.from = i++;
        // Flags, width, precision and length in any order, as FreeBSD's
        // vfprintf reads them; digits followed by `$` are a position.
        for (;;) {
            if (i >= fmt.size()) break;
            const char ch = fmt[i++];
            if (ch == ' ' || ch == '#' || ch == '-' || ch == '+' || ch == '\'' || ch == '0') {
                c.flags.push_back(ch);
            } else if (ch == '*') {
                c.width_arg = star(i);
            } else if (ch == '.') {
                if (i < fmt.size() && fmt[i] == '*') {
                    ++i;
                    c.prec_arg = star(i);
                } else {
                    uint32_t n = 0;
                    digits(i, n);
                    c.prec = static_cast<int>(n);
                    c.prec_arg = 0;
                }
            } else if (ch >= '1' && ch <= '9') {
                size_t k = i - 1;
                uint32_t n = 0;
                digits(k, n);
                if (k < fmt.size() && fmt[k] == '$') {
                    next = n;
                    i = k + 1;
                } else {
                    c.width = static_cast<int>(n);
                    c.width_arg = 0;
                    i = k;
                }
            } else if (ch == 'h') {
                c.size = c.size == 'h' ? 'H' : 'h';
            } else if (ch == 'l') {
                c.size = c.size == 'l' ? 'q' : 'l';
            } else if (ch == 'q' || ch == 'j' || ch == 'z' || ch == 't' || ch == 'L') {
                c.size = ch;
            } else {
                c.conv = ch;
                break;
            }
        }
        c.to = i;
        switch (c.conv) {
            case 'd': case 'i': case 'D': case 'u': case 'o': case 'x': case 'X':
            case 'U': case 'O':
                c.arg = take(c.size == 'q' || c.size == 'j' ? 2 : 1);
                break;
            case 'e': case 'E': case 'f': case 'F': case 'g': case 'G': case 'a': case 'A':
                c.arg = take(2);
                break;
            case 'c': case 'C': case 's': case 'S': case 'p': case 'n':
                c.arg = take(1);
                break;
            default:
                break;
        }
        convs.push_back(c);
        if (!c.conv) break;
    }
    // The words, in the order of the arguments they are.
    std::vector<uint64_t> args(widths.size(), 0);
    for (size_t k = 1; k < widths.size(); ++k) {
        uint64_t v = word();
        if (widths[k] == 2) v |= static_cast<uint64_t>(word()) << 32;
        args[k] = v;
    }

    // ---- the second reading: each conversion written
    std::string out;
    std::vector<char> buf(1024);
    auto put = [&](const std::string& spec, auto value) {
        for (;;) {
            int n = snprintf(buf.data(), buf.size(), spec.c_str(), value);
            if (n < 0) return;
            if (static_cast<size_t>(n) < buf.size()) {
                out.append(buf.data(), static_cast<size_t>(n));
                return;
            }
            buf.resize(static_cast<size_t>(n) + 1);
        }
    };
    size_t from = 0;
    bool cut = false;
    for (const Conv& c : convs) {
        out.append(fmt, from, c.from - from);
        from = c.to;
        // A format that ends inside a conversion ends there.
        if (!c.conv) {
            cut = true;
            break;
        }
        std::string flags = c.flags;
        int width = c.width, prec = c.prec;
        if (c.width_arg) {
            // A negative star width is the `-` flag and the width.
            const int32_t w = static_cast<int32_t>(args[c.width_arg]);
            if (w < 0) flags.push_back('-');
            width = w == INT32_MIN ? INT32_MAX : (w < 0 ? -w : w);
        }
        // And a negative star precision is none at all.
        if (c.prec_arg) prec = std::max<int32_t>(static_cast<int32_t>(args[c.prec_arg]), -1);
        auto spec = [&](bool with_prec, const char* tail) {
            std::string s = "%" + flags;
            if (width >= 0) s += std::to_string(width);
            if (with_prec && prec >= 0) s += "." + std::to_string(prec);
            return s + tail;
        };
        const uint64_t v = args[c.arg];
        // %lc and %C: in the C locale the character's one byte, or EILSEQ.
        auto wideChar = [&](uint32_t point) {
            if (as.wide) {
                put(spec(false, "s"), utf8OfPoint(point).c_str());
                return true;
            }
            if (point > 0xFF) return false;
            put(spec(false, "c"), static_cast<int>(point));
            return true;
        };
        // %ls and %S, likewise a byte a character.
        auto wideString = [&](uint32_t p) {
            if (!p) {
                put(spec(true, "s"), "(null)");
                return true;
            }
            if (as.wide) {
                put(spec(true, "s"), utf8OfWide(memory, p, 1u << 16).c_str());
                return true;
            }
            const size_t most = prec >= 0 ? static_cast<size_t>(prec) + 1 : (1u << 20);
            std::string bytes;
            if (!cLocaleBytesOfWide(pointsOfWide(memory, p, most), prec, bytes)) return false;
            put(spec(true, "s"), bytes.c_str());
            return true;
        };
        switch (c.conv) {
            case 'd': case 'i': case 'D': {
                // A char or a short was promoted to an int on its way in, and
                // the length says how much of the word was ever the value.
                int64_t n = static_cast<int32_t>(v);
                if (c.size == 'q' || c.size == 'j') n = static_cast<int64_t>(v);
                else if (c.size == 'H') n = static_cast<int8_t>(v);
                else if (c.size == 'h') n = static_cast<int16_t>(v);
                put(spec(true, "lld"), static_cast<long long>(n));
                break;
            }
            case 'u': case 'o': case 'x': case 'X': case 'U': case 'O': {
                uint64_t n = static_cast<uint32_t>(v);
                if (c.size == 'q' || c.size == 'j') n = v;
                else if (c.size == 'H') n = static_cast<uint8_t>(v);
                else if (c.size == 'h') n = static_cast<uint16_t>(v);
                const char tail[] = {'l', 'l',
                                     c.conv == 'U' ? 'u' : c.conv == 'O' ? 'o' : c.conv, 0};
                put(spec(true, tail), static_cast<unsigned long long>(n));
                break;
            }
            case 'c':
                if (c.size == 'l') {
                    if (!wideChar(static_cast<uint32_t>(v))) {
                        as.failed = true;
                        return out;
                    }
                    break;
                }
                put(spec(false, "c"), static_cast<int>(static_cast<uint32_t>(v)));
                break;
            case 'C':
                if (!wideChar(static_cast<uint32_t>(v))) {
                    as.failed = true;
                    return out;
                }
                break;
            case 's':
                if (c.size == 'l') {
                    if (!wideString(static_cast<uint32_t>(v))) {
                        as.failed = true;
                        return out;
                    }
                    break;
                }
                {
                    // To the terminator, or the precision's count of bytes:
                    // libc reads no further than that either.
                    const uint32_t p = static_cast<uint32_t>(v);
                    const std::string s =
                        p ? guestText(memory, p, prec >= 0 ? static_cast<size_t>(prec) : (1u << 24))
                          : std::string("(null)");
                    put(spec(true, "s"), s.c_str());
                }
                break;
            // A wide string, %S or %ls -- the guest's wchar_t text, four bytes
            // a character. A guest may build its file names with swprintf and
            // %S; without the conversion the format comes back as itself and
            // fopen is asked for a name with the %S still in it.
            case 'S':
                if (!wideString(static_cast<uint32_t>(v))) {
                    as.failed = true;
                    return out;
                }
                break;
            case 'f': case 'F': case 'e': case 'E':
            case 'g': case 'G': case 'a': case 'A': {
                double d;
                memcpy(&d, &v, 8);
                if (as.flushToZero && std::fpclassify(d) == FP_SUBNORMAL) d = std::copysign(0.0, d);
                const char tail[] = {c.conv, 0};
                put(spec(true, tail), d);
                break;
            }
            case 'p':
                put(spec(true, "p"), reinterpret_cast<void*>(static_cast<uintptr_t>(static_cast<uint32_t>(v))));
                break;
            // The count so far, through the guest's pointer, at the width
            // the length gives it: hh a char, h a short, ll q j eight bytes,
            // everything else four.
            case 'n': {
                const uint32_t p = static_cast<uint32_t>(v);
                const uint32_t n = c.size == 'H' ? 1 : c.size == 'h' ? 2
                                   : (c.size == 'q' || c.size == 'j') ? 8 : 4;
                const uint64_t count = out.size();
                if (p && memory.regionEnd(p) >= static_cast<uint64_t>(p) + n) memory.writeBytes(p, &count, n);
                break;
            }
            // %% and a letter that is no conversion: the character itself, in
            // its field, and no argument taken. "%5%" is "    %", "%y" "y".
            default:
                put(spec(false, "c"), static_cast<int>(static_cast<unsigned char>(c.conv)));
                break;
        }
    }
    if (!cut) out.append(fmt, from, std::string::npos);
    return out;
}

// scanf, in guest terms, and the mirror of the above: one conversion at a
// time, each handed to the host's own sscanf on what is left of the input with
// a %n appended so the cursor moves by exactly what was consumed, and each
// result stored through the guest pointer that follows it. Doing it in one
// call would mean rebuilding a scanner; doing it one conversion at a time
// leaves what a number looks like to the library that already knows.
//
// Everything is read into a host-width temporary and narrowed on the way out,
// because the guest's long is four bytes and the host's is eight, and the
// conversion that says which is the one in the format string. A float is read
// as a float, though, and not as a double narrowed: strtof rounds once, and
// "1.00000005960464478" is 0x3f800001 on a device where a double rounded again
// is 0x3f800000. A wide %ls, %lc or %l[ stores a wchar_t a byte, which is the
// C locale's one character; %n stores at the width its length says. And a
// double read with FZ in the caller's FPSCR (`flush_to_zero`) is what strtod
// reads under it: see underCallersFz.
template <typename Word>
int scanGuest(GuestMemory& memory, const std::string& in, const std::string& fmt, Word word,
              size_t* used = nullptr, bool flush_to_zero = false) {
    // How far into `in` the scan got, which sscanf's caller has no use for and
    // fscanf's caller cannot do without: a stream has to be left standing at
    // the first character the format did not take. Bound to the caller's
    // variable rather than reported at the exits, because there are four of
    // those and one of them is a mismatch part way through.
    size_t consumed_here = 0;
    size_t& at = used ? *used : consumed_here;
    at = 0;
    int filled = 0;
    auto store = [&](const void* src, unsigned n) {
        uint32_t p = word();
        if (!p || memory.regionEnd(p) < static_cast<uint64_t>(p) + n) return;
        memory.writeBytes(p, src, n);
        ++filled;
    };
    for (size_t i = 0; i < fmt.size(); ++i) {
        const unsigned char fc = static_cast<unsigned char>(fmt[i]);
        // Whitespace in the format matches any run of it, including none.
        if (isspace(fc)) {
            while (at < in.size() && isspace(static_cast<unsigned char>(in[at]))) ++at;
            continue;
        }
        if (fc != '%') {
            // Running out is an input failure and matching the wrong
            // character is a matching failure, and C answers them
            // differently; see the conversions below, where the distinction
            // is the one that cost a launch.
            if (at >= in.size()) return filled == 0 ? -1 : filled;
            if (in[at] != fmt[i]) return filled;
            ++at;
            continue;
        }
        ++i;
        bool suppress = false;
        if (i < fmt.size() && fmt[i] == '*') { suppress = true; ++i; }
        std::string width;
        while (i < fmt.size() && isdigit(static_cast<unsigned char>(fmt[i]))) {
            width.push_back(fmt[i++]);
        }
        std::string lenmod;
        while (i < fmt.size() && strchr("hlLqjzt", fmt[i])) lenmod.push_back(fmt[i++]);
        if (i >= fmt.size()) break;
        char conv = fmt[i];
        // %S and %C are %ls and %lc.
        if (conv == 'S' || conv == 'C') {
            conv = conv == 'S' ? 's' : 'c';
            lenmod = "l";
        }
        if (conv == '%') {
            if (at >= in.size() || in[at] != '%') return filled;
            ++at;
            continue;
        }
        // A scanset is part of the conversion and travels with it. Both of the
        // characters that are allowed to appear as themselves inside one -- a
        // leading caret and a first ']' -- are taken before the search for the
        // closing bracket starts.
        std::string tail(1, conv);
        if (conv == '[') {
            ++i;
            if (i < fmt.size() && fmt[i] == '^') tail.push_back(fmt[i++]);
            if (i < fmt.size() && fmt[i] == ']') tail.push_back(fmt[i++]);
            while (i < fmt.size() && fmt[i] != ']') tail.push_back(fmt[i++]);
            tail.push_back(']');
        }
        // How many bytes the answer occupies in the guest, which is what the
        // length modifier is really saying.
        unsigned bytes = 4;
        if (lenmod == "hh") bytes = 1;
        else if (lenmod == "h") bytes = 2;
        else if (lenmod == "ll" || lenmod == "q" || lenmod == "j") bytes = 8;
        // Whether the input has run out before this conversion could read
        // anything -- which C calls an input failure, and answers with EOF
        // when nothing has been converted yet. A matching failure, where
        // there is input and it is the wrong shape, answers with the count.
        //
        // The two are told apart by where the conversion would start, which
        // means skipping the whitespace it skips for itself: every conversion
        // but %c, %[ and %n does. A file that ends with a newline -- which is
        // every text file anybody has ever written -- leaves exactly that
        // whitespace in front of the end, so getting this wrong turns EOF
        // into "matched nothing" on the last read of every such file.
        //
        // A loop that reads records until fscanf answers EOF depends on the
        // difference: answered 0 at the trailing newline it parses once more
        // from an empty file, with a count that is whatever the stack held, and
        // writes that many entries past the record it allocated.
        {
            size_t look = at;
            if (conv != 'c' && conv != '[' && conv != 'n') {
                while (look < in.size() &&
                       isspace(static_cast<unsigned char>(in[look]))) {
                    ++look;
                }
            }
            if (conv != 'n' && look >= in.size()) {
                // The whitespace is consumed either way: the real one has
                // read it by the time it finds there is nothing behind it,
                // and a stream left in front of it would be read again.
                at = in.size();
                return filled == 0 ? -1 : filled;
            }
        }
        const char* rest = in.c_str() + at;
        int consumed = -1;
        int got = 0;
        switch (conv) {
            case 'd': case 'i': case 'u': case 'o': case 'x': case 'X': case 'p': {
                long long v = 0;
                std::string spec = "%" + width + "ll" + (conv == 'p' ? 'x' : conv) + "%n";
                got = sscanf(rest, spec.c_str(), &v, &consumed);
                if (got == 1 && !suppress) store(&v, conv == 'p' ? 4 : bytes);
                break;
            }
            case 'f': case 'F': case 'e': case 'E': case 'g': case 'G': case 'a': case 'A': {
                if (lenmod.empty()) {
                    float f = 0;
                    std::string spec = "%" + width + conv + "%n";
                    got = sscanf(rest, spec.c_str(), &f, &consumed);
                    if (got == 1 && !suppress) store(&f, 4);
                    break;
                }
                double d = 0;
                std::string spec = "%" + width + "l" + conv + "%n";
                got = sscanf(rest, spec.c_str(), &d, &consumed);
                if (got == 1 && !suppress) {
                    d = underCallersFz(d, rest, flush_to_zero);
                    store(&d, 8);
                }
                break;
            }
            case 's': case 'c': case '[': {
                size_t room = width.empty() ? 4096 : strtoul(width.c_str(), nullptr, 10) + 1;
                std::vector<char> buf(room + 2, 0);
                // A %c takes exactly its width in characters and leaves no
                // terminator; the other two are strings and carry one.
                std::string spec = "%" + (width.empty() && conv == 'c' ? std::string("1")
                                                                       : width) + tail + "%n";
                got = sscanf(rest, spec.c_str(), buf.data(), &consumed);
                if (got == 1 && !suppress) {
                    size_t n = conv == 'c'
                                   ? (width.empty() ? 1 : strtoul(width.c_str(), nullptr, 10))
                                   : strlen(buf.data()) + 1;
                    if (lenmod == "l") {
                        // wchar_t, four bytes a character, each byte its own
                        // character in the C locale -- the terminator too.
                        std::vector<uint32_t> wide(n);
                        for (size_t k = 0; k < n; ++k) wide[k] = static_cast<unsigned char>(buf[k]);
                        store(wide.data(), static_cast<unsigned>(4 * n));
                    } else {
                        store(buf.data(), static_cast<unsigned>(n));
                    }
                }
                break;
            }
            case 'n': {
                // Written, but not counted. C says plainly that %n does not
                // increment the number scanf answers with, and store() does --
                // so a guest whose format ends in %n and tests the answer
                // against the number of real conversions reads every success
                // as a failure: for `%4095[^\n]%n%*c` libc answers 1, not 2.
                // At the width its length says: %hhn a char, %lln eight bytes.
                const uint64_t n = at;
                const int before = filled;
                if (!suppress) store(&n, bytes);
                filled = before;
                consumed = 0;
                got = 1;
                break;
            }
            default:
                return filled;
        }
        if (got != 1 || consumed < 0) {
            // Nothing matched. An input that ran out before the first
            // conversion is the end of the file rather than a mismatch, which
            // is a distinction its caller acts on.
            return filled == 0 && at >= in.size() ? -1 : filled;
        }
        at += static_cast<size_t>(consumed);
    }
    return filled;
}

// A std::list node in the guest, as GCC's libstdc++ laid one out: the two
// links come first -- next, then prev -- and whatever the list holds sits
// behind them. The list object owns one of these as its header and the ring
// closes through it, which is what makes an empty list a node pointing at
// itself and a walk terminate.
//
// Every link written here is written into the guest's own memory, so a node
// address that is not mapped has to be refused rather than followed: these are
// reached with pointers the guest worked out itself.
struct ListRing {
    GuestMemory& memory;

    bool ok(uint32_t node) const { return node && memory.regionEnd(node) >= node + 8; }
    uint32_t next(uint32_t node) const { return memory.read<uint32_t>(node); }
    uint32_t prev(uint32_t node) const { return memory.read<uint32_t>(node + 4); }
    void setNext(uint32_t node, uint32_t v) { memory.write<uint32_t>(node, v); }
    void setPrev(uint32_t node, uint32_t v) { memory.write<uint32_t>(node + 4, v); }
};

// A red-black tree in the guest -- what every std::map and std::set is made of
// -- as libstdc++ laid out _Rb_tree_node_base: the colour first, then parent,
// left and right, with the value behind them. A tree is anchored on a header
// node that is not part of the ordering: its parent is the root, its left and
// right are the smallest and largest nodes, and an empty tree is a header
// pointing at itself, which is what lets `end()` decrement.
//
// Colours are libstdc++'s own way round, red first, and that matters more than
// it looks: a freshly initialised header is red, and the erase walk uses that
// to recognise it.
//
// Accessors rather than raw reads because a link the guest has corrupted must
// not be followed -- bridge code runs with the guest fault handler disarmed, so
// one bad pointer takes the process rather than the call. A read outside mapped
// memory answers zero and raises `bad`, a write outside it is dropped, and the
// caller reports that instead of a tree half rearranged.
struct RbTree {
    GuestMemory& memory;
    bool bad = false;
    // The link that was not there, which is never the node the call was made
    // with: a walk follows parents and children, and it is one of those that
    // runs out. Reporting the entry node instead said "the tree's links are
    // not mapped" while naming an address that plainly was.
    uint32_t bad_at = 0;

    static constexpr uint32_t kRed = 0, kBlack = 1;

    bool ok(uint32_t n) const { return n && memory.regionEnd(n) >= n + 16; }
    uint32_t at(uint32_t n, uint32_t off) {
        if (!ok(n)) { bad = true; bad_at = n; return 0; }
        return memory.read<uint32_t>(n + off);
    }
    void put(uint32_t n, uint32_t off, uint32_t v) {
        if (!ok(n)) { bad = true; bad_at = n; return; }
        memory.write<uint32_t>(n + off, v);
    }
    uint32_t colour(uint32_t n) { return at(n, 0); }
    uint32_t parent(uint32_t n) { return at(n, 4); }
    uint32_t left(uint32_t n) { return at(n, 8); }
    uint32_t right(uint32_t n) { return at(n, 12); }
    void setColour(uint32_t n, uint32_t v) { put(n, 0, v); }
    void setParent(uint32_t n, uint32_t v) { put(n, 4, v); }
    void setLeft(uint32_t n, uint32_t v) { put(n, 8, v); }
    void setRight(uint32_t n, uint32_t v) { put(n, 12, v); }

    // The root lives in the header's parent slot, so a rotation that moves the
    // root writes there. Passing the header around is how the reference
    // libstdc++ takes to `__header._M_parent` is spelled here.
    uint32_t root(uint32_t header) { return parent(header); }
    void setRoot(uint32_t header, uint32_t v) { setParent(header, v); }

    uint32_t minimum(uint32_t n) {
        for (uint32_t l = left(n); l && !bad; l = left(n)) n = l;
        return n;
    }
    uint32_t maximum(uint32_t n) {
        for (uint32_t r = right(n); r && !bad; r = right(n)) n = r;
        return n;
    }

    void rotateLeft(uint32_t x, uint32_t header) {
        uint32_t y = right(x);
        uint32_t xp = parent(x);
        setRight(x, left(y));
        if (left(y)) setParent(left(y), x);
        setParent(y, xp);
        if (x == root(header)) setRoot(header, y);
        else if (x == left(xp)) setLeft(xp, y);
        else setRight(xp, y);
        setLeft(y, x);
        setParent(x, y);
    }
    void rotateRight(uint32_t x, uint32_t header) {
        uint32_t y = left(x);
        uint32_t xp = parent(x);
        setLeft(x, right(y));
        if (right(y)) setParent(right(y), x);
        setParent(y, xp);
        if (x == root(header)) setRoot(header, y);
        else if (x == right(xp)) setRight(xp, y);
        else setLeft(xp, y);
        setRight(y, x);
        setParent(x, y);
    }
};

}  // namespace

// One step along a tree, which is the whole of std::_Rb_tree_increment and
// std::_Rb_tree_decrement: transcriptions of libstdc++'s own, over RbTree's
// checked links. Two callers, as sjljOp has: LibcBridge::call's arm, and the
// interpreter's loop (Interpreter::fastImport), which answers a walk of a
// std::map without stopping. A node or a link that is not mapped guest memory
// answers false and writes nothing; `bad_at` is then the link that was not
// there, or 0 when it was the node itself.
bool LibcBridge::rbStep(GuestMemory& memory, uint32_t x, bool next, uint32_t* out,
                        uint32_t* bad_at) {
    RbTree t{memory};
    if (bad_at) *bad_at = 0;
    if (!t.ok(x)) return false;
    if (next) {
        if (t.right(x)) {
            x = t.minimum(t.right(x));
        } else {
            uint32_t y = t.parent(x);
            while (!t.bad && x == t.right(y)) { x = y; y = t.parent(y); }
            // The header, reached from the largest node: its right is
            // that node, so stopping short of it is what makes
            // ++last_element land on end().
            if (t.right(x) != y) x = y;
        }
    } else if (t.colour(x) == RbTree::kRed && t.parent(t.parent(x)) == x) {
        // Only the header satisfies both, and only because it is red:
        // decrementing end() has to reach the largest node, and this is
        // how libstdc++ tells the header from an ordinary red node.
        x = t.right(x);
    } else if (t.left(x)) {
        x = t.maximum(t.left(x));
    } else {
        uint32_t y = t.parent(x);
        while (!t.bad && x == t.left(y)) { x = y; y = t.parent(y); }
        x = y;
    }
    if (t.bad) {
        if (bad_at) *bad_at = t.bad_at;
        return false;
    }
    *out = x;
    return true;
}
