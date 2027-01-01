// Part of core/src/bridge/objc_bridge.mm: opaque tokens, ivars, selectors, call slots, guest allocations, and the settings the launcher makes: orientation, machine, screen.
const void* ObjCBridge::opaqueFor(uint32_t token) const {
    if ((token & kOpaqueTag) == 0) return nullptr;
    // An IMP minted for a block sets the opaque bit too, and the index it
    // would decode to is nowhere near the table -- but saying so here is the
    // difference between a guarantee and a coincidence.
    if ((token & kImpBlockTag) == kImpBlockTag) return nullptr;
    uint32_t i = token & ~kOpaqueTag;
    return i && i <= opaques_.size() ? opaques_[i - 1] : nullptr;
}

// An ivar of one of the guest's own classes, read as the guest reads it: one
// word at its offset. materialiseClass registers those ivars as `[Nc]` blobs of
// the guest's size, and object_getIvar reads a whole host id wherever it is
// pointed -- eight bytes, which for a guest instance is this ivar and the next
// one run together. A settings walk that asks object_getInstanceVariable for
// each of a class's NSString ivars gets two that hold the same constant back as
// one sixteen-digit word, which is refused, and one followed by a zero back as
// the guest's own address, taken for the host's -- and the -initWithString:
// that is handed to ends the process in object_getClass.
//
// Only inside the guest window, where every instance of a guest class lives:
// a host object's array ivar is the runtime's to read.
// Whether an ivar's word is an object, which crosses as a handle, or anything
// else -- an int, a pointer the guest keeps -- which crosses as the word it is.
// A type the runtime cannot say (Swift leaves it empty) is taken for an object:
// that is what object_getIvar assumes of every ivar. MonoTouch's dynamic
// registrar adds `__monoObjectGCHandle` as an "i" with class_addIvar, writes the
// managed peer's GC handle there with object_setInstanceVariable and reads it
// back with object_getInstanceVariable; a read that goes through object_getIvar
// takes the eight bytes at the offset for a pointer and hands back the handle
// of 0x3, so every callback finds no peer ("Ignoring invocation of an instance
// method on a NULL instance") and the app never draws.
static bool ivarHoldsAnObject(Ivar iv) {
    const char* type = ivar_getTypeEncoding(iv);
    return !type || !type[0] || type[0] == '@' || type[0] == '#';
}

uint32_t* ObjCBridge::guestIvarWord(void* target, const void* ivar) const {
    return reinterpret_cast<uint32_t*>(guestIvarBytes(target, ivar, 4));
}

// Which of an ivar's declared types key-value coding sets from a number and
// answers with one, and how wide each is in the guest: a long is a word
// there.
bool ObjCBridge::keyValueScalar(const std::string& type, uint32_t* bytes) {
    if (type.size() != 1) return false;
    uint32_t n = 0;
    switch (type[0]) {
        case 'c': case 'C': case 'B': n = 1; break;
        case 's': case 'S': n = 2; break;
        case 'i': case 'I': case 'l': case 'L': case 'f': n = 4; break;
        case 'q': case 'Q': case 'd': n = 8; break;
        default: return false;
    }
    if (bytes) *bytes = n;
    return true;
}

char ObjCBridge::scalarIvar(const void* ivar, uint32_t* bytes) const {
    auto own = ivar_guest_types_.find(ivar);
    if (own == ivar_guest_types_.end()) return 0;
    if (!keyValueScalar(own->second, bytes) && !keyValueStruct(own->second, bytes)) return 0;
    return own->second[0];
}

std::string ObjCBridge::guestIvarType(const void* ivar) const {
    auto own = ivar_guest_types_.find(ivar);
    return own == ivar_guest_types_.end() ? std::string() : own->second;
}

uint8_t* ObjCBridge::guestIvarBytes(void* target, const void* ivar, uint32_t size) const {
    if (!target || !ivar || !size) return nullptr;
    const char* type = ivar_getTypeEncoding((Ivar)ivar);
    if (!type || type[0] != '[') return nullptr;
    // "[Nc]": the N bytes the guest's own layout gives it.
    if (size != 4 && strtoul(type + 1, nullptr, 10) < size) return nullptr;
    uint8_t* at = static_cast<uint8_t*>(target) + ivar_getOffset((Ivar)ivar);
    // A stand-in's own ivars are never written: the guest's block is the
    // object, laid out its way (see guestLayoutIsFixed), and by this side's
    // offsets where a Swift class is below an Objective-C one of the guest's.
    if (const uint32_t block = swiftObjectOf(target)) {
        const uint32_t guest_at = fixedIvarOffset(ivar);
        const uint64_t word =
            static_cast<uint64_t>(block) +
            (guest_at != UINT32_MAX ? guest_at : static_cast<uint32_t>(ivar_getOffset((Ivar)ivar)));
        if (word + size > UINT32_MAX || !memory_.isMapped(static_cast<uint32_t>(word)) ||
            memory_.regionEnd(static_cast<uint32_t>(word)) < word + size)
            return nullptr;
        return memory_.host(static_cast<uint32_t>(word));
    }
    if (at < memory_.base() || at + size > memory_.base() + GuestMemory::kAddressSpace)
        return nullptr;
    const uint32_t addr = static_cast<uint32_t>(at - memory_.base());
    if (!memory_.isMapped(addr) || memory_.regionEnd(addr) < static_cast<uint64_t>(addr) + size)
        return nullptr;
    return at;
}

uint32_t ObjCBridge::cfDataMirror(const void* data, uint32_t size) {
    dropRecordsOfTheGone();
    GuestBuffer& buf = cfdata_mirrors_[data];
    if (buf.addr && buf.size < size) {
        libc_.heap().free(buf.addr);
        buf = {};
    }
    if (!buf.addr) {
        // A byte past the end, which reads as zero.
        buf.addr = libc_.heap().alloc(size + 1);
        buf.size = size;
        if (!buf.addr) {
            cfdata_mirrors_.erase(data);
            return 0;
        }
        memory_.write<uint8_t>(buf.addr + size, 0);
    }
    return buf.addr;
}

uint32_t ObjCBridge::guestData(void* data_v) {
    dropRecordsOfTheGone();
    id data = (id)data_v;
    NSUInteger len = [data length];
    // Empty is null -- except for a data made with a capacity, whose block is
    // already there. Foundation's of the era allocated the capacity up front
    // and -mutableBytes answered it, and code was written against that: GTM's
    // HTML escaping (PlayHaven's +[PHStringUtil stringByHtmlEscapingString:])
    // makes +dataWithCapacity:2*length and writes the escaped characters
    // straight through -mutableBytes before it ever sets a length. Answered 0,
    // that write is to the null page.
    if (!len) {
        static Class const guest_data = [Ios32GuestData class];
        if (object_getClass(data) == guest_data && [(Ios32GuestData*)data ios32Room])
            return [(Ios32GuestData*)data ios32GuestAddress];
        return 0;
    }
    // Storage that is already the guest's own, because the guest asked for an
    // empty mutable data and got one built over guest memory. Handing back the
    // address it is really at costs nothing and, unlike a copy, means what the
    // guest writes through the pointer is what the object holds -- which is
    // the whole point of asking for mutableBytes.
    const uint8_t* host_bytes = static_cast<const uint8_t*>([data bytes]);
    if (host_bytes >= memory_.base() &&
        host_bytes + len <= memory_.base() + GuestMemory::kAddressSpace) {
        return static_cast<uint32_t>(host_bytes - memory_.base());
    }
    GuestBuffer& buf = guest_buffers_[data_v];
    // A mutable data can grow under a guest that is still holding the previous
    // address; there is nothing to be done for that pointer, but the next one
    // asked for has to describe the object as it is now.
    if (buf.addr && buf.size != len) {
        libc_.heap().free(buf.addr);
        buf = {};
    }
    bool fresh = false;
    if (!buf.addr) {
        // The malloc arena rather than the object heap: this is bulk data --
        // a stage's whole bitmap at a time -- and the object heap is a bump
        // allocator the guest's own instances come out of.
        buf.addr = libc_.heap().alloc(static_cast<uint32_t>(len));
        buf.size = static_cast<uint32_t>(len);
        if (!buf.addr) {
            guest_buffers_.erase(data_v);
            return 0;
        }
        fresh = true;
    }
    // An immutable data is copied once; a mutable one is a live view of
    // storage its owner may have rewritten in place since the last ask.
    static Class mutable_data = objc_getClass("NSMutableData");
    if (fresh || [data isKindOfClass:mutable_data]) {
        [data getBytes:memory_.host(buf.addr) length:buf.size];
    }
    return buf.addr;
}

namespace {

// What a method's name promises about the reference it answers with, by the
// convention ARC itself is built on and every Cocoa method of the era keeps. A
// selector in the alloc, copy, mutableCopy or new family answers with a
// reference its caller owns; one in the init family consumes its receiver and
// answers with one in its place; any other answers with one the caller does
// not own. The family is the selector's first word, leading underscores
// skipped, and the word has to end there: -copyWithZone: is a copy, and a
// selector that only begins with the same letters -- -copyright,
// -newsstandIssue -- is not.
//
// One framework method declares itself an exception, and it is the only one
// in the headers of the frameworks these apps link:
// -[ABNewPersonViewController newPersonViewDelegate] is
// objc_method_family(none).
enum class SelectorFamily : uint8_t { kNone, kOwned, kInit };
SelectorFamily selectorFamily(const char* name) {
    if (!name) return SelectorFamily::kNone;
    while (*name == '_') ++name;
    auto word = [name](const char* w, size_t n) {
        return strncmp(name, w, n) == 0 && !(name[n] >= 'a' && name[n] <= 'z');
    };
    if (word("init", 4)) return SelectorFamily::kInit;
    if (word("alloc", 5) || word("copy", 4) || word("mutableCopy", 11) ||
        word("new", 3)) {
        return strcmp(name, "newPersonViewDelegate") == 0 ? SelectorFamily::kNone
                                                          : SelectorFamily::kOwned;
    }
    // And Core Image's two that follow the Create Rule in a method's name:
    // -createCGImage:fromRect: and -createCGLayerWithSize:info: answer with a
    // CoreGraphics object their caller owns. The ledger has to be whole for
    // those; see ObjCBridge::declinesUnownedRelease.
    if (word("createCGImage", 13) || word("createCGLayer", 13)) return SelectorFamily::kOwned;
    return SelectorFamily::kNone;
}

struct PrintfSelector {
    const char* name;
    uint8_t format_arg;
    bool buildable;
};

// Cocoa's printf-style methods, and where the format string sits among their
// arguments. A type encoding stops at the last declared parameter, so nothing
// in it says that a list follows -- which means membership here is knowledge
// rather than something that can be derived from the selector at hand. It is a
// closed set: the frameworks declare these and no more.
//
// `buildable` marks the ones this bridge can produce a result for by walking
// the guest's own argument area. The rest are named anyway, because knowing a
// send cannot be marshalled generically is worth more than letting it through
// to read whatever happens to be in the host's registers.
const std::vector<PrintfSelector>& printfSelectors() {
    static const std::vector<PrintfSelector> table = {
        {"stringWithFormat:", 0, true},
        {"initWithFormat:", 0, true},
        {"localizedStringWithFormat:", 0, true},
        {"stringByAppendingFormat:", 0, true},
        {"appendFormat:", 0, true},
        {"initWithFormat:locale:", 0, true},
        {"predicateWithFormat:", 0, false},
        {"expressionWithFormat:", 0, false},
        {"raise:format:", 1, false},
        {"handleFailureInFunction:file:lineNumber:description:", 3, false},
        {"handleFailureInMethod:object:file:lineNumber:description:", 4, false},
    };
    return table;
}

// The framework methods whose last declared argument begins a list of objects
// ended by nil, apart from the collections' and the dialogues', which msgSendBody
// builds itself. As with the printf-style ones above, the encoding stops at the
// declared argument, so these are known by name; they are what the SDK's headers
// mark NS_REQUIRES_NIL_TERMINATION. The send is made as the framework declares it,
// with the guest's list after the arguments. Without it the callee walked
// whatever lay on this side's stack until a zero word: CoreImage retained one and
// the launcher went down, and an appearance was set for containers nobody named.
bool nilTerminatedName(const char* n) {
    static const char* const kNames[] = {
        "appearanceWhenContainedIn:",
        "appearanceForTraitCollection:whenContainedIn:",
        "filterWithName:keysAndValues:",
        "samplerWithImage:keysAndValues:",
        "initWithImage:keysAndValues:",
        // CIFilter's; a name too plain to go by alone. See msgSendBody.
        "apply:",
    };
    for (const char* s : kNames)
        if (strcmp(n, s) == 0) return true;
    return false;
}

// Steps over one complete type, leaving the frame offset that follows it.
const char* skipEncodedType(const char* p) {
    while (*p && strchr("rnNoORV", *p)) ++p;
    while (*p == '^') ++p;
    if (*p == '{' || *p == '(' || *p == '[') {
        const char open = *p;
        const char close = open == '{' ? '}' : open == '(' ? ')' : ']';
        for (int depth = 0; *p; ++p) {
            if (*p == open) ++depth;
            else if (*p == close && --depth == 0) { ++p; break; }
        }
        return p;
    }
    if (*p == 'b') {  // bitfield width
        ++p;
        while (*p >= '0' && *p <= '9') ++p;
        return p;
    }
    if (*p == '@') {
        skipObjectDetail(++p);
        return p;
    }
    if (*p) ++p;
    return p;
}

// The type of one argument of a method encoding, self and _cmd not counted, or
// 0 when the encoding runs out first. Qualifiers are dropped: what is being
// asked is what the argument is, not how it is passed.
char encodedArgType(const char* enc, unsigned index) {
    const char* p = enc;
    // The return type and the two implicit arguments come first.
    for (unsigned i = 0; i < index + 3; ++i) {
        p = skipEncodedType(p);
        while (*p >= '0' && *p <= '9') ++p;
        if (!*p) return 0;
    }
    while (*p && strchr("rnNoORV", *p)) ++p;
    return *p;
}

}  // namespace

uint32_t ObjCBridge::guestSelector(const char* name) {
    // The guest treats a SEL as a pointer to its name, so a selector crossing
    // into guest code needs the name to exist at a guest address. One copy per
    // distinct selector is enough and keeps pointer comparisons stable.
    auto it = guest_selectors_.find(name);
    if (it != guest_selectors_.end()) return it->second;
    size_t n = strlen(name) + 1;
    uint32_t addr = allocGuest(n);
    if (addr) memcpy(memory_.host(addr), name, n);
    guest_selectors_.emplace(name, addr);
    return addr;
}

int ObjCBridge::claimCallSlot() {
    // Claimed rather than named after depth_, because a frame can outlive the
    // nesting depth that would have named it. A guest routine that parks
    // inside a run loop gives the turn up and stays on its slice while the
    // context that entered it unwinds all the way out (see lendGuestTurn), and
    // the next callback in would then be handed the parked frame's stack: a run
    // loop worker had self overwritten under it and messaged the wreckage. See
    // pickCallSlot for which one.
    const bool main = pthread_main_np() != 0;
    int deepest = -1;
    uint64_t tid = 0;
    if (!main) {
        pthread_threadid_np(nullptr, &tid);
        for (int i = 0; i < static_cast<int>(kCallStackDepth); ++i) {
            if ((call_slots_ & (uint64_t(1) << i)) && slot_use_[i].entry &&
                slot_use_[i].thread == tid) {
                deepest = i;
            }
        }
    }
    const int slot = pickCallSlot(call_slots_, main, deepest);
    if (slot < 0) return slot;
    call_slots_ |= uint64_t(1) << slot;
    // A nested call that found nothing under its caller stands above it, and
    // a collector scanning from its sp up does not see the frames it was
    // called from. Said, because that is a fault much later and far away.
    if (deepest >= 0 && slot < deepest && nested_above_said_ < 3) {
        ++nested_above_said_;
        NSLog(@"ios32: a nested call on thread %llu found no slice under its caller's "
              @"(slice %d) and runs above it, in slice %d",
              (unsigned long long)tid, deepest, slot);
    }
    return slot;
}

