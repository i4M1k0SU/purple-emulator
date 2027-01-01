// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: call chains, adopted contexts, tokens, threads, queues, blocks and the counters.
    // Who called whom, walked from a frame pointer rather than guessed.
    //
    // This ABI keeps one: every Thumb function of this era opens
    // `push {..., r7, lr}` then `add r7, sp, #n`, so r7 points at a pair --
    // the caller's r7 and the return address -- and the chain runs to the
    // bottom of the call. Returns "; called from a b c" or the empty string,
    // ready to append to a report. Bounded and checked at every step: a frame
    // pointer that leaves the call stack, does not move downward, or is
    // unreadable ends the walk rather than the process.
    std::string guestCallChain(uint32_t fp) const;
    // The walk itself, for whoever wants the addresses: the return address of
    // each frame record from `fp` outward into out[0..cap), and how many.
    // A record is the pair r7 points at; one outside [lo, hi), not above the
    // one before, misaligned, unreadable, or holding no return address ends
    // the walk. The frames are the guest's own, in the guest's memory --
    // nothing of the interpreter is on that stack -- so this is the chain a
    // device's backtrace() walked, and `_backtrace` answers with it.
    size_t guestFrameReturns(uint32_t fp, uint32_t lo, uint64_t hi, uint32_t* out,
                             size_t cap) const;
    // The stack the calling context stands on, [*lo, *top), given its sp:
    // what pthread_get_stackaddr_np (the top) and pthread_get_stacksize_np
    // (top - lo) answer, and where vm_region reports the guard page under a
    // stack. One place, because a runtime asks all three about one stack and
    // sizes its own checks from the answers together.
    //
    // The main context's is the callback area and the main stack above it,
    // one run with one top, whichever part of it is running. A guest thread
    // on its own stack has its slot; on a slice -- a nested call it made, or
    // a callback that adopted it -- it is standing in the run above and is
    // answered with that. For the thread that asks, since current_thread_ is.
    void guestStackBounds(uint32_t sp, uint32_t* lo, uint32_t* top) const;

    // A nested turn of the *main* run loop, taken from inside a guest call.
    //
    // SwiftUI flushes its transactions from a run-loop observer -- the crash
    // report names NSRunLoop.flushObservers under __CFRunLoopDoObservers --
    // so a nested turn in a common mode runs that flush again, inside
    // whatever was already running. Said, with the guest chain that asked,
    // because whether a guest takes one at all is the question and nothing
    // in the log answers it.
    void noteNestedMainTurn(const char* which, uint32_t fp);
    // The launch the host is waiting on, opened before it runs the guest's
    // entry point and closed when that run comes back.
    //
    // Open, the first nested turn of the main run loop is told to the host
    // through the hook setGuestRunsInLaunchHook left -- once for the launch,
    // however many turns follow -- because a guest that turns the run loop
    // from inside its launch is one that may never come back from it: an
    // engine of the iPhone OS 2 years runs its whole game loop inside
    // -applicationDidFinishLaunching:, turning the loop once a frame, and a
    // host that waits for the launch to return before it takes its own
    // "starting" furniture down waits for the length of the session. Closed,
    // a nested turn is told to nobody: it is an app waiting inside a
    // callback, which is nothing the host has anything standing on.
    void watchLaunchForTurns(bool open) {
        launch_open_ = open;
        launch_turn_told_ = false;
    }
    bool launchIsOpen() const { return launch_open_; }
    // The way out of one by longjmp, which is where the guard comes off: any
    // longjmp will do.
    static void leaveGuestSignalHandler() { in_signal_handler_ = 0; }
    // The other way out: a handler that returns, having written where to
    // resume into its ucontext -- which is how Mono turns a fault in managed
    // code into an exception, and how a handler steps over an instruction the
    // processor refused. Restores the registers, the CPSR's flags and the
    // floating point's registers from the mcontext and answers the pc to
    // resume at, or 0 when the handler left the pc where the signal was, which
    // on a device would be the same signal again.
    static uint32_t returnFromGuestSignal(CpuState& cpu, GuestMemory& memory);
    void noteOffMainCall(const char* selector);
    // A call that waited for the turn and found the method it came in by
    // moved since; said for the first few. See trampolineCall.
    void noteMovedWhileWaiting(const char* selector, const char* sent);
    // Whether the borrowed-identity probe is on; see callback_probe_. Checked
    // before anything else so that the probe costs one member load when off.
    bool callbackProbeOn() const { return callback_probe_; }
    // Whether this host thread is advancing one of the guest's own threads.
    // False on the main thread and on every thread a framework calls back on.
    static bool haveGuestContext() { return current_thread_ != nullptr; }
    // IOS32_CALLBACK_IDENTITY=0 puts the borrow back. See the guard in
    // trampolineCall and callback_identity_.
    bool callbackIdentityOn() const { return callback_identity_; }
    // adoptGuestContext with the counting, for the callback path. True when
    // this thread now has a context of its own; false when the pool was full,
    // which leaves the caller with the borrow it would have had anyway.
    // `body` says the entry is the body of a thread the guest started, which
    // has the guest's threads' room to take from when the pool is full.
    bool adoptCallbackContext(bool body = false);
    // Says that the context this thread adopted is running a thread's body,
    // not a callback; see GuestThread::thread_body. Does nothing on a
    // thread that adopted nothing.
    void markThreadBody();
    // How many callbacks waited out the bound and took a guest mutex over;
    // for the probe.
    uint64_t callbackMutexSeized() const {
        return callback_mutex_seized_.load(std::memory_order_relaxed);
    }
    // How many waits inside a call parked such a context; for the probe.
    uint64_t callbackParks() const {
        return callback_parks_.load(std::memory_order_relaxed);
    }
    // What a *token* argument resolves to: everything this side actually
    // minted, and nothing else.
    //
    // objectFor answers any mapped guest address with the window base plus it,
    // which is right for an `@` argument -- a guest Objective-C instance
    // really is an object at that address -- and wrong for a CoreFoundation
    // token. A CFStringRef, a SecKeyRef, an AudioFileID: the guest can only
    // have one because this side handed it over. A word that is anything else
    // is not a token that resolves badly, it is not a token, and turning it
    // into an address is how a guest can end the process inside
    // SecKeyGetBlockSize. See argIn<'h'> in generated_marshal.h.
    // `an_object`, when given, says whether what came back is an
    // Objective-C or CoreFoundation object -- which is the one thing that
    // decides whether CFGetTypeID may be asked about it. An opaque token some
    // bridge minted is a plain C pointer and is not.
    void* tokenFor(uint32_t token, bool* an_object = nullptr) const;
    // Whether CoreFoundation says this is not the kind of token the callee
    // asked for. Only for an object; see tokenFor.
    bool tokenKindDiffers(const void* token, unsigned long want) const;
    // The generated bridges' one refusal, said once per symbol. See
    // gen::Frame::refuse.
    void noteRefusedToken(const char* symbol, unsigned arg, uint32_t word);
    // ...and the one for a null input buffer with a length; see
    // gen::Frame::refuseNullInput.
    void noteNullInput(const char* symbol, unsigned arg);
    void noteWrongKindToken(const char* symbol, unsigned arg, uint32_t word,
                            const void* to);
    // IOS32_TOKENWATCH=<substring>. See gen::Frame::watchToken: a token that
    // resolves is the ordinary case and says nothing, and a handle for the
    // wrong kind of object resolves perfectly.
    void watchTokenArgument(const char* symbol, unsigned arg, uint32_t word,
                            const void* to);
    // The identity this host thread now answers pthread_self with, for a log
    // line to name. Not contextId(): that one is on the trap path and is
    // deliberately as small as it is.
    static uint32_t currentContextIdentity() {
        return current_thread_ ? current_thread_->identity : 0;
    }
    // The running context's pthread TSD array: what TPIDRURO reads, and where
    // pthread_getspecific and pthread_setspecific keep a key's value, so that a
    // guest which reads a key inline and one which calls for it see the same
    // word. kThreadTsdSlots words at kThreadTsdOffset into the identity's
    // block. Zero when there is no identity to put it in. Lock-free, for the
    // reason contextId is: TPIDRURO is read from guest code on any thread.
    uint32_t tsdBase() const {
        const uint32_t id = contextId();
        return id ? id + kThreadTsdOffset : 0;
    }
    static constexpr uint32_t kThreadTsdSlots = 512;
    static constexpr uint32_t kThreadTsdOffset = 256;
    // Where pthread_cleanup_push, which is a macro, hangs its handlers: the
    // pthread_t's second word, Darwin's __cleanup_stack. A record is the
    // function, its argument and the next one out.
    static constexpr uint32_t kThreadCleanupOffset = 4;
    // A key pthread_key_delete has destroyed, cleared in every context's
    // array, because the key belonged to all of them.
    void clearTsdSlot(uint32_t key);
    // Marks an entry into guest code as having borrowed the main context's
    // identity, and unmarks it. The guard in trampolineCall.
    void beginBorrowedEntry();
    void endBorrowedEntry();

    // A callback nobody ran, because the turn did not come free in time.
    //
    // Reported apart from the one above, and no longer through it. Both sides
    // of the same contention were going out under the same words: the decline
    // path said "on a thread of its own" without ever asking which thread it
    // was on. A guest can load its textures on an NSThread of its own, and a
    // 1024x1024 PNG through the interpreter is a second, so the turn is gone
    // for three or four at a time -- and what kept being refused was the
    // *main* thread's draw, logged as though the render loop were the one
    // off on its own. That reading is the wrong half of the bridge, and it
    // cost a day.
    //
    // Names the holder as well as the refused call. The refused selector alone
    // says that something has the guest and nothing about what, and the line
    // that would have said -- noteOffMainCall's -- stops after the eighth.
    void noteDeclinedCall(const char* selector);

    // How many callbacks the main thread has had declined so far. A question
    // the host puts to the guest from the main thread compares it before and
    // after: a declined callback comes back as zero, and a BOOL question
    // answered zero reads as "no" when nobody answered at all. Read and
    // written on the main thread only.
    uint64_t mainDeclinedCalls() const { return main_declined_; }
    // And how many were declined on any other thread, and which context holds
    // the guest mutex at an address (0 for none); for the probe, which reads
    // both once the threads it started have ended.
    uint64_t offMainDeclinedCalls() const { return off_main_declined_; }
    uint32_t guestMutexOwnerForProbe(uint32_t addr) { return guestMutexOwner(addr); }
    // How many locks @synchronized has made, and how many are lent now.
    std::pair<size_t, size_t> objectLocksForProbe() {
        std::lock_guard<std::mutex> held(object_locks_mutex_);
        size_t lent = 0;
        for (const ObjectLock& lock : object_locks_) lent += lock.users != 0;
        return {object_locks_.size(), lent};
    }

    // The guest callback the turn is now inside, for the line above to name.
    // Written by whoever takes the turn while it is free, read by a context
    // that by definition does not hold it.
    void noteTurnHolder(const char* selector);
    // Whether this context is the one the turn came free for, rather than a
    // send of its own that re-entered. See noteTurnHolder's only caller.
    bool ownsGuestTurn() const { return turn_held_ == 1; }

    // The interpreter whose stack a re-entrant call continues on, for the
    // calling host thread. Per thread, like everything else that names "the
    // context running here"; see current_.
    void setCurrent(Interpreter* interpreter) { current_ = interpreter; }

    // Whether a guest class's +initialize is still owed, claiming it if so.
    //
    // A class can be initialised from either side. The runtime does it for any
    // message that really reaches objc_msgSend, which is every message native
    // code sends; the bridge does it for the messages the guest sends, which
    // reach no objc_msgSend at all. Whichever arrives first runs the method,
    // and the other is declined here -- a class of this era builds a constant
    // table in +initialize and building it twice leaks the first one.
    bool claimClassInitialize(void* cls);
    // Held while a class's +initialize runs. See waitsForClassInitialiser.
    class ClassInitialising {
    public:
        ClassInitialising(ObjCBridge& bridge, const void* cls);
        ~ClassInitialising();
        ClassInitialising(const ClassInitialising&) = delete;
        ClassInitialising& operator=(const ClassInitialising&) = delete;

    private:
        ObjCBridge& b;
        const void* const cls_;
        const uint32_t gate_;
    };

    // Guest threads.
    //
    // Each is an interpreter of its own on a host thread of its own, run start
    // to finish by hostedThreadMain; the bridge's section, the turn and the
    // guest mutex table are what make two of them at once safe. See
    // docs/threads.md.
    // `queue` names the dispatch queue whose block the thread was handed, and
    // 0 for a thread the guest made itself. See currentQueue. `joinable` is
    // a thread somebody is owed the exit value of: pthread_create's, made
    // without a detached attribute. See GuestThread::joinable.
    uint32_t createThread(uint32_t start, uint32_t arg, uint32_t queue = 0,
                          bool joinable = false);
    // Runs the guest work that is not a thread of its own: dispatch sources,
    // queued blocks, host work and a camera frame, and the stall report.
    // Called from dozens of places -- the end of the outermost native -> guest
    // call, sleeps, waits, the idle pump -- and declines when re-entered or
    // when the last one was under kPumpInterval ago, unless `paced` is false.
    // The name is the cooperative scheduler's, whose bites of guest threads
    // were what it ran until 2026-12; every thread has a host thread now.
    // `main_too`: the main thread is at its run loop, and the main queue's blocks are run too.
    void pumpThreads(bool paced = true, bool main_too = false);
    // Whether a pump would find anything at all to advance. What it decides is
    // whether a main context that is waiting has any way of its own to end the
    // wait: with nothing here, only another host thread can, and the spin is
    // pure cost. See yieldGuestTurn.
    bool anyGuestWorkPending() const;
    // Binds the calling host thread to a guest context of its own, until
    // releaseGuestContext, and says that it may really block: nothing else
    // depends on this thread making progress, so a guest mutex it cannot have
    // is a wait rather than a spin. Answers the identity pthread_self will
    // give there, or 0 if there is no slot left. A framework's thread calls
    // it for a callback (adoptCallbackContext); a guest thread's own host
    // thread is bound by hostedThreadMain instead.
    //
    // It exists because the guest's mutual exclusion is written in terms of
    // guest *contexts* and not host threads: two host threads without a
    // context each are both the main context, `owner == self` succeeds for
    // both, and no mutex can be shown to exclude anything.
    //
    // `body` is a thread's body asking -- see isThreadBody. With every slot
    // of the callback pool live it is given a slot out of the guest's
    // threads' room instead, down to kThreadBodyReserve of them, and is
    // counted there until it lets go. A thread the guest detached is one of
    // the guest's threads on a device, with a pthread_self of its own;
    // answered 0 it ran as the main context, and what it then did to
    // whatever is kept per thread it did to the main thread's: a loader
    // thread's [EAGLContext setCurrentContext:nil] on its way out left the
    // main thread drawing with no context.
    uint32_t adoptGuestContext(bool body = false);
    void releaseGuestContext();
    // The pump, and the audio pump, from the main run loop's idle time. See
    // the observer in the constructor.
    void idlePump();
    // Arms a run-loop timer for the earliest parked cond deadline, so a fully
    // parked guest wakes on time instead of being polled.
    void armIdleWake();
    // Sets the shared wake timer to an absolute CFAbsoluteTime. Also how an
    // idle pump turned away comes back; see idlePump.
    void armWakeAt(double at);
    size_t liveThreads() const { return threads_.size(); }
    // How many more threads the guest could create right now. Zero is the
    // state that cost CRI its periodic tick -- see createThread -- and it is
    // worth being able to ask before the app tells us by going quiet.
    size_t guestThreadRoom() const;
    // ...and how many more framework callbacks could take a context.
    size_t adoptedContextRoom() const;

    // Guest dispatch queues.
    //
    // A dispatch_queue_t cannot be a host queue for the same reason a guest
    // pthread cannot be a host thread: a block running on one would be guest
    // code on a thread no guest context owns, racing the guest heap, the
    // handle table and the interpreter. So a queue is a token and a FIFO of
    // guest block addresses, and its blocks are run by guest contexts: the
    // main queue's from the pump on the main thread, and another queue's on a
    // guest thread made for it. See runQueuedBlocks and startAsyncBlock.
    //
    // A camera frame, from AVFoundation's own thread.
    //
    // The only method here that is called from another thread, and it touches
    // nothing of the guest: it retains the buffer and drops whatever the guest
    // has not taken yet. The guest is handed it from the pump instead -- see
    // deliverCameraFrame.
    void postCameraFrame(void* sample_buffer, void* connection);

    // The frame the guest's delegate is running for, behind two tokens that
    // stand for "the frame in flight" rather than for a particular buffer: a
    // camera hands over a new CMSampleBufferRef thirty times a second, and a
    // handle each would grow the handle table without bound -- and, because
    // the table retains what it holds, would keep the whole capture pool from
    // ever coming back. A token outside its frame resolves to nothing.
    void* cameraSampleBuffer(uint32_t token) const {
        return token && token == camera_sample_token_ ? camera_frame_ : nullptr;
    }
    void* cameraPixelBuffer(uint32_t token) const {
        return token && token == camera_pixel_token_ ? camera_pixel_ : nullptr;
    }
    uint32_t cameraPixelToken() const { return camera_pixel_token_; }
    // CFRetain and CFRelease on one of those two tokens, which are guest
    // addresses rather than handles and so reach neither the handle table nor
    // CoreFoundation. Answers whether the token was the camera's; see
    // deliverCameraFrame for why a frame has to outlive the callback that was
    // handed it. `retain` false is the release.
    bool cameraTokenRef(uint32_t token, bool retain);
    // How many queued blocks have been run. A heartbeat like the rest, and
    // what the dispatch probe checks it got through.
    uint64_t queueBlocksRun() const { return queue_blocks_run_; }
    // How many native -> guest calls are on the stack. What tells apart two
    // calls to the same trampoline that are live at once from two that merely
    // follow one another; see blockOutSlot.
    int callDepth() const { return depth_.load(std::memory_order_relaxed); }
    // The same count for the calling thread alone. Everything that asks "may I
    // run guest code from here" wants this one and not the one above, which
    // answers about the session: a guest that puts its main loop on a thread of
    // its own leaves the session's count above zero for as long as the app is
    // open, and every guard written against it closes for good. See
    // calls_here_, and the bridge probe, which is where that difference is
    // asserted rather than assumed.
    int callDepthHere() const { return calls_here_; }
    // The encoding a guest method is registered under, given the one its own
    // metadata carries. The guest's is a 32-bit ABI's reading of the same
    // declaration -- CGFloat is `f` there and `d` here -- and what a framework
    // reads when it calls the method is decided by the one registered. See the
    // definition: the answer comes from the protocols this process has loaded,
    // and only where they and the guest describe the same method.
    // Public for the same reason: whether a method of this encoding returns
    // through a pointer its caller passes ahead of the arguments. See
    // encodingReturnsStret and m32run --smallstret.
    static bool methodReturnsThroughPointer(const std::string& enc) {
        return encodingReturnsStret(enc);
    }
    static std::string methodEncodingToRegister(const std::string& guest_enc,
                                                const char* selector);
    // Which callback stack slice the call now running holds. See
    // claimCallSlot: this and not the depth is what indexes anything a live
    // call owns, because the two stop agreeing the moment a frame parks.
    int callSlot() const { return call_slot_ < 0 ? 0 : call_slot_; }
    // A heartbeat: totals that keep climbing while the app runs.
    void logProgress(uint64_t callbacks) const;
    // Which host threads spent the processor since the last census of the
    // process, as one line of the log: `ios32: cpu: N% of a core over the
    // last S s (user U, system Y); by thread: ...`. Nothing for the first
    // census, which is what the next is taken from. logCpuCensus logs it,
    // and the stall watch calls that every ten seconds of a session. See
    // progress_threads.mm.
    std::string cpuCensus() const;
    void logCpuCensus() const;
    // A thread of the census by what this side knows of it, else by its
    // pthread's name or its queue's label.
    std::string cpuCensusNameOf(uint64_t thread_id, uint32_t port, uint64_t queue_slot) const;
    // The hottest traps by name; see IOS32_SYMHIST.
    void reportSymbolHistogram() const;

    // Handles an import trap. On success the guest's pc has been moved to lr
    // and the result registers are set, so the caller can just resume.
    BridgeResult dispatch(Interpreter& interpreter, uint32_t import_index);
    // The body of dispatch, which wraps it for OSSpinLock's word; see there.
    // What IOS32_CALLWATCH says of a call.
    void sayCall(Interpreter& interpreter, uint32_t import_index);
    BridgeResult dispatchCore(Interpreter& interpreter, uint32_t import_index);
    // Per import: 1 for OSSpinLockLock, 2 for OSSpinLockTry, 3 for
    // OSSpinLockUnlock, 0 for everything else. See dispatch. And kSpinUnread
    // for a trap handed out after the load that has not been called yet:
    // dispatch reads this before anything else, so it is also where such a
    // trap is found and everything its name decides is read
    // (classifyLateImport).
    //
    // kCancelPoint and kCancelWait are POSIX's cancellation points, the
    // second a wait on a condition; see dispatchCancellationPoint.
    static constexpr uint8_t kSpinUnread = 0xFF;
    static constexpr uint8_t kCancelPoint = 4, kCancelWait = 5;
    std::vector<uint8_t> spin_kind_;

    // Between the places of two handles there is none: the word an instance of a
    // guest's class begins with is odd, and where its class happens to lie decides
    // the rest of it.
    static bool isHandle(uint32_t v) {
        return v >= kHandleBase && v < kHandleBase + kHandleLimit * kHandleStride && v % kHandleStride == 0;
    }

    uint32_t handleFor(void* obj);
    // Set while the guest's +load methods and static initialisers run. On a
    // device they run before main() with no autorelease pool, so whatever
    // they are handed autoreleased simply leaks, and a guest may keep it in
    // a static without a retain. See handleFor.
    void setInitialisersRunning(bool on) { initialisers_running_ = on; }
    // Set from there until the guest's main() calls UIApplicationMain, which on a
    // device does not return: what is autoreleased before it is in main()'s own
    // pool, or in none, and is there for as long as the app is. Here main() goes
    // on and drains that pool, so an object handed over in this time is held for
    // the session. See handleFor.
    void setBeforeApplicationMain(bool on) { before_application_main_ = on; }
    // The handle the table already gave `obj`, or 0 if it gave none. Never
    // makes one: what asks is a pointer coming back from the far side of a
    // `void *`, which is only a token when it went out as one. See the '^'
    // argument in msgSend.
    uint32_t existingHandleFor(const void* obj) const;
    // See swiftProxyFor. Zero for a class Swift did not make.
    uint32_t swiftMetadataFor(const void* cls) const {
        auto it = swift_classes_.find(cls);
        return it == swift_classes_.end() ? 0 : it->second;
    }
    void* swiftProxyFor(uint32_t guest_obj, void* cls);
    // The stand-in for an instance of a class laid out the guest's way
    // (fixedLayoutGuestClass), made in the guest window and counted as the
    // object's own count, the map's reference being the guest's +alloc; and
    // whether a stand-in, or the stand-in for a guest word, is one of those.
    // IOS32_FIXED_LAYOUT_COUNTED=0 makes it as swiftProxyFor does, and none
    // is counted. See ownership_containers.mm.
    void* standInForFixedLayout(uint32_t guest_obj, void* cls);
    // The guest's own methods by which an object Swift counts is counted, none
    // for a word that is no such object; a reference to one taken or given
    // back by them, false where there is none to ask; one taken through a weak
    // reference, false where the object is on its way out too; and one left
    // to the pool that is open. See swift_counts.mm.
    struct SwiftCounting {
        uint32_t retain = 0, release = 0, retain_weak = 0;
    };
    SwiftCounting swiftCounting(uint32_t word);
    bool countSwiftObject(uint32_t word, bool up);
    bool takeSwiftObjectIfAlive(uint32_t word);
    void autoreleaseSwiftObject(uint32_t word);
    static void releaseSwiftObjectLaterIn(ObjCBridge* maker, uint64_t session, uint32_t word);
    // The stand-in a word has, and none made for one that has none.
    void* standInThereIsFor(uint32_t word) const;
    bool countsStandIn(const void* proxy) const;
    bool countsStandInFor(uint32_t word) const;
    // The instance size the guest's own class_ro_t gives a class this side
    // synthesised, or 0 where there is none to read.
    uint32_t guestDeclaredSize(const void* cls) const;
    // A mutable data whose bytes are guest memory (Ios32GuestData), holding a
    // copy of `bytes`, with room for `capacity`. Owned by the caller (+1), or
    // null when the guest heap is full. See CgBridge's CFDataCreateMutable.
    void* makeGuestMutableData(const void* bytes, uint32_t len, uint32_t capacity);
    // The guest address of such a data's bytes; 0 for any other object.
    uint32_t guestAddressOfData(const void* data) const;
    // An immutable data whose bytes are a guest block holding a copy of
    // `bytes`, given back to the guest's heap when the data is deallocated in
    // this same session. Owned by the caller (+1), or null when the guest
    // heap is full. See the NSData arm of msgSend.
    void* makeGuestData(const void* bytes, uint32_t len);
    // Which session this is, counted from one across the process. A bridge can
    // be made again at the address of the last, so an object that outlives a
    // session asks this rather than comparing live() with a pointer it kept.
    uint64_t serial() const { return serial_; }
    // A guest block given back from a host object's deallocation, which can be
    // on any thread. Nothing once the session is standing down: the arena goes
    // with it.
    void freeGuestBlockFromHost(uint32_t addr);
    uint32_t swiftObjectOf(const void* proxy) const;
    // Whether an address really is a class this runtime knows. Public so the
    // preference store can make the same validated check before it asks a
    // value what type it is; see Ios32UserDefaults.
    static bool isRegisteredClassAddress(const void* cls);
    // The host queue a guest queue token stands for, or null if the token is
    // not one this side made. See the implementation.
    void* hostQueueFor(uint32_t token);
    // The guest has taken a reference on this object through the bridge.
    void guestTookReference(const void* obj);
    // Whether a guest-driven release may reach this object: only where the
    // guest has a reference of its own to give back. See the implementation.
    bool guestMayRelease(const void* obj);
    // An object whose last guest reference is to be noticed: the release that
    // takes the ledger's count of it to nothing is the one
    // guestLetGoOfItsLast acts on. A window the guest made is such an
    // object; see noteOwnedResult.
    void watchForLastReference(const void* obj);
    // The same for an instance of a class of the guest's own, which the
    // ledger does not count: its guest references are counted from here on,
    // starting at the one its +alloc gave. See the implementation.
    void watchInstanceForLastReference(const void* obj);
    // The guest has taken a reference to `obj` by a way that is not the
    // ledger's -- every place a guest's own instance is retained for it.
    // Nothing unless it is a watched instance.
    void guestInstanceRetained(const void* obj);
    // Called before a release of `obj` on the guest's behalf that reaches the
    // object at once -- -release, CFRelease, objc_release, the old value of a
    // property -- where the ledger counted it (guestMayRelease said yes on
    // this thread, just now) or does not count the object at all, and never
    // for an -autorelease, whose reference a pool holds until it drains.
    // Where that is the last reference the guest had to a watched object,
    // this does what the device's -dealloc would have shown; see the
    // implementation.
    void guestLetGoOfItsLast(const void* obj);
    // And before an -autorelease of `obj`, the same way: a watched object is
    // watched no more. See the implementation.
    void guestLeftItToAPool(const void* obj);
    // How many watched objects were let go of that way, for m32run --protos.
    uint64_t lastReferencesLetGo() const {
        return last_references_let_go_.load(std::memory_order_relaxed);
    }
    // What -retainCount and CFGetRetainCount answer the guest for a host
    // object it names by `word`: `real`, the count the object has, less the
    // references this bridge holds of it and the releases it declined, and
    // never below one; UINT32_MAX for what is never deallocated. See the
    // implementation.
    uint32_t guestRetainCount(uint32_t word, const void* obj, unsigned long real);
    // A release of `obj` the ledger had nothing for was declined: `counted`
    // where it was a -release, which the guest's next -retainCount is to
    // show. Logged by class; see the implementation.
    void noteDeclinedRelease(const void* obj, const char* cls, const char* how,
                             uint32_t word, bool counted);
    // The classes whose declined releases went on since the last heartbeat.
    void reportDeclinedReleases();
    // Whether a CFRelease, or a type's own release, that the ledger found
    // nothing owed for is to be declined rather than let through: only for an
    // object of a kind every reference the guest can come to own is written
    // down for. `through` is the function's name and `from` the guest's
    // caller, for the log. See the implementation.
    bool declinesUnownedRelease(const void* obj, const char* through, uint32_t from);
    // The kinds that is true of. Reads the object's class and, for a
    // CoreFoundation object without a class of its own, its type; messages
    // nothing.
    static bool ledgerIsWholeFor(const void* obj);
    // How many releases of that sort this session declined, and how many
    // typed releases with nothing owed it let through as before.
    uint64_t unownedReleasesDeclined() const {
        return unowned_releases_declined_.load(std::memory_order_relaxed);
    }
    uint64_t unownedTypedReleasesPassed() const {
        return unowned_typed_releases_passed_.load(std::memory_order_relaxed);
    }
    // Whether the guest's references to what this word names are kept in that
    // ledger: a host object, reached through a handle or a shell. An instance
    // in the guest window is the guest's own and is left to its own counts.
    bool ledgered(uint32_t word) const;
    // One of the image's own constant strings, which the guest's releases may
    // never take the last reference of. See ledgered.
    bool isImageLiteral(uint32_t word) const { return image_objects_.count(word) != 0; }
    // The unit that lay `place` -- a number below nought -- units from a string's
    // first, and whether a raise of Foundation's for such a place is one the
    // guest's Foundation did not make; then `answer` is what it answered. The send's
    // arguments are asked for by their number. See docs/bridge.md, "A place before a
    // string's first character".
    uint16_t unitBeforeTheFirst(const void* string, int64_t place) const;
    bool answeredBeforeTheFirst(void* receiver, void* sel,
                                const std::function<void(size_t, void*)>& argument, uint64_t* answer);
    // A reference the guest owned, handed to native code as the answer of a
    // guest method whose name says its caller owns what it returns. Off the
    // ledger without a release: the caller holds it now.
    void guestHandedOverReference(uint32_t word);
    // The answer of a function under the Create Rule, which the guest owns.
    // Only from the real function; see followsCreateRule and the generated
    // bridges' retOut.
    void guestOwnsCreated(uint32_t word);
    // A real host NSString with the guest string's contents, or null when the
    // object is not one this can read. See the note at the implementation.
    void* hostCopyOfSwiftString(uint32_t obj) const;
    // A submitted block has finished. `group` is the one it was submitted
    // into, 0 for none: that may now be empty, and what was waiting for it
    // runs.
    void noteGroupBlockFinished(uint32_t block, uint32_t group);
    void runGroupWaiters(uint32_t group);
    // Runs a copied block literal's own copy helper, which is the half of
    // Block_copy a memcpy is not; see the implementation.
    void runGuestBlockCopyHelper(uint32_t copy, uint32_t addr);
    // A guest-callable literal standing for a block this side owns, so a
    // framework's completion handler can be called by guest code. See the
    // implementation.
    //
    // A host block passed to a method of the guest's is the caller's, and no
    // reference to it is taken unless the guest keeps it. With a scope, the
    // literal made for a block that is still in its caller's frame is listed
    // in it and stands for the block where it is, uncopied;
    // endNativeBlockScope, which the scope's destructor calls, forgets every
    // listed literal the guest did not keep. The literal of a heap block
    // stands for it for as long as somebody else keeps the block. Without a
    // scope, and for a global block either way, the block is copied and kept
    // for good.
    struct NativeBlockScope {
        ObjCBridge* bridge = nullptr;
        // The literals made for blocks in the caller's frame.
        std::vector<uint32_t> made;
        NativeBlockScope() = default;
        NativeBlockScope(const NativeBlockScope&) = delete;
        NativeBlockScope& operator=(const NativeBlockScope&) = delete;
        ~NativeBlockScope() {
            if (bridge && !made.empty()) bridge->endNativeBlockScope(made);
        }
    };
    uint32_t guestBlockForNative(void* block, const std::string& encoding,
                                 NativeBlockScope* scope = nullptr);
    void endNativeBlockScope(const std::vector<uint32_t>& made);
    // The guest keeps a literal: a word that is the literal of a host block
    // this side holds no reference to has that block copied or retained,
    // once -- a frame's while the frame is there to copy from. Any other word
    // is left alone. Asked wherever the guest takes a reference to a block --
    // its Block_copy, a retain, a property store, a capture.
    void guestKeepsNativeBlock(uint32_t literal) {
        if (unowned_native_blocks_) keepUnownedNativeBlock(literal);
    }
    void keepUnownedNativeBlock(uint32_t literal);
    // For the probe: whether a word is a literal that stands for a host
    // block that is there now, and how many calls of one that was not have
    // been refused.
    bool standsForNativeBlock(uint32_t literal) const;
    uint32_t deadNativeBlockCalls() const { return dead_native_block_calls_; }
    // The block size allocGuest handed out at this address, or zero for a
    // pointer it never issued. What malloc_size answers for the object heap.
    uint32_t allocGuestBlockSize(uint32_t addr) const;
    void* objectFor(uint32_t handle) const;

    // printf-style formatting driven from the guest's own argument area.
    //
    // Public for m32run --format, which is the only way to see it. What it
    // decides is how many of the guest's four-byte words each conversion eats,
    // and an argument taken at the wrong offset does not fail -- it prints the
    // neighbouring word, which is a plausible number in the middle of a
    // sentence the guest wrote: a score posted from a game that ended on one
    // number can read as another, and nothing anywhere says so. Reaching this
    // through a send needs an app that formats something, so the fixtures drive
    // it directly instead.
    //
    // `locale` is the NSLocale (or the dictionary of the older spelling) of
    // -initWithFormat:locale:, or null. With one, each number and each %@ is
    // written as Foundation writes it for that locale -- grouped, with the
    // locale's decimal mark, -descriptionWithLocale: -- one conversion at a
    // time; see formatWithWords.
    std::string formatFromGuest(const std::string& fmt, Interpreter& interpreter,
                                uint32_t first_core, void* locale = nullptr);

    // The same walk over a guest va_list rather than a guest call frame.
    // `initWithFormat:arguments:` takes one, and its arguments are already in
    // guest memory rather than in registers -- so nothing about the frame
    // applies and only the source of the next word differs.
    std::string formatFromGuestVaList(const std::string& fmt, uint32_t va,
                                      void* locale = nullptr);

    // One conversion at a time, taking each argument from `word`. Both of the
    // above are this with a different `word`.
    std::string formatWithWords(const std::string& fmt,
                                const std::function<uint32_t()>& word,
                                void* locale = nullptr);

    // The same walk for NSPredicate's format, which is not printf's: `%K` is a
    // key path, `%@` is quoted where `%K` is not, and every argument reaches
    // the parser as an object rather than as text. So the answer is not a
    // string but the array `predicateWithFormat:argumentArray:` takes -- the
    // same method with the varargs already collected. Answers an NSArray*.
    void* predicateArgumentsWithWords(const std::string& fmt,
                                      const std::function<uint32_t()>& word);

    // The table stops naming an object that has deallocated. Called from the
    // object's own teardown, on whatever thread released it last -- which is
    // the one thing here that runs outside the guest lock, and why the two
    // containers have a lock of their own.
    void forgetHandle(uint32_t handle, void* obj);
    // A handle made to name the object an initialiser answered in place of
    // the one allocation it was made for, and the allocation +[NSData alloc]
    // answers a guest with. See handleBecame. `initialised` is false where
    // the move is not an initialiser's -- a view's kept context coming to
    // name the view's store, see CgBridge::keptContextUsed -- and decides
    // only what the log says of it.
    uint32_t handleBecame(uint32_t handle, void* from, void* to, bool initialised = true);
    void* newDataAllocation();
    void dataAllocationBecame(void* allocation, void* made);
    uint32_t initialisedDataHandle(uint32_t word, void* receiver, void* built);
    // See transient_handles_.
    void sweepTransientHandles();
    // How many timers, observers and descriptors with a callout of the
    // guest's the session's end would invalidate now.
    size_t calloutObjectsToEnd() const;
    void tableLetsGoWithTheGuest(const void* obj);
    void tableLetsGoOf(const void* obj);
    void giveBackTheTables(const std::vector<std::pair<uint32_t, void*>>& look);
    void sweepLastHeld(const std::vector<uint32_t>& fresh);
    // Entries that name an object, and the ones of them the table holds one
    // last reference for (see last_held_): what m32run --lastheld counts.
    size_t handleEntriesNaming() const;
    size_t handleEntriesHeldToTheLast() const;
    void takeTransientAgain(uint32_t handle, void* obj);
    bool entryOutlivedItsObject(uint32_t handle, void* obj);
    // An object the guest made and has let go of entirely gives the table's
    // references back at the end of the turn; and an image over such a
    // picture is held for a turn. See both in objc_bridge/handles.mm.
    void guestGaveBackWhatItMade(const void* obj);
    bool imageOverAPictureOfTheGuests(void* obj, const void* cls);

    // Whether something objectFor answered with may be messaged at all. See the
    // definition: an address inside the guest window is an object only if a
    // native class was written into its first word, and every other allocation
    // the guest ever made looks exactly the same from the address.
    bool messageable(const void* obj) const;
    // Whether a host pointer is a live object, by reading its isa without a
    // fault and finding that class registered: the test to make before
    // CFGetTypeID or any other question that reads the object's header. The
    // handle table should hold nothing else, but a value in handle range that
    // names a slot whose object is gone is still in it, and CFGetTypeID on
    // that took two apps down at launch.
    bool nativeObject(const void* obj) const;
    // A UITouch or its UITouchesEvent: UIKit's for the touch sequence, so the
    // guest's own retain/release of one is a no-op. Cached by class.
    bool uikitOwnsLifetime(const void* obj) const;
    bool cannotBeAnObject(const void* obj) const;
    // Whether a host pointer is one an opaque token stands for and is not an
    // object now: the one kind of host address messageable() refuses.
    bool opaqueThatIsNoObject(const void* obj) const;

    // Block_copy for a literal the guest built on its stack: writes the guest
    // address of a heap copy to `out` and answers true, or answers false and
    // leaves `out` alone for anything that is not a block. See the definition.
    // `told_a_block` is for the runtime's own _Block_copy, which is handed a
    // block by definition and never reads its isa; see stackBlockSize.
    bool blockCopyForGuest(uint32_t addr, uint32_t* out, bool told_a_block = false);
    // The block runtime's own count, kept for the heap copies
    // blockCopyForGuest makes, as libclosure keeps it: in the copy's flags,
    // with BLOCK_NEEDS_FREE, the copy's dispose helper run and the copy
    // given back at the last release. See block_counts.mm.
    //
    // retainGuestBlock is Block_copy for whoever keeps a block: a literal in
    // a frame is copied (one reference, the caller's), a copy of ours gains
    // one, and anything else -- a global literal, a literal this side made
    // for a host block, a word that is not a block -- comes back as it is
    // with nothing taken. The caller keeps what it answers, and gives that
    // back with releaseGuestBlock where the reference ends.
    //
    // releaseGuestBlock is Block_release, made where the guest may be
    // entered: in a trap, or in the pump. The last one runs the copy's
    // dispose helper there and then -- or, where the guest cannot be entered
    // just now, at the pump's next safe point. A release of a word that is
    // not one of our copies is said, once in a while, and is nothing; so is
    // one of a copy already at nought. releaseGuestBlockLater is the same
    // from any thread at all, made at the pump's next safe point.
    //
    // IOS32_BLOCKS_COUNTED=0 is the side as it was: copies marked global,
    // never counted and never given back, and every release nothing.
    static bool blocksCounted();
    // IOS32_BLOCKDEBUG=1: each copy made, retained, released and given back,
    // with the counts after it, and the counts at the session's end.
    static bool blockDebug();
    // `took`, where given, says whether a reference was taken: the one the
    // caller is to give back.
    uint32_t retainGuestBlock(uint32_t addr, bool told_a_block = false, bool* took = nullptr);
    void releaseGuestBlock(uint32_t addr, const char* who);
    void releaseGuestBlockLater(uint32_t addr);
    // The same from a host block or object that may outlive the session it
    // was made in: nothing unless `maker` is still the live bridge, in the
    // session `session` names. A bridge can be made again at the address of
    // the last.
    static void releaseGuestBlockLaterIn(ObjCBridge* maker, uint64_t session, uint32_t addr);
    // Asked of every word ARC retains and releases, so the empty map --
    // an app that never copies a block, or the switch off -- is no lookup.
    bool isCountedGuestBlock(uint32_t addr) const {
        return !counted_blocks_.empty() && counted_blocks_.count(addr) != 0;
    }
    // A guest -autorelease of a copy of ours: a host object in the pool the
    // guest has open, whose end is the copy's release.
    void autoreleaseGuestBlock(uint32_t addr);
    // A __block variable _Block_object_assign has just moved to the heap,
    // counted from two -- the copy that moved it and the frame that declared
    // it, which gives its own back with _Block_object_dispose at the end of
    // its scope -- and one more for each copy that captures it after that.
    // The last release runs its byref_destroy helper and gives it back.
    void noteMovedGuestByref(uint32_t moved, uint32_t size);
    bool retainGuestByref(uint32_t byref);
    void releaseGuestByref(uint32_t byref, const char* who);
    bool isCountedGuestByref(uint32_t addr) const {
        return counted_byrefs_.count(addr) != 0;
    }
    // What _Block_object_dispose gives back of a captured object: the
    // reference _Block_object_assign's retain took, released as the guest's
    // objc_release releases.
    void guestReleasesCapturedObject(uint32_t word);
    // The logical count of a copy or variable of ours, or zero; for the
    // probe.
    uint32_t guestBlockRefCount(uint32_t addr) const;
    // The releases left for the pump, made in the order they came.
    void runDeferredBlockReleases();
    bool deferredBlockReleasesWaiting() const {
        return deferred_block_waiting_.load(std::memory_order_acquire);
    }
    // What has been made, given back and refused this session, and how many
    // copies and variables are alive now, as one line. IOS32_BLOCKDEBUG=1
    // says it at each change, and at the session's end.
    std::string guestBlockCountsLine() const;
    // While one of these is alive on a thread, a last release made there
    // does not enter the guest and waits for the pump instead: what blockFor's
    // marshalling holds -- it enters the guest only to run a literal's copy
    // helper -- and what the probe holds to see the wait.
    struct NoGuestEntryForBlocks {
        NoGuestEntryForBlocks();
        ~NoGuestEntryForBlocks();
        NoGuestEntryForBlocks(const NoGuestEntryForBlocks&) = delete;
        NoGuestEntryForBlocks& operator=(const NoGuestEntryForBlocks&) = delete;
    };
    // A guest block a send hands a framework where the framework takes a
    // block (`@?`): the native block standing for it, as blockFor's does --
    // but a stack block, which a framework that keeps it copies, as it copies
    // the literal on a device. The copy takes a reference to the guest's
    // heap copy and gives it back when the framework lets go of it (at the
    // pump); the send's own reference goes at the end of the send, with the
    // WrapperScope msgSend holds. So a completion handler, an operation's
    // block or a notification observer's is given back when its holder lets
    // go, and a block the framework only calls, when the call returns.
    // Without a scope on this thread, for anything that is not a literal or
    // a copy of ours, and with IOS32_BLOCK_WRAPPERS_COUNTED=0, it is blockFor,
    // whose wrapper keeps its copy for the session.
    void* scopedBlockFor(uint32_t addr, const char* selector);
    static bool blockWrappersCounted();
    struct WrapperScope {
        explicit WrapperScope(ObjCBridge& bridge);
        ~WrapperScope();
        WrapperScope(const WrapperScope&) = delete;
        WrapperScope& operator=(const WrapperScope&) = delete;
        ObjCBridge& bridge;
        // The send's references to the guest's copies, and the wrappers it
        // handed over, each marked in flight until the send ends: only then
        // may a framework copy one, or call one it did not copy.
        std::vector<uint32_t> held;
        std::vector<void*> wrappers;
        // The send this one is inside of, on this thread.
        WrapperScope* outer;
    };
    // How big a literal is, by its own descriptor, and zero for anything that
    // is not a stack block. Beside blockCopyForGuest because the same caller
    // wants both: the libc bridge's _Block_object_assign reports on a capture
    // that came out wrong, and the literal it came out of is the report.
    uint32_t blockSizeForGuest(uint32_t addr) const { return stackBlockSize(addr); }
    // Whether a word is one of the guest's block literals, in a frame or
    // copied: its first word is the cell __NSConcreteStackBlock or
    // __NSConcreteGlobalBlock was bound to (the copies blockCopyForGuest makes
    // keep the literal's), and it has an invoke. Exact for the same reason
    // stackBlockSize is: no object's isa is either cell.
    bool isGuestBlockLiteral(uint32_t addr) const;
    // objectFor, except that a guest block literal is its native wrapper:
    // what a collection or an invocation argument holds where the guest put a
    // block as an id. Not objectFor itself, whose callers in msgSend want the
    // literal to reach the block arms there.
    void* objectOrBlockFor(uint32_t word);
    // The literal whose copy helper is running on this thread, or zero. Set
    // around the helper and read where a capture that came out wrong is
    // noticed, which has nothing else to name it by. See
    // runGuestBlockCopyHelper.
    static thread_local uint32_t copying_block_;
    uint32_t blockBeingCopied() const { return copying_block_; }
    // Where the guest was when the copy was asked for. The helper runs in a
    // nested interpreter of its own, so by the time a capture is noticed to be
    // wrong the caller's own stack pointer is two frames away -- and whether
    // the literal was inside that frame or left over from an earlier call in
    // the same slice is the whole question.
    static thread_local uint32_t copying_sp_;
    static thread_local uint32_t copying_lr_;
    uint32_t blockCopyAskedAtSp() const { return copying_sp_; }
    uint32_t blockCopyAskedAtLr() const { return copying_lr_; }

    // A container the guest asked to hold plain pointers, said at the moment
    // it is made, and asked again where a collection is about to be handed
    // something.
    //
    // Only the CF constructors can say this: the callbacks argument is the
    // whole of the difference and it is gone by the time the container is a
    // `__NSCFArray` like any other. See _CFArrayCreateMutable in cg_bridge.mm
    // for what the guest means by it, and the guard in msgSend for what it
    // costs to have forgotten.
    //
    // The address, not a reference, so a container the guest releases can in
    // principle have its address reused by another. What that would cost is
    // one array not getting the guard -- which is what every array had before
    // the guard existed -- and it is worth less than holding a guest's
    // containers alive for the life of the process to prevent.
    //
    // A dictionary has two sides and its two callbacks arguments are
    // separate: string keys over plain-pointer values is an ordinary thing to
    // ask for, and a guest's label cache can ask for it. So the sides are
    // noted apart, and holdsPlainPointers answers for the members -- an
    // array's elements, a dictionary's values -- with holdsPlainKeys for the
    // other side. A container made with the CFType callbacks is noted too,
    // with neither, so that one at an address a plain one had is not taken
    // for it.
    void noteHoldsPlainPointers(const void* container, bool keys = true,
                                bool values = true, bool called = false);
    // Whether callbacks of the guest's own are run for one of the sides.
    bool callsGuestContainerCallbacks(const void* container) const;
    bool holdsPlainPointers(const void* container) const;
    // Whether any container is held that way at all: one load, for the
    // generated bridges, which ask for every token argument they take.
    bool anyPlainContainers() const {
        return any_plain_containers_.load(std::memory_order_relaxed);
    }
    // A CFArray made with null callbacks whose every value names an object
    // this side gave out -- a handle or a shell -- as an autoreleased array of
    // those objects: the same array as far as a framework reading it can
    // tell. Anything else comes back as it was.
    const void* plainArrayAsObjects(const void* container);
    bool holdsPlainKeys(const void* container) const;
    // A send to such a container that asks about a member or a key, answered
    // with the guest's own words the way the C functions answer: `a` and `b`
    // are the two words after the selector, as the guest passed them, and
    // `answer` is what the guest is to read. False where the send is not one
    // of those, or the container holds nothing under the word, and the send
    // then goes on as any other does. See the definition.
    bool plainContainerSend(const void* receiver, const char* name, uint32_t a, uint32_t b,
                            uint32_t* answer);
    // The names it may answer, which is what CachedSel::kPlainContainerAsk
    // says of a selector.
    static bool plainContainerName(const char* name);
    // The container has gone, and its address may be anything next.
    void forgetPlainPointers(const void* container);
    // The callbacks a guest gave for one side of a container -- its members,
    // its keys or its values -- as it gave them: each the guest's own
    // function, a framework's (a trap, or the address of one of the standard
    // callbacks' own), or none.
    struct GuestContainerCallbacks {
        uint32_t retain = 0, release = 0, equal = 0, hash = 0;
        bool any() const { return retain || release || equal || hash; }
    };
    // ...and as CoreFoundation is given them: functions of this side's that
    // run the guest's where CoreFoundation runs a callback, with the words
    // the guest put in. `objects` is a side that holds objects, whose equal
    // and hash alone may be the guest's; another holds the guest's words.
    // False where there is nothing to run, or no room for another set, and
    // the container is then one of plain pointers. See
    // container_callbacks.mm.
    struct HostContainerCallbacks {
        const void* (*retain)(CFAllocatorRef, const void*) = nullptr;
        void (*release)(CFAllocatorRef, const void*) = nullptr;
        Boolean (*equal)(const void*, const void*) = nullptr;
        CFHashCode (*hash)(const void*) = nullptr;
    };
    bool hostContainerCallbacks(const GuestContainerCallbacks& guest, bool objects,
                                HostContainerCallbacks* host);
    // One of those, called: the guest's function of the set `slot` is for.
    static const void* containerRetains(int slot, const void* value);
    static void containerReleases(int slot, const void* value);
    static bool containerFindsEqual(int slot, const void* one, const void* other);
    static CFHashCode containerHashes(int slot, const void* value);
    // The guest's word for what such a container holds or is asked for: a
    // word as it is, and an object, which is what a send hands over, by the
    // word the guest has for it.
    uint32_t containerWord(const void* value);
    // The object a word of the guest's names, without making a stand-in for
    // what is none, as objectFor may; and what such a container holds for the
    // word. That is the object, where there is one: Foundation sends messages
    // to the members of a collection. Else the word.
    const void* containerObject(uint32_t word);
    const void* containerMember(uint32_t word);
    // Whether a guest's function pointer is this side's own function of that
    // name.
    bool trapIsNamed(uint32_t trap, const char* name) const;
    // The functions in a standard record of container callbacks, for a guest
    // that copies one and changes a function in it, or calls one of them.
    void fillStandardContainerCallbacks(uint32_t record, bool hashed, bool copies);

    // The native block that stands for one the guest built, or null if its
    // shape cannot be worked out. A handle is no use here: what the framework
    // does with a block is load a function pointer out of it and branch there,
    // so it has to be given something whose fields are where the host expects
    // them and whose invoke leads back into the guest. `selector` is the method
    // the block is an argument to, and is only consulted for a block whose own
    // descriptor carries no signature.
    //
    // A stack literal is moved onto the guest heap first and the wrapper is
    // built on the copy; see the definition for what that is worth and what it
    // costs.
    // `hold` is for a block that is only being kept or messaged -- a receiver,
    // or an argument its method declares as an object: one with no signature
    // anywhere is then wrapped all the same, to be held. See the
    // implementation.
    void* blockFor(uint32_t addr, const char* selector, bool hold = false);

    // The guest bytes a wrapper of this bridge's stands for -- the heap copy,
    // not the address it was wrapped from -- or zero for a block from anywhere
    // else. Nothing in the bridge asks: m32run --blocks does, because the copy
    // has no other name from outside.
    uint32_t guestBlockBody(const void* native) const;

    // Something branchable standing for a guest function passed as '^?'. The
    // encoding says only that it is a function, so `selector` -- the method it
    // is an argument to -- is what says which one; see functionSignatureFor.
    void* functionFor(uint32_t addr, const char* selector);

    // "NSString: AppDelegate" -- for traces and failure messages.
    std::string describe(uint32_t handle) const;
    // A handle naming a native string with these contents. The harness is
    // plain C++ and the string shims work on objects, so this is how a probe
    // gives one an argument; describe() reads the answer back.
    uint32_t stringHandle(const char* text);
    // Guest classes whose native superclass could not be found. On macOS this
    // is every UIKit-derived class, which is expected and not an error.
    const std::vector<std::string>& unregisteredClasses() const {
        return unregistered_;
    }

    size_t liveHandles() const { return objects_.size(); }
    const std::vector<std::string>& unimplemented() const { return unimplemented_; }
    uint64_t messagesSent() const { return messages_; }
    // Import traps taken through dispatch so far; see trap_seq_.
    uint64_t trapsTaken() const { return trap_seq_.load(std::memory_order_relaxed); }
    // ...and those of them the main context took; see main_trap_seq_.
    uint64_t mainTrapsTaken() const { return main_trap_seq_.load(std::memory_order_relaxed); }
    // What the stall watch calls a guest whose main thread has not come back,
    // from what it did since the last look. Traps count as well as steps (see
    // trap_seq_), and the traps are the main context's own: another thread's
    // say nothing about whether the main one is going round or standing.
    static const char* stallVerdict(uint64_t steps_run, uint64_t main_traps_taken) {
        return steps_run || main_traps_taken ? "looping" : "blocked, not looping";
    }
    // How many of those were struct returns made as a typed call; see
    // msgSendPlainStruct.
    uint64_t plainStructSends() const { return plain_struct_sends_; }
    // How many sends went through NSInvocation, which is what a send with a
    // float, a double or a struct in it costs where sendIsTyped says no.
    uint64_t invocationSends() const { return invocation_sends_; }
    // How many times the libffi path of a send has had a call laid out for
    // it (ffi_prep_cif), by any bridge in this process: once for each
    // signature it meets, where it was once for every send. See SendShape.
    static uint64_t sendCifsPrepared();
    // How many times an isa was read through the kernel, by anything in this
    // process: the read that cannot fault, and a trap each time. A send to a
    // framework's object makes one, and a probe counts them to say so.
    static uint64_t isaKernelReads();
    uint32_t ivarsRelocated() const { return ivars_relocated_; }
    uint32_t constantStrings() const { return constant_strings_; }
    uint32_t trampolines() const { return trampolines_; }
    uint32_t trampolinesFailed() const { return trampolines_failed_; }
    uint32_t heapUsed() const { return heap_next_ - kGuestHeapBase; }
    LibcBridge& libc() { return libc_; }
    GlesBridge& gles() { return gles_; }

    // Where the guest reads the bytes of a CFData, a copy of `size` of them kept
    // for as long as the data is there: the same address at every ask, so that
    // a pointer the guest kept stays good. 0 where there is no room.
    uint32_t cfDataMirror(const void* data, uint32_t size);
    // How many datas the guest has a copy of the bytes of, by either name.
    size_t bytesOnRecord() const { return guest_buffers_.size() + cfdata_mirrors_.size(); }
    AlBridge& al() { return al_; }
    AudioBridge& audio() { return audio_; }
    CgBridge& cg() { return cg_; }
    uint64_t guestAllocations() const;
    // Frames the guest has finished; see presented_.
    // Whether a call on this selector is a display-link tick that would be
    // re-entering one already in flight. Claims the flag when it is not; see
    // display_sel_.
    // False when this call is a display-link tick arriving on top of one
    // already in flight, which is the caller's cue to drop it. `claimed` says
    // whether the flag was taken and so has to be given back.
    bool claimDisplayTick(const char* sel, bool* claimed);
    // Whether a call of `sel` on `target` with the one object `arg` is a timer's
    // that came due in a turn of the loop taken for a transition, and then it
    // is made after that. See finishTransition.
    bool keptForAfterTheTransition(void* target, const void* sel, void* arg);
    void releaseDisplayTick();
    // Whether a guest frame is running right now, on this thread. Real
    // hardware delivers a touch between two frames and never inside one; here
    // a frame that lends its turn pumps the run loop, and the run loop hands
    // the guest a touch in the middle of its own state update.
    bool insideDisplayTick() const { return in_display_tick_; }
    // Both halves back to nothing: the selector belongs to the session that
    // made the link, and a flag left set would drop every frame of the next.
    void forgetDisplayTick();
    // The main queue's blocks whose places have been reached, run before a
    // block or an operation of the guest's that a queue is calling. See
    // askMainQueue. Only for a call the loop itself makes, which is at the
    // depth the place was reached at: one from inside a framework call waits
    // for the loop, as on a device.
    void answerMainQueueFirst() {
        if (main_queue_asks_.load(std::memory_order_relaxed) > 0 && pthread_main_np() &&
            host_call_depth_ == main_queue_reached_depth_)
            answerMainQueue();
    }

    uint64_t presentedFrames() const {
        return presented_.load(std::memory_order_relaxed);
    }
    // A frame this side presented for the guest, which no
    // -presentRenderbuffer: send marks: a GLKView stand-in's -display ends in
    // the present itself. Without it a GLKit guest's frames read 0 for the
    // whole of a run that drew a thousand. Only the count -- noteFrameCost
    // reads what the bridge's section guards, and this arrives outside it.
    void notePresentedFrame() { presented_.fetch_add(1, std::memory_order_relaxed); }
    bool launched() const { return launched_; }
    // Whether an exit(0) now is the app quitting: it has launched, and the
    // stop has not begun. See noteGuestExited.
    bool cleanExitEndsSession() const {
        return launched_ && !shut_down_ && !going_away_.load(std::memory_order_relaxed);
    }
    // What the system hands a standalone app from outside -- a URL, a document,
    // a notification, an item of its icon's menu -- under the keys of UIKit's
    // launch options: before the guest is launched, what it is launched with,
    // and after, for its delegate to be told of. See handed_from_outside.mm.
    void setLaunchOptions(void* options);
    void handFromOutside(void* handed);
    void readyForOutside();
    void tellGuestOf(const char* callback, void* what, bool and_be_told = false);
    void tellGuestOfItem(void* item);
    int launchResult() const { return launch_result_; }
    void* launchedDelegate() const { return launched_delegate_; }
    // Instructions executed inside native -> guest callbacks.
    uint64_t guestSteps() const { return guest_steps_; }
    // Steps of calls still in flight, as the stall watch reads them: told a
    // slice's worth at a time while a call runs. See slice_steps_.
    uint64_t stepsToldInFlight() const { return slice_steps_.load(std::memory_order_relaxed); }
    uint64_t deepestCall() const { return deepest_call_; }
    uint32_t deepestStop() const { return deepest_stop_; }
