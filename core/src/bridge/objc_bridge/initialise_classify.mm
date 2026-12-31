// Part of core/src/bridge/objc_bridge.mm: +initialize, describe(), returnToGuest() and classifyImports().
// The guest's +initialize, at a class's first use.
//
// On a device the runtime does this, on the first message a class receives. It
// cannot do it for these classes, because a message the guest sends never
// reaches objc_msgSend: msgSend resolves the implementation itself and either
// branches the guest at it or calls it through libffi, and neither is a lookup
// the runtime sees. So the one place a guest send can be noticed is the one
// place it passes through.
//
// It is a message like another, so a class with none of its own is sent its
// superclass's, as itself. Google's protocol buffers count on that: the root
// class's +initialize asks `[self superclass]` whether it is one of the
// classes made for a .proto file, and has that one register its extensions.
// Sent to the class that has the method and to no other, it registered none,
// and every message with an extension in it was refused.

// IOS32_CLASS_INITIALISES=0 is that arm, in which nobody waits for the method
// either (see waitsForClassInitialiser).
static bool classInitialises() {
    static const bool on = [] {
        const char* v = getenv("IOS32_CLASS_INITIALISES");
        return !(v && v[0] == '0');
    }();
    return on;
}

// The +initialize the runtime's lookup would find for a class, where that is
// one of the guest's; 0 where it is a framework's, or nobody's.
uint32_t ObjCBridge::guestInitialiserFor(const void* cls_v) const {
    const SEL sel = @selector(initialize);
    for (Class c = (Class)cls_v; c; c = class_getSuperclass(c)) {
        auto it = guest_initialisers_.find((const void*)c);
        if (it == guest_initialisers_.end()) continue;
        if ((const void*)c != cls_v &&
            (!classInitialises() ||
             nearerClassDefines((const void*)object_getClass((Class)cls_v),
                                (const void*)object_getClass(c), (const void*)sel)))
            return 0;
        return it->second;
    }
    return 0;
}

void ObjCBridge::initialiseGuestClass(void* cls_v) {
    Class cls = (Class)cls_v;
    if (!cls) return;
    if (initialised_.count(cls_v)) {
        initialised_lately_[initialisedSlot(cls_v)] = cls_v;
        return;
    }
    // Superclass first: a subclass's first message is its superclass's first
    // use too, and the constants the base class sets up are the ones the
    // subclass's own +initialize is entitled to read.
    initialiseGuestClass((void*)class_getSuperclass(cls));
    // Marked before the method runs rather than after, the way the runtime
    // marks a class initialising: +initialize routinely messages the class it
    // is setting up, and that message must not come back round to here. One
    // that fails has failed, and is not tried again on the next message.
    if (!initialised_.insert(cls_v).second) return;
    const uint32_t imp = guestInitialiserFor(cls_v);
    if (!imp) return;
    static std::atomic<uint32_t> said{0};
    if (guest_initialisers_.count(cls_v) || said.fetch_add(1) < 20)
        NSLog(@"ios32: -> guest [%s initialize]", class_getName(cls));
    const ClassInitialising running(*this, cls_v);
    std::string why;
    if (!callGuest(imp, {handleFor(cls_v), guestSelector("initialize")}, {}, nullptr,
                   &why)) {
        // Loudly, and by name. What a half-built class costs is paid somewhere
        // else entirely -- a table that was never filled reads back as nil, and
        // the nil arrives at Foundation as a dictionary key several frames and
        // several thousand instructions later, where it says nothing about the
        // class that was supposed to have provided it.
        NSLog(@"ios32: %s initialize FAILED: %s", class_getName(cls), why.c_str());
    }
}

bool ObjCBridge::claimClassInitialize(void* cls_v) {
    // Not while the class list is half-built. Whatever reached the class this
    // early, the method it wants to run would message classes that do not
    // exist yet -- and one of those arrives as a raw guest address rather than
    // as an object, which is a fault inside libobjc rather than anything this
    // side can refuse. Left owed, it runs at the class's first real use.
    if (registering_ || !guestInitialiserFor(cls_v)) return false;
    // The runtime walked the superclasses on the way here, so the chain is
    // settled and the message path need not walk it again.
    return initialised_.insert(cls_v).second;
}

// A class whose +initialize is running, and the context that runs it, for as
// long as it does. A gate like dispatch_once's, whose key is the class.
ObjCBridge::ClassInitialising::ClassInitialising(ObjCBridge& bridge, const void* cls)
    : b(bridge), cls_(cls), gate_(bridge.handleFor(const_cast<void*>(cls))) {
    std::lock_guard<std::mutex> held(b.once_mutex_);
    b.once_runners_[gate_] = (const void*)current_thread_;
    b.initialising_[cls_] = gate_;
    b.classes_initialising_.fetch_add(1);
}

ObjCBridge::ClassInitialising::~ClassInitialising() {
    std::lock_guard<std::mutex> held(b.once_mutex_);
    b.once_runners_.erase(gate_);
    b.initialising_.erase(cls_);
    b.classes_initialising_.fetch_sub(1);
}