int ObjCBridge::pickCallSlot(uint64_t held, bool main, int deepest) {
    // The main thread takes from slice zero upwards and every other thread
    // from the far end downwards. A collector on the main thread scans from
    // its sp to the top of the region (see callSlotTop), so a main-thread
    // call in slice eighteen -- which is where one lands once a guest's request
    // threads have taken the low ones first -- is eighteen megabytes read per
    // collection, and a framework's thread parked at the bottom is none.
    // One short of kCallStackDepth for any call but a nested one, which is
    // the bound the depth test used to apply and what kCallStackSize is sized
    // for; the last slice is left for a worker's deepest.
    const int depth = static_cast<int>(kCallStackDepth);
    const int last = depth - 2;
    auto free_at = [&](int i) {
        return i >= 0 && i < depth && !(held & (uint64_t(1) << i));
    };
    // A call nested in one this thread is already making goes *below* it, as
    // a deeper frame does on a device: a slice with a higher number, which is
    // a lower address. The main thread gets that from counting upwards; a
    // worker counting down from the far end got the opposite, so its nested
    // frames stood above its outer ones. One publisher's runtime scans a thread
    // from its sp up to a local its thread's entry method took, and a
    // collection made a slice above that entry method found its base below its
    // sp and read up the rest of the mapping.
    if (!main && deepest >= 0) {
        for (int i = deepest + 1; i < depth; ++i) {
            if (free_at(i)) return i;
        }
    }
    // An outer call from the far end, with room under it for what it will
    // nest: kWorkerNestRoom free slices where there are that many, fewer
    // where there are not. It used to leave one. A Titanium app's KrollContext
    // thread nests seven deep -- its run loop, -evalFileOnThread:, the script's
    // native calls and the scripts those evaluate -- so from the third level on
    // each call went to the far end again, two slices *above* the last; TiCore
    // collected with the script being run out of its sight, freed that script's
    // bytecode, and the interpreter branched to the zero the allocator handed
    // the block on to.
    //
    // And never into the main thread's reserve: see kMainReserve.
    if (!main) {
        for (int room = kWorkerNestRoom; room >= 0; --room) {
            for (int i = std::min(last, depth - 1 - room); i >= kMainReserve; --i) {
                bool ok = free_at(i);
                for (int k = 1; ok && k <= room; ++k) ok = free_at(i + k);
                if (ok) return i;
            }
        }
        return -1;
    }
    for (int i = 0; i <= last; ++i) {
        if (free_at(i)) return i;
    }
    return -1;
}

void ObjCBridge::releaseCallSlot(int slot) {
    if (slot < 0) return;
    call_slots_ &= ~(uint64_t(1) << slot);
    // Told to a call that is waiting for one; see waitForCallSlot. The count
    // is what its wait tests, so a release between its last look at the
    // slices and its wait is not missed.
    if (slot_waiters_.load(std::memory_order_relaxed) > 0) {
        {
            std::lock_guard<std::mutex> lk(slot_mutex_);
            slots_released_.fetch_add(1, std::memory_order_relaxed);
        }
        slot_freed_.notify_all();
    }
}

int ObjCBridge::waitForCallSlot(uint32_t addr) {
    if (pthread_main_np() != 0) return -1;
    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);
    for (int i = 0; i < static_cast<int>(kCallStackDepth); ++i) {
        if ((call_slots_ & (uint64_t(1) << i)) && slot_use_[i].entry &&
            slot_use_[i].thread == tid) {
            return -1;
        }
    }
    slot_waits_.fetch_add(1, std::memory_order_relaxed);
    if (slot_waits_said_ < 3) {
        ++slot_waits_said_;
        NSLog(@"ios32: no call slice free for a call into %#x on thread %llu; it "
              @"waits for one, with the turn lent",
              addr, (unsigned long long)tid);
    }
    const double began = CFAbsoluteTimeGetCurrent();
    int slot = -1;
    slot_waiters_.fetch_add(1, std::memory_order_relaxed);
    while (slot < 0 && !shut_down_ && !died_ &&
           session_live_.load(std::memory_order_relaxed) &&
           CFAbsoluteTimeGetCurrent() - began < kCallSlotWait) {
        // Read inside the section, where every release is made.
        const uint64_t seen = slots_released_.load(std::memory_order_relaxed);
        // Both halves given up: whoever holds a slice is parked with the turn
        // lent and has to take it back, and the section with it, before it
        // can return and let its slice go. A wait that kept either would be
        // waiting for a thread it was itself holding up.
        const LentTurn lent = lendGuestTurn();
        {
            std::unique_lock<std::mutex> lk(slot_mutex_);
            slot_freed_.wait_for(lk, std::chrono::milliseconds(50), [&] {
                return slots_released_.load(std::memory_order_relaxed) != seen;
            });
        }
        regainGuestTurn(lent);
        slot = claimCallSlot();
    }
    slot_waiters_.fetch_sub(1, std::memory_order_relaxed);
    return slot;
}

void ObjCBridge::noteImpAsked(uint32_t answer, const void* cls, const void* sel) {
    if (!answer || !cls || !sel || !Loader::isTrap(answer)) return;
    imp_asked_[answer] = ImpAsked{cls, sel};
}

std::string ObjCBridge::eraImagePath(const char* host_path) {
    if (!host_path || !*host_path) return "";
    const std::string path(host_path);
    // The simulator's runtime root and the Mac's own root both end in the
    // path the device has; the last occurrence, since a runtime root is
    // itself under a /Library/.
    size_t at = path.rfind("/System/Library/");
    if (at == std::string::npos) {
        at = path.rfind("/usr/lib/");
        return at == std::string::npos ? "" : path.substr(at);
    }
    std::string tail = path.substr(at);
    // A Mac's framework is versioned -- X.framework/Versions/C/X -- and a
    // device's is flat.
    const size_t fw = tail.find(".framework/");
    if (fw != std::string::npos) {
        const size_t slash = tail.rfind('/');
        tail = tail.substr(0, fw + strlen(".framework/")) + tail.substr(slash + 1);
    }
    return tail;
}

bool ObjCBridge::frameworkDlInfo(uint32_t trap, std::string* fname, std::string* sname) {
    // The method this trap was last answered as the IMP of, by where the
    // host's implementation of it is. The implementation and not the class:
    // a category method lives in the framework that added it, and that is
    // the image a device's dladdr names for it.
    auto asked = imp_asked_.find(trap);
    if (asked != imp_asked_.end()) {
        const Class cls = (Class)asked->second.cls;
        const SEL sel = (SEL)asked->second.sel;
        Method method = class_getInstanceMethod(cls, sel);
        const IMP imp = method ? method_getImplementation(method) : nullptr;
        Dl_info host{};
        if (imp && imp != (IMP)_objc_msgForward && dladdr((const void*)imp, &host) &&
            host.dli_fname) {
            std::string era = eraImagePath(host.dli_fname);
            if (!era.empty()) {
                // The class that holds the method, which is the one its
                // symbol is spelled with.
                Class holder = cls;
                for (Class up = class_getSuperclass(holder);
                     up && class_getInstanceMethod(up, sel) == method;
                     up = class_getSuperclass(up)) {
                    holder = up;
                }
                *fname = era;
                *sname = std::string(class_isMetaClass(holder) ? "+[" : "-[") +
                         class_getName(holder) + " " + sel_getName(sel) + "]";
                return true;
            }
        }
    }
    // An import's trap: a C function's address. The guest's binary says which
    // library it bound the name to, by install name, which is the path.
    const uint32_t index = loader_.importIndexForTrap(trap);
    if (index == UINT32_MAX || index >= loader_.imports().size()) return false;
    const Import& imp = loader_.imports()[index];
    if (imp.symbol.size() < 2 || imp.symbol[0] != '_' ||
        imp.symbol.compare(0, 7, "_ios32_") == 0) {
        return false;
    }
    std::string era = imp.library.empty() || imp.library[0] != '/'
                          ? std::string()
                          : eraImagePath(imp.library.c_str());
    if (era.empty()) {
        // A trap made at run time has no library of the guest's choosing;
        // the host's own copy of the function says where it lives.
        Dl_info host{};
        void* fn = dlsym(RTLD_DEFAULT, imp.symbol.c_str() + 1);
        if (fn && dladdr(fn, &host) && host.dli_fname) era = eraImagePath(host.dli_fname);
    }
    if (era.empty()) return false;
    *fname = era;
    *sname = imp.symbol.substr(1);
    return true;
}

std::pair<uint32_t, uint32_t> ObjCBridge::frameworkImage(const std::string& path) {
    auto it = framework_images_.find(path);
    if (it != framework_images_.end()) return it->second;
    const uint32_t name = guestCString(path.c_str());
    const uint32_t header = allocGuest(28);
    if (header) {
        memory_.write<uint32_t>(header, 0xFEEDFACEu);  // magic
        memory_.write<uint32_t>(header + 4, 12);       // CPU_TYPE_ARM
        memory_.write<uint32_t>(header + 8, 9);        // CPU_SUBTYPE_ARM_V7
        memory_.write<uint32_t>(header + 12, 6);       // MH_DYLIB
        memory_.write<uint32_t>(header + 16, 0);       // ncmds
        memory_.write<uint32_t>(header + 20, 0);       // sizeofcmds
        memory_.write<uint32_t>(header + 24, 0);       // flags
    }
    return framework_images_[path] = {name, header};
}

uint32_t ObjCBridge::frameworkSymbolName(const std::string& name) {
    auto it = framework_symbol_names_.find(name);
    if (it != framework_symbol_names_.end()) return it->second;
    return framework_symbol_names_[name] = guestCString(name.c_str());
}

uint32_t ObjCBridge::structReturnSlot(uint32_t size) {
    size_t level = static_cast<size_t>(call_slot_ < 0 ? 0 : call_slot_);
    if (size > kStructReturnSlot || level >= kCallStackDepth) return 0;
    if (struct_ret_slots_.size() <= level) struct_ret_slots_.resize(level + 1, 0);
    if (!struct_ret_slots_[level]) {
        struct_ret_slots_[level] = allocGuest(kStructReturnSlot);
    }
    uint32_t addr = struct_ret_slots_[level];
    // Cleared before each use, so a method that fills in only the fields it
    // cares about leaves zeros in the rest rather than the previous caller's
    // geometry.
    if (addr) memset(memory_.host(addr), 0, kStructReturnSlot);
    return addr;
}

uint32_t ObjCBridge::wideArgSlot(size_t arg) {
    size_t level = static_cast<size_t>(call_slot_ < 0 ? 0 : call_slot_);
    if (arg >= kWideArgSlots || level >= kCallStackDepth) return 0;
    if (wide_arg_slots_.size() <= level) wide_arg_slots_.resize(level + 1, 0);
    if (!wide_arg_slots_[level]) {
        wide_arg_slots_[level] = allocGuest(kWideArgSlots * 8);
    }
    uint32_t base = wide_arg_slots_[level];
    return base ? base + static_cast<uint32_t>(arg) * 8 : 0;
}

void* ObjCBridge::slotObject(uint32_t word) {
    if (!word) return nullptr;
    {
        // The word is the guest's variable as it stands, not an object the
        // guest has claimed.
        const AskedOnSpec guessing;
        if (void* named = objectFor(word)) return named;
    }
    static NSObject* const mark = [[NSObject alloc] init];
    return mark;
}

void ObjCBridge::lendWideArgSlot(uint32_t cell, uint32_t slot) {
    for (size_t level = 0; level < wide_arg_slots_.size(); ++level) {
        const uint32_t base = wide_arg_slots_[level];
        if (!base || cell < base || cell >= base + kWideArgSlots * 8) continue;
        if (wide_arg_lent_.size() <= level) wide_arg_lent_.resize(level + 1);
        wide_arg_lent_[level][(cell - base) / 8] = slot;
        return;
    }
}

uint32_t ObjCBridge::guestWordFor(const void* p) const {
    const uint32_t word = memory_.guestAddressOf(p);
    for (size_t level = 0; level < wide_arg_lent_.size(); ++level) {
        const uint32_t base = wide_arg_slots_[level];
        if (!base || word < base || word >= base + kWideArgSlots * 8 || (word - base) % 8) continue;
        if (const uint32_t slot = wide_arg_lent_[level][(word - base) / 8]) return slot;
    }
    return word;
}

uint32_t ObjCBridge::allocGuest(size_t size) {
    uint32_t aligned = static_cast<uint32_t>((size + 15) & ~size_t(15));
    // A block of exactly this size that this session has already finished
    // with. What spends the heap is not the launching -- five apps started and
    // stopped cost a megabyte between them -- but the playing: a guest can
    // allocate and release twelve kilobytes of instances a second, measured,
    // and without this every one of them was gone for good.
    //
    // The whole of this is under heap_mutex_, the bump included. It used to
    // cover only the free-list lookup, which left `g_heap_next += aligned`
    // -- a read-modify-write of a process-wide global -- outside it: two
    // threads reading the same value and both returning it hands the same
    // object address out twice, and the two instances write over each other's
    // isa. The lock is uncontended in the app, where one host thread is inside
    // guest code at a time, but recycleInstance already takes it for releases
    // arriving on a framework's thread, so the exposure was never theoretical.
    std::lock_guard<std::mutex> held(heap_mutex_);
    {
        auto slot = heap_free_.find(aligned);
        if (slot != heap_free_.end() && !slot->second.empty()) {
            uint32_t addr = slot->second.back();
            slot->second.pop_back();
            alloc_sizes_[addr] = aligned;
            // A block that is still standing for a live host object must not
            // be handed to anybody else. Nothing frees a shell -- see
            // recycleInstance, which refuses -- so this cannot happen, and it
            // says so if it ever does: the shell's isa would be written over
            // by whoever got the block, and what the guest reads next is a
            // class chain starting at zero. A fault of that shape has been
            // seen, and it is worth one hash lookup per allocation to know
            // whether this is where it comes from.
            if (shell_objects_.count(addr)) {
                static uint32_t handed = 0;
                if (++handed <= 20) {
                    auto nm = shell_names_.find(addr);
                    NSLog(@"ios32: the free list handed back %#x, which is a "
                          @"live shell for %s",
                          addr, nm == shell_names_.end() ? "?" : nm->second.c_str());
                }
            }
            return addr;
        }
    }
    if (g_heap_next + aligned > kGuestHeapBase + kGuestHeapSize) {
        // Every caller absorbs the refusal: +allocWithZone: hands the guest
        // nil, bindDataSymbols skips the symbol, guestSelector caches a
        // selector name that is at no address. What that looks like from the
        // outside is an app that starts and does nothing -- "0 data symbols"
        // in the boot summary and "could not instantiate" the app delegate
        // were the whole of the evidence the first time, and neither of them
        // says heap. Nothing else in this file mentions it either, so it is
        // said here or not at all.
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: the object heap is full -- %u of %u bytes handed "
                  @"out, %zu more asked for. It is handed out for the life of "
                  @"the process, so that is every session so far and not this "
                  @"one; from here every guest allocation answers nil.",
                  g_heap_next - kGuestHeapBase, kGuestHeapSize, size);
        }
        return 0;
    }
    uint32_t addr = g_heap_next;
    g_heap_next += aligned;
    heap_next_ = g_heap_next;
    // By address, for malloc_size: Swift sizes its buffers by asking what an
    // allocation really holds, subtracts its header, and traps on a negative
    // answer -- so a pointer this allocator handed out must answer with its
    // block size, not with the zero an unknown pointer gets.
    alloc_sizes_[addr] = aligned;
    return addr;
}

