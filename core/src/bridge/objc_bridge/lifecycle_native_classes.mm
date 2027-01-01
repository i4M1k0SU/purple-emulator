// Part of core/src/bridge/objc_bridge.mm: ObjCBridge's constructor and destructor, and telling a native object and a registered class from anything else.
ObjCBridge::ObjCBridge(GuestMemory& memory, const Loader& loader)
    : memory_(memory), loader_(loader) {
    ++g_generation;
    g_isa_window.store(&memory_, std::memory_order_release);
    session_ = ++sessions_;
    // Every per-process trace budget, back to full for this guest. See
    // resetTrampolineTrace.
    resetTrampolineTrace();
    // Which bits of an isa are its class: asked here, so that the log says
    // before the first object is judged by them. See isa_class.h.
    isaClassMask();
    // The heap a stand-in for a guest function allocates out of. Here rather
    // than reached through the interpreter, because an interpreter learns
    // which bridge it belongs to on the first trap it takes -- so a stand-in
    // that asked it would have let the guest's own function run once, and
    // "once" for a PNG decoder is whichever image happened to be first. See
    // ios32/standins.h.
    ios32_standins_set_heap(&libc_.heap());
    objects_.push_back(nullptr);  // index 0 reserved so no handle equals nil
    objects_retained_.push_back(0);
    objects_shown_.push_back(0);
    // Reserved up front so the vector never moves. Everything that runs a
    // guest thread holds a pointer or reference into it across code that can
    // create another one -- pumpThreads' own `for (GuestThread& t : threads_)`,
    // current_thread_, and the cached target in pthread_join -- and a
    // push_back that reallocates leaves every one of them pointing at a freed
    // buffer. createThread refuses to go past this many, so reserving it here
    // means push_back can never reallocate at all.
    // Both pools, because current_thread_ is a raw pointer into this vector
    // held by other host threads: a push_back that reallocated would leave
    // every one of them naming freed memory.
    threads_.reserve(kMaxGuestThreads + kMaxAdoptedContexts);
    // The guest mutex ownership table. Here rather than in classifyImports so
    // that it exists before anything can look for a slot in it: a lock-free
    // probe answers null on a table that is not there, and the locked form
    // that follows would then have had nothing to claim a slot in. 48 KB, once
    // per session. See GuestMutex.
    mutex_slots_ = std::make_unique<GuestMutex[]>(kGuestMutexSlots);
    // Whether the bridge is held for the length of a callback or only across
    // the bridge calls inside it, read once: a boundary that changed half way
    // through a run is not a boundary. (Every guest thread has a host thread
    // of its own; the cooperative scheduler that was the other arm of a
    // switch read here is gone. See docs/threads.md.)
    wide_section_ = [] {
        const char* v = getenv("IOS32_BRIDGE_WIDE");
        return v && strcmp(v, "0") != 0;
    }();
    if (wide_section_)
        NSLog(@"ios32: the bridge is held for the length of a callback "
              @"(IOS32_BRIDGE_WIDE)");
    // Where this session's own instances begin, which is where the last one's
    // ended. See ownsInstance.
    heap_first_ = heap_next_ = g_heap_next;
    // See serial(). Counted under no lock: sessions are made one at a time, on
    // the main thread.
    static uint64_t sessions_made = 0;
    serial_ = ++sessions_made;
    // Before any guest code runs: its +load and its initialisers may set an
    // appearance as well as its delegate. See beginGuestAppearance.
    beginGuestAppearance();
    noteLauncherSettings();
    g_bridge = this;
    // Asked only on the landing pad of a fault, and it declines at once for a
    // guest with no EXC_BAD_ACCESS port. See raiseGuardFault.
    setGuardFaultHook(&ObjCBridge::guardFaultHook);
    // What TPIDRURO reads in guest code: the running context's TSD array. See
    // tsdBase.
    ios32_guest_tls_base = [] {
        ObjCBridge* b = g_bridge;
        return b ? b->tsdBase() : 0u;
    };
    // Once for the process: -[NSData description] as iOS 9 wrote it, before
    // the first guest object can be described. See installEraDescriptions.
    installEraDescriptions();
    installGuestNamesInDescriptions();
    // Once for the process: the hook is what makes the guest's own class names
    // resolve, and it has to be standing before the first of them is asked for.
    static bool named = false;
    if (!named) {
        named = true;
        objc_setHook_getClass(guestClassForName, &g_next_get_class);
    }
#if TARGET_OS_IPHONE
    // Whenever the main run loop is about to sleep: the guest work that is not
    // a thread -- a block on the main queue, a source, a camera frame -- and
    // the audio queues' finished buffers, which otherwise wait for the next
    // guest callback. See idlePump.
    //
    // It was made for the cooperative scheduler, whose worker threads ran
    // only when pumped: at the end of each drawView alone the movie decoder
    // advanced 3.8 frames a second under a display link presenting 33, on a
    // host that was 96% idle, and bites taken from the run loop's sleep took
    // it to half its frame rate. Every guest thread has a host thread now,
    // and what the observer still does is the list above.
    //
    // IOS32_IDLE_PUMP=0 leaves it out; any other value, or none, puts it in.
    // (The value was once the size of a bite.)
    static const bool idle_pump = [] {
        const char* v = getenv("IOS32_IDLE_PUMP");
        return !v || strtod(v, nullptr) > 0;
    }();
    if (idle_pump) {
        CFRunLoopObserverRef obs = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, kCFRunLoopBeforeWaiting, true, 0,
            ^(CFRunLoopObserverRef, CFRunLoopActivity) {
                if (!in_transition_turn_) idlePump();
            });
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, kCFRunLoopCommonModes);
        idle_observer_ = obs;
    }
    // The end of each turn, where a handle that holds its object for a turn
    // lets it go; see heldForATurn. Before the turn's pool is popped, which
    // the run loop does last of all its observers.
    {
        CFRunLoopObserverRef obs = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopExit, true, 0,
            ^(CFRunLoopObserverRef, CFRunLoopActivity) {
                // Not for a turn taken inside a call of the guest's, whose own
                // turn is not over: see finishTransition.
                if (in_transition_turn_) return;
                sweepTransientHandles();
                sweepWindowsLetGo();
                sweepRootsLetGo();
            });
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, kCFRunLoopCommonModes);
        transient_observer_ = obs;
    }
    // When the main thread sleeps, for a thread that begins behind it (startBehindMain):
    // last of all its observers, after the commit that lays out and draws.
    {
        CFRunLoopObserverContext told = {0, this, nullptr, nullptr, nullptr};
        CFRunLoopObserverRef obs = CFRunLoopObserverCreate(
            kCFAllocatorDefault, kCFRunLoopBeforeWaiting | kCFRunLoopAfterWaiting, true, LONG_MAX,
            [](CFRunLoopObserverRef, CFRunLoopActivity activity, void* bridge) {
                static_cast<ObjCBridge*>(bridge)->mainRests().sleeps(activity == kCFRunLoopBeforeWaiting);
            },
            &told);
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, kCFRunLoopCommonModes);
        rests_observer_ = obs;
    }
    // And the vertical interrupt, on a clock of its own rather than on the
    // guest's frame. See topUpGuestVsync: a timer and not the idle observer,
    // because what this has to keep is a rate, and the observer fires when the
    // main thread happens to be about to sleep -- which under load is exactly
    // when it does not.
    {
        CFRunLoopTimerRef t = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 1.0 / 60.0,
            1.0 / 60.0, 0, 0, ^(CFRunLoopTimerRef) {
                if (!in_transition_turn_) topUpGuestVsync();
            });
        CFRunLoopAddTimer(CFRunLoopGetMain(), t, kCFRunLoopCommonModes);
        vsync_timer_ = t;
    }
    startStallWatch();