// A message to a class, or an instance of one, whose +initialize another
// context is inside waits until it is out, as the runtime has it wait: what
// the method sets up is there for whoever comes second. The context running
// it sends as it likes. True where the trap is to be made again.
//
// Only a message of the guest's waits. A framework's thread that finds the
// class initialising has been declined by claimClassInitialize and goes on.
bool ObjCBridge::waitsForClassInitialiser(Interpreter& interpreter, uint32_t receiver) {
    void* const object = classInitialises() ? objectFor(receiver) : nullptr;
    if (!object || !messageable((id)object)) return false;
    Class const cls = object_isClass((id)object) ? (Class)object : object_getClass((id)object);
    uint32_t gate = 0;
    {
        std::lock_guard<std::mutex> held(once_mutex_);
        for (Class c = cls; c && !gate; c = class_getSuperclass(c)) {
            auto it = initialising_.find((const void*)c);
            if (it != initialising_.end() &&
                once_runners_[it->second] != (const void*)current_thread_)
                gate = it->second;
        }
    }
    if (!gate) return false;
    return waitForOnceRunner(interpreter, gate, "a class's +initialize", [&] {
               std::lock_guard<std::mutex> held(once_mutex_);
               return once_runners_.count(gate) != 0;
           }) == OnceWait::Again;
}

std::string ObjCBridge::describe(uint32_t handle) const {
    id obj = (id)objectFor(handle);
    if (!obj) return {};
    if (!isHandle(handle) && !memory_.isMapped(handle)) return {};
    Class c = object_getClass(obj);
    std::string out = class_getName(c);
    if (class_isMetaClass(c)) return std::string("Class: ") + class_getName((Class)obj);
    if ([obj isKindOfClass:[NSString class]]) {
        out += ": ";
        out += [(NSString*)obj UTF8String];
    }
    return out;
}

uint32_t ObjCBridge::stringHandle(const char* text) {
    // Autoreleased, and kept alive by the retain the table takes -- a probe
    // runs outside any pool the guest would have drained.
    return handleFor((void*)[NSString stringWithUTF8String:text]);
}

// Returns control to the guest at lr with `value` in r0.
void ObjCBridge::returnToGuest(Interpreter& interpreter, uint32_t value) {
    CpuState& cpu = interpreter.cpu();
    cpu.r[0] = value;
    cpu.pc() = cpu.lr() & ~1u;
    // An exception raised inside a nested run, whose @catch is out here. This
    // is the moment it has been waiting for: the framework call that went back
    // into the guest has returned, this run's stack is live again, and the
    // guest is about to carry on from the instruction after the call. Instead
    // it carries on in the handler. See LibcBridge::resumePendingUnwind.
    if (libc_.hasPendingUnwind()) {
        std::string why;
        if (libc_.resumePendingUnwind(interpreter, memory_, *this, &why)) {
            if (uint32_t at = libc_.takeResume()) cpu.pc() = at;
        } else if (!why.empty()) {
            NSLog(@"ios32: could not land a waiting exception: %s", why.c_str());
        }
    }
}

// Which imports may be answered without the bridge's critical section, decided
// once and never again.
//
// **Default is "needs the lock."** This is an allowlist and it is short on
// purpose: every entry below names a shim whose body was read, and the reason
// it can run concurrently is written next to it rather than inherited from a
// category. Getting one of these wrong is not a wrong answer, it is two threads
// inside an unsynchronised container -- silent memory corruption, which this
// project has shipped to the user more than once by reasoning about a family
// instead of about a function.
//
// Why bother, given the lock is uncontended today: because trap density is the
// only axis parallel guest threads can move along. --parallel measured a
// realistic guest thread at 0.93x on two host threads and 0.57x on four, and
// the reason is that every trap serialises. IOS32_SYMHIST over a guest's own
// profile says *which* traps: 9,461,769 of them over **eleven distinct
// symbols**, of which pthread_self alone is 37.9% and malloc + free together
// are 15.0%. So nineteen entries -- most of them the same body under two names
// -- move the density that whole table turns on, and the measurement afterwards
// is one locked trap per 1013 instructions where there was one per 40, with
// that same thread at 1.9x on two and 2.8x on four.
//
// Everything here is also checked by check_bridge_lock, which is the part that
// matters: an entry that is wrong has to fail a test, not survive an argument.
// The probe reads this list out of the bridge rather than repeating it, so an
// entry added below is driven by four host threads at once the next time it
// runs, without anyone remembering to add it there.
// What an import's name says about the guest's references; see dispatchCore.
static uint8_t ownershipOfImport(const std::string& s) {
    uint8_t owns = 0;
    if (answersOwnedCFObject(s)) owns |= ObjCBridge::kAnswersOwned;
    if (autoreleasesCFObject(s)) owns |= ObjCBridge::kAutoreleasesArgument;
    const char* typed = describeTypedRefcount(s.c_str());
    if (!strcmp(typed, "release")) owns |= ObjCBridge::kReleasesArgument;
    if (!strcmp(typed, "retain")) owns |= ObjCBridge::kRetainsArgument;
    return owns;
}

// A trap handed out after the load, read the first time it is called. Two
// threads that call it at once both write the same answer.
uint8_t ObjCBridge::lateImportOwnership(uint32_t import_index) {
    const auto& imports = loader_.imports();
    const uint8_t owns =
        import_index < imports.size() ? ownershipOfImport(imports[import_index].symbol) : 0;
    __atomic_store_n(&import_ownership_[import_index], owns, __ATOMIC_RELAXED);
    return owns;
}