// An observer's registrations, taken out as its instance is recycled: what a
// phone's notification centre does for an observer that has gone, and what
// keeps registrations_ from naming whatever the allocator puts at the address
// next. See Registration.
void ObjCBridge::forgetRegistrationsOf(const void* obj) {
    std::vector<Registration> gone;
    {
        std::lock_guard<std::mutex> held(registrations_mutex_);
        if (!registered_observers_.erase(obj)) return;
        for (auto it = registrations_.begin(); it != registrations_.end();) {
            if (it->observer == obj) {
                gone.push_back(*it);
                it = registrations_.erase(it);
            } else {
                ++it;
            }
        }
    }
    // Off a registrar that is still there; one that went first reads nil, and
    // is not sent anything. An object observing itself is both, and by now
    // its weak references have been cleared.
    for (const Registration& r : gone) endRegistration(r, true);
}

void ObjCBridge::recycleInstance(const void* obj, size_t size) {
    // A freed address carries nothing forward. The mark is spent at the point
    // of use against the class asked again there, so a stale one would be
    // inert anyway -- this is what keeps the set the size of the live view
    // controllers rather than of every one the session ever made.
    forgetUninitialised(obj);
    forgetRegistrationsOf(obj);
    noteGone(obj);
#if TARGET_OS_IPHONE
    Ios32ForgetWebViewDelegate(obj);
#endif
    // The counted stand-in of an instance laid out the guest's way goes with
    // the guest's block it stood for (see standInForFixedLayout): out of the
    // maps first, so that the guest's word names a corpse from here and is
    // never answered with this stand-in again, and then the block the same way
    // as this one -- its __weak slots, which name the guest's word, read nil,
    // and it waits behind the others before it is handed out again. The
    // stand-in's own C++ members and weak references went with its
    // objc_destructInstance, which every caller has made by now, the map
    // still naming the block for the guest's .cxx_destruct.
    if (const uint32_t stood_for = forgetCountedStandIn(obj)) {
        const uint32_t block = allocGuestBlockSize(stood_for);
        const uint32_t declared = guestDeclaredSize((const void*)object_getClass((id)obj));
        recycleInstance(memory_.host(stood_for), block ? block : std::max(declared, 8u));
    }
    // Only this session's own, and only from inside the window it was given.
    // An address below heap_first_ belongs to a session that has ended, and
    // handing one of those out again is the thing the whole allocator is
    // arranged not to do -- UIKit's weak table reads a class pointer out of
    // what earlier sessions left behind. Keeping every address this session
    // issues at or above heap_first_ is also what ownsInstance depends on.
    const uint8_t* p = static_cast<const uint8_t*>(obj);
    if (p < memory_.base() + heap_first_ || p >= memory_.base() + heap_next_) return;
    uint32_t aligned = static_cast<uint32_t>((size + 15) & ~size_t(15));
    if (!aligned) return;
    uint32_t addr = static_cast<uint32_t>(p - memory_.base());
    // Never a shell. A shell is this side's construction standing for a host
    // object, not an instance the guest allocated, and putting one on the free
    // list does two things wrong at once: it writes the corpse mark over the
    // isa the guest is about to read, and it hands the block out again to
    // somebody else who zeroes it. A guest died on exactly that shape --
    // libswiftCore walking a class chain off a shell for __NSCFString whose
    // first word had become zero, some time after the shell was made.
    if (shell_objects_.count(addr)) {
        static uint32_t asked = 0;
        if (++asked <= 20) {
            auto nm = shell_names_.find(addr);
            NSLog(@"ios32: something released the shell at %#x (for %s) as if "
                  @"it were an instance; it is kept",
                  addr, nm == shell_names_.end() ? "?" : nm->second.c_str());
        }
        return;
    }
    // The last release can come from a framework's thread -- a view let go of
    // when its superview goes, a pool drained off the main queue -- which is
    // the same reason the handle table has a lock of its own.
    std::lock_guard<std::mutex> held(heap_mutex_);
    guest_instances_.erase(obj);
    // Nor waited for any longer; see watchInstanceForLastReference.
    instanceGaveBack(obj, true);
    // Written over the isa, and read back here first. It does two things: an
    // app that sends `dealloc` twice would otherwise put one address on the
    // list twice, and two live objects sharing an address is worse than the
    // leak this replaces; and messageable() reads the isa to decide whether an
    // address may be sent anything, so a guest still holding a pointer to this
    // block is now told no rather than reaching a destructed object. A real
    // class pointer is a native address and can never be mistaken for it.
    // The corpse class's own pointer, which does everything the old constant
    // did -- marks the block as already recycled, and tells messageable() the
    // memory is not a live instance's -- and one thing it could not: a pool
    // or a container that outlived the instance releases an object whose
    // class answers, instead of a number libobjc dereferences. See Ios32Corpse.
    const uint64_t kFreeMark =
        reinterpret_cast<uint64_t>(objc_getClass("Ios32Corpse"));
    if (memory_.read<uint64_t>(addr) == kFreeMark) return;
    // Who died, before the mark erases the evidence. The pool-pop crashes
    // were exactly this mark being released as an object: the corpse's class
    // and address, held against the crash that follows, name the instance
    // whose count came up one short.
    static const bool freew = getenv("IOS32_FREEWATCH") != nullptr;
    if (__builtin_expect(freew, 0)) {
        // A block's copy comes here as well, and its first word is the guest's
        // own isa, which is no class of this side's to be asked its name.
        const Class cls = (Class)nativeClassOf(obj);
        NSLog(@"ios32: recycle %#x %s (%u bytes)", addr, cls ? class_getName(cls) : "a block", aligned);
    }
    clearGuestWeakSlotsOf(addr);
    memory_.write<uint64_t>(addr, kFreeMark);
    // Not straight onto the free list: a guest that writes through a pointer
    // it has already released is a fault this emulator has met before, and
    // today it lands on its own dead object and nothing notices. Reuse would
    // put somebody else's live object there instead, so a block waits behind
    // this many others first.
    heap_quarantine_.push_back({addr, aligned});
    if (heap_quarantine_.size() <= kHeapQuarantine) return;
    auto oldest = heap_quarantine_.front();
    heap_quarantine_.pop_front();
    heap_free_[oldest.second].push_back(oldest.first);
}

// Every __weak variable still naming an object that goes reads nil from here,
// which is what the runtime's weak table does at the same moment; see the weak
// arm. A slot that has since been written with something else is left alone.
void ObjCBridge::clearGuestWeakSlotsOf(uint32_t addr) {
    std::lock_guard<std::mutex> weak(guest_weak_mutex_);
    auto it = guest_weak_slots_.find(addr);
    if (it == guest_weak_slots_.end()) return;
    for (uint32_t slot : it->second) {
        guest_weak_referent_.erase(slot);
        if (memory_.isWritable(slot) &&
            static_cast<uint64_t>(slot) + 4 <= memory_.regionEnd(slot) &&
            memory_.read<uint32_t>(slot) == addr) {
            memory_.write<uint32_t>(slot, 0);
        }
    }
    guest_weak_slots_.erase(it);
}

void ObjCBridge::noteGuestWeakSlot(uint32_t slot, uint32_t referent) {
    if (!slot) return;
    // An instance of ours, or an object of Swift's, which says it goes with
    // objc_destructInstance.
    const bool ours = (referent >= heap_first_ && referent < heap_next_ &&
                       !isHandle(referent)) || swiftCounting(referent).retain;
    std::lock_guard<std::mutex> weak(guest_weak_mutex_);
    auto was = guest_weak_referent_.find(slot);
    if (was != guest_weak_referent_.end()) {
        if (ours && was->second == referent) return;
        auto slots = guest_weak_slots_.find(was->second);
        if (slots != guest_weak_slots_.end()) {
            slots->second.erase(slot);
            if (slots->second.empty()) guest_weak_slots_.erase(slots);
        }
        guest_weak_referent_.erase(was);
    }
    if (!ours) return;
    guest_weak_referent_[slot] = referent;
    guest_weak_slots_[referent].insert(slot);
}

uint32_t ObjCBridge::allocGuestBlockSize(uint32_t addr) const {
    std::lock_guard<std::mutex> held(heap_mutex_);
    auto it = alloc_sizes_.find(addr);
    return it == alloc_sizes_.end() ? 0 : it->second;
}

// Whether a host string asked for its bytes over a range that runs past its
// end answers as CF once did; see the arm in msgSend.
// IOS32_STRING_BYTES_PAST_END=0 sends the message on as it came, to raise.
static bool answersBytesPastTheEnd() {
    static const bool on = [] {
        const char* v = getenv("IOS32_STRING_BYTES_PAST_END");
        return !(v && v[0] == '0');
    }();
    return on;
}

// Whether a host data asked for its bytes over a range that runs past its end
// answers as the Foundation of the guest's day did; see the arm in msgSend.
// IOS32_DATA_BYTES_PAST_END=0 sends the message on as it came, to raise.
static bool answersDataBytesPastTheEnd() {
    static const bool on = [] {
        const char* v = getenv("IOS32_DATA_BYTES_PAST_END");
        return !(v && v[0] == '0');
    }();
    return on;
}

// Every selector name that some arm of msgSend's block of special cases tests
// for, gathered so the question can be asked once per selector rather than
// once per send. See CachedSel::kSpecialCase; tests/run_tests.py reads the
// block back out of this file and fails the build if an arm names something
// this list does not.
static bool msgSendSpecialName(const char* n) {
    static const char* const kNames[] = {
        "URLsForDirectory:inDomains:",
        "addPersistentStoreWithType:configuration:URL:options:error:",
        "addSubview:",
        "addTarget:action:",
        "addTarget:action:forControlEvents:",
        "affineTransform",
        "arrayForKey:",
        "availableStringEncodings",
        "beginAnimations:context:",
        "bytes",
        "canOpenURL:",
        "center",
        "commitAnimations",
        "compare:options:range:",
        "compare:options:range:locale:",
        "conformsToProtocol:",
        "containerURLForSecurityApplicationGroupIdentifier:",
        "containerWithIdentifier:",
        "defaultContainer",
        "defaultManager",
        "invocationWithMethodSignature:",
        "connectionWithRequest:delegate:",
        "copy",
        "copyWithZone:",
        "dataWithBytesNoCopy:length:",
        "dataWithBytesNoCopy:length:freeWhenDone:",
        "dataWithCapacity:",
        "dataWithLength:",
        "decodeBytesForKey:returnedLength:",
        "decodeBytesWithReturnedLength:",
        "dataSource",
        "delegate",
        "deviceOrientation",
        "makeObjectsPerformSelector:",
        "makeObjectsPerformSelector:withObject:",
        "arrayWithCapacity:",
        "dictionaryWithCapacity:",
        "setWithCapacity:",
        "orderedSetWithCapacity:",
        "stringWithCapacity:",
        "devices",
        "devicesWithMediaType:",
        "defaultDeviceWithMediaType:",
        "dismissModalViewControllerAnimated:",
        "dismissViewControllerAnimated:completion:",
        "deviceInputWithDevice:error:",
        "initWithDevice:error:",
        "addInput:",
        "canAddInput:",
        "fileDescriptor",
        "fileExistsAtPath:",
        "fileExistsAtPath:isDirectory:",
        "attributesOfFileSystemForPath:error:",
        "fileSystemAttributesAtPath:",
        "moveItemAtPath:toPath:error:",
        "moveItemAtURL:toURL:error:",
        "movePath:toPath:handler:",
        "removeFileAtPath:handler:",
        "removeItemAtPath:error:",
        "removeItemAtURL:error:",
        "getArgument:atIndex:",
        "getBytes:maxLength:usedLength:encoding:options:range:remainingRange:",
        "getBytes:range:",
        "getReturnValue:",
        "imageNamed:",
        "imageWithContentsOfFile:",
        "initWithBytesNoCopy:length:",
        "initWithBytesNoCopy:length:encoding:freeWhenDone:",
        "initWithBytesNoCopy:length:freeWhenDone:",
        "initWithCapacity:",
        "initWithCharactersNoCopy:length:freeWhenDone:",
        "initWithCStringNoCopy:length:freeWhenDone:",
        "initWithContentsOfFile:",
        "initWithLength:",
        "initWithName:",
        "persistentContainerWithName:",
        "initWithManager:",
        "initWithRequest:delegate:",
        "initWithRequest:delegate:startImmediately:",
        "insertSubview:aboveSubview:",
        "bringSubviewToFront:",
        "removeFromSuperview",
        "sendSubviewToBack:",
        "initWithRootViewController:",
        "initWithSessionID:displayName:sessionMode:",
        "initWithDomain:type:name:port:",
        "searchForServicesOfType:inDomain:",
        "setBackgroundColor:",
        "setBackgroundView:",
        "setContents:",
        "setImage:",
        "imageWithCGImage:",
        "imageWithCGImage:scale:orientation:",
        "initWithCGImage:",
        "initWithCGImage:scale:orientation:",
        "stop",
        "setAvailable:",
        "publish",
        "publishWithOptions:",
        "resolve",
        "resolveWithTimeout:",
        "startAdvertisingPeer",
        "startBrowsingForPeers",
        "start",
        "initWithServiceType:session:",
        "initWithBrowser:session:",
        "applicationState",
        "viewWithTag:",
        "initWithFrame:",
        "setValue:forKeyPath:",
        "setPlaceholder:",
        "setAffineTransform:",
        "setFrame:",
        "setBounds:",
        "setCenter:",
        "setTransform:",
        "initWithTitle:style:target:action:",
        "initWithImage:style:target:action:",
        "pushViewController:animated:",
        "insertSubview:belowSubview:",
        "instanceMethodForSelector:",
        "interfaceOrientation",
        "leading",
        "lineHeight",
        "ascender",
        "descender",
        "loadNibNamed:owner:options:",
        "makeKeyAndVisible",
        "makeKeyWindow",
        "methodForSelector:",
        "modalViewController",
        "mutableBytes",
        "nibName",
        "objectForKey:",
        "openURL:",
        "orientation",
        "parentViewController",
        "setOrientation:",
        "preferredLanguages",
        "presentModalViewController:animated:",
        "setAuthenticateHandler:",
        "authenticateWithCompletionHandler:",
        "presentViewController:animated:completion:",
        "presentedViewController",
        "rangeOfString:options:range:",
        "rangeOfString:options:range:locale:",
        "registerClass:",
        "unregisterClass:",
        "sendSynchronousRequest:returningResponse:error:",
        "setAnimationDelegate:",
        "setAnimationDidStopSelector:",
        "setAnimationDuration:",
        "setAnimationTransition:forView:cache:",
        "setAnimationWillStartSelector:",
        "setArgument:atIndex:",
        "setDataSource:",
        "setDelegate:",
        "setFrameInterval:",
        "setReturnValue:",
        "sizeToFit",
        "setRootViewController:",
        "setHidden:",
        "setSampleBufferDelegate:queue:",
        "setVideoSettings:",
        "_terminateWithStatus:",
        "terminateWithSuccess",
        "begin",
        "commit",
        "setStatusBarOrientation:",
        "setStatusBarOrientation:animated:",
        "beginGeneratingDeviceOrientationNotifications",
        "endGeneratingDeviceOrientationNotifications",
        "addObserver:selector:name:object:",
        "mergedModelFromBundles:",
        "mergedModelFromBundles:forStoreMetadata:",
        "setContentsScale:",
        "setView:",
        "setSelectedViewController:",
        "startMonitoringSignificantLocationChanges",
        "startUpdatingHeading",
        "startUpdatingLocation",
        "statusBarOrientation",
        "statusBarFrame",
        "setStatusBarHidden:",
        "setStatusBarHidden:animated:",
        "setStatusBarHidden:withAnimation:",
        "setStatusBarStyle:",
        "setStatusBarStyle:animated:",
        "setNeedsStatusBarAppearanceUpdate",
        "stringArrayForKey:",
        "stringByPaddingToLength:withString:startingAtIndex:",
        "subviews",
        "uniqueIdentifier",
        "systemName",
        "fixedCoordinateSpace",
        "supportedInterfaceOrientationsForWindow:",
        "initWithOrderedSet:",
        "initWithOrderedSet:copyItems:",
        "orderedSetWithOrderedSet:",
        "methodReturnLength",
        "methodReturnType",
        "getArgumentTypeAtIndex:",
        "frameLength",
        "signatureWithObjCTypes:",
        "invoke",
        "invokeWithTarget:",
        "userInterfaceIdiom",
        "valueForKey:",
        "model",
        "localizedModel",
        "name",
        "dataWithContentsOfFile:",
        "dataWithContentsOfURL:",
        "dataWithData:",
        "dataWithBytes:length:",
        "initWithContentsOfURL:",
        "initWithData:",
        "initWithBytes:length:",
        "pushNavigationItem:animated:",
        "setObservationInfo:",
        "observationInfo",
        "transform",
    };
    for (const char* s : kNames) if (strcmp(n, s) == 0) return true;
    // Two arms take a family by its prefix -- addSubview: and its spellings,
    // insertSubview: and its own -- so the gate takes them the same way.
    // And a perform for later, whose selector argument the window arm reads
    // (with or without inModes:).
    static const char* const kPrefixes[] = { "addSubview", "insertSubview",
                                             "performSelector:withObject:afterDelay:" };
    for (const char* s : kPrefixes)
        if (strncmp(n, s, strlen(s)) == 0) return true;
    // -[UIDevice orientation] and its neighbours are matched by substring and
    // not by name, so the gate has to be as well.
    return strstr(n, "rientation") != nullptr;
}

