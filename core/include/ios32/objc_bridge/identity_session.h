// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: a thread's identity, slots and the heap, the session, the guest's links, and appearance.
    // The block behind an identity, big enough for what a runtime keeps in
    // front of its own per-thread record. Darwin's 32-bit pthread_t has its
    // cleanup stack at offset 4; the rest of the first 256 bytes is slack so a
    // different runtime's reach lands here too rather than in something live.
    // After them, the thread's TSD array: see tsdBase.
    static constexpr uint32_t kThreadIdentitySize = kThreadTsdOffset + kThreadTsdSlots * 4;
    // An identity's block as a new thread finds it: zero, apart from TSD slot
    // 0, which on Darwin is the thread's own pthread_t.
    void clearIdentity(uint32_t identity);
    // Live guest threads. Slots of finished threads are recycled, so this
    // bounds how many run at once rather than how many the guest may ever
    // create.
    //
    // Sixteen, because eight was a number an app of this era reaches. A Unity
    // guest can load two catalogs as two overlapping WWW downloads and give
    // each a thread of its own; on top of Unity's own -- the audio decoder,
    // two job workers, Mono's finalizer and collector, the main context's own
    // worker -- the second download is the ninth thread, and it was refused.
    // Measured: the refusal lands 51 ms after the second download starts, the
    // catalog never arrives, and the list it fills stays empty for as long as
    // you leave it. See the line createThread's caller now prints.
    //
    // A device really would refuse eventually, so this is a bound and not a
    // removal; what it is not is a bound tighter than a real phone's. The cost
    // is a 256 KB guest stack per live thread (kGuestThreadStackSize) out of a
    // guest heap measured at 118 MB of 805 MB on a guest, and a host thread
    // each.
    //
    // Sixteen was still tighter than a phone. An engine whose job system starts
    // a worker per task family on top of its streaming and audio threads got
    // EAGAIN from the seventeenth pthread_create, used the thread object it had
    // not checked, and faulted in its first frame touching 0xc.
    // Sixty-four is 16 MB of guest stacks at the very worst. (32 MB since a
    // stack became 512 KB, and address space rather than heap: the stacks have
    // a region of their own, a slot each. See kGuestThreadStackSlots, which
    // has to be this plus kMaxAdoptedContexts.)
    static constexpr size_t kMaxGuestThreads = 64;
    // And live adopted contexts, counted separately.
    //
    // They share the table -- an adopted context has to be found by
    // threadForIdentity and has to have a locks_held of its own -- but they
    // must not share the *bound*. A callback that adopts and does not come
    // back holds its slot for as long as it runs, and the guest's own
    // threadMain is exactly that shape: an NSThread whose body is a run loop.
    // Eight of those and createThread would have nothing left, which is a
    // failure the comment there already describes from the last time it
    // happened: every later pthread_create fails silently, CRI's servers stay
    // parked, and the scene never changes.
    //
    // Measured, with the two pools made one again: `8 of 8 callback contexts
    // taken; the guest had room for 8 threads before and 0 with all of them
    // inside`. Kept apart, the same line reads 8 and 8. Free slots are shared,
    // which is right -- a slot nobody is inside belongs to whoever asks next.
    static constexpr size_t kMaxAdoptedContexts = 8;
    // What a thread's body leaves of the guest's threads' room when it takes
    // a context out of it. A body that finds all of the callback pool taken
    // is given one of the guest's own slots -- see adoptGuestContext -- and
    // that must not be how pthread_create comes to answer EAGAIN: the last
    // eight are pthread_create's alone, and a body that would take one of
    // them borrows the main identity, as every body past the pool once did.
    static constexpr size_t kThreadBodyReserve = 8;
    // Which of them the running host thread is currently advancing, or null
    // for the main context.
    //
    // Per thread, for the reason bridge_depth_ is: it is written by the host
    // thread a context is on -- hostedThreadMain for a guest thread,
    // adoptGuestContext for a callback -- and read from inside a trap that
    // thread takes. What it buys is contextId() -- _pthread_self, 37.9% of
    // every trap the benchmark mix makes -- becoming a load of this thread's
    // own slot, which is what lets it be answered outside the bridge's
    // critical section.
    static thread_local GuestThread* current_thread_;
    // Whether this host thread runs one guest context of its own, which is the
    // whole of what decides how a guest mutex it cannot have is waited for:
    // true on a guest thread's host thread and on a thread a callback adopted
    // a context on, false on the main context, which waits only for a holder
    // that is sure to let go. Set by hostedThreadMain and adoptGuestContext.
    static thread_local bool own_host_thread_;
    // The signal whose guest handler this thread is inside, or nought. A fault in one is
    // not delivered again -- the handler is what was supposed to deal with the
    // first, and delivering the second would be a loop with the app's own
    // reporter at the bottom of it.
    static thread_local int in_signal_handler_;
    // The siginfo_t the guest is handed, one per thread, allocated on the
    // first delivery. Darwin's 32-bit one is a hundred and four bytes; three
    // fields of it are filled -- the number, the code and the address -- and
    // the rest is zero, which is what a handler reading anything else would
    // find on a device where nothing set it either.
    static thread_local uint32_t siginfo_cell_;
    // The ucontext and the mcontext behind it, one pair per thread. See
    // deliverGuestSignal for the layout and for what is filled.
    static thread_local uint32_t ucontext_cell_;
    // Where the fault that is being handled was, for the return from the
    // handler to tell "resume elsewhere" from "fault again"; see
    // returnFromGuestSignal.
    static thread_local uint32_t signal_fault_pc_;
    std::atomic<uint64_t> signals_delivered_{0};

    // See structReturnSlot. Wide enough for the largest struct the frameworks
    // hand about -- CATransform3D, sixteen guest floats -- and allocated at
    // each level only if some method there ever returns one.
    static constexpr uint32_t kStructReturnSlot = 64;
    std::vector<uint32_t> struct_ret_slots_;

    // See wideArgSlot. Eight bytes each, and more of them than any selector
    // these apps send has arguments.
    static constexpr size_t kWideArgSlots = 16;
    std::vector<uint32_t> wide_arg_slots_;
    // The guest's slot behind each cell, by the same level; see lendWideArgSlot.
    std::vector<std::array<uint32_t, kWideArgSlots>> wide_arg_lent_;

    // The object heap this session was given: where its slice starts, and how
    // far the process as a whole has got. Both are needed -- the first tells an
    // earlier session's instance from this one's, the second is what heapUsed
    // reports.
    uint32_t heap_first_ = kGuestHeapBase;
    uint32_t heap_next_ = kGuestHeapBase;
    // Blocks out of this session's slice that the guest has finished with,
    // ready to be issued again, by the size they were issued at. Instances of
    // one class are all the same size, so an app in a loop meets its own last
    // block almost every time and the list stays short.
    //
    // Per session, not per process: an address this session hands out has to
    // stay at or above heap_first_, which is the whole of how ownsInstance and
    // the teardown tell one session's objects from another's.
    std::unordered_map<uint32_t, std::vector<uint32_t>> heap_free_;
    // Every block allocGuest has issued, by address, for malloc_size. Entries
    // persist across recycling -- the recycled block keeps its size.
    std::unordered_map<uint32_t, uint32_t> alloc_sizes_;
    // The literals handed to the guest for host blocks, by literal address,
    // and what each stands for. See guestBlockForNative.
    struct NativeBlockStandIn {
        void* block;
        std::string encoding;
        // The block is in its caller's frame and has not been copied: the
        // literal is good until the call it was passed for returns. See
        // NativeBlockScope.
        bool scoped = false;
        // The block is on the heap and somebody else's: a weak reference to
        // it, in a cell of its own (an `id*`), and no reference of this
        // side's. Null for a block this side holds, and for a scoped one.
        void* weak = nullptr;
    };
    std::unordered_map<uint32_t, NativeBlockStandIn> native_blocks_;
    std::unordered_map<void*, uint32_t> native_block_addrs_;
    // How many of them are scoped or borrowed, so a guest that keeps a block
    // asks the table only while there is one to find; and how many are
    // borrowed, with the count at which those that have gone are looked for.
    uint32_t unowned_native_blocks_ = 0;
    uint32_t borrowed_native_blocks_ = 0;
    uint32_t borrowed_sweep_at_ = 64;
    uint32_t dead_native_block_calls_ = 0;
    void* liveNativeBlock(const NativeBlockStandIn& entry, bool* retained) const;
    void forgetNativeBlock(uint32_t literal);
    void sweepBorrowedNativeBlocks();
    // What each shell stood for when it was made, by shell address. Only for
    // the failure path: an object that dies under a shell says nothing about
    // itself afterwards, and its class at the crossing is the whole clue.
    std::unordered_map<uint32_t, std::string> shell_names_;
    // The isa each shell was made with. A shell whose first word is no longer
    // this has been written over -- which is a different fault from a guest
    // reading past the end of one, and the two are indistinguishable in a
    // register dump without it.
    std::unordered_map<uint32_t, uint32_t> shell_isa_;
    // The containers made with null callbacks. See noteHoldsPlainPointers,
    // and the guard in msgSend that reads it. A mutex of its own because the
    // CF constructors are answered on whichever thread the guest called them
    // from and the guard is read on whichever thread is sending.
    // The sides, as kPlainKeys and kPlainValues, and whether there are
    // callbacks of the guest's own to run for one of them.
    static constexpr uint8_t kPlainKeys = 1, kPlainValues = 2, kGuestCalled = 4;
    std::unordered_map<const void*, uint8_t> plain_pointer_containers_;
    std::atomic<bool> any_plain_containers_{false};
    mutable std::mutex plain_pointer_containers_mutex_;
    // Dispatch groups: the guest cells this side made, what each still owes,
    // and the blocks waiting for one to empty. See _dispatch_group_create.
    std::unordered_set<uint32_t> dispatch_groups_;
    struct GroupWaiter { uint32_t queue; uint32_t block; bool owned = false; };
    std::unordered_map<uint32_t, std::vector<GroupWaiter>> group_waiters_;
    // How many references the guest has taken on a host object *through this
    // bridge*, by object. A release it never earned is declined; see
    // guestMayRelease.
    std::unordered_map<const void*, uint32_t> guest_owed_;
    mutable std::mutex guest_owed_mutex_;
    // How many -release messages each object was sent that the ledger had
    // nothing for, since the guest last took a reference of it: releases that
    // were declined and that the guest believes happened. -retainCount is
    // answered less these; see guestRetainCount. Under guest_owed_mutex_.
    std::unordered_map<const void*, uint32_t> guest_declined_;
    // The addresses of what has died since the records kept by address were
    // last gone through, under the same lock. See dropRecordsOfTheGone.
    std::vector<const void*> gone_;
    std::atomic<bool> any_gone_{false};
    void noteGone(const void* obj);
    void dropRecordsOfTheGone();
    // The objects whose last guest reference is waited for, each until it is
    // let go of or dies. See watchForLastReference. Under guest_owed_mutex_.
    std::unordered_set<const void*> watched_for_last_;
    std::atomic<uint64_t> last_references_let_go_{0};
    // And the guest's own instances waited for the same way, each with the
    // references the guest has been counted taking. A few, read without a
    // lock: they are asked at every retain and release the guest sends an
    // instance of its own while one is watched. See
    // watchInstanceForLastReference; written under guest_owed_mutex_.
    struct WatchedInstance {
        std::atomic<const void*> obj{nullptr};
        std::atomic<int32_t> refs{0};
    };
    WatchedInstance watched_instances_[4];
    std::atomic<bool> any_watched_instances_{false};
    bool instanceGaveBack(const void* obj, bool to_a_pool);
    void watchWindowOfTheGuestsOwn(uint32_t word);
    // And how many were declined in all, by class and in total, for the log:
    // what was said of each class so far and what the last heartbeat had
    // counted. See noteDeclinedRelease. Under guest_owed_mutex_ too.
    struct DeclinedOf { uint64_t count = 0; uint64_t reported = 0; };
    std::unordered_map<std::string, DeclinedOf> declined_by_class_;
    // See declinesUnownedRelease.
    std::atomic<uint64_t> unowned_releases_declined_{0};
    std::atomic<uint64_t> unowned_typed_releases_passed_{0};
    // The guest's __weak variables that name one of its own instances, both
    // ways round: what each slot names, and the slots naming each instance.
    // See noteGuestWeakSlot.
    std::unordered_map<uint32_t, uint32_t> guest_weak_referent_;
    std::unordered_map<uint32_t, std::unordered_set<uint32_t>> guest_weak_slots_;
    std::mutex guest_weak_mutex_;
    // ...and the ones freed most recently, which are not offered yet. See
    // recycleInstance: a guest writing through a pointer it has released is a
    // fault this has met, and it stays harmless only while nothing else has
    // been put where it points. This many is about thirty seconds of a guest,
    // which is many times longer than a stale write outlives its release, and
    // it holds back 440 KB of the 192 MB -- measured, by shrinking the heap
    // until the quarantine was the thing that filled it.
    // Wide enough that a block sits dead for a long time before it is reissued:
    // an autorelease pool on a framework's thread can hold an instance well
    // past its last release, and the pool's own release must land on the
    // corpse mark, not on whoever lives there next. Sixty-five thousand
    // blocks at the launch's typical sizes is a few megabytes of grace.
    static constexpr size_t kHeapQuarantine = 65536;
    std::deque<std::pair<uint32_t, uint32_t>> heap_quarantine_;
    // Both of the above. The last release of a guest instance can happen on a
    // framework's thread, well outside the guest turn -- the same reason the
    // handle table carries a lock of its own.
    mutable std::mutex heap_mutex_;
    // The interpreter a re-entrant call continues on -- per host thread,
    // because that is what it has always named.
    //
    // It used to be one shared slot, and the two things it was doing were not
    // the same thing. `dispatch` writes it so that a shim which calls back
    // into the guest knows whose stack to continue on: a fact about the thread
    // that trapped. `callGuest` *read* it as a yes/no -- "is there an
    // interpreter context at all" -- and refused when it was null, which is a
    // fact about the session. Made per-thread with that test left as it was,
    // every callback arriving on a framework's own thread would be declined,
    // because such a thread has never trapped and its slot is null: that is why
    // this could not simply become thread_local before the two questions were
    // separated. See session_live_.
    static thread_local Interpreter* current_;
    // Whether guest code has ever run in this session. The session-wide half
    // of the split above, and the one callGuest asks. Latched on the first
    // trap of each host thread rather than on the first *locked* trap, which
    // is where `current_` used to be set: an allowlisted trap is a guest that
    // has called malloc or strlen, so it has started by any reading, and
    // setting this no later than the old slot was set is the direction that
    // cannot decline a call the old code would have taken.
    std::atomic<bool> session_live_{false};
    const Image* img_ = nullptr;
    uint32_t trampolines_ = 0;
    uint32_t trampolines_failed_ = 0;
    // How many native -> guest calls are inside this session, across every
    // host thread. Shared and atomic, deliberately: releaseGuestCode and
    // idlePump read it as "is *anything* in there", which is what decides
    // whether the image may be freed, and a per-thread count would have
    // answered that question about the asker instead. It is the one piece of
    // callGuest's bookkeeping that is not per-call.
    std::atomic<int> depth_{0};
    // The same count for the calling thread alone, which is the question every
    // other reader of depth_ was actually asking. "Is any guest call in
    // flight anywhere" is the right test for freeing the image and the wrong
    // one for deciding whether *this* thread may run some: a guest that puts
    // its game loop on a thread of its own -- a callGuest that does not return
    // while the app is open -- pins depth_ above zero for the whole session,
    // and every guard written as `depth_ != 0` became permanently closed the
    // moment that thread started. Both audio pumps are behind one, so the app
    // played the buffers it had primed and went silent four seconds in.
    static thread_local int calls_here_;
    // dispatch_once blocks this host thread is inside. While the main thread
    // runs one, the drain leaves main-queue blocks where they are: on a
    // device the main thread is busy, so the main queue cannot run, and a
    // block that asked for the same once got its unfinished nil instead of
    // waiting.
    static thread_local int onces_here_;
    // The callback stack slices in use, one bit each. Shared: a bitmask two
    // threads claim out of.
    uint64_t call_slots_ = 0;
    // What each claimed slice is running, so that a session that will not
    // let go at its stop can say which call is keeping it.
    //
    // "a guest call is still in flight; its image stays mapped" was the whole
    // of what a phone's log said when a held-back session kept a 180 MB image
    // mapped and the next app's image could not find room --
    // "mmap image (199 MB): Cannot allocate memory". depth_ is a
    // count, and a count does not say whose. Written by the thread that claims
    // the slice and read only under the turn and the bridge, in
    // releaseGuestCode, when nothing can be claiming one.
    struct SlotUse {
        uint32_t entry = 0;          // the guest address the call entered
        uint64_t thread = 0;         // pthread_threadid_np of the caller
        bool main = false;           // whether that is the main thread
        double since = 0.0;          // CFAbsoluteTime it entered
        const char* holder = nullptr;  // the turn's last named taker then
    };
    SlotUse slot_use_[kCallStackDepth];
    // How many times this session has said who held every slice when a call
    // found none left; see callGuest. A member, so the next app is heard too.
    uint32_t slots_full_said_ = 0;
    // And which of them the call running *here* holds -- per thread, for the
    // reason current_ is. Its readers (structReturnSlot, wideArgSlot,
    // blockOutSlot) all run on the calling thread inside that very call, so
    // this always named the caller's slice and not the session's. See
    // claimCallSlot.
    static thread_local int call_slot_;
    bool launched_ = false;
    // Whether the host is inside the run of the guest's entry point, and
    // whether this launch's first nested turn of the main run loop has been
    // told to it. Main thread only. See watchLaunchForTurns.
    bool launch_open_ = false;
    bool launch_turn_told_ = false;
    int launch_result_ = 0;
    void* launch_options_ = nullptr;  // See setLaunchOptions.
    void* launched_delegate_ = nullptr;
    // The guest's own UIApplication subclass instance, where it named one to
    // UIApplicationMain. See makeGuestApplication.
    void* guest_application_ = nullptr;
    void* makeGuestApplication(void* cls);
    // A tab bar's controller lent out for a presentation; see the definition.
    void lendTabForPresentation(void* vc, void* tabs);
    // ...and a controller about to be presented freed of a nib's or a tab
    // bar's parent; see the definition.
    void freeForPresentation(void* vc);
    bool embedded_ = false;
    bool shut_down_ = false;
    // See serial(). Set once, in the constructor.
    uint64_t serial_ = 0;
    // Whether this session's first UIDeviceOrientationDidChangeNotification
    // has been posted; see msgSendBody, which posts one more each time the
    // guest begins them again after ending every one.
    bool device_orientation_posted_ = false;
    // Whether one of those is still to be posted. See
    // tellTheOrientationTheLaunchAskedFor.
    bool device_orientation_owed_ = false;
    // How many times the guest has begun device orientation notifications and
    // not ended them, and whether it has ended every one it began. See
    // -[UIDevice orientation] in msgSendBody.
    int device_orientation_begun_ = 0;
    bool device_orientation_ended_ = false;
    // Whether it has added an observer of
    // UIDeviceOrientationDidChangeNotification. See listensToTheDevice.
    bool device_orientation_observed_ = false;
    // Separate from shut_down_, and it has to be: shutdown() is the teardown
    // and this is only the refusal that precedes it. Setting the other one
    // here would tell the host the session was already down and skip the
    // teardown entirely -- see abandonSession in guest_runtime.mm.
    bool died_ = false;
    DeathHandler on_death_ = nullptr;
    // Core Animation transactions the guest has begun on the main thread and
    // not committed, and the ones closed for it whose own commit has not
    // arrived yet. Main thread only. See closeGuestTransactions.
    int guest_transactions_ = 0;
    int guest_transactions_closed_ = 0;
    void closeGuestTransactions();
    // See raiseInNextCallback(); off unless the crash test asked for it.
    std::atomic<bool> raise_in_callback_{false};
    // Set while the class list is being worked through. Guest code must not run
    // during that window: the classes it would message are the ones further
    // down the list, and until they are materialised their class_t addresses
    // resolve to something that is not an object at all.
    bool registering_ = false;
    // See setInitialisersRunning, and the objects it has kept alive.
    bool initialisers_running_ = false;
    // See setBeforeApplicationMain.
    bool before_application_main_ = false;
    std::unordered_set<const void*> held_for_initialisers_;
    std::mutex held_for_initialisers_mutex_;
    std::string guest_bundle_path_;
    // What classPrefix() answers. Set with the bundle path, before the guest
    // runs, and the bare prefix until then -- never filled on first asking:
    // see classPrefixFor.
    std::string class_prefix_ = "ios32_";
    // How many guests this process has run, counted so that a name invented
    // from a guest *address* cannot be mistaken for the same type twice. See
    // synthesiseClass, where the counter is stamped into the name.
    static std::atomic<uint32_t> sessions_;
    uint32_t session_ = 0;
    // What the guest passed to NSSetUncaughtExceptionHandler, kept only so
    // NSGetUncaughtExceptionHandler can answer with it. Never called.
    uint32_t uncaught_handler_ = 0;
    // Autorelease pool tokens the guest has pushed on *this* thread,
    // innermost last. Only the innermost may be popped; see
    // _objc_autoreleasePoolPush.
    //
    // Per thread, because an autorelease pool is. One shared stack answered
    // the token test against whatever thread pushed last, so a guest thread's
    // pop was refused for the rest of the run whenever the main thread had
    // pushed since -- its pool then never drained, and the objects in it were
    // held for the life of the session. See the lesson trampolines taught:
    // state a trampoline reads has to be the calling thread's.
    static std::vector<void*>& guestPoolStack();
    // The pools of the guest's this side has seen made, by object: the host
    // thread that made one, the call into the guest it was made in, and the
    // order it was made in. See guestPoolIsOpenHere.
    struct GuestPoolMade {
        const void* thread;
        uint64_t entry;
        uint64_t order;
    };
    std::unordered_map<const void*, GuestPoolMade> guest_pools_;
    // The handles of pools the guest has drained, for the -release that an app
    // of this era sends the same pool straight after, and for the -drain a
    // render loop sends one pool every frame and never releases. See the
    // dead-handle answer in msgSend. A record stays until the pool's
    // -release; kept in the order they were last asked for, so that at the
    // cap the one longest unasked goes and a loop's pool does not.
    static constexpr size_t kDrainedPoolsKept = 4096;
    std::list<uint32_t> drained_pool_order_;
    std::unordered_map<uint32_t, std::list<uint32_t>::iterator> drained_pools_;
    // Both with guest_pools_mutex_ held. noteDrainedPool records a pool that
    // has gone; drainedPoolAsked says whether `handle` is such a pool, and
    // forgets it when the send is the -release that ends it.
    void noteDrainedPool(uint32_t handle);
    bool drainedPoolAsked(uint32_t handle, bool release);
    std::mutex guest_pools_mutex_;
    // The same directory named the short way, and empty when there is no short
    // way -- the link could not be made, and the guest gets the real path.
    std::string guest_bundle_short_;
    // The guest's container, and empty when it has none -- the links could not
    // be made, or this is the macOS harness, where the host's home is the
    // person's own and nothing here should be rearranging it.
    std::string guest_home_;
    // The host's container as NSHomeDirectory() spells it and as the file
    // system does. On a device the two differ -- /var/mobile/... against
    // /private/var/mobile/... -- and NSTemporaryDirectory() answers with the
    // second while NSHomeDirectory() answers with the first, so a rewrite that
    // knew only one of them would move the guest's Documents and leave its tmp
    // in the host's.
    std::string host_home_;
    std::string host_home_real_;
    // What each link in the guest's home really names, fully resolved, with
    // the link's own path -- longest first. See guestViewOfRealPath.
    std::vector<std::pair<std::string, std::string>> guest_links_;
    // What the home is made of, each as the file system knows it -- device
    // and inode -- so that a path is recognised however it is spelled: the
    // home, each of its links and what each leads to. And the bundle link the
    // last of them was read for. See guestHomeEntry.
    std::vector<std::pair<uint64_t, uint64_t>> guest_home_kept_;
    std::string guest_home_kept_bundle_;
    bool guest_home_refusal_said_ = false;
    // See planGuestContainerAt.
    std::string planned_host_home_;
    std::string planned_container_;
    // See setGuestHasTheContainer.
    bool guest_has_container_ = false;
    // See setGuestKeychain.
    const Keychain* system_keychain_ = nullptr;
    void* guest_lproj_ = nullptr;
    // The guest's .strings, keyed by table name; see guestLocalizedString.
    void* guest_strings_ = nullptr;  // NSString, the .lproj to read the guest in