#endif
    std::string err;
    memory_.mapRange(kGuestHeapBase, kGuestHeapSize, kProtRead | kProtWrite, &err);
    memory_.mapRange(kMallocHeapBase, kMallocHeapSize, kProtRead | kProtWrite, &err);
    // And the part of it below 0x40000000 that blocks come from first, unless
    // the environment asked for the one arena there used to be. The megabytes
    // between its end and the guest threads' stacks stay unmapped. See
    // kLowMallocBase.
    const bool low_malloc = lowMallocArena();
    if (low_malloc)
        memory_.mapRange(kLowMallocBase, kLowMallocSize, kProtRead | kProtWrite, &err);
    // The slices alone: the main stack the host maps sits directly on top of
    // them, so the run is contiguous without anything more. See
    // kGuestStackTop.
    memory_.mapRange(kCallStackBase, kCallStackSize, kProtRead | kProtWrite, &err);
    // And the guest threads' stacks under them, whole and at once: a slot's
    // stack is an address and not an allocation, and two bounds anywhere in
    // the region never have an unmapped page between them. See
    // kGuestThreadStackTop.
    memory_.mapRange(kGuestThreadStackBase, kGuestThreadStackRegion, kProtRead | kProtWrite, &err);
    setMainFrameFloor(0);
    memory_.mapRange(kMmapArenaBase, kMmapArenaSize, kProtRead | kProtWrite, &err);
    // The FILE handles' slots, one FILE each; see LibcBridge::kFileHandleBase.
    memory_.mapRange(LibcBridge::kFileHandleBase, LibcBridge::kFileHandlePage + 0x100, kProtRead | kProtWrite, &err);
    // And the DIR handles', one DIR each; see LibcBridge::kDirHandleBase.
    memory_.mapRange(LibcBridge::kDirHandleBase, LibcBridge::kDirHandlePage, kProtRead | kProtWrite, &err);
    memory_.commit(&err);
    // The handles' range, readable and still not guest memory. See the isa
    // word in handleFor.
    memory_.openUnlisted(kHandleBase, kHandleLimit * kHandleStride, &err);
    if (memory_.isMapped(LibcBridge::kFileHandleBase))
        memset(memory_.host(LibcBridge::kFileHandleBase), 0, LibcBridge::kFileHandlePage + 0x100);
    if (memory_.isMapped(LibcBridge::kDirHandleBase))
        memset(memory_.host(LibcBridge::kDirHandleBase), 0, LibcBridge::kDirHandlePage);
    libc_.init(&memory_, kMallocHeapBase, kMallocHeapSize, kMmapArenaBase, kMmapArenaSize,
               low_malloc ? kLowMallocBase : 0, low_malloc ? kLowMallocSize : 0);
    // The main context's pthread_self, taken here rather than the first time
    // the guest asks. contextId() used to allocate it lazily, which is an
    // arena bump on a path that is now answered without the bridge lock -- and
    // the guest asks for it three and a half million times a run, so the
    // laziness was buying nothing anyway.
    main_identity_ = allocGuest(kThreadIdentitySize);
    if (main_identity_) clearIdentity(main_identity_);
    // The loader is done by the time a bridge exists -- every host builds one
    // out of a Loader it has already run -- so the import table is complete
    // and the classification can be made once, here. Traps handed out later by
    // Loader::trapForSymbol (dlsym, alcGetProcAddress) are classified by the
    // same rules at their first call; see classifyLateImport.
    classifyImports();
}