// And every name an arm of msgSendBody past that block tests for, for the
// same reason and read back out of the source the same way. See
// CachedSel::kLateCase. A name may be on both lists: the two bits are asked
// by different arms.
static bool msgSendLateName(const char* n) {
    static const char* const kNames[] = {
        "sharedApplication",
        "addObserver:selector:name:object:",
        "addObserverForName:object:queue:usingBlock:",
        "removeObserver:",
        "removeObserver:name:object:",
        "convertRect:fromView:",
        "convertRect:toView:",
        "convertRect:fromWindow:",
        "convertRect:toWindow:",
        "buttonWithType:",
        "numberWithInteger:",
        "methodSignatureForSelector:",
        "instanceMethodSignatureForSelector:",
        "viewWillTransitionToSize:withTransitionCoordinator:",
        "willTransitionToTraitCollection:withTransitionCoordinator:",
        "numberWithLong:",
        "initWithInteger:",
        "initWithLong:",
        "numberWithUnsignedChar:",
        "initWithUnsignedChar:",
        "numberWithLongLong:",
        "initWithLongLong:",
        "URLWithString:",
        "initWithString:",
        "URLWithString:relativeToURL:",
        "initWithString:relativeToURL:",
        "dataWithJSONObject:options:error:",
        "dataDetectorWithTypes:error:",
        "descriptionWithLocale:",
        "valueForKey:",
        "doesNotRecognizeSelector:",
        "pathForResource:ofType:",
        "URLForResource:withExtension:",
        "infoDictionary",
        "objectForInfoDictionaryKey:",
        "classNamed:",
        "load",
        "isLoaded",
        "loadAndReturnError:",
        "preflightAndReturnError:",
        "localizedStringForKey:value:table:",
        "resourcePath",
        "bundlePath",
        "executablePath",
        "bundleURL",
        "resourceURL",
        "executableURL",
        "bundleForClass:",
        "mainBundle",
        "allBundles",
        "bundleWithIdentifier:",
        "imageNamed:",
        "applicationImageNamed:",
        "imageWithContentsOfFile:",
        "initWithContentsOfFile:",
        "initWithFileURL:",
        "loadNibNamed:owner:options:",
        "initWithNibName:bundle:",
        "nibWithNibName:bundle:",
        "storyboardWithName:bundle:",
        "imageNamed:inBundle:compatibleWithTraitCollection:",
        "connectionWithRequest:delegate:",
        "initWithRequest:delegate:",
        "initWithRequest:delegate:startImmediately:",
        "sendAsynchronousRequest:queue:completionHandler:",
        "sendSynchronousRequest:returningResponse:error:",
        "statusCode",
        "localizedDescription",
        "code",
        "setVolume:",
        "setMuted:",
        "setRate:",
        "play",
        "playAtTime:",
        "playImmediatelyAtRate:",
        "contentScaleFactor",
        "topLayoutGuide",
        "bottomLayoutGuide",
        "setObject:forKey:",
        "setObject:forKeyedSubscript:",
        "addObject:",
        "insertObject:atIndex:",
        "replaceObjectAtIndex:withObject:",
        "boundingRectWithSize:options:attributes:context:",
        "drawWithRect:options:attributes:context:",
        "sizeWithAttributes:",
        "drawInRect:withAttributes:",
        "drawAtPoint:withAttributes:",
        "getObjects:range:",
        "getObjects:",
        "getObjects:andKeys:",
        "indexPathWithIndexes:length:",
        "initWithIndexes:length:",
        "getIndexes:",
        "getIndexes:range:",
        "getIndexes:maxCount:inIndexRange:",
        "setLineDash:count:phase:",
        "getLineDash:count:phase:",
        "initWithFormat:arguments:",
        "initWithFormat:locale:arguments:",
        "raise:format:arguments:",
        "predicateWithFormat:",
        "expressionWithFormat:",
        "predicateWithFormat:arguments:",
        "raise:format:",
        "handleFailureInMethod:object:file:lineNumber:description:",
        "handleFailureInFunction:file:lineNumber:description:",
        "insertSubview:atIndex:",
        "detachNewThreadSelector:toTarget:withObject:",
        "initWithTarget:selector:object:",
        "keyWindow",
        "windows",
        "gestureRecognizers",
        "addGestureRecognizer:",
        "removeGestureRecognizer:",
        "exit",
        "scheduleInRunLoop:forMode:",
        "run",
        "runUntilDate:",
        "runMode:beforeDate:",
        "acceptInputForMode:beforeDate:",
        "superview",
        "setActive:error:",
        "setActive:withOptions:error:",
        "setActive:withFlags:error:",
        "sharedInstance",
        "sampleRate",
        "currentHardwareSampleRate",
        "preferredSampleRate",
        "preferredHardwareSampleRate",
        "setPreferredSampleRate:error:",
        "setPreferredHardwareSampleRate:error:",
        "IOBufferDuration",
        "preferredIOBufferDuration",
        "setPreferredIOBufferDuration:error:",
    };
    for (const char* s : kNames) if (strcmp(n, s) == 0) return true;
    // The perform family, which the arms take by prefixes of several lengths;
    // the shortest covers them all.
    static const char* const kPrefixes[] = { "performSelector" };
    for (const char* s : kPrefixes)
        if (strncmp(n, s, strlen(s)) == 0) return true;
    // And the three a nil answer is traced by, matched by substring.
    static const char* const kWithin[] = { "ContentsOfFile", "pathForResource",
                                           "ContentsAtPath" };
    for (const char* s : kWithin)
        if (strstr(n, s) != nullptr) return true;
    return false;
}

// An initialiser whose list or format is read on this side is still the
// allocation's to run, with what was read: +alloc of a class and of its mutable
// twin answer two objects of one look, and each knows which of the two it is to
// make. Made here instead, and mutable for want of knowing, a string of
// -initWithFormat: had a -copy that was another string, and so had the one a
// publisher's list of other games asked for out of a string it had stored and
// never retained: on an iPhone 5 both are the one it stored with a reference
// more, and there that was what it lived by
// (tools/devprobe/cases/fw_same_string.m). Nil for an instance
// of a class of the guest's own, which its callers answer as they did.
static id listMadeByItsAllocation(id allocated, bool guests, const std::vector<id>& objects,
                                  const std::vector<id>* keys) {
    const SEL counted = keys ? @selector(initWithObjects:forKeys:count:) : @selector(initWithObjects:count:);
    if (guests || object_isClass(allocated) || ![allocated respondsToSelector:counted]) return nil;
    return keys ? [(NSDictionary*)allocated initWithObjects:objects.data()
                                                    forKeys:keys->data()
                                                      count:objects.size()]
                : [(NSArray*)allocated initWithObjects:objects.data() count:objects.size()];
}

static id textMadeByItsAllocation(id allocated, bool guests, NSString* text) {
    if (guests || !text || object_isClass(allocated) || ![allocated isKindOfClass:[NSString class]])
        return [text mutableCopy];
    return [(NSString*)allocated initWithString:text];
}

const ObjCBridge::CachedSel& ObjCBridge::cachedSelector(uint32_t guest_sel) {
    auto it = sel_cache_.find(guest_sel);
    if (it != sel_cache_.end()) return it->second;

    CachedSel c;
    std::string name = guestString(guest_sel);
    if (!name.empty()) {
        SEL s = sel_registerName(name.c_str());
        c.sel = (void*)s;
        c.name = sel_getName(s);  // owned by the runtime, so it outlives us
        auto is = [&](const char* s) { return name == s; };
        if (is("dealloc")) c.flags |= CachedSel::kDealloc;
        if (is("allocWithZone:")) c.flags |= CachedSel::kAllocWithZone;
        if (is("countByEnumeratingWithState:objects:count:"))
            c.flags |= CachedSel::kFastEnum;
        if (is("dictionaryWithObjectsAndKeys:") || is("initWithObjectsAndKeys:") ||
            is("arrayWithObjects:") || is("initWithObjects:") ||
            is("setWithObjects:") || is("orderedSetWithObjects:"))
            c.flags |= CachedSel::kVariadicCollection;
        if (is("arrayWithObjects:count:") || is("initWithObjects:count:") ||
            is("setWithObjects:count:") ||
            is("dictionaryWithObjects:forKeys:count:") ||
            is("initWithObjects:forKeys:count:"))
            c.flags |= CachedSel::kCountedCollection;
        for (const PrintfSelector& p : printfSelectors()) {
            if (!is(p.name)) continue;
            c.flags |= CachedSel::kVariadicFormat | (p.buildable ? CachedSel::kFormat : 0);
            c.format_arg = p.format_arg;
            break;
        }
        if (is("systemVersion")) c.flags |= CachedSel::kSystemVersion;
        if (is("interfaceOrientation")) c.flags |= CachedSel::kInterfaceOrientation;
        if (is("bounds") || is("applicationFrame") || is("nativeBounds"))
            c.flags |= CachedSel::kScreenGeometry;
        if (is("scale") || is("nativeScale")) c.flags |= CachedSel::kScreenScale;
        if (is("size")) c.flags |= CachedSel::kScreenModeSize;
        if (is("frame") || is("setFrame:")) c.flags |= CachedSel::kWindowFrame;
        if (is("renderbufferStorage:fromDrawable:"))
            c.flags |= CachedSel::kRenderbufferStorage;
        if (is("locationInView:") || is("previousLocationInView:"))
            c.flags |= CachedSel::kLocationInView;
        if (is("view") || is("loadView")) c.flags |= CachedSel::kControllerView;
        if (is("startRunning")) c.flags |= CachedSel::kStartRunning;
        if (is("initWithTitle:message:delegate:cancelButtonTitle:otherButtonTitles:") ||
            is("initWithTitle:delegate:cancelButtonTitle:destructiveButtonTitle:"
               "otherButtonTitles:") ||
            is("initWithTitle:message:delegate:defaultButton:cancelButton:"
               "otherButtons:"))
            c.flags |= CachedSel::kVariadicButtons;
        if (is("valueWithBytes:objCType:") || is("value:withObjCType:") ||
            is("initWithBytes:objCType:"))
            c.flags |= CachedSel::kValueBytesIn;
        if (is("getValue:") || is("getValue:size:") || is("objCType"))
            c.flags |= CachedSel::kValueBytesOut;
        if (is("new") || is("init")) c.flags |= CachedSel::kBareInit;
        if (is("presentRenderbuffer:")) c.flags |= CachedSel::kPresent;
        if (is("displayLinkWithTarget:selector:"))
            c.flags |= CachedSel::kDisplayLinkMake;
        if (is("setFrameInterval:") || is("setPreferredFramesPerSecond:"))
            c.flags |= CachedSel::kDisplayRate;
        if (c.name && strncmp(c.name, "start", 5) == 0 &&
            (is("startAccelerometerUpdates") ||
             is("startAccelerometerUpdatesToQueue:withHandler:") ||
             is("startGyroUpdates") ||
             is("startGyroUpdatesToQueue:withHandler:") ||
             is("startMagnetometerUpdates") ||
             is("startMagnetometerUpdatesToQueue:withHandler:") ||
             is("startDeviceMotionUpdates") ||
             is("startDeviceMotionUpdatesToQueue:withHandler:") ||
             is("startDeviceMotionUpdatesUsingReferenceFrame:") ||
             is("startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:")))
            c.flags |= CachedSel::kStartMotion;
        if (is("setDelegate:")) c.flags |= CachedSel::kSetsDelegate;
        if (is("setBackgroundImage:forBarMetrics:") ||
            is("setBackgroundImage:forBarPosition:barMetrics:") ||
            is("setBackgroundImage:forToolbarPosition:barMetrics:") ||
            is("setBackgroundImage:") || is("setBarTintColor:") ||
            is("setTintColor:") || is("setBarStyle:") || is("setTranslucent:") ||
            is("setShadowImage:") || is("setTitleTextAttributes:") ||
            is("setLeftBarButtonItem:") || is("setRightBarButtonItem:") ||
            is("setLeftBarButtonItems:") || is("setRightBarButtonItems:") ||
            is("setLeftBarButtonItem:animated:") ||
            is("setRightBarButtonItem:animated:") ||
            is("setBackBarButtonItem:") || is("setItems:") ||
            is("setItems:animated:"))
            c.flags |= CachedSel::kBarLook;
        // Last, because it reads the flags the lines above set.
        if (c.flags || msgSendSpecialName(c.name))
            c.flags |= CachedSel::kSpecialCase;
        // And after it, because these two are not special cases; see their
        // declaration.
        switch (selectorFamily(c.name)) {
            case SelectorFamily::kOwned: c.flags |= CachedSel::kOwnsResult; break;
            case SelectorFamily::kInit: c.flags |= CachedSel::kInitFamily; break;
            case SelectorFamily::kNone: break;
        }
        if (is("alloc") || is("allocWithZone:")) c.flags |= CachedSel::kAllocCall;
        if (retellsResult(c.name)) c.flags |= CachedSel::kRetoldResult;
        // The second word; see its declaration.
        if (msgSendLateName(c.name)) c.more |= CachedSel::kLateCase;
        if (is("retain") || is("release") || is("autorelease") || is("dealloc") ||
            is("drain") || is("retainCount"))
            c.more |= CachedSel::kCountsReference;
        if (selectorHasNamedWidths(c.name)) c.more |= CachedSel::kNamedWidths;
        if (plainContainerName(c.name)) c.more |= CachedSel::kPlainContainerAsk;
        if (is("integerValue") || is("scanInteger:")) c.more |= CachedSel::kGuestNSInteger;
        if (pasteboardSend(c.name) != PasteboardSend::Neither) c.more |= CachedSel::kPasteboardSend;
        if (selectorTakesPath(c.name)) c.more |= CachedSel::kTakesPath;
        if (nilTerminatedName(c.name)) c.more |= CachedSel::kNilTerminated;
        if (is("start") || is("detachNewThreadSelector:toTarget:withObject:") ||
            is("performSelectorInBackground:withObject:") || is("addOperation:") ||
            is("addOperations:waitUntilFinished:"))
            c.more |= CachedSel::kStartsAThread;
    }
    return sel_cache_.emplace(guest_sel, c).first->second;
}

