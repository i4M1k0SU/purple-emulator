// Part of core/src/bridge/objc_bridge.mm: the guest turn and the bridge's lock: taking, lending and handing over, main-thread hops, and signals.
thread_local int ObjCBridge::bridge_depth_ = 0;
thread_local int ObjCBridge::host_call_depth_ = 0;
namespace {
// How many of this thread's host calls are turns of a run loop the guest asked
// for: CFRunLoopRunInMode and NSRunLoop's four. A queued block may run inside
// one of those, as it may on a device; inside any other framework call it may
// not. See runQueuedBlocks.
thread_local int g_run_loop_turns = 0;
struct LoopTurn {
    bool on;
    explicit LoopTurn(bool turning) : on(turning) {
        if (on) ++g_run_loop_turns;
    }
    ~LoopTurn() {
        if (on) --g_run_loop_turns;
    }
    LoopTurn(const LoopTurn&) = delete;
    LoopTurn& operator=(const LoopTurn&) = delete;
};
}  // namespace
thread_local int ObjCBridge::calls_here_ = 0;
thread_local int ObjCBridge::onces_here_ = 0;
thread_local int ObjCBridge::turn_held_ = 0;
thread_local int ObjCBridge::pumps_here_ = 0;
thread_local int ObjCBridge::keeps_turn_here_ = 0;
thread_local char ObjCBridge::turn_token_ = 0;
thread_local bool ObjCBridge::turn_was_waited_for_ = false;
thread_local int ObjCBridge::call_slot_ = -1;
thread_local ObjCBridge::GuestThread* ObjCBridge::current_thread_ = nullptr;
thread_local bool ObjCBridge::own_host_thread_ = false;
thread_local int ObjCBridge::in_signal_handler_ = 0;
thread_local uint32_t ObjCBridge::siginfo_cell_ = 0;
thread_local uint32_t ObjCBridge::ucontext_cell_ = 0;
thread_local uint32_t ObjCBridge::signal_fault_pc_ = 0;
thread_local bool ObjCBridge::borrowed_identity_ = false;
thread_local uint32_t ObjCBridge::borrowed_held_[8] = {0};
thread_local uint8_t ObjCBridge::borrowed_held_n_ = 0;
thread_local bool ObjCBridge::borrowed_counted_ = false;
thread_local Interpreter* ObjCBridge::current_ = nullptr;

// A thread that dies while it holds the turn takes the turn with it.
//
// turn_held_ is thread_local and goes with the stack; turn_owner_ does not, and
// goes on naming a context that will never run again. Every context that asks
// for the turn after that waits for ever, and nothing is left running the guest
// to end the wait.
//
// A loader run on a thread from +detachNewThreadSelector:toTarget:withObject:
// and finished with +[NSThread exit] -- the ordinary way to end a detached
// thread in 2012 -- is the case. That call does not return, so the trampoline
// that took the turn on the way in never gets to drop it on the way out. The
// main thread then sits inside its next call to a guest object, waiting on a
// turn held by a thread that has already gone.
//
// Handled here rather than by intercepting +[NSThread exit], because the
// selector is not the problem: any thread that ends without unwinding does
// this, and a destructor on thread-specific data is the one place the system
// promises to call us for all of them. pthread_exit runs these, and
// +[NSThread exit] is pthread_exit.
namespace {
pthread_key_t g_turn_key;
std::once_flag g_turn_key_once;
}  // namespace

// Whether a thread id belongs to a thread this process still has.
//
// Asked of the kernel, because there is no safe way to ask a pthread_t. This
// used to call pthread_kill(t, 0), which is undefined once the thread is gone
// and answered "still there" about a thread that was not in the process at all
// -- a diagnostic confidently saying the wrong thing, which sent an
// investigation in the wrong direction twice. task_threads is a list of what
// exists; nothing about it is a guess.
bool ObjCBridge::threadStillExists(uint64_t tid) {
    if (!tid) return true;  // nothing recorded: not a claim about any thread
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS)
        return true;  // could not look: say nothing rather than the wrong thing
    bool found = false;
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        thread_identifier_info_data_t info;
        mach_msg_type_number_t n = THREAD_IDENTIFIER_INFO_COUNT;
        if (!found &&
            thread_info(threads[i], THREAD_IDENTIFIER_INFO,
                        (thread_info_t)&info, &n) == KERN_SUCCESS &&
            info.thread_id == tid) {
            found = true;
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads,
                  count * sizeof(thread_act_t));
    return found;
}

// The turn taken back from a thread that is no longer in the process.
//
// The destructor below is the tidy way and it is the one that usually runs.
// This is the one that always can: it asks the kernel who exists rather than
// depending on a thread having ended in a way that runs its destructors, and
// the stall watch is already awake and already knows the main thread has not
// come back.
//
// It is needed. A thread body run twice from
// +detachNewThreadSelector:toTarget:withObject: and finished with +[NSThread
// exit], which does not return, ended the first time in a way the destructor
// saw and the second in a way it did not, and one turn left behind is all it
// takes -- the main thread was inside a call to a guest object, and nothing in
// the process was left running the guest.
bool ObjCBridge::reclaimTurnFromGoneThread(double held_for, bool guest_moving) {
    const uint64_t tid = turn_owner_tid_.load(std::memory_order_relaxed);
    if (!tid || !turn_owner_) return false;
    // Only from a thread the kernel no longer lists, and never on a clock.
    //
    // There used to be a second way in: a turn held for kAbandonedTurnSeconds
    // with the guest "not executing" was taken whoever held it, on the
    // argument that a holder that was merely slow kept the guest moving. Two
    // things were wrong with it.
    //
    // "Not executing" was read off counts that are added to only where a
    // slice or a call ends. A main thread going round a guest loop that sends
    // a message every few instructions ends neither, so after twenty seconds
    // the turn was taken out of the hand of a thread that was running the
    // guest at that moment. It had no other thread to meet; with one waiting,
    // two host threads are then inside the guest at once, each believing the
    // turn is its own, and the first to finish clears the other's claim.
    //
    // And the reason given for not trusting the kernel's answer -- that
    // thread ids are reused, so a later thread can answer for one that has
    // gone -- is not so. pthread_threadid_np is the kernel's 64-bit thread_id,
    // counted up for the life of the system and handed out once. What had
    // answered "still there" was a record of the wrong thread: the id was
    // then written where the turn's *selector* was noted, which not every
    // path that takes the turn passes. It is written in noteTurnOwner now,
    // at both places the turn changes hands, so the id is the holder's.
    //
    // A living holder that really has stopped -- a host call that never
    // comes back -- keeps the turn. Taking it would let the others run, and
    // would also leave that thread free to carry on in the guest the moment
    // its call did return. The two times this clock is known to have fired on
    // a living thread were both a bug in the holder, each since fixed where
    // it was: a callback's wait that never parked (see callGuest) and a class
    // made while one was being made (see objectFor). So it is said, once per
    // holder, and left.
    if (threadStillExists(tid)) {
        if (!guest_moving && held_for >= kAbandonedTurnSeconds &&
            turn_kept_said_.exchange(tid, std::memory_order_relaxed) != tid) {
            const char* held = turn_holder_.load(std::memory_order_relaxed);
            NSLog(@"ios32: the turn has been held for %s by thread %llu for %.0f s "
                  @"with the guest not executing; the thread is still in the "
                  @"process, so the turn is left with it",
                  held ? held : "an unnamed call", (unsigned long long)tid, held_for);
        }
        return false;
    }
    BridgeSection section(*this);
    // Asked again, holding what the turn changes hands under. The thread may
    // have given the turn back on its way out -- its destructor below does
    // that -- and somebody else may have it by now; theirs is not this
    // function's to take. The same id still recorded is the same tenure,
    // since no other thread ever has that id.
    if (!turn_owner_ || turn_owner_tid_.load(std::memory_order_relaxed) != tid)
        return false;
    const char* held = turn_holder_.load(std::memory_order_relaxed);
    NSLog(@"ios32: the turn has been held for %s by thread %llu for %.0f s, and "
          @"that thread is no longer in the process; taking it back",
          held ? held : "an unnamed call", (unsigned long long)tid, held_for);
    turn_owner_ = nullptr;
    turn_owner_thread_.store(nullptr, std::memory_order_relaxed);
    turn_owner_tid_.store(0, std::memory_order_relaxed);
    turn_free_.notify_all();
    return true;
}

void ObjCBridge::releaseTurnFromDyingThread() {
    // Asked of the bridge, not of this thread.
    //
    // The first version of this read turn_held_, which is thread_local -- and a
    // thread-specific-data destructor runs while the thread is being taken
    // apart, with no promise that its thread_local storage is still there. It
    // read zero every time and did nothing, which is why two attempts at this
    // fix looked like they had missed the mechanism entirely. turn_owner_ is no
    // better: it points at a thread_local token. turn_owner_thread_ is a plain
    // pointer kept by the bridge, and it is the one thing here that outlives
    // the thread it names.
    void* me = (void*)pthread_self();
    if (turn_owner_thread_.load(std::memory_order_relaxed) != me) return;
    const char* held = turn_holder_.load(std::memory_order_relaxed);
    // Said as well as done: a thread ending inside a guest call means the call
    // never returned, which is a finding about the guest rather than
    // housekeeping. Without this line the stall watch reports the symptom every
    // five seconds with nothing to say about the cause.
    NSLog(@"ios32: a thread ended while it held the turn for %s; handing it "
          @"back so the rest of the app can run",
          held ? held : "an unnamed call");
    // Released directly rather than through dropGuestTurn, for the same reason
    // the test above does not use turn_held_: the count this thread was keeping
    // may already be gone, and what has to be undone is the bridge's record of
    // who holds it.
    BridgeSection section(*this);
    turn_owner_ = nullptr;
    turn_owner_thread_.store(nullptr, std::memory_order_relaxed);
    turn_free_.notify_all();
}

// Arms this thread so that its death gives the turn back. See
// releaseTurnFromDyingThread.
void ObjCBridge::armTurnRelease() {
    // Once per thread, not once per take. This is on the path every callback
    // and every guest thread runs through, and the work is idempotent: a key's
    // destructor fires on the way out whatever happened in between, and nothing
    // here sets the value again during teardown, so there is no second round to
    // arm for. Left unguarded it cost enough for the bridge-section throughput
    // test to notice.
    static thread_local bool armed = false;
    if (armed) return;
    armed = true;
    std::call_once(g_turn_key_once, [] {
        pthread_key_create(&g_turn_key, [](void* p) {
            static_cast<ObjCBridge*>(p)->releaseTurnFromDyingThread();
        });
    });
    pthread_setspecific(g_turn_key, this);
}

bool ObjCBridge::takeGuestTurn(double seconds, bool patient) {
    armTurnRelease();

    // Recursive, and free: if this thread already has the turn nobody else can
    // take it away, so the answer needs no lock at all. This is the ordinary
    // case -- a guest call sending a message that comes back through another
    // trampoline -- and it used to be the recursive mutex's own fast path.
    if (turn_held_ > 0) {
        ++turn_held_;
        return true;
    }
    // The turn's state lives under the bridge lock, so asking for it is a
    // bridge operation like any other. Short: the section below covers the
    // ownership test and the claim, and is gone before the callback runs.
    BridgeSection section(*this);
    // Whether this take found another holder and waited for it to let go; see
    // turnWasWaitedFor. Set only by a first take, which is the only one that
    // can wait.
    turn_was_waited_for_ = false;
    if (turn_owner_) {
        if (seconds == 0.0) return false;
        // Somebody has already waited the whole time against this same tenure
        // of the turn and been refused. Waiting again asks a question that has
        // been answered, and the asking is not free: the caller is a
        // libdispatch worker, and holding sixty of them for two seconds each
        // is what fills the queue. See turn_tenure_.
        // ...unless this caller is one whose loss the guest cannot recover
        // from. The shortcut trades a callback that might still have arrived
        // for a libdispatch worker, and that trade is only ever right when
        // missing the callback costs nothing. See declineIsFatal.
        if (!patient && turn_waited_out_ == turn_tenure_) {
            ++turn_declined_fast_;
            // Not counted as waiting, so said another way: see turn_asked_.
            turn_asked_.store(true, std::memory_order_relaxed);
            return false;
        }
        // Counted around the wait and not just inside it, because what the
        // count is read for is "is anyone trying to get in"; a thread that is
        // about to block and one that is blocked are the same answer.
        ++guest_turn_wanted_;
        const bool borrows = !haveGuestContext() && !pthread_main_np();
        if (borrows) ++guest_turn_wanted_borrowed_;
        bool got = true;
        // wait() releases guest_lock_ exactly once, which is exactly how many
        // times anybody holds it: enterBridge declines rather than re-locking,
        // so bridge_depth_ is never more than 1. Nothing on this thread runs
        // while it is parked here, so the thread-local depth staying at 1
        // across the wait is invisible to everyone including this thread.
        if (seconds < 0.0) {
            turn_free_.wait(guest_lock_, [this] { return !turn_owner_; });
        } else {
            got = turn_free_.wait_for(guest_lock_,
                                      std::chrono::duration<double>(seconds),
                                      [this] { return !turn_owner_; });
        }
        --guest_turn_wanted_;
        if (borrows) --guest_turn_wanted_borrowed_;
        if (!got) {
            // Against this tenure, so that a tenure which ends and is claimed
            // again gives the next caller its own full wait -- and only after
            // a callback's whole wait. See kCallbackTurnWait.
            if (seconds >= kCallbackTurnWait) turn_waited_out_ = turn_tenure_;
            return false;
        }
        turn_was_waited_for_ = true;
    }
    turn_owner_ = &turn_token_;
    // A new tenure, which is what clears the shortcut above.
    ++turn_tenure_;
    turn_held_ = 1;
    noteTurnOwner();
    // The thread that is about to run guest code is not always this process's
    // first: a framework delivers on the thread that posted, and this is the
    // door all of those come through. Its alternate signal stack is armed here
    // because there is no other point that every one of them passes -- and it
    // has to be here rather than in enterBridge, because a callback interprets
    // before it makes its first bridge call. Idempotent.
    armFaultStack();
    return true;
}