ObjCBridge::~ObjCBridge() {
    // shutdown() has normally done this already; a harness that builds a
    // bridge and drops it has not, and a std::thread still joinable at
    // destruction takes the process with it rather than being abandoned.
    stopHostedThreads();
    // And a session that never reached shutdown() leaves the appearance source
    // its own: the next one would record it as the one to put back.
    endGuestAppearance();
    putLauncherTabBarsBack();
    // What a stop left to give back on later turns goes unreturned with a
    // bridge that does not stay for them; see HandlesLeft.
    abandonHandlesLeft();
    // A reaper that fires after this is nobody's business: see
    // bridgeOfGeneration, which answers with what this leaves behind.
    if (g_bridge == this) g_bridge = nullptr;
    // The window readIsa reads straight out of is the one this bridge was
    // given, which can go with it in a harness.
    const GuestMemory* ours = &memory_;
    g_isa_window.compare_exchange_strong(ours, nullptr);
    // And the heap goes with the session that owned it: one process runs many
    // guests, and a stand-in holding the last one's heap would allocate out
    // of freed memory for the next.
    if (ios32_standins_heap() == &libc_.heap()) ios32_standins_set_heap(nullptr);
    for (void* holder : property_holders_) objc_disposeClassPair((Class)holder);
    // The weak references the literals of borrowed host blocks hold, which
    // are cells of their own; see guestBlockForNative.
    for (auto& standin : native_blocks_) {
        if (!standin.second.weak) continue;
        objc_storeWeak(static_cast<id*>(standin.second.weak), nil);
        delete static_cast<id*>(standin.second.weak);
        standin.second.weak = nullptr;
    }
    // And the others this bridge keeps, which shutdown() empties: a weak
    // reference left in the runtime's table names memory this bridge no
    // longer has, and is written when its object goes.
    nameCameraDelegate(nullptr);
    for (const Registration& r : registrations_) endRegistration(r, false);
    registrations_.clear();
}

// Whether a native address is something the Objective-C runtime knows, and so
// something that may be sent a message.
//
// Asked of the runtime rather than guessed at: the first word is masked the
// way an isa is and looked up among the classes actually registered. A
// heuristic -- "the isa points somewhere readable" -- says yes to a struct
// whose first field happens to be a pointer, which is most of them.
//
// The first word is read through the kernel rather than dereferenced, because
// some of these are not addresses at all: AudioConverterNew answered 0x7051000
// on this host and that page is not mapped, so reading an isa out of it ended
// the process one instruction earlier than the retain would have.
//
// The list is rebuilt whenever it has grown, because the guest registers its
// own classes as its image loads and one of those is as good an isa as any
// framework's. Rebuilding is a few hundred microseconds against a handle table
// that gains an entry per distinct object the guest is ever handed.
// The class an address really has, or null when it is not an object at all.
//
// Split out of isNativeObject so that a caller which needs the class does not
// have to ask for it a second time by messaging -- see handleFor, where asking
// twice is what crashed.
static const void* nativeClassOf(const void* obj);

// Whether an address is a class this runtime has actually registered.
//
// Lifted out of isNativeObject so that messageable() can ask it too. The test
// it replaces there -- "the isa is bigger than a guest pointer" -- is
// necessary and was taken for sufficient, and the guest's own bytes read as a
// class are as likely to be large as small: a guest can hand an NSMutableArray
// two different words whose isas read 0xf800000020 and 0x900000020, and one of
// them is under any bound loose enough to be safe.
// Bumped whenever this side registers a class of its own, so that the set
// below knows to be rebuilt without having to ask the runtime whether it grew.
// How often the question below is asked, and how often answering it needed the
// runtime's own list. The second is the expensive one -- a quarter of a
// millisecond a call, measured -- and the ratio is the whole point of the
// arrangement, so both are in the stats line rather than in a comment that
// would go stale the first time somebody changed the backstop.
std::atomic<uint64_t> g_class_asks{0};
std::atomic<uint64_t> g_class_rebuilds{0};
uint64_t ObjCBridge::classListRebuilds() {
    return g_class_rebuilds.load(std::memory_order_relaxed);
}
uint64_t ObjCBridge::classAsks() { return g_class_asks.load(std::memory_order_relaxed); }