// The launcher's answer for the app it is starting, or empty for the default.
// A landscape app has to be told a landscape screen -- it lays out and
// hit-tests against what it is given -- and only the app's own Info.plist says
// which it is.
// Whether the running guest turns its own scene. Setting the status bar's
// orientation is the era's way of saying so: UIKit did not rotate these apps,
// so an app that wanted landscape drew it that way itself and told the bar to
// follow. Nothing else needs to say it, and every app that does it says it --
// and says it before it asks for the screen, which is what makes the answer
// below possible.
bool g_guest_turns_itself = false;

std::string g_screen_override;

// See objc_bridge.h. Per launch, like the override itself.
bool g_screen_follows_orientation = false;
// And whether that guest is also old enough that -[UIScreen bounds] should go
// on answering upright; see screenBoundsOverride.
bool g_screen_bounds_upright = false;
// The orientation the app's own Info.plist says it launches in, for the apps
// this side leaves upright to turn themselves.
//
// iOS turned the status bar to that orientation before the app's first line
// ran, so it is what the app found when it asked -- and an app that turns its
// own view has to ask, because nothing else tells it. Such an app can poll
// -[UIDevice orientation] every frame and turn to match, and told portrait
// it draws portrait for ever, on a device that starts it landscape.
//
// Set only where the launcher is *not* turning the window: an app whose window
// this side turns has already been dealt with and its answer is unchanged. See
// setGuestDeclaredOrientation, which the launcher calls at boot.
int g_declared_orientation = 0;

int orientationTheGuestStartedIn() {
    return g_declared_orientation ? g_declared_orientation : screenFollowsOrientation() ? 3 : 0;
}

void setGuestDeclaredOrientation(int orientation) {
    g_declared_orientation =
        (orientation >= 1 && orientation <= 4) ? orientation : 0;
}

void setScreenFollowsOrientation(bool follows) {
    g_screen_follows_orientation = follows;
}

bool screenFollowsOrientation() { return g_screen_follows_orientation; }

bool guestSaidLandscape() { return g_guest_turns_itself; }

void keepGuestSaidLandscape(bool said) { g_guest_turns_itself = said; }

bool g_turned_itself_after_all = false;

void guestTurnsItselfAfterAll() {
    unsigned w = 0, h = 0;
    if (sscanf(g_screen_override.c_str(), "%ux%u", &w, &h) == 2 && w > h) {
        // The scale stays with the screen; only its sides swap.
        const size_t at = g_screen_override.find('@');
        const std::string scale =
            at == std::string::npos ? std::string() : g_screen_override.substr(at);
        g_screen_override = std::to_string(h) + "x" + std::to_string(w) + scale;
    }
    g_screen_follows_orientation = false;
    g_screen_bounds_upright = false;
    g_turned_itself_after_all = true;
}

bool guestTurnedItselfAfterAll() { return g_turned_itself_after_all; }

// See objc_bridge.h. An address, compared and never followed.
static std::atomic<const void*> g_upright_view_controller{nullptr};

void keepTheUprightViewOf(const void* controller) {
    g_upright_view_controller.store(controller, std::memory_order_relaxed);
}

bool keepsItsUprightView(const void* controller) {
    return controller &&
           g_upright_view_controller.load(std::memory_order_relaxed) == controller;
}

// See objc_bridge.h. Addresses, compared and never followed.
static std::unordered_map<const void*, const void*> g_adopted_roots;

void noteARootTheLauncherAdopted(const void* window, const void* controller) {
    if (window && controller) g_adopted_roots[window] = controller;
}

void forgetARootTheLauncherAdopted(const void* window) { g_adopted_roots.erase(window); }

const std::unordered_map<const void*, const void*>& rootsTheLauncherAdopted() {
    return g_adopted_roots;
}

bool isARootTheLauncherAdopted(const void* window, const void* controller) {
    const auto it = g_adopted_roots.find(window);
    return controller && it != g_adopted_roots.end() && it->second == controller;
}

// Whether the running app stops its threads by port, for the question below.
// Per launch, like the screen override: one process runs many guests and the
// answer is the app's, not the process's.
static std::atomic<int> g_mach_threads{0};

// Which end the callback slices are counted from; see callSlotTop. Read once,
// because it decides where every guest frame in the process goes and a value
// that changed mid-run would put a later frame inside a live one.
static std::atomic<uint32_t> g_main_frame_floor{0};

void setMainFrameFloor(uint32_t sp) {
    g_main_frame_floor.store(sp, std::memory_order_relaxed);
}

uint32_t mainFrameFloor() { return g_main_frame_floor.load(std::memory_order_relaxed); }

uint32_t callSlotTopLive(uint32_t slot) {
    static const bool up = [] {
        const char* v = getenv("IOS32_SLICESUP");
        return v && *v && strcmp(v, "0") != 0;
    }();
    if (up) return callSlotTopUp(slot);
    // The outermost slice under main()'s frames once UIApplicationMain has
    // been called, so that the two are one stack with no untouched pages
    // between them; see setMainFrameFloor.
    if (slot == 0) {
        if (const uint32_t floor = mainFrameFloor()) return floor;
    }
    return callSlotTop(slot);
}

// IOS32_MACHTHREADS, read once. -1 when it says nothing, and then the app's
// image decides.
static int machThreadsFromEnv() {
    static const int said = [] {
        const char* v = getenv("IOS32_MACHTHREADS");
        if (!v || !*v) return -1;
        return strcmp(v, "0") == 0 ? 0 : 1;
    }();
    return said;
}

// Whether this guest's Mach thread calls answer with real, distinct ports.
//
// Off unless the app's own image carries a collector that stops threads by
// port (stopsThreadsByPort, which the launch asks of the image). A Boehm
// collector -- which is what Mono, and so every Unity app here, brings with
// it -- reads the port back out of each of its thread records and compares it
// with mach_thread_self() to find itself. The constant port makes that
// comparison true for *every* record, which looks harmless and is not: in
// GC_push_all_stacks the record that matches is scanned from the collector's
// own sp, and each record supplies its own stack's top. So a collection pairs
// the sp it is standing on with every registered thread's bound in turn. A
// bound below that sp pushes nothing -- that thread's stack goes unscanned --
// and a bound above it pushes a range running from one stack across whatever
// lies between to the other's top.
//
// The second case is a fault in GC_mark_from. Read out of GC_stack_range_for as
// it returned, the range ran from the main context's sp in callback slice zero
// to the top of a guest thread's stack in the malloc arena, and the walk upward
// from one to the other stopped at the first unmapped page, the end of the
// callback area. Every earlier attempt moved that area and the fault moved with
// it, because the area's end was all the fault ever said. With real ports the
// same collection pushes each worker from the sp thread_get_state reads out of
// its park.
//
// And a guest of that kind cannot run without them. The usual shape is an
// abort: the collector asks thread_get_state for a thread nothing stopped, the
// refusal is a thing Boehm answers only by ABORT, and the app dies inside
// application:didFinishLaunchingWithOptions: with a black screen, or with a
// splash left on the screen because the app behind it is already dead. The
// other does not abort: the app runs on and stops drawing, its main context
// parked and two threads on semaphores nobody posts.
//
// What an app imports does not separate the two kinds -- many more import
// thread_get_state than stop their threads with it -- and turning the ports on
// for everything would hand a stop-the-world to collectors this side has not
// been asked to stop. What does separate them is the collector's own code,
// which is what stopsThreadsByPort reads. So the image decides and nothing
// else. The apps once measured one at a time, and named in a list here by
// bundle identifier, all carry that code, and the rule gives each of them the
// ports; the identifier names the app in the log line below and decides
// nothing.
void setMachThreadsForGuest(const char* bundle_id, bool stops_threads_by_port) {
    g_mach_threads.store(stops_threads_by_port ? 1 : 0, std::memory_order_relaxed);
    // Said, because which way this went decides whether a collector's stop of
    // the world can be answered at all, and nothing else in the log says so.
    if (stops_threads_by_port) {
        NSLog(@"ios32: %s stops its threads by port; its Mach thread calls are "
              @"answered with real ports",
              bundle_id ? bundle_id : "the guest");
    }
}

bool machThreadsHonest() {
    // The variable wins both ways, so a run can be compared against itself.
    const int said = machThreadsFromEnv();
    if (said >= 0) return said != 0;
    return g_mach_threads.load(std::memory_order_relaxed) != 0;
}

namespace {
std::atomic<bool> g_guest_pad{false};
}
void setGuestIsPad(bool pad) { g_guest_pad.store(pad, std::memory_order_relaxed); }
bool guestIsPad() { return g_guest_pad.load(std::memory_order_relaxed); }

// See objc_bridge.h.
bool guestRunsAsPadFor(bool names_pad, bool names_phone, bool host_is_pad) {
    return names_pad && (!names_phone || host_is_pad);
}

std::atomic<const char*> g_guest_machine{kGuestMachine};
const char* guestMachine() { return g_guest_machine.load(std::memory_order_relaxed); }
void setGuestMachine(const char* machine) {
    g_guest_machine.store(machine && *machine ? machine : kGuestMachine,
                          std::memory_order_relaxed);
}

// See objc_bridge.h. Pure but for the switch: the launcher asks it once per
// launch with what the bundle says, and the harness with what it likes.
const char* guestMachineFor(bool as_pad, double sdk, bool supports_568) {
    if (as_pad) return sdk < 4.3 ? "iPad1,1" : sdk < 5.1 ? "iPad2,1" : "iPad3,1";
    // Read each time rather than once: it is asked once a launch.
    const char* v = getenv("IOS32_ERA_MACHINE");
    if (v && strcmp(v, "0") == 0) return kGuestMachine;
    if (sdk < 7.0) return supports_568 ? "iPhone5,1" : "iPhone3,1";
    return kGuestMachine;
}

// See objc_bridge.h. Every machine guestMachineFor can name, and the iPhone 5
// the answers were measured on (iPhone5,2: "N42AP" and "N42").
const GuestBoard* guestBoardFor(const char* machine) {
    static const GuestBoard kBoards[] = {
        {"iPhone3,1", "N90AP", "N90"}, {"iPhone5,1", "N41AP", "N41"},
        {"iPhone5,2", "N42AP", "N42"}, {"iPhone6,1", "N51AP", "N51"},
        {"iPad1,1", "K48AP", "K48"},   {"iPad2,1", "K93AP", "K93"},
        {"iPad3,1", "J1AP", "J1"},
    };
    if (!machine) return nullptr;
    for (const GuestBoard& b : kBoards)
        if (strcmp(b.machine, machine) == 0) return &b;
    return nullptr;
}

// See objc_bridge.h. Two rows.
//
// 9.0.2 is the iPhone 5 the device answers were measured on, every field read
// off it (tools/devprobe, 2026-12-18): it is the row the tests hold the
// answers to. 9.3.5 is the version a guest built before iOS 10 is told (see
// eraSystemVersion): its build, 13G36, and its Darwin, 15.6.0, are the
// release's. Its kernel's date and xnu tag were not read off a device and no
// device of that version is at hand: they are a guess in the right shape, the
// 3248 line after OS X 10.11.6's 3248.60. An app takes the release out of this
// string -- the number after "Version" -- and none was seen to read the rest.
//
// Both kernels are the A6's, RELEASE_ARM_S5L8950X, whatever machine is named:
// the hardware is the iPhone 5's (see kGuestCpuType).
const GuestRelease* guestReleaseFor(const char* version) {
    static const GuestRelease kReleases[] = {
        {"9.0.2", "13A452", "15.0.0",
         "Darwin Kernel Version 15.0.0: Thu Aug 20 13:11:13 PDT 2015; "
         "root:xnu-3248.1.3~1/RELEASE_ARM_S5L8950X"},
        {"9.3.5", "13G36", "15.6.0",
         "Darwin Kernel Version 15.6.0: Mon Aug  1 19:42:18 PDT 2016; "
         "root:xnu-3248.61.1~1/RELEASE_ARM_S5L8950X"},
    };
    if (!version) return nullptr;
    for (const GuestRelease& r : kReleases)
        if (strcmp(r.version, version) == 0) return &r;
    return nullptr;
}

const GuestRelease* guestRelease() { return guestReleaseFor(systemVersionOverride()); }

// See objc_bridge.h. The era's is read off an iPhone 5 with iOS 9 (tools/devprobe,
// fw_web_agent), whose engine every iOS 9 names; an iPad's differs in the two words
// for the device. WebKit has written the engine and the build of today's ever since
// iOS 11.3, and no system past 18.7.
std::string webUserAgentFor(const char* told_version, const char* host_version, bool pad) {
    std::string system = told_version ? told_version : host_version ? host_version : "";
    std::string engine = "605.1.15", build = "15E148";
    if (told_version) {
        const GuestRelease* const row = guestReleaseFor(told_version);
        engine = "601.1.46";
        build = row ? row->build : "13G36";
    } else if (atoi(system.c_str()) > 18) {
        system = "18.7";
    }
    std::replace(system.begin(), system.end(), '.', '_');
    return std::string("Mozilla/5.0 (") + (pad ? "iPad; CPU OS " : "iPhone; CPU iPhone OS ") + system +
           " like Mac OS X) AppleWebKit/" + engine + " (KHTML, like Gecko) Mobile/" + build;
}

void setScreenOverride(const std::string& spec) {
    g_screen_override = spec;
    // Per launch, like the override itself: whether the guest turns its own
    // scene is the running app's answer and must not outlive it.
    g_guest_turns_itself = false;
    g_screen_follows_orientation = false;
    g_screen_bounds_upright = false;
    g_turned_itself_after_all = false;
    g_upright_view_controller.store(nullptr, std::memory_order_relaxed);
    g_adopted_roots.clear();
    // Per launch as well: the next app declares its own, or none.
    g_declared_orientation = 0;
    // And a turn decided for the screen before this one is not this one's. A
    // decision that changes the screen says its turn after this call.
    forgetTheTurnOnItsWay();
}

