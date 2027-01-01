// Part of core/include/ios32/objc_bridge.h: class ObjCBridge: the selector cache, GuestThread, and GuestMutex and its tables.
    const CachedSel& cachedSelector(uint32_t guest_sel);
    std::unordered_map<uint32_t, CachedSel> sel_cache_;

    // Live fast enumerations, keyed by the guest state block being used.
    std::map<uint32_t, FastEnumState> fast_enum_;
    // One guest word every enumeration's mutationsPtr aims at. Foundation's
    // own counter is a host pointer the guest cannot dereference, and a
    // constant is the honest substitute: it never reports a false mutation.
    uint32_t enum_mutations_ = 0;

    // Darwin's PTHREAD_CANCEL_ENABLE and _DISABLE, _DEFERRED and _ASYNCHRONOUS.
    static constexpr int32_t kCancelEnabled = 1, kCancelDisabled = 0;
    static constexpr int32_t kCancelDeferred = 2, kCancelAsynchronous = 0;
    struct GuestThread {
        std::unique_ptr<Interpreter> interpreter;
        uint32_t stack_base = 0;
        // What pthread_self answers for this thread. A real address rather
        // than a number, because a pthread_t is opaque only by convention: a
        // runtime that keeps its own per-thread record reaches through it, and
        // whatever it writes has to land somewhere that belongs to nobody.
        //
        // It is the pthread_t of the thread in the slot, and names that
        // thread: the value pthread_create, pthread_self, pthread_equal,
        // pthread_join, pthread_detach, the scheduling calls, the thread's
        // keys and a mutex's owner go by. A recycled slot keeps it where
        // nobody is owed the last thread's exit value, and is given another
        // where somebody is -- a joinable thread that ended unjoined keeps
        // its pthread_t until it is joined, as on a device. See
        // pthreadForSlot and ended_unjoined_.
        uint32_t identity = 0;
        // The slot's Mach thread port: what pthread_mach_thread_np and
        // mach_thread_self answer for whichever thread is in the slot, and
        // what thread_suspend, thread_resume, thread_get_state, thread_info,
        // task_threads and a thread's exception port go by. The first
        // identity the slot was given, and the slot's for the session: a
        // port somebody may still hold -- a collector records one per thread
        // and forgets it only when the thread's key destructor says so --
        // so it goes on naming a context with a real stack whoever is in
        // the slot. A port name can be reused; the pthread_t of an unjoined
        // thread cannot, which is why the two are two numbers. They are the
        // same number for as long as no thread of the slot has ended
        // joinable and unjoined.
        uint32_t port = 0;
        // Which start of a slot this is: a number of the process's, taken
        // when a thread is put in the slot (createThread) or a host thread
        // adopts it (adoptGuestContext), and never given out twice. The
        // identity cannot say this: a recycled slot keeps it where its last
        // thread is owed no join, so the thread a queue's block
        // went out on and the one a pthread_create put in its slot a
        // millisecond later answer to the same identity. Whoever has to
        // know that the thread it started is over keeps this beside the
        // identity; see QueueOut and guestThreadDone. The guest never sees
        // it.
        uint64_t run = 0;
        // Whether somebody is owed this thread's exit value: made by
        // pthread_create without a detached attribute, and neither detached
        // nor joined since. Never a queue's block, an adopted context or a
        // thread the harness made. One that has ended like this keeps its
        // pthread_t when its slot goes to another; see pthreadForSlot.
        bool joinable = false;
        // Asked to end by pthread_cancel, from any thread; and whether it
        // lets itself be and how, which are its own to set. See
        // dispatchCancellationPoint.
        LockCount cancel_asked;
        int32_t cancel_state = kCancelEnabled;
        int32_t cancel_type = kCancelDeferred;
        // The pthread_join this thread is parked in: whose, and which start
        // of that slot it began to wait for. A parked trap is run again from
        // the top, and a slot found on another run by then is the joined
        // thread over, whatever the thread there now is doing.
        uint32_t joining = 0;
        uint64_t joining_run = 0;
        uint32_t start = 0, arg = 0;
        // The dispatch queue whose block this thread runs, when it is one a
        // serial or global queue handed out (handQueueBlockToThread). The
        // block is running on that queue as far as the guest can ask:
        // Parse asserts dispatch_get_specific(queue) == queue inside it.
        uint32_t queue = 0;
        bool started = false;
        bool done = false;
        // What a joiner is handed. POSIX makes returning from the start
        // routine and calling pthread_exit the same thing, so this is r0 at
        // the moment the thread stopped either way.
        uint32_t exit_value = 0;
        // The condition variable this thread is parked on, and the signal count
        // it saw when it parked.
        uint32_t wait_cond = 0;
        uint64_t wait_gen = 0;
        // The condition variable it last registered a wait on, kept once
        // that wait is over; 0 for a thread that has never waited on one.
        uint32_t last_cond = 0;
        // Whether the signal has come and the thread is parked only for want
        // of its mutex back, and how many signals the process had seen when
        // it last parked. See parkHostedThread.
        bool wait_reacquiring = false;
        uint64_t wait_signals = 0;
        // The process's signal count when this thread's latest trap arrived,
        // read before the bridge is entered: a condition wait is registered
        // only once the bridge is had, and a signal in between must not be
        // slept through. See the guest-thread arm of the condition wait.
        uint64_t trap_signals = 0;
        // The scheduling the guest gave this thread, with
        // pthread_setschedparam or the attribute it was made with: Darwin's
        // numbers, SCHED_OTHER (1) at 31 for a thread nobody asked anything
        // of. Answered back by pthread_getschedparam, and what rtWait orders
        // the contexts by. Written and read inside the bridge's section.
        int32_t sched_policy = 1;
        int32_t sched_priority = 31;
        // Whether this thread is inside a wait -- parked on a trap that
        // asked for a yield -- and how many waits it has come out of. Kept by
        // the thread at the end of each trap, inside the section (see
        // rtNoteTrap), and read there by a context that is waiting for it to
        // stop; see rtWait. LockCount for the reason locks_held is one.
        LockCount rt_waiting;
        LockCount rt_wakes;
        // Waits for this thread that ran out their cap with it still
        // running, since it was last seen stopped, and whether that has
        // happened often enough that nobody waits for it now. See
        // kRtStrikes. Inside the section, like the scheduling.
        uint32_t rt_strikes = 0;
        bool rt_written_off = false;
        // The Mach semaphore it is parked on. No count goes with it: what a
        // wait tests is whether there is one to take now, not whether anything
        // has changed since it parked.
        uint32_t wait_sem = 0;
        // The semaphore the trap that just asked for a park found nothing to
        // take from, and the posts its cell had seen then -- read inside
        // the section, where a post is made, so a post after that test has
        // moved the cell by the time the park looks. Taken by the park that
        // follows; see parkHostedThread.
        uint32_t park_sem = 0;
        uint64_t park_sem_posts = 0;
        // The block a dispatch_block_wait it is put back in waits for, and
        // that wait's unix-epoch deadline, 0 for none: kept from the first
        // look, so that a timed wait made again is not pushed back each time.
        // Its own and not wait_deadline, which the park reads as a deadline
        // to wake for; this one is looked at every time the park ends.
        uint32_t wait_block = 0;
        double wait_block_deadline = 0.0;
        // The name pthread_setname_np gave it, "" for none: what
        // pthread_getname_np answers for its pthread_t. A new thread in the
        // slot starts with none.
        std::string name;
        // Absolute unix-epoch deadline of a timed wait, 0 for a plain one.
        // What the idle wake timer is armed from.
        double wait_deadline = 0.0;
        // When a usleep this thread is inside of is over, 0 when it is not in
        // one. Separate from wait_deadline because a sleep is not a wait: it
        // ends on the clock alone and there is nothing to re-acquire.
        double sleep_until = 0.0;
        // When a receive this thread is blocked in may next be answered, 0
        // when it is in none. A wait that nothing on this side can ever end
        // -- see idleGuestThread -- so unlike the two above it is not cut
        // short by every wake the park hears, only by the teardown.
        double idle_until = 0.0;
        // How late this thread's sleeps have been, and the worst of them.
        //
        // A sleep here is honoured as a floor: the thread parks and the trap is
        // re-run, so it learns that its delay is over only when a turn next
        // comes round. A driver thread pacing itself at sixty hertz therefore
        // ticks at whatever rate turns arrive, which on a busy phone is forty
        // -- and a guest whose audio is decoded on those ticks produces it at
        // two thirds of real time. That is measured rather than argued: see
        // sleepsLate in the heartbeat.
        double slept_late = 0.0;
        double worst_late = 0.0;
        uint64_t sleeps = 0;
        // The guest mutex this context is blocked on inside
        // dispatchGuestMutex, and 0 when it is running. Written by this
        // context and read by any other, which is the whole point: the
        // question "is the holder of the lock I want itself waiting for one I
        // hold?" is the definition of a deadlock, and neither of the two
        // waits that can form one has a bound. LockCount for the reason
        // locks_held is one -- threads_ is a vector of these.
        LockCount waits_for;
        // The mutex a cond wait released, and the recursion depth to restore
        // when the wake re-acquires it. Waking is gated on getting it back.
        uint32_t wait_mutex = 0;
        uint32_t wait_mutex_depth = 0;
        // How many guest mutexes this thread currently holds, and the depth
        // put aside while it is parked on a condition variable -- a wait
        // releases the mutex it was given, so a parked thread holds nothing.
        //
        // Atomic since the uncontended acquire stopped taking the bridge:
        // this thread raises it outside every lock in the process, and a
        // destroy or a takeover on another host thread lowers it. What it
        // means is unchanged -- a latency hint, read by the pump and by
        // offerGuestTurn -- but a plain uint32_t written from two host
        // threads is a data race whatever anyone does with the value.
        LockCount locks_held;
        // A Mach thread_suspend outstanding on this context, and whether it
        // has reached the park that asks for. LockCount rather than a plain
        // atomic for the reason locks_held is one: threads_ is a vector of
        // these and an atomic member is not movable. See machThreadSuspend.
        LockCount suspends;
        LockCount suspend_parked;
        // Who asked for the stop outstanding on this context, and how many
        // stops this context has itself asked for and not yet lifted. A stop
        // is the asker's to lift, and what bounds it is whether the asker is
        // still there to: see ObjCBridge::stopAskerAtWork for the numbering
        // of the first and what reads the second.
        LockCount stopped_by;
        LockCount stops_asked;
        // Raised while this context is stopped at an import trap and the host
        // is serving it, and lowered again for any stretch of guest code the
        // service re-enters. A context in that state is executing no guest
        // instruction: its interpreter is stopped on the trap and the register
        // file is the one it stopped with, which is exactly what a collector
        // asks thread_get_state for. See machThreadSuspend.
        LockCount in_host_call;
        // Set by a hosted thread as the very last thing hostedThreadMain does,
        // after it has let go of everything -- the one moment at which joining
        // its host thread cannot wait on anything of the bridge's. `done` is
        // not that moment: it is set inside the section, and is the guest's
        // answer to whether the context has finished. See createThread.
        LockCount exited;
        // 1 once a stop has given up waiting for this thread and left it to
        // finish on its own, 2 once the thread has finished. See
        // ObjCBridge::threadsLeftToFinish.
        LockCount left_to_finish;
        // 1 while the thread waits at the top of hostedThreadMain for
        // m32run --rtsched; see ObjCBridge::holdThreadStartsForProbe.
        LockCount held_for_probe;
        // 1 for a thread the guest's main thread made with pthread_create, until it is given
        // the main thread's priority or more. See ObjCBridge::startBehindMain.
        LockCount behind_main;
        // Only ever touched by this thread inside the bridge, so plain.
        uint32_t locks_saved = 0;
        // Taken by a host thread of its own rather than by the pump. The slot
        // holds nothing but an identity -- no start routine, no interpreter of
        // ours -- so the pump must not advance it and createThread must not
        // hand it out again. See adoptGuestContext.
        bool adopted = false;
        // An adopted slot that is running the body of a thread the guest
        // started (see isThreadBody), not a callback on a thread a framework
        // lent. Only the guest mutex wait reads it. A callback's wait for a
        // mutex is bounded because its host thread belongs to somebody who
        // may be waiting for it. A thread body's host thread is the guest's
        // own, so it waits for the unlock as a hosted thread does. Bounded, a
        // guest's sound-loading thread can take the section from the context
        // inside it after the callback's one second, and the main context then
        // faults on what the two of them had half written.
        bool thread_body = false;
        // An adopted slot that came out of the guest's threads' room and not
        // out of the callback pool: a thread's body that found every slot
        // of that pool taken. It is counted where a thread the guest made
        // with pthread_create is counted, which is what it is on a device.
        // See adoptGuestContext.
        bool of_guest_room = false;
        // Whether this slot is one of the guest's live threads, for the
        // bound on those (kMaxGuestThreads): a thread that has not finished,
        // or a body's context lent out of their room.
        bool countsAsGuestThread() const { return adopted ? of_guest_room : !done; }
        // Steps this slot's interpreter has run, and 0 for a slot that has
        // none. An adopted slot is an identity and nothing else -- the
        // interpreter belongs to the host thread that lent itself, not to us
        // -- and `interpreter` is null there.
        //
        // Written as an accessor because the diagnostics walk threads_ and
        // three of them read this. logProgress did it unguarded, and once a
        // framework callback started adopting, the heartbeat that says the app
        // is alive dereferenced null at offset 0x2a0 and killed it. Reproduced
        // by m32run --gmutex, which is where that call now lives.
        uint64_t stepsSoFar() const;
        // What this thread was doing when the last audio dropout was reported,
        // so that the next report can say what it did in between. Written only
        // by whoever is reporting -- the main context, inside the section --
        // and read there, so these two are not the racy heartbeat that `pc`
        // and `steps` are.
        uint64_t report_steps = 0;
        uint64_t report_parks = 0;
        // How many times this thread has parked and how long it has spent
        // parked. Written by the thread itself and read by the reporter,
        // unsynchronised for the same reason `pc` and `steps` are: it is a
        // heartbeat, nothing decides on it, and an atomic here would be paid
        // for by every wait the guest makes to keep one log line tidy.
        uint64_t parks = 0;
        double parked = 0.0;
        // A host thread of its own is running this slot start to finish (see
        // hostedThreadMain): set when createThread starts one, and cleared
        // when a recycled slot lets the last one go or the stop has waited
        // for it. Every thread createThread makes has one -- unless it was
        // made after the stop began, when it is never run -- so outside the
        // stop this is the difference between a slot createThread filled and
        // an adopted one.
        bool hosted = false;
        // The host thread this context is on while it has one of its own --
        // a hosted thread's for its whole life, an adopted slot's while it is
        // adopted -- by the number pthread_threadid_np gives it, and 0 for a
        // slot with none. Written by that thread and read by
        // the CPU census (ObjCBridge::cpuCensus), unsynchronised as `parks`
        // is and for the same reason: it puts a name in a line of the log.
        uint64_t host_thread = 0;
        // The host thread itself, kept so the slot can be recycled and so the
        // teardown can wait for it. Joined before a `done` slot is handed to
        // another pthread_create, and at shutdown.
        std::thread host;
    };
    std::vector<GuestThread> threads_;
    // CFRunLoopTimerRef, kept as void* so this header stays CF-free. Owned;
    // lives until the session ends. See armIdleWake.
    void* idle_timer_ = nullptr;
    // CFRunLoopObserverRef, likewise. The main run loop keeps calling it for
    // as long as it is installed, so a session that did not take its own
    // observer back out would leave one behind on every launch.
    void* idle_observer_ = nullptr;
    // CFRunLoopObserverRef: the end of each main run loop turn, where the
    // transient handles are swept. Installed and taken out with the session.
    void* transient_observer_ = nullptr;
    // The one that says when the main thread's run loop sleeps, and what it says it to.
    void* rests_observer_ = nullptr;
    MainRests main_rests_;
    // What threads of the guest's have started on a thread and has not begun there yet: the
    // object whose method it is, or the NSThread. Compared and never messaged.
    std::mutex started_by_threads_mutex_;
    std::vector<const void*> started_by_threads_;
    // Waits answered with a spurious wakeup because they were reached from
    // inside a compiled body, where parking is impossible.
    uint64_t spurious_wakes_ = 0;
    // ---- Real-time priority, as one core had it
    //
    // How many live guest threads the guest has made SCHED_FIFO or SCHED_RR.
    // Zero for nearly every guest, and then none of what follows costs more
    // than reading it. Counted inside the section; read anywhere, by the
    // lock-free unlock among others, so atomic.
    std::atomic<uint32_t> rt_threads_{0};
    // IOS32_RT_HANDOFF: 0 for never, 1 for whatever the guest's link date
    // says, -1 where it is unset and the link date decides. Read once beside
    // guest_mutex_real_. See rtHandoffOn.
    int rt_env_ = -1;
    // The main context's own scheduling, for a guest that sets it.
    int32_t main_sched_policy_ = 1;
    int32_t main_sched_priority_ = 31;
    // And its name, for a guest that gives it one. See threadName.
    std::string main_thread_name_;
    // And the main context's pthread_setcancelstate and -type.
    int32_t main_cancel_state_ = kCancelEnabled;
    int32_t main_cancel_type_ = kCancelDeferred;
    // What a context waiting in rtWait sleeps on: the count moves, and the
    // variable is notified, when a thread goes into a wait, comes out of one
    // or ends -- but only while rt_waiters_ says somebody is listening, so a
    // thread's own wait pays one load for this.
    std::atomic<uint32_t> rt_waiters_{0};
    std::atomic<uint64_t> rt_events_{0};
    std::mutex rt_mutex_;
    std::condition_variable rt_cv_;
    // Times a context stood aside for a real-time thread it had woken, times
    // one waited for a real-time thread that was still running -- on its way
    // to its wait, or to its first -- and times either ran out its cap. Said at
    // the end of a session and with a stall.
    uint64_t rt_handoffs_ = 0;
    uint64_t rt_waits_ = 0;
    uint64_t rt_expiries_ = 0;
    bool rt_spinner_said_ = false;
    // How long one such wait may last. A real-time thread on a device ran
    // until it blocked, however long that took, and the thread below it did
    // not run at all; here the thread below it may be the main thread of a
    // process that has a launcher's windows to keep alive, so the wait has an
    // end. Twenty milliseconds is a little over one frame at sixty a second:
    // a worker that does a frame's worth of work on a signal is waited out,
    // and one that never stops costs the caller a frame it would have lost
    // to it on the device anyway.
    static constexpr double kRtHandoffCap = 0.020;
    // And how many of those in a row, with the thread never once seen
    // stopped in between, before it is taken for a spinner and not waited
    // for again -- until it is seen in a wait, which a spinner never is. A
    // thread at real-time priority that polls without sleeping starved
    // everything below it on a device and the guest shipped anyway, so it
    // cannot have been what the guest was waiting on; three caps is sixty
    // milliseconds, once, to find that out. A worker that is merely busy for
    // longer than a cap is forgiven the moment it sleeps.
    static constexpr uint32_t kRtStrikes = 3;
    struct RtTarget {
        GuestThread* thread;
        // Whether the caller has just woken it, and rt_wakes as it did: the
        // thread has taken the wake once that has moved, and is waited for
        // until then however asleep it still looks.
        bool woken;
        uint32_t wakes;
    };
    bool rtParked(const GuestThread& t);
    void rtWait(Interpreter& interpreter, const std::vector<RtTarget>& watched);
    void rtCount();
    // A thread's own note of the state a trap left it in, and the telling
    // of whoever is in rtWait that something has changed.
    void rtNoteTrap();
    void rtNoteEvent();
    // sem_opens refused because an O_EXCL create named a semaphore that
    // already exists. Reported at the end of a run; see the shim for why a
    // refusal is the right answer and what the caller does with it.
    uint64_t sem_open_refusals_ = 0;
    // Wall-clock pump pacing; see pumpThreads.
    double last_pump_time_ = 0.0;
    // The main context's critical-section depth. A latency hint and not a
    // correctness one: ownership is real -- a thread that wants the section
    // waits on it -- so this only says whether the turn may be handed to a
    // host thread the bridge does not own. See
    // offerGuestTurn for why that one still matters.
    // Atomic for the reason GuestThread::locks_held is; see LockCount.
    LockCount main_locks_;
    // The guest mutex the main context is blocked on, 0 when it is not
    // blocked. The other half of GuestThread::waits_for; see
    // contextWaitingFor, which is what makes a deadlock visible from inside
    // one of its two halves.
    LockCount main_waits_for_;
    // Guest pthread mutexes, by guest address. Owner is a context id (the main
    // context's identity, or a worker's); depth is recursion. What makes a
    // guest critical section actually exclude the other contexts -- see the
    // mutex block in dispatch().
    //
    // Under a lock of its own, and not the bridge's, for one reason: a context
    // that cannot have the mutex has to wait for it with the *bridge released*,
    // because the holder cannot reach its own unlock without the bridge.
    // Holding the bridge across that wait is not a slow path, it is an
    // immediate deadlock.
    //
    // Ordering is guest_lock_ -> mutex_table_ and never the reverse: the
    // uncontended path takes this while holding the bridge, and the waiting
    // path has already given the bridge up before it takes this at all.
    // Nothing takes the bridge while holding this, so the two cannot cycle.
    // The ownership entry itself is lock-free, and `mutex_table_` guards only
    // the two things that are not: giving a guest address a slot, and the
    // hand-off between a release and a context asleep on mutex_free_.
    //
    // An uncontended acquire is a single compare-and-swap on `owner` and
    // nothing else -- no bridge section, no table lock, no map lookup.
    // Priced with `m32run --bench-import _pthread_mutex_lock:200000` on
    // a guest whose screen transition makes four million bridge calls
    // inside one guest call with the other guest threads parked: 197 ns a
    // call through the chain and the two locks, 56 ns once the chain was gone
    // (see Sym::pthreadPrefix), and 25 ns once the locks were too.
    struct GuestMutex {
        // The guest address this slot serves. Claimed once, 0 -> addr under
        // mutex_table_, and never given back: a lock-free reader has to be
        // able to trust the identity of the slot it has just found, and a
        // slot that could be re-keyed under it could not offer that. A
        // destroyed mutex resets `owner` and `depth` and keeps its slot.
        std::atomic<uint32_t> key{0};
        // The context inside the section, 0 for free. The one word the fast
        // path writes, and it writes it with a compare-and-swap.
        std::atomic<uint32_t> owner{0};
        // Recursion. Written by the owner while it is the owner, so it needs
        // no read-modify-write of its own; atomic all the same because a
        // takeover and a destroy write it from another host thread and a
        // plain uint32_t written from two threads is a race whatever the
        // values are.
        std::atomic<uint32_t> depth{0};
        // Set when the main context took the section over from a holder that
        // had not let go. That holder's own unlock is still to come, and it
        // must not release the taker's hold; see dropGuestMutexHeldElsewhere,
        // which consumes this.
        std::atomic<uint8_t> taken_over{0};
        // PTHREAD_MUTEX_NORMAL, _ERRORCHECK or _RECURSIVE: 0, 1, 2. Read from
        // the attributes pthread_mutex_init was given, or from the signature
        // a static initialiser wrote. Every type nests here regardless --
        // what it decides is whether another context's unlock releases it;
        // see dropGuestMutexHeldElsewhere.
        std::atomic<uint8_t> kind{0};
        // An rwlock its owner holds for reading, which other contexts may
        // then hold for reading too. Set by the acquire that made the owner
        // the owner; a recursive acquire leaves it as it found it.
        std::atomic<uint8_t> reading{0};
        // How many read holds other contexts have on top of the owner's --
        // see rw_readers_, which says whose. Non-zero sends the owner's
        // release down the slow path, which hands the lock to one of them
        // rather than freeing it under them.
        std::atomic<uint32_t> sharers{0};
    };
    // Open-addressed, allocated once, never resized. Sized far above what a
    // guest uses -- two measured games between them touch a few
    // dozen distinct mutex addresses over a whole run -- so that the probe
    // below stops on its first or second slot.
    static constexpr size_t kGuestMutexSlots = 4096;
    // How far a claim may walk from a key's home slot, and therefore how far
    // a lookup must. The two have to be the same number or a lookup could
    // miss an entry a claim placed, and the address would then have two
    // records. Everything past it goes to mutex_overflow_ instead.
    static constexpr size_t kGuestMutexProbe = 16;
    std::unique_ptr<GuestMutex[]> mutex_slots_;
    // Addresses whose probe window was full. Read and written only under
    // mutex_table_, so the fast path never finds one and every operation on
    // one takes the old path. unique_ptr because the pointers handed out
    // here have to stay good for the life of the session.
    std::unordered_map<uint32_t, std::unique_ptr<GuestMutex>> mutex_overflow_;
    // Whether that map has ever had anything in it. Set under mutex_table_,
    // read without it, and it exists only so that guestMutexLookUp can skip
    // the map without touching it: std::unordered_map::empty() reads a member
    // another host thread may be writing, which is a race however small the
    // window and however obvious the answer. Never cleared -- nothing is ever
    // removed from the map.
    std::atomic<bool> mutex_overflowed_{false};
    // The read holds on an rwlock that are not its owner's: lock address ->
    // context -> how many. Read and written under mutex_table_. See
    // GuestMutex::reading and shareGuestRead.
    std::unordered_map<uint32_t, std::unordered_map<uint32_t, uint32_t>> rw_readers_;
    std::mutex mutex_table_;
    std::condition_variable mutex_free_;
    // Contexts asleep on mutex_free_ right now, and hosted threads parked on
    // a trap right now.
    //
    // The first is what makes a release outside mutex_table_ safe. A waiter
    // holds the table across the window between its predicate answering "not
    // free" and its going to sleep, so a notify made in that window is lost
    // -- and a lost notify there is a hang, not a delay. The pair below is
    // the store-buffer argument: the releaser clears `owner` and then reads
    // this counter, the waiter raises this counter and then reads `owner`,
    // both sequentially consistent, so at least one of the two sees the
    // other. Either the waiter's predicate finds the mutex free and never
    // sleeps, or the releaser sees the waiter and takes the table before
    // notifying.
    //
    // The second is only latency: a park is capped at kParkSlice whether
    // anything notifies or not (see park_cv_), so a missed park wake costs
    // one cap. Relaxed for that reason.
    std::atomic<uint32_t> mutex_sleepers_{0};
    std::atomic<uint32_t> parked_now_{0};
    // Of those, the parks a mutex being let go of can end: not a sleep, not
    // a condition wait nobody has signalled, not a wait on a semaphore. A
    // release wakes the parked threads only when this is not zero. Five
    // threads of a managed runtime's pool parked on their semaphores were
    // each woken by every one of ten thousand releases a second, and went
    // round their traps to find the count where it was.
    std::atomic<uint32_t> parked_for_release_{0};
    // And the parks on a semaphore, which a post reads: sequentially
    // consistent against the post's cell, as mutex_sleepers_ is against the
    // owner, so that either the park sees the post or the post sees the park.
    std::atomic<uint32_t> parked_on_sem_{0};
    // Every acquire that found the mutex somebody else's, and of those, the
    // ones that really waited on the condition variable rather than parking or
    // pumping. Zero waits with a non-zero contention count is a run in which no
    // context had a host thread of its own -- which is every run today.
    std::atomic<uint64_t> mutex_contended_{0};
    std::atomic<uint64_t> mutex_waits_{0};
    uint64_t mutex_takeovers_ = 0;
    // Failed trylocks that were answered late on purpose, because the same
    // context had been failing the same address for longer than a poll. See
    // the `trying` branch of the pthread_mutex_lock block.
    std::atomic<uint64_t> mutex_poll_yields_{0};