// The class an image brought, told by its name and not by the list, or nil.
//
// `meta` is what the address's first word names and `root` what that names, a
// root metaclass this side knows. Off the heap, an address whose first word is
// a metaclass is a class -- or a metaclass itself, where the first word is the
// root one -- and the runtime has it registered where its own lookup of that
// name finds it: a microsecond, against a walk of every class of the process,
// which on an iPad is 70 ms and was a second the first time. Nil for a name
// two classes have and for a class on the heap, whose memory may be a class's
// no longer: those are asked of the list. (Asked of malloc and not of dladdr,
// which takes a tenth of a millisecond to find the symbol nobody asked for.)
//
// The runtime reads what it is asked about, so the metaclass is held to its
// second word first: its superclass, whose isa is the root metaclass too. A
// table that only begins with a metaclass is then not read as one.
static Class classAnImageBrought(const void* cls, const void* meta, const void* root,
                                 const void* (*isaOf)(const void*)) {
    if (malloc_zone_from_ptr(cls) || malloc_zone_from_ptr(meta)) return nil;
    const void* const it_is = meta == root ? cls : meta;
    const void* const above = isaOf(static_cast<const uintptr_t*>(it_is) + 1);
    if (!above || isaOf(above) != root) return nil;
    Class named_by = (Class)const_cast<void*>(it_is);
    if (!class_isMetaClass(named_by)) return nil;
    Class found = classRegisteredAs(class_getName(named_by));
    const bool it = found && ((const void*)found == cls || (const void*)object_getClass(found) == cls);
    return it ? found : nil;
}

// The root class of a hierarchy, by its metaclass `root`, or nil. A root
// metaclass is the one metaclass whose isa is itself, and its superclass is the
// root class, which has none. NSObject's, NSProxy's and Swift's are found so as
// something of each is asked about, and none has to be named. All of that is
// held to first, as in classAnImageBrought: a list's empty head names itself too.
static Class classAtTheTopOf(const void* root, const void* (*isaOf)(const void*)) {
    if (malloc_zone_from_ptr(root)) return nil;
    const void* const top = isaOf(static_cast<const uintptr_t*>(root) + 1);
    if (!top || top == root || malloc_zone_from_ptr(top) || isaOf(top) != root) return nil;
    if (isaOf(static_cast<const uintptr_t*>(top) + 1)) return nil;
    if (!class_isMetaClass((Class)const_cast<void*>(root))) return nil;
    Class found = classRegisteredAs(class_getName((Class)const_cast<void*>(root)));
    return (const void*)found == top ? found : nil;
}