void setScreenBoundsUpright(bool upright) { g_screen_bounds_upright = upright; }

bool screenBoundsUpright() { return g_screen_bounds_upright; }

// See objc_bridge.h. Atomic because a guest thread asks while it reads a URL.
namespace {
std::atomic<bool> g_file_urls_name_localhost{false};
}
void setFileURLsNameLocalhost(bool on) {
    g_file_urls_name_localhost.store(on, std::memory_order_relaxed);
}
bool fileURLsNameLocalhost() {
    return g_file_urls_name_localhost.load(std::memory_order_relaxed);
}

// See objc_bridge.h. Atomic because every context that signals asks.
namespace {
std::atomic<bool> g_single_core_era{false};
}
void setGuestSingleCoreEra(bool on) {
    g_single_core_era.store(on, std::memory_order_relaxed);
}
bool guestSingleCoreEra() {
    return g_single_core_era.load(std::memory_order_relaxed);
}

// See objc_bridge.h. Atomic because the renderer's thread asks.
namespace {
std::atomic<double> g_guest_linked_sdk{0.0};
}
void setGuestLinkedSdk(double sdk) {
    g_guest_linked_sdk.store(sdk, std::memory_order_relaxed);
}
double guestLinkedSdkTold() {
    return g_guest_linked_sdk.load(std::memory_order_relaxed);
}

// See objc_bridge.h.
float eaglDefaultScale(bool overrides_draw_rect, double linked_sdk, float told_scale) {
    if (!overrides_draw_rect || linked_sdk < 4.0 || !(told_scale > 1.0f)) return 1.0f;
    return told_scale;
}

// The scale the guest's screen answers, as -[UIScreen scale] is answered: 2
// unless the screen's spec names another, and 0 where no screen is told at all.
static float toldScreenScale() {
    const char* spec = screenOverride();
    if (!spec) return 0.0f;
    if (const char* at = strchr(spec, '@')) return static_cast<float>(atof(at + 1));
    return 2.0f;
}

// See objc_bridge.h.
bool pictureFileFor(const char* file, bool by_name, float told_scale, double linked_sdk, const char* device,
                    bool (*there)(const std::string&), PictureFile& found) {
    if (!file || (told_scale != 1.0f && told_scale != 2.0f)) return false;
    // The name apart: "dir/Board", and ".png", which UIKit adds where there is none.
    std::string stem(file), ending = ".png";
    const size_t slash = stem.rfind('/'), dot = stem.rfind('.');
    if (dot != std::string::npos && (slash == std::string::npos || dot > slash)) {
        ending = stem.substr(dot);
        stem.erase(dot);
    }
    const auto ends = [](const std::string& s, const char* with) {
        const size_t n = strlen(with);
        return s.size() > n && s.compare(s.size() - n, n, with) == 0;
    };
    const std::string whole = stem + ending;
    for (const char* named : {"~ipad", "~iphone"})
        if (ends(stem, named)) stem.erase(stem.size() - strlen(named));
    if (ends(stem, "@2x") || ends(stem, "@3x")) {
        if (told_scale != 1.0f || linked_sdk >= 4.0 || ends(stem, "@3x") || !there(whole)) return false;
        found = {whole, 1.0f};
        return true;
    }
    const auto at = [&](int scale) {
        const std::string sized = scale == 1 ? stem : stem + "@" + std::to_string(scale) + "x";
        for (const std::string& f : {sized + device + ending, sized + ending})
            if (there(f)) {
                found = {f, static_cast<float>(scale)};
                return true;
            }
        return false;
    };
    const bool for_three = at(3);
    if (told_scale == 2.0f) {
        if (!for_three) return false;
        if (at(2)) return true;
        return !(by_name && linked_sdk >= 8.0) && at(1);
    }
    if (!for_three && !at(2)) return false;
    return at(1) || at(2);
}

bool guestPictureFile(const char* file, bool by_name, PictureFile& found) {
#if TARGET_OS_IPHONE
    static const char* const device =
        UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? "~ipad" : "~iphone";
#else
    const char* const device = "~iphone";
#endif
    return pictureFileFor(file, by_name, toldScreenScale(), guestLinkedSdkTold(), device,
                          [](const std::string& f) { return access(f.c_str(), F_OK) == 0; }, found);
}

#if TARGET_OS_IPHONE
// What the told screen says of itself where UIKit chooses a picture by traits, for
// a name that is no single file: a catalog's, or one with no plain file. Nil,
// which is the host's screen, where it is told no scale of its own.
static UITraitCollection* toldScreenTraits() {
    const float told = toldScreenScale();
    if (told != 1.0f && told != 2.0f) return nil;
    return [UITraitCollection traitCollectionWithTraitsFromCollections:@[
        UIScreen.mainScreen.traitCollection, [UITraitCollection traitCollectionWithDisplayScale:told]
    ]];
}

// The picture pictureFileFor chose, as itself: UIKit looks for no other file of
// one it is given the bytes of. Into `receiver` where the guest is making it.
static UIImage* pictureOutOf(const PictureFile& chosen, UIImage* receiver) {
    NSData* bytes = [NSData dataWithContentsOfFile:@(chosen.file.c_str()) options:NSDataReadingMappedIfSafe error:nil];
    return receiver ? [receiver initWithData:bytes scale:chosen.scale] : [UIImage imageWithData:bytes scale:chosen.scale];
}
#endif

float guestDrawRectViewScale() {
    // Read each time rather than once: it is asked as storage is made and as
    // a view is asked its scale, a few times a launch.
    const char* v = getenv("IOS32_DRAWRECT_SCALE");
    if (v && strcmp(v, "0") == 0) return 1.0f;
    return eaglDefaultScale(true, guestLinkedSdkTold(), toldScreenScale());
}

// See objc_bridge.h.
namespace {
std::atomic<bool> g_canonical_unit_era{false};
}
void setGuestCanonicalUnitEra(bool on) {
    g_canonical_unit_era.store(on, std::memory_order_relaxed);
}
bool guestCanonicalUnitEra() {
    return g_canonical_unit_era.load(std::memory_order_relaxed);
}

// See objc_bridge.h. The surface's spec turned back over, and only for a guest
// the launcher turned whose own link date says iOS would still have answered
// the portrait rectangle.
const char* screenBoundsOverride() {
    const char* spec = screenOverride();
    if (!spec || !g_screen_bounds_upright) return spec;
    unsigned w = 0, h = 0;
    if (sscanf(spec, "%ux%u", &w, &h) != 2 || w <= h) return spec;
    // Static, because the caller is handed a pointer and the string has to
    // outlive the call; built again only when the spec it came from changes,
    // which is once a session. A guest asks for its screen on every layout.
    static std::string from, upright;
    if (from != spec) {
        from = spec;
        upright = std::to_string(h) + "x" + std::to_string(w);
        // The scale rides on the same string and belongs to the display, not
        // to which way up it is: "320x480@2" keeps its @2.
        if (const char* at = strchr(spec, '@')) upright += at;
    }
    return upright.c_str();
}

// See objc_bridge.h. The hook is the launcher's; a host without one -- the
// bench, the tests -- still runs the guest, it just has nothing to turn.
void (*g_orientation_hook)(int) = nullptr;

void setGuestOrientationHook(void (*hook)(int)) { g_orientation_hook = hook; }

// See objc_bridge.h. Said once a session whether or not anyone is listening,
// because the log is the only record m32run and the tests keep -- and said
// before the hook, so that the line is there even if stopping is what goes
// wrong.
void (*g_exited_hook)(int) = nullptr;

void setGuestExitedHook(void (*hook)(int)) { g_exited_hook = hook; }

// See objc_bridge.h. Both are the main thread's alone.
void (*g_left_hook)() = nullptr;
bool g_exits_on_suspend = false;
void setGuestLeftHook(void (*hook)()) { g_left_hook = hook; }
void (*guestLeftHook())() { return g_left_hook; }
void setGuestExitsOnSuspend(bool exits) { g_exits_on_suspend = exits; }
bool guestExitsOnSuspend() { return g_exits_on_suspend; }

void noteGuestExited(int status) {
    // Once a session, not once a process. One launcher runs guest after
    // guest, and this was `static int said` -- so only the first exit() the
    // process ever saw ended its session. A later guest's exit(0) from its
    // display link was logged as a failed callback and nothing more: the app
    // ran on past its own exit, a touch reached it and faulted, and the
    // launcher went down in the stop that followed.
    static uint64_t said_in = 0;
    if (said_in == bridgeGeneration()) return;
    said_in = bridgeGeneration();
    NSLog(@"ios32: the guest called exit(%d); ending the session, because that "
          @"is what exit does on a device", status);
    // Before the hook, which stops the session: a profile that is being kept
    // is being kept for this, and the last periodic snapshot is up to a
    // hundred million instructions stale. See dumpProfileNow.
    dumpProfileNow();
    if (!g_exited_hook) return;
    // And the guest stops here, before the stop is queued: the hook hands it
    // to the main queue, and the main thread may be inside a guest callback
    // that will not return while the guest runs on. See noteGuestQuit. Only
    // with a hook: a host without one carries on as it did, as the header
    // says.
    if (ObjCBridge* b = ObjCBridge::live()) b->noteGuestQuit();
    g_exited_hook(status);
}

// See objc_bridge.h. Null for a host with no chrome of its own to settle.
void (*g_chrome_hook)() = nullptr;

void setGuestChromeHook(void (*hook)()) { g_chrome_hook = hook; }

// See objc_bridge.h. Null for a host with no status bar of its own to follow
// the guest's.
void (*g_status_bar_hook)(bool shows) = nullptr;

void setGuestStatusBarHook(void (*hook)(bool shows)) { g_status_bar_hook = hook; }

// See objc_bridge.h. False until the launcher says otherwise, which a host
// without a bar of its own never does.
std::atomic<bool> g_host_bar_follows{false};

void setHostBarFollowsTheGuest(bool follows) {
    g_host_bar_follows.store(follows, std::memory_order_release);
}

bool hostBarFollowsTheGuest() { return g_host_bar_follows.load(std::memory_order_acquire); }

// See objc_bridge.h. Null for a host that puts nothing up while a guest
// launches.
void (*g_runs_in_launch_hook)() = nullptr;

void setGuestRunsInLaunchHook(void (*hook)()) { g_runs_in_launch_hook = hook; }

// See objc_bridge.h. Null for a host that places no windows of its own.
void (*g_window_shown_hook)(void* window) = nullptr;

void setGuestWindowShownHook(void (*hook)(void* window)) { g_window_shown_hook = hook; }

// See objc_bridge.h. Null for a host that turns no controller's view.
void (*g_controller_view_in_window_hook)(void* window, void* controller) = nullptr;
void (*g_view_taken_out_hook)(void* window) = nullptr;
void setGuestViewTakenOutHook(void (*hook)(void* window)) { g_view_taken_out_hook = hook; }
void (*g_page_hook)(void* page, void* presenter, bool up) = nullptr;
void setGuestPageHook(void (*hook)(void* page, void* presenter, bool up)) { g_page_hook = hook; }

void setGuestControllerViewInWindowHook(void (*hook)(void* window, void* controller)) {
    g_controller_view_in_window_hook = hook;
}

// See objc_bridge.h. Null for a host that places no windows of its own.
void (*g_upright_window_hook)(void* window) = nullptr;

void setGuestUprightWindowHook(void (*hook)(void* window)) { g_upright_window_hook = hook; }

namespace {
void (*g_root_let_go_hook)() = nullptr;
}
void setGuestRootLetGoHook(void (*hook)()) { g_root_let_go_hook = hook; }

// Whether the guest turns its own scene -- which a guest handed a landscape
// screen does not, whatever it does to the status bar.
//
// Unity sets the bar to landscape immediately after asking for the bounds,
// which is the same statement a game of 2010 makes and means the opposite
// thing: the 2010 game is announcing a turn it is about to perform itself,
// and Unity is agreeing with a screen it has just been told about. Read as
// the first, its window is turned a second time -- a 568x320 window rotated
// into a 190x338 slot, which is the guest's own picture on its side with the
// aspect ratio inverted. See setScreenFollowsOrientation.
bool guestTurnsItsOwnScene() {
    return g_guest_turns_itself && !g_screen_follows_orientation;
}

// The last orientation the guest said it was drawing for, kept because it is
// the answer to a question the guest itself asks later; see the -[UIDevice
// orientation] intercept. Zero until it says.
int g_guest_orientation = 0;

// What a turn of the device after the launch left the guest told: the
// orientation a turn UIKit would have made turned the status bar to, and the
// device's own where only the device was told (see noteTheGuestWasTurnedTo).
// Zero until a turn. The clock says which of the guest's word and a turn came
// last, which is the answer: the status bar was one thing, and the guest's
// -setStatusBarOrientation: and UIKit's turn both wrote it. Main thread for
// the turns; the guest's word comes from whichever thread it said it on.
int g_followed_orientation = 0;
int g_device_turned_to = 0;
// What the guest set its device to where that is no way to hold it upright: a
// UIDeviceOrientation, unknown or face up or down. Below nought for none.
int g_device_lies = -1;
std::atomic<uint64_t> g_turn_clock{0};
std::atomic<uint64_t> g_said_at{0};
std::atomic<uint64_t> g_followed_at{0};

// See objc_bridge.h. The session's, not the process's: a launch starts with
// nothing said, and nothing turned.
void forgetWhatTheLastGuestSaid() {
    g_guest_orientation = 0;
    g_followed_orientation = 0;
    g_device_turned_to = 0;
    g_device_lies = -1;
    g_said_at.store(0);
    g_followed_at.store(0);
}

void noteTheGuestWasTurnedTo(int orientation) {
    if (orientation < 1 || orientation > 4) return;
    g_followed_orientation = orientation;
    g_followed_at.store(++g_turn_clock);
}

// See the declarations.
bool theGuestsWordStands() { return g_guest_orientation && g_said_at.load() > g_followed_at.load(); }
uint64_t turnsOfTheGuestSoFar() { return g_followed_at.load(); }

void noteTheDeviceWasTurnedTo(int orientation) {
    if (orientation < 1 || orientation > 4) return;
    g_device_turned_to = orientation;
    g_device_lies = -1;
}

// See the declarations.
void noteTheDeviceWasSetTo(int device) {
    if (device >= 1 && device <= 4) noteTheDeviceWasTurnedTo(device);
    else if (device >= 0) g_device_lies = device;
}
int deviceToldAsItIs() {
    if (g_device_lies >= 0) return g_device_lies;
    const int told = deviceOrientationTold();
    return told >= 1 && told <= 4 ? told : 1;
}

// Null for a host that turns no guest.
bool (*g_device_set_hook)(int device) = nullptr;
void setGuestDeviceSetHook(bool (*hook)(int device)) { g_device_set_hook = hook; }

// An iPhone 5 answers the setter and the key alike, for every app (fw.device.told.method).
bool setsTheDevice(void* receiver, const char* sent, long to) {
    if (!receiver || !sent || strcmp(sent, "setOrientation:") != 0) return false;
    Class const device = objc_getClass("UIDevice");
    if (!device || !classDescendsFrom((const void*)object_getClass((id)receiver), device)) return false;
    [(id)receiver setValue:@(to) forKey:@"orientation"];
    return true;
}