void ObjCBridge::dropGuestTurn() {
    if (--turn_held_ > 0) return;
    BridgeSection section(*this);
    turn_owner_ = nullptr;
    // Cleared with it, so that a thread which took the turn, gave it back and
    // then ended does not look like the holder to the destructor below.
    turn_owner_thread_.store(nullptr, std::memory_order_relaxed);
    // And the three the stall report reads. They were only ever set, so the
    // report said "the last took the turn for X, N seconds ago, on thread T"
    // about whatever had last taken it by a *named* path -- which reads as a
    // statement that X is holding the turn now and is not one. It cost a long
    // investigation: every report named -[UnityAppController startUnity:]
    // holding the turn for fifteen seconds, and a sample of the process showed
    // that call was not on any thread's stack, the main thread idle in its run
    // loop and every guest thread parked. The turn was free the whole time.
    turn_owner_tid_.store(0, std::memory_order_relaxed);
    turn_holder_.store(nullptr, std::memory_order_relaxed);
    turn_held_since_.store(0.0, std::memory_order_relaxed);
    // Under the lock, so a waiter cannot miss it between the clear and the
    // notify. notify_all and not notify_one: the waiters are not equivalent --
    // one may be a callback with a two-second deadline and another a context
    // taking back a turn it lent -- and there is at most a handful of them.
    turn_free_.notify_all();
}

bool ObjCBridge::enterBridge() {
    // Already this thread's, so there is nothing to take and nothing to
    // release: a shim that sends a message which traps again, a nested call,
    // takeGuestTurn asking about the turn from inside dispatch. It costs a
    // thread-local load, which is why the boundary can be drawn at every
    // single trap -- nine and a half million of them in the benchmark mix
    // alone -- and still be free where it is already covered.
    //
    // Declining rather than re-locking is also what keeps this mutex held at
    // most once per thread, which is what lets turn_free_ wait on it.
    if (bridge_depth_ > 0) return false;
    // The untimed acquire first, and it is not a micro-optimisation: on this
    // mutex a try_lock costs 15 ns and a try_lock_for 104, because libc++
    // builds a timed recursive mutex out of a plain mutex and a condition
    // variable and every timed acquire goes the long way round. Reached from
    // the harness, where nothing holds the turn, that difference measured
    // 186 -> 337 ns per bridge call and 12% on the benchmark mix. The free
    // case has to be free, because it is nearly all of them.
    //
    // Taken here rather than through takeGuestTurn(0.0) only to leave
    // guest_turn_wanted_ alone: that counter means "somebody is blocked on the
    // turn", and an acquire that succeeded on the first try never was. Two
    // atomic read-modify-writes on a line every context shares, for a fact
    // that is not true.
    if (guest_lock_.try_lock()) {
        armFaultStack();  // see takeGuestTurn; this is an outermost take too
        noteBridgeOwner();
        bridge_depth_ = 1;
        return true;
    }
    bridge_collisions_.fetch_add(1, std::memory_order_relaxed);
    // Held by somebody else -- and what is behind this lock is a bridge call,
    // which is a few hundred nanoseconds. Blocking on it costs far more than
    // that: libc++'s timed acquire parks on a condition variable, and a park
    // and a wake are microseconds. So the section is spun for about as long as
    // one is expected to last before the wait is made properly. The `yield` is
    // a hint to the core that this loop is a spin -- not a barrier and not a
    // wait; the retry is the try_lock, and what it costs is the try_lock.
    //
    // The length is measured, not felt. --parallel's trap-dense load at two
    // and at four host threads, as a multiple of the same work on one:
    //
    //     spins     0    64   256   512  2048  8192
    //     2 thr  0.72  0.89  0.93  1.30  0.75  0.76
    //     4 thr  0.48  0.64  0.64  0.47  0.36  0.20
    //
    // Both ends are bad and for opposite reasons: with no spin every collision
    // costs a park and a wake, and with a long one every waiting thread is a
    // core nobody else can have -- which is why four threads fall off a cliff
    // long before two do. See kBridgeSpins.
    for (int spin = 0; spin < kBridgeSpins; ++spin) {
#if defined(__aarch64__) || defined(__arm__)
        __builtin_arm_yield();
#endif
        if (guest_lock_.try_lock()) {
            armFaultStack();
            noteBridgeOwner();
            bridge_depth_ = 1;
            return true;
        }
    }
    // Waited for in slices only so that the wait can be reported. Anything the
    // guest asked the bridge for has to happen eventually, so there is no
    // useful answer to a timeout here except to ask again -- but a bridge that
    // is never coming free is a deadlock, and a deadlock nobody can see is the
    // one failure worse than a crash. Every slice that ends empty names the
    // callback the bridge is inside, which is the one fact that says which of
    // the two sides is stuck.
    // Waited on directly rather than through takeGuestTurn: that asks for the
    // turn now, which is a different thing and would block behind a callback
    // that is legitimately holding it for a second.
    for (uint64_t round = 1;; ++round) {
        if (guest_lock_.try_lock_for(
                std::chrono::duration<double>(kBridgeStallWarn))) {
            armFaultStack();
            noteBridgeOwner();
            bridge_depth_ = 1;
            return true;
        }
        const char* holder = turn_holder_.load(std::memory_order_relaxed);
        // The owning *thread*, which is the fact this line was missing. The
        // name above is only the last selector to take the turn -- a record
        // that outlives the call it names -- so a wait that never ends said
        // nothing about who was not letting go. The id is the one NSLog prints
        // in its own brackets, so it can be read straight off the neighbouring
        // lines.
        // And the import that last came through dispatch, with where the
        // guest asked for it. Every trap is recorded inside the section, so
        // for a holder that came in by a trap and has not let go this is the
        // call it is inside -- a hand-written bridge that makes a framework
        // call which waits, said by name. It is the process's last and not
        // the holder's own: a holder that came in by a callback leaves the
        // name of an earlier trap here, which is why the line says "last".
        const uint32_t idx = last_trap_import_.load(std::memory_order_relaxed);
        const char* asked = idx < loader_.imports().size()
                                ? loader_.imports()[idx].symbol.c_str()
                                : "?";
        NSLog(@"ios32: waiting %.0f s to enter the bridge; thread %llu holds it"
              @" (the turn was last taken for %s; the last import trap was %s,"
              @" from %#x)",
              round * kBridgeStallWarn,
              (unsigned long long)bridge_owner_.load(std::memory_order_relaxed),
              holder ? holder : "?", asked,
              last_trap_pc_.load(std::memory_order_relaxed));
    }
}

void ObjCBridge::leaveBridge() {
    bridge_depth_ = 0;
    bridge_owner_.store(0, std::memory_order_relaxed);
    guest_lock_.unlock();
}

// Which thread is inside the bridge's critical section, in the id NSLog prints.
void ObjCBridge::noteBridgeOwner() {
    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);
    bridge_owner_.store(tid, std::memory_order_relaxed);
}

// The bridge dropped for the length of a guest run and taken back after it.
//
// Not the turn: this context is still the one executing guest code. What it
// stops being is the one thing allowed to touch the bridge while it does, so
// that a guest thread on a host thread of its own can make its own traps.
int ObjCBridge::leaveBridgeForGuestRun() {
    // A wide section, kept for the falsification arm and for nothing else: it
    // is the boundary as it stood when five hosted threads sat in enterBridge
    // for thirty-six seconds. See check_bridge_scope.
    if (wide_section_) return 0;
    const int held = bridge_depth_;
    bridge_depth_ = 0;
    for (int i = 0; i < held; ++i) guest_lock_.unlock();
    return held;
}

void ObjCBridge::enterBridgeAfterGuestRun(int held) {
    if (!held) return;
    for (int i = 0; i < held; ++i) guest_lock_.lock();
    bridge_depth_ = held;
}

// The section given up for a host call, and the count that says this thread is
// inside one. See leaveBridgeForHostCall's note in the header.
//
// The count is bumped whether or not anything came off the lock, because it
// answers a different question: a send that already lent its turn -- see
// sendBlocksOutsideTheGuest -- holds no section to give up, and a callback
// arriving inside it is still the framework calling back into this thread's
// own call. Under --wide the section stays put by construction, and the count
// still tells the truth about where this thread is.
int ObjCBridge::leaveBridgeForHostCall() {
    ++host_call_depth_;
    return leaveBridgeForGuestRun();
}

void ObjCBridge::enterBridgeAfterHostCall(int held) {
    // The section first and the count second: between the two this thread is
    // back inside the bridge, and a callback that arrived in that window would
    // be answered as an ordinary entry -- which it is, because the host call
    // is over.
    enterBridgeAfterGuestRun(held);
    --host_call_depth_;
}

ObjCBridge::LentTurn ObjCBridge::lendGuestTurn() {
    LentTurn held;
    held.bridge = bridge_depth_;
    bridge_depth_ = 0;
    for (int i = 0; i < held.bridge; ++i) guest_lock_.unlock();
    // The turn second, and through its own short section, because publishing
    // that it is free is itself a bridge operation. Taking the bridge back for
    // one statement here rather than clearing the turn before releasing it is
    // the order that leaves no window where the turn is free and this thread
    // still holds the lock somebody would need to claim it.
    if ((held.turn = turn_held_) != 0) {
        turn_held_ = 0;
        BridgeSection section(*this);
        turn_owner_ = nullptr;
        // What the turn was held for goes with it, as it does when the turn
        // is dropped: a name on the record is a name of something that has
        // the turn now. Left there, a stall report named this context's
        // callback as the holder for as long as somebody who took the turn by
        // an unnamed path had it -- a game loop taking back a turn it had
        // lent, for one. Kept in what is handed back, for regainGuestTurn;
        // the thread's id is written again by whoever claims the turn next.
        held.holder = turn_holder_.exchange(nullptr, std::memory_order_relaxed);
        held.since = turn_held_since_.exchange(0.0, std::memory_order_relaxed);
        turn_owner_tid_.store(0, std::memory_order_relaxed);
        turn_free_.notify_all();
    }
    return held;
}