// `note` says the caller has just registered `cls`: it is added to the known
// set rather than answered about, and nothing is invalidated. See
// noteClassRegistered.
//
// `peek` asks only whether `cls` is in the known set as it stands: nothing is
// counted, the runtime's list is not read and nothing is remembered about an
// address that is not there. A no is "not known to be", never "is not"; see
// readIsa, the one that asks it.
static bool isRegisteredClass(const void* cls, bool note = false, bool peek = false) {
    if (!cls) return false;
    // A tagged pointer is an object by construction and never a class, and it
    // is settled here rather than remembered: the value is in the pointer, so
    // every NSNumber and every short NSString is an address nothing has seen
    // before. They were the miss path's real traffic. A sample of a guest's tab
    // switch spent 67 of its 245 busy samples in objc_getClassList under one
    // -[NSDictionary enumerateKeysAndObjectsUsingBlock:], walking every class
    // in the process once per tagged value in the dictionary -- and filling the
    // negative cache with addresses that can never come back.
    if (reinterpret_cast<uintptr_t>(cls) >> 63) return false;
    static std::mutex mutex;
    static std::unordered_set<const void*> classes;
    static std::unordered_set<const void*> not_classes;
    static uint32_t images = 0;
    // How many the runtime's list held last time, with those noted since, and
    // how many were ever noted.
    // A list that has only grown is still every class the old one named, so
    // the set is added to rather than emptied and refilled -- refilling it was
    // more of a rebuild than reading the list itself in the sample, 80 of the
    // 136 samples against 56. Emptying stays for the case that makes it
    // necessary, a list that has shrunk, which means a class went away.
    static uint64_t last_count = 0, noted = 0;
    if (peek) {
        std::lock_guard<std::mutex> lock(mutex);
        return classes.count(cls) != 0;
    }
    if (!note) g_class_asks.fetch_add(1, std::memory_order_relaxed);
    // The metaclass alongside a class, for the same reason the rebuild takes
    // both: +alloc arrives here with the class as its receiver.
    auto known = [&](Class c) {
        for (const void* one : {(const void*)c, (const void*)object_getClass(c)}) {
            classes.insert(one);
            not_classes.erase(one);
        }
    };
    if (note) {
        std::lock_guard<std::mutex> lock(mutex);
        known((Class)const_cast<void*>(cls));
        // So that a later rebuild, which compares against what the runtime
        // itself reports, does not read the larger set as a list that shrank.
        ++last_count;
        ++noted;
        return true;
    }

    // Asking the runtime is not a cheap question. objc_getClassList takes the
    // runtime's own lock and walks every image's class list, and on a modern
    // libobjc it realises every class it finds on the way: measured on this
    // machine against Foundation alone, with 9,634 classes, **252 microseconds
    // a call**, and a phone with UIKit up has several times as many. What used
    // to happen was one of those per *miss* -- and a miss is the common case,
    // because every word the guest hands over that is not an object arrives
    // here, and so does every guest address and every plain integer.
    //
    // A guest that sent about 850 messages a second on the phone was running
    // 0.1--0.7 million instructions a second while it did, a hundredth
    // of what this interpreter is worth. At a quarter of a millisecond a miss,
    // the misses alone are the second. The phone's own log says the rest: "the
    // main thread has not returned to its run loop for 16 s", and a guest block
    // holding the turn for 9.8 s while a framework's callback was refused.
    //
    // So both answers are remembered, and the expensive question is asked once
    // per address this has never seen rather than once per miss. What it must
    // not do is *guess* on an address it has not seen: answering false for a
    // class that is really registered tells guestShellFor there is no shell to
    // build, and a Swift guest is then handed a handle where it expects an
    // object it can read the isa out of -- which is the one thing this whole
    // arrangement exists to prevent. Tried, measured, and it hung: the app
    // stopped inside applicationDidBecomeActive: with the turn held for eight
    // minutes.
    //
    // Called with the lock held, which is let go while the runtime's list is
    // read. Reading it realises every class, and a class of Swift's is
    // initialised as it is realised: +initialize is inherited, so where a
    // guest's category gives a framework's class one, that code runs on this
    // thread in the middle of the list, and what the bridge asks about its
    // first message comes here again. With the lock kept, an app whose category
    // on UIView has a +initialize waited for itself on its first launch.
    auto rebuild = [&](std::unique_lock<std::mutex>& lock) {
        g_class_rebuilds.fetch_add(1, std::memory_order_relaxed);
        const uint64_t noted_before = noted;
        lock.unlock();
        unsigned count = 0;
        Class* const all = objc_copyClassList(&count);
        lock.lock();
        if (count < last_count - (noted - noted_before)) classes.clear();
        last_count = count + (noted - noted_before);
        for (unsigned i = 0; i < count; ++i) {
            classes.insert(static_cast<const void*>(all[i]));
            // A metaclass is what a class's own isa points at, and a class is
            // an object like any other -- +alloc arrives here as one.
            classes.insert(static_cast<const void*>(object_getClass(all[i])));
        }
        free(all);
        // What was not a class is still not a class unless it has just become
        // one, and the new list says exactly which those are. Emptying the
        // negative half instead would throw the answer away every time this
        // side registers one of the guest's classes -- and it registers a
        // thousand of them at boot, each one costing every address seen so far
        // its quarter of a millisecond again.
        for (auto it = not_classes.begin(); it != not_classes.end();) {
            it = classes.count(*it) ? not_classes.erase(it) : std::next(it);
        }
    };

    // Most addresses never reach the list, and the ones that do not are settled
    // without a guess, by the address's isa and the two after it. They are read
    // the way isNativeObject reads one: with vm_read_overwrite, so a word that
    // is not an address answers rather than faulting. In objc4 every
    // metaclass's isa is the root metaclass, and the root metaclass's isa is
    // itself. So from a class C the chain is C -> M_C -> Root -> Root, and from
    // an instance of C it is obj -> C -> M_C -> Root: the last two steps are
    // equal for a class and are not for an instance, unless C is a root class,
    // which is known once its metaclass has been met. See classAtTheTopOf.
    //
    // A page test was tried here and taken out again: classes appear without an
    // image loading and without this side registering one -- KVO makes a
    // subclass, Swift realises a generic's metadata, a library calls
    // objc_allocateClassPair -- and each of those lands on a page nothing has
    // seen, is answered "not a class", and the guest is handed a plain handle
    // where it wanted an object it could read. So what has a class's shape is
    // looked up, by name where an image brought it and in the list where not.
    auto isaOf = [](const void* at) -> const void* {
        uintptr_t isa = 0;
        vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(),
                              reinterpret_cast<vm_address_t>(at), sizeof isa,
                              reinterpret_cast<vm_address_t>(&isa),
                              &got) != KERN_SUCCESS ||
            got != sizeof isa) {
            return nullptr;
        }
        return classInIsa(isa);
    };
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (classes.count(cls)) return true;
        // An image that has come since may have brought the class.
        if (const uint32_t now = _dyld_image_count(); now != images) {
            images = now;
            not_classes.clear();
        }
        if (not_classes.count(cls)) return false;
    }
    const void* meta = isaOf(cls);
    const void* root = meta ? isaOf(meta) : nullptr;
    if (!root || isaOf(root) != root) return false;
    bool root_known = false;
    {
        std::lock_guard<std::mutex> lock(mutex);
        root_known = classes.count(root) != 0;
    }
    Class top = root_known ? nil : classAtTheTopOf(root, isaOf);
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (top) known(top);
        root_known = root_known || top;
        if (classes.count(cls)) return true;
        // An instance of a root class: a bare NSObject, which guests lock on.
        if (classes.count(meta) && !class_isMetaClass((Class)const_cast<void*>(meta))) return false;
    }
    Class brought = root_known ? classAnImageBrought(cls, meta, root, isaOf) : nil;
    std::unique_lock<std::mutex> lock(mutex);
    if (brought) {
        known(brought);
        return true;
    }
    rebuild(lock);
    if (classes.count(cls)) return true;
    // Bounded. Emptying it costs the next sighting of each address in it one
    // more reading of the list, which is what it cost the first time.
    if (not_classes.size() > (1u << 17)) not_classes.clear();
    not_classes.insert(cls);
    return false;
}

