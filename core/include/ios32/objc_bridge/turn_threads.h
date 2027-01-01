// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: callGuest(), the guest turn, the bridge's section, the stall watch, Mach threads and the reports.
    // Enters guest code from native code. Returns false if the guest did not
    // run to completion, with `why` describing the stop. `core` is in r0-r3
    // and, past the fourth, on the stack ahead of `stack`.
    bool callGuest(uint32_t addr, const std::vector<uint32_t>& core,
                   const std::vector<uint32_t>& stack, uint64_t* result,
                   std::string* why);
    // The same for a function pointer exactly as the guest held it, whose bit
    // 0 names the instruction set. See Interpreter::callPointer.
    bool callGuestPointer(uint32_t ptr, const std::vector<uint32_t>& core,
                          const std::vector<uint32_t>& stack, uint64_t* result,
                          std::string* why);
    // Many calls into one guest function from one host loop -- a sort's
    // comparator, bsearch's -- for the price of one call's setting up and
    // putting away: see the class, after this one. callGuest is one of these
    // with one call in it.
    class GuestCalls;
    // What one call's run went through, for the loop that runs it and for the
    // epilogue after it: whether the loop gave up because the session ended
    // rather than because the guest stopped for a reason of its own, and
    // which of the abandonments it was; where the callback budget was last
    // restarted and how many traps the interpreter's own loop had answered
    // then; and how many of the interpreter's steps slice_steps_ has been
    // told of.
    struct GuestCallRun {
        uint64_t budget_from = 0, fast_seen = 0, steps_told = 0;
        bool abandoned = false, overran_going_away = false, stopped_elsewhere = false;
    };
    // GuestCalls' halves, in call_guest.mm: the prologue, one call, the
    // epilogue (once, at the end or at the first call that did not return),
    // and what its going does. Put in line where they are called, which is
    // callGuest and the GuestCalls a sort makes: callGuest was one function,
    // and a call into the guest that answers at once is two hundred
    // nanoseconds, of which four calls more and their frames were a tenth.
    // What a stop is reported as is out of line (reportGuestCallStop).
    __attribute__((always_inline)) bool beginGuestCalls(GuestCalls& c);
    __attribute__((always_inline)) bool makeGuestCall(GuestCalls& c, const std::vector<uint32_t>& core,
                                                      const std::vector<uint32_t>& stack,
                                                      uint64_t* result);
    __attribute__((always_inline)) bool endGuestCalls(GuestCalls& c, StopReason r, uint64_t* result);
    __attribute__((always_inline)) void finishGuestCalls(GuestCalls& c);
    __attribute__((always_inline)) void leaveGuestCalls(GuestCalls& c);
    __attribute__((noinline)) void reportGuestCallStop(GuestCalls& c, StopReason r);
    // The run of one call into the guest, from its entry to its stop, with
    // the bridge's section given up: the loop every call runs.
    StopReason runGuestCall(Interpreter& nested, uint32_t addr, const std::vector<uint32_t>& core,
                            bool by_pointer, int slot, GuestCallRun& run, std::string* why);
    // The end of a slice of guest steps in a call or between two: see it.
    void atGuestSliceEnd(Interpreter& nested, int slot, uint64_t* steps_told, bool park);

    // The one host thread allowed inside guest code at a time.
    //
    // What a callback runs on is single-threaded by construction: the
    // nesting depth and the per-depth callback stack slices, the live
    // Interpreter, the handle table. The guest's own threads have host
    // threads and contexts of their own and are kept apart by the bridge's
    // section and the guest mutex table; this is the lock for the callbacks
    // a framework makes into the guest, and pumpThreads runs at depth zero on
    // the assumption that it holds it.
    //
    // A framework does not know that. NSNotificationCenter delivers on the
    // thread that posted, and CFNetwork and NSOperationQueue call back on
    // queues of their own, so a guest object registered with any of them is
    // guest code entered on a host thread -- observed directly: a guest's app
    // delegate ran a notification handler on a worker while the main thread
    // was mid-callback. Two runs at once share one depth counter and one stack
    // slice, and what comes out is a handle table with a torn entry in it: a
    // pointer that is not an object, handed to a framework, retained,
    // autoreleased, and finally released when the pool drains. That is
    // a crash in objc_release inside objc_autoreleasePoolPop on something whose
    // isa is not a class, with nothing in the log, because no part of it went
    // wrong anywhere the bridge can see.
    //
    // `seconds` is how long to wait for it: negative waits as long as it
    // takes, zero does not wait at all, and a bound is what a callback on a
    // thread the bridge does not own uses -- a guest call that blocks would
    // otherwise stop a framework's queue for as long as it likes. Declining a
    // callback is a loss; taking the process down is worse. Recursive: a guest
    // call re-enters the bridge constantly, and every message it sends comes
    // back through here. Take it through GuestTurn rather than by hand.
    //
    // **It is not the mutex.** It was, until a guest thread got a host thread
    // of its own and every trap it made needed the same lock the main context
    // was holding for the length of a callback: five hosted threads blocked in
    // enterBridge for thirty-six seconds while the main context made forty
    // million bridge calls without returning from one. The two things that
    // lock was doing are not the same thing -- "one host thread executes guest
    // code" and "one host thread is inside bridge state" -- and only the
    // second has to hold while the first is merely interpreting.
    //
    // So the turn is ownership (`turn_owner_`) published under `guest_lock_`
    // and waited for on a condition variable belonging to that same mutex.
    // That is not a second lock: there is no second acquire order to invert,
    // and lendGuestTurn -- the ABBA that made a second mutex unavailable --
    // becomes a state clear and a notify, which block on nothing.
    // `patient` says the caller cannot afford the shortcut below: it is a
    // delivery the framework makes once, and declining it early is the same
    // as losing it. See turn_tenure_ and declineIsFatal.
    bool takeGuestTurn(double seconds, bool patient = false);
    void dropGuestTurn();
    // Whether the take that gave this thread the turn had to wait for another
    // holder to let go. Meaningful at depth one, just after the take; a call
    // that waited was looked up by the runtime before the wait, and what it
    // found may have moved since. See trampolineCall.
    static bool turnWasWaitedFor() { return turn_was_waited_for_; }
    // Called from a thread-specific-data destructor when a thread ends while
    // it still holds the turn. See the note above takeGuestTurn.
    void endGuestThreadHere(uint32_t value);
    // The same, for the import that is being answered: _pthread_exit, and a
    // cancellation point of a thread that was cancelled.
    BridgeResult exitGuestThread(Interpreter& interpreter, uint32_t value);
    // See the definitions.
    static uint8_t cancellationPoint(const std::string& name);
    BridgeResult dispatchCancellationPoint(Interpreter& interpreter, uint32_t import_index, bool cond_wait);
    BridgeResult endCancelledThread(Interpreter& interpreter);
    // Whether this thread has been cancelled and lets itself be.
    bool cancelledHere() const;
    // What a pthread_t names: a thread that runs, one that ended and is
    // owed its join, or none. Asked inside the section.
    enum class NamedThread { kNone, kEnded, kRunning };
    NamedThread threadNamed(uint32_t pthread);
    void noteTurnOwner();
    // See the definitions: the kernel's answer to whether a thread exists, and
    // the turn taken back from one that does not.
    static bool threadStillExists(uint64_t tid);
    bool reclaimTurnFromGoneThread(double held_for, bool guest_moving);
    // How long a living thread may hold the turn with the guest not executing
    // before the stall watch says so. Said and not acted on: the turn is only
    // ever taken back from a thread that has gone. Well past any legitimate
    // pause -- a host call that blocks lends the turn, and one that does not
    // still lets the guest run.
    static constexpr double kAbandonedTurnSeconds = 20.0;
    // The holder that line was last said about, so it is said once each.
    std::atomic<uint64_t> turn_kept_said_{0};
    void armTurnRelease();
    void releaseTurnFromDyingThread();
    // Which thread has the turn. Separate from bridge_owner_, which is the
    // last thread to enter the bridge's critical section and is not the same
    // question -- reading one for the other cost an afternoon.
    //
    // The pthread_t is for releaseTurnFromDyingThread to compare against, and
    // for nothing else. Asking pthread_kill whether it is still alive was
    // tried: on a pthread_t whose thread has gone it is undefined, and it
    // answered "still there" about a thread that was not in the process at
    // all. A diagnostic that confidently says the wrong thing is worse than
    // one that says less.
    std::atomic<uint64_t> turn_owner_tid_{0};
    std::atomic<void*> turn_owner_thread_{nullptr};

    // The same mutex, entered where the *bridge* begins rather than where a
    // callback does. Take it through BridgeSection rather than by hand.
    //
    // The turn above is held today from the moment a host thread enters guest
    // code until it leaves, which serialises two entirely different things:
    // interpreting the guest, and touching the bridge. Only the second needs
    // it. An Interpreter owns its CpuState and shares nothing but guest memory
    // -- which is what the guest's own pthreads were written to share, and
    // whose LDREX/STREX and barriers are now honoured -- so two guest contexts
    // may interpret at once. Everything they reach *through a trap* may not:
    // the handle table, the guest heap and mmap arenas, ObjC dispatch, the GL
    // and audio state, and the nesting depth and call slices callGuest keeps.
    //
    // Establishing that "through a trap" is the whole of it was a grep, not an
    // assumption: GuestMemory::regionEnd and isMapped have 75 call sites in
    // the bridge modules and none in interpreter.cpp; GuestHeap, GuestMappings and
    // allocGuest are likewise reachable only from shims. So a lock on this
    // boundary covers the eighty-odd shims behind it without reading them.
    //
    // Free when this thread is already inside the bridge -- a shim that sends
    // a message which traps again, a nested call. It is a *real* acquire for a
    // callback's own traps now that holding the turn no longer holds the
    // mutex, which is the whole of this change: the main context pays one
    // uncontended acquire per locked trap (~30 ns, and 85% of traps are on the
    // unlocked allowlist and pay nothing) instead of holding the lock from the
    // moment UIKit enters the guest until it returns.
    //
    // Unbounded, unlike takeGuestTurn: a bridge call cannot decline to happen,
    // so there is nothing to do with a timeout but wait again. What the bound
    // buys instead is a *loud* deadlock -- the wait is made in kBridgeStallWarn
    // slices and says who is holding the bridge after each one, so a cycle
    // costs a log line a second rather than a silent hang.
    bool enterBridge();
    void noteBridgeOwner();
    // See startStallWatch: the diagnostic for a main thread that has stopped
    // answering, from a thread of its own because that is the only kind that
    // still can.
    void startStallWatch();
    void stopStallWatch();
    std::thread stall_watch_;
    std::atomic<bool> stall_watch_stop_{false};
    // What the watch sleeps on between looks, so that being told to stop
    // wakes it. It used to sleep a whole second regardless, and
    // stopStallWatch joins it -- which put up to a second of a thread
    // finishing its nap into every teardown, in front of everything else
    // shutdown() does. One close measured 0.78 s of it, between the guest's
    // -applicationWillTerminate: returning and the first hosted thread
    // being asked to stop.
    std::mutex stall_watch_mu_;
    std::condition_variable stall_watch_wake_;
    // How many times the main thread has come back to its run loop. Not a
    // count anybody acts on -- only whether it is still moving.
    std::atomic<uint64_t> main_loop_turns_{0};
    // The count pumpDuringGuestWait last saw it at, and when it saw it move:
    // the session's, as the count is. They were statics, and the count starts
    // again at zero with every session, so a second launch that waited at the
    // point the first had found the count where the first had left it -- and
    // the run loop "still" not turned since two minutes before. A guest whose
    // FMOD waits for its mixer thread inside -applicationDidFinishLaunching:
    // had its second launch's window laid out right there, before the engine
    // had a window of its own: its first frame shut the guest down and
    // faulted. UINT64_MAX so that the first wait, which can come before the
    // heartbeat's first tick, starts the clock rather than reading the zero it
    // was born with as a count that never moved.
    uint64_t wait_turns_seen_ = UINT64_MAX;
    double wait_turns_since_ = 0.0;
    // The timer that bumps it, on the main run loop. See startStallWatch.
    void* heartbeat_timer_ = nullptr;
    // How long a silent main thread is allowed before it is reported, and how
    // often afterwards. Long enough that a slow load is not called a stall;
    // short enough to be in the log before the system kills the app for it.
    static constexpr double kStallWatchAfter = 5.0;
    static constexpr double kStallWatchEvery = 5.0;
    // The thread inside the critical section, in NSLog's own numbering, so a
    // wait that does not end can name who is not letting go.
    std::atomic<uint64_t> bridge_owner_{0};
    void leaveBridge();

    // The bridge given up for the length of a guest *run*, and taken back at
    // the depth it was released from. The other half of the split above: what
    // comes off the lock is guest interpretation and nothing else.
    //
    // Not lendGuestTurn -- this keeps the turn. A callback is still the only
    // thing executing guest code on a host thread the bridge does not own; it
    // simply stops being the only thing allowed to *touch the bridge* while it
    // does. Take it through GuestRun rather than by hand.
    int leaveBridgeForGuestRun();
    void enterBridgeAfterGuestRun(int held);

    // And the same boundary from the other side: the bridge given up for the
    // length of a *host* call the guest made, and taken back after it.
    //
    // The symmetry is the whole argument. What this mutex covers is bridge
    // state -- the handle table, the guest heap and mmap arenas, ObjC
    // dispatch, the call slices -- and an ffi_call into a framework touches
    // none of it: the marshalling either side of the call does, and that is
    // what stays inside. Holding it across the call was safe only while a
    // bridge call really was "a few hundred nanoseconds", and a send into
    // UIKit is not that.
    //
    // AFNetworking is why it matters rather than merely being tidy. Its
    // AFHTTPRequestSerializer registers six KVO observers on itself from a
    // guest thread; Foundation takes its own KVO lock inside
    // -addObserver:forKeyPath:options:context: and, still holding it, asks the
    // guest class +automaticallyNotifiesObserversForKey: -- AFNetworking
    // overrides it. Meanwhile the main thread was inside the nib's
    // -[UIClassSwapper initWithCoder:], out in UIKit, where a -setDelegate: on
    // a CALayer reaches NSKeyValueWillChangeWithPerThreadPendingNotifications
    // and waits for that same KVO lock. With this mutex held across the send
    // the main thread waited for the KVO lock holding the one lock the guest
    // thread needed to answer -- and the guest thread's own two-second
    // timeout could not fire either, because a condition variable re-acquires
    // its mutex on the way out. Neither thread moved again.
    //
    // With the call outside the section nobody holding this mutex is ever
    // waiting on a framework, so every wait for it ends. See HostCall, and
    // answeringOwnHostCall for the other half of the same failure.
    int leaveBridgeForHostCall();
    void enterBridgeAfterHostCall(int held);

    // Whether a callback arriving on this thread right now is the framework
    // calling back into the guest from inside a host call this same thread
    // made out of guest code -- and this thread does not hold the turn.
    //
    // That is not a new entry into the guest; it is the continuation of one.
    // The thread was executing guest instructions a moment ago (a guest thread
    // with a host thread of its own runs without the turn -- see
    // hostedThreadMain), it stepped out through a trap, and the framework has
    // stepped straight back in. Making it queue for the turn is what put
    // a guest's KVO registration behind the main thread's nib load: the
    // turn's holder was blocked on Foundation's KVO lock, which this thread
    // was holding, so the wait could only ever run out -- two seconds per
    // registration and a declined +automaticallyNotifiesObserversForKey:,
    // twelve times over.
    //
    // Nothing is given up by letting it through. This thread's guest code was
    // already running concurrently with whoever holds the turn, on an
    // Interpreter and a call slice of its own, and will be again the moment
    // the send returns; the turn never covered it in the first place.
    bool answeringOwnHostCall() const {
        return host_call_depth_ > 0 && turn_held_ == 0;
    }

    // Whether this thread is inside a host call it made out of guest code,
    // whoever holds the turn: what the framework does in here, it does
    // because the guest asked. The hooks that give a guest's UIKit objects
    // the answers of the guest's own day ask it, so that what the launcher
    // makes for itself, outside any such call, is left as UIKit makes it;
    // see madeForTheGuest.
    static bool insideAHostCallOfTheGuests() { return host_call_depth_ > 0; }

    // Entries to the bridge that found it held by somebody else, i.e. two
    // host threads that really were in each other's way. Zero is not good
    // news: it says the lock was never tested, which is the difference
    // between a probe that proves something and one that only looks as
    // though it does. See check_bridge_lock, and --excl's refusal count for
    // the same lesson learned the hard way.
    uint64_t bridgeCollisions() const {
        return bridge_collisions_.load(std::memory_order_relaxed);
    }

    // The same lesson again, one level down: guest mutex acquires that found
    // the mutex somebody else's, and of those, the ones that really waited on
    // the condition variable instead of parking on a trap or pumping. A probe
    // that reports zero contentions has proved nothing about exclusion, and one
    // that reports contentions but zero waits never entered the blocking path
    // at all -- which is the only one of the three that real guest threads will
    // take, so it is the one that has to be seen to work.
    uint64_t mutexContentions() const {
        return mutex_contended_.load(std::memory_order_relaxed);
    }
    uint64_t mutexWaits() const {
        return mutex_waits_.load(std::memory_order_relaxed);
    }

    // What a Mach port a guest handed back names, for the thread_get_state
    // refusal to be able to say what it is refusing.
    //
    // The ports a guest can be holding come from two places that do not agree:
    // _mach_thread_self answers a constant and _pthread_mach_thread_np answers
    // the running context's identity. Which of the two a collector kept
    // decides whether this side could ever answer it truthfully, and that is
    // the question the report is for. See LibcBridge's _thread_get_state.
    struct MachThreadPort {
        bool names_a_context = false;  // the port is some context's
        bool is_the_caller = false;    // ...and that context is this one
        bool running = false;          // ...and it is executing, not parked
        bool is_the_main = false;      // ...and that context is the main one
        uint32_t suspends = 0;         // stops outstanding against it
        uint32_t contexts = 0;         // how many contexts are alive at all
    };
    MachThreadPort describeMachThreadPort(uint32_t port);

    // The Mach port for the context running now: its slot's, which is what
    // _pthread_mach_thread_np answers for its pthread_t, or the main
    // context's identity. See GuestThread::port. Lock-free, as contextId is.
    //
    // _mach_thread_self used to answer a constant, so every guest thread held
    // the same port and a collector could not tell them apart -- one kept
    // port 2 for all five of its contexts and asked this side for "the"
    // thread's registers. A port that names nothing is a question with no
    // truthful answer, whatever machinery stands behind it.
    uint32_t machThreadSelf() const {
        if (const GuestThread* t = current_thread_) return t->port;
        return main_identity_;
    }
    // The port of the thread a pthread_t names -- one that is in a slot, or
    // one that ended unjoined and is still owed a join, whose port is the
    // slot's it was in -- and 0 for a value that names no thread. What
    // _pthread_mach_thread_np answers.
    uint32_t machThreadPortOf(uint32_t pthread);
    // And the other way: the pthread_t of the thread in the slot a port
    // names, the main context's for its own, and 0 for a port that names
    // nothing.
    uint32_t pthreadOfMachPort(uint32_t port);
    // Every context alive now, in that same scheme, with the caller first.
    std::vector<uint32_t> machThreadPorts();
    // Park a context at its next safe point, and let it go again: what Mach's
    // thread_suspend and thread_resume have to mean here.
    //
    // A collector's stop-the-world is two calls and they are not separable --
    // suspend, then read the registers. Answering the second without the first
    // is what wedges a guest: told a running thread's registers, its
    // collector goes on into a protocol waiting for a stop that never comes.
    // So the stop is real, and a read is refused for anything that did not
    // reach it.
    //
    // True when the context is actually still by the time this returns.
    bool machThreadSuspend(uint32_t port);
    // A context that re-enters guest code from inside a host call is running
    // again for as long as it does, so the mark that says its registers are
    // frozen comes off across it and goes back on afterwards. See GuestRun,
    // which is the scope that means exactly that.
    uint32_t pauseHostCallMark();
    void resumeHostCallMark(uint32_t was);
    void machThreadResume(uint32_t port);
    // How long a stopped context waits for a resume nobody is there to make.
    //
    // A thread_suspend has no bound on a device: the thread stays stopped
    // until thread_resume. The bound here is for what a device does not
    // have, a guest that goes on after the thread that asked for the stop
    // has died -- there an abort ends the process, here it ends one context
    // -- and it runs only while the asker is not there to lift the stop:
    // gone, ended, out of the call it asked in, or itself waiting for a
    // lock, a condition or a semaphore. A collector that is still marking
    // has all the time it takes. See stopAskerAtWork.
    //
    // Five seconds, or IOS32_LONGEST_STOP seconds, which is for the probe
    // that watches one run out (m32run --stopbound).
    static double longestStop();
    // The context asking now, as a stopped context records it: 1 for the
    // main context, 2 + its slot for one in threads_. 0 is nobody known.
    uint32_t stopAsker() const;
    // The count of stops that asker has outstanding.
    std::atomic<uint32_t>& stopsAskedBy(uint32_t who);
    // Whether the context that asked for a stop is still there to lift it:
    // it has stops outstanding, it has not ended, and it is not waiting for
    // something a stopped context could be holding. Read from the park of
    // the context it stopped, on that context's host thread, so only what
    // is atomic or a word that is written whole. IOS32_STOP_WHILE_ASKED=0
    // answers no for everybody, which is the flat bound there was.
    bool stopAskerAtWork(uint32_t who);
    static bool stopBoundIsTheAskers();
    // One stop on a context lifted, by a resume or by the bound: its asker
    // has one fewer outstanding.
    void stopLifted(uint32_t who);
    // The registers of a context that is parked, or null for a port that
    // names none, names the caller, or names one that is executing.
    //
    // Parked is the whole of what makes this answerable without a Mach
    // suspend this side cannot perform: a context sitting on a condition
    // variable, a semaphore or a sleep stopped at a trap and its registers are
    // the ones it stopped with. A running one's move under the reader.
    const CpuState* machThreadRegisters(uint32_t port);
    // Hosted guest threads of stopped sessions that are still finishing. See
    // g_threads_left_to_finish.
    static uint32_t threadsLeftToFinish();
    // What the guest's threads did with host threads of their own.
    // `hostedPeak` is the most that ever had one at the same instant: a
    // scheduler handing them out one after another reports 1. It is evidence
    // and not proof -- what proves they ran at once is the wall clock, and
    // m32run --hthreads is built around that.
    uint32_t hostedPeak() const {
        return hosted_peak_.load(std::memory_order_relaxed);
    }
    // ...and how many have one now: back where it was once a thread that
    // ended has let go of its host thread. See m32run --threads.
    uint32_t hostedLive() const {
        return hosted_live_.load(std::memory_order_relaxed);
    }
    uint64_t hostedParks() const {
        return hosted_parks_.load(std::memory_order_relaxed);
    }
    // Real-time priority as a single core gave it to a guest. See rtWait in
    // progress_threads.mm for the whole of it; these are its doors.
    //
    // Whether any of it is done this session: the guest was linked for the
    // single-core devices (guestSingleCoreEra), or IOS32_RT_HANDOFF=1 says
    // to regardless -- and IOS32_RT_HANDOFF=0 has not said never.
    bool rtHandoffOn() const;
    // ...and whether there is a real-time thread for it to be about. The one
    // test a signal makes: a relaxed load that is zero for most guests.
    bool rtActive() const {
        return rt_threads_.load(std::memory_order_relaxed) != 0 && rtHandoffOn();
    }
    // The first body of a guest's on a thread NSThread made for it waits here until the
    // main thread stops for something, for a guest of the devices with one core. On the
    // new thread, holding nothing. Not where another thread of the guest's started it: the
    // send is noted as it is made, with whose method it is. See progress_threads.mm.
    void startBehindMain(const std::string& body, const void* whose);
    void noteAStartByAThread(const void* receiver, const char* sel, const std::vector<uint64_t>& storage);
    MainRests& mainRests() { return main_rests_; }
    // pthread_setschedparam and pthread_getschedparam, by the pthread_t the
    // guest holds. Setting waits for the thread to reach its first wait if
    // that puts it above the caller; see rtWait. False for a pthread_t that
    // names no context.
    bool setThreadSched(Interpreter& interpreter, uint32_t thread, int32_t policy,
                        int32_t priority);
    bool threadSched(uint32_t thread, int32_t* policy, int32_t* priority);
    // pthread_setname_np, which names the calling thread, and
    // pthread_getname_np, which reads the name of the thread a pthread_t
    // names: "" for one never named and for a pthread_t that names no
    // context. Each thread's own, inside the section. A thread with a host
    // thread of its own gives that host thread the name too, for a crash
    // report or a debugger.
    void setThreadName(const std::string& name);
    std::string threadName(uint32_t thread);
    // The caller is about to signal this condition, and waits for the
    // real-time threads above it that last slept on it and are running: on
    // their way back to it.
    void rtSettleCond(Interpreter& interpreter, uint32_t cond);
    // The caller has just signalled this condition, and stands aside for the
    // real-time waiters above it that the signal woke.
    void rtHandOffCond(Interpreter& interpreter, uint32_t cond);
    // What the session-end summary and the stall report say of those.
    uint64_t rtHandoffs() const { return rt_handoffs_; }
    uint64_t rtWaits() const { return rt_waits_; }
    uint64_t rtExpiries() const { return rt_expiries_; }
    // m32run --rtsched's hold on a thread's first instruction. While it is
    // on, a thread createThread makes waits at the top of hostedThreadMain,
    // before it runs anything, until a context stands aside for it (rtWait
    // lets go of each thread it waits for) or releaseHeldThreadsForProbe lets
    // every one go. It is the moment a device's one core had not yet reached
    // a thread just made, which a host thread of its own otherwise passes in
    // microseconds and no probe can stand in; the questions the probe asks
    // are what happens in it. Nothing but that probe turns it on.
    void holdThreadStartsForProbe(bool on) {
        hold_thread_starts_.store(on, std::memory_order_seq_cst);
        if (!on) releaseHeldThreadsForProbe();
    }
    void releaseHeldThreadsForProbe();
    // Whether a thread is registered on a condition now, and whether it is
    // one nobody waits for any more. For the harness, which asks between its
    // own calls with nothing else running.
    bool threadWaitingOn(uint32_t identity, uint32_t cond);
    bool threadWrittenOff(uint32_t identity);
    // Faults handed to a handler of the guest's own; see deliverGuestSignal.
    uint64_t signalsDelivered() const {
        return signals_delivered_.load(std::memory_order_relaxed);
    }
    // The guest's mixer just handed back a slice with nothing in it, in the
    // middle of audio it was already producing. The shutdown counters say how
    // many of these a run had; this says what the guest was doing at the one
    // instant that matters, which is the only thing that separates "the
    // decoder was late" from "the decoder was never run". `ring` is how much
    // audio was still queued ahead of the speaker, in milliseconds: full means
    // the host asked in good time and the guest had nothing, near zero means
    // the host was late asking and the gap is its own.
    //
    // `slices` is that same queue measured in the units the hold-back decides
    // in, and `why` names the test that refused to hold this slice back --
    // said out loud rather than left to be inferred, because a report that
    // only names the symptom invites the reader to assume the cause.
    //
    // Bounded to the first few, because a guest that goes permanently silent
    // would otherwise write one of these per slice for the rest of the run.
    //
    // Called with the bridge section held -- it walks threads_ -- which every
    // caller of AudioBridge::pumpRender already does: callGuest's epilogue and
    // idlePump.
    // The vertical interrupt an app of this era was given sixty times a
    // second, made up to that rate when the guest's own frame cannot.
    //
    // A guest can decode its music on CRI's vsync tick and call it from its own
    // per-frame update. On the hardware this shipped on that was sixty a
    // second; on a phone in Low Power Mode it is forty-two, and audio decoded
    // at seventy per cent of real time is heard as music running slow with a
    // seam wherever the mixer plays its last block again. The work is not
    // extra: it is the work the app was written to do, arriving at the rate it
    // was written for.
    void topUpGuestVsync();
    void reportAudioDropout(double ring_ms, double ring_slices,
                            const char* why);
    // ...and the other way it fails: a slice that repeats the one before it.
    // See reportAudioRepeat.
    void reportAudioRepeat(double ring_ms, uint64_t run_no);
    // A guest thread a semaphore post woke: which slot, which start of it,
    // and how many waits it had come out of when the post was made. The
    // thread has answered the post once that count has moved and it is in a
    // wait again.
    //
    // For the audio pump, which asks a render callback for its slices one
    // after another and a device never did: CoreAudio asks once an I/O
    // period, and the thread the callback wakes -- FMOD's mixer, which
    // refills the ring the callback has just read from -- has that period
    // to do it in. A mixer asked twice before it has run reads both reads
    // at once and is then woken a second time for nothing, and FMOD takes
    // a ring whose read and write positions meet for an empty one and mixes
    // a whole ring over audio nobody has heard: the music jumps ahead a
    // ring's length and whatever is timed to it jumps with it. So the
    // pump notes what each callback's posts woke (watchGuestWakes) and asks
    // for the next slice once those threads are in a wait again
    // (guestWakesAnswered), or once a slice's length has gone by, as a
    // device would have. See AudioBridge::pumpChannel.
    struct GuestWake {
        size_t slot = 0;
        uint64_t run = 0;
        uint32_t wakes = 0;
    };
    // Collects into `into` what every semaphore this host thread posts from
    // here until the watch goes wakes. Null stops collecting. Called with the
    // bridge section held, as the posts are.
    static void watchGuestWakes(std::vector<GuestWake>* into);
    // Whether each of those threads has come out of the wait it was in and
    // is in a wait again -- or has ended, or its slot has gone to another
    // thread. With the section held: it reads threads_.
    bool guestWakesAnswered(const std::vector<GuestWake>& woke);
    // IOS32_RENDER_SETTLE=0: the pump asks for a render callback's slices one
    // after another again, whatever the last one woke.
    static bool renderSettleOn();
    // How long one pump may wait, all told, for the threads a slice woke to
    // answer before it asks the next: IOS32_RENDER_SETTLE_WAIT in
    // milliseconds, a slice's length by default, 0 for no wait in the pump
    // at all (the pump leaves and the next one looks, as the settle first
    // did). See settleBeforeSlice.
    static double renderSettleWaitSeconds(double slice_seconds);
    // A render channel's half of the settle: what the last slice woke, when
    // it was asked for, and the counts the stats line prints.
    struct RenderSettle {
        std::vector<GuestWake> woke;
        // Steady-clock seconds.
        double asked_at = 0.0;
        // The slice in hand has waited at least once.
        bool deferred = false;
        // No wait is made in a pump before `hold_until` (steady seconds): a
        // wait that had the pump's whole share, or a slice's length, and ran
        // out unanswered holds the waiting off for a quarter of a second,
        // twice that each time it happens again, up to four seconds, and an
        // answer ends the doubling. A thread that never answers costs one
        // wait every four seconds, not one a pump.
        double hold_until = 0.0, hold_s = 0.0;
        // How long the answers waited for have taken, as a running mean: a
        // later wait in the same pump is not begun with less of the share
        // left than that.
        double answer_s = 0.0;
        // Slices that waited at all; of them, those asked a slice's length
        // on without the answer.
        uint64_t waits = 0, lapsed = 0;
        // Waits made inside the pump, with the turn lent; of them, those
        // the answer ended and those that ran out and held waiting off; and
        // the time they took on the pumping thread.
        uint64_t pump_waits = 0, pump_answered = 0, pump_holds = 0;
        double pump_wait_s = 0.0, pump_wait_worst_s = 0.0;
    };
    enum class SettleStep {
        Ask,    // ask the slice
        Leave,  // a thread the last slice woke is still running: leave the pump
        Stop,   // the session is ending
    };
    // Whether the pump may ask a render callback for its next slice, waiting
    // for the answer first where it can.
    //
    // The settle as it first stood did not wait: it left the pump, and the
    // next one looked again. On the phone under the interpreter that is one
    // pump a frame -- the main context held thirteen guest mutexes for the
    // whole of play, so every offer made mid-frame was refused inside a
    // mutex and the only pump left was the one at the end of the outermost
    // call -- and one slice a pump: 23 ms of audio a 33 ms frame, the music at
    // 71 % of its speed and 1,627 underruns in it. The mixer was not slow; it
    // could not run while the pump held the section, and the pump never let
    // it.
    //
    // So where the threads have not answered, a slice's length has not gone
    // by and the ring still wants audio (the caller asks only then), this
    // lends the turn and the section and waits for them -- woken by the same
    // events rtWait is, 1 ms at most between looks -- until the slice's
    // length is up or the pump's share (renderSettleWaitSeconds, from
    // `*pump_until`, which is set at the first wait of a pump and is 0
    // before it) is spent. Answered, the slice is asked in the same pump.
    // Still running, it is not: a thread a slice woke is never still running
    // when the next is asked, unless a slice's length has gone by.
    //
    // Not waited: for a thread on no host thread of its own, while a stop is
    // asked of the main
    // context, or while a wait that ran out holds waiting off (`hold_until`).
    // `unit` and `slice_no` name the slice on the IOS32_RENDERWATCH line.
    // Called with the section held, by the thread that runs the pump.
    SettleStep settleBeforeSlice(RenderSettle& s, double slice_seconds, double* pump_until,
                                 const void* unit, uint64_t slice_no);
    // For m32run --renderwakes: note what a post of `sem` would wake without
    // posting it, which is a woken thread that never answers.
    void noteGuestWakesForProbe(uint32_t sem);
    // What every guest thread is doing, for both of those.
    std::string guestThreadReport();
    // Whether a guest thread has finished, by the pthread_t the guest was
    // given. For a harness that has to wait for one without pumping or joining
    // through the guest. Null identity, or one that names no thread, answers
    // true: there is nothing to wait for.
    bool threadFinished(uint32_t identity);
    // What it exited with. Same lookup, then the threads that ended unjoined
    // and whose slot has gone on, and 0 for a thread that is gone.
    uint32_t threadExitValue(uint32_t identity);
    // How many threads that ended joinable and unjoined are remembered
    // (ended_unjoined_), and whether this pthread_t is one of them. For the
    // harness.
    size_t endedRunsKept();
    bool endedRunKept(uint32_t pthread);
    // The thread a serial queue's block is out on, by the identity
    // createThread gave it, and 0 while the queue has none out. For the
    // harness, which asks what that block was told.
    uint32_t queueThread(uint32_t queue);
    // The same by the block, for one that is out for any queue -- a global
    // queue's are not a queue's one -- and 0 once the reap has seen it end.
    // The identity is the slot's: a harness that means the block's thread
    // asks whether it finished before anything else can be put in the slot.
    uint32_t blockThread(uint32_t block);
    // How many more of the guest's own threads createThread would make, and
    // how many blocks are waiting on the FIFO for this queue. For the harness,
    // which fills every thread before it asks where the next block goes.
    size_t freeGuestThreads();
    size_t blocksWaitingOn(uint32_t queue);

    // Whether this import is answered without the critical section at all.
    // For the harness: --parallel splits its trap count by this, because "the
    // density moved" is the claim the whole change is making and a number the
    // bridge does not publish is a number a test cannot check.
    bool unlockedImport(uint32_t import_index) const {
        return import_index < unlocked_.size() &&
               unlocked_[import_index] != Unlocked::No;
    }
    // And the case of LibcBridge::call's switch it enters at, which is
    // LibcBridge::entrySection of its name once it has been classified. For
    // the harness too: a trap handed out after the load answers 0 here until
    // its first call.
    uint16_t libcEntryOfImport(uint32_t import_index) const { return libcEntry(import_index); }

    // Gives the turn away while this context is parked, and takes it back at
    // the same depth. Answers whether anyone wanted it.
    //
    // The turn above says one thread at a time may *execute* guest code; a
    // context waiting on a condition it cannot signal itself is executing
    // nothing, and holding the turn across such a wait deadlocks whatever it
    // is waiting for. A guest whose main thread waits on a condition that an
    // NSThread it started for a network request signals is the case: that
    // thread's first callback spent two seconds failing to get the turn and
    // was declined -- so the condition was never signalled and the guest never
    // reached its first frame. Called only from the waits the guest itself
    // declares (condition, semaphore, join), which are the points its own
    // protocol says are safe to be re-entered at; an arbitrary import trap is
    // not one.
    //
    // `waits` is false for the offer a run makes at the end of a slice, which is
    // no wait: the main context goes straight on. See startBehindMain.
    bool handOverGuestTurn(bool waits = true);
    // The thread calling, if it is a guest thread with a host thread of its
    // own, parks for `seconds` at its next yield and hears nothing but the
    // teardown while it does. For a wait no guest can end: a Mach receive on
    // a port nobody sends to. See _mach_msg in libc_bridge.
    void idleGuestThread(double seconds);

    // One turn of the pump, from inside a guest wait, at most once a
    // millisecond.
    //
    // The turn is not the only thing a waiting guest can be short of. A
    // guest's device counters can say the turn is barely contended -- four
    // hand-overs in a session against two thousand spins -- while the main
    // context spends three quarters of every callback inside
    // boost::detail::spinlock::lock. So what the holder of that lock is short
    // of is something the main context *delivers* rather than something it
    // holds: a queued block, a UI send remade on the main thread, a camera
    // frame. None of those move while the main context spins, because a spin is
    // not a run loop.
    //
    // Called from the sleep and yield shims, which is where a guest says out
    // loud that it is waiting for somebody else. Rate-limited because that is
    // the innermost instruction of a loop that runs millions of times a frame:
    // a millisecond is far under what a person can see and far over what a
    // pump costs. Does nothing on a guest thread -- the pump is the main
    // context's -- and nothing while already pumping.
    void pumpDuringGuestWait();
    // How many times a guest said it was waiting -- sleep, usleep, nanosleep,
    // sched_yield -- and how many of those turned the pump. The first is the
    // size of whatever spin the guest is in, and it is the number that says
    // whether a fix for one moved it: a guest's main context can spin inside
    // boost::detail::spinlock for three quarters of every callback, and the
    // shim is the innermost instruction of that loop.
    uint64_t guest_waits_ = 0;
    uint64_t guest_waits_pumped_ = 0;
    void noteGuestWait(bool pumped) {
        ++guest_waits_;
        guest_waits_pumped_ += pumped ? 1 : 0;
    }

    // The same drop and retake, for a context that is spinning on a wait
    // nothing it can run will ever satisfy: given up whether or not anyone is
    // asking, and for long enough that the host schedules somebody else.
    //
    // handOverGuestTurn offers the mutex, and a thread that has not reached
    // the trampoline yet has not asked for it -- so on that thread's way to
    // being scheduled at all, the offer is to nobody and the fast path
    // declines. Measured on a busy machine: a guest's launch callback that
    // waits here for the NSThread its AR SDK started ran the spin 55.8 million
    // bridge calls over 15 s at a full core before that thread ran its first
    // instruction, with the turn never once handed over. What the signaller
    // was short of was the CPU, and the only way to give it that is to stop
    // asking for it.
    void yieldGuestTurn(double seconds);

    // The drop and retake both of the above are made of.
    void dropGuestTurnFor(double least);

    // The yield point a callback that never calls out would otherwise not
    // have. Offered every kGuestSlice guest steps by callGuest, and taken up
    // only once kGuestTurnOfferInterval of wall clock has gone by.
    //
    // Both halves of the turn, because a callback that has had the guest too
    // long is starving two different things and only one of them is a host
    // thread. A framework's thread holding it -- the NSThread a guest loads its
    // textures on -- is starving the main thread, and what that wants is the
    // mutex. The main thread holding it is starving the guest work that only
    // a pump runs -- queued blocks, sources, a camera frame -- and nothing else
    // pumps while the main context is inside a callback.
    //
    // Unlike handOverGuestTurn this is not a point the guest declared, so it
    // has to decline wherever the guest's own state says another context must
    // not run: inside a pump or the audio render on this thread's own stack,
    // or with a guest mutex held. A pump on another thread does not count:
    // that thread lent its turn from inside it and is waiting for this one to
    // give it back.
    // True when the turn actually changed hands. The caller has to know:
    // `current_` names the interpreter a re-entrant call continues on and is
    // shared bridge state, so putting it back is right after somebody else
    // has run and is a write over another host thread's answer when nobody
    // has. See the trap-loop offer in callGuest.
    // `pump` also advances the guest's own hosted threads, which is the
    // expensive half and the reason the offer exists at a slice boundary. The
    // trap-loop offer asks for the turn alone: what waits on it there is a
    // framework thread with a delivery, and pumping from a path that runs
    // hundreds of thousands of times a second is new work at that frequency
    // rather than a hand-over. See the share numbers in callGuest.
    bool offerGuestTurn(bool pump = true);

    // Whether somebody wants the turn, or was refused it without a wait, and
    // no offer has been made for kGuestTurnOfferInterval. Asked at every trap
    // of a call, so it is two loads where nobody does; the interval is the one
    // for nobody waiting, so that a guest whose traps are short keeps the
    // cadence it has by their count.
    bool turnOfferIsOverdue() const {
        return (guest_turn_wanted_.load(std::memory_order_relaxed) != 0 ||
                turn_asked_.load(std::memory_order_relaxed)) &&
               lastTurnOfferIsOld();
    }
    bool lastTurnOfferIsOld() const;

    // A free callback stack slice, held for the length of one native -> guest
    // call, and its return. See the definition for why the nesting depth will
    // not do.
    int claimCallSlot();
    void releaseCallSlot(int slot);
    // The choice claimCallSlot makes, without the claiming: which slice a call
    // takes, given the slices held, whether it is the main thread's, and the
    // deepest slice the calling thread already holds (-1 for none). Static so
    // that the order can be asked about with no session; see m32run
    // --callslices.
    static int pickCallSlot(uint64_t held, bool main, int deepest);
    // How many free slices a worker's outer call keeps under it for the calls
    // it nests. See pickCallSlot.
    static constexpr int kWorkerNestRoom = 10;
    int nested_above_said_ = 0;
    // The lowest slices, which only the main thread takes. Every thread's
    // native -> guest call draws on the one pool, and a guest that hands an
    // operation queue more blocks than the pool has slices -- each of them
    // parked on a wait of its own, so each holding its slice -- left none for
    // the main thread: its display link, its lifecycle callbacks and the
    // main-queue blocks those very operations were waiting on were all
    // refused, for good. On a device every thread has a stack of its own and
    // the main thread's is never somebody else's to use up.
    //
    // Eight, which is how deep the main thread has been seen to nest with
    // room to spare -- a lifecycle callback, a layout pass inside it, a
    // drawRect: inside that, a delegate asked from within, a run loop the
    // guest spins by hand and the callbacks that runs are five or six -- and
    // leaves the other threads fifty-five outer calls at once, which is more
    // than the host has cores to run them on by an order of magnitude.
    static constexpr int kMainReserve = 8;
    // A slice for a call that found none: a thread other than the main one,
    // making an outer call, waits for another call to give its slice back,
    // with the turn and the section lent while it waits -- the calls holding
    // the slices are parked with the turn lent and need it to finish. -1 when
    // the wait is not this call's to make (the main thread, which has its
    // reserve; a nested call, which would wait under its own outer one) or
    // ran kCallSlotWait out. On a device the sixty-fifth block of a queue
    // runs late; it does not fail to run.
    int waitForCallSlot(uint32_t addr);
    static constexpr double kCallSlotWait = 60.0;
    std::mutex slot_mutex_;
    std::condition_variable slot_freed_;
    std::atomic<uint64_t> slots_released_{0};
    std::atomic<int> slot_waiters_{0};
    std::atomic<uint64_t> slot_waits_{0};
    int slot_waits_said_ = 0;
    // For m32run --callslices: how many calls have waited for a slice.
    uint64_t callSlotWaitsForProbe() const {
        return slot_waits_.load(std::memory_order_relaxed);
    }

    // The turn given up for the length of one native call, and taken back at
    // the depth lendGuestTurn answered with.
    //
    // For a send the guest makes that will not return until another thread has
    // run guest code for it: -performSelector:onThread:...waitUntilDone:YES
    // and its relatives. That wait is inside Foundation, on a condition no
    // import trap of ours is ever reached from, so handOverGuestTurn has
    // nowhere to be called from -- the callback on the far thread reaches the
    // trampoline, finds the turn held by a context blocked in
    // -[_NSThreadPerformInfo wait], and is declined. A guest can hang
    // there on its first unlock, which is why observeAppLifecycle sent the
    // guest only two of the four callbacks.
    //
    // Both halves, because the caller is a shim: it is inside the bridge as
    // well as inside guest code, and a shim about to block in native code must
    // hold neither. They were one number while they were one mutex.
    struct LentTurn {
        int turn = 0;    // turn recursion given up
        int bridge = 0;  // guest_lock_ depth given up
        // What the turn was held for and since when, as noteTurnHolder left
        // them: taken off the record for as long as the turn is lent, and put
        // back when it is regained.
        const char* holder = nullptr;
        double since = 0.0;
        bool any() const { return turn || bridge; }
    };
    LentTurn lendGuestTurn();
    void regainGuestTurn(LentTurn held);

    // For m32run --pumplend. `body` run on this thread as the audio pump runs
    // the guest's callbacks -- false, and not run, when a pump is already
    // running; how many offers have been refused as mid-pump; and whether an
    // offer asks about a pump on its own thread only (IOS32_PUMP_HERE=0 is
    // the arm that asks the process's latch, as it used to).
    bool runInAudioPumpForProbe(const std::function<void()>& body);
    uint64_t offersRefusedMidPumpForProbe();
    static bool pumpHereOnly();

    // For m32run --aliasblocks. Whether
    // -performSelector:onThread:withObject:waitUntilDone:modes: onto the main
    // thread, waiting, is a send that blocks outside the guest when it is
    // made from the calling thread: under its own selector, or under the
    // alias its implementation is given when a guest displaces it. 1 or 0,
    // and -1 where no alias could be made.
    int performBlocksForProbe(bool under_alias);

    // For m32run --lockblocks. Whether -lock sent to an instance of the
    // named class is a send that blocks outside the guest: 1 or 0, and -1
    // where the process has no such class.
    int lockBlocksForProbe(const char* class_name);
    // The same of `selector` sent to an instance of the named class, with
    // `first` and `second` for its first two arguments.
    int sendBlocksForProbe(const char* class_name, const char* selector, uint64_t first,
                           uint64_t second);

    // UIKit work of this side's own, run where UIKit will take it.
    //
    // A send the guest makes is covered by mainThreadOnlyReceiver below. What
    // this also has to cover is the work *this* side does around a send --
    // adopting a window onto the host's scene, taking one off the screen --
    // because that runs before the guarded call, on whatever thread the
    // guest's callback arrived on, and a raise there is outside every @try the
    // bridge has: it unwinds through the interpreter's frames to
    // trampolineEntry, which can only read it as the end of the session.
    //
    // `work` made on the main thread, with the guest given back for the length
    // of it, and answered with whether the main thread is where it ran.
    //
    // What every UI send from a worker thread goes through. The turn has to be
    // lent across the hop or the main thread cannot run the block at all: it
    // is inside guest code as often as not, and dispatch_sync onto a thread
    // waiting for something this one holds is a deadlock rather than a hop.
    //
    // Not dispatch_sync, though, and that is the whole of why this is a
    // function instead of four copies of one. Lending the turn covers the
    // *turn*; it does not cover a main thread parked on something else only
    // this thread can give it -- a guest mutex this context holds, a guest
    // condition it has yet to signal. Those waits do not drain the main queue,
    // so a dispatch_sync into one never returns -- and widening the rule (see
    // mainThreadOnlyReceiver) to every geometry setter makes that shape far
    // easier to reach than it was. So the work is posted, waited for in
    // kMainHopSlice steps that say
    // out loud that they are waiting, and after kMainHopGiveUp taken back and
    // done where it stands -- which is exactly what used to happen every time,
    // and so is a loss of nothing except the guarantee. Exactly one of the two
    // ever runs it; see the claim flag in the definition.
    bool runOnMainThread(void (^work)(void));
    // `work` run at the main thread's run loop, in its common modes and in the
    // order given; see the definition for why not on the main queue.
    static void giveToMainLoop(void (^work)(void));
    // The hops runOnMainThread has posted and the main thread has not yet
    // taken, for the main context to run while it waits on the guest; see
    // runPendingMainHops. Opaque here because this header is also C++'s.
    struct PendingHop { void* hop; void* work; };
    std::mutex main_hops_mutex_;
    std::vector<PendingHop> main_hops_;
    void runPendingMainHops();
    // Whether there is one to run, for a wait that has something to put in
    // order before it runs any.
    bool mainHopsPending();
    bool waitOnMainServingHops(void* receiver, const char* sel,
                               const std::vector<uint64_t>& storage);
    // The main context's +[NSThread sleepForTimeInterval:] (`interval`) or
    // +sleepUntilDate: (`date`), slept in passes with those hops run between
    // them. False when the send is not that and is still to be made.
    bool sleepOnMainServingHops(void* receiver, const char* sel,
                                const double* interval, void* date);
    // A libc sleep of a millisecond or more on the main context, waited out:
    // a millisecond at a time with the turn and the bridge lent, the pump
    // turned between passes at the rate a spinning guest turned it, and over
    // as soon as there is a worker's UI send to make. See the definition, in turn.mm; IOS32_MAIN_SLEEPS=0 is the sleep
    // that returned at once.
    void waitOutMainSleep(Interpreter& interpreter, double seconds);
    static bool mainSleeps();
    // What ends that wait before its time: counted up by whoever lists a hop
    // or queues a block, and notified only while the main context is in it.
    std::mutex main_sleep_mutex_;
    std::condition_variable main_sleep_cv_;
    std::atomic<uint64_t> main_sleep_wakes_{0};
    std::atomic<bool> main_sleeping_{false};
    void wakeMainSleep() {
        main_sleep_wakes_.fetch_add(1, std::memory_order_seq_cst);
        if (!main_sleeping_.load(std::memory_order_seq_cst)) return;
        std::lock_guard<std::mutex> held(main_sleep_mutex_);
        main_sleep_cv_.notify_all();
    }
    // Sleeps waited out, and how many of them something to run cut short.
    uint64_t main_sleeps_waited_ = 0;
    uint64_t main_sleeps_cut_short_ = 0;
    // Whether a controller is the launcher's own; see the definition.
    bool isLauncherController(void* receiver) const;
    // How long a hop waits before saying so, and how long before it gives up
    // and does the work on the thread the guest sent it from.
    //
    // Ten seconds is well past any main thread that is merely busy: the stall
    // watch calls five seconds a stall, and a main thread inside a guest
    // callback that long is already being reported. It is short enough that a
    // real cycle is survived rather than hung on.
    static constexpr double kMainHopSlice = 2.0;
    static constexpr double kMainHopGiveUp = 10.0;
    // And how long it waits once the session is on its way out, which is a
    // different question with a known answer: the main thread is inside the
    // teardown and is not going to come back to its run loop at all, so the
    // only thing the wait can discover is that the block it posted has
    // already been taken. A slice is enough to find that out.
    //
    // A guest whose -applicationDidEnterBackground: dispatches a block to a
    // global queue that asks its own view controller for -view is what made
    // it worth distinguishing: the hop for it is posted to a main thread that
    // is at that moment inside tellGuestItIsGoingAway and then inside the
    // join that is waiting for this very thread. Every close of such a guest
    // spent the full ten seconds of kMainHopGiveUp with the launcher's list
    // not yet back.
    static constexpr double kMainHopLastSlice = 0.05;

    // Whether the session has begun going away: set the moment the guest is
    // told, and read by the hop above. Atomic because the thread that reads
    // it is a guest worker and the thread that sets it is the main one.
    std::atomic<bool> going_away_{false};
    // When the lifecycle callback now in flight stops being the guest's
    // business, as an absolute CFAbsoluteTime; zero when none is.
    //
    // Telling the guest it is going away runs the guest's own code on the
    // main thread, before shut_down_ is set -- so the abandonment that
    // stops a frame timer from holding the teardown for ever does not cover
    // these three. A guest whose -applicationWillTerminate: shuts Mono down
    // needed it to: the launcher never came back -- four minutes of bridge
    // calls without returning, at _pthread_cond_timedwait, and still going.
    // That turned out to be a hundred-millisecond wait with a deadline
    // sixty-eight years away, made by a div shim that answered through the
    // wrong registers; with that fixed the callback returns on its own. The
    // budget stays as the backstop it was always meant to be.
    //
    // Two seconds, which is a save and not a shutdown sequence. iOS gives an
    // app about five before killing it; what is being protected here is the
    // launcher's own answer, and an app that has not finished saving in two
    // seconds was not going to.
    static constexpr double kGoingAwayBudget = 2.0;
    std::atomic<double> going_away_until_{0.0};
    // What a goodbye that ran out of time was doing when it did: the trap it
    // stood on with its arguments, its call chain, and every live guest
    // thread with what it waits on. The FAILED line alone says that the
    // budget was spent and not on what, and "on what" is the whole question
    // when the answer is a wait inside the guest's own shutdown.
    void reportGoingAwayOverrun(Interpreter& nested) const;
    // Whether the goodbye being told now has spent its budget. A wait outside
    // the guest is where the budget is not otherwise looked at; see
    // waitGuestCondition.
    bool goodbyeOverran() const;
    // A goodbye's budget begun now, of `seconds`, as tellGuestItIsGoingAway
    // begins one around each callback -- or ended, with 0 -- and what one
    // cut short forgotten. For m32run --suspend, whose main context waits
    // inside one; nothing in the app calls it.
    void beginGoodbyeBudgetForProbe(double seconds);
    // Whether a goodbye callback was abandoned for running out of its budget,
    // which ends the telling: see tellGuestItIsGoingAway.
    std::atomic<bool> goodbye_cut_short_{false};

    // Counted and, for the first few, named: a callback that arrived on a host
    // thread other than the one already inside the guest. The count is what
    // says whether an app does this at all, and the names are what say which
    // registration to look at when it does.
    // Puts the guest's own handler for `signum` in front of the guest, so that
    // a fault or an instruction the processor refuses that it meant to catch
    // is one it catches. True when it did; false for a signum of nought, for a
    // signal with no handler, and inside a handler.
    //
    // A handler leaves by siglongjmp -- a collector reading until it faults
    // takes its boundary off the jump, and a library that asks the processor
    // what it has comes back from the instruction that was not there -- or by
    // returning to the sigreturn trap, having written where to resume into
    // its context: a runtime turning a null dereference into an exception, or
    // one stepping over an instruction (returnFromGuestSignal). A handler that
    // returns without moving the pc would fault again; that is refused, and a
    // fault inside a handler is delivered to nobody: a deliberate one-shot
    // rather than an oversight; see in_signal_handler_.
    //
    // A reporter is the third kind and it does not leave by either.
    // SmartBeat writes its report, puts SIG_DFL back and re-raises, so the
    // fault after it finds nothing installed -- which is what the guest asked
    // for and is why the app still ends there. Whether that is the end of the
    // *app* depends on whether the fault was one it should have had at all.
    bool deliverGuestSignal(Interpreter& interpreter, int signum);
    void writeSignalContext(uint32_t ucontext, const CpuState& cpu, uint32_t pc, bool thumb,
                            uint32_t status, uint32_t at);
    // One the guest sends itself, at the trap of the call that sends it. The
    // call goes on and is answered nought; or the handler was entered, and the
    // pc is set; or the app ends, for the reason in `why`.
    enum class Raised { GoesOn, Entered, Ends };
    Raised raiseAtTheGuest(Interpreter& interpreter, int signum, std::string* why);
    Raised enterRaisedSignal(Interpreter& interpreter, int signum, std::string* why);
    Raised raisedSignalReturned(Interpreter& interpreter, std::string* why);
    // The handlers entered so on this thread: how many, those past `left`
    // forgotten, and those left by a longjmp to a frame at `sp`.
    static size_t raisedSignals();
    static void dropRaisedSignals(size_t left);
    static void leaveRaisedSignals(uint32_t sp);
    // What a notify(3) token of the guest's is to do when its name is posted:
    // run `block` on `queue`, or raise `signum`. `told` counts the posts.
    struct NotifyWatch {
        uint32_t queue = 0, block = 0;
        int signum = 0;
        std::shared_ptr<std::atomic<uint32_t>> told;
        // The runs given to the queue and not over yet.
        std::vector<uint32_t> out;
    };
    void watchNotification(int token, NotifyWatch watch);
    void endNotification(int token);
    void pumpNotifications();
    std::unordered_map<int, NotifyWatch> notify_watches_;
    // Cancelled ones, whose block is let go once its last run is over.
    std::vector<NotifyWatch> ended_watches_;
    // The signal an iPhone 5 raises at the stop `stop` of `interpreter` --
    // SIGSEGV at a fault, SIGILL or SIGTRAP at an instruction the processor
    // refuses -- or nought where the stop is one of this side's own. What
    // deliverGuestSignal is handed by the two loops that run guest code.
    int guestSignalOf(Interpreter& interpreter, StopReason stop);
    // A fault in a page the guest closed, raised on the EXC_BAD_ACCESS port
    // the guest set for the context that took it, and waited out here until
    // the guest's handler replies. True when the handler said to go on: the
    // interpreter's registers are then the ones the handler left the thread,
    // and `fault` says where and in which instruction set. False for every
    // other fault -- no port, a page the guest did not close, a handler that
    // refused or never answered -- with nothing changed, and the fault is
    // then what it was before any of this: a signal for the guest's handler
    // if it has one, and the end of the run if it has not.
    //
    // This is the kernel's part of a lazy bind; see MachExceptions for the
    // exchange. What is particular to this side is the wait. The context that
    // faulted is stopped on its own host thread with nothing of the bridge's
    // held, so that the handler -- a guest thread on a host thread of its own
    // -- can make the traps it answers with.
    bool raiseGuardFault(Interpreter& interpreter, GuardFault* fault);
    // The interpreter's hook, which asks the live session's bridge.
    static bool guardFaultHook(Interpreter& interpreter, GuardFault* fault);
    uint64_t guardFaultsAnswered() const {
        return guard_faults_answered_.load(std::memory_order_relaxed);
    }
    std::atomic<uint64_t> guard_faults_answered_{0};