void ObjCBridge::regainGuestTurn(LentTurn held) {
    // Nothing was lent, so nothing is owed and the depth is not this call's to
    // say anything about: the callers that decide per send pass an empty one
    // here for every send that kept its turn.
    if (!held.any()) return;
    // Counted for the same reason takeGuestTurn counts: what the number is
    // read for is "is anyone trying to get in", and a context taking back a
    // turn it lent is trying to get in exactly as hard as one that never had
    // it. Uncounted, it was the one way to be blocked on this mutex
    // invisibly -- handOverGuestTurn's fast path answered "nobody wants it"
    // and the main context kept the turn. A connection thread that lends the
    // turn across every -[NSRunLoop runMode:beforeDate:] of its polling loop
    // has to take it back between two of them, and the NSURLConnection delegate
    // callbacks that signal the main context's wait only ever run from inside
    // one of those. Blocked here, the thread stops running its run loop at all,
    // so the wait it was started to end is never signalled.
    ++guest_turn_wanted_;
    const bool borrows = !haveGuestContext() && !pthread_main_np();
    if (borrows) ++guest_turn_wanted_borrowed_;
    // Blocks until whoever took it is out of the guest again, which is the
    // point: this context resumes only when it is once more the only one.
    const double began = CFAbsoluteTimeGetCurrent();
    if (held.turn) {
        BridgeSection section(*this);
        const auto turn_is_free = [this] { return !turn_owner_; };
        if (pumps_here_ == 0) {
            turn_free_.wait(guest_lock_, turn_is_free);
        } else {
            // Lent from inside a pump, and waited for in slices so that a
            // wait that does not end can be said. Nothing else can be done
            // about it here -- the pump is this thread's and goes on when the
            // turn is back -- but while this thread waits the main queue's
            // blocks, the idle pump and the queue callbacks all wait with it,
            // and from outside that is a guest that stopped. The offers
            // refused as mid-pump are the ones that would have ended it: see
            // offerGuestTurn.
            const uint64_t refused = guest_turn_offers_pumping_;
            double waited = 0.0, slice = kLentInPumpWarn;
            while (!turn_free_.wait_for(guest_lock_,
                                        std::chrono::duration<double>(slice),
                                        turn_is_free)) {
                waited += slice;
                slice = waited;
                const char* holder = turn_holder_.load(std::memory_order_relaxed);
                NSLog(@"ios32: a turn lent from inside a pump has not come back "
                      @"in %.0f s; thread %llu has it (%s), and %llu offers were "
                      @"refused as mid-pump meanwhile",
                      waited,
                      (unsigned long long)turn_owner_tid_.load(std::memory_order_relaxed),
                      holder ? holder : "an unnamed call",
                      (unsigned long long)(guest_turn_offers_pumping_ - refused));
            }
        }
        turn_owner_ = &turn_token_;
        // A claim is a claim: a waiter refused against the tenure that just
        // ended must not go on being refused against this one. See
        // turn_tenure_.
        ++turn_tenure_;
        turn_held_ = held.turn;
        // The turn is this thread's again, and the record of who has it has to
        // say so. Missing here, it went on naming whichever thread
        // noteTurnHolder saw last -- so a thread that lent the turn, took it
        // back and then ended was not recognised as the holder, and its
        // destructor gave nothing back. A thread that took the turn outright
        // and then ended was recovered from; one that lent it and regained it
        // was not.
        noteTurnOwner();
        // And what it is held for, which went off the record with the loan.
        turn_holder_.store(held.holder, std::memory_order_relaxed);
        turn_held_since_.store(held.since, std::memory_order_relaxed);
        armFaultStack();
    }
    // The bridge after the turn, and never the other way round: taking the
    // turn needs this mutex, so a thread that already held it while waiting
    // for the turn would be holding the thing the releaser needs.
    if (held.bridge) {
        for (int i = 0; i < held.bridge; ++i) guest_lock_.lock();
        bridge_depth_ = held.bridge;
    }
    const double waited = CFAbsoluteTimeGetCurrent() - began;
    --guest_turn_wanted_;
    if (borrows) --guest_turn_wanted_borrowed_;
    // The worst one, because the average says nothing here: a lent turn taken
    // back in microseconds is the ordinary case and one that took a whole
    // second is the stall, and they average to something that looks fine.
    //
    // Under a section, which is free when the bridge came back above and real
    // for the one caller that lent only the turn. These are two plain members
    // and they used to be written by whoever held the one mutex; the mutex
    // still covers them, it just has to be asked for now.
    BridgeSection section(*this);
    ++turn_regains_;
    if (waited > turn_regain_worst_) turn_regain_worst_ = waited;
}

namespace {

// The cell a hop and the thread waiting for it share.
//
// It outlives both on purpose. When the wait below gives up, the block is
// still queued on the main thread and will run whenever that thread next comes
// back to its run loop -- long after this send has returned and its stack, its
// ffi_cif and its argument pointers have gone. `taken` is what makes that
// harmless: whichever of the two claims it first is the only one that touches
// any of that, and the loser only lets go of the cell. Freed by the last one
// out, which is why there is a count rather than a delete.
struct MainHop {
    std::atomic<int> refs{2};
    std::atomic<bool> taken{false};
    dispatch_semaphore_t done = nullptr;
    void drop() {
        if (refs.fetch_sub(1, std::memory_order_acq_rel) == 1) {
            if (done) dispatch_release(done);
            delete this;
        }
    }
};

}  // namespace

}  // namespace ios32

// One perform the main thread waits for, run on the far thread and signalled
// when it is over. See the waitUntilDone:YES arm in msgSendBody.
@interface Ios32ThreadPerform : NSObject {
@public
    id target_;
    SEL sel_;
    id arg_;
    dispatch_semaphore_t done_;
}
- (void)ios32_run;
@end

@implementation Ios32ThreadPerform
- (void)ios32_run {
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(target_, sel_, arg_);
    } @finally {
        dispatch_semaphore_signal(done_);
    }
}
- (void)dealloc {
    [target_ release];
    [arg_ release];
    if (done_) dispatch_release(done_);
    [super dealloc];
}
@end