// Tells the cache above about a class this side has just registered.
//
// A registration used to invalidate the whole cache, which is right in the
// sense that the runtime's list really has changed and wrong in every other:
// a launch registers a thousand of the guest's classes, so a thousand times
// the next question walked every class in the process. It was the largest
// single cost in a 25-second sample of a guest's boot -- 949 samples in
// foreach_realized_class, more than everything the guest itself ran.
//
// The class that changed is known at the moment it changes, so it is put in
// directly. Everything that appears some other way -- a KVO subclass, Swift
// realising a generic's metadata, a library's own objc_allocateClassPair --
// is still found by the miss path, which is what it is for.
void noteClassRegistered(const void* cls);

void noteClassRegistered(const void* cls) { isRegisteredClass(cls, true); }

// An object's isa, read once and without being able to fault.
//
// vm_read_overwrite is a mach trap, and this is the hottest read in the
// process: a message send asks for the receiver's class, and a guest can send
// eight million messages in a session. It stays a trap all the same. The
// obvious shortcut -- memcpy when the address is inside the guest's own window
// -- is not safe here: that window is four gibibytes reserved PROT_NONE with
// pieces made readable as the guest asks for them, so an address inside it is
// not necessarily an address that can be read, and the answer to "can this be
// read" is the whole question. messageable() took that shortcut, and a guest
// that gave INT_MAX where a path would be ended the launcher.
//
// What was wrong was asking twice. nativeClassOf called isNativeObject, which
// read the isa, validated it and threw it away, and then read the same word
// again: two traps for one question, on every send. A sample of the host
// running such a guest had vm_read_overwrite under nativeClassOf as the largest
// single thing on the main thread -- larger than the interpreter it is there to
// serve -- and one read halves it.
//
// The half that is left is the in-window case, and it is not small: a version
// of this that memcpy'd there dropped the remaining samples by a further
// third before it was withdrawn as unsafe. Making it safe needs a mapped test
// that is O(1); GuestMemory::isMapped is a linear walk of the regions and
// belongs to a session another thread may be replacing, so it is not that
// test.
//
// GuestMemory::readable is: a binary search of a table published whole and
// never edited, of the readable regions only, and withdrawn before reset()
// closes a page. In a guest that thinks on a thread per move, every step of
// its search a guest-to-guest send, a sample of those threads had
// vm_read_overwrite under nativeClassOf in 964 of the 1,350 samples spent
// sending -- the receiver a guest instance, in the window, every time.

// How many isa reads went through the kernel; see ObjCBridge::isaKernelReads.
static std::atomic<uint64_t> g_isa_kernel_reads{0};