// The device's own where it was turned, and otherwise the interface's: an
// app pinned against the device is answered the way its world is shown.
int deviceOrientationToldFor(int scene) {
    if (g_device_turned_to) return g_device_turned_to;
    return interfaceOrientationTold(scene);
}

int deviceOrientationTold() { return deviceOrientationToldFor(sceneInterfaceOrientation()); }

// See objc_bridge.h. The scale stays with the screen; only its sides swap.
bool giveTheGuestTheScreenOf(int orientation, bool bounds_upright) {
    if (orientation < 1 || orientation > 4) return false;
    unsigned w = 0, h = 0;
    if (sscanf(g_screen_override.c_str(), "%ux%u", &w, &h) != 2 || !w || !h) return false;
    const bool wide = orientation == 3 || orientation == 4;
    const bool swap = wide != (w > h);
    if (swap) {
        const size_t at = g_screen_override.find('@');
        const std::string scale =
            at == std::string::npos ? std::string() : g_screen_override.substr(at);
        g_screen_override = std::to_string(h) + "x" + std::to_string(w) + scale;
    }
    g_screen_follows_orientation = true;
    g_screen_bounds_upright = bounds_upright;
    return swap;
}

// The landscape the launcher has decided to turn the host to, from the moment
// it decides until the scene is seen in it. Zero otherwise.
//
// The launcher decides that an app is one a person held sideways while the
// app is inside -makeKeyAndVisible, and the turn it asks the host for is
// queued: it runs when the launch callback has returned, and the scene
// arrives some time after that. UIKit of the app's day made that turn inside
// the send, so everything the callback asked afterwards was answered
// landscape. Here the scene is still upright for the rest of the callback,
// and it is the scene that answers: a controller's -interfaceOrientation
// through UIKit, and the status bar's and the device's below the guest's own
// word and its plist, of which such an app has neither. A guest can ask its
// root controller which way up it is a few lines after showing its window
// and hand the answer to a social SDK, which sets the status bar to it
// before putting up its first panel; answered 1, the SDK set the bar upright,
// which was heard as the guest saying it draws upright, and the host was
// turned back.
//
// So the decision is kept here and is the scene's answer ahead of the scene.
// It is not the guest's statement and is not kept as one: g_guest_orientation
// is still only what the guest set, and what the guest sets is heard as it
// always was.
std::atomic<int> g_turn_on_its_way{0};
// Said once a decision, so that a log shows the early answer was given.
std::atomic<bool> g_turn_on_its_way_told{false};

// IOS32_SIDEWAYS_ANSWERED_EARLY=0: nothing is kept, and the scene answers
// when it gets there, as before.
static bool sidewaysAnsweredEarly() {
    static const bool on = [] {
        const char* v = getenv("IOS32_SIDEWAYS_ANSWERED_EARLY");
        return !(v && *v == '0');
    }();
    return on;
}

void forgetTheTurnOnItsWay() {
    g_turn_on_its_way.store(0);
    g_turn_on_its_way_told.store(false);
}

void noteTheHostIsBeingTurnedTo(int orientation) {
    if (!sidewaysAnsweredEarly()) return;
    // The two landscapes, which are the only turns decided this way.
    if (orientation != 3 && orientation != 4) return;
    g_turn_on_its_way_told.store(false);
    g_turn_on_its_way.store(orientation);
}

bool aTurnOfTheHostWasSaid() { return g_turn_on_its_way.load(std::memory_order_relaxed) != 0; }

bool aTurnOfTheHostIsAwaited(int scene) {
    const int to = g_turn_on_its_way.load();
    if (!to) return false;
    if (scene != to) return true;
    // Landed. From here the scene answers, as it did.
    forgetTheTurnOnItsWay();
    NSLog(@"ios32: the host's turn to orientation %d has landed; the scene answers "
          @"for itself from here", to);
    return false;
}

int orientationOfTheTurnOnItsWay(int scene) {
    if (!aTurnOfTheHostIsAwaited(scene)) return 0;
    const int to = g_turn_on_its_way.load();
    if (to && !g_turn_on_its_way_told.exchange(true)) {
        NSLog(@"ios32: the guest asks which way up it is while the host's turn to "
              @"orientation %d is on its way (the scene is in %d); it is answered "
              @"%d, as UIKit had turned it by then",
              to, scene, to);
    }
    return to;
}

void noteGuestOrientation(int orientation) {
    // What it said last, before this call overwrites it. Zero until it has
    // said anything, which is what separates a guest starting up from a guest
    // changing its mind. See the screen below.
    const int was = g_guest_orientation;
    // 3 and 4 are the two landscapes. A guest that sets the bar upright is
    // saying the opposite of what this is looking for.
    g_guest_turns_itself = orientation == 3 || orientation == 4;
    // 1..4 are the four UIInterfaceOrientation values, spelled as numbers
    // because this half of the file is built for a host with no UIKit in it.
    if (orientation >= 1 && orientation <= 4) {
        g_guest_orientation = orientation;
        g_said_at.store(++g_turn_clock);
    }
    // A turn the launcher decided and the guest now speaks against is not
    // answered ahead of the scene any more: the guest's word is heard below,
    // as it always was, and where that turns the host the scene says so
    // itself. A guest that repeats the landscape it was answered changes
    // nothing here.
    if (orientation >= 1 && orientation <= 4) {
        const int to = g_turn_on_its_way.load();
        if (to && to != orientation) {
            forgetTheTurnOnItsWay();
            NSLog(@"ios32: the guest set the bar to orientation %d while the host's "
                  @"turn to %d was on its way; its own word is the answer from here",
                  orientation, to);
        }
    }
    // An app whose window the launcher leaves alone is drawing into the screen
    // it was told about -- see setScreenFollowsOrientation -- so a guest that
    // turns half way through has to be told a different screen, or it goes on
    // drawing into the shape it had.
    //
    // A guest that carries several games of its own is the case. It is
    // landscape and is told 480x320; starting one of the games it carries sets
    // the bar upright, and that game then builds a 320x480 projection and puts it
    // through a 480x320 viewport, because 480x320 is still the size of the
    // layer this side gave it. The picture came up stretched half as wide again
    // and squashed to two thirds the height, inside a strip across the middle
    // of an upright screen.
    //
    // Only a change of mind, never the first statement: at launch the screen
    // has already been decided from the bundle and from the controller's own
    // answer to -shouldAutorotateToInterfaceOrientation:, and that decision is
    // better informed than this one line. See reconsiderGuestRotation.
    if (was && was != orientation && g_screen_follows_orientation &&
        orientation >= 1 && orientation <= 4) {
        unsigned w = 0, h = 0;
        if (sscanf(g_screen_override.c_str(), "%ux%u", &w, &h) == 2 && w && h) {
            const bool wants_wide = orientation == 3 || orientation == 4;
            if (wants_wide != (w > h)) {
                g_screen_override =
                    std::to_string(h) + "x" + std::to_string(w);
                NSLog(@"ios32: the guest turned from %d to %d half way "
                      @"through; its screen turns with it, %ux%u -> %s",
                      was, orientation, w, h, g_screen_override.c_str());
            }
        }
    }
    if (g_orientation_hook) g_orientation_hook(orientation);
}

// Which way up the guest's own views are, which is not always which way the
// device is being held: the launcher pins a guest and turns its window instead,
// so the scene can be upright while the guest draws on its side. The guest's
// own declaration wins where it has made one, because it is the guest that is
// asking.
int interfaceOrientationTold(int scene) {
    // The later of the guest's word and a turn of the device it was told,
    // since either wrote the one status bar. See g_followed_orientation.
    if (g_followed_orientation &&
        (!g_guest_orientation || g_followed_at.load() > g_said_at.load()))
        return g_followed_orientation;
    if (g_guest_orientation) return g_guest_orientation;
    // Then what the bundle declared, which is the answer iOS had already given
    // this app before it ran. Below the guest's own statement, because a guest
    // that has said something has said it about now; above the scene, which
    // belongs to the launcher and is upright whatever the guest is drawing.
    // A landscape, that is: upright is where the bar of an app that names
    // nothing begins, and a turn decided since is later than that.
    const bool starts_sideways = g_declared_orientation > 2;
    if (starts_sideways) return g_declared_orientation;
    // Then the landscape the launcher has decided to turn the host to and the
    // scene has not reached yet: the scene's answer, ahead of the scene. See
    // g_turn_on_its_way.
    if (const int to = orientationOfTheTurnOnItsWay(scene)) return to;
    if (g_declared_orientation) return g_declared_orientation;
    return scene < 0 ? 1 : scene;  // UIInterfaceOrientationPortrait
}

// See objc_bridge.h.
int sceneInterfaceOrientation() {
#if TARGET_OS_IPHONE
    for (UIScene* sc in UIApplication.sharedApplication.connectedScenes) {
        if ([sc isKindOfClass:[UIWindowScene class]]) {
            return (int)((UIWindowScene*)sc).interfaceOrientation;
        }
    }
#endif
    return -1;
}

int hostInterfaceOrientation() { return interfaceOrientationTold(sceneInterfaceOrientation()); }

// See objc_bridge.h. The scene in front where there are several, as
// adoptWindowOnScreen chooses the one a guest's windows go onto.
bool hostSceneSize(double* width, double* height) {
#if TARGET_OS_IPHONE
    UIWindowScene* host = nil;
    for (UIScene* sc in UIApplication.sharedApplication.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        if (!host || sc.activationState == UISceneActivationStateForegroundActive)
            host = (UIWindowScene*)sc;
        if (sc.activationState == UISceneActivationStateForegroundActive) break;
    }
    const CGSize size = host ? host.coordinateSpace.bounds.size : CGSizeZero;
    if (size.width <= 0 || size.height <= 0) return false;
    *width = size.width;
    *height = size.height;
    return true;
#else
    (void)width;
    (void)height;
    return false;
#endif
}

const char* screenOverride() {
    // The environment still wins, so a debugging session can ask for anything.
    static const char* forced = [] () -> const char* {
        const char* v = getenv("IOS32_SCREEN");
        if (!v) return nullptr;
        if (!strcmp(v, "off") || !strcmp(v, "0")) return "";
        return v;
    }();
    if (forced) return *forced ? forced : nullptr;
    if (!g_screen_override.empty()) {
        // Upright, for a guest that turns its own scene.
        //
        // These apps were written for one screen and it was always the same
        // way up: `[UIScreen mainScreen].bounds` was 320x480 whatever the app
        // was doing, and a landscape app laid its world out in those numbers
        // and rotated the result itself. Handing such an app the long side
        // first means it lays a 320-wide world across a 480-wide framebuffer
        // and turns it into the short one: a title screen a quarter turn out
        // and two thirds of the way across.
        //
        // The launcher still turns the *host* the way the app asked; what
        // changes here is only the rectangle the app is told it has. See
        // GuestChrome.resting, which turns the window back.
        // Asked through the one function that decides it, which already
        // excludes a guest whose screen follows its orientation: such an app
        // was handed the landscape rectangle because it is going to believe
        // it, and flipping the answer upright undoes the whole point.
        if (guestTurnsItsOwnScene()) {
            static std::string upright;
            unsigned w = 0, h = 0;
            if (sscanf(g_screen_override.c_str(), "%ux%u", &w, &h) == 2 && w > h) {
                upright = std::to_string(h) + "x" + std::to_string(w);
                return upright.c_str();
            }
        }
        return g_screen_override.c_str();
    }
    return "320x480";
}

// The system version this guest is told about, empty for the host's own.
std::string g_system_version_override;

void setSystemVersionOverride(const std::string& version) {
    g_system_version_override = version;
}

const char* systemVersionOverride() {
    static const char* forced = [] () -> const char* {
        const char* v = getenv("IOS32_OSVERSION");
        if (!v) return nullptr;
        if (!strcmp(v, "off") || !strcmp(v, "0")) return "";
        return v;
    }();
    if (forced) return *forced ? forced : nullptr;
    if (!g_system_version_override.empty()) return g_system_version_override.c_str();
    if (ObjCBridge* b = ObjCBridge::live()) return b->eraSystemVersion();
    return nullptr;
}

// See objc_bridge.h. The major is the first run of digits, as in every
// spelling systemVersionOverride answers ("9.3.5", "4.3").
bool systemNameIsTheEras(const char* told_version) {
    return told_version && *told_version && atoi(told_version) < 10;
}

// See objc_bridge.h. The two lines are where the device's answers change;
// each is inferred between the two SDKs measured either side of it.
FontLineAnswer fontLineAnswerFor(double linked_sdk) {
    if (linked_sdk < 7.0) return FontLineAnswer::kTheEras;
    if (linked_sdk < 9.0) return FontLineAnswer::kLeadingIsTheLineHeight;
    return FontLineAnswer::kTheHosts;
}

// See objc_bridge.h. A part a hair over a whole number -- 6.00001 for
// Hiragino's gap at 12 points, where the device's own arithmetic had 6 -- is
// that number, and a gap of none adds none.
static double wholePointsUp(double v) { return std::max(0.0, std::ceil(v - 1.0 / 1024.0)); }

double eraFontLineHeight(const EraFont& font) {
    return wholePointsUp(font.ascender) + wholePointsUp(-font.descender) + wholePointsUp(font.line_gap);
}

double eraTextLine(const EraFont& font) { return wholePointsUp(font.ascender) + wholePointsUp(-font.descender); }

int eraLinesWithin(const EraFont& font, double height) {
    const double line = eraTextLine(font);
    if (line <= 0) return 1;
    const double below = height - wholePointsUp(font.ascender) + wholePointsUp(font.line_gap);
    return static_cast<int>(std::min(std::max(0.0, std::floor(below / line + 1.0 / 1024.0)), 1e6)) + 1;
}

EraFont eraFont(const char* name, double size, const EraFont& todays) {
    if (!name) return todays;
    const auto is = [name](const char* family) {
        const size_t n = strlen(family);
        return strncmp(name, family, n) == 0 && (name[n] == '\0' || name[n] == '-');
    };
    // The parts are the faces' own, in 2048ths of the size.
    if (name[0] == '.' || is("Helvetica"))
        return {1577 * size / 2048 + wholePointsUp(0.15 * size), -471 * size / 2048, 0};
    if (is("Courier")) return {1705 * size / 2048, -615 * size / 2048, 0};
    return todays;
}

// What the guest would have called itself on a phone.
//
// CFNetwork's own shape: the app's name and version, then the CFNetwork and
// Darwin versions of the machine it is running on. The last two are this
// machine's, because they are true -- what was wrong was only the first, which
// named the launcher.
// The guest's own bundle, made on first use. Rooted at the app's staged
// directory rather than at the launcher's, which is what keeps one guest's
// resources from answering another's lookups.
void* ObjCBridge::guestBundle() {
    if (guest_bundle_ || guest_bundle_path_.empty()) return guest_bundle_;
    NSString* p = [NSString stringWithUTF8String:guest_bundle_path_.c_str()];
    guest_bundle_ = (void*)[[NSBundle alloc] initWithPath:p];
    NSLog(@"ios32: guest bundle is %@, resources from %@", p,
          guestLproj() ?: @"the bundle root");
    return guest_bundle_;
}