#ifdef __OBJC__
    // The localisation the guest's own resources come from, and a lookup that
    // uses it. Deciding this here rather than leaving it to NSBundle is what
    // keeps the host's own (absent) localisations out of the answer.
    //
    // Named rather than imported: this header is included ahead of Foundation
    // by its own translation unit, and by plain C++ callers that have no
    // Foundation at all.
    NSString* guestLproj();
    NSString* guestResource(NSString* name, NSString* type);
    // A path inside the guest's bundle, said the short way. Everything the
    // guest is handed goes through here, so that the prefix it sees is the
    // same one in every answer -- a bundle that is short for -resourcePath and
    // long for -pathForResource:ofType: is worse than one that is long for
    // both, because the guest compares and concatenates the two.
    void fillGuestRuneLocale(uint32_t addr);
    // Plain NSArray: this header only forward-declares the class, and a
    // forward declaration cannot carry lightweight generics. The definition
    // says what is in it.
    NSArray* guestLanguages();
    NSString* guestLocalizedString(NSString* key, NSString* table);
    NSString* guestShortPath(NSString* path);
    // A path in the host's container, said as the guest's own. Anything under
    // the host's home comes back under the guest's and is created on the way
    // out; anything else -- /Applications, the person's Music -- is returned
    // untouched, because it is not the guest's to be given a copy of.
    NSString* guestContainerPath(NSString* path);
    // Puts the camera question to the person on the guest's behalf. See the
    // enumeration of capture devices in msgSend for why the guest never does.
    void askForCaptureAccess(NSString* media_type);
    // Puts the location question to the person on the guest's behalf, at the
    // moment the guest starts a location service. An app of this era expects
    // -startUpdatingLocation itself to raise the dialog; iOS 8 moved that to
    // -requestWhenInUseAuthorization and left the start silent without it.
    // Reached by name rather than by a linked symbol: CoreLocation comes into
    // the process on the guest's own bind, so a launcher whose guest never
    // wanted a location never loads it. See the start selectors in msgSend.
    void askForLocationAccess(id manager);
    // Gives a delegate that only knows the withdrawn callback the modern one,
    // translated. -locationManager:didUpdateToLocation:fromLocation: was the
    // only way to hear a fix in 2013 and was removed in iOS 10; nothing else
    // replaced it for a class that never learnt -didUpdateLocations:.
    void teachLocationDelegate(id delegate);
    // Every manager the guest started, started again now that the person has
    // answered. A start made while the answer was undecided is refused with an
    // error rather than held, so without this the person taps Allow and
    // nothing happens -- the same silence they had before.
    void restartLocationServices();
    // Starts telling the guest's delegate that the app resigned active and
    // became active again. Under the launcher UIKit's delegate is the host's,
    // so nothing had ever sent the guest's these -- and they are what an app
    // of this era pauses and quiets itself from. Asked for before any code of
    // the guest's has run, so that its delegate hears before its observers, as
    // UIKit had it. See the definition.
    void observeAppLifecycle();
    // Hears what UIKit posts of the keyboard, before the guest's observers can: they are
    // with a centre of the session's own, and are told from here. Beside
    // observeAppLifecycle. See keyboard_notes.mm.
    void hearTheKeyboard();
    // The didBecomeActive a guest is owed for starting under a host that was
    // already active: noted as the launch begins, posted straight after the
    // launch callback. See the definitions.
    void noteOwedBecomeActive();
    void payOwedBecomeActive();
    // Posts the UIDeviceOrientationDidChangeNotification a guest that listens
    // is owed, once. See tellTheOrientationTheLaunchAskedFor.
    void payOwedOrientation();

  public:
    // Sends the guest's delegate one of those, as observeAppLifecycle
    // does, with `why` after the line's selector ("" for none).
    void tellGuestDelegate(SEL sel, const char* why);
    // Whether the guest is told the lifecycle notification `note` is -- false
    // for a resign held while a system prompt the guest's iOS never showed may
    // be up, and for the active that ends it; true for anything else. Decided
    // once a notification, by whichever asks first: observeAppLifecycle's
    // observer, or trampolineCall for a guest observer of it. A background that
    // ends a held resign tells the guest that resign first, here. See
    // system_prompts.mm and ios32/system_prompt_hold.h.
    bool appEventToldToTheGuest(void* note);
    // Whether a framework's call into a guest method or block is the delivery
    // of a lifecycle notification the guest is not told now, which
    // trampolineCall answers without running: `arg` is the call's one object
    // argument where `takes_note`, and the call is matched to the guest's
    // registrations by `target` and `selector` where the method takes none.
    // A resign's is kept, to be made again if the launcher goes to the
    // background. See system_prompts.mm.
    bool withholdAppEventCall(void* arg, void* target, const char* selector, bool takes_note);
    // The session ends: a resign held for it is forgotten, and the calls held
    // with it are let go. See SystemPromptHold::forgetHeld.
    void endAppEventHold();

  private:
#endif
    // Whether `observer` registered with the notification centre to have
    // `selector` sent for `name` (or for every name). Asked of the records
    // below, and only where a delivery is being held; see
    // withholdAppEventCall.
    bool observesNotification(const void* observer, const char* selector, const char* name);
    // Which media types have already been asked about. The question is put
    // once and answered long afterwards, so what is remembered here has to
    // outlive the call that provoked it -- and asking twice while the first
    // dialog is still up is how an app ends up with two of them.
    std::set<std::string> capture_access_asked_;
    // The location managers the guest has started a service on, so that the
    // grant -- which arrives long after the start that provoked it -- can put
    // the ones that were refused for want of it back to work. Bare pointers:
    // they are the guest's objects and are only ever compared and messaged
    // while the session that made them is still standing. Cleared per session.
    std::vector<void*> location_started_;
    bool location_asked_ = false;
    void* guest_bundle_ = nullptr;  // NSBundle, made on first use
    // The embedded frameworks' bundles, by directory name; see
    // frameworkBundleHolding.
    std::unordered_map<std::string, void*> framework_bundles_;
    void* guest_cf_bundle_ = nullptr;  // the CFBundleRef twin
    // The Info.plist folded for the guest's device, and the bundle and
    // device it was folded for; see guestInfoDictionary.
    void* guest_info_ = nullptr;  // NSMutableDictionary; the guest may write to it
    std::string guest_info_for_;
    // What the guest left running on a run loop -- display links and timers --
    // and the windows it showed. Both hold a reference of their own rather
    // than a bare pointer: these are the guest's objects, released on the
    // guest's schedule, and teardown is the one moment that must be able to
    // reach every one of them. A stopped session leaking a handful of them is
    // the cheap half of that trade.
    std::vector<void*> scheduled_sources_;
    // Handlers this side registered with an MPRemoteCommand in place of a
    // guest's target and action, as (command, token) pairs, each retained.
    // The command centre is the process's, so every one is removed when the
    // session ends; see the addTarget:action: special case.
    std::vector<std::pair<void*, void*>> remote_command_handlers_;
    // The classes the guest registered with +[NSURLProtocol registerClass:],
    // in order. The list is the process's, so each is unregistered when the
    // session ends; see the registerClass: case in msgSendBody.
    std::vector<void*> url_protocols_;
    // The UIAppearance source this session's customisations are recorded
    // under, and the one that was current before it, each retained. The
    // appearance proxies are the process's, so what the guest set on
    // UINavigationBar and the rest is taken back when the session ends. See
    // beginGuestAppearance.
    void* appearance_source_ = nullptr;
    void* appearance_before_ = nullptr;
    // What that source is applied in: a placeholder no view is ever in, made
    // with it, and each window of the guest's as it is adopted; none of the
    // launcher's. Taken back with the source. See keepGuestAppearanceIn.
    void* appearance_placeholder_ = nullptr;
    std::vector<void*> appearance_windows_;
    // The launcher's own tab bars as they stood when the session began, put
    // back when it ends. See tabBarLooksIn.
    void* appearance_launcher_bars_ = nullptr;
    // How many bar item proxies the end made again, for the line
    // putLauncherTabBarsBack says.
    unsigned appearance_bar_items_ = 0;
    // The launcher's own UIApplication settings a guest may change, as they
    // stood before it ran, put back when the session ends. See
    // noteLauncherSettings.
    bool launcher_settings_noted_ = false;
    bool launcher_idle_timer_disabled_ = false;
    void noteLauncherSettings();
    void restoreLauncherSettings();
    void beginGuestAppearance();
    void endGuestAppearance();
    void keepGuestAppearanceIn(void* window);
    void endGuestAppearanceIn(void* window);
    void putLauncherTabBarsBack();
    // Network work the guest started, which CFNetwork goes on running on its
    // own queues after the session that asked for it has ended. Kept apart
    // from scheduled_sources_ because these answer -cancel and
    // -invalidateAndCancel rather than -invalidate. See noteNetworkWork.
    std::vector<void*> network_work_;
    std::vector<void*> guest_windows_;
    // Those of them this side hid because the guest emptied them, which are
    // the only ones a root controller arriving afterwards shows again. See
    // setRootViewController: in msgSend.
    std::vector<void*> emptied_windows_;
    // Those of them the guest gave back its last reference to while something
    // else had one: no longer among the application's windows, and gone at
    // the end of the turn in which nobody has them, unless the guest shows
    // one again. And those of these already taken from the screen, their
    // controllers told. See takeDownWindowLetGo.
    std::vector<void*> let_go_windows_;
    std::vector<void*> let_go_told_;
    std::atomic<bool> any_window_let_go_{false};
    // The controllers the launcher had made a root of, taken off again and not
    // known to have gone yet, and those that turned out to be somebody's. Of the
    // main thread's. See sweepRootsLetGo.
    struct RootLetGo {
        const void* controller = nullptr;
        void* weak = nullptr;
        unsigned long had = 0;
        double when = 0;
    };
    std::vector<std::unique_ptr<RootLetGo>> roots_let_go_;
    std::unordered_set<const void*> roots_kept_;
    bool windowIsHeldBeside(const void* window, unsigned long others) const;
    void forgetWindow(void* window);
    void hideWindowLetGo(void* window);
    // The windows on their way out, each with the controllers it shows. Of
    // the main thread's. See hearTheWindowsEnd.
    struct WindowEnding {
        struct Shown {
            const void* controller;
            void* weak = nullptr;
            bool hung = false, will = false, did = false;
        };
        std::vector<std::unique_ptr<Shown>> shown;
        bool told = false;  // by hideWindowLetGo
    };
    std::vector<std::unique_ptr<WindowEnding>> windows_ending_;
    void hearTheWindowsEnd(void* window, bool told);
    // Whether the guest has hidden a view before initialising it, which
    // today's UIKit forgets: it keeps -hidden on the layer, and a view has
    // none until its -initWithFrame:. The view itself carries the mark; this
    // only spares every -addSubview: the question. See -setHidden: in msgSend.
    std::atomic<bool> any_hidden_before_init_{false};
    // The one of them the guest last made key, which is not always the last
    // one shown: a window can be put on screen by its root controller alone.
    // See keyWindow in msgSend.
    void* key_window_ = nullptr;
    // The key window from before a system window went up; see putUpSystemWindow.
    void* key_before_system_window_ = nullptr;
    // The songs AVFoundation is playing for the guest, retained for the same
    // reason and stopped in the same breath. See the count in msgSend and the
    // two AudioQueueObjects a relaunch used to leave running.
    std::vector<void*> guest_players_;
    // What +imageNamed: found, by the file it was in, retained: the same object at
    // every ask, kept until the system says memory is short, as UIKit's own cache
    // does. A guest may keep one without a retain.
    std::unordered_map<std::string, void*> named_images_;
    void letGoOfNamedImages();
    // The last answer to a question a framework of the guest's age kept its
    // answer to, by the question, retained: asked again it is the same object, and
    // a guest may keep that without a retain. Answers `answer` where the one kept
    // is no longer equal to it. See fw_kept.m for what a device keeps.
    std::unordered_map<std::string, void*> kept_answers_;
    void* theSameAgain(const char* question, void* answer);
    // The host's own observers of what a phone tells a delegate around a lock.
    // See observeAppLifecycle().
    std::vector<void*> lifecycle_observers_;
    // The centre the guest's observers of the keyboard are with, retained, what they were
    // told last, and the frames they were given with it: as told, as they are in the
    // guest's window, and as a view's own that is carried to the upright window. See
    // keyboard_notes.mm; main thread only, but for the centre.
    void* keyboard_centre_ = nullptr;
    KeyboardTold keyboard_told_;
    struct KeyboardFrameTold {
        KeyboardTold::Frame told, level, carried;
    };
    std::array<KeyboardFrameTold, 2> keyboard_frames_{};
    void tellOfTheKeyboard(void* note, int what);
    // The centre a send that registers an observer goes to instead of the default one:
    // the keyboard's, for its six names, and null for any other. `args` are the call's.
    void* keyboardCentreFor(void* receiver, const char* sel_name, const std::vector<uint64_t>& args);
    // And one that takes an observer off the default centre takes it off that one too.
    void leaveTheKeyboardsCentreToo(void* receiver, const char* sel_name, const std::vector<uint64_t>& args);
    // A view of the guest's is asked to carry `rect` from the window or to it, and it is a
    // frame the guest was told of the keyboard, which before iOS 8 was the upright window's
    // while the guest's window here is level: 1 where `rect` is now the one to carry, 2
    // where it is the answer, 0 for any other.
    int carryTheKeyboardsFrame(void* receiver, const char* sel_name, void* other, float rect[4]);
    bool become_active_owed_ = false;
    // Every registration the guest made with something the whole process
    // shares: the notification centre it observes, and each object it is
    // observing by key path. The registrar outlives the session, so an entry
    // left in it names a guest object whose window has been emptied -- and the
    // next session's first post walks that entry and touches it.
    //
    // Neither is held. A phone's notification centre does not keep its
    // observers alive, and key-value observing keeps neither the observer nor
    // the observed object (measured on macOS's Foundation: both counts stay at
    // one, an object observing itself included), and an era guest's -dealloc
    // is often where its teardown lives: a guest's film layer can remove its
    // film and restart the director there, and held here it never runs. An
    // observer's entries go when its instance is recycled, so a bare pointer
    // here never outlives the object it names; see forgetRegistrationsOf. The
    // registrar is named by a weak reference, in a slot of its own because
    // the vector moves its entries, which reads nil once it is gone; and an
    // observation the guest takes off with -removeObserver:forKeyPath: is
    // taken out here too (see noteRegistration). A registrar of a class that
    // refuses weak references is retained instead, as every one was before,
    // and `held` says so.
    struct Registration {
        void* registrar;  // id*: the notification centre, or the observed object
        void* observer;
        std::string key_path;  // empty for a notification observer
        bool held = false;     // *registrar retained, not a weak reference
        // A notification observer's selector, and the name it observes, or
        // every name where `any_name`; see observesNotification.
        const void* selector = nullptr;
        std::string name;
        bool any_name = false;
    };
    std::vector<Registration> registrations_;
    std::unordered_set<const void*> registered_observers_;
    std::mutex registrations_mutex_;
    void forgetRegistrationsOf(const void* obj);
    // A registration that has left the list: taken off its registrar where
    // that is still there, and its weak slot freed. Never under
    // registrations_mutex_, since the registrar's last release can recycle an
    // instance, which forgets its own registrations.
    void endRegistration(const Registration& r, bool unregister);

  public:
    // How many registrations are recorded now. m32run --observations.
    size_t registrationsRecorded() {
        std::lock_guard<std::mutex> held(registrations_mutex_);
        return registrations_.size();
    }

  private:
    uint64_t guest_steps_ = 0;
    // Steps the guest ran, counted at every slice boundary of a call rather
    // than when the call returns, and at a trap once a slice's worth has been
    // run since the last count -- what the stall watch reads to tell a long
    // call from a blocked one. See callGuest.
    std::atomic<uint64_t> slice_steps_{0};
    uint64_t deepest_call_ = 0;
    uint32_t deepest_stop_ = 0;
    // The cell bound for __NSConcreteStackBlock, which is the first word of
    // every block literal the guest builds -- and the only thing that tells one
    // from any other pointer it passes around. See blockCopyForGuest.
    uint32_t stack_block_isa_ = 0;
  public:
    // What __NSConcreteStackBlock was bound to. Diagnostics only.
    uint32_t stackBlockIsa() const { return stack_block_isa_; }
    // Whether `isa`, the first word at `addr`, marks a literal on a stack:
    // the bound cell, or the handle of a stack block class a runtime asked
    // for by name. See the implementation.
    bool isStackBlockIsa(uint32_t addr, uint32_t isa) const;
  private:
    // And the global one. A literal that captures nothing is emitted into
    // __DATA and marked global; retain and release of one are no-ops in the
    // runtime, and recognising it positively is better than inferring it
    // from an isa that fails to be messageable.
    uint32_t global_block_isa_ = 0;
    LibcBridge libc_;
    GlesBridge gles_;
    AlBridge al_;
    AudioBridge audio_;
    CgBridge cg_;