namespace ios32 {

// Work for the main thread's run loop, as a perform onto that thread is on a
// device: a source of the loop's common modes, and not a block of the main
// queue. What is given here can be a guest's method or block that turns the
// loop itself until its dialogue is answered. Inside a block of the host's
// main queue such a loop does not serve that queue, and every block the guest,
// the frameworks and the launcher had given it waited for the dialogue -- the
// presentation of which can be one of them.
//
// Each piece leaves the list before it runs and the source is signalled again
// for the rest, so that a loop turned by one runs those behind it.
void ObjCBridge::giveToMainLoop(void (^work)(void)) {
    static std::mutex mutex;
    static std::deque<void (^)(void)> given;
    static CFRunLoopSourceRef source = [] {
        CFRunLoopSourceContext c = {};
        c.perform = [](void*) {
            // Kept for after a turn of the loop taken for a transition, which
            // gives a piece of its own to have the source signalled.
            if (g_bridge && g_bridge->in_transition_turn_) return;
            size_t here;
            {
                std::lock_guard<std::mutex> held(mutex);
                here = given.size();
            }
            while (here-- > 0) {
                void (^next)(void) = nil;
                {
                    std::lock_guard<std::mutex> held(mutex);
                    if (given.empty()) return;
                    next = given.front();
                    given.pop_front();
                    if (!given.empty()) CFRunLoopSourceSignal(source);
                }
                next();
                [next release];
            }
        };
        CFRunLoopSourceRef made = CFRunLoopSourceCreate(nullptr, 0, &c);
        CFRunLoopAddSource(CFRunLoopGetMain(), made, kCFRunLoopCommonModes);
        return made;
    }();
    {
        std::lock_guard<std::mutex> held(mutex);
        given.push_back([work copy]);
    }
    CFRunLoopSourceSignal(source);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

bool ObjCBridge::runOnMainThread(void (^work)(void)) {
    if ([NSThread isMainThread]) {
        // Outside the section, as the hop below is outside the turn: what is
        // run here is UIKit's work, and UIKit takes locks of its own that a
        // guest thread can hold while it waits for the section. Showing a
        // window reaches -[CALayer setRasterizationScale:], which waits for
        // Foundation's KVO lock; a guest operation can hold that lock from
        // -[NSOperation init] while it asks its guest class a KVO question,
        // with the main thread adopting the guest's window holding the section
        // it needs. Both then wait for good at launch.
        HostCall outside(*this);
        work();
        return true;
    }
    MainHop* hop = new MainHop();
    hop->done = dispatch_semaphore_create(0);
    // Listed as well as posted, and the list holds a reference of its own:
    // whichever of the main run loop, the main context's wait and this thread
    // claims it first runs it, and the other two only let go.
    hop->refs.store(3, std::memory_order_relaxed);
    {
        std::lock_guard<std::mutex> held(main_hops_mutex_);
        main_hops_.push_back({hop, (void*)[work copy]});
    }
    // A main context asleep in a libc sleep runs it now rather than at the
    // end of its pass. See waitOutMainSleep.
    wakeMainSleep();
    giveToMainLoop(^{
        if (!hop->taken.exchange(true, std::memory_order_acq_rel)) {
            work();
            dispatch_semaphore_signal(hop->done);
        }
        hop->drop();
    });

    // Posted first and lent second, which is the only order that works: the
    // main thread may already be idle in its run loop, in which case the block
    // runs before this line and the lend is over before it began. Lending
    // first would be a window in which the guest is free and nothing is asking
    // for it.
    const LentTurn lent = lendGuestTurn();
    bool ours = false;
    for (double waited = 0.0;;) {
        // A session on its way out does not come back to its run loop, so a
        // block posted to the main queue now will not run at all: the main
        // thread is inside the teardown, first telling the guest it is going
        // away and then inside the join that waits for this very thread.
        // Waiting the full kMainHopGiveUp for it is ten seconds of a
        // launcher that has not come back, on every close.
        //
        // One slice all the same, rather than none: the post happens before
        // the lend, so the main thread may already have claimed the block,
        // and that race is the one case where waiting is right.
        const bool going = going_away_.load(std::memory_order_relaxed);
        const double slice = going ? kMainHopLastSlice : kMainHopSlice;
        if (dispatch_semaphore_wait(
                hop->done, dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(slice * NSEC_PER_SEC))) == 0) {
            break;  // the main thread ran it
        }
        waited += slice;
        if (!going && waited < kMainHopGiveUp) {
            // Said with whatever has the guest, for the same reason
            // noteDeclinedCall says it: "the main thread is not answering" is
            // half an answer, and which callback it is inside is the other
            // half. Null is not "nobody" -- the run loop takes the turn
            // without a trampoline -- so it is spelled out rather than
            // printed as a null pointer.
            const char* holder = turn_holder_.load(std::memory_order_relaxed);
            NSLog(@"ios32: %.0f s waiting for the main thread to take a UI send "
                  @"from a thread of its own; the guest is inside %s",
                  waited, holder ? holder : "a call of its own");
            continue;
        }
        if (!hop->taken.exchange(true, std::memory_order_acq_rel)) {
            ours = true;
            break;
        }
        // Lost the race by a hair: the main thread claimed it between the
        // timeout and here and is running it now, so there is nothing to do
        // but wait for the thing that is already happening.
        dispatch_semaphore_wait(hop->done, DISPATCH_TIME_FOREVER);
        break;
    }
    regainGuestTurn(lent);
    if (ours) {
        if (going_away_.load(std::memory_order_relaxed)) {
            // Not made at all, rather than made here. The main thread is in
            // the teardown and will not be back, and what the send would have
            // changed is a screen that is being taken away -- while making it
            // off the main thread is not always survivable: a worker sent
            // -setIdleTimerDisabled: as its session closed, and FrontBoard's
            // queue assertion ended the launcher with a SIGTRAP. Whatever the
            // send would have answered stays the zero its caller started with,
            // which is what a session already gone has to say.
            NSLog(@"ios32: a UI send from a thread of its own arrived while the "
                  @"session was going away; the main thread is in the teardown "
                  @"and will not be back, so it was dropped");
        } else {
            NSLog(@"ios32: the main thread did not take a UI send in %.0f s, so "
                  @"it was made on the guest's own thread; UIKit does not "
                  @"promise anything about what happens next",
                  kMainHopGiveUp);
            work();
        }
    }
    // Off the list if the main context never took it from there.
    {
        std::lock_guard<std::mutex> held(main_hops_mutex_);
        for (auto it = main_hops_.begin(); it != main_hops_.end(); ++it) {
            if (it->hop != (void*)hop) continue;
            [(id)it->work release];
            main_hops_.erase(it);
            hop->drop();
            break;
        }
    }
    hop->drop();
    return !ours;
}

// The hops above, run by the main context from inside a wait on the guest.
//
// The main queue is only drained when the main thread returns to its run
// loop, and a main context blocked on a guest condition does not -- so a
// worker that needs the main thread for a UI call, while the main thread is
// waiting for that worker, waited out kMainHopGiveUp and then made the call on
// its own thread, where UIKit raises. A Unity job thread that snapshots its
// UnityView while Unity's main loop waits on the job is such a worker. The wait
// runs them instead; see pumpDuringGuestWait.
void ObjCBridge::runPendingMainHops() {
    if (![NSThread isMainThread]) return;
    std::vector<PendingHop> due;
    {
        std::lock_guard<std::mutex> held(main_hops_mutex_);
        if (main_hops_.empty()) return;
        due.swap(main_hops_);
    }
    for (const PendingHop& p : due) {
        MainHop* hop = static_cast<MainHop*>(p.hop);
        void (^work)(void) = (void (^)(void))p.work;
        if (!hop->taken.exchange(true, std::memory_order_acq_rel)) {
            work();
            dispatch_semaphore_signal(hop->done);
        }
        [(id)work release];
        hop->drop();
    }
}

bool ObjCBridge::mainHopsPending() {
    std::lock_guard<std::mutex> held(main_hops_mutex_);
    return !main_hops_.empty();
}

// The whole of the turn, dropped and taken back at the same depth, with at
// least `least` seconds spent outside it. Shared by the two callers below
// because giving the turn up is the same operation either way; only what makes
// it worth doing, and how long it is worth staying out, differ.
void ObjCBridge::dropGuestTurnFor(double least) {
    const LentTurn held = lendGuestTurn();
    // Slept through rather than released and retaken in one breath: nothing
    // makes a mutex hand over to the thread that has been waiting on it, and
    // without a pause this thread wins its own release and the callback is no
    // better off. The waiting thread is blocked on this very mutex, so it
    // wakes on the unlock and the pause is over long before it elapses.
    const double until = CFAbsoluteTimeGetCurrent() + least;
    for (int i = 0; i < 100 && (guest_turn_wanted_.load() ||
                                CFAbsoluteTimeGetCurrent() < until);
         ++i) {
        std::this_thread::sleep_for(std::chrono::microseconds(100));
    }
    regainGuestTurn(held);
}

// See the header.
void ObjCBridge::pumpDuringGuestWait() {
    // The main context's, and only when it is not already inside one: the pump
    // runs guest threads and queued blocks, and re-entering it from a block it
    // is itself running is the recursion every other caller guards against the
    // same way.
    // A worker's UI call first, whatever else this wait may skip: it is the
    // one thing nothing but the main thread can do. See runPendingMainHops.
    if (!current_thread_ && !shut_down_) runPendingMainHops();
    if (current_thread_ || pumping_ || shut_down_ || died_) {
        noteGuestWait(false);
        return;
    }
    static thread_local double last = 0.0;
    const double now = CFAbsoluteTimeGetCurrent();
    if (now - last < 0.001) {
        noteGuestWait(false);
        return;
    }
    last = now;
    noteGuestWait(true);
    pumpThreads();
    reapThreadedQueues();
    runQueuedBlocks(true);
    runHostWork();
    deliverCameraFrame();
#if TARGET_OS_IPHONE
    // And the layout UIKit owes the guest's windows. It is done when the main
    // thread comes back round its run loop, and a guest that waits inside its
    // launch callback never lets it: a guest may make its window key and visible
    // in -applicationDidFinishLaunching: and sleep there until its renderer is
    // ready, which it becomes in -[EAGLView layoutSubviews]. On the device the
    // view had been laid out by then; here it never was, and the guest waited
    // for good.
    //
    // Only once the run loop has not come round for half a second. A guest
    // that sleeps to pace a frame is back in its run loop within the frame,
    // and laying it out from inside the callback would run its layoutSubviews
    // in the middle of that frame, which a device never did.
    //
    // The session's own record of the count, not a static: see
    // wait_turns_seen_.
    const uint64_t turns = main_loop_turns_.load(std::memory_order_relaxed);
    if (turns != wait_turns_seen_) {
        wait_turns_seen_ = turns;
        wait_turns_since_ = now;
    }
    if (now - wait_turns_since_ >= 0.5) layOutGuestWindows();
#endif
    // And the render callbacks, which on a device CoreAudio calls on a thread
    // of its own whatever the main thread is doing. Here they run where the
    // main context gives way -- the end of an outermost call, the idle pump --
    // and a wait is neither. A guest that starts its RemoteIO unit while it
    // launches and sleeps until its render callback has run once sleeps for
    // ever, unless some other call into the guest happens to finish with a pump
    // of the audio.
    pumpAudioOnce();
}

// IOS32_MAIN_SLEEPS=0 is the main context's sleep as it was: back at once.
bool ObjCBridge::mainSleeps() {
    static const bool on = [] {
        const char* v = getenv("IOS32_MAIN_SLEEPS");
        return !(v && v[0] == '0');
    }();
    return on;
}

// A sleep the main context asked for, waited out.
//
// It used to come back at once, and the reason was the scheduler of the time:
// guest threads were interpreters the main context advanced from its own
// pump, so a main context that slept was every thread asleep, and "never
// actually sleep" was the only answer there was. With a host thread to each
// guest thread it is the wrong one. A loop that waits for a
// worker with `while (!done) nanosleep(1 ms)` -- an engine's main thread
// while its loader decodes a level -- stopped being a wait and became a spin:
// a quarter of a million turns a second, each one a trap, a mutex pair and a
// read of the clock, on a core the loader could have had.
//
// What the sleep was doing for everybody else while it did not sleep is kept.
// It pumped, a millisecond apart at most: queued blocks, host work, the
// camera, the layout a launch is owed, the audio render callbacks. So this
// waits a millisecond at a time and turns the same pump between passes, at
// the cadence a spinning guest turned it. It lends the turn and the bridge
// while it waits, as the main context's condition wait does, so a framework
// callback on another thread is not held off by a sleeping guest. It parks
// for a collector that has asked the world to stop, which otherwise finds the
// main context at no trap for as long as the sleep lasts.
//
// And it ends early for the one thing only the main context can do for a
// worker: a UI send remade on the main thread, which a device makes on the
// worker. The worker that posted it is as often as not what the guest is
// sleeping for, and the guest's loop is the one that knows -- so the send is
// made and the sleep comes back short, as a sleep interrupted by a signal
// does. A block for the main queue waits for the sleep's end and the run
// loop, as on a device. See askMainQueue.
void ObjCBridge::waitOutMainSleep(Interpreter& interpreter, double seconds) {
    const double until = CFAbsoluteTimeGetCurrent() + seconds;
    const uint64_t wakes = main_sleep_wakes_.load(std::memory_order_seq_cst);
    ++main_sleeps_waited_;
    // As the sleep that returned at once did, first.
    handOverGuestTurn();
    pumpDuringGuestWait();
    while (!shut_down_ && !died_ && !goodbyeOverran()) {
        if (__builtin_expect(machThreadsHonest(), 0) &&
            main_suspends_.load(std::memory_order_acquire) > 0) {
            const LentTurn parked = lendGuestTurn();
            parkMainContext(interpreter);
            regainGuestTurn(parked);
        }
        const double left = until - CFAbsoluteTimeGetCurrent();
        if (left <= 0.0) break;
        const LentTurn lent = lendGuestTurn();
        bool woken;
        {
            std::unique_lock<std::mutex> lk(main_sleep_mutex_);
            main_sleeping_.store(true, std::memory_order_seq_cst);
            woken = main_sleep_cv_.wait_for(
                lk, std::chrono::duration<double>(left < 0.001 ? left : 0.001), [&] {
                    return main_sleep_wakes_.load(std::memory_order_seq_cst) != wakes;
                });
            main_sleeping_.store(false, std::memory_order_seq_cst);
        }
        regainGuestTurn(lent);
        // Somebody else was in the bridge meanwhile, and dispatch's first act
        // is `current_ = &interpreter`.
        current_ = &interpreter;
        handOverGuestTurn();
        pumpDuringGuestWait();
        if (woken) {
            ++main_sleeps_cut_short_;
            break;
        }
    }
}

// See the header. The latch is the process's and the count is this thread's:
// the first keeps a second pump from starting anywhere, the second is what an
// offer made on this thread reads.
template <typename F> bool ObjCBridge::asAudioPump(F&& body) {
    if (pumping_audio_.exchange(true, std::memory_order_acq_rel)) return false;
    struct Running {
        std::atomic<bool>& latch;
        PumpHere here;
        ~Running() { latch.store(false, std::memory_order_release); }
    } running{pumping_audio_};
    body();
    return true;
}

bool ObjCBridge::pumpAudioOnce() {
    return asAudioPump([this] { audio_.pumpRender(*this, memory_, libc_.heap()); });
}

bool ObjCBridge::runInAudioPumpForProbe(const std::function<void()>& body) {
    return asAudioPump(body);
}

uint64_t ObjCBridge::offersRefusedMidPumpForProbe() {
    BridgeSection section(*this);
    return guest_turn_offers_pumping_;
}

// IOS32_PUMP_HERE=0 puts the process's latch back into the offer's test, for
// the arm of `m32run --pumplend` that has to see the turn not come back.
bool ObjCBridge::pumpHereOnly() {
    static const bool on = [] {
        const char* v = getenv("IOS32_PUMP_HERE");
        return !(v && v[0] == '0');
    }();
    return on;
}

bool ObjCBridge::handOverGuestTurn(bool waits) {
    if (waits && !current_thread_ && pthread_main_np()) main_rests_.rests();
    // A caller declined without a wait is not in guest_turn_wanted_; lending
    // to it all the same is what ends the tenure it was declined against. See
    // turn_asked_.
    const bool asked = turn_asked_.exchange(false, std::memory_order_relaxed);
    if (guest_turn_wanted_.load(std::memory_order_relaxed) == 0 && !asked) return false;
    dropGuestTurnFor(0.0);
    ++guest_turns_handed_over_;
    return true;
}

void ObjCBridge::yieldGuestTurn(double seconds) {
    dropGuestTurnFor(seconds);
    ++guest_turns_yielded_;
}

// The clock half of turnOfferIsOverdue.
bool ObjCBridge::lastTurnOfferIsOld() const {
    return CFAbsoluteTimeGetCurrent() - last_turn_offer_at_.load(std::memory_order_relaxed) >=
           kGuestTurnOfferInterval;
}

bool ObjCBridge::offerGuestTurn(bool pump) {
    // Called from inside a guest run, which no longer holds the bridge, so
    // everything below this line has to ask for it: last_turn_offer_, the
    // offer counters, pumping_ and the running thread's lock count are all
    // bridge state and were covered by the caller's section until the section
    // stopped covering the run. Once per kGuestSlice, so the acquire is
    // charged a few hundred times a second.
    // The clock first, and outside the section.
    //
    // This used to be called once per kGuestSlice and the acquire was charged
    // a few hundred times a second, which is nothing. It is now also called
    // every kDispatchPump traps -- because a callback that only ever traps
    // never reaches a slice limit and so never offered at all -- and that is
    // hundreds of thousands of times a second on a guest like il2cpp. Taking
    // the bridge to find out it is not time yet put that traffic on the one
    // lock a guest thread on its own host thread needs for its own traps, and
    // the share test says exactly what it cost: a guest thread beside a
    // computing callback went from keeping 85.1% of its solo rate to 39.4%,
    // and beside a polling one from about half to under one per cent.
    //
    // Read racily on purpose. The value is only ever a rate limit; a torn or
    // stale read costs one offer too many or too few, and the authoritative
    // write is still under the section below.
    //
    // Shorter while somebody is actually waiting. The limit exists to keep
    // this from taking the bridge to be told it is not time yet; a thread
    // already blocked on the turn is the one case where the answer is
    // certainly yes, and guest_turn_wanted_ is an atomic that costs nothing to
    // read. Shorter and not absent: a waiter that never goes away would
    // otherwise turn the limit off for the rest of the run, which is the
    // traffic the interval was measured to be worth avoiding.
    //
    // What this is measured on is a guest whose sound is CRI's, decoded and
    // mixed by five guest threads that a driver thread signals sixty times a
    // second, and each of those ticks has to take the turn. On the phone the
    // ticks arrived at 39 Hz -- the driver's 16.7 ms period stretched to 25.6
    // -- and audio produced at 65% of real time is exactly what the person at
    // the phone hears: slightly slow, and broken up in proportion. Half the
    // slices the host asked the guest's mixer for came back empty, against 13%
    // of them on a Mac, where the same ticks arrive at 59.5 Hz. Neither the
    // queue depth nor the audio backend moves it, which is what says the wait
    // is for the turn rather than for the speaker.
    const double now = CFAbsoluteTimeGetCurrent();
    const bool somebody_waiting =
        guest_turn_wanted_.load(std::memory_order_relaxed) != 0;
    const double interval =
        somebody_waiting ? kGuestTurnOfferWaiting : kGuestTurnOfferInterval;
    if (now - last_turn_offer_at_.load(std::memory_order_relaxed) < interval)
        return false;
    // A worker's UI call, made here on the main thread mid-callback -- see the
    // depth-zero branch below. Declared before the section so that it runs
    // after the section has been given back: it is a framework call, and those
    // are made outside the bridge's lock (see HostCall).
    struct HopsAfterwards {
        ObjCBridge* bridge;
        bool due = false;
        ~HopsAfterwards() {
            if (due) bridge->runPendingMainHops();
        }
    } hops_afterwards{this};
    BridgeSection section(*this);
    // And again, holding it: two contexts can pass the test above at once.
    if (now - last_turn_offer_ < interval) return false;
    last_turn_offer_at_.store(now, std::memory_order_relaxed);
    // Set even when the offer is then declined below. Otherwise a callback
    // that spends a whole second inside a critical section tests every one of
    // the three conditions on every slice, and the first slice after it comes
    // out is not more urgent than any other.
    last_turn_offer_ = now;

    // Not while a pump is running on this thread: pumpThreads is not
    // re-entrant, and what a pump advances runs on the turn of the context
    // that started it -- not this context's to give away.
    //
    // A pump on another thread is no reason to keep the turn. That thread
    // does not have the turn, because the context that offers has it: it lent
    // its turn from inside the pump -- a queue callback the pump ran called
    // AudioQueueStop, which lends it -- and it is in regainGuestTurn waiting
    // for it back. Refused on its latch, the turn stayed here for good: a game
    // loop that is the body of a thread of its own never waits, so the offer
    // is its only hand-over point, and the main thread never came back from
    // the callback whose pump had made the call. A second pump is still never
    // started from here: pumpThreads and pumpAudioOnce test the latches.
    if (pumps_here_ > 0 || (!pumpHereOnly() && (pumping_ || pumping_audio_))) {
        ++guest_turn_offers_declined_;
        ++guest_turn_offers_pumping_;
        return false;
    }
    // Nor while this thread answers a framework that has a lock held. See
    // KeepsTheTurn.
    if (keeps_turn_here_ > 0) {
        ++guest_turn_offers_declined_;
        return false;
    }
    ++guest_turn_offers_;

    // The mutex first, because it is the half with a deadline on it: what is
    // waiting for it is the main thread's drawView: while a framework's thread
    // decodes, and a frame it gets late is a frame it has lost. Free when
    // nobody is waiting, which is nearly every slice.
    //
    // Not while this context holds a guest mutex, though, and that half of the
    // old test survives making the mutexes real -- for a reason the pump half
    // did not have. A framework callback arrives on a host thread the bridge
    // does not own, where current_thread_ is null, so contextId() answers it
    // with *the main context's* identity: handing it the turn mid-section
    // would let it take the same mutex on `owner == self` and walk straight
    // in. A guest thread has an identity of its own and parks correctly, which
    // is why the pump below is no longer gated on this.
    LockCount& mine = current_thread_ ? current_thread_->locks_held : main_locks_;
    // Asked rather than believed. See correctHeldCount: the count only ever
    // grows when its two halves land on different counters, and a hint that
    // only grows refuses every offer for the rest of the run.
    const uint32_t depth = correctHeldCount(contextId(), mine);
    bool handed = false;
    if (depth == 0) {
        // The vertical interrupt, from inside the guest's own run.
        //
        // It was on a run-loop timer first, which is the natural place for a
        // clock and the wrong one here: under load the main thread is inside
        // guest code and the run loop does not come round, so the timer is
        // starved exactly when the frame it is standing in for is late. On the
        // phone in Low Power Mode that took the tick from 42.5 Hz to 48.3 and
        // no further. This point is reached from inside a guest run, which is
        // where the time is actually going.
        //
        // Only with no guest mutex held, which is the same test the hand-over
        // below makes and for a stronger reason: what this runs is CRI's own
        // vsync procedure, and it takes CRI's lock. A real interrupt arriving
        // there was something the middleware was written for; a nested call
        // that walks into a lock this context already holds is not.
        topUpGuestVsync();
        // And the render callbacks, for the vertical interrupt's reason: on a
        // device CoreAudio calls them on a thread of its own whatever the main
        // thread is doing, and here they ran only where the main context gives
        // way -- the end of an outermost call, the idle pump, a wait that
        // sleeps or yields. A guest that posts to its engine and polls for the
        // answer with trylock and unlock alone, no sleep and no yield, never
        // has it when the engine runs in the render callback, and the main
        // thread polls for good. The main context's only, as
        // pumpDuringGuestWait's is, and with no guest mutex held, as above:
        // what the callback locks is then never this context's own.
        if (!current_thread_) pumpAudioOnce();
        // And a UI call one of the guest's threads is waiting on the main
        // thread to make. On a device the thread made it itself, at once,
        // while the main thread went on with what it was doing; here UIKit is
        // only changed on the main thread, and the call waited for the main
        // thread to come back round its run loop -- after the callback it is
        // in, which may have changed the same thing since. A level load that
        // shows its "Loading..." from a thread of its own and hides it on the
        // main thread when the level is ready had the show arrive after the
        // hide, and the notice stayed over the guest for good. Made at the
        // offer instead, which is within a slice of when the thread asked.
        // The main context's only, and with no guest mutex held, for the
        // vertical interrupt's reason: a UIKit call can call back into the
        // guest.
        if (!current_thread_ && pthread_main_np() && !shut_down_) hops_afterwards.due = true;
        handed = handOverGuestTurn(false);
    } else if (!current_thread_ && pthread_main_np() &&
               guest_turn_wanted_.load(std::memory_order_relaxed) > 0 &&
               guest_turn_wanted_borrowed_.load(std::memory_order_relaxed) == 0 &&
               !turn_asked_.load(std::memory_order_relaxed)) {
        // Inside a mutex, to waiters that each have a context of their own.
        // The hazard above is a waiter with the main context's identity, and
        // these have none of it: a mutex the main context holds is somebody
        // else's to them, and the one they want is waited for the real way,
        // with the turn lent back (see the own-host-thread branch of the
        // mutex lock). What the vertical interrupt and the render callbacks
        // take is still never offered from in here.
        //
        // An asset loader that hands each read to a thread of its own with
        // -performSelectorInBackground: and spins until that thread clears its
        // busy flag, holding a mutex of its own the while, is the case. The
        // thread has to wait for the turn, which no offer here would give, so
        // every call that loads anything spins out its four billion steps.
        handed = handOverGuestTurn(false);
        if (handed) ++guest_turn_offers_lent_locked_;
    } else if (current_thread_ && own_host_thread_) {
        // Inside a mutex, by a context that has an identity of its own and a
        // host thread under it: a thread of the guest's, or a callback that
        // adopted a slot. The hazard the test above exists for is a waiter
        // that reads as the holder -- and nothing waiting for the turn reads
        // as this context. A waiter on the main thread, or on a framework's
        // thread with no context, is the *main* context to every mutex; one
        // this context holds is somebody else's to it, and is waited for the
        // real way, with the turn lent back (branches (1) and (3a) of the
        // mutex lock). Whatever a main-identity waiter may do to the main
        // context's own mutexes it may already do when this context offers
        // with none held, so nothing is added there either.
        //
        // What it gives back is the device's own arrangement: a main thread
        // goes round its run loop whatever mutex a worker is holding. A game
        // loop that is the body of a thread of its own may use a mutex as a
        // signal rather than a section -- taken before
        // -performSelectorOnMainThread:withObject:waitUntilDone:NO, released
        // by the main thread from inside the method it performs -- so the
        // loop holds it for the whole of the time the main thread needs the
        // turn. Every offer was refused (15,965 of 15,983 in one run), the
        // perform waited its two seconds and was declined, and so was every
        // touch after it; the screen stayed on its first picture.
        //
        // Lent whether a waiter is counted or was declined without a wait
        // (turn_asked_): handOverGuestTurn reads both, and the second is what
        // ends a tenure that was waited out before this context ever offered.
        // The vertical interrupt and the render callbacks are still the
        // depth-zero branch's alone -- those are calls nested on *this*
        // context, and a nested call is what walks into a held mutex.
        handed = handOverGuestTurn(false);
        if (handed) ++guest_turn_offers_lent_own_;
    } else {
        ++guest_turn_offers_declined_;
        ++guest_turn_offers_locked_;
        // The render callbacks are owed all the same. A poll that holds its
        // mutex for most of each turn round its loop -- one measured put 467 of
        // 479 offers inside the section -- would otherwise starve them as
        // surely as a poll that never offers at all.
        if (!current_thread_) audio_at_unlock_.store(true, std::memory_order_relaxed);
        // The worst seen, because "one mutex, briefly" and "four hundred and
        // never fewer" are the two answers and only one of them is a guest.
        if (depth > guest_turn_offers_depth_) guest_turn_offers_depth_ = depth;
    }
    // Then the guest work that is not a thread -- queued blocks, sources, host
    // work, a camera frame -- which has no other way to run while a callback
    // is running. Mid-callback rather than at depth zero, which callGuest's
    // own pump waits for; bounded by the pump's own interval rather than by
    // anything here. (This was once where the cooperative scheduler's threads
    // were advanced mid-callback, the half that answered a sound library's
    // stop poll; every thread has a host thread of its own now.)
    //
    // Second, after the handover, so that it runs on whatever this context
    // got back rather than delaying what was waiting. callGuest puts current_
    // and the call slot back on the way out of here.
    if (pump) pumpThreads();

    // Restarted from here rather than from the test at the top, so that what
    // the interval measures is time this context has *held* the guest and not
    // time since it last asked the question. The difference is the whole
    // protection against ping-pong: a caller that wants the turn continuously
    // keeps winning the mutex race in regainGuestTurn, and a handover that
    // took 10 ms would otherwise come back to an interval that had already
    // elapsed and offer again at once. Priced on these primitives at a 4 ms
    // interval, against a caller that never stops asking: 2 slices of guest
    // work a second timed from the top, 52 from here. Against a caller at 60
    // Hz -- what a display link actually is -- the two are the same, and
    // neither is distinguishable from making no offer at all.
    last_turn_offer_ = CFAbsoluteTimeGetCurrent();
    last_turn_offer_at_.store(last_turn_offer_, std::memory_order_relaxed);
    // Whether anybody else actually ran.
    return handed;
}

bool ObjCBridge::anyGuestWorkPending() const {
    if (!queued_blocks_.empty() || !host_work_.empty() || camera_delegate_) return true;
    for (const GuestThread& t : threads_) {
        if (!t.done) return true;
    }
    return false;
}

void ObjCBridge::noteTurnHolder(const char* selector) {
    turn_holder_.store(selector, std::memory_order_relaxed);
    turn_held_since_.store(CFAbsoluteTimeGetCurrent(), std::memory_order_relaxed);
}

// Which thread has the turn, recorded where the turn actually changes hands.
//
// It used to be set in noteTurnHolder, which records the *selector* -- a
// related but different question, and one that is not asked on every path that
// takes the turn. The arming goes with it for the same reason: a key's
// destructor runs once per thread and then the value is NULL again until
// somebody sets it, so a pooled thread taking the turn by an unarmed path
// would end with no destructor at all.
void ObjCBridge::noteTurnOwner() {
    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);
    turn_owner_tid_.store(tid, std::memory_order_relaxed);
    turn_owner_thread_.store((void*)pthread_self(), std::memory_order_relaxed);
    armTurnRelease();
}