// See objc_bridge.h. The CoreFoundation twin of the bundle above.
//
// At the real path, as the NSBundle is: CF keeps one bundle per directory,
// and a bundle opened through the short link while one for the real path is
// alive -- the NSBundle's, or the launcher's own from reading the app -- is
// that one, real URL and all. Where the guest is told its bundle is, CF's
// spelling included, is the bridge's to say; see _CFBundleCopyBundleURL.
void* ObjCBridge::guestCFBundle() {
    if (guest_cf_bundle_ || guest_bundle_path_.empty()) return guest_cf_bundle_;
    NSURL* url = [NSURL fileURLWithPath:@(guest_bundle_path_.c_str())
                            isDirectory:YES];
    guest_cf_bundle_ = (void*)CFBundleCreate(kCFAllocatorDefault,
                                             (__bridge CFURLRef)url);
    return guest_cf_bundle_;
}

// See the header. The file, folded for the guest's device by
// ios32InfoForDevice, with what CFBundle itself adds to a bundle's dictionary
// -- where the file is, the version as a number -- carried over from the
// host's: keys the host's dictionary has that no key of the file, suffixed or
// not, accounts for.
//
// Where the file is, is said here whatever the host's says. The CFBundle of
// the systems these guests ran on put CFBundleInfoPlistURL in every bundle's
// dictionary: a URL, "Info.plist" relative to the bundle's own. Today's
// leaves it out, and a guest that finds its container from it -- a device
// fingerprint that takes the URL's path apart at each '/' to look for
// iTunesMetadata.plist two directories up -- splits nil, counts nothing,
// takes two from that count unsigned and appends the nil it then indexes to a
// string, which raises in the first class the app initialises. Under the
// short link the guest is told its bundle is at, as every other answer about
// the bundle is; see guestShortPath.
//
// Kept for the session, so that a guest is handed one object however often
// it asks, and made again only if the bundle or the device it is told it is
// has changed underneath -- which a session does not do and the harness does.
void* ObjCBridge::guestInfoDictionary() {
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle) return nullptr;
    const bool pad = guestIsPad();
    const std::string made_for =
        guest_bundle_path_ + (pad ? "~ipad" : "~iphone") + "@" + guest_bundle_short_;
    if (guest_info_ && guest_info_for_ == made_for) return guest_info_;
    NSDictionary* raw = [NSDictionary dictionaryWithContentsOfURL:
        [bundle.bundleURL URLByAppendingPathComponent:@"Info.plist"]];
    NSDictionary* host = bundle.infoDictionary;
    NSDictionary* made = host;
    if (raw) {
        NSMutableDictionary* folded = [[ios32InfoForDevice(raw, pad) mutableCopy] autorelease];
        NSDictionary* as_phone = ios32InfoForDevice(raw, false);
        NSDictionary* as_pad = ios32InfoForDevice(raw, true);
        for (NSString* key in host) {
            if (!folded[key] && !raw[key] && !as_phone[key] && !as_pad[key])
                folded[key] = host[key];
        }
        made = folded;
    }
    if (bundle.bundlePath.length) {
        NSMutableDictionary* with_url = [[made mutableCopy] autorelease];
        with_url[@"CFBundleInfoPlistURL"] =
            [NSURL URLWithString:@"Info.plist"
                   relativeToURL:[NSURL fileURLWithPath:guestShortPath(bundle.bundlePath)
                                            isDirectory:YES]];
        made = with_url;
    }
    // Mutable, as a device's was: CFBundle made its bundle's dictionary a
    // mutable one -- it adds its own keys to it -- and handed that very
    // object out, through NSBundle too. A guest could write to it, and what
    // it wrote is what the bundle answered from then on: an SDK's engine
    // plugin sends -setValue:forKey: to [[NSBundle mainBundle]
    // infoDictionary] with the SDK's key, where the SDK itself reads it with
    // -objectForInfoDictionaryKey:. An immutable copy raised on that send,
    // out of the guest's start. This one object is what every route answers
    // from -- see guestInfoValue and the two CFBundle calls in cg_bridge --
    // so a write through any of them is read through all.
    //
    // The last one is forgotten rather than released: a guest may hold it.
    guest_info_ = (void*)[made mutableCopy];
    guest_info_for_ = made_for;
    return guest_info_;
}

// See the header. The localised value first, as -objectForInfoDictionaryKey:
// and CFBundleGetValueForInfoDictionaryKey both look: InfoPlist.strings of
// the localisation the guest is read in.
void* ObjCBridge::guestInfoValue(void* key) {
    NSString* name = (NSString*)key;
    if (![name isKindOfClass:NSString.class]) return nullptr;
    if (NSString* localised = guestLocalizedString(name, @"InfoPlist")) return (void*)localised;
    return (void*)((NSDictionary*)guestInfoDictionary())[name];
}

// Whether the guest asked for a screen with no status bar on it.
//
// UIStatusBarHidden is the app's own word about the twenty points at the top
// of the screen it was drawn for, and it is the only word there is: the
// launcher's bar is above the guest's window, so nothing else on this side has
// an opinion about that band. Read once -- an app can change its mind at run
// time, and the ones that do are games that hide it and never bring it back,
// which is the same answer.
bool ObjCBridge::guestHidesTheStatusBar() {
    if (status_bar_asked_) return status_bar_hidden_;
    NSBundle* bundle = (NSBundle*)guestBundle();
    id hidden = [bundle objectForInfoDictionaryKey:@"UIStatusBarHidden"];
    // The answer first and the flag after it: the launcher asks this on the
    // main thread too (see guestShowsItsBarToTheHost), beside the guest's own
    // threads, and one that found the flag set before the answer was written
    // read the bar as shown.
    status_bar_hidden_ = [hidden respondsToSelector:@selector(boolValue)] &&
                         [hidden boolValue];
    status_bar_asked_ = true;
    return status_bar_hidden_;
}

// See the header. -statusBarFrame answers from the same two words.
bool ObjCBridge::guestShowsTheStatusBarNow() {
    return status_bar_set_hidden_ >= 0 ? status_bar_set_hidden_ == 0 : !guestHidesTheStatusBar();
}

bool ObjCBridge::statusBarFrameIn(int orientation, float out[4]) {
    unsigned w = 0, h = 0;
    const char* bounds = screenBoundsOverride();
    if (!guestShowsTheStatusBarNow() || !bounds || sscanf(bounds, "%ux%u", &w, &h) != 2) return false;
    // A screen that follows the interface has the shape of the orientation asked about.
    const bool follows = guestLinkedSdkTold() >= 8.0;
    if (follows && (w > h) != (orientation == 3 || orientation == 4)) std::swap(w, h);
    return guestStatusBarFrame(false, w, h, orientation, follows, out);
}

// Whether the guest's status bar is its view controllers' to decide, as it was
// on a device: an app built against iOS 7 or later whose Info.plist does not
// set UIViewControllerBasedStatusBarAppearance to NO. iOS 7 asked such an app's
// controllers -prefersStatusBarHidden and ignored -[UIApplication
// setStatusBarHidden:]; an app built before it, or one that opted out, had the
// bar its -setStatusBarHidden: and its plist said. Read once a session.
bool ObjCBridge::guestBarIsItsControllers() {
    if (bar_by_controllers_asked_) return bar_by_controllers_;
    bool by = false;
    if (guestDrawsBehindItsBars()) {
        id based = [(NSBundle*)guestBundle()
            objectForInfoDictionaryKey:@"UIViewControllerBasedStatusBarAppearance"];
        by = !([based respondsToSelector:@selector(boolValue)] && ![based boolValue]);
    }
    bar_by_controllers_ = by;
    bar_by_controllers_asked_ = true;
    return by;
}

// See the header. A guest whose controllers decide its bar has their last
// answer, and its Info.plist's UIStatusBarHidden until one is known; any other
// guest has the word -statusBarFrame answers from.
bool ObjCBridge::guestShowsItsBarToTheHost() {
    if (!guestBarIsItsControllers()) return guestShowsTheStatusBarNow();
    return controllers_hide_bar_ >= 0 ? controllers_hide_bar_ == 0 : !guestHidesTheStatusBar();
}

// See the header. The hook only on a change, with the new word, and only for
// a guest whose bar the launcher's follows (see hostBarFollowsTheGuest).
void ObjCBridge::tellTheHostIfItsBarWordChanged(bool showed) {
    const bool shows = guestShowsItsBarToTheHost();
    if (shows != showed && g_status_bar_hook && hostBarFollowsTheGuest()) g_status_bar_hook(shows);
}

// See the header and statusBarStyleNamed. The plist's style is read once a
// session, the same way its UIStatusBarHidden is.
int ObjCBridge::guestStatusBarStyleNow() {
    if (status_bar_style_set_ >= 0) return status_bar_style_set_;
    if (!status_bar_style_asked_) {
        id named = [(NSBundle*)guestBundle() objectForInfoDictionaryKey:@"UIStatusBarStyle"];
        status_bar_style_ = statusBarStyleNamed(
            [named isKindOfClass:[NSString class]] ? [(NSString*)named UTF8String] : nullptr);
        status_bar_style_asked_ = true;
    }
    return status_bar_style_;
}

// See objc_bridge.h. The names Info.plist files of the era carry, with the
// numbers UIKit gives them; a name it does not know is the default.
int statusBarStyleNamed(const char* name) {
    if (!name) return 0;
    if (strcmp(name, "UIStatusBarStyleBlackTranslucent") == 0) return 1;
    if (strcmp(name, "UIStatusBarStyleLightContent") == 0) return 1;
    if (strcmp(name, "UIStatusBarStyleBlackOpaque") == 0) return 2;
    if (strcmp(name, "UIStatusBarStyleDarkContent") == 0) return 3;
    return 0;
}

#if TARGET_OS_IPHONE
// Whether a controller presented over another takes the status bar from it,
// as iOS 7 had it: one presented full screen, or one that set
// modalPresentationCapturesStatusBarAppearance. A form or page sheet on an
// iPad, a popover, and an alert -- a UIAlertController, which is also what
// the alert and action sheet stand-ins put up -- left it to the controller
// underneath. On a phone a form or page sheet covered the screen and took it.
//
// The style is the one the guest asked for, which Ios32PresentFullScreen keeps
// before it makes every presentation full screen (see
// kIos32AskedPresentationStyle); a controller it never saw has its own. A
// style nobody set -- today's "automatic" -- is what it was in the era: full
// screen.
static bool presentedTakesTheBar(UIViewController* over, bool pad) {
    if (!over || objectOfKind(over, [UIAlertController class])) return false;
    if (over.modalPresentationCapturesStatusBarAppearance) return true;
    NSNumber* asked = objc_getAssociatedObject(over, &kIos32AskedPresentationStyle);
    const NSInteger style = asked ? asked.integerValue : over.modalPresentationStyle;
    if (style == UIModalPresentationFullScreen || style == UIModalPresentationAutomatic) return true;
    return !pad && (style == UIModalPresentationPageSheet || style == UIModalPresentationFormSheet);
}

// The controller whose answer decides a guest's status bar, found from the
// root of the window that shows it the way UIKit finds it: the highest
// controller presented over it that takes the bar (see presentedTakesTheBar;
// one that is going does not), then the child each container names with
// -childViewControllerForStatusBarHidden, for as long as either leads
// somewhere. A container's own method is the guest's code where its class
// answers it -- asked under the turn the caller holds -- and UIKit's otherwise,
// which for a navigation controller is today's answer: the controller on top
// of it. A child that is not a controller is no answer, and the walk stops at
// sixteen steps. `pad` is whether the guest runs as an iPad; `guestOwns` says
// whether the guest's own code answers a selector for an object.
// tests/checks/objc_guest.py cuts this, presentedTakesTheBar and
// barHiddenByController out and runs them against Mac Catalyst's UIKit.
static UIViewController* controllerDecidingTheBar(UIViewController* root, bool pad,
                                                  bool (^guestOwns)(id, SEL)) {
    UIViewController* vc = root;
    for (int step = 0; vc && step < 16; ++step) {
        UIViewController* taker = nil;
        int up = 0;
        for (UIViewController* over = vc.presentedViewController; over && over != vc && up < 16;
             over = over.presentedViewController, ++up) {
            if (!over.isBeingDismissed && presentedTakesTheBar(over, pad)) taker = over;
        }
        if (taker) {
            vc = taker;
            continue;
        }
        const SEL child_sel = @selector(childViewControllerForStatusBarHidden);
        id child = guestOwns(vc, child_sel) ? ((id (*)(id, SEL))objc_msgSend)(vc, child_sel)
                                            : [vc childViewControllerForStatusBarHidden];
        if (child && child != vc && objectOfKind(child, [UIViewController class])) {
            vc = (UIViewController*)child;
            continue;
        }
        break;
    }
    return vc;
}

// That controller's answer: its own -prefersStatusBarHidden, read as the byte
// a guest's BOOL is (see GuestBOOL), where the guest's code answers it; and no
// for one whose method is still the framework's, which is asked nothing --
// UIKit's own answer is today's, which hides the bar of a phone held sideways,
// and a controller of the era that never said anything had its bar.
static bool barHiddenByController(UIViewController* vc, bool (^guestOwns)(id, SEL)) {
    const SEL sel = @selector(prefersStatusBarHidden);
    if (!vc || !guestOwns(vc, sel)) return false;
    return ((GuestBOOL (*)(id, SEL))objc_msgSend)(vc, sel) != 0;
}
#endif

// See the header. The window that shows the guest's bar is its key window when
// that is up and has a root, and otherwise the highest of its windows that
// does: the one UIKit would have asked.
void ObjCBridge::askTheControllersAboutTheBar() {
#if TARGET_OS_IPHONE
    if (![NSThread isMainThread] || asking_about_the_bar_ || !hostBarFollowsTheGuest() ||
        !guestBarIsItsControllers())
        return;
    // The topmost of the guest's windows that could decide the bar, as UIKit
    // took it: its key window, unless another that is up, has a root and is
    // at least as large is at a higher level.
    UIWindow* shows = nil;
    if (key_window_ &&
        std::find(guest_windows_.begin(), guest_windows_.end(), key_window_) != guest_windows_.end()) {
        UIWindow* key = (UIWindow*)key_window_;
        if (!key.hidden && key.rootViewController) shows = key;
    }
    for (void* p : guest_windows_) {
        UIWindow* w = (UIWindow*)p;
        if (w == shows || w.hidden || !w.rootViewController) continue;
        if (!shows || (w.windowLevel > shows.windowLevel &&
                       w.bounds.size.width >= shows.bounds.size.width &&
                       w.bounds.size.height >= shows.bounds.size.height))
            shows = w;
    }
    if (!shows) return;
    // A getter of the guest's that sends -setNeedsStatusBarAppearanceUpdate
    // itself is not asked again from inside its own answer.
    asking_about_the_bar_ = true;
    bool (^owns)(id, SEL) = ^bool(id obj, SEL sel) {
        return guestImplements((void*)obj, sel_getName(sel));
    };
    UIViewController* vc = controllerDecidingTheBar(shows.rootViewController, guestIsPad(), owns);
    const bool hides = barHiddenByController(vc, owns);
    asking_about_the_bar_ = false;
    if (controllers_hide_bar_ == (hides ? 1 : 0)) return;
    controllers_hide_bar_ = hides ? 1 : 0;
    NSLog(@"ios32: the guest's controllers %s its status bar now: a %s answers%s",
          hides ? "hide" : "show", object_getClassName(vc),
          owns(vc, @selector(prefersStatusBarHidden)) ? " with its own -prefersStatusBarHidden"
                                                       : ", and the framework's answer is no");
#endif
}