static bool readIsa(const void* obj, uintptr_t* out) {
    if (const GuestMemory* w = g_isa_window.load(std::memory_order_acquire)) {
        const uintptr_t at = reinterpret_cast<uintptr_t>(obj);
        const uintptr_t base = reinterpret_cast<uintptr_t>(w->base());
        if (base && at >= base && at - base < GuestMemory::kAddressSpace &&
            w->readable(at - base, sizeof *out)) {
            std::memcpy(out, obj, sizeof *out);
            return true;
        }
    }
    // A class the runtime has registered, which is what the receiver of every
    // class method and every +alloc is. It is outside the window, so it went
    // to the trap below: half a microsecond a send, where the rest of a send
    // from guest code to one of its own class methods is a quarter of that.
    //
    // A class in isRegisteredClass's set is the runtime's own record and is
    // read where it stands. The set is filled from the runtime's list and
    // from what this side registers, and nothing here gives a class back:
    // the guest's objc_disposeClassPair is answered by keeping the class (see
    // there). A framework that disposed of one of its own would leave an
    // address the next rebuild drops, and the set's users already read a
    // class found in it -- class_isMetaClass, class_getSuperclass -- so this
    // load reads nothing they do not. An instance is never in the set, and
    // its read stays the trap. IOS32_CLASS_ISA_DIRECT=0 sends a class's read
    // through the kernel again.
    static const bool class_direct = [] {
        const char* v = getenv("IOS32_CLASS_ISA_DIRECT");
        return !(v && v[0] == '0' && !v[1]);
    }();
    if (class_direct && isRegisteredClass(obj, false, true)) {
        std::memcpy(out, obj, sizeof *out);
        return true;
    }
    // IOS32_ISA_MALLOC: an experiment, off unless asked for. The trap below is
    // what is left of a send to a framework's object once the rest is cheap:
    // two a send, and under `m32run --plainstruct` a -size was 2 us with them
    // and half a microsecond without. malloc_size answers zero for an address
    // no zone owns and reads nothing at the address to say so, and a block a
    // zone owns is mapped -- but a block freed on another thread between the
    // question and the read is not held there by anything, which the trap
    // does not care about. Measured on the Mac's allocator only.
    static const bool ask_malloc = getenv("IOS32_ISA_MALLOC") != nullptr;
    if (ask_malloc && malloc_size(obj) >= sizeof *out) {
        std::memcpy(out, obj, sizeof *out);
        return true;
    }
    // Counted, because this is the read that costs: see isaKernelReads.
    g_isa_kernel_reads.fetch_add(1, std::memory_order_relaxed);
    vm_size_t got = 0;
    return vm_read_overwrite(mach_task_self(),
                             static_cast<vm_address_t>(
                                 reinterpret_cast<uintptr_t>(obj)),
                             sizeof *out, reinterpret_cast<vm_address_t>(out),
                             &got) == KERN_SUCCESS &&
           got == sizeof *out;
}

uint64_t ObjCBridge::isaKernelReads() {
    return g_isa_kernel_reads.load(std::memory_order_relaxed);
}

uint64_t ObjCBridge::sendCifsPrepared() {
    return g_send_cifs_prepared.load(std::memory_order_relaxed);
}

// A class the runtime made after the class list was read and never added to
// it: a Swift generic class's instantiation, which libswiftCore realises on
// first use and objc_getClassList never names. iOS 27's Foundation is partly
// Swift, so a dictionary a framework hands over can hold one -- a value whose
// class is a heap address no image owns. Such a value went to the guest as a
// handle whose word reads as no class, and the dictionary's Swift bridging
// read that word as metadata and faulted at 0x10.
//
// Recognised by its shape rather than asked: its isa is a metaclass whose isa
// is a root metaclass this side has registered, and whose own isa is itself.
// Three words read with readIsa, which cannot fault, and nothing sent. A
// class that passes is noted as registered, so the question is asked once.
static bool isRuntimeMadeClass(const void* cls) {
    if (!cls || (reinterpret_cast<uintptr_t>(cls) >> 63)) return false;
    static std::mutex mutex;
    static std::unordered_set<const void*> refused;
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (refused.count(cls)) return false;
    }
    uintptr_t word = 0;
    const void* meta = readIsa(cls, &word) ? classInIsa(word) : nullptr;
    const void* root = meta && readIsa(meta, &word) ? classInIsa(word) : nullptr;
    const void* again = root && readIsa(root, &word) ? classInIsa(word) : nullptr;
    // Registered before anything is asked of it: class_isMetaClass reads the
    // class, and only a class this side already knows may be read that way.
    const bool shaped = root && again == root && meta != cls && isRegisteredClass(root) &&
                        class_isMetaClass((Class)const_cast<void*>(root));
    if (shaped) {
        isRegisteredClass(cls, true);
        return true;
    }
    std::lock_guard<std::mutex> lock(mutex);
    if (refused.size() < 4096) refused.insert(cls);
    return false;
}

// Whether an object's class may be vouched for by its shape alone, as
// isRuntimeMadeClass vouches: not where the object is in the guest's window.
//
// No allocator of the host's puts anything in the window. Every host object
// there is one this side made: an instance of one of the guest's classes,
// which this side registered, or of a class the guest named to the runtime's
// functions (class_createInstance, NSAllocateObject, NSCopyObject,
// object_setClass), which it had from a framework's object. Such a class is one the runtime lists, or --
// a Swift generic's instantiation -- one registered when a send to that
// object read its class; an instance in the window of one the guest named
// without ever messaging an object of it is refused as guest bytes now,
// where the census's shape test let it through.
//
// Everything else in the window is the guest's bytes, whose first word is
// the guest's to write: a store into an instance's isa leaves the guest's
// word below what the host's isa kept above it, and bytes that are no object
// can hold anything. Read as one word, such a word is a host address nobody
// chose, and the shape passes for more than a class: a pointer to a
// metaclass anywhere (the last word of a metaclass's class_rw_t, on the
// Mac's malloc) and every instance of a root class. What passes is
// registered for good, messageable() then takes the bytes for an object,
// and the send that follows reads a class that is none and faults.
// messageable() itself never asked the shape; nothing that judges an object
// in the window asks it now.
static bool mayBeRuntimeMade(const void* obj) {
    const GuestMemory* w = g_isa_window.load(std::memory_order_acquire);
    if (!w) return true;
    const uintptr_t at = reinterpret_cast<uintptr_t>(obj);
    const uintptr_t base = reinterpret_cast<uintptr_t>(w->base());
    return !(base && at >= base && at - base < GuestMemory::kAddressSpace);
}