// One entry of a table of enumerators, written whole: a trap handed out after
// the load has its entries filled in while other threads read the tables.
template <typename E>
static void publishEntry(E* at, E value) {
    using Word = std::underlying_type_t<E>;
    __atomic_store_n(reinterpret_cast<Word*>(at), static_cast<Word>(value), __ATOMIC_RELAXED);
}

// And everything else its name decides, the first time it is called: where it
// enters the two chains, whether it is answered without the lock or inside
// the interpreter's loop, which mutex operation it is. An app that binds its
// own imports -- three in its import table, a hundred and twenty-seven more
// asked of dlsym one by one -- makes every call it makes through such a trap,
// and with none of this read each strcmp walked LibcBridge::call from the
// top with the section taken, and the heartbeat's count of traps by name saw
// none of them.
//
// The tables have room for it already (see classifyImports), so nothing
// moves under a reader on another thread; each entry is one word that is
// either still "the long way" or the answer, and two threads that arrive
// together both write the same answer. The spin kind is what says a trap has
// not been read, and it is written last.
void ObjCBridge::classifyLateImport(uint32_t import_index) {
    if (import_index >= spin_kind_.size()) return;
    if (import_index >= loader_.imports().size()) {
        // No such trap; dispatch says so. Not asked again.
        __atomic_store_n(&spin_kind_[import_index], uint8_t{0}, __ATOMIC_RELAXED);
        return;
    }
    classifyImports(import_index);
}

// A function that takes no block and keeps it, as far as the guest's next request
// goes: OpenGL's, but for those that make a name or take a picture or a buffer,
// and the runtime's counting of references. See GuestHeap::again.
static bool makesNothing(const std::string& symbol) {
    const auto has = [&](const char* word) { return symbol.find(word) != std::string::npos; };
    if (symbol.compare(0, 3, "_gl") == 0 && symbol.size() > 3 && isupper((unsigned char)symbol[3]))
        return !has("Gen") && !has("Create") && !has("Image") && !has("Data") && !has("Storage");
    return symbol.compare(0, 12, "_objc_retain") == 0 || symbol == "_objc_release" ||
           symbol == "_objc_storeStrong" || symbol == "_CFRetain" || symbol == "_CFRelease";
}