void ObjCBridge::beginBorrowedEntry() {
    borrowed_identity_ = true;
    borrowed_held_n_ = 0;
    borrowed_entries_.fetch_add(1, std::memory_order_relaxed);
    if (!borrowed_counted_) {
        borrowed_counted_ = true;
        borrowed_threads_.fetch_add(1, std::memory_order_relaxed);
    }
}

void ObjCBridge::endBorrowedEntry() {
    borrowed_identity_ = false;
    borrowed_held_n_ = 0;
}

void ObjCBridge::noteBorrowedTake(uint32_t addr, uint32_t depth) {
    if (!borrowed_identity_) return;
    if (depth == 1) {
        borrowed_takes_.fetch_add(1, std::memory_order_relaxed);
        if (borrowed_held_n_ < 8) borrowed_held_[borrowed_held_n_++] = addr;
        return;
    }
    // Depth above 1 means "you are already inside this section". True only if
    // this entry took it, and this entry's own list is right here. Past eight
    // the list is not complete, so nothing is claimed.
    if (borrowed_held_n_ >= 8) return;
    for (uint8_t i = 0; i < borrowed_held_n_; ++i) {
        if (borrowed_held_[i] == addr) return;
    }
    borrowed_false_recursions_.fetch_add(1, std::memory_order_relaxed);
    // Counted as held from here, so that the unlocks this entry now owes do
    // not each look like a fresh finding.
    borrowed_held_[borrowed_held_n_++] = addr;
}

void ObjCBridge::noteBorrowedDrop(uint32_t addr) {
    if (!borrowed_identity_) return;
    for (uint8_t i = 0; i < borrowed_held_n_; ++i) {
        if (borrowed_held_[i] == addr) {
            borrowed_held_[i] = borrowed_held_[--borrowed_held_n_];
            return;
        }
    }
}

// See the declaration.
void ObjCBridge::noteNestedMainTurn(const char* which, uint32_t fp) {
    if (![NSThread isMainThread]) return;
    // The host first, and before the count below thins the lines out: this is
    // told once per launch and has nothing to do with how often it is said.
    // The flag is set before the hook is called, so a hook that itself turns
    // the run loop cannot come round to here and be called a second time.
    if (launch_open_ && !launch_turn_told_) {
        launch_turn_told_ = true;
        if (g_runs_in_launch_hook) g_runs_in_launch_hook();
    }
    static uint64_t taken = 0;
    ++taken;
    if (taken > 8 && (taken % 1000) != 0) return;
    NSLog(@"ios32: %s turns the main run loop from inside a guest call (#%llu); "
          @"asked from %s",
          which, (unsigned long long)taken, guestCallChain(fp).c_str());
}