static bool isNativeObject(const void* obj) {
    uintptr_t addr = reinterpret_cast<uintptr_t>(obj);
    if (!addr) return false;
    // A tagged pointer has no isa to read; it is an object by construction.
    if (addr >> 63) return true;
    uintptr_t isa = 0;
    if (!readIsa(obj, &isa)) return false;
    const void* cls = classInIsa(isa);
    return isRegisteredClass(cls) || (mayBeRuntimeMade(obj) && isRuntimeMadeClass(cls));
}

bool ObjCBridge::nativeObject(const void* obj) const { return isNativeObject(obj); }

static const void* nativeClassOf(const void* obj);

// A toll-free bridged object whose CF header is gone.
//
// A freed block on this malloc keeps its first word, so a dead NSCFTimer still
// has an isa that isNativeObject accepts. Its second word is what is lost: the
// CF info every live CF object carries, its type ID and its count, which the
// free left zero. CF reads a zero there as "an Objective-C object", so
// CFGetRetainCount sent the timer -retainCount; NSCFTimer's -retainCount is
// CFGetRetainCount; and the two called each other as tail calls for ever,
// with no stack growing to end it. A session's stop sat in exactly that, on a
// timer the guest had over-released, for as long as it was left -- no bound on
// the give-back could end a call that never returns.
//
// Asked only of a class with a -retainCount of its own. Every bridged class
// has one, because it forwards to CF, and an object on NSObject's never reaches
// CF at all, so its second word is an ivar and says nothing. A class of the
// guest's or a framework's that counts for itself and happens to keep a zero
// there is misjudged; that is one object not given back, which is a leak and
// not a stop that never finishes.
static bool cfHeaderIsGone(const void* obj) {
    const uintptr_t addr = reinterpret_cast<uintptr_t>(obj);
    if (!addr || (addr >> 63)) return false;
    const void* cls = nativeClassOf(obj);
    if (!cls) return false;
    static const IMP plain =
        class_getMethodImplementation([NSObject class], @selector(retainCount));
    if (class_getMethodImplementation((Class)cls, @selector(retainCount)) == plain) {
        return false;
    }
    uint64_t info = 0;
    vm_size_t got = 0;
    if (vm_read_overwrite(mach_task_self(), static_cast<vm_address_t>(addr + 8),
                          sizeof info, reinterpret_cast<vm_address_t>(&info),
                          &got) != KERN_SUCCESS ||
        got != sizeof info) {
        return true;
    }
    return info == 0;
}

// The class an isa word names, where this side can vouch for it: one the
// runtime has registered, or -- for an object outside the guest's window
// (`runtime_made`; see mayBeRuntimeMade) -- one it made at run time.
// nativeClassOf is this of an object's own word; a send that has read the
// word for a question of its own -- whether the guest wrote it -- asks here
// rather than read it twice.
static const void* nativeClassInIsa(uintptr_t isa, bool runtime_made) {
    const void* cls = classInIsa(isa);
    return isRegisteredClass(cls) || (runtime_made && isRuntimeMadeClass(cls)) ? cls : nullptr;
}

static const void* nativeClassOf(const void* obj) {
    uintptr_t addr = reinterpret_cast<uintptr_t>(obj);
    if (!addr) return nullptr;
    // A tagged pointer's class is not in its bits and nothing here needs it;
    // the callers only ask in order to compare against one class.
    if (addr >> 63) return nullptr;
    // Once. This used to ask isNativeObject, which read the isa and threw it
    // away, and then read the same word again -- two traps for one question.
    uintptr_t isa = 0;
    if (!readIsa(obj, &isa)) return nullptr;
    return nativeClassInIsa(isa, mayBeRuntimeMade(obj));
}

// Whether a validated class is `want`, or descends from it.
//
// Walked rather than asked, because asking means -isKindOfClass: and that is a
// message: it dispatches through the object, and an address that satisfied
// every check this side can make is still not a promise that the thing behind
// it is a live, well formed object. The host has crashed inside
// objc_opt_isKindOfClass on exactly that -- validated, then messaged, then a
// fault at 0x1e several frames under anything that could name the send.
// class_getSuperclass on a class this process has registered touches only the
// class, which does not move and is not freed.
static bool classDescendsFrom(const void* cls, Class want) {
    if (!cls || !want) return false;
    for (Class c = (Class)cls; c; c = class_getSuperclass(c)) {
        if (c == want) return true;
    }
    return false;
}