// `late` is one trap handed out after the load, UINT32_MAX at the load.
void ObjCBridge::classifyImports(uint32_t late) {
    const bool at_load = late == UINT32_MAX;
    // The imports this call reads: all of them at the load, one afterwards.
    const size_t first = at_load ? 0 : late;
    const size_t last = at_load ? loader_.imports().size() : static_cast<size_t>(late) + 1;
    // Every table below is as long as the import table can ever get, which
    // the loader fixed when it reserved room for its run-time traps
    // (Loader::kRuntimeTraps): they are sized once, here, and never again,
    // because the interpreters hold pointers into two of them.
    const size_t room = loader_.imports().capacity();
    // Where in each of the two big chains an import may start: libc's 311
    // cases and this bridge's own 137.
    //
    // A trap used to pay for its position in them -- 37 ns for _malloc near
    // the top of libc's, 1143 for _sched_yield at the bottom, measured with
    // --bench-import on a guest. The answer never changes for a given name,
    // so it is worked out here, once per import at load, exactly as route_
    // works out which bridge owns it. Each lookup bisects a table of a
    // thousand-odd names; that is far too much to do on a trap and nothing at
    // all to do 1351 times at load.
    if (at_load) {
        libc_entry_.assign(room, 0);
        objc_entry_.assign(room, 0);
        gles_entry_.assign(room, GlesBridge::kEntryLookUp);
        import_waits_.assign(room, kWaitsUnread);
        makes_nothing_.assign(room, 0);
        // What each name says about the guest's references, and room for the
        // traps Loader::trapForSymbol hands out later, for dlsym and the like.
        // Those are marked unread and read off their names the first time one
        // is called; see lateImportOwnership. A typed release the guest found
        // by name gives back the same reference as one it imported.
        import_ownership_.assign(room, kOwnershipUnread);
    }
    for (size_t i = first; i < last; ++i) {
        const std::string& s = loader_.imports()[i].symbol;
        __atomic_store_n(&libc_entry_[i], LibcBridge::entrySection(s), __ATOMIC_RELAXED);
        __atomic_store_n(&objc_entry_[i], dispatchSection(s), __ATOMIC_RELAXED);
        __atomic_store_n(&gles_entry_[i], GlesBridge::entrySection(s), __ATOMIC_RELAXED);
        __atomic_store_n(&import_waits_[i], waitsOfImport(s), __ATOMIC_RELAXED);
        __atomic_store_n(&makes_nothing_[i], makesNothing(s), __ATOMIC_RELAXED);
        __atomic_store_n(&import_ownership_[i], ownershipOfImport(s), __ATOMIC_RELAXED);
    }

    struct Entry { const char* sym; Unlocked how; };
    static const Entry kUnlocked[] = {
        // Reads this host thread's own current_thread_ slot, or a
        // main_identity_ allocated in the constructor. Two loads and a branch;
        // see contextId(). 37.9% of every trap in the mix, on its own, and
        // larger than every string function put together.
        {"_pthread_self", Unlocked::Self},
        // The same for a thread asking for its own port, which is the slot's
        // and written before the thread starts; asked about any other thread
        // it is a lookup in threads_ and goes through the section.
        {"_pthread_mach_thread_np", Unlocked::SelfPort},

        // Bounds a guest pointer through GuestMemory::regionEnd and runs
        // strnlen over the guest's own bytes. regionEnd is a binary search
        // over an immutable published table (see GuestMemory::rebuildSpans),
        // and the bytes belong to the caller. Nothing else. 13.6%.
        {"_strlen", Unlocked::Libc},
        // The same two bounds and a move between two guest addresses the
        // caller handed in, by the one body the loop answers them by
        // (rust/crates/ios32-interpreter/src/imports.rs), whose every access
        // is a listed one: a page that will not take the write is a refusal,
        // not a fault of the host's. _strcpy and ___strcpy_chk are one body;
        // so are _strcat and ___strcat_chk. 5.4% and 2.7%.
        {"_strcpy", Unlocked::Libc},
        {"___strcpy_chk", Unlocked::Libc},
        {"_strcat", Unlocked::Libc},
        {"___strcat_chk", Unlocked::Libc},

        // Arithmetic on register values. ___udivdi3 and ___umoddi3 are one
        // body, as are the softfloat conversions. No memory of any kind.
        // 10.2% and 4.4%.
        // The compiler's own helpers, all of them, because none of them
        // touches anything this side keeps.
        //
        // armv7 has no integer divide and no inline double arithmetic, so a
        // guest's every division, modulo and float operation is a call to one
        // of these. A guest that parses its data a field at a time can make
        // ___umodsi3 four fifths of every trap it takes, and a screen transition
        // can take over a million and four hundred thousand traps inside one
        // guest call -- fourteen seconds of which only two are the interpreter
        // running. Being at the head of the dispatch chain was half of it; the
        // other half is that each one took the bridge's lock, so seven guest
        // threads queued for x % y.
        //
        // Every one of these reads its arguments, computes, and returns.
        {"___cmpdi2", Unlocked::Libc},
        {"___divdi3", Unlocked::Libc},
        {"___divmodsi4", Unlocked::Libc},
        {"___divsi3", Unlocked::Libc},
        {"___fixdfdi", Unlocked::Libc},
        {"___fixsfdi", Unlocked::Libc},
        {"___fixunsdfdi", Unlocked::Libc},
        {"___fixunssfdi", Unlocked::Libc},
        {"___floatdidf", Unlocked::Libc},
        {"___floatdisf", Unlocked::Libc},
        {"___floatundidf", Unlocked::Libc},
        {"___floatundisf", Unlocked::Libc},
        {"___moddi3", Unlocked::Libc},
        {"___modsi3", Unlocked::Libc},
        {"___muldi3", Unlocked::Libc},
        {"___ucmpdi2", Unlocked::Libc},
        {"___udivdi3", Unlocked::Libc},
        {"___udivmoddi4", Unlocked::Libc},
        {"___udivmodsi4", Unlocked::Libc},
        {"___udivsi3", Unlocked::Libc},
        {"___umoddi3", Unlocked::Libc},
        {"___umodsi3", Unlocked::Libc},
        {"___umuldi3", Unlocked::Libc},
        // And the softfp spellings, which are the same arithmetic.
        {"___adddf3vfp", Unlocked::Libc},
        {"___addsf3vfp", Unlocked::Libc},
        {"___divdf3vfp", Unlocked::Libc},
        {"___divsf3vfp", Unlocked::Libc},
        {"___extendsfdf2vfp", Unlocked::Libc},
        {"___fixdfsivfp", Unlocked::Libc},
        {"___fixsfsivfp", Unlocked::Libc},
        {"___fixunsdfsivfp", Unlocked::Libc},
        {"___fixunssfsivfp", Unlocked::Libc},
        {"___floatsidfvfp", Unlocked::Libc},
        {"___floatsisfvfp", Unlocked::Libc},
        {"___floatunssidfvfp", Unlocked::Libc},
        {"___floatunssisfvfp", Unlocked::Libc},
        {"___muldf3vfp", Unlocked::Libc},
        {"___mulsf3vfp", Unlocked::Libc},
        {"___negdf2vfp", Unlocked::Libc},
        {"___negsf2vfp", Unlocked::Libc},
        {"___subdf3vfp", Unlocked::Libc},
        {"___subsf3vfp", Unlocked::Libc},
        {"___truncdfsf2vfp", Unlocked::Libc},

        // A host syscall POSIX requires to be thread-safe, and two writes into
        // a struct timeval the caller owns -- imports.rs's, as the strings
        // above are. It takes no bridge state at all --
        // the most obviously unlocked entry here, not the least. 10.2%.
        {"_gettimeofday", Unlocked::Libc},

        // The guest allocator, which as of this change has a lock of its own
        // (GuestHeap::lock_) rather than borrowing the bridge's. These are the
        // only entries on the list that touch shared state, and they are 15.0%
        // of the traps -- the whole of what would otherwise be left serialised.
        // The shims around the heap add a thread_local watch_lr, an atomic OOM
        // report counter, and for calloc a bounds check and a memset of the
        // block just handed back.
        {"_malloc", Unlocked::Libc},
        {"_free", Unlocked::Libc},
        {"_calloc", Unlocked::Libc},
        {"_realloc", Unlocked::Libc},
        // operator new and delete, which are literally heap_.alloc and
        // heap_.free. Some guests never call them; a C++ guest does nothing
        // else.
        {"__Znwm", Unlocked::Libc},
        {"__Znam", Unlocked::Libc},
        {"__ZdlPv", Unlocked::Libc},
        {"__ZdaPv", Unlocked::Libc},

        // The SjLj chain. One guest word each and a member under a lock of its
        // own, and the hottest pair a C++ guest makes: the compiler emits a
        // Register on entry to every function with a try block and an
        // Unregister on the way out, so a guest whose runtime is written in
        // C++ pays for them in every call it makes. Unity's is: a hundred and
        // twelve million of them inside one frame of a guest's loading, which
        // at the 1.46 microseconds a locked trap costs is a hundred and
        // sixty-nine seconds of a splash screen.
        {"__Unwind_SjLj_Register", Unlocked::SjljPush},
        {"__Unwind_SjLj_Unregister", Unlocked::SjljPop},
    };
    // IOS32_SJLJ_FAST picks which of the three routes to the same two guest
    // words the pair takes. They are meant to be one answer at three prices,
    // and the only way to say that is to be able to run all of them: an
    // unwinder that stops finding handlers is the failure this could cause and
    // the last one anybody would guess at.
    //
    //   unset   the interpreter answers them inside its own loop and never
    //           stops. 16 ns a pair.
    //   bridge  the loop stops on every one and this bridge's unlocked arm
    //           below answers it. 45 ns a pair -- the shim itself is 32 of
    //           that when it is called directly, so the stop and the re-entry
    //           either side of it are most of what moving it removed.
    //   0       neither: the pair goes the whole way down LibcBridge::call's
    //           chain with the bridge's section taken. 1615 ns a pair.
    //
    // Two variables in one because the middle arm is the *isolation* of the
    // outer one: measured against `0`, the loop's answer is buried under a
    // seven-thousand-line symbol chain that has nothing to do with where the
    // trap was answered. Measured on this Mac with
    //   m32run build/apps/<app>.app/guest.i32 --bench-import \
    //     __Unwind_SjLj_Register+__Unwind_SjLj_Unregister:1000000
    // which prices the shim on its own and then the same traps again through
    // the interpreter loop, min of seven, user CPU.
    enum class SjljRoute { Loop, Bridge, Chain };
    const SjljRoute sjlj_route = [] {
        const char* v = getenv("IOS32_SJLJ_FAST");
        if (!v) return SjljRoute::Loop;
        if (*v == '0') return SjljRoute::Chain;
        if (!strcmp(v, "bridge")) return SjljRoute::Bridge;
        return SjljRoute::Loop;
    }();
    const bool sjlj_fast = sjlj_route != SjljRoute::Chain;
    // Deliberately *not* on the list, and named here so that the two symbols
    // the histogram leaves over are accounted for rather than overlooked.
    //
    //   _usleep (0.5%) parks the calling context on its trap and reads
    //   current_thread_->sleep_until. That is the scheduler.
    //
    //   _pthread_mutex_lock / _unlock are the guest's own mutual exclusion,
    //   which is the last thing in the process that may come off a lock. They
    //   are also the trap most likely to be added here by mistake, because
    //   with IOS32_GUEST_MUTEX=0 the libc shim answers them with
    //   `ret32(cpu, 0)` and nothing else, and reads as pure. It is not the
    //   shim that answers them when it matters: this bridge takes them first,
    //   into the ownership table, a condition variable and three different
    //   ways of waiting. A symbol whose body depends on a mode is a symbol
    //   classified by its hottest mode, and that is how a family gets marked
    //   by looking at one member of it.
    //
    // They are also why the trap-dense row of --parallel only halved. That load
    // is criCs_Enter / criCs_Leave, CRI's critical section, so 27.8% of its
    // traps are these two -- one locked trap per 27 instructions became one
    // per 54 and could not have become anything better.
    //
    // That is still true of the *symbol* and it is no longer true of the
    // trap, and the difference is the whole of what the fast path below is.
    // A symbol cannot join this list, because most of what it can be asked to
    // do needs everything on this side. One *answer* can: a free mutex taken
    // by the running context, and a release by its owner, need no bridge state
    // but the ownership entry, and that entry is one atomic word. So the
    // question moved from "is this symbol pure" to "does this symbol have an
    // answer that is", and mutex_op_ / fastGuestMutex are where the second one
    // is asked. Everything that has to wait still falls through to the block
    // in dispatch with the section taken exactly where it always was.
    //
    // Measured on a guest whose screen transition makes four million bridge
    // calls inside one guest call with every other guest thread parked on
    // _pthread_cond_wait and _semaphore_wait -- so not one of the four million
    // is contended:
    //
    //   m32run --bench-import _pthread_mutex_lock+_pthread_mutex_unlock:200000
    //     420 ns a pair before, 29 after. IOS32_MUTEX_FAST=0 is the arm that
    //     prints the first of those from this same binary.
    if (at_load) unlocked_.assign(room, Unlocked::No);
    for (size_t i = first; i < last; ++i) {
        const std::string& sym = loader_.imports()[i].symbol;
        for (const Entry& e : kUnlocked) {
            if (sym != e.sym) continue;
            if (!sjlj_fast &&
                (e.how == Unlocked::SjljPush || e.how == Unlocked::SjljPop)) {
                break;
            }
            publishEntry(&unlocked_[i], e.how);
            break;
        }
    }

    // ---- and the shorter list again, for the interpreter's own loop
    //
    // The two above are still the whole of this bridge's fast path. What this
    // one changes is who is standing at the door: the SjLj pair never reaches
    // it, because the interpreter does the two guest words itself and carries
    // straight on at the return address. See Interpreter::fastImport.
    //
    // Only these two, and derived from the entries above rather than from a
    // second list of names, so that IOS32_SJLJ_FAST=0 turns off both arms of
    // the same experiment at once and the falsification stays available.
    //
    // Nothing else on kUnlocked may be added here without being rewritten for
    // it. Unlocked::Self reads current_thread_, which is the bridge's own
    // thread_local; Unlocked::Libc runs LibcBridge::call, which is a chain of
    // string comparisons over a symbol this side does not have. Both are
    // "answerable without the lock" and neither is "answerable without the
    // bridge", which is why this is its own array and not a view of that one.
    if (at_load) interpreter_fast_.assign(room, FastImport::No);
    // Written through here, one whole entry at a time: an interpreter on
    // another thread may be reading the table while a late trap's is filled.
    auto loopAnswers = [this](size_t i, FastImport op) { publishEntry(&interpreter_fast_[i], op); };
    if (sjlj_route == SjljRoute::Loop) {
        for (size_t i = first; i < last; ++i) {
            if (unlocked_[i] == Unlocked::SjljPush)
                loopAnswers(i, FastImport::SjljPush);
            else if (unlocked_[i] == Unlocked::SjljPop)
                loopAnswers(i, FastImport::SjljPop);
        }
    }
    // And the compiler's integer helpers, which are arithmetic on registers
    // and nothing else -- the one kind of Unlocked::Libc entry that needs no
    // bridge at all, so the one kind rewritten for the loop. A guest can load
    // a level through five million ___umoddi3 a heartbeat, and a parser can be
    // four fifths ___umodsi3. IOS32_ARITH_FAST=0 sends them the long
    // way again, for comparison.
    static const bool arith_fast = [] {
        const char* v = getenv("IOS32_ARITH_FAST");
        return !(v && *v == '0');
    }();
    // The imports the library answers, which the Rust loop takes itself:
    // which they are is the library's one table of names (ios32_import_kind),
    // asked once an import here.
    if (at_load) import_kinds_.assign(room, 0);
    if (arith_fast) {
        for (size_t i = first; i < last; ++i)
            __atomic_store_n(&import_kinds_[i], ios32_import_kind(loader_.imports()[i].symbol.c_str()),
                             __ATOMIC_RELAXED);
    }
    if (arith_fast) {
        static const struct { const char* sym; FastImport op; } kArith[] = {
            {"___udivsi3", FastImport::UDivSi}, {"___umodsi3", FastImport::UModSi},
            {"___divsi3", FastImport::DivSi},   {"___modsi3", FastImport::ModSi},
            {"___udivdi3", FastImport::UDivDi}, {"___umoddi3", FastImport::UModDi},
            {"___divdi3", FastImport::DivDi},   {"___moddi3", FastImport::ModDi},
            {"___muldi3", FastImport::MulDi},   {"___umuldi3", FastImport::MulDi},
            // The floating-point ones. An Adobe AIR guest runs its whole
            // ActionScript VM on them: one took a million and a half
            // ___muldf3vfp, ___floatundidf and ___gedf2vfp a second, each a
            // stop and a re-entry of the loop, and drew 43 frames in a minute.
            // Both spellings, as LibcBridge answers both.
            {"___adddf3", FastImport::AddDf},   {"___adddf3vfp", FastImport::AddDf},
            {"___subdf3", FastImport::SubDf},   {"___subdf3vfp", FastImport::SubDf},
            {"___muldf3", FastImport::MulDf},   {"___muldf3vfp", FastImport::MulDf},
            {"___divdf3", FastImport::DivDf},   {"___divdf3vfp", FastImport::DivDf},
            {"___negdf2", FastImport::NegDf},   {"___negdf2vfp", FastImport::NegDf},
            {"___addsf3", FastImport::AddSf},   {"___addsf3vfp", FastImport::AddSf},
            {"___subsf3", FastImport::SubSf},   {"___subsf3vfp", FastImport::SubSf},
            {"___mulsf3", FastImport::MulSf},   {"___mulsf3vfp", FastImport::MulSf},
            {"___divsf3", FastImport::DivSf},   {"___divsf3vfp", FastImport::DivSf},
            {"___negsf2", FastImport::NegSf},   {"___negsf2vfp", FastImport::NegSf},
            {"___extendsfdf2", FastImport::ExtendSfDf},
            {"___extendsfdf2vfp", FastImport::ExtendSfDf},
            {"___truncdfsf2", FastImport::TruncDfSf},
            {"___truncdfsf2vfp", FastImport::TruncDfSf},
            {"___floatsidf", FastImport::FloatSiDf}, {"___floatsidfvfp", FastImport::FloatSiDf},
            {"___floatsisf", FastImport::FloatSiSf}, {"___floatsisfvfp", FastImport::FloatSiSf},
            {"___floatunssidf", FastImport::FloatUnsSiDf},
            {"___floatunssidfvfp", FastImport::FloatUnsSiDf},
            {"___floatunssisf", FastImport::FloatUnsSiSf},
            {"___floatunssisfvfp", FastImport::FloatUnsSiSf},
            {"___fixdfsi", FastImport::FixDfSi}, {"___fixdfsivfp", FastImport::FixDfSi},
            {"___fixsfsi", FastImport::FixSfSi}, {"___fixsfsivfp", FastImport::FixSfSi},
            {"___fixunsdfsi", FastImport::FixUnsDfSi},
            {"___fixunsdfsivfp", FastImport::FixUnsDfSi},
            {"___fixunssfsi", FastImport::FixUnsSfSi},
            {"___fixunssfsivfp", FastImport::FixUnsSfSi},
            {"___fixunsdfdi", FastImport::FixUnsDfDi},
            {"___floatundidf", FastImport::FloatUnDiDf},
            {"___floatdidf", FastImport::FloatDiDf},
            // The bulk memory calls, which are copies and fills in guest
            // memory and nothing else. See Interpreter::fastImport.
            {"___memcpy_chk", FastImport::Memmove}, {"___memmove_chk", FastImport::Memmove},
            {"___memset_chk", FastImport::Memset}, {"___bzero_chk", FastImport::Bzero},
            {"___tolower", FastImport::ToLower}, {"___toupper", FastImport::ToUpper},
        };
        static const struct { const char* sym; FastImport op; } kMemory[] = {
            {"_memcpy", FastImport::Memmove}, {"_memmove", FastImport::Memmove},
            {"_memset", FastImport::Memset},  {"_bzero", FastImport::Bzero},
            {"_strlen", FastImport::Strlen},  {"_strcmp", FastImport::Strcmp},
            {"_strncmp", FastImport::Strncmp}, {"_memcmp", FastImport::Memcmp},
            {"_mach_absolute_time", FastImport::MachAbsoluteTime},
            // A step along a std::map or std::set, both spellings of each:
            // the iterator's and the const_iterator's.
            {"__ZSt18_Rb_tree_incrementPSt18_Rb_tree_node_base", FastImport::RbNext},
            {"__ZSt18_Rb_tree_incrementPKSt18_Rb_tree_node_base", FastImport::RbNext},
            {"__ZSt18_Rb_tree_decrementPSt18_Rb_tree_node_base", FastImport::RbPrev},
            {"__ZSt18_Rb_tree_decrementPKSt18_Rb_tree_node_base", FastImport::RbPrev},
            // The bridge's own bodies, called by the loop without a stop:
            // see answerInLoop.
            {"_pthread_self", FastImport::PthreadSelf},
            {"_pthread_getspecific", FastImport::GetSpecific},
            {"_pthread_setspecific", FastImport::SetSpecific},
            {"___error", FastImport::Errno},
        };
        for (size_t i = first; i < last; ++i) {
            const std::string& sym = loader_.imports()[i].symbol;
            for (const auto& e : kMemory) {
                if (sym == e.sym) {
                    loopAnswers(i, e.op);
                    break;
                }
            }
            // ___eqdf2 is the shortest name in the table.
            if (sym.size() < 8 || sym.compare(0, 3, "___") != 0) continue;
            for (const auto& e : kArith) {
                if (sym == e.sym) {
                    loopAnswers(i, e.op);
                    break;
                }
            }
            // The comparisons, by name rather than by table: one block of
            // seven per spelling and precision. See floatCompare.
            FloatCmp kind;
            bool vfp = false, single = false;
            if (floatCompareFor(sym.c_str(), &kind, &vfp, &single)) {
                const FastImport block = vfp ? (single ? FastImport::VfpCmpSf
                                                       : FastImport::VfpCmpDf)
                                             : (single ? FastImport::CmpSf
                                                       : FastImport::CmpDf);
                loopAnswers(i, static_cast<FastImport>(static_cast<uint8_t>(block) +
                                                       static_cast<uint8_t>(kind)));
            }
        }
    }

    // ---- and the trap histogram, which the loop writes into as well
    //
    // Here rather than in registerGuestClasses, where it used to be, for two
    // reasons that are both about the array above. It has to be exactly as long
    // as that one, because the interpreter bounds its counting with that array's
    // length and nothing else; and its storage has to be final before the first
    // trap, because the interpreter is handed a pointer to it. Registering
    // classes is too late for the second: m32run runs the image's static
    // initialisers first, and those are guest code.
    //
    // Allocated always and counted only when asked -- one relaxed load of
    // counting_traps_ that the branch predictor gets right every time.
    // Constructed rather than assigned because an atomic is neither copyable
    // nor movable; value initialisation zeroes them. With room for the traps
    // handed out later, which are counted like the rest.
    if (at_load) {
        std::vector<std::atomic<uint64_t>> fresh(room);
        sym_hits_.swap(fresh);
        sym_hits_last_.assign(room, 0);
        if (getenv("IOS32_SYMHIST"))
            counting_traps_.store(true, std::memory_order_relaxed);
        // What an interpreter is handed of the library's imports, with the
        // histogram it counts them in: final now, as the two arrays are.
        static_assert(sizeof(std::atomic<bool>) == sizeof(bool) &&
                          sizeof(std::atomic<uint64_t>) == sizeof(uint64_t),
                      "the library reads the switch and the counts as plain words");
        import_table_.kind = import_kinds_.data();
        import_table_.count = static_cast<uint32_t>(import_kinds_.size());
        import_table_.counting = reinterpret_cast<const bool*>(&counting_traps_);
        import_table_.hits = reinterpret_cast<uint64_t*>(sym_hits_.data());
    }

    // ---- and the guest's own mutexes, which are on neither list
    //
    // The long note above says why _pthread_mutex_lock / _unlock may not join
    // kUnlocked: this bridge takes them first, into an ownership table, a
    // condition variable and three different ways of waiting, and a symbol
    // whose body depends on a mode may not be classified by its cheapest one.
    //
    // What changed is not that answer but the question. The *uncontended*
    // acquire -- a free mutex taken by the running context, and a release by
    // its owner -- needs none of that: it is one compare-and-swap on one
    // word. Everything that has to wait, or that finds another owner, still
    // falls through to exactly the path it took before, with the bridge's
    // section taken at exactly the same place. So the classification here is
    // not "this symbol is pure" but "this symbol has an answer that is", and
    // fastGuestMutex is where the second half of that sentence is decided.
    //
    // Named rather than parsed at the trap for the reason kUnlocked is: the
    // fast path may not spend anything on the symbol's name.
    struct MutexEntry { const char* op; MutexOp how; };
    static const MutexEntry kMutexOps[] = {
        {"lock", MutexOp::Lock},        {"rdlock", MutexOp::ReadLock},
        {"wrlock", MutexOp::Lock},      {"unlock", MutexOp::Unlock},
        {"trylock", MutexOp::Try},      {"tryrdlock", MutexOp::ReadTry},
        {"trywrlock", MutexOp::Try},
    };
    // The settings, read once, at the load.
    if (at_load) {
        guest_mutex_real_ = [] {
            const char* v = getenv("IOS32_GUEST_MUTEX");
            return !v || strcmp(v, "0") != 0;
        }();
        // IOS32_RT_HANDOFF=0: no context waits for a real-time thread, whatever
        // the guest's link date says -- the arm `m32run --rtsched` has to see
        // lose a signal. =1: every guest's real-time threads are waited for,
        // whenever it was linked. See rtHandoffOn.
        rt_env_ = [] {
            const char* v = getenv("IOS32_RT_HANDOFF");
            return !v ? -1 : strcmp(v, "0") == 0 ? 0 : 1;
        }();
        // IOS32_CALLBACKID=1. Off by default: it reads a thread_local on the guest
        // mutex fast path, and on Darwin that is a __tlv_get_addr call, which is
        // the same cost that made the stub-table memo lose. See callback_probe_
        // for what it is asking.
        callback_probe_ = [] {
            const char* v = getenv("IOS32_CALLBACKID");
            return v && strcmp(v, "0") != 0;
        }();
        // IOS32_CALLBACK_IDENTITY=0 puts the borrow back, so that both answers can
        // be run against the same app. See callback_identity_.
        callback_identity_ = [] {
            const char* v = getenv("IOS32_CALLBACK_IDENTITY");
            return !v || strcmp(v, "0") != 0;
        }();
        // IOS32_MUTEX_FAST=0 sends both halves of this change the long way round:
        // the block goes back to where it sat in the chain, and every acquire
        // takes the bridge's section and the table lock as it did before. Same
        // shape as IOS32_SJLJ_FAST and for the same reason -- the two paths are
        // meant to be the same answer at different prices, and the only way to
        // say that is to be able to run both. It is also what prices the change:
        //
        //   m32run --bench-import _pthread_mutex_lock+_pthread_mutex_unlock:200000
        //
        // on a guest whose screen transition makes four million bridge calls inside
        // one guest call with every other guest thread parked.
        mutex_fast_ = [] {
            const char* v = getenv("IOS32_MUTEX_FAST");
            return !v || strcmp(v, "0") != 0;
        }();
    }
    if (at_load) mutex_op_.assign(room, MutexOp::No);
    // Left all-No on the losing arm: fastGuestMutex is still reached and still
    // costs its one vector load, but it has nothing to answer, so every
    // acquire falls through to the section exactly as it did before.
    for (size_t i = first; mutex_fast_ && i < last; ++i) {
        const std::string& sym = loader_.imports()[i].symbol;
        const char* tail = sym.compare(0, 16, "_pthread_rwlock_") == 0
                               ? sym.c_str() + 16
                           : sym.compare(0, 15, "_pthread_mutex_") == 0
                               ? sym.c_str() + 15
                               : nullptr;
        if (!tail) continue;
        for (const MutexEntry& e : kMutexOps) {
            if (strcmp(tail, e.op) != 0) continue;
            publishEntry(&mutex_op_[i], e.how);
            break;
        }
    }

    // ---- and OSSpinLock's word, which dispatch keeps; see there
    //
    // Last, because for a trap handed out after the load this is also what
    // says the rest has been read: such a trap's kind starts as kSpinUnread,
    // and dispatch, which reads the kind before anything else, sends one that
    // still says so here (classifyLateImport).
    if (at_load) spin_kind_.assign(room, kSpinUnread);
    for (size_t i = first; i < last; ++i) {
        const std::string& sym = loader_.imports()[i].symbol;
        const uint8_t kind = sym == "_OSSpinLockLock"     ? 1
                             : sym == "_OSSpinLockTry"    ? 2
                             : sym == "_OSSpinLockUnlock" ? 3
                                                          : cancellationPoint(sym);
        __atomic_store_n(&spin_kind_[i], kind, __ATOMIC_RELAXED);
    }
}