// The guest's CFRunLoopRun, which is two different calls depending on whose
// loop it is.
//
// On the main thread it is the same nested turn CFRunLoopRunInMode is, in the
// default mode and under the same bound. CFRunLoopRun *is* that call with the
// mode fixed and no deadline at all -- it comes back when something calls
// CFRunLoopStop or when the loop runs out of sources, and otherwise it does
// not come back -- so there the bound is the whole of what is added, and it
// is what keeps this from being the end of the run.
//
// The turn is why. The main context sitting in an unbounded run loop holds it
// for as long as it sits there, and the turn is how every context that could
// stop the loop reaches guest code: a delegate callback, a queued block,
// another guest thread. So the wait cannot be satisfied by anything the guest
// is waiting for -- holding the turn is holding the one thing the answer has
// to come through -- and it is not a wait at all but a stopped emulator with
// nothing in the log to say so. A guest can park here inside Scoreloop's
// location fetch, which starts a location manager, sets its own waiting flag
// and expects the delegate to call CFRunLoopStop; run unbounded, that is
// where the app stays. Coming back is a state the API already defines and the
// caller already has to handle -- the loop was stopped, or had nothing left
// to run -- and a guest that means to go on waiting calls it again, which is
// the same bounded cadence the mode-taking form runs at.
//
// None of that is true of a thread of the guest's own. Its turn is lent for
// the length of the call, so whatever its loop fires gets into the guest and
// so does everybody else; and a thread whose body is "add a timer,
// CFRunLoopRun, clean up" has no second call to make. There it runs until it
// is stopped. See turnGuestCFRunLoop.
void ObjCBridge::guestCFRunLoopRun(uint32_t frame) {
    noteNestedMainTurn("CFRunLoopRun", frame);
    drainMainQueueInTurn(kCFRunLoopDefaultMode);
    const LentTurn lent = NSThread.isMainThread ? LentTurn{} : lendGuestTurn();
    {
        // The section off for the turn, exactly as for CFRunLoopRunInMode.
        HostCall out(*this);
        const LoopTurn turning(true);
        if (pthread_main_np()) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
        } else {
            turnGuestCFRunLoop();
        }
    }
    regainGuestTurn(lent);
}

// The frame chain, one return address a record: `fp` points at a pair, the
// caller's frame pointer and the address the frame returns to, and the chain
// runs outward to the bottom of the call. Every reader of it is here -- the
// reports below and the guest's own backtrace() -- because the rules for
// when to stop are the whole of it: a record outside [lo, hi), one not above
// the record before, a misaligned one, an unreadable one, and one with no
// return address each end the walk.
//
// Read with vm_read_overwrite, so that a frame pointer the guest left wild
// ends the walk rather than faults, and so that this can run in a signal
// handler: nothing here allocates or takes a lock.
static size_t walkGuestFrames(uint8_t* base, uint32_t fp, uint32_t lo, uint64_t hi,
                              uint32_t* out, size_t cap) {
    size_t n = 0;
    uint32_t last = 0;
    while (n < cap && base) {
        if (fp <= last || (fp & 3) || fp < lo || static_cast<uint64_t>(fp) + 8 > hi) break;
        uint32_t pair[2] = {0, 0};
        vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(), reinterpret_cast<vm_address_t>(base + fp),
                              sizeof pair, reinterpret_cast<vm_address_t>(pair),
                              &got) != KERN_SUCCESS ||
            got != sizeof pair || !pair[1]) {
            break;
        }
        last = fp;
        out[n++] = pair[1];
        fp = pair[0];
    }
    return n;
}

// Anywhere in the window, for a report: a chain is worth printing whatever
// stack it is on.
static constexpr uint64_t kAnyFrame = GuestMemory::kAddressSpace - 1;

size_t ObjCBridge::guestFrameReturns(uint32_t fp, uint32_t lo, uint64_t hi, uint32_t* out,
                                     size_t cap) const {
    return walkGuestFrames(memory_.base(), fp, lo, hi, out, cap);
}

// The same chain for a host that is dying under one of the guest's calls.
//
// A host crash names the framework method that faulted -- +[NSData
// dataWithBytes:length:] with a null pointer and a length, say -- and nothing
// of the guest code that had called it, so the question "where did the null
// come from" starts from the import alone. The guest's registers are still in
// this thread's interpreter when the host faults inside the call, so its return
// address and frame chain can be read. They are read with vm_read_overwrite,
// because a frame pointer the guest left wild must end the walk rather than
// fault inside the handler. Nothing here allocates or takes a lock.
size_t ObjCBridge::signalGuestWhere(char* out, size_t cap) {
    Interpreter* in = current_;
    if (!in || cap < 64) return 0;
    GuestMemory& memory = in->memoryRef();
    CpuState& c = in->cpu();
    int n = snprintf(out, cap, "ios32:   the guest was at %#x, called from %#x",
                     c.pc(), c.lr() & ~1u);
    if (n < 0) return 0;
    uint32_t frames[16];
    const size_t walked = walkGuestFrames(memory.base(), c.r[7], 0, kAnyFrame, frames, 16);
    for (size_t depth = 0; depth < walked && static_cast<size_t>(n) + 16 < cap; ++depth) {
        n += snprintf(out + n, cap - n, "%s%#x", depth ? " " : "; frames ",
                      frames[depth] & ~1u);
    }
    if (static_cast<size_t>(n) + 2 <= cap) {
        out[n++] = '\n';
        out[n] = 0;
    }
    return static_cast<size_t>(n);
}

// Read the way signalGuestWhere reads, with vm_read_overwrite, and for a
// reason of its own: the spans that say what is mapped are asked first and the
// page read after, and in between the window can be emptied. A guest thread
// that comes back from a sleep while the next launch resets the window is told
// the session has ended -- and the line saying so walked the old frames, which
// the span table still called mapped, onto a page the reset had just closed.
// A diagnostic that faults is the crash it was meant to explain.
std::string ObjCBridge::guestCallChain(uint32_t fp) const {
    std::string calls;
    uint32_t frames[24];
    const size_t walked = guestFrameReturns(fp, 0, kAnyFrame, frames, 24);
    for (size_t depth = 0; depth < walked; ++depth) {
        char one[24];
        snprintf(one, sizeof one, "%s%#x", depth ? " " : "", frames[depth]);
        calls += one;
    }
    if (!calls.empty()) calls = "; called from " + calls;
    return calls;
}

void ObjCBridge::guestStackBounds(uint32_t sp, uint32_t* lo, uint32_t* top) const {
    *lo = kCallStackBase;
    *top = kGuestStackTop;
    if (GuestThread* t = current_thread_) {
        if (sp >= t->stack_base && sp < t->stack_base + kGuestThreadStackSize) {
            *lo = t->stack_base;
            *top = t->stack_base + kGuestThreadStackSize;
        }
    }
}

// The FAILED line that follows a goodbye cut short says that the budget was
// spent; this says on what. A goodbye can be cut at the same trap every time,
// `_pthread_cond_timedwait`, with the chain under it -- Mono's
// WaitForSingleObjectEx, WaitForMultipleObjectsEx, then
// mono_thread_suspend_all_other_threads -- naming a wait of a hundred
// milliseconds that has been going on for minutes. The line about the deadline
// is what turns that into a diagnosis: `its deadline is 3959571971.292,
// 2168063396.063 s from now`. A wait that will not end can be a deadline nobody
// computed rather than a signal that never came, and only the deadline says
// which. See the answer to div in rust/crates/ios32-interpreter/src/imports.rs.
void ObjCBridge::reportGoingAwayOverrun(Interpreter& nested) const {
    auto trapName = [&](uint32_t pc) -> const char* {
        if (!Loader::isTrap(pc)) return nullptr;
        const uint32_t i = loader_.importIndexForTrap(pc);
        return i < loader_.imports().size() ? loader_.imports()[i].symbol.c_str()
                                            : nullptr;
    };
    CpuState& c = nested.cpu();
    const char* at = trapName(c.pc());
    NSLog(@"ios32: the goodbye ran out of time at %s (pc %#x, called from %#x, "
          @"r0 %#x r1 %#x r2 %#x r3 %#x)%s",
          at ? at : "guest code", c.pc(), c.lr() & ~1u, c.r[0], c.r[1], c.r[2],
          c.r[3], guestCallChain(c.r[7]).c_str());
    // A timed wait still waiting when its caller's budget is gone is either a
    // short one asked again and again -- a poll -- or one whose deadline is
    // not coming. The deadline says which, so it is read and said.
    if (at && !strcmp(at, "_pthread_cond_timedwait") && c.r[2] &&
        memory_.isMapped(c.r[2]) &&
        memory_.regionEnd(c.r[2]) >= static_cast<uint64_t>(c.r[2]) + 8) {
        struct timeval tv;
        gettimeofday(&tv, nullptr);
        const double deadline = memory_.read<uint32_t>(c.r[2]) +
                                memory_.read<uint32_t>(c.r[2] + 4) / 1e9;
        NSLog(@"ios32:   its deadline is %.3f, %.3f s from now", deadline,
              deadline - (tv.tv_sec + tv.tv_usec / 1e6));
    }
    NSLog(@"ios32:   %s", libc_.semaphoreSummary().c_str());
    NSLog(@"ios32:   %s", libc_.condSummary().c_str());
    for (size_t slot = 0; slot < threads_.size(); ++slot) {
        const GuestThread& t = threads_[slot];
        if (!t.interpreter || t.done) continue;
        CpuState& tc = t.interpreter->cpu();
        const char* what = trapName(tc.pc());
        NSLog(@"ios32:   guest thread %zu (started at %#x) is at %s (pc %#x, "
              @"called from %#x, r0 %#x), waiting on cond %#x sem %u%s",
              slot, t.start, what ? what : "guest code", tc.pc(),
              tc.lr() & ~1u, tc.r[0], t.wait_cond, t.wait_sem,
              guestCallChain(tc.r[7]).c_str());
    }
}

// The signal an iPhone 5 raises at the stop `stop`: SIGSEGV at a fault --
// a load from the null page among them (setNullPageFaults) -- SIGILL or SIGTRAP
// at an instruction the processor refuses, and nought where the stop is one
// of this side's own, which no device raises anything at: an instruction the
// A6 runs and the interpreter does not, an import, a slice's end. What the
// processor refuses is the interpreter crate's to say, of the record the stop
// is at and of the instruction's word as the guest's memory has it
// (ios32_interpreter_signal_of, rust/crates/ios32-interpreter/src/signal.rs):
// UDF and BKPT, which the lowering names, and of what it did not take, CP15,
// a floating-point register user code may not read, what ARMv8 added, and an
// encoding nothing names. A library that asks the processor what it has --
// sigsetjmp, the instruction, and siglongjmp out of its SIGILL handler -- is
// answered "not here" as a device answers it, where this side used to end the
// session.
int ObjCBridge::guestSignalOf(Interpreter& interpreter, StopReason stop) {
    switch (stop) {
        case StopReason::MemoryFault:
            return 11;  // SIGSEGV
        case StopReason::Undefined:
        case StopReason::UnsupportedOp:
        case StopReason::SimdNotLowered:
            break;
        default:
            return 0;
    }
    const uint32_t pc = interpreter.stopPc();
    const Record* rec = interpreter.recordAt(pc);
    if (!rec) return 0;
    const bool thumb = (rec->flags & IF_THUMB) != 0;
    const uint32_t size = rec->size == 2 ? 2u : 4u;
    if (!memory_.isMapped(pc) || memory_.regionEnd(pc) < static_cast<uint64_t>(pc) + size) return 0;
    uint32_t word = 0;
    if (!thumb) {
        word = memory_.read<uint32_t>(pc);
    } else if (size == 4) {
        word = (static_cast<uint32_t>(memory_.read<uint16_t>(pc)) << 16) | memory_.read<uint16_t>(pc + 2);
    } else {
        word = memory_.read<uint16_t>(pc);
    }
    return static_cast<int>(
        ios32_interpreter_signal_of(rec->op, rec->imm, word, thumb, static_cast<uint8_t>(size)));
}

