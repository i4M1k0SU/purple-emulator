// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: the vsync top-up, guest threads on host threads, the mutex operations, the frame profile and the queues.
    // ---- The vsync top-up. See topUpGuestVsync.
    //
    // `vsync_fn_` is the guest's own _ADXM_ExecVint, found once by name in the
    // images' exports and zero for every app that does not carry CRI.
    // `vsync_ticks_` is what the guest's driver has done, read out of the
    // condition variables it signals, and `vsync_last_` when the last tick of
    // any origin -- the guest's or this side's -- happened. One is added only
    // once a sixtieth of a second has passed since that, which is a rate this
    // cannot overshoot; a deficit was tried first and took the app to 66 Hz.
    // Nothing is done until the guest has ticked once of its own accord:
    // before that CRI is not set up, the call is a no-op by its own test, and
    // calling it would only say that this side had not waited.
    uint32_t vsync_fn_ = 0;
    bool vsync_looked_ = false;
    uint64_t vsync_ticks_ = 0;
    double vsync_last_ = 0.0;
    uint64_t vsync_topped_ = 0;
    bool vsync_in_ = false;
    void* vsync_timer_ = nullptr;

    // ---- Guest threads on host threads of their own.
    //
    // Every guest thread has one, start to finish (hostedThreadMain). Until
    // 2026-12 a switch put them back on a cooperative scheduler
    // that ran them in bites from pumpThreads; that arm went unused, drifted
    // from this one, and is gone (docs/threads.md).
    //
    // The section boundary as it stood before it was shrunk: the bridge held
    // for the whole length of a callback rather than only across the bridge
    // calls in it. IOS32_BRIDGE_WIDE=1, read once at construction.
    //
    // Kept because the claim this change makes is a claim about contention,
    // and a test of it needs the losing arm to run in the same binary from the
    // same probe -- the standard --gmutex and --hthreads already set. See
    // leaveBridgeForGuestRun and m32run --bridge.
    bool wide_section_ = false;
    // What a hosted thread does when a shim parks it: the shim asks for a
    // yield and leaves the pc on the trap, and the thread stops *itself* until
    // the trap is worth retrying.
    //
    // The wait is capped at kParkSlice whether anything notifies or not, and
    // that cap is what the correctness argument rests on: a wake that is
    // missed costs one cap, never a hang. Which is why only the cheapest
    // notifies are made at all -- a guest mutex being dropped while a park
    // that it can end is under way, a hosted thread finishing, a semaphore
    // posted while a thread is parked on one -- and every other way a park
    // can end (a condition signalled, a sleep elapsing) rides the cap. The cap
    // is the pump's own interval, so a parked hosted thread re-tests its trap
    // no less often than the cooperative pump once re-entered one.
    std::mutex park_mutex_;
    std::condition_variable park_cv_;
    static constexpr double kParkSlice = 0.002;
    // What makes a notify mean anything. `wait_for(lk, d, pred)` re-tests its
    // predicate and goes back to sleep for the rest of the slice, so a park
    // whose predicate was `stop_threads_` alone **could not be woken**: the
    // notify from dropGuestMutex was swallowed and every park ran its full
    // cap, whatever the comment above said. A counter the waker bumps is what
    // the predicate needed, and it is read into `seen` before the wait so a
    // wake that arrives first is not one that is missed.
    //
    // Not written under park_mutex_, deliberately: the waker is every guest
    // mutex release in the process, and a lock there would cost more than the
    // 2 ms it saves. The one thing that costs is a notify landing between the
    // predicate's first evaluation and the wait itself -- and that is the case
    // the cap has always covered.
    std::atomic<uint64_t> park_gen_{0};
    // Told to stop where they are. Read at every slice boundary and by both
    // waits, so that a teardown does not have to wait out a guest thread that
    // has decided to sleep for a second.
    std::atomic<bool> stop_threads_{false};
    // How many guest contexts have host threads at this instant, and the most
    // there have ever been. See hostedThreadMain for what this is and, more
    // importantly, what it is not.
    std::atomic<uint32_t> hosted_live_{0};
    std::atomic<uint32_t> hosted_peak_{0};
    // Parks answered by the cap rather than by a notify, and parks in total.
    std::atomic<uint64_t> hosted_parks_{0};
    // See holdThreadStartsForProbe. False in the app, always.
    std::atomic<bool> hold_thread_starts_{false};
    // The body of a hosted guest thread: bind the context, run it to its end,
    // publish the exit. `t` is a pointer and not an index because threads_ is
    // reserved to kMaxGuestThreads (see the constructor), so a slot's address
    // is stable for the life of the session while its index is only stable
    // while nobody pushes.
    void hostedThreadMain(GuestThread* t);
    // startBehindMain for a thread of pthread_create's, ahead of its first instruction,
    // and what both come to: a wait that ends early once `goes_on` says so.
    void startBehindMain(GuestThread& t);
    void beginBehindMain(const char* body, const std::function<bool()>& goes_on);
    // A hosted thread's park, and the wake for it. Bounded; see kParkSlice.
    void parkHostedThread(GuestThread& t);
    void wakeParkedThreads() {
        park_gen_.fetch_add(1, std::memory_order_release);
        park_cv_.notify_all();
    }
    // A semaphore has been posted: a thread parked on one is told now, and
    // not at its next cap. Called after the post, which moved the cell the
    // park's predicate reads. park_mutex_ is taken and dropped for the
    // reason guestMutexFreed takes the table: a park between its predicate
    // and its sleep holds that mutex, and a notify made then would be lost.
    // A post is rare beside a mutex release, and the lock is taken only when
    // some thread is parked on a semaphore.
    void guestSemaphorePosted() {
        if (!parkWakeOn()) return;
        if (!parked_on_sem_.load(std::memory_order_seq_cst)) return;
        { std::lock_guard<std::mutex> lk(park_mutex_); }
        park_cv_.notify_all();
    }
    // A semaphore is about to be posted: the threads parked on it are what
    // the post wakes, written down for a watch this host thread has open.
    // See watchGuestWakes; nothing is done without one.
    void noteGuestWakes(uint32_t sem);
    // The wait settleBeforeSlice makes: the turn and the section lent until
    // the threads in `woke` have answered or the steady clock reaches `until`.
    // Refused when it cannot help -- no thread on a host thread of its own
    // -- or when a stop is asked of the main
    // context; Cut when such a stop arrived during it; Ended when the session
    // is going. Called with the section held, and leaves it held.
    enum class WakeWait { Answered, Unanswered, Cut, Refused, Ended };
    WakeWait awaitGuestWakes(const std::vector<GuestWake>& woke, double until);
    // IOS32_PARK_WAKE=0: a park on a semaphore listens for every mutex
    // release and for no post, and a release wakes whatever is parked, as
    // both did.
    static bool parkWakeOn();
    // Stops every hosted thread and waits for it. Called with nothing held --
    // a hosted thread on its way out needs the bridge to publish its exit, so
    // joining from inside the section would be joining something that is
    // waiting for the joiner.
    void stopHostedThreads();
    // The loops turnGuestRunLoop and turnGuestCFRunLoop are turning, as
    // CFRunLoopRefs, each retained for as long as it is listed; and whether
    // stopGuestRunLoops has run.
    struct TurnedLoop {
        const void* loop;
        // Where a CFRunLoopStop the guest sends this loop is written down,
        // for a turn that ends on one -- CFRunLoopRun's. Null for a turn that
        // does not, which is each of NSRunLoop's.
        std::atomic<bool>* stop_asked;
    };
    std::mutex guest_loops_mu_;
    std::vector<TurnedLoop> guest_loops_;
    std::atomic<bool> guest_loops_stopped_{false};
    // One loop on that list for as long as this lives, and off it on every
    // way out. `listed()` is false when the session's stop came first, and
    // the loop is then not to be turned at all.
    //
    // And, for as long as it is listed, an observer of the bridge's own in
    // the mode being turned, which is what lets the session end a run that
    // CoreFoundation is not asked to time. See the definition.
    class ListedGuestLoop {
    public:
        ListedGuestLoop(ObjCBridge& bridge, const void* loop, const void* mode,
                        std::atomic<bool>* stop_asked);
        ~ListedGuestLoop();
        ListedGuestLoop(const ListedGuestLoop&) = delete;
        ListedGuestLoop& operator=(const ListedGuestLoop&) = delete;
        bool listed() const { return listed_; }

    private:
        ObjCBridge& bridge_;
        const void* loop_;
        const void* mode_;
        std::atomic<bool>* stop_asked_;
        bool listed_ = false;
        // The observer, a CFRunLoopObserverRef; null where the loop is turned
        // in timed passes instead (IOS32_RUNLOOP_PASSES=1).
        void* watch_ = nullptr;
    };
    // Whether a wait the device leaves untimed -- CFRunLoopRun, -[NSRunLoop
    // run], a date in the distant future -- is cut into timed passes of a
    // second, as every one was once. IOS32_RUNLOOP_PASSES=1. See
    // turnGuestCFRunLoop.
    static bool guestLoopPasses();
    // Whether a guest run loop source's schedule and cancel callbacks are
    // given the guest's words for the loop and the mode, as the device gives
    // them the loop and the mode, and not zeroes. IOS32_SOURCE_LOOP=0 turns
    // it off. See _CFRunLoopSourceCreate.
    static bool sourceLoopWords();
    // CFRunLoopRun on a thread of the guest's own: the calling thread's loop
    // in the default mode until it is stopped or runs out of things to run.
    // guestCFRunLoopRun's, which has given up the section and the turn by
    // the time it asks. See the definition.
    void turnGuestCFRunLoop();
    // The stop report the pump prints for a thread that faulted, shared with
    // the hosted runner so that a guest thread's death reads the same however
    // it was being run.
    void reportThreadStop(const GuestThread& t, StopReason r);

    // The three halves of the table, so that the mutex shim, the takeover and
    // the condition-variable wait all move ownership the same way. Each takes
    // mutex_table_ itself; none may be called with it held.
    //
    // takeGuestMutex answers the depth `self` now holds it to -- 1 for a
    // first acquire, more for a recursive one, 0 for somebody else's, which is
    // the distinction the per-context counter needs and a bool cannot make.
    // dropGuestMutex answers whether the last hold went, and notifies. See the
    // mutex block in dispatch() for the rest.
    uint32_t takeGuestMutex(uint32_t addr, uint32_t self);
    bool dropGuestMutex(uint32_t addr, uint32_t self);
    // A read hold on an rwlock another context holds for reading: answers
    // how many read holds `self` now has beside the owner's, 0 where the lock
    // is not shared that way. And the release of one, which answers whether
    // it was a shared hold or the owner's last one handed on to a reader --
    // either way nothing is left for the mutex path to do. `held` is the
    // releasing context's own counter. Both take mutex_table_ themselves.
    uint32_t shareGuestRead(uint32_t addr, uint32_t self);
    bool releaseGuestRead(uint32_t addr, uint32_t self, std::atomic<uint32_t>& held);
    // Shared read holds in the whole session, so correctHeldCount -- which
    // counts only owners -- can leave a context that has some alone.
    std::atomic<uint32_t> rw_shared_{0};
    // An unlock from a context that is not the holder, which a default mutex
    // on Darwin honours: answers the holder it was taken from, or 0 where it
    // was refused. See its definition.
    uint32_t dropGuestMutexHeldElsewhere(uint32_t addr, uint32_t self);
    // The type a static initialiser gave the mutex at `addr`; see
    // GuestMutex::kind.
    uint8_t staticMutexKind(uint32_t addr) const;
    // PTHREAD_MUTEX_RECURSIVE attributes in guest memory, for
    // std::recursive_mutex's constructor. Made once.
    uint32_t recursiveMutexAttr();
    uint32_t recursive_mutex_attr_ = 0;
    uint32_t xmlLibraryMutex();
    uint32_t xml_library_mutex_ = 0;
    // The mutex objc_copyCppObjectAtomic copies under, made once; and a new
    // PTHREAD_RECURSIVE_MUTEX_INITIALIZER in guest memory, 0 with no room.
    uint32_t cxxCopyMutex();
    uint32_t cxx_copy_mutex_ = 0;
    uint32_t newRecursiveMutex();
    // @synchronized's locks, each lent to an object while any context is
    // inside a section on it or waiting to be; see lendObjectLock. `lend`
    // counts one more user and answers the lock, 0 with no room for one;
    // `objectLock` answers the one an object has, 0 for none; `giveBack`
    // counts one user less.
    struct ObjectLock {
        uint32_t object, cell, users;
    };
    std::mutex object_locks_mutex_;
    std::vector<ObjectLock> object_locks_;
    uint32_t lendObjectLock(uint32_t object);
    uint32_t objectLock(uint32_t object);
    void giveBackObjectLock(uint32_t cell);
    // The import an atomic getter's answer is kept through, plus one; made at
    // the first, inside the section.
    uint32_t kept_answer_import_ = 0, kept_retain_import_ = 0;
    // The slot for a guest address. `find` is lock-free and answers null for
    // an address that has never been seen or that lives in the overflow map,
    // which is the fast path's whole test for "is this one I may answer".
    // `make` gives it one; the Locked form is for a caller that already holds
    // mutex_table_.
    GuestMutex* guestMutexFind(uint32_t addr);
    // The same question asked properly: the array, and then the overflow map
    // under mutex_table_. Every path but the fast one wants this -- a release
    // or a destroy that could not see an overflow entry would leave that mutex
    // owned for the rest of the session, which is a guest thread that never
    // gets its section back. Answers null for an address never locked, so a
    // defensive unlock still makes no record.
    GuestMutex* guestMutexLookUp(uint32_t addr);
    GuestMutex* guestMutexMake(uint32_t addr);
    GuestMutex* guestMutexMakeLocked(uint32_t addr);
    // Take a slot for `self`, answering the depth it now holds it to and 0
    // for somebody else's. The compare-and-swap is the take: every path that
    // moves ownership goes through this one, because the fast path is not
    // under mutex_table_ and a plain read-modify-write next to it would not
    // exclude anything.
    static uint32_t takeGuestMutexSlot(GuestMutex& m, uint32_t self);
    // Tell whoever is waiting that a mutex came free. Called with nothing
    // held; see mutex_sleepers_ for why the table is taken and dropped again
    // rather than simply notified over.
    void guestMutexFreed();
    // A counter that must not go below zero, decremented from more than one
    // host thread. locks_held and main_locks_ are both this shape: the holder
    // raises its own, and a destroy or a takeover lowers somebody else's.
    static void dropHeldCount(std::atomic<uint32_t>& n);
    // Who holds it now, 0 for nobody. For diagnostics and for the retry loops,
    // which want to know whether to keep going without claiming anything.
    uint32_t guestMutexOwner(uint32_t addr);
    // Whether that owner is a guest thread with a host thread of its own.
    bool mutexHeldByHostedThread(uint32_t addr);
    // The main context's wait for another thread's work, true once `done`
    // says so; false at the guest's deadline (in seconds of dispatchNow's
    // clock, 0 for none), at kMainWaitGiveUp without one, and where the
    // session is ending. Waits given up are counted: a count that climbs is a
    // guest waiting for what no thread is ever going to do. See the
    // definition.
    bool waitOnMain(Interpreter& interpreter, const char* what, uint32_t at, double deadline,
                    const std::function<bool()>& done);
    uint64_t main_waits_given_up_ = 0;
    // Frames the guest has finished, counted at presentRenderbuffer:. Atomic
    // because a guest thread can present and the launcher's sampler reads it
    // from the main one; relaxed on both sides, because what is wanted is a
    // rate over half a second and not an exact instant.
    std::atomic<uint64_t> presented_{0};
    // What one displayed frame cost, and who spent it. See noteFrameCost.
    //
    // A frame rate on its own cannot tell a guest that is working from a guest
    // that is waiting: "sixteen frames in twenty-four seconds" reads the same
    // whether the game loop ran a hundred million instructions for each of
    // them or two million and spent the rest of the time blocked. Those are
    // different faults with different fixes -- the first is the engine's
    // speed, the second is something this side is doing to the main context --
    // and nothing else in the log separates them.
    double last_frame_at_ = 0.0;
    uint64_t last_frame_main_ = 0;
    uint64_t last_frame_others_ = 0;
    // Of the main context's instructions, the ones the camera's delegate ran.
    // It runs on the main thread from the pump, so it is charged to the main
    // context like the game loop and there is no telling them apart from
    // outside. See deliverCameraFrame.
    uint64_t camera_steps_ = 0;
    uint64_t last_frame_camera_ = 0;
    uint64_t frames_seen_ = 0;
    // Set by a frame slow enough for a person to see, read and cleared by the
    // next pump, which then prints the thread census. The stall threshold
    // cannot ask that question -- a guest at two thirds of a frame a second is
    // not wedged -- and the twenty-second heartbeat lands wherever it lands.
    bool report_after_frame_ = false;
    // A frame's own profile: armed at one present and reported at the next,
    // so that what is counted is a frame. See noteFrameCost.
    bool frame_profile_armed_ = false;
    double last_frame_profile_ = 0.0;
    void noteFrameCost();
    // What the occupants of recycled slots ran. A slot's Interpreter is made
    // fresh when a thread is started into it, so the sum over the slots drops
    // every time one is reused -- thirty times a second on a guest whose camera
    // queue hands each frame's block to a thread of its own. Carried here so
    // that the sum is a total: differenced, it was reading as negative, and
    // added up it has been under-reporting the guest's work all along.
    uint64_t retired_thread_steps_ = 0;
    // The selector a CADisplayLink calls its target with, and whether one of
    // those calls is on the stack right now.
    //
    // The name is libobjc's own -- sel_getName of a registered selector, which
    // the runtime owns for the life of the process -- and is held as a bare
    // pointer in an atomic. It cannot be a std::string: this is written from
    // the main context when the guest makes its link and read from
    // trampolineEntry, which runs for every host-to-guest call and so on
    // whatever thread a framework happened to call back on. Reading a
    // std::string while another thread assigns it is a crash, and the first
    // build with this guard in it was one.
    //
    // A display link on real hardware never re-enters its own callback: the
    // callback runs to completion on the main thread and the next tick is
    // delivered after. This side breaks that, because a guest that blocks
    // inside its frame has the turn lent out from under it -- which pumps the
    // run loop, which delivers the next tick, which starts a second frame
    // inside the first. Unity notices and says so, sixty times a second:
    // `PlayerLoop called recursively!`, and the guest goes no further
    // than the first moment of its title screen.
    std::atomic<const char*> display_sel_{nullptr};
    // Said once per *session*, not once per process: a `static bool` here
    // reported for the first app of a run and was silent for every one after
    // it, which is the app anybody is debugging. See claimDisplayTick.
    // The surface this guest was last given, and which renderbuffer took it
    // in each of its contexts. Both were function-local statics, which made
    // them the *process's*: the first surface of every session after the
    // first then looked like a second surface, and the fixed-function state
    // -- the matrices among them -- was forgotten at the moment the guest had
    // just finished setting it up. See the renderbufferStorage arm.
    // Which of the guest's contexts have taken a drawable, so that a *new*
    // guest surface can be told from the same one being rebuilt.
    //
    // Keyed on the context and not on the drawable, and per session rather
    // than per process, because both of the cheaper answers are wrong in a
    // way that costs a screen:
    //
    //   - A process-wide "last drawable" makes the first surface of every
    //     session after the first look like a second one.
    //   - A per-session "last drawable" still fires when one app rebuilds its
    //     own layer, which an app does whenever its view is laid out again.
    //
    // Either way the fixed-function state is forgotten while the guest that
    // set it is still running, and its matrices go with it.
    std::set<void*> contexts_with_a_drawable_;
    std::map<void*, uint32_t> renderbuffer_of_context_;
    bool display_tick_seen_ = false;
    bool display_skip_said_ = false;
    bool in_display_tick_ = false;

    // A block owed a turn, and the queue it was given to. One FIFO for every
    // queue rather than one each: a queue's own order is what libdispatch
    // promises, and a single list keeps that while also running two queues'
    // blocks in the order the guest submitted them. (The global queues hand
    // their blocks to threads of their own; see handQueueBlockToThread.)
    struct QueuedBlock {
        uint32_t queue;
        uint32_t block;
        // The unix-epoch second before which this one is not owed anything --
        // 0 for the ordinary async, a deadline for dispatch_after. A drain
        // steps over one that is not due yet rather than stopping at it: the
        // blocks behind a timer were submitted to run now, and libdispatch
        // does not hold them back for it either.
        double due = 0.0;
        // Owed a thread of its own and left here because none was to be had:
        // a block on a global queue, or a guest queue's, when every one of the
        // kMaxGuestThreads was out. It waits for one, as it would on a device,
        // and the main thread's drain steps over it. See handOutWaitingBlocks.
        bool wants_thread = false;
        // The queue holds a reference to the block, as libdispatch holds the
        // copy it made, and gives it back once the block has run: an async
        // block of the guest's. Not a source's handler, which the source
        // keeps and hands to the queue again at each firing, nor a call
        // literal of this side's (dispatchCall). See block_counts.mm.
        bool owned = false;
        // A dispatch_after on a queue other than the main queue, not yet
        // given to its queue: no drain runs it and no thread is handed it,
        // whatever its time. When its time comes it is taken off here and
        // given to the queue as dispatch_async gives a block, where the
        // queue's other blocks are by then (startTimedBlocks). The main
        // queue's are not timed: the main thread's drain runs them once due.
        bool timed = false;
        // The group this submission is owed to, 0 for none. The submission's
        // and not the block's: one block may be in a group twice, or in two.
        uint32_t group = 0;
    };
    std::deque<QueuedBlock> queued_blocks_;
    // How many of queued_blocks_ are timed, so that the many places that
    // give the due ones to their queues pay nothing while there are none;
    // and whether that is being done now, which startAsyncBlock asks.
    size_t timed_blocks_ = 0;
    bool starting_timed_ = false;
    // A dispatch_after's block, due at the unix-epoch second `due`: on the
    // FIFO for the main queue, timed for any other, or given to its queue at
    // once where its time has already come. See the definition.
    void queueAfter(uint32_t queue, uint32_t block, double due, bool owned);
    // The timed blocks whose time has come, given to their queues, earliest
    // first. Called wherever a queue's order is about to be acted on: every
    // reap, a dispatch_async, a dispatch_sync.
    void startTimedBlocks();
    // One of that queue's blocks, out on a guest thread instead of on the
    // FIFO, and the thread identity running it. At most one per queue -- which
    // is what keeps everything behind it decidable: while a queue has one out
    // queueRunnable answers no, so the queue owes neither drain anything and
    // its remaining blocks stay in submission order whichever side runs them.
    //
    // The PartyTrack SDK is why this exists. It puts `[conn start]` and
    // `[[NSRunLoop currentRunLoop] runUntilDate:+60]` on a serial queue of its
    // own from inside -application:didFinishLaunchingWithOptions:, and drained
    // from the FIFO that minute belongs to the main context: the launch took
    // sixty seconds, measured at 60.15, 60.08 and 60.08. On a device the block
    // is on a thread of its own and the launch returns in well under one.
    struct QueueOut {
        uint32_t block = 0;
        // What createThread answered, and which start of that slot it was
        // (GuestThread::run). The identity alone does not name the thread:
        // a recycled slot keeps its identity, so the next thread put in the
        // slot answers to the same one, and a block whose thread had ended
        // was taken to be still out for as long as that next thread lived.
        // A camera's serial queue was held shut that way by a worker that
        // waits on a condition for good, and the dispatch_sync behind it
        // waited out its five seconds at every launch. The run is never
        // given out twice, so the two together name one thread.
        uint32_t thread = 0;
        uint64_t run = 0;
        // As QueuedBlock's: the reference is given back when the thread is
        // done with it.
        bool owned = false;
        // And its group.
        uint32_t group = 0;
    };
    std::map<uint32_t, QueueOut> queue_out_;
    // Work of this side's own that has to run where guest code may run, and
    // not before.
    //
    // A framework callback that this side synthesises -- a file: URL's three
    // connection callbacks are the ones there are -- cannot go on the main
    // queue, because a guest inside a frame does not go back to its run loop
    // and the block never runs; and it cannot run inline, because the guest is
    // then reentered before the call that caused it has returned. A Unity guest
    // shows both: delivered on the main queue the bytes arrived nowhere, and
    // delivered inline they arrived while +newDelegateWithURL:udata: was still
    // on the stack, so Unity's own WWW record had not yet been given the
    // delegate and its callbacks read a delegate pointer of 0x18.
    //
    // The pump is where the answer is. It already has one place that has
    // decided the moment is safe -- not re-entrant, not inside a critical
    // section -- and it is where queued blocks and camera frames are handed to
    // the guest. See runHostWork.
    std::deque<void (^)()> host_work_;
    // Queues the guest has suspended, by token and by depth: dispatch_suspend
    // nests, and only the resume that brings the count back to zero starts
    // the queue again. A source is in it from its create, at one, and an
    // inactive queue until its activation. Never the main queue or a global
    // one, which libdispatch neither suspends nor resumes. See queueSuspended.
    std::map<uint32_t, uint32_t> queue_suspends_;
    // dispatch_get_main_queue() is not a call: it is the address of
    // _dispatch_main_q, so the main queue's identity is whatever address
    // bindDataSymbols gave that variable.
    uint32_t main_queue_ = 0;
    // The C++ runtime objects this side supplies, by symbol name: see
    // cxxRuntimeSymbol. Empty until the first ask, and never rebuilt.
    std::map<std::string, uint32_t> cxx_runtime_;
    bool cxx_runtime_built_ = false;
    // One per priority, made on demand. The priority is otherwise ignored:
    // nothing here runs one guest thread ahead of another.
    std::map<int32_t, uint32_t> global_queues_;
    // A real host queue for each token this side handed the guest, made only
    // when a framework asks for one. See hostQueueFor.
    std::unordered_map<uint32_t, void*> host_queues_;
    // Every token makeQueue handed out, with the label it was made under --
    // which is how a word is known to be a queue at all.
    std::unordered_map<uint32_t, std::string> queue_labels_;
    // What dispatch_get_current_queue answers, and the guard that keeps a
    // block submitted from inside a block from being run by the drain it was
    // submitted during.
    //
    // The running thread's, now that a queue's blocks can run on a thread of
    // their own: shared, it answered the main thread with whatever queue a
    // worker happened to be inside. A guest that schedules its deferred
    // initialisation with dispatch_after on dispatch_get_current_queue() from
    // -application:didFinishLaunchingWithOptions: was told a worker's queue,
    // and ran it off the main thread where its notification service is not.
    static thread_local uint32_t current_queue_;
    // The queue the calling context is running a block of: current_queue_
    // where this side ran it, and otherwise the queue a guest thread was
    // handed its block for. 0 outside any queue.
    static uint32_t currentQueue();
    bool draining_queues_ = false;
    // Main-context dispatch_syncs waiting (waitForQueueBlockOut): while there
    // is one, no main-queue block is drained, as the device's main thread is
    // blocked; and what a device's pool would run meanwhile is run from the
    // wait.
    uint32_t main_sync_waits_ = 0;
    void runPoolBlocksFromMainWait(uint32_t except);
    uint64_t queue_blocks_run_ = 0;
    // How many times the guest has asked which way up it is. Budgeted: a
    // menu that asks once per layout asks sixty times a second.
    uint32_t orientation_asked_ = 0;
    uint32_t images_traced_ = 0;
    // Lines the guest has written with NSLog or NSLogv. Bounded rather than
    // unbounded: see the bridge for those two.
    uint64_t guest_logs_ = 0;
    // Conversions the guest used that the formatter does not implement, so
    // each is reported once rather than once per frame.
    std::set<char> formats_unknown_;
    // Whether a %@ given a word that is no object has been said; see
    // formatWithWords.
    bool format_nonobject_said_ = false;
    // Runs blocks the guest queued, oldest first, at a moment when running
    // guest code is safe. Called from the pump. `from_wait` is a guest wait's
    // drain, which runs even inside a framework call; `main_too` says that the
    // main thread is at its run loop, the one place the main queue's blocks
    // are run from. See the definition.
    void runQueuedBlocks(bool from_wait = false, bool main_too = false);
    // Whether a block is the main thread's to run: the main queue's, or that
    // of a queue aimed at it.
    bool isMainQueues(const QueuedBlock& b) const {
        return b.queue == main_queue_ || targetsMainQueue(b.queue);
    }
    // One place on the host's main queue for one block the guest gave its own,
    // at `due` on the guest's clock (0: at once), and what runs for it. The
    // asks that are still to be answered are counted: while there is one, the
    // idle pump leaves the main queue to it, and so to its order. A place that
    // has been reached (main_queue_reached_, the main thread's own) is
    // answered from the run loop, or before the next block or operation of the
    // guest's that the loop calls, whichever comes first. See the definition.
    void askMainQueue(double due = 0.0);
    void mainQueueReached();
    void haveReachedAnswered();
    void answerMainQueue();
    void serveMainQueue();
    std::atomic<int> main_queue_asks_{0};
    int main_queue_reached_ = 0;
    int main_queue_reached_depth_ = 0;
    // Whether one was left because a drain was running, for that drain's end.
    std::atomic<bool> main_queue_put_off_{false};
    void drainEnded();
    // The main queue's blocks run inside a run loop turn the guest asks for on
    // the main thread, in that turn's mode; see the definition.
    void drainMainQueueInTurn(const void* mode);
    void runHostWork();
    // Everything already queued on one queue, in order. What makes a
    // dispatch_sync block the last of that queue's work rather than the first.
    void runQueue(uint32_t queue);
    // Calls one guest block: its invoke, with the literal as the argument.
    void callGuestBlock(uint32_t queue, uint32_t block, uint32_t group = 0);
    // The blocks callGuestBlock is inside now, on whichever context, and how
    // many times over each. Written and read in the section.
    std::unordered_map<uint32_t, uint32_t> blocks_running_;
    // Whether a block a dispatch_block_wait waits for is still to finish
    // where it was put: on the FIFO, out on a thread that has not ended,
    // being run, or behind a group's notify. See dispatch_block_wait.
    bool blockStillOwed(uint32_t block);
    // A queue token, remembered so dispatch_get_current_queue and the drain
    // can tell one from any other guest pointer.
    uint32_t makeQueue(const char* label);
    // Whether this queue's blocks may run at all right now, and whether one
    // of them is owed its turn yet. Two questions the drain and dispatch_sync
    // both have to ask, so they are asked in one place.
    bool queueRunnable(uint32_t queue) const;
    bool blockDue(const QueuedBlock& b, double now) const;
    // Whether the queue or any queue up its target chain is suspended, which
    // holds back every block it has not started -- async, after, a group's,
    // a sync, a source's handler. And what a resume that takes a count to
    // nothing does at once: puts out the blocks that were held.
    bool queueSuspended(uint32_t queue) const;
    void queueResumed();
    // Where a dispatch_async block goes: onto the FIFO, or onto a guest thread
    // of its own when the queue is a global one. See the definition. `owned`
    // where the queue holds a reference to the block that is to be given
    // back once it has run (QueuedBlock::owned); `group` the one it leaves
    // then (QueuedBlock::group).
    void startAsyncBlock(uint32_t queue, uint32_t block, bool owned = false, uint32_t group = 0);
    // A reference the queues held to a block that has now run, or will not:
    // given back. See QueuedBlock::owned.
    void queueLetGoOf(uint32_t block, bool owned) {
        if (owned) releaseGuestBlock(block, "a queue, its block run");
    }
    // Whether this token is one of the concurrent queues dispatch_get_global_queue
    // hands out, as opposed to the main queue or one the guest created.
    bool isGlobalQueue(uint32_t queue) const;
    // The guest's own screen capture, if it has one this side knows by name,
    // and how many times it has been told which way up it is.
    //
    // A guest can share a screenshot of its own, and the picture arrives
    // sideways. The guest is not wrong: a capture of this era renders the key
    // window, asks its controller -interfaceOrientation, and for either
    // landscape value turns the bitmap a quarter turn. That was right in 2010,
    // when a landscape app was handed a portrait 320x480 screen and drew its
    // content sideways into it. This launcher hands a landscape-only guest a
    // landscape screen, so the render is already upright and the guest's own
    // compensation is one turn too many -- code of the same shape as Unity
    // 3.x, which transposed the bounds it was told.
    //
    // Known by the name of the method a cross-promotion SDK of the time
    // captures with, -captureScreenImageUIKit, in whichever app carries it.
    // And answered by call site rather than by class or by selector, because
    // the same selector is read elsewhere in the same code for other reasons
    // -- to choose between a portrait and a landscape layout, to hand the
    // answer on -- and those need the truth. Only the capture needs the era's
    // answer.
    //
    // The extent comes from the image's own function starts, not from a
    // guessed size: the method's IMP is its start and the next entry in that
    // table is one past its end.
    uint32_t capture_lo_ = 0, capture_hi_ = 0;
    uint32_t capture_told_ = 0;
    // How many of a guest's asks of a controller's -interfaceOrientation
    // have been said in the log, with what UIKit would have answered; a
    // budget, read and written by whichever thread asks.
    uint32_t controller_told_ = 0;
    // How many of a guest's quarter turns of a view in one of its windows,
    // and of its asks of -statusBarOrientation, have been said in the log; a
    // budget each, read and written by whichever thread asks.
    uint32_t guest_turns_said_ = 0;
    uint32_t bar_asks_said_ = 0;
    // One past the last instruction of the guest function beginning here, or 0
    // when the image carries no function starts -- which turns the test above
    // off rather than letting it guess.
    uint32_t guestFunctionEnd(uint32_t start) const;
    // Spend the mark uninitialised_ carries, on the last line before a message
    // leaves for a framework's own implementation. Either the guest is sending
    // an initialiser to super right now -- in which case UIKit is about to do
    // this itself and the mark is simply dropped -- or it is sending something
    // else to an object whose host half never got one, and the designated
    // initialiser is run here, on the nearest class the host owns, before the
    // message that would have raised.
    void hostInitIfRaw(void* receiver, const void* start, const char* sel_name);
    // An initialiser the host ran that left the controller's host half as
    // +alloc made it: -[UIViewController init] goes back through the guest's
    // -initWithNibName:bundle:, and an override that returns self without
    // calling up initialises nothing. The mark the initialiser's send spent is
    // put back, so the next send runs the designated one.
    void remarkIfStillRaw(uint32_t word);
    // ...and whether it is one the guest made with dispatch_queue_create, as
    // opposed to the main queue or a global one. Both are answered from
    // queue_labels_, which makeQueue is the only writer of.
    bool isGuestQueue(uint32_t queue) const;
    // Puts one block out on a guest thread and records it against its queue.
    // False when there was no thread to be had, in which case the caller must
    // leave the block where the FIFO can still reach it.
    bool handQueueBlockToThread(uint32_t queue, uint32_t block, bool owned, uint32_t group);
    // Frees the queues whose out block has finished and puts each one's next
    // block out the same way. Called from the top of both drains, which is
    // every place the answer can be acted on.
    void reapThreadedQueues();
    // ...and puts out, oldest first, the blocks waiting on the FIFO for a
    // thread (QueuedBlock::wants_thread), for as long as there is one to be
    // had. Called at the end of every reap.
    void handOutWaitingBlocks();
    // Whether createThread could find a thread now: fewer than
    // kMaxGuestThreads of the guest's own are live.
    bool aGuestThreadToBeHad() const;
    // Whether the thread a block went out on is over: the slot of that
    // identity is no longer on that run, or it is and has finished.
    bool guestThreadDone(const QueueOut& out) const;
    // The run the slot of this identity is on, 0 where no slot has it. Read
    // in the section createThread was called in, where nothing can have
    // recycled the slot in between.
    uint64_t guestThreadRun(uint32_t identity) const;
    // The next run number: the process's, so that no two starts share one in
    // any session.
    static uint64_t nextThreadRun();
    // The threads that ended joinable and unjoined and whose slot has gone
    // to another occupant, by their pthread_t: the start of the slot each
    // was, what it exited with, and the slot's port.
    //
    // On a device a joinable thread that has ended stays until it is joined:
    // its pthread_t names it and no other thread is given that value
    // meanwhile. The slot is not held back for that here -- a guest that
    // neither joins nor detaches its threads is common, and sixty-four slots
    // waiting for joins that never come is every later pthread_create
    // refused -- so the slot goes on and the pthread_t stays behind in this
    // table: the slot's next thread is given another (pthreadForSlot), and a
    // pthread_join of this one is answered from here at once, with its own
    // exit value, however long the thread now in the slot lives. Because no
    // two threads that are both owed a join ever have one pthread_t, a
    // record under a value is the thread that value names and never a guess.
    //
    // A record goes when its thread is joined or detached, and its block is
    // then free to be a pthread_t again. A thread nobody joins or detaches
    // leaks its record, as it leaks its stack on a device; what is kept here
    // is the identity's block (kThreadIdentitySize, 2.3 KB) against the half
    // megabyte of stack a device keeps. Bounded all the same, at
    // kMaxEndedUnjoined: past it the oldest record -- the lowest run -- is
    // forgotten and its pthread_t names no thread from then on, so a join
    // of it is answered as a join of a value nobody was given (at once,
    // with 0), and the value may be handed out again.
    struct EndedRun {
        uint64_t run = 0;
        uint32_t exit_value = 0;
        uint32_t port = 0;
    };
    std::map<uint32_t, EndedRun> ended_unjoined_;
    static constexpr size_t kMaxEndedUnjoined = 1024;
    // Identity blocks that name no thread and are no slot's port: the
    // pthread_t of a thread that was joined or detached after its slot had
    // gone on. Handed out again before anything is allocated.
    std::vector<uint32_t> spare_identities_;
    // The pthread_t for a slot's next occupant, called as the slot is taken
    // and before anything of `was`, its last occupant (null for a slot never
    // used), is written over. Where `was` is owed a join its pthread_t goes
    // into ended_unjoined_ and another is answered: the slot's port if no
    // record holds it, a spare, or a new block -- zeroed, with none of the
    // keys filed under it. Otherwise the slot's last identity is answered
    // and `*kept` says so; what a kept identity is cleared of is its
    // caller's to decide. `*port` is the slot's, made here for a slot that
    // has none.
    uint32_t pthreadForSlot(const GuestThread* was, uint32_t* port, bool* kept);
    // The record under that pthread_t, taken out as it is answered; false
    // where there is none.
    bool takeEndedUnjoined(uint32_t pthread, uint32_t* exit_value);
    void releaseEndedUnjoined(std::map<uint32_t, EndedRun>::iterator it);
    // The slot a Mach thread port names, and null for the main context's
    // port or one that names nothing. Not threadForIdentity: that takes a
    // pthread_t.
    GuestThread* threadForPort(uint32_t port);
    // Blocks out on a thread for a queue that keeps no order -- a global one.
    // Not in queue_out_, because that map is the serial queues' one-at-a-time
    // rule and a concurrent queue has no such bound; here only so that a block
    // dispatched into a group still leaves it when it ends.
    std::vector<QueueOut> blocks_out_;
    // What a dispatch_sync waits for when its queue already has one out.
    void waitForQueueBlockOut(uint32_t queue);