// A signal handler's third argument, written at `ucontext` with the mcontext
// behind it: the registers of `cpu`, stopped at `pc` in the instruction set
// `thumb` says, and the abort's `status` and the address it was `at`.
//
// Darwin's 32-bit layouts, in the order the headers declare them:
//
//   ucontext   onstack 0, sigmask 4, stack 8 (sp, size, flags),
//              link 20, mcsize 24, mcontext 28              -- 32 bytes
//   mcontext32 exception state 0 (exception, fsr, far),
//              thread state 12 (r0-r12, sp, lr, pc, cpsr),
//              vfp state 80 (64 words and fpscr)            -- 340 bytes
constexpr uint32_t kSigInfoSize = 104;
constexpr uint32_t kUContextSize = 32, kMContextSize = 340;
void ObjCBridge::writeSignalContext(uint32_t ucontext, const CpuState& cpu, uint32_t pc,
                                    bool thumb, uint32_t status, uint32_t at) {
    constexpr uint32_t kUcMcSize = 24, kUcMContext = 28;
    constexpr uint32_t kMcFar = 8, kMcThread = 12, kMcVfp = 80;
    const uint32_t mcontext = ucontext + kUContextSize;
    memset(memory_.host(ucontext), 0, kUContextSize + kMContextSize);
    memory_.write<uint32_t>(ucontext + kUcMcSize, kMContextSize);
    memory_.write<uint32_t>(ucontext + kUcMContext, mcontext);
    memory_.write<uint32_t>(mcontext + 0, 0);  // __exception
    memory_.write<uint32_t>(mcontext + 4, status);
    memory_.write<uint32_t>(mcontext + kMcFar, at);
    for (int i = 0; i < 13; ++i) {
        memory_.write<uint32_t>(mcontext + kMcThread + i * 4, cpu.r[i]);
    }
    memory_.write<uint32_t>(mcontext + kMcThread + 13 * 4, cpu.r[13]);
    memory_.write<uint32_t>(mcontext + kMcThread + 14 * 4, cpu.r[14]);
    memory_.write<uint32_t>(mcontext + kMcThread + 15 * 4, pc);
    // And the CPSR, as user mode reads it: the flags, Q and GE, the mode
    // (user's, 0x10), and the T bit, which is how a handler that rewrites
    // the pc knows which instruction set it is in: Mono folds it into the
    // pc it reads and writes it back beside the one it resumes at.
    constexpr uint32_t kCpsrQ = 0x08000000u;  // APSR.Q, where CpuState::ge keeps it too
    const uint32_t cpsr = (cpu.n ? 0x80000000u : 0u) | (cpu.z ? 0x40000000u : 0u) |
                          (cpu.c ? 0x20000000u : 0u) | (cpu.v ? 0x10000000u : 0u) |
                          (cpu.ge & kCpsrQ) | ((cpu.ge & 0xFu) << 16) | 0x10u |
                          (thumb ? 0x20u : 0u);
    memory_.write<uint32_t>(mcontext + kMcThread + 16 * 4, cpsr);
    for (int i = 0; i < 32; ++i) {
        memory_.write<uint32_t>(mcontext + kMcVfp + i * 8, static_cast<uint32_t>(cpu.d[i]));
        memory_.write<uint32_t>(mcontext + kMcVfp + i * 8 + 4, static_cast<uint32_t>(cpu.d[i] >> 32));
    }
    memory_.write<uint32_t>(mcontext + kMcVfp + 64 * 4, cpu.fpscrValue());
}

bool ObjCBridge::deliverGuestSignal(Interpreter& interpreter, int signum) {
    // Nought is a stop no device raises a signal at; see guestSignalOf.
    if (signum <= 0 || signum >= 32) return false;
    const LibcBridge::GuestSignalHandler h = libc_.signalHandler(signum);
    // A fault's siginfo and context name the address it touched; an
    // instruction the processor refused is named by its own address.
    const bool fault = signum == 11 || signum == 10;
    // Said before the two refusals below rather than after them, so that a
    // fault which finds no handler still gets a line. See sigWatch.
    if (LibcBridge::sigWatch()) {
        CpuState& c = interpreter.cpu();
        char regs[224];
        int n = 0;
        for (int i = 0; i <= 12 && n < static_cast<int>(sizeof regs) - 24; ++i) {
            n += snprintf(regs + n, sizeof regs - n, "%sr%d=%#x", i ? " " : "",
                          i, c.r[i]);
        }
        NSLog(@"ios32: SIGWATCH signal %d at %#x touching %#x -> handler %#x "
              @"(%s); sp %#x lr %#x %s%s",
              signum, interpreter.stopPc(),
              fault ? interpreter.faultAddr() : interpreter.stopPc(), h.fn,
              h.fn <= 1 ? "not a handler"
                        : (in_signal_handler_ ? "already in one" : "delivered"),
              c.sp(), c.lr() & ~1u, regs,
              guestCallChain(c.r[7]).c_str());
    }
    // Not while a handler is running on this thread. On a device the signal
    // is blocked while its handler runs -- SA_NODEFER would say otherwise,
    // and sigaction here does not read it -- and a fault of a blocked signal
    // is handed to nobody: the process stops there. Any signal and not only
    // the one being handled, which is where this is stricter than a device:
    // there is one siginfo and one context a thread (below), and a second
    // delivery would write over the first's. The mark comes off at the
    // sigreturn trap, at a longjmp, and where the call into the guest the
    // handler was entered in ends, however it ends (SignalHandlerMark, in
    // makeGuestCall).
    if (in_signal_handler_) return false;
    if (h.fn <= 1) return false;  // SIG_DFL and SIG_IGN are not handlers

    CpuState& cpu = interpreter.cpu();
    const uint32_t fault_pc = interpreter.stopPc();
    const uint32_t fault_addr = fault ? interpreter.faultAddr() : fault_pc;
    const Record* faulted = interpreter.recordAt(fault_pc);

    // A siginfo_t worth reading, because the two callers that matter both
    // read one field of it: si_addr is the whole answer for a collector
    // probing for a boundary, and si_signo is what a reporter prints. Darwin's
    // 32-bit layout puts si_signo at 0, si_errno at 4, si_code at 8, and
    // si_addr at 24 after the pid, uid and status.
    //
    // si_code is SEGV_ACCERR (2), which is what an iPhone 5 on iOS 9.0.2 said
    // of every SIGSEGV a read raised -- of an unmapped page, of the page above
    // the null one, of the kernel's half -- where this said SEGV_MAPERR. Of
    // SIGILL it said ILL_ILLTRP (2) and of SIGTRAP nought, each with si_addr
    // the instruction: at UDF, at CP15, at VMRS of MVFR0 and FPEXC, at BKPT
    // and at the UDF of __builtin_trap (tools/devprobe, the build of traps).
    constexpr uint32_t kSiSigno = 0, kSiCode = 8, kSiAddr = 24;
    if (!siginfo_cell_) siginfo_cell_ = allocGuest(kSigInfoSize);
    if (siginfo_cell_) {
        memset(memory_.host(siginfo_cell_), 0, kSigInfoSize);
        memory_.write<uint32_t>(siginfo_cell_ + kSiSigno,
                             static_cast<uint32_t>(signum));
        memory_.write<uint32_t>(siginfo_cell_ + kSiCode, signum == 5 ? 0u : 2u);
        memory_.write<uint32_t>(siginfo_cell_ + kSiAddr, fault_addr);
    }

    static uint64_t said = 0;
    if (++said <= 8) {
        NSLog(@"ios32: signal %d at %#x touching %#x goes to the guest's own "
              @"handler at %#x%s", signum, fault_pc, fault_addr, h.fn,
              (h.flags & 0x40) ? " with a siginfo" : "");
    }
    signals_delivered_.fetch_add(1, std::memory_order_relaxed);

    // And a ucontext, because the third argument is not decoration: the first
    // thing a handler may do with it is read uc_mcontext, twenty-eight bytes
    // in, and a null there is a fault inside the handler, touching 0x1c --
    // which is that offset exactly.
    //
    // What is filled is what a handler can act on: the fault address twice
    // over -- si_addr and far -- the register file and the CPSR as they were
    // at the instruction, and the floating point's registers and FPSCR. The
    // alternate stack is left zero because there is not one, which is the
    // honest answer rather than a made-up range.
    //
    // And read back where the handler returns (returnFromGuestSignal): the
    // registers, the pc, the CPSR's flags and the floating point's registers
    // are the context's. A handler that edits them to resume somewhere else --
    // how a runtime turns a null dereference into an exception, and how one
    // steps over an instruction the processor refused -- goes on from there.
    if (!ucontext_cell_) {
        ucontext_cell_ = allocGuest(kUContextSize + kMContextSize);
    }
    uint32_t ucontext = 0;
    if (ucontext_cell_) {
        ucontext = ucontext_cell_;
        // The exception state as the device's kernel fills it: the exception
        // number nought, the fault status the processor's, and the address
        // it was bad at. The status is ARMv7's short-descriptor FSR: a
        // translation fault on a page (7) for an address in the process's
        // half that nothing maps -- the null page among them, which the host
        // may map but no guest reads (see setNullPageFaults) -- and a
        // permission fault on one (0xf) for a page that is mapped and refused
        // the access and for the kernel's half (0x80000000 up), with WnR
        // (0x800) for a store. An iPhone 5 said 7 reading 0x10, 0xf reading
        // 0xe0000000 and 0x80f writing its code. Of BKPT it said 2, a debug
        // event; of an undefined instruction the state is whatever the
        // thread's last abort left, which nothing here keeps, and is nought.
        uint32_t status = 0, at = 0;
        if (fault) {
            bool store = false;
            if (faulted) {
                switch (faulted->op) {
                    case OP_STR: case OP_STRB: case OP_STRH: case OP_STRD: case OP_STM:
                    case OP_STREX: case OP_STREXB: case OP_STREXH: case OP_STREXD:
                    case OP_VSTR: case OP_VSTM: case OP_VN_ST1: case OP_VN_ST1_LANE:
                    case OP_VN_STN: case OP_VN_STN_LANE: case OP_SWP: case OP_SWPB:
                        store = true;
                        break;
                    default: break;
                }
            }
            const bool refused = fault_addr >= 0x80000000u ||
                                 (fault_addr >= 0x1000u && memory_.isMapped(fault_addr));
            const uint32_t fsr = (refused ? 0xfu : 0x7u) | (store ? 0x800u : 0u);
            status = fsr;
            at = fault_addr;
        } else if (faulted && faulted->op == OP_BKPT) {
            status = 0x2u;
        }
        const bool thumb = faulted && (faulted->flags & IF_THUMB);
        writeSignalContext(ucontext, cpu, fault_pc, thumb, status, at);
    }

    // r0 is the number, and with SA_SIGINFO r1 and r2 are the siginfo and the
    // context.
    cpu.r[0] = static_cast<uint32_t>(signum);
    if (h.flags & 0x40) {
        cpu.r[1] = siginfo_cell_;
        cpu.r[2] = ucontext;
    }
    // A trap of its own, which is sigreturn. Many handlers this is for leave
    // by siglongjmp and never return; Mono's does return, having written its
    // exception path into the context, and is resumed there, and so is one
    // that steps over an instruction the processor refused. A handler that
    // returns without moving the pc is the one-shot it always was: see
    // returnFromGuestSignal.
    signal_fault_pc_ = fault_pc;
    cpu.lr() = ucontext ? loader_.trapForSymbol("__ios32_sigreturn") : 0;
    // The low bit is the ABI's mode marker, and the handler is entered in the
    // set it names, as a call through the pointer would be: a handler is a
    // function reached only through the pointer sigaction was handed, which
    // the image's map may have only guessed at, or which the guest made
    // outside an image and is lowered where it arrives.
    interpreter.enterByPointer(h.fn);
    in_signal_handler_ = signum;
    return true;
}

uint32_t ObjCBridge::returnFromGuestSignal(CpuState& cpu, GuestMemory& memory) {
    constexpr uint32_t kUcMContext = 28, kMcThread = 12, kMcVfp = 80;
    const uint32_t uc = ucontext_cell_;
    if (!uc || memory.regionEnd(uc) < static_cast<uint64_t>(uc) + 32) return 0;
    const uint32_t mc = memory.read<uint32_t>(uc + kUcMContext);
    if (!mc || memory.regionEnd(mc) < static_cast<uint64_t>(mc) + kMcVfp + 64 * 4) return 0;
    const uint32_t pc = memory.read<uint32_t>(mc + kMcThread + 15 * 4);
    in_signal_handler_ = 0;
    if ((pc & ~1u) == (signal_fault_pc_ & ~1u)) return 0;
    for (int i = 0; i < 13; ++i) cpu.r[i] = memory.read<uint32_t>(mc + kMcThread + i * 4);
    cpu.sp() = memory.read<uint32_t>(mc + kMcThread + 13 * 4);
    cpu.lr() = memory.read<uint32_t>(mc + kMcThread + 14 * 4);
    // The CPSR's flags, Q and GE, as sigreturn puts them back on a device: the
    // handler's own arithmetic leaves none of its flags in what it returns to.
    // The T bit is the record's at the pc, and the mode is user's.
    constexpr uint32_t kCpsrQ = 0x08000000u;
    const uint32_t cpsr = memory.read<uint32_t>(mc + kMcThread + 16 * 4);
    cpu.n = (cpsr >> 31) & 1;
    cpu.z = (cpsr >> 30) & 1;
    cpu.c = (cpsr >> 29) & 1;
    cpu.v = (cpsr >> 28) & 1;
    cpu.ge = (cpu.ge & ~(kCpsrQ | 0xFu)) | (cpsr & kCpsrQ) | ((cpsr >> 16) & 0xFu);
    // And the floating point's registers. FPSCR is not written back: its mode
    // is the host's FPCR's while the guest runs (ios32/fp_mode.h), and a
    // handler that changes it is not honoured.
    for (int i = 0; i < 32; ++i) {
        cpu.d[i] = memory.read<uint32_t>(mc + kMcVfp + i * 8) |
                   (static_cast<uint64_t>(memory.read<uint32_t>(mc + kMcVfp + i * 8 + 4)) << 32);
    }
    // The pc, with the set the CPSR's T bit names in bit 0, as a pointer has
    // it: the caller enters it so.
    return (pc & ~1u) | ((cpsr >> 5) & 1u);
}

bool ObjCBridge::guardFaultHook(Interpreter& interpreter, GuardFault* fault) {
    ObjCBridge* b = g_bridge;
    return b && b->raiseGuardFault(interpreter, fault);
}

bool ObjCBridge::raiseGuardFault(Interpreter& interpreter, GuardFault* fault) {
    MachExceptions& exceptions = libc_.machExceptions();
    // One load for the guest that set no port, which is nearly all of them
    // and every fault any of them has ever taken.
    if (!exceptions.armed() || shut_down_ || died_ ||
        stop_threads_.load(std::memory_order_relaxed)) {
        return false;
    }
    // And one more for the guest that has a port and faults for its own
    // reasons -- a runtime's null checks are loads it expects to fault, by the
    // thousand -- before the bridge is asked for anything.
    if (!memory_.isClosed(fault->addr)) return false;
    CpuState& cpu = interpreter.cpu();
    uint64_t id = 0;
    uint32_t port_name = 0, thread_name = 0;
    {
        BridgeSection section(*this);
        // Only the guest's own guard: a wild pointer is not something its
        // handler was written to be asked about.
        if (!libc_.closedByGuest(fault->addr)) return false;
        const uint32_t context = machThreadSelf();
        const MachExceptions::Port port = exceptions.portFor(context);
        if (!port.raises()) return false;
        MachExceptions::Registers regs;
        for (int i = 0; i < 16; ++i) regs.r[i] = cpu.r[i];
        regs.n = cpu.n;
        regs.z = cpu.z;
        regs.c = cpu.c;
        regs.v = cpu.v;
        regs.thumb = fault->thumb;
        // The name mach_thread_self gives this context, because that is the
        // name its handler was registered under and looks it up by.
        thread_name = machThreadsHonest() ? context : MachExceptions::kOneThreadName;
        port_name = port.port;
        id = exceptions.raise(port_name, thread_name, fault->addr, fault->write, regs);
    }
    static std::atomic<uint32_t> said{0};
    const bool say = said.fetch_add(1, std::memory_order_relaxed) < 8;
    if (say) {
        NSLog(@"ios32: a fault at %#x touching %#x, in a page the guest closed, is "
              @"raised on its EXC_BAD_ACCESS port %#x for thread %#x",
              fault->pc, fault->addr, port_name, thread_name);
    }
    // The receiver is parked on its trap and re-tests it when woken. Under
    // the park's own mutex, so the wake cannot fall between its test and its
    // wait.
    {
        std::lock_guard<std::mutex> lk(park_mutex_);
        wakeParkedThreads();
    }
    // With nothing held: the handler needs the bridge for every call it
    // answers with. Bounded, because a handler that died or never receives
    // must cost this context its fault and not the launcher its main thread.
    constexpr double kLongestWait = 10.0;
    const int held = leaveBridgeForGuestRun();
    MachExceptions::Registers next;
    MachExceptions::Outcome outcome = MachExceptions::Outcome::Waiting;
    const double until = CFAbsoluteTimeGetCurrent() + kLongestWait;
    while (outcome == MachExceptions::Outcome::Waiting) {
        if (stop_threads_.load(std::memory_order_relaxed) ||
            CFAbsoluteTimeGetCurrent() >= until) {
            break;
        }
        outcome = exceptions.wait(id, 0.05, &next);
    }
    enterBridgeAfterGuestRun(held);
    if (outcome != MachExceptions::Outcome::Resume) {
        exceptions.abandon(id);
        NSLog(@"ios32: the fault at %#x touching %#x was %s by the guest's exception "
              @"handler; it stands",
              fault->pc, fault->addr,
              outcome == MachExceptions::Outcome::Refused ? "refused" : "not answered");
        return false;
    }
    for (int i = 0; i < 16; ++i) cpu.r[i] = next.r[i];
    cpu.n = next.n;
    cpu.z = next.z;
    cpu.c = next.c;
    cpu.v = next.v;
    fault->pc = next.r[15];
    fault->thumb = next.thumb;
    guard_faults_answered_.fetch_add(1, std::memory_order_relaxed);
    if (say) {
        NSLog(@"ios32: ...and its handler sent the thread on at %#x with r0 %#x",
              fault->pc, cpu.r[0]);
    }
    return true;
}

void ObjCBridge::noteOffMainCall(const char* selector) {
    ++off_main_calls_;
    // The first few by name and then never again: an app that registers one
    // observer on a background queue does it thousands of times, and the name
    // is the same every time.
    if (off_main_calls_ <= 8) {
        NSLog(@"ios32: %s on a thread of its own", selector);
    }
}

// What the receiver's classes answer `cmd` with now, for a call that entered
// `mine` and then waited for the turn -- or nullptr where `mine` is still
// what one of them answers, which is the call as it was made. Every class on
// the way up is asked, not only the receiver's own: a send to super, or to an
// alias that holds a method's old body, enters a trampoline the receiver's
// class does not answer with and one above it does. Nor an answer that is no
// answer -- no method, or the forwarder -- which is left to the guest's
// method as before. See the waited-for case in trampolineCall.
void* movedWhileWaiting(const void* self_v, const void* cmd_v, const void* mine_v) {
    id self_obj = (id)self_v;
    SEL cmd = (SEL)cmd_v;
    IMP mine = (IMP)mine_v;
    if (!self_obj || !cmd || !mine) return nullptr;
    Class cls = object_getClass(self_obj);
    for (Class k = cls; k; k = class_getSuperclass(k)) {
        Method m = class_getInstanceMethod(k, cmd);
        if (!m) break;
        if (method_getImplementation(m) == mine) return nullptr;
    }
    Method m = cls ? class_getInstanceMethod(cls, cmd) : nullptr;
    IMP now = m ? method_getImplementation(m) : nullptr;
    static void* const forwarder = dlsym(RTLD_DEFAULT, "_objc_msgForward");
    if (!now || now == mine || (void*)now == forwarder) return nullptr;
    return (void*)now;
}

void ObjCBridge::noteMovedWhileWaiting(const char* selector, const char* sent) {
    ++moved_while_waiting_;
    if (moved_while_waiting_ <= 4) {
        NSLog(@"ios32: -%s waited for the turn and the class no longer answers -%s with "
              @"it; answered by what it answers now",
              selector, sent);
    }
}

void ObjCBridge::noteDeclinedCall(const char* selector) {
    const bool off_main = ![NSThread isMainThread];
    ++(off_main ? off_main_declined_ : main_declined_);
    // Always a line: it is a callback the guest did not receive. Which thread
    // was refused is half the answer and what is holding the guest is the
    // other half -- and the holder's own line is printed only for the first
    // eight, so by the time a decline matters it has long stopped saying.
    // No holder recorded is not "nobody": the launch path and the run loop
    // take the turn without going through a trampoline at all, so this is what
    // a decline against the main context's own run looks like. Said as such
    // rather than with an age, which would be measured from an epoch.
    const char* holder = turn_holder_.load(std::memory_order_relaxed);
    const char* side = off_main ? "a thread of its own" : "the main thread";
    if (holder) {
        NSLog(@"ios32: %s declined on %s; %s has had the guest %.1f s",
              selector, side, holder,
              CFAbsoluteTimeGetCurrent() -
                  turn_held_since_.load(std::memory_order_relaxed));
    } else {
        NSLog(@"ios32: %s declined on %s; the guest is inside a call of its own",
              selector, side);
    }
}

#if TARGET_OS_IPHONE
namespace {

// The layer a player is being shown through, wherever in the tree it was put.
AVPlayerLayer* layerShowing(CALayer* root, id player) {
    if ([root isKindOfClass:[AVPlayerLayer class]] &&
        ((AVPlayerLayer*)root).player == player)
        return (AVPlayerLayer*)root;
    for (CALayer* sub in root.sublayers) {
        if (AVPlayerLayer* found = layerShowing(sub, player)) return found;
    }
    return nil;
}

}  // namespace
#endif

// Which traps the guest has taken since the last heartbeat, by name.
//
// The heartbeat could already say that the guest was looping and how many
// steps it had run; what it could never say is what it was *doing*, and on a
// device there is no way to turn IOS32_SYMHIST on. So the first heartbeat that
// finds the guest stuck arms the counting and says so, and every one after it
// names the top few. A guest can spend forty-eight seconds between its launch
// and its title screen at a hundred and thirty thousand guest steps a second,
// with millions of bridge calls inside one guest call, while every trap this
// side has priced is tens of nanoseconds -- so the arithmetic does not close,
// and the name is the missing term.
void ObjCBridge::reportTrapsSinceLast() const {
    if (!counting_traps_.load(std::memory_order_relaxed)) {
        counting_traps_.store(true, std::memory_order_relaxed);
        NSLog(@"ios32:   counting traps by name from here; the next heartbeat "
              @"will say which");
        return;
    }
    std::vector<std::pair<uint64_t, uint32_t>> by_delta;
    uint64_t total = 0;
    for (uint32_t i = 0; i < sym_hits_.size(); ++i) {
        const uint64_t now = sym_hits_[i].load(std::memory_order_relaxed);
        const uint64_t was = i < sym_hits_last_.size() ? sym_hits_last_[i] : 0;
        if (i < sym_hits_last_.size()) sym_hits_last_[i] = now;
        if (now <= was) continue;
        by_delta.emplace_back(now - was, i);
        total += now - was;
    }
    if (!total) {
        NSLog(@"ios32:   and it took no traps at all since the last heartbeat, "
              @"so it is not in the bridge");
        return;
    }
    std::sort(by_delta.rbegin(), by_delta.rend());
    std::string top;
    for (size_t i = 0; i < by_delta.size() && i < 6; ++i) {
        char one[128];
        snprintf(one, sizeof one, "%s%s %llu (%.0f%%)", i ? ", " : "",
                 loader_.imports()[by_delta[i].second].symbol.c_str(),
                 (unsigned long long)by_delta[i].first,
                 100.0 * by_delta[i].first / total);
        top += one;
    }
    NSLog(@"ios32:   %llu traps since the last heartbeat over %zu symbols: %s",
          (unsigned long long)total, by_delta.size(), top.c_str());
}

void ObjCBridge::reportSymbolHistogram() const {
    static const size_t want = [] {
        const char* v = getenv("IOS32_SYMHIST");
        return v ? strtoul(v, nullptr, 0) : 0u;
    }();
    if (!want || sym_hits_.empty()) return;
    std::vector<std::pair<uint64_t, uint32_t>> by_count;
    uint64_t total = 0;
    for (uint32_t i = 0; i < sym_hits_.size(); ++i) {
        const uint64_t n = sym_hits_[i].load(std::memory_order_relaxed);
        if (!n) continue;
        by_count.emplace_back(n, i);
        total += n;
    }
    std::sort(by_count.rbegin(), by_count.rend());
    NSLog(@"ios32: %llu traps over %zu distinct symbols; the top %zu:",
          (unsigned long long)total, by_count.size(), std::min(want, by_count.size()));
    uint64_t running = 0;
    for (size_t i = 0; i < by_count.size() && i < want; ++i) {
        running += by_count[i].first;
        NSLog(@"ios32:   %8llu  %5.1f%%  cum %5.1f%%  %s",
              (unsigned long long)by_count[i].first,
              100.0 * by_count[i].first / (double)total,
              100.0 * running / (double)total,
              loader_.imports()[by_count[i].second].symbol.c_str());
    }
}
