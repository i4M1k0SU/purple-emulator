// Part of core/src/bridge/objc_bridge.mm: the guest's run loop turned by hand, modal changes, and its controllers and windows fitted to the launcher's chrome.
bool ObjCBridge::releaseGuestCode() {
    // Only for a session that has been stood down, because what makes any of
    // this safe is the refusals shutdown() arms.
    if (!shut_down_) return false;
    // Under the turn, which is the one thing in this design that says no other
    // context is between two guest instructions. Bounded rather than waited
    // out: a framework's thread part way through a guest call must not be able
    // to hold the launcher up, and a refusal here costs one image where a
    // wrong answer costs the process.
    GuestTurn turn(*this, 2.0);
    if (!turn.held()) return false;
    // And the bridge, which the turn stopped being. img_ and session_live_ are
    // read by every trap, and depth_ below is only stable to read while
    // nothing can be entering or leaving a callback.
    BridgeSection section(*this);
    // The turn is not the whole of the test. A call that entered callGuest
    // before shut_down_ was set got past the refusal, and if it then lent its
    // turn across a blocking send -- which is what a thread whose body is a
    // run loop does on every iteration; see regainGuestTurn -- it does not
    // hold the mutex either, so the turn above can be granted while it is
    // still inside the guest's code. depth_ counts a native -> guest call from
    // entry to return whether the turn is lent meanwhile or not, so zero is
    // the answer to "is anything in there", and it is only stable to read
    // while the turn is held.
    if (depth_ != 0) {
        // Said, slice by slice, because "a guest call is still in flight" is
        // the line that stood alone in a phone's log while a held-back
        // session's image kept the next app from being mapped. Which call,
        // on which thread, entered where and how long ago is what says
        // whether it is ever coming back.
        const double now = CFAbsoluteTimeGetCurrent();
        for (uint32_t i = 0; i < kCallStackDepth; ++i) {
            if (!(call_slots_ & (uint64_t(1) << i)) || !slot_use_[i].entry) continue;
            const SlotUse& use = slot_use_[i];
            NSLog(@"ios32:   still in the guest: slice %u, entered %#x on %s "
                  @"thread %llu %.1f s ago%s%s",
                  i, use.entry, use.main ? "the main" : "a",
                  (unsigned long long)use.thread, now - use.since,
                  use.holder ? ", the turn last taken by " : "",
                  use.holder ? use.holder : "");
        }
        return false;
    }
    // Both cleared rather than merely abandoned, so that anything which does
    // reach callGuest afterwards is turned away by a second, independent test
    // and not by the freed memory behind these. createThread asks the same
    // question of img_ for the same reason.
    //
    // The second one is session_live_ and not `current_`: clearing this
    // thread's own slot would say nothing about the framework thread that is
    // about to call in, which is the caller the refusal is for.
    img_ = nullptr;
    session_live_.store(false, std::memory_order_relaxed);
    // And the guest heap's books, on the same test and for the same reason as
    // the image: only guest code reads them, and none can run now. They are
    // host memory -- a node for every block still out and every block held
    // back -- and the bridge that owns them is kept for the life of the
    // process, so without this every session left them behind for good.
    //
    // What that costs is a launch. An image has to be one run of address space,
    // and on the phone a large one, the sixth session of its process, stopped
    // at "boot: opening image": over the five sessions before it the launcher's
    // host heap had gone from 17 to 335 MB with nothing to give any of it back.
    // One session of a guest can leave some 219,000 entries here -- twelve
    // megabytes of host heap on the simulator. The address space itself is
    // ImageRoom's; see image.cpp.
    const size_t forgot = libc_.heap().forgetBlocks();
    if (forgot) {
        NSLog(@"ios32: gave back the books of %zu guest heap blocks the "
              @"session left", forgot);
    }
    return true;
}

namespace {
// What CoreFoundation's own CFRunLoopRun asks for, and the interval above
// which it does not time a run at all (TIMER_INTERVAL_LIMIT in CFRunLoop.c).
// See ListedGuestLoop for why that matters.
constexpr CFTimeInterval kCFUntimed = 1.0e10;
constexpr CFTimeInterval kCFUntimedAbove = 504911232.0;
}  // namespace

bool ObjCBridge::guestLoopPasses() {
    static const bool on = [] {
        const char* v = getenv("IOS32_RUNLOOP_PASSES");
        return v && v[0] == '1';
    }();
    return on;
}

bool ObjCBridge::sourceLoopWords() {
    static const bool on = [] {
        const char* v = getenv("IOS32_SOURCE_LOOP");
        return !(v && v[0] == '0');
    }();
    return on;
}

// A run loop guest code turns on a thread of its own, turned here rather than
// by NSRunLoop, so that the end of the session can stop it.
//
// -[NSRunLoop run] does not come back while its loop has a source, and
// CFRunLoopStop does not end it either: it is -runMode:beforeDate: asked again
// for as long as that answers YES, and a stop ends one of those, not the run.
// A thread whose body is that send therefore never leaves the guest -- and a
// session with a call still inside it keeps its image mapped for the life of
// the process. Google Analytics' GAIThread is one, whose -threadMain: is `for
// (;;) { @autoreleasepool { [[NSRunLoop currentRunLoop] run]; } }`: sampled
// after the stop, it is parked in mach_msg under -[NSRunLoop run], and on the
// phone a 180 MB image still mapped that way left the next app's mmap of its
// own with "Cannot allocate memory". AFNetworking's network thread is the same
// send, and so is half the SDKs of the era.
//
// So the four sends that turn a loop are turned the way Foundation turns them
// -- CFRunLoopRunInMode in the mode asked for, coming back after a source --
// with the loop listed where shutdown() can stop it. A wait with a date the
// guest gave is made in passes of at most a second. One without -- -run, a
// date in the distant future -- is made in one call CoreFoundation is not
// asked to time, as the device makes it, and the one stop a list cannot
// deliver reaches it through the listing's observer: CF records a stop only
// on a loop that is running, so one sent between the test below and the run
// after it is lost. See ListedGuestLoop for both halves of that.
//
// Only off the main thread. The main thread's loop is the launcher's, and the
// nested turns a guest takes on it are noteNestedMainTurn's business; it is
// also the thread that runs the stop.
bool ObjCBridge::turnGuestRunLoop(void* receiver_ptr, const char* sel,
                                  const std::vector<uint64_t>& storage,
                                  void* ret) {
    const bool run = strcmp(sel, "run") == 0;
    const bool until = strcmp(sel, "runUntilDate:") == 0;
    const bool once = strcmp(sel, "runMode:beforeDate:") == 0;
    const bool accept = strcmp(sel, "acceptInputForMode:beforeDate:") == 0;
    if (!run && !until && !once && !accept) return false;
    if (pthread_main_np()) return false;
    id receiver = (__bridge id)receiver_ptr;
    // A guest class may have a -run of its own; asked natively, as
    // sendBlocksOutsideTheGuest asks it.
    if (![receiver isKindOfClass:[NSRunLoop class]]) return false;
    // And only the calling thread's own loop, which is the only one NSRunLoop
    // turns either: it answers NO for any other without running anything.
    CFRunLoopRef loop = [(NSRunLoop*)receiver getCFRunLoop];
    if (loop != CFRunLoopGetCurrent()) return false;
    CFStringRef mode = kCFRunLoopDefaultMode;
    CFAbsoluteTime limit = [[NSDate distantFuture] timeIntervalSinceReferenceDate];
    if (until || once || accept) {
        // A nil date or mode is left to NSRunLoop, whose answer to it is the
        // one the guest saw on the device.
        const size_t at = until ? 2 : 3;
        if (storage.size() <= at || !storage[at]) return false;
        limit = [(NSDate*)(void*)storage[at] timeIntervalSinceReferenceDate];
    }
    if (once || accept) {
        if (!storage[2]) return false;
        mode = (CFStringRef)(void*)storage[2];
    }
    // Listed for as long as it is turned, and off the list on every way out,
    // a raise from a source's callout among them: msgSend catches what
    // Foundation throws, and a loop left listed would be stopped -- and
    // retained -- for the rest of the session.
    const ListedGuestLoop listed(*this, loop, mode, nullptr);
    if (!listed.listed()) {
        // The session is over: the loop is not turned at all, and the
        // guest's next trap ends the call it is in. A YES, for the one send
        // that answers, because NO says the loop had nothing to run and a
        // guest that believes that asks again at once.
        if (once) *static_cast<uint64_t*>(ret) = 1;
        return true;
    }
    // One -runMode:beforeDate:, in passes. Comes back on what ends the real
    // one -- a source handled, a stop, nothing left to run, the guest's own
    // date -- and on the session's stop.
    auto turnOnce = [&](CFStringRef in, CFAbsoluteTime before) -> SInt32 {
        for (;;) {
            if (guest_loops_stopped_.load(std::memory_order_acquire)) {
                return kCFRunLoopRunStopped;
            }
            const CFTimeInterval left = before - CFAbsoluteTimeGetCurrent();
            // A date CoreFoundation would not time is not timed here either,
            // so that the loop is let go when its thread is.
            const bool untimed = left > kCFUntimedAbove && !guestLoopPasses();
            // A date already past is still one pass that waits for nothing,
            // which is what NSRunLoop makes of it too.
            const CFTimeInterval pass = untimed ? kCFUntimed : left > 1.0 ? 1.0 : left;
            SInt32 r;
            @autoreleasepool {
                r = CFRunLoopRunInMode(in, pass, true);
            }
            if (r != kCFRunLoopRunTimedOut || left <= 1.0) return r;
        }
    };
    if (run || until) {
        // -run and -runUntilDate: are -runMode:beforeDate: in the default
        // mode, asked again for as long as it answers YES -- and, for the
        // second, until the date. A stop the guest sends itself ends one pass
        // and not the run, there as here.
        for (;;) {
            const SInt32 r = turnOnce(kCFRunLoopDefaultMode, limit);
            if (r == kCFRunLoopRunFinished) break;
            if (guest_loops_stopped_.load(std::memory_order_acquire)) break;
            if (until && CFAbsoluteTimeGetCurrent() >= limit) break;
        }
    } else {
        const SInt32 r = turnOnce(mode, limit);
        if (once) *static_cast<uint64_t*>(ret) = r != kCFRunLoopRunFinished;
    }
    return true;
}

// A condition guest code waits on from a thread of its own, waited on here in
// passes so that the end of the session can end the wait.
//
// -[NSCondition wait] comes back when somebody signals, and at the end of a
// session nobody will: the guest object that would have is being taken apart.
// The thread then sits in pthread_cond_wait for the life of the process, and
// stopHostedThreads, which joins every hosted thread, sits with it: the
// launcher's own stop, sampled in std::thread::join under -[Ios32Runtime stop]
// with the thread in -[NSCondition wait].
//
// So the wait is -waitUntilDate: in passes of at most half a second, going on
// for as long as the guest asked and the session lasts. A signal ends it as it
// would have ended the real one; a pass that times out is waited again, not
// reported, so a guest that waits once without a predicate loop -- the era
// wrote plenty -- still sees one return per signal. When the session ends the
// wait returns, and msgSend's "the session ended while this send waited"
// abandons the call before any of the guest runs again.
//
// On the main thread as well, in shorter passes, running between them the UI
// sends a guest thread has handed the main thread. A worker of this era made
// those on its own thread and never needed the main one; here each is remade
// on the main thread (see runOnMainThread), so a main thread parked in
// pthread_cond_wait for the worker is a main thread the worker is waiting
// for. A guest whose -applicationWillTerminate: waits on its game thread's
// condition, while the game thread's last UI send waits for the main thread,
// hangs there.
bool ObjCBridge::waitOnMainServingHops(void* receiver_ptr, const char* sel,
                                       const std::vector<uint64_t>& storage) {
    id receiver = (__bridge id)receiver_ptr;
    const NSTimeInterval pass = 0.01;
    if (strcmp(sel, "lock") == 0 &&
        ([receiver isKindOfClass:[NSLock class]] ||
         [receiver isKindOfClass:[NSRecursiveLock class]] ||
         [receiver isKindOfClass:[NSConditionLock class]])) {
        while (![(NSLock*)receiver lockBeforeDate:[NSDate dateWithTimeIntervalSinceNow:pass]] &&
               !goodbyeOverran())
            runPendingMainHops();
        return true;
    }
    if (strcmp(sel, "lockWhenCondition:") == 0 &&
        [receiver isKindOfClass:[NSConditionLock class]] && storage.size() > 2) {
        const NSInteger want = static_cast<NSInteger>(storage[2]);
        while (![(NSConditionLock*)receiver
                   lockWhenCondition:want
                          beforeDate:[NSDate dateWithTimeIntervalSinceNow:pass]] &&
               !goodbyeOverran())
            runPendingMainHops();
        return true;
    }
    if (strcmp(sel, "waitUntilFinished") == 0 && [receiver isKindOfClass:[NSOperation class]]) {
        while (!((NSOperation*)receiver).isFinished && !goodbyeOverran()) {
            runPendingMainHops();
            usleep(static_cast<useconds_t>(pass * 1e6));
        }
        return true;
    }
    // The two in one: added here without the wait, and waited for as above.
    // The array holds its operations for as long as the send lasts.
    if (strcmp(sel, "addOperations:waitUntilFinished:") == 0 && storage.size() > 3 &&
        (storage[3] & 0xff) && [receiver isKindOfClass:[NSOperationQueue class]]) {
        NSArray* const added = (NSArray*)(void*)storage[2];
        [(NSOperationQueue*)receiver addOperations:added waitUntilFinished:NO];
        for (NSOperation* op in added) {
            while (!op.isFinished && !goodbyeOverran()) {
                runPendingMainHops();
                usleep(static_cast<useconds_t>(pass * 1e6));
            }
        }
        return true;
    }
    if (strcmp(sel, "waitUntilAllOperationsAreFinished") == 0 &&
        [receiver isKindOfClass:[NSOperationQueue class]]) {
        while (((NSOperationQueue*)receiver).operationCount > 0 && !goodbyeOverran()) {
            runPendingMainHops();
            usleep(static_cast<useconds_t>(pass * 1e6));
        }
        return true;
    }
    return false;
}

// +[NSThread sleepForTimeInterval:] and +sleepUntilDate: sent by the main
// context, slept here in passes with the main hops run between them.
//
// A sleep is the wait with nothing to wait on, and a guest's main thread takes
// one for the same reason it takes the others: a loop that polls a flag a
// worker sets, a nap between looks. The send already lends the turn and the
// bridge (see sendBlocksOutsideTheGuest), so the worker runs; what it cannot
// do is put anything on the screen, because each UI send it makes is remade
// on the main thread and the main thread is inside Foundation's sleep, which
// drains nothing. A guest's launch can poll that way while its loader thread
// builds the first screen: every send the loader made then waited out
// kMainHopGiveUp and was then made on the loader's own thread.
//
// Answers false for anything that is not that, and the send is then made as
// it stands: a sleep on a thread of the guest's own, a date that is not
// one. A sleep of nothing still runs what is pending, once: a poll
// written with an interval of zero is still a poll. The libc sleeps need
// nothing of this -- on the main context they pump on the way in, the pump
// runs the hops first, and a hop listed while one waits ends it; see
// pumpDuringGuestWait and waitOutMainSleep.
// IOS32_MAIN_SLEEP_HOPS=0 leaves the sleep to Foundation, for the arm of
// `m32run --mainhops` that has to see the send wait.
bool ObjCBridge::sleepOnMainServingHops(void* receiver_ptr, const char* sel,
                                        const double* interval, void* date_ptr) {
    if (current_thread_ || !pthread_main_np()) return false;
    if ((__bridge id)receiver_ptr != (id)[NSThread class]) return false;
    static const bool on = [] {
        const char* v = getenv("IOS32_MAIN_SLEEP_HOPS");
        return !(v && v[0] == '0');
    }();
    if (!on) return false;
    double seconds = 0.0;
    if (strcmp(sel, "sleepForTimeInterval:") == 0) {
        if (!interval) return false;
        seconds = *interval;
    } else if (strcmp(sel, "sleepUntilDate:") == 0) {
        // A nil date, or a thing that is not a date, is left to NSThread.
        // Asked of the object, which a date is safe to be: it is the
        // argument of a send about to be made, and a date is as often as
        // not a tagged pointer with no class to walk.
        if (!date_ptr || ![(__bridge id)date_ptr isKindOfClass:[NSDate class]]) return false;
        seconds = [(__bridge NSDate*)date_ptr timeIntervalSinceNow];
    } else {
        return false;
    }
    // Not `seconds < 0`: a NaN is nothing to sleep for either.
    if (!(seconds > 0.0)) seconds = 0.0;
    const NSTimeInterval pass = 0.01;
    const CFAbsoluteTime until = CFAbsoluteTimeGetCurrent() + seconds;
    for (;;) {
        if (!shut_down_) runPendingMainHops();
        const CFTimeInterval left = until - CFAbsoluteTimeGetCurrent();
        // The session's end and a goodbye out of time end it early, as they
        // end the waits above.
        if (left <= 0 || shut_down_ || goodbyeOverran()) break;
        usleep(static_cast<useconds_t>((left > pass ? pass : left) * 1e6));
    }
    return true;
}

// The signals a pass of the wait below can miss, kept for it.
//
// A wait cut into passes is a wait that leaves the condition's queue at the
// end of each pass and joins it again at the start of the next, and between
// the two it has to take the condition's lock back. The device's waiter never
// left the queue. So a signaller that holds the lock across the end of a pass
// -- and here it can hold it for a long time: its own -lock lent the turn, and
// once the lock is its own it waits for the turn back with the lock held --
// signals a queue with nobody in it. pthread_cond_signal wakes nobody, the
// pass answers "timed out", the wait is waited again, and that signal is gone:
//
//     main:    [a signal];  ...present...;  [b wait];
//     worker:  [a wait];    ...drawn...;    [b signal];
//
// is two threads in -wait for good after the first signal that fell there.
// With the main context's passes of a hundredth of a second and a lock held
// thirty milliseconds before the signal, every signal falls there.
//
// So each condition somebody is waiting on here has a count of those waiters
// and a count of the signals owed them. -signal owes one, to at most as many
// as are waiting, and -broadcast owes every waiter one; a waiter whose pass
// ended, signalled or timed out, takes one that is owed and returns. A signal
// with nobody waiting owes nothing, as the device's woke nobody, and one
// signal is one return: the waiter the framework did wake takes what was
// owed, so a second waiter finds nothing at the end of its pass.
//
// The two are counted where NSCondition takes them and not where the guest
// sends them, because a signal has more ways to arrive than a send of the
// guest's: -performSelector:onThread: with it, a timer whose target is the
// condition, an invocation. Each ends in the framework's method, and the
// first wait made here puts these two in front of it. They cost a condition
// nobody waits on here -- the frameworks' own -- one load of an atomic.
namespace {
struct OwedSignals {
    unsigned waiting = 0;
    unsigned owed = 0;
};
std::mutex g_owed_lock;
std::unordered_map<const void*, OwedSignals> g_owed;
std::atomic<unsigned> g_owed_waiters{0};
IMP g_condition_signal = nullptr;
IMP g_condition_broadcast = nullptr;

void oweConditionWaiters(const void* cond, bool all) {
    if (!g_owed_waiters.load(std::memory_order_acquire)) return;
    const std::lock_guard<std::mutex> lk(g_owed_lock);
    const auto it = g_owed.find(cond);
    if (it == g_owed.end()) return;
    if (all) it->second.owed = it->second.waiting;
    else if (it->second.owed < it->second.waiting) ++it->second.owed;
}
void countedConditionSignal(id self, SEL _cmd) {
    oweConditionWaiters((const void*)self, false);
    reinterpret_cast<void (*)(id, SEL)>(g_condition_signal)(self, _cmd);
}
void countedConditionBroadcast(id self, SEL _cmd) {
    oweConditionWaiters((const void*)self, true);
    reinterpret_cast<void (*)(id, SEL)>(g_condition_broadcast)(self, _cmd);
}
// IOS32_COND_OWED=0 counts nothing, and a signal that falls between two
// passes is lost again, for the arm of `m32run --condsignal` that has to see
// it lost.
bool conditionSignalsCounted() {
    static const bool on = [] {
        const char* v = getenv("IOS32_COND_OWED");
        if (v && v[0] == '0') return false;
        Method s = class_getInstanceMethod([NSCondition class], @selector(signal));
        Method b = class_getInstanceMethod([NSCondition class], @selector(broadcast));
        if (!s || !b) return false;
        g_condition_signal = method_getImplementation(s);
        g_condition_broadcast = method_getImplementation(b);
        method_setImplementation(s, (IMP)countedConditionSignal);
        method_setImplementation(b, (IMP)countedConditionBroadcast);
        return true;
    }();
    return on;
}
// One waiter, for the length of its wait. Made and unmade with the
// condition's lock held, as the guest holds it around a wait.
struct OwedWaiter {
    const void* const cond;
    const bool counted;
    explicit OwedWaiter(const void* c) : cond(c), counted(conditionSignalsCounted()) {
        if (!counted) return;
        const std::lock_guard<std::mutex> lk(g_owed_lock);
        ++g_owed[cond].waiting;
        g_owed_waiters.fetch_add(1, std::memory_order_release);
    }
    // Whether a signal was owed this waiter, which is then no longer owed.
    bool take() {
        if (!counted) return false;
        const std::lock_guard<std::mutex> lk(g_owed_lock);
        OwedSignals& o = g_owed[cond];
        if (!o.owed) return false;
        --o.owed;
        return true;
    }
    ~OwedWaiter() {
        if (!counted) return;
        const std::lock_guard<std::mutex> lk(g_owed_lock);
        g_owed_waiters.fetch_sub(1, std::memory_order_release);
        const auto it = g_owed.find(cond);
        if (it == g_owed.end()) return;
        // Nothing is owed to a waiter that has gone: a wait that ended at its
        // date, or with the session.
        if (--it->second.waiting == 0) g_owed.erase(it);
        else if (it->second.owed > it->second.waiting) it->second.owed = it->second.waiting;
    }
};
}  // namespace

bool ObjCBridge::waitGuestCondition(void* receiver_ptr, const char* sel,
                                    const std::vector<uint64_t>& storage,
                                    void* ret) {
    const bool main = pthread_main_np();
    // The main thread's other waits on a guest thread, for the same reason:
    // a lock, a condition lock and an operation each wait for a thread whose
    // UI sends are waiting for the main thread. Waited in passes with the
    // main hops run between them; what each answers is what the plain call
    // would have.
    if (main && waitOnMainServingHops(receiver_ptr, sel, storage)) return true;
    const bool forever = strcmp(sel, "wait") == 0;
    const bool until = strcmp(sel, "waitUntilDate:") == 0;
    if (!forever && !until) return false;
    id receiver = (__bridge id)receiver_ptr;
    // A guest class may have a -wait of its own; asked natively.
    if (![receiver isKindOfClass:[NSCondition class]]) return false;
    NSCondition* cond = (NSCondition*)receiver;
    CFAbsoluteTime limit = [[NSDate distantFuture] timeIntervalSinceReferenceDate];
    if (until) {
        // A nil date is left to NSCondition, whose answer is the device's.
        if (storage.size() <= 2 || !storage[2]) return false;
        limit = [(NSDate*)(void*)storage[2] timeIntervalSinceReferenceDate];
    }
    BOOL signalled = NO;
    OwedWaiter waiter((const void*)cond);
    const CFTimeInterval longest = main ? 0.01 : 0.5;
    for (;;) {
        if (guest_loops_stopped_.load(std::memory_order_acquire)) break;
        // And when the goodbye being told has spent its budget, which is
        // the same end one step earlier. A goodbye's own code is the guest's
        // and runs before the loops are stopped, so the test above never
        // came: a goodbye can ask a runner thread of the guest's to stop and
        // wait on the runner's condition until it has, the perform onto that
        // thread is declined once the session is closing, and the main thread
        // then waits on the condition for minutes. The send is then abandoned
        // on its way back, like one the session's end found waiting.
        if (goodbyeOverran()) break;
        const CFTimeInterval left = limit - CFAbsoluteTimeGetCurrent();
        if (until && left <= 0) break;
        const CFTimeInterval pass = left > longest ? longest : left;
        @autoreleasepool {
            signalled = [cond waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:pass]];
        }
        // A signal sent while this waiter was between two passes, or on its
        // way out of this one, was sent to nobody: taken here, with the lock
        // back. And a pass the framework did end with a signal takes what
        // that signal owed, so that nobody else returns for it.
        if (waiter.take()) signalled = YES;
        if (signalled) break;
        // With the condition's lock held, as -waitUntilDate: gives it back: a
        // signal the worker sends after its UI send has to take the lock, and
        // so waits for the next pass rather than arriving while nobody waits
        // -- and one sent with the lock held across the end of a pass is the
        // one counted above.
        if (main) runPendingMainHops();
    }
    if (until) *static_cast<uint64_t*>(ret) = signalled ? 1 : 0;
    return true;
}

// A loop on the list of those guest code is turning, and what the bridge keeps
// in it meanwhile.
//
// A run the device does not time is not timed here. It used to be: every turn
// was cut into passes of a second, CFRunLoopRunInMode(mode, 1.0, ...), so that
// a stop CoreFoundation dropped was only a second late. But a timed run is a
// dispatch timer CoreFoundation makes for it, which retains the loop and gives
// it back from its cancel handler -- on a queue of the system's, some time
// after the run has returned. One time in five, on a quiet host, that is after
// the thread has ended, and the loop is then deallocated on a worker thread
// while the thread that joined its owner goes on. The device's CFRunLoopRun
// asks for 1.0e10 seconds, which CF does not time at all (nothing above
// 504911232 is), so there the loop goes with its thread, before the join
// returns, and
//
//     pthread_join(sound_thread, NULL);
//     CFRunLoopTimerInvalidate(timer);    // the timer that was on its loop
//
// is sound. Here it was a timer invalidated while __CFRunLoopDeallocateTimers
// walked the mode's array of them: `fault at 0x0, outside the guest` from
// `m32run --runloops`, twice, under load. With nothing but CoreFoundation in
// the process -- a thread, a timer, one pass of a second, a stop, a join, the
// invalidate -- it is a fault or an NSArray out of bounds inside five hundred
// rounds, every time, and never in fifteen thousand with 1.0e10 for the
// second.
//
// What the passes were for is the session's stop, and an observer does that
// instead, in the mode being turned, for as long as the loop is listed. CF
// records a stop only on a loop that is running, and on the innermost of its
// runs, so stopGuestRunLoops misses a loop that is listed and not yet
// entered, and one that is inside a run a callout of its own made. The
// observer is called on the way in, and before the timers and before the wait
// of every time round, and once the session has ended it stops the run it is
// called from; a stop from there is one CF keeps.
//
// The other thing a pass had was an autorelease pool, emptied each second.
// Nothing replaces it, because nothing needs to: CoreFoundation runs each
// callout of a loop -- a timer's, a source's, a block's, an observer's -- in
// a pool of its own, so what one autoreleases is given back when it returns;
// `m32run --runloops` counts that under a run a second old. (It is also why
// the observer could not keep a pool for the run: one opened in an observer's
// callout is gone when the callout returns.)
//
// A wait with a date the guest gave is still timed by that date, as it is on
// the device. IOS32_RUNLOOP_PASSES=1 puts every turn back in passes of a
// second, without the observer.
ObjCBridge::ListedGuestLoop::ListedGuestLoop(ObjCBridge& bridge, const void* loop,
                                             const void* mode,
                                             std::atomic<bool>* stop_asked)
    : bridge_(bridge), loop_(loop), mode_(mode), stop_asked_(stop_asked) {
    {
        std::lock_guard<std::mutex> listing(bridge_.guest_loops_mu_);
        if (bridge_.guest_loops_stopped_.load(std::memory_order_relaxed)) return;
        CFRetain((CFRunLoopRef)loop_);
        bridge_.guest_loops_.push_back({loop_, stop_asked_});
        listed_ = true;
    }
    if (guestLoopPasses()) return;
    CFRunLoopObserverContext ctx{};
    ctx.info = &bridge_.guest_loops_stopped_;
    CFRunLoopObserverRef watch = CFRunLoopObserverCreate(
        nullptr, kCFRunLoopEntry | kCFRunLoopBeforeTimers | kCFRunLoopBeforeWaiting,
        true, 0,
        [](CFRunLoopObserverRef, CFRunLoopActivity, void* info) {
            // The run this is called from, which is the loop's innermost:
            // the one the session's own CFRunLoopStop was too early for, or
            // took a run inside it for.
            if (static_cast<std::atomic<bool>*>(info)->load(std::memory_order_acquire)) {
                CFRunLoopStop(CFRunLoopGetCurrent());
            }
        },
        &ctx);
    CFRunLoopAddObserver((CFRunLoopRef)loop_, watch, (CFStringRef)mode_);
    watch_ = watch;
}

ObjCBridge::ListedGuestLoop::~ListedGuestLoop() {
    if (!listed_) return;
    if (watch_) {
        // On the loop's own thread, as it was added, and so with no run of
        // this turn's still going.
        CFRunLoopRemoveObserver((CFRunLoopRef)loop_, (CFRunLoopObserverRef)watch_,
                                (CFStringRef)mode_);
        CFRelease((CFRunLoopObserverRef)watch_);
    }
    {
        std::lock_guard<std::mutex> listing(bridge_.guest_loops_mu_);
        // The newest entry that is this one: a loop can be listed twice, by a
        // turn taken from inside a callout of another, and the inner one is
        // the one that leaves first.
        auto& loops = bridge_.guest_loops_;
        for (size_t i = loops.size(); i-- > 0;) {
            if (loops[i].loop != loop_ || loops[i].stop_asked != stop_asked_) continue;
            loops.erase(loops.begin() + static_cast<ptrdiff_t>(i));
            break;
        }
    }
    CFRelease((CFRunLoopRef)loop_);
}

// CFRunLoopRun on a thread of the guest's own, which is the real one: it does
// not come back until somebody stops the loop or the loop has nothing left to
// run. CoreFoundation's own is
//
//     do { r = CFRunLoopRunSpecific(loop, default, 1.0e10, false); }
//     while (r != kCFRunLoopRunStopped && r != kCFRunLoopRunFinished);
//
// and a guest thread written against that calls it once. A guest's sound
// thread can put a sixtieth-of-a-second timer on its own loop, call this, and
// take itself apart when it returns: the timer released, the song freed, the
// player gone. Answered with one bounded turn, as the main thread's is, the
// thread was over ten milliseconds after it began, nothing emptied the queue
// of commands its timer was there to empty, and the main thread went round
// "the queue is full; sleep; try again" for the rest of the run.
//
// In the one call CoreFoundation's own makes, 1.0e10 seconds and so not timed,
// with the loop listed where shutdown() can stop it -- the same list, and the
// same reason, as turnGuestRunLoop above: a thread that never leaves this
// call is a session that never lets go of its image. See ListedGuestLoop for
// how the session's stop reaches a run nobody times, and for why it is not
// timed: a loop that has been through a timed run can outlive its thread.
//
// With IOS32_RUNLOOP_PASSES=1 it is passes of a second, as it was, and then
// the guest's own stop has to be written down, because a pass boundary is a
// place CoreFoundation does not have. CF records a stop only on a loop that is
// running, so a CFRunLoopStop that lands between one pass and the next is
// dropped -- and the guest that sent it goes on to pthread_join a thread that
// will now never come back. guestCFRunLoopStop sets `stop_asked` under the
// list's lock before it makes the real call, and it is read here after every
// pass; whichever of the two the stop reaches, the run ends. What a pass
// costs the guest besides is an exit observer and an entry observer a second,
// where the device ran neither until the end.
void ObjCBridge::turnGuestCFRunLoop() {
    CFRunLoopRef loop = CFRunLoopGetCurrent();
    std::atomic<bool> stop_asked{false};
    const ListedGuestLoop listed(*this, loop, kCFRunLoopDefaultMode, &stop_asked);
    // The session is over, and the loop is not turned at all.
    if (!listed.listed()) return;
    const CFTimeInterval pass = guestLoopPasses() ? 1.0 : kCFUntimed;
    for (;;) {
        SInt32 r;
        @autoreleasepool {
            r = CFRunLoopRunInMode(kCFRunLoopDefaultMode, pass, false);
        }
        if (r == kCFRunLoopRunStopped || r == kCFRunLoopRunFinished) break;
        if (stop_asked.load(std::memory_order_acquire)) break;
        if (guest_loops_stopped_.load(std::memory_order_acquire)) break;
    }
}

void ObjCBridge::guestCFRunLoopStop(const void* loop) {
    if (!loop) return;
    {
        std::lock_guard<std::mutex> listing(guest_loops_mu_);
        // The innermost turn of this loop, which is the one CoreFoundation
        // stops; and only where that is a CFRunLoopRun. A stop that reaches
        // -[NSRunLoop run] ends one pass of it and not the run, there as on
        // the device.
        for (size_t i = guest_loops_.size(); i-- > 0;) {
            if (guest_loops_[i].loop != loop) continue;
            if (guest_loops_[i].stop_asked) {
                guest_loops_[i].stop_asked->store(true, std::memory_order_release);
            }
            break;
        }
    }
    CFRunLoopStop((CFRunLoopRef)loop);
}

void ObjCBridge::stopGuestRunLoops() {
    std::lock_guard<std::mutex> listing(guest_loops_mu_);
    guest_loops_stopped_.store(true, std::memory_order_release);
    for (const TurnedLoop& turned : guest_loops_) CFRunLoopStop((CFRunLoopRef)turned.loop);
    if (!guest_loops_.empty()) {
        NSLog(@"ios32: stopped %zu run loop(s) guest code was turning on threads "
              @"of its own", guest_loops_.size());
    }
}

void ObjCBridge::noteNetworkWork(const char* sel_name, void* result) {
    if (!result) return;
    // Every way a guest of this era starts something CFNetwork will then run
    // without it. A connection, a session, and each of a session's tasks: all
    // three outlive the send that made them, all three go on calling a
    // delegate, and all three have to be stopped by name because the object
    // that would otherwise stop them is the guest.
    //
    // Matched on a prefix rather than a list of full selectors: the task
    // makers come in families -- dataTaskWith*, downloadTaskWith*,
    // uploadTaskWith*, streamTaskWith* -- and a family this misses is a
    // request that keeps running.
    static const char* const kStarts[] = {
        "connectionWithRequest:delegate:",
        "initWithRequest:delegate:",
        "initWithRequest:delegate:startImmediately:",
        "sessionWithConfiguration:",
        "sessionWithConfiguration:delegate:delegateQueue:",
    };
    bool arms = false;
    for (const char* maker : kStarts) arms = arms || strcmp(sel_name, maker) == 0;
    for (const char* family : {"dataTaskWith", "downloadTaskWith",
                               "uploadTaskWith", "streamTaskWith"}) {
        arms = arms || strncmp(sel_name, family, strlen(family)) == 0;
    }
    if (!arms) return;
    // Retained for the reason scheduled_sources_ retains: what comes back is
    // usually autoreleased and the guest owns it from here, so a raw pointer
    // is a pointer to whatever took its place.
    network_work_.push_back([(id)result retain]);
}

void ObjCBridge::noteScheduledSource(const char* sel_name, void* result) {
    if (!result) return;
    // Every way a 2012 app arms something that then runs without it. They all
    // answer `invalidate`, which is the whole of what the teardown needs.
    static const char* const kArming[] = {
        "displayLinkWithTarget:selector:",
        "scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:",
        "scheduledTimerWithTimeInterval:invocation:repeats:",
        "timerWithTimeInterval:target:selector:userInfo:repeats:",
        "timerWithTimeInterval:invocation:repeats:",
    };
    for (const char* maker : kArming) {
        if (strcmp(sel_name, maker) != 0) continue;
        // Retained, because what comes back is autoreleased and the guest owns
        // it from here on: it can release it whenever it likes, and usually
        // long before the session ends. A raw pointer here is a pointer to
        // whatever took the object's place.
        scheduled_sources_.push_back([(id)result retain]);
        return;
    }
}

// See the declaration.
bool aViewIsLaidOutOnItsSide(void* view, bool presented) {
#if TARGET_OS_IPHONE
    UIView* const v = (__bridge UIView*)view;
    if (!v || !CGAffineTransformIsIdentity(v.transform)) return false;
    std::vector<std::array<double, 6>> turns;
    for (UIView* sub in v.subviews) {
        const CGAffineTransform t = sub.transform;
        turns.push_back({t.a, t.b, t.c, t.d, sub.bounds.size.width, sub.bounds.size.height});
    }
    const CGSize has = v.bounds.size;
    return subviewsAreLaidOnTheirSide(reinterpret_cast<const double(*)[6]>(turns.data()), turns.size(),
                                      presented ? fmax(has.width, has.height) : fmin(has.width, has.height),
                                      hostInterfaceOrientation());
#else
    (void)view;
    (void)presented;
    return false;
#endif
}

// See the declaration.
void resizeKeepingWhatFits(void* view, double width, double height,
                           const std::function<void()>& resize) {
#if TARGET_OS_IPHONE
    auto is = [](CGSize a, double w, double h) {
        return fabs(a.width - w) < 0.5 && fabs(a.height - h) < 0.5;
    };
    UIView* const v = (__bridge UIView*)view;
    const UIViewAutoresizing follows =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    std::vector<std::pair<UIView*, UIViewAutoresizing>> kept;
    if (v && width > height && is(v.bounds.size, height, width)) {
        for (UIView* sub in v.subviews) {
            const UIViewAutoresizing mask = sub.autoresizingMask;
            if (!(mask & follows) || !CGAffineTransformIsIdentity(sub.transform) ||
                !is(sub.bounds.size, width, height))
                continue;
            kept.emplace_back([sub retain], mask);
            sub.autoresizingMask = UIViewAutoresizingNone;
        }
    }
    resize();
    for (const auto& [sub, mask] : kept) {
        sub.autoresizingMask = mask;
        NSLog(@"ios32: kept a guest's %s at %@, the shape %s it is in is given now",
              object_getClassName(sub), NSStringFromCGSize(sub.bounds.size),
              object_getClassName(v));
        [sub release];
    }
#else
    (void)view, (void)width, (void)height;
    resize();
#endif
}

#if TARGET_OS_IPHONE
namespace {

// The era's turn of a view that has the landscape's size already, in an upright
// window: the quarter rotation alone, over the part of the window a status bar
// leaves, which in LandscapeRight is along the window's right side. The mark is
// the one tellControllerWhichWayUp leaves on a view it turns. False for a view
// that takes no transform.
bool turnALevelViewLyingAcross(UIView* view, CGSize window, bool right) {
    view.transform = CGAffineTransformMakeRotation(right ? M_PI_2 : -M_PI_2);
    if (CGAffineTransformIsIdentity(view.transform)) return false;
    const CGFloat deep = view.bounds.size.height / 2;
    view.center = CGPointMake(right ? deep : window.width - deep, window.height / 2);
    [view.layer setValue:@YES forKey:@"ios32EraTurned"];
    return true;
}

// The views in a window that carry a transform, left as they are while UIKit
// takes a root controller for it.
//
// Today's -setRootViewController: turns a window on an upright scene to the
// orientation the controller asks for, there and then: the window's sides are
// exchanged, and every view in it is resized by its mask. For a view under a
// transform that is done on the box around it and divided back through the
// transform. The window of the era was not touched, and nor was a view beside
// the controller's (fw.root.* in tools/devprobe), and the launcher gives the
// window its size again a moment later with such views held, so what was done
// to one here stayed. A game can keep its GL view, 576x768 drawn a third as
// large again, straight in its window, and give the window a root for the
// sake of a library when the device is first heard to turn: the view came out
// 768x576, and the picture of its 576x768 surface was squeezed into it.
//
// As the launcher's own resize of a window holds them -- see
// GuestTransition.holdingItsTurnedViews -- with the mask off for the length of
// the send, and the bounds and the centre put back where they moved all the
// same. Not the controller's own view, the old one's or the new one's, which
// UIKit sizes to the window, but for one the bridge turned: see
// holdTheTurnedViewsOf. IOS32_ROOT_HOLDS_VIEWS=0 leaves them to the mask.
struct HeldTurnedViews {
    struct Held {
        UIView* view;  // retained
        UIView* in;    // what held it, compared only
        UIViewAutoresizing mask;
        CGRect bounds;
        CGPoint center;
    };
    std::vector<Held> held;
    HeldTurnedViews() = default;
    HeldTurnedViews(const HeldTurnedViews&) = delete;
    HeldTurnedViews& operator=(const HeldTurnedViews&) = delete;
    void arm(id receiver, id root) {
        static const bool off = [] {
            const char* v = getenv("IOS32_ROOT_HOLDS_VIEWS");
            return v && *v == '0';
        }();
        if (off || !receiver || ![NSThread isMainThread]) return;
        if (![receiver isKindOfClass:UIWindow.class]) return;
        UIWindow* const w = (UIWindow*)receiver;
        UIView* const old_one = w.rootViewController.viewIfLoaded;
        UIView* const new_one =
            [root isKindOfClass:UIViewController.class] ? ((UIViewController*)root).viewIfLoaded : nil;
        for (UIView* v in w.subviews) {
            if (v == old_one || v == new_one || CGAffineTransformIsIdentity(v.transform)) continue;
            hold(v);
        }
        if ([[old_one.layer valueForKey:@"ios32EraTurned"] boolValue]) hold(old_one);
    }
    void hold(UIView* v) {
        held.push_back({[v retain], v.superview, v.autoresizingMask, v.bounds, v.center});
        v.autoresizingMask = UIViewAutoresizingNone;
    }
    void letGo() {
        for (const Held& h : held) {
            h.view.autoresizingMask = h.mask;
            if (h.view.superview == h.in) {
                if (!CGRectEqualToRect(h.view.bounds, h.bounds)) h.view.bounds = h.bounds;
                if (!CGPointEqualToPoint(h.view.center, h.center)) h.view.center = h.center;
            }
            [h.view release];
        }
        held.clear();
    }
    ~HeldTurnedViews() { letGo(); }
};

// The guest's own -setFrame: of its window, which resizes what is in it by the
// masks as it always did.
bool g_guest_frames_a_window = false;
struct GuestFramesAWindow {
    const bool was = g_guest_frames_a_window, ours;
    GuestFramesAWindow(id receiver, const char* sel)
        : ours(sel && !strcmp(sel, "setFrame:") && [NSThread isMainThread] && !object_isClass(receiver) &&
               [receiver isKindOfClass:UIWindow.class]) {
        if (ours) g_guest_frames_a_window = true;
    }
    ~GuestFramesAWindow() {
        if (ours) g_guest_frames_a_window = was;
    }
};

// Those views, as UIKit turns the guest's window with the host.
//
// The host turned to the landscape a game says of the status bar, and UIKit gives
// every window of the scene the other shape, with a -setFrame: of its own. A window
// of a game that draws its landscape across the upright screen gets its size back a
// moment later, with such views held; what the first change did to them stayed. A
// social library puts its dashboard into such a window at 480x320 under a quarter
// turn, and says the landscape of the bar: the dashboard came out 320x480, a third
// of it off the screen and laid out again for that.
//
// And the view of the window's own root, where the bridge turned it as UIKit of the
// day did. A game's controller takes both landscapes, the bridge turns its view for
// one, and the game sets the bar to the other; as the launcher made that controller
// the root, UIKit gave the window its scene's shape in passing, and the view, kept
// to it by its mask, came out 320x480 under its turn: the game's picture, squeezed
// to two thirds and upside down.
void holdTheTurnedViewsOf(UIWindow* window, CGRect frame, void (^resize)(void)) {
    ObjCBridge* const bridge = [NSThread isMainThread] && !g_guest_frames_a_window ? ObjCBridge::live() : nullptr;
    const bool guests = bridge && !CGSizeEqualToSize(window.frame.size, frame.size) &&
                        std::find(bridge->guestWindows().begin(), bridge->guestWindows().end(),
                                  (void*)window) != bridge->guestWindows().end();
    HeldTurnedViews held;
    if (guests) held.arm(window, nil);
    // The size this takes from it, for the launcher: giving that back is no turn
    // of what is in the window. Kept through a frame of the size it has. See
    // GuestTransition.furnitureToTurn.
    if (guests || g_guest_frames_a_window)
        [window.layer setValue:guests ? [NSValue valueWithCGSize:window.bounds.size] : nil
                        forKey:@"ios32SizeBeforeUIKits"];
    resize();
    held.letGo();
}

static void holdTurnedViewsAsUIKitTurnsAWindow() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const SEL sel = @selector(setFrame:);
        Method const m = class_getInstanceMethod([UIWindow class], sel);
        if (!m) return;
        IMP const was = method_getImplementation(m);
        IMP const now = imp_implementationWithBlock(^(UIWindow* self, CGRect frame) {
            holdTheTurnedViewsOf(self, frame, ^{ ((void (*)(id, SEL, CGRect))was)(self, sel, frame); });
        });
        if (!class_addMethod([UIWindow class], sel, now, method_getTypeEncoding(m)))
            method_setImplementation(m, now);
    });
}

// Lays a guest's window of the landscape screen across again that is upright
// only in passing.
//
// The launcher gives a window it has laid across its controller as its root, and
// today's UIKit then gives the window the shape of its scene, which is upright
// still where the host's own turn is on its way. The launcher sees that at its
// next look at the windows and puts it right, a tenth of a second later at most.
// A controller told in between that it is in landscape had its view turned a
// quarter, as in the upright window of its day, and then the window was laid
// across around it: the view was resized through its turn, a game's GL surface
// was made anew at 768x1024, and its landscape picture lay on its side in three
// quarters of the window for as long as it ran. One launch in a few came to it.
//
// `w` is one the launcher has given the guest's screen (its mark,
// "ios32GivenTheScreen") and does not keep upright, and that screen is
// `screen_w` by `screen_h`, the long side across, with the window as large and
// upright. True where it was laid across here. IOS32_LAID_ACROSS_AGAIN=0 leaves
// it to the launcher.
bool layAcrossAgain(UIWindow* w, double screen_w, double screen_h) {
    static const bool off = [] {
        const char* v = getenv("IOS32_LAID_ACROSS_AGAIN");
        return v && *v == '0';
    }();
    if (off || !w || !(screen_w > screen_h) || ![[w.layer valueForKey:@"ios32GivenTheScreen"] boolValue] ||
        [[w.layer valueForKey:@"ios32UprightWindow"] boolValue])
        return false;
    const CGSize has = w.bounds.size;
    if (fabs(has.width - screen_h) >= 0.5 || fabs(has.height - screen_w) >= 0.5) return false;
    HeldTurnedViews held;
    held.arm(w, nil);
    w.bounds = CGRectMake(0, 0, screen_w, screen_h);
    held.letGo();
    return true;
}

// Puts a presented movie into the window that is showing it, at that window's
// own size, and lines the window up with the guest's.
//
// Idempotent, because there is no single moment at which it is right to do:
// the presentation is animated, the view arrives in its window somewhere in
// the middle of that, and MediaPlayer lays its own interface out again
// whenever the film's dimensions become known.
void confineMovie(UIViewController* movie, UIWindow* guest, bool report) {
    UIView* view = movie.viewIfLoaded;
    if (!view) return;
    UIWindow* shown = view.window;
    if (report) {
        // The chain from the movie up to whatever is holding it. Which window
        // a modal presentation lands in, and how each container between was
        // sized, is the whole of what decides where the picture goes -- and
        // none of it is visible from the guest's side of the call.
        for (UIView* v = view; v; v = v.superview) {
            CGRect f = v.frame;
            NSLog(@"ios32: movie in %s %.0f,%.0f %.0fx%.0f%s", object_getClassName(v),
                  f.origin.x, f.origin.y, f.size.width, f.size.height,
                  v != shown ? "" : v == guest ? " -- the guest's own window"
                                               : " -- a window of its own");
        }
    }
    if (!shown) return;
    // A window of MediaPlayer's own knows nothing about the fiction, so it is
    // given the guest's geometry outright: the same bounds to lay out in and
    // the same transform and centre to be seen through.
    if (shown != guest) {
        CGSize want = guest.bounds.size;
        if (!CGSizeEqualToSize(shown.bounds.size, want))
            shown.bounds = CGRectMake(0, 0, want.width, want.height);
        shown.transform = guest.transform;
        shown.center = guest.center;
    }
    // And every container between the movie and that window belongs to the
    // window rather than to the display. A full-screen modal is exactly the
    // window's bounds at each step; anything that measured the real UIScreen
    // instead is a rectangle nobody here asked for.
    for (UIView* v = view; v && v != shown; v = v.superview) {
        if (!CGRectEqualToRect(v.frame, shown.bounds)) v.frame = shown.bounds;
    }
}


// How many views unturnWindowOverlay has changed, for a caller that says what
// it did: the function's own line is said once a process. Main thread only,
// like the views.
unsigned g_overlay_turns_undone = 0;

// A view a guest turns a quarter to fill a window that is landscape already.
//
// In the guest's day UIScreen answered 320x480 to everyone, UIKit turned the
// root controller's view, and the *window* stayed in portrait coordinates --
// so anything an app put straight into its window came out upright in a
// sideways world and had to turn itself. A panel of that kind loads a 480x320
// nib, moves it to (160, 240) -- the centre of a portrait window -- and rotates
// it a quarter turn.
//
// A guest that has been handed the landscape screen has a window that is
// already the right way round, so that turn is one too many: the panel comes up
// on its side, filling the left 320 points of a 480-point window and running
// off the bottom.
//
// No orientation answer fixes it, which is why nothing here changes what the
// guest is told: reply Portrait and the app loads its 320x480 nib instead --
// upright and two-thirds cropped -- and reply Unknown and it takes the
// landscape branch without the turn but keeps the portrait centre. The turn
// and the centre have to be corrected together, and only this side knows the
// window they were meant for.
//
// Only a view that is exactly the window's size -- or exactly its transpose --
// and is being turned by a quarter. That is the shape of "this was meant to
// fill the screen", and it is the one case where the turn can only have been
// the era's compensation: a guest that turns something smaller is turning it
// because it wants to.
//
// The transposed half is OpenFeint's, and it is the same story from the other
// end. Its approval screen can load a *portrait* nib -- when the bundle carries
// no landscape one the loader falls back -- and then turns it a quarter to fill
// what in 2010 was a portrait window. Handed a landscape one it is a quarter
// out: its buttons come back transposed and clipped, and the panel can be
// neither read nor dismissed.
//
// So the turn comes off and the bounds are set to the window's, because a view
// whose bounds are the transpose has no room to lay itself out in otherwise.
// What its subviews then do with that room is their own autoresizing and this
// side cannot improve on it; the alternative is a panel nothing can close.
//
// And only in a window that is landscape already, which is the whole of the
// premise. A guest handed the landscape screen still makes its window from
// UIScreen's upright bounds, and the launcher lays it the long side across at
// the settle after the launch -- so a view added during the launch goes into
// an upright window, the very one its turn was written for. OpenFeint 2.x
// puts its approval screen up there: the root turned a quarter with bounds
// of 480x320 at the middle of the upright window. That was taken for the
// transposed case and undone, the root left 320x480, its pages framed
// 480x320 inside it; the settle then decided the app turns its own world,
// the bridge turned the root again as UIKit had, and the pages were squeezed
// to 640x160 with "Enable OpenFeint" off the end of them. In an upright
// window the turn is left for the settle: right as it is if the window stays
// upright, and taken off by undoEraTurns if the window is laid landscape.
// Which views, in which windows, is overlayTurnInItsWindow's to say.
//
// `told` is nought for a view that goes straight into the window, and the
// landscape the guest is told for one that goes into a view filling it.
void unturnWindowOverlay(UIWindow* win, UIView* v, int depth, int told = 0) {
    if (!win || !v || depth > 3) return;
    // A view drawn with GL keeps the turn when it kept the portrait shape: its
    // turn is not the era's compensation alone, because the app draws its
    // world turned to match it. A guest can turn its GL view a quarter in
    // -applicationDidFinishLaunching: and then glRotatef every frame into
    // the portrait drawable that gives it; undone, the drawable came out
    // landscape and the whole picture was drawn on its side with a third of it
    // off the edge. Kept, the view fills the landscape window as it is and the
    // picture is the right way up. (A surface of ours: a guest's CAEAGLLayer is
    // a CAMetalLayer here, or a real one under the OpenGL ES backend.)
    //
    // But not one whose bounds the app swapped to the landscape shape itself,
    // which is UIKit's own turn made by hand -- Unity 4.0's OrientView sets
    // both, and draws a landscape world into the landscape drawable that
    // gives it. In a window that is landscape already that turn is one too
    // many, exactly as it is for a panel: the guest came up on its side. Nothing
    // inside a GL view is looked at either way.
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    static Class const eagl_layer = NSClassFromString(@"CAEAGLLayer");
    const bool gl = (metal_layer && [v.layer isKindOfClass:metal_layer]) ||
                    (eagl_layer && [v.layer isKindOfClass:eagl_layer]);
    const CGAffineTransform t = v.transform;
    const CGSize want = win.bounds.size;
    const CGSize have = v.bounds.size;
    const OverlayTurn turn = overlayTurnInItsWindow(t.a, t.b, t.c, t.d, have.width,
                                                    have.height, want.width, want.height, gl, told);
    const bool transposed = turn == kOverlayTurnTransposed;
    if (turn != kOverlayTurnKept) {
        v.transform = CGAffineTransformIdentity;
        if (transposed) v.bounds = CGRectMake(0, 0, want.width, want.height);
        v.center = CGPointMake(CGRectGetMidX(win.bounds), CGRectGetMidY(win.bounds));
        // Level is what the turn gave it in its day's window: not one that stood
        // upright there. See leaveUprightInItsWindow.
        [v.layer setValue:@YES forKey:@"ios32TurnUndone"];
        ++g_overlay_turns_undone;
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: %s was turned a quarter to fill a window that is "
                  @"landscape already; the turn is undone%s",
                  object_getClassName(v),
                  transposed ? " and its bounds are the window's" : "");
        }
        return;
    }
    if (gl) return;
    for (UIView* sub in v.subviews) unturnWindowOverlay(win, sub, depth + 1, told);
}

// Whether the launcher has kept the shape of any view it gave its upright
// window's, which is what a guest's -setTransform: is asked before anything
// else: until one has been, no view is looked at. Set and never cleared -- the
// shape is the layer's to keep and goes with it, and a look that finds none
// is a key read of one layer. See aViewWasShapedForItsWindow.
std::atomic<bool> g_ios32_shaped_for_window{false};

// The guest is about to send `receiver`, a view, -setTransform: with `t`.
// Called from msgSend, before the send is forwarded, once the launcher has
// kept a shape at all.
//
// A view straight in its window that the launcher gave the upright window's
// shape -- turnToTheWindow keeps the shape it had under
// "ios32ShapedForItsWindow" on its layer -- and that the guest now turns a
// quarter by itself, is given that shape back first: its bounds, and its
// centre at the middle of the window less the translation the guest's
// transform carries, so that the turned view covers the window as it did on
// a device, whose window nothing reshaped a view for. Which transforms, which
// views: aGuestTurnTakesBackItsShape. The centre is not the one the view had,
// because the launcher may have placed it since for a window of another
// shape; a guest that places the view itself sends -setCenter: after its turn
// and has the last word.
//
// Set through UIView's own methods, so that a guest's -setBounds: or
// -setCenter: of its own does not run for a shape the guest did not send.
// What is kept is dropped as it is used, and dropped unused for a view the
// guest has since given a shape of its own: that shape is the guest's word,
// and a later turn of it is meant for it.
void Ios32AGuestTurnsAViewShapedForItsWindow(id receiver, CGAffineTransform t) {
    if (!receiver || ![NSThread isMainThread]) return;
    static NSString* const kKept = @"ios32ShapedForItsWindow";
    static IMP layer_of = class_getMethodImplementation([UIView class], @selector(layer));
    static IMP superview_of = class_getMethodImplementation([UIView class], @selector(superview));
    static IMP set_bounds = class_getMethodImplementation([UIView class], @selector(setBounds:));
    static IMP set_centre = class_getMethodImplementation([UIView class], @selector(setCenter:));
    typedef id (*Get)(id, SEL);
    CALayer* layer = reinterpret_cast<Get>(layer_of)(receiver, @selector(layer));
    NSValue* kept = [layer valueForKey:kKept];
    if (![kept isKindOfClass:[NSValue class]]) return;
    id above = reinterpret_cast<Get>(superview_of)(receiver, @selector(superview));
    if (!above || ![above isKindOfClass:[UIWindow class]]) return;
    CALayer* around_layer = reinterpret_cast<Get>(layer_of)(above, @selector(layer));
    const CGRect have = layer.bounds;
    const CGRect around = around_layer.bounds;
    const CGSize had = kept.CGSizeValue;
    if (std::fabs(have.size.width - around.size.width) >= 0.5 ||
        std::fabs(have.size.height - around.size.height) >= 0.5) {
        [layer setValue:nil forKey:kKept];
        return;
    }
    if (!aGuestTurnTakesBackItsShape(t.a, t.b, t.c, t.d, have.size.width, have.size.height,
                                     had.width, had.height, around.size.width,
                                     around.size.height))
        return;
    [layer setValue:nil forKey:kKept];
    const CGPoint centre = CGPointMake(CGRectGetMidX(around) - t.tx, CGRectGetMidY(around) - t.ty);
    reinterpret_cast<void (*)(id, SEL, CGRect)>(set_bounds)(
        receiver, @selector(setBounds:),
        CGRectMake(have.origin.x, have.origin.y, had.width, had.height));
    reinterpret_cast<void (*)(id, SEL, CGPoint)>(set_centre)(receiver, @selector(setCenter:),
                                                             centre);
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 4)
        NSLog(@"ios32: a guest turns its %s a quarter by itself in its upright window; the "
              @"view has the %gx%g it had before it was given the window's %gx%g, centred "
              @"at %g,%g",
              class_getName(object_getClass(receiver)), had.width, had.height,
              have.size.width, have.size.height, centre.x, centre.y);
}

// Whether a main nib is an interface UIKit could not have turned: a window
// whose picture is a GL view, and no view controller anywhere in it -- not a
// top-level object, not the window's root, not behind any of the views. In a
// binary from before iOS 8 that window was portrait whatever the plist said,
// and with no controller nothing turned anything for it, so a landscape app
// built this way turned its own world.
//
// Asked as the nib is read, because the nib is where such an app's GL view
// comes from and its renderer measures that view once, in its delegate's
// -applicationDidFinishLaunching:, and rotates its world to match the device.
// Decided at the first settle instead, the window had already been laid out on
// the landscape screen: the renderer had measured 1024x768, the storage came
// back 768x1024, and the upright picture was squeezed by a quarter across.
//
// The nib is all this sees, and a controller made later in code is not in it.
// An app whose main nib is a window and a GL view, and whose delegate then
// makes a view controller that accepts landscape, takes this path too, and
// still comes out upright and full: its delegate turns the view a quarter and
// it rotates into the portrait drawable it is given, which is the era's own
// picture in the era's own window.
//
// A controller of the framework's own class, in a binary from before iOS 6, is
// no controller here: UIViewController's own answer to
// -shouldAutorotateToInterfaceOrientation: was portrait alone, so UIKit never
// turned what it held (aControllerUIKitNeverTurned). A guest's main nib can
// be a window, plain UIViewControllers and its EAGLView, the view of one of
// them. On a device that view stayed 320x480 in the upright window; such a
// guest sets a 320x480 viewport, draws its landscape menu a quarter round in it, and
// turns its own UIKit panels a quarter where they are made. Taken for an app
// UIKit turned, it was given the landscape screen, its view was laid 480x320,
// and the 320x480 viewport put the menu on its side in a square at the left
// of the picture, cut off at the top, and each press read 160 points above
// what was drawn under it.
bool mainNibIsAWindowNobodyTurned(NSArray* top) {
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    static Class const eagl_layer = NSClassFromString(@"CAEAGLLayer");
    const double sdk = guestLinkedSdkTold();
    auto couldTurn = [sdk](id obj) {
        return [obj isKindOfClass:UIViewController.class] &&
               !aControllerUIKitNeverTurned([obj class] == [UIViewController class], sdk) &&
               !itsWindowNeverHeardOf((const void*)obj);
    };
    UIWindow* window = nil;
    for (id obj in top) {
        if (couldTurn(obj)) return false;
        if ([obj isKindOfClass:UIWindow.class]) window = (UIWindow*)obj;
    }
    if (!window || couldTurn(window.rootViewController)) return false;
    bool drawn = false;
    std::vector<std::pair<UIView*, int>> work{{window, 0}};
    // A root that turned nothing has its view looked at as well, wherever
    // UIKit has put it by now: a root's view goes into its window when the
    // window is shown, and the window is shown after this.
    if (UIView* root_view = window.rootViewController.viewIfLoaded) work.push_back({root_view, 1});
    while (!work.empty()) {
        auto [v, depth] = work.back();
        work.pop_back();
        if (couldTurn(v.nextResponder)) return false;
        if ((metal_layer && [v.layer isKindOfClass:metal_layer]) ||
            (eagl_layer && [v.layer isKindOfClass:eagl_layer]))
            drawn = true;
        if (depth >= 3) continue;
        for (UIView* sub in v.subviews) work.push_back({sub, depth + 1});
    }
    return drawn;
}

// The guest has framed `window`, one of its own, turned a view straight in
// it or added a view to it: whether the window is kept upright is asked
// again on the next turn of the main queue, once whatever the guest is doing
// to it -- a frame, then a turn, a centre and bounds for its panel -- is
// done, and the launcher places it again where the answer changed. Called
// from msgSend before the send is forwarded, on the main thread, and only
// for a guest linked before iOS 8 that was handed the landscape screen; one
// question queued at a time for a window, however many sends come before it
// is asked. See reconsiderUprightWindow.
void Ios32AWindowMayStandUpright(UIWindow* window) {
    if (!window || ![NSThread isMainThread]) return;
    static NSString* const kAsked = @"ios32UprightAsked";
    CALayer* layer = window.layer;
    if ([layer valueForKey:kAsked]) return;
    [layer setValue:@YES forKey:kAsked];
    // The block keeps the window until it has run.
    dispatch_async(dispatch_get_main_queue(), ^{
        [window.layer setValue:nil forKey:kAsked];
        if (reconsiderUprightWindow((void*)window) && g_upright_window_hook)
            g_upright_window_hook((void*)window);
    });
}

// A guest has given a view in `window`, one of its windows, a quarter turn:
// where the launcher turns that window, it is placed again once the send has
// gone, on a turn of the main queue, because which way the launcher turns it
// back is the landscape of the guest's own turn of the view that fills it
// (GuestTransition.quarterTurn(for:)). A guest of the era turned its root
// view itself, for the landscape it meant to be held in, and that view is
// its picture. Asked once a turn of the main queue for a window; the
// placement finds the window where it would put it and does nothing when the
// turned view is not the one that fills it. Through the hook a window kept
// upright is placed again by, which places a turned window again and nothing
// else.
void Ios32AGuestTurnsAView(UIWindow* window) {
    if (!window || ![NSThread isMainThread]) return;
    const CGAffineTransform turn = window.transform;
    if (fabs(turn.b) < 1e-6) return;
    static NSString* const kAsked = @"ios32OwnTurnAsked";
    CALayer* layer = window.layer;
    if ([layer valueForKey:kAsked]) return;
    [layer setValue:@YES forKey:kAsked];
    // The block keeps the window until it has run.
    dispatch_async(dispatch_get_main_queue(), ^{
        [window.layer setValue:nil forKey:kAsked];
        if (g_upright_window_hook) g_upright_window_hook((void*)window);
    });
}

}  // namespace

// The guest is turning `window`, one of its own: the turn it gives it is kept
// under the launcher's fit (Ios32WindowTurn), and once the send has gone, on a
// turn of the main queue, the window is asked about and placed again. A quarter
// turn of the guest's has the launcher's go the other way round, and one in a
// guest handed the landscape screen has its window be the upright one it was
// turned in. Asked once a turn of the main queue for a window.
static void Ios32AGuestTurnsItsWindow(UIWindow* window) {
    if (!window || ![NSThread isMainThread]) return;
    static NSString* const kAsked = @"ios32WindowTurnAsked";
    if ([window.layer valueForKey:kAsked]) return;
    [window.layer setValue:@YES forKey:kAsked];
    // The block keeps the window until it has run.
    dispatch_async(dispatch_get_main_queue(), ^{
        [window.layer setValue:nil forKey:kAsked];
        (void)reconsiderUprightWindow((void*)window);
        if (g_upright_window_hook) g_upright_window_hook((void*)window);
    });
}

// See the declaration.
void aViewWasShapedForItsWindow() {
    g_ios32_shaped_for_window.store(true, std::memory_order_relaxed);
}

// See the declaration. A window's controller is its root, or the controller
// behind a view straight in it, as adoptGuestRoots and
// +guestModalChangeUnderWay find one; the screen is the surface the guest
// draws into (screenOverride), not the upright rectangle -[UIScreen bounds]
// answers it.
bool reconsiderUprightWindow(void* window) {
    UIWindow* w = (UIWindow*)window;
    if (!w || ![NSThread isMainThread]) return false;
    static NSString* const kKept = @"ios32UprightWindow";
    CALayer* layer = w.layer;
    const bool had = [[layer valueForKey:kKept] boolValue];
    // Nothing to ask of a window of any other guest -- the launcher asks
    // twice a second -- unless it was kept upright before the screen changed.
    if (!had && !(screenFollowsOrientation() && screenBoundsUpright())) return false;
    UIView* panel = nil;
    bool by_itself = false;
    unsigned sw = 0, sh = 0;
    const char* told = screenOverride();
    if (told && sscanf(told, "%ux%u", &sw, &sh) == 2) {
        NSArray<UIView*>* inside = w.subviews;
        bool controlled = w.rootViewController != nil;
        for (UIView* v in inside) {
            if ([v.nextResponder isKindOfClass:[UIViewController class]]) controlled = true;
        }
        const CGSize around = w.bounds.size;
        const int orientation = hostInterfaceOrientation();
        const double sdk = guestLinkedSdkTold();
        // Turned a quarter by the guest itself, or smaller than the screen
        // with no controller's view in it for UIKit to have turned: where the
        // guest put it, and the turn it gave it, are the upright screen's.
        if (sw > sh && Ios32WindowTurnKept() &&
            (Ios32IsAQuarterTurn(Ios32GuestsTurnOf(w)) ||
             (!controlled && Ios32IsASmallWindow(w) && around.width > 0 && around.height > 0)))
            by_itself = true;
        for (UIView* v in controlled || by_itself ? @[] : inside) {
            const CGAffineTransform t = v.transform;
            const CGSize have = v.bounds.size;
            if (aWindowStaysUpright(sdk, sw, sh, controlled, around.width, around.height,
                                    orientation, t.a, t.b, t.c, t.d, have.width,
                                    have.height)) {
                panel = v;
                break;
            }
        }
    }
    const bool now = panel != nil || by_itself;
    if (now == had) return false;
    [layer setValue:(now ? @YES : nil) forKey:kKept];
    static int said = 0;
    if (said < 8) {
        ++said;
        const CGSize around = w.bounds.size;
        if (by_itself) {
            NSLog(@"ios32: a guest window of %gx%g is %s; it is in the upright screen of its "
                  @"day, and is turned as a whole",
                  around.width, around.height,
                  Ios32IsAQuarterTurn(Ios32GuestsTurnOf(w)) ? "turned a quarter by the guest"
                                                            : "smaller than the screen");
        } else if (now) {
            NSLog(@"ios32: a guest window of %gx%g with no controller in it holds a %s of "
                  @"%gx%g turned a quarter for orientation %d, as in the upright window of "
                  @"its day; the window is kept upright and turned as a whole",
                  around.width, around.height, object_getClassName(panel),
                  panel.bounds.size.width, panel.bounds.size.height, hostInterfaceOrientation());
        } else {
            NSLog(@"ios32: a guest window of %gx%g is no longer one kept upright",
                  around.width, around.height);
        }
    }
    return true;
}
#else
bool reconsiderUprightWindow(void*) { return false; }
#endif

#if TARGET_OS_IPHONE
// The modal changes a guest made while another was still under way, in order,
// per presenting controller. See the arm in msgSendBody.
namespace {
NSMutableDictionary<NSValue*, NSMutableArray*>* g_modal_queues = nil;
// When the change at the head of each queue began to wait for the one before
// it, in milliseconds of uptime. See drainModalQueue.
NSMutableDictionary<NSValue*, NSNumber*>* g_modal_waits = nil;

bool modalChangeUnderWay(UIViewController* me) {
    if (me.transitionCoordinator) return true;
    UIViewController* up = me.presentedViewController;
    // Or the screen of the host's it presented, which is up on the host's
    // side and is what it has presented as far as the guest knows: a picker
    // dismissed and a composer presented on the next line wait for each
    // other as two screens in the guest's window do. See Ios32SideOf.
    if (!up && Ios32HostScreensWanted()) up = Ios32ScreenMovedFrom(me, nullptr);
    return up && (up.isBeingPresented || up.isBeingDismissed);
}

bool modalChangeWaiting(UIViewController* me) {
    return [g_modal_queues[[NSValue valueWithNonretainedObject:me]] count] != 0;
}

// What each of the guest's windows held when the guest asked for a
// presentation that had to wait its turn: the window and its subviews, as
// addresses to compare and never to send to.
using WindowsAsAsked = std::vector<std::pair<uintptr_t, std::vector<uintptr_t>>>;

std::shared_ptr<WindowsAsAsked> windowsAsAsked(const std::vector<void*>& guest_windows,
                                               UIViewController* me) {
    auto asked = std::make_shared<WindowsAsAsked>();
    auto note = [&](UIWindow* w) {
        if (!w) return;
        for (const auto& had : *asked)
            if (had.first == (uintptr_t)w) return;
        std::vector<uintptr_t> views;
        for (UIView* v in w.subviews) views.push_back((uintptr_t)v);
        asked->emplace_back((uintptr_t)w, std::move(views));
    };
    note(me.viewIfLoaded.window);
    for (void* w : guest_windows) note((UIWindow*)w);
    return asked;
}

// A view UIKit put into the window for a presentation of its own making, and
// not one of the guest's.
//
// Told by the class's name, here and where the same list is written out
// (Ios32MoviePlayerViewController's -ios32KeepLaterViewsAbove:, GuestChrome's
// wouldBeStretchedOverASibling). The three classes are not in the SDK, and
// "_UI" is how UIKit begins the names of most of its private classes; the SDK
// declares no class whose name begins so. What published calls can say is
// the other way round -- whether a view is the guest's: of one of its
// classes, or one it was handed -- and that is not the same question: a view
// of a public class UIKit put in the window itself is then not the guest's,
// where this counts it as the guest's. UIPresentationController's
// containerView is published and may answer for some of these views, through
// the controller of a presentation; which of them, and in which states of a
// window -- such as the empty wrapper round a presenter's place while a
// full-screen presentation is up (see GuestChrome's views to turn) -- was not
// measured. Nothing could be measured against the names: a Mac Catalyst
// process without a window, where the checks run, cannot make the window
// UIKit builds these in. All three are UIView's own subclasses in the
// simulator runtimes of iOS 16.4 and 27.3 and in Mac Catalyst 26.7.
bool isPresentationFurniture(UIView* v) {
    const char* name = object_getClassName(v);
    for (const char* prefix : {"UITransitionView", "UIDimmingView", "UIDropShadowView", "_UI"})
        if (strncmp(name, prefix, strlen(prefix)) == 0) return true;
    return false;
}

// The window's z-order as the guest made it, put back once a presentation
// that waited its turn is up.
//
// -presentModalViewController: was done when it returned, so a view the guest
// added to its window on the next line went in above the presented screen.
// One that waits for a change under way is made a turn later, and UIKit puts
// its container in at the top: above that view. A guest can ask for its menu's
// controller as its logos are still going down, and in the same turn a score
// service adds its own root view to the window for its first-run question;
// the controller's see-through view then lay over the question and took
// every tap on its two buttons. So the views the guest has added to the
// window since it asked -- not UIKit's own, and not the presentation's
// container -- are brought back to the front in their order, where one of
// them is under the container. See viewsToBringBackAbove.
void laterViewsBackOnTop(UIViewController* shown, const WindowsAsAsked& asked) {
    UIView* view = shown.viewIfLoaded;
    UIWindow* window = view.window;
    if (!window) return;
    const std::vector<uintptr_t>* before = nullptr;
    for (const auto& had : asked)
        if (had.first == (uintptr_t)window) before = &had.second;
    // A window the guest made since, which says nothing about what was added.
    if (!before) return;
    NSArray<UIView*>* subviews = [[window.subviews copy] autorelease];
    const size_t n = subviews.count;
    std::vector<uintptr_t> now(n);
    std::unique_ptr<bool[]> furniture(new bool[n]());
    size_t container = n;
    for (size_t i = 0; i < n; ++i) {
        now[i] = (uintptr_t)subviews[i];
        furniture[i] = isPresentationFurniture(subviews[i]);
        if ([view isDescendantOfView:subviews[i]]) container = i;
    }
    std::vector<size_t> back(n);
    const size_t count = viewsToBringBackAbove(before->data(), before->size(), now.data(),
                                               furniture.get(), n, container, back.data());
    for (size_t i = 0; i < count; ++i) [window bringSubviewToFront:subviews[back[i]]];
    if (count) {
        NSLog(@"ios32: %lu view(s) the guest added to its window while the presentation of "
              @"%s waited its turn are back above it (the first a %s), as they were when a "
              @"presentation was made at the call",
              (unsigned long)count, object_getClassName(shown),
              object_getClassName(subviews[back[0]]));
    }
}

// The queue's next change, made once the change before it is done -- or has
// had long enough to be.
//
// A presentation UIKit raised out of part of the way up never finishes: its
// controller answers -isBeingPresented for good, so a change waiting for it
// waited for good, and every one the guest asked for after it behind that.
// A guest's start-up screen can be raised for (see Ios32StandsAsItIs); the
// dismissal that ends its splash was queued behind it and the splash stayed.
// So the wait is bounded, kModalTurnWaitMs from when the head of the queue
// began to wait, and said when it runs out. And a change that raises here is
// caught: this is a main-queue block with no guest frame under it, and an
// exception out of it ends the launcher.
void drainModalQueue(UIViewController* me) {
    NSValue* key = [NSValue valueWithNonretainedObject:me];
    NSMutableArray* queue = g_modal_queues[key];
    if (!queue.count) {
        [g_modal_queues removeObjectForKey:key];
        [g_modal_waits removeObjectForKey:key];
        return;
    }
    if (modalChangeUnderWay(me)) {
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / NSEC_PER_MSEC;
        NSNumber* since = g_modal_waits[key];
        if (!since) {
            if (!g_modal_waits) g_modal_waits = [[NSMutableDictionary alloc] init];
            g_modal_waits[key] = since = @(now);
        }
        if (!modalTurnHasWaitedLongEnough(now - since.unsignedLongLongValue)) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{ drainModalQueue(me); });
            return;
        }
        NSLog(@"ios32: a modal change on %s is still under way after %u ms and is taken "
              @"for one that ended part of the way; the %lu waiting behind it go on",
              object_getClassName(me), kModalTurnWaitMs, (unsigned long)queue.count);
    }
    [g_modal_waits removeObjectForKey:key];
    void (^next)(void) = [[queue.firstObject retain] autorelease];
    [queue removeObjectAtIndex:0];
    @try {
        next();
    } @catch (NSException* e) {
        NSLog(@"ios32: a modal change on %s that waited its turn raised %@; the ones "
              @"behind it go on",
              object_getClassName(me), ios32::exceptionNameAndReasonForTheLog(e));
    }
    dispatch_async(dispatch_get_main_queue(), ^{ drainModalQueue(me); });
}
}  // namespace

// The changes still waiting as the session ends, which are nobody's to make: by
// its turn one was given controllers the teardown had taken apart, and UIKit
// raised over them. Each block holds the controllers it names, so the queue's
// going lets go of them.
size_t dropModalQueues() {
    size_t waiting = 0;
    for (NSValue* key in g_modal_queues) waiting += [g_modal_queues[key] count];
    [g_modal_queues removeAllObjects];
    [g_modal_waits removeAllObjects];
    return waiting;
}
#endif

#if TARGET_OS_IPHONE
// The controller `view` is the view of, or nil: what UIView's own
// -nextResponder answers where that is a controller. A view's next responder
// is its controller where it has one and its superview otherwise (UIKit's
// documentation of the property UIResponder.h declares), and it is asked of
// UIView's implementation, so that an override of the guest's is not run.
//
// Rather than UIView's _viewDelegate, which the SDK does not declare and
// which this read before. The two answer alike: iOS 16.4's -[UIView
// nextResponder] (its UIKitCore in the simulator runtime, read with otool)
// answers a responder set to override it where there is one, then
// _viewDelegate where the view's flags say it has a controller, then
// -superview; and on Mac Catalyst 26.7 the two agreed for the views of a
// controller, a navigation controller, a tab bar controller, one nested in
// another and the controller it shows, a controller's former and new views,
// a view of no controller in no tree and under a controller's view, one
// whose pointer back was cut, and one of a class with a -nextResponder of its
// own (check_a_containers_view_is_told_its_controller_by_its_next_responder).
static id controllerOfView(id view) {
    static IMP const next_of = class_getMethodImplementation([UIView class], @selector(nextResponder));
    id next = ((id (*)(id, SEL))next_of)(view, @selector(nextResponder));
    return [next isKindOfClass:[UIViewController class]] ? next : nil;
}

// Whether the view `controller` has is another controller's, which was given it
// later: both have it, and the view knows the later one alone (see
// shared_view_once). The other has to have it as well, so that a next responder
// set for a reason of UIKit's own is no such controller.
static bool itsViewIsAnothers(UIViewController* controller) {
    UIView* const view = controller.viewIfLoaded;
    UIViewController* const owner = view ? (UIViewController*)controllerOfView(view) : nil;
    return owner && owner != controller && owner.viewIfLoaded == view;
}

// The nearest controller in whose view `view` lies, or nil where there is none
// between it and its window. Asked of the views alone, so one an app put there
// with -addSubview:, without a word to UIKit, counts like a container's page.
static UIViewController* controllerWhoseViewHolds(UIView* view) {
    for (UIView* v = view.superview; v; v = v.superview)
        if (id const its = controllerOfView(v)) return (UIViewController*)its;
    return nil;
}

// Notes the upright shape a turn took from `view`, the long side across now, on
// the layer of every GL view that fills it. An app that goes on drawing for that
// shape is given it back: see watchTheTurn in the renderer.
static void noteTheUprightShape(UIView* view, CGSize across, int depth = 0) {
    static Class const metal_layer = NSClassFromString(@"CAMetalLayer");
    const CGSize is = view.bounds.size;
    if (fabs(is.width - across.width) < 0.5 && fabs(is.height - across.height) < 0.5 &&
        [view.layer isKindOfClass:metal_layer])
        [view.layer setValue:[NSValue valueWithCGSize:CGSizeMake(is.height, is.width)] forKey:@"ios32EraTurnedFrom"];
    if (depth < 4)
        for (UIView* sub in view.subviews) noteTheUprightShape(sub, across, depth + 1);
}
#endif

// A navigation or tab bar controller's view put into a window, and the child
// it shows loaded there and then.
//
// UIKit of the guest's era did that inside -addSubview:: the container's view
// arriving in a window was its appearance, and the appearance laid out the
// top controller -- loading its view, running its -viewDidLoad, connecting
// its nib's outlets -- before the send came back. Today the child waits for
// the first layout pass, which is after the guest's -didFinishLaunching has
// returned. A delegate that puts its navigation controller's view into the
// window and on the next line hands the top controller's outlets their content
// finds every outlet still nil, and every one of those sends goes to nothing.
//
// Only for a container's own view going into a window, which is the moment
// the era tied the load to, and through the containers it nests. Never -view
// on a controller that already has one.
//
// Into anything else, its bar is still one the launcher has not settled.
void ObjCBridge::loadVisibleChildOnArrival(void* receiver, const char* sel_name,
                                           const std::vector<uint64_t>& args) {
#if TARGET_OS_IPHONE
    if (strncmp(sel_name, "addSubview", 10) != 0 &&
        strncmp(sel_name, "insertSubview", 13) != 0)
        return;
    if (args.size() < 3) return;
    id view = (id)(void*)args[2];
    static Class view_class = objc_getClass("UIView");
    if (!view || !classDescendsFrom(nativeClassOf(view), view_class)) return;
    // In a pool of its own: what this side asks UIKit leaves the controller in
    // the pool, and the guest's may be the one round a whole game's loop.
    @autoreleasepool {
        id owner = controllerOfView(view);
        if ([owner isKindOfClass:[UINavigationController class]] ||
            [owner isKindOfClass:[UITabBarController class]])
            settleGuestBarsSoon();
        if (![(id)receiver isKindOfClass:[UIWindow class]]) return;
        for (int depth = 0; owner && depth < 4; ++depth) {
            UIViewController* child = nil;
            if ([owner isKindOfClass:[UINavigationController class]]) {
                child = ((UINavigationController*)owner).topViewController;
            } else if ([owner isKindOfClass:[UITabBarController class]]) {
                child = ((UITabBarController*)owner).selectedViewController;
            }
            if (!child || child.isViewLoaded) return;
            static int said = 0;
            if (said++ < 8) {
                NSLog(@"ios32: %s went into a window; loading %s's view now, as "
                      @"UIKit did then", object_getClassName(owner),
                      object_getClassName(child));
            }
            [child loadViewIfNeeded];
            owner = child;
        }
    }
#else
    (void)receiver;
    (void)sel_name;
    (void)args;
#endif
}

#if TARGET_OS_IPHONE
static void itMayBeHeardOf(UIView* view);  // controller_orientation.mm
#endif

// A controller's view put into a window, and the launcher told of it before
// the guest goes on.
//
// Before iOS 6 a window turned the controller of the first controller-backed
// view it was given, and it did so as the view arrived: inside
// -[UIWindow addSubview:], or -setRootViewController: once that existed, and
// not at -makeKeyAndVisible. What follows the send in a launch callback may
// read the view at once -- an engine makes its GL context and its surface
// from the view's layer on the next lines, and shows the window after -- so
// a turn made any later is made after the surface. Which apps it matters
// for, and what the turn is, is the launcher's to say: this only says that a
// controller's view is now in the window, and whose. After the send, because
// until then the view is in no window and the turn has nothing to stand in.
//
// -addSubview: with a view some controller owns, and -setRootViewController:
// with a controller; on the main thread, where UIKit is read and where the
// launch runs. A window the bridge has not adopted yet counts: a guest's
// window is adopted as it is shown, which is the later moment.
void ObjCBridge::noteAControllerViewInItsWindow(void* receiver, const char* sel_name,
                                                const std::vector<uint64_t>& args) {
#if TARGET_OS_IPHONE
    if (!g_controller_view_in_window_hook || !embedded_) return;
    const bool as_root = strcmp(sel_name, "setRootViewController:") == 0;
    const bool inserted = strncmp(sel_name, "insertSubview:", 14) == 0;
    if (!as_root && !inserted && strcmp(sel_name, "addSubview:") != 0) return;
    if (args.size() < 3 || !args[2] || ![NSThread isMainThread]) return;
    static Class const window_class = objc_getClass("UIWindow");
    static Class const view_class = objc_getClass("UIView");
    static Class const controller_class = objc_getClass("UIViewController");
    id arg = (id)(void*)args[2];
    if (!classDescendsFrom(nativeClassOf((const void*)receiver), window_class)) {
        if (!as_root && classDescendsFrom(nativeClassOf(arg), view_class)) {
            // Out of the window, if it was in it.
            aViewIsTakenOut((void*)arg);
            if (!inserted && one_controller_turned_) {
                HostCall outside(*this);
                noteAnUprightViewInAnother(receiver, arg);
            }
        }
        return;
    }
    // In a pool of its own: what this side asks UIKit leaves the controller in
    // the pool, and the guest's may be the one round a whole game's loop.
    @autoreleasepool {
        id controller = nil;
        if (as_root) {
            if (classDescendsFrom(nativeClassOf(arg), controller_class)) controller = arg;
        } else if (classDescendsFrom(nativeClassOf(arg), view_class)) {
            id owner = ((UIView*)arg).nextResponder;
            if ([owner isKindOfClass:controller_class]) controller = owner;
        }
        if (!controller) return;
        // One given to the window as its root is put in by UIKit.
        if (as_root)
            itMayBeHeardOf(((UIViewController*)controller).viewIfLoaded);
        else if (itsWindowNeverHeardOf((const void*)controller))
            return;
        if (!as_root && guestLinkedSdkTold() < 6.0) {
            uint64_t& came = controller_came_[(const void*)controller];
            if (!came) came = ++controllers_came_;
        }
        if (inserted) return;
        g_controller_view_in_window_hook(receiver, (void*)controller);
        noteWhatAControllerEnteredUnder(receiver, (void*)controller);
        if (!as_root) {
            HostCall outside(*this);
            leaveUprightInItsWindow(receiver, (void*)controller);
        }
    }
#else
    (void)receiver;
    (void)sel_name;
    (void)args;
#endif
}

void ObjCBridge::confinePresentedMovie(void* receiver, const char* sel_name,
                                       const std::vector<uint64_t>& args) {
#if TARGET_OS_IPHONE
    if (strcmp(sel_name, "presentMoviePlayerViewControllerAnimated:") != 0) return;
    if (args.size() < 3) return;
    UIViewController* movie = (UIViewController*)(void*)args[2];
    if (![movie isKindOfClass:[UIViewController class]]) return;
    // A controller handed to itself is not presented (see the hook in
    // bindClasses): its view is the guest's to place, with the frame and the
    // turn the guest gave it, and nothing here is to fit it to a window.
    if ((void*)movie == receiver) return;

    // The guest lays everything out for the 320x480 screen it is told about,
    // and its window carries the transform that maps that fiction onto the
    // display. A movie player is the one piece of interface it hands over
    // whole: MediaPlayer builds the thing natively, measures the real UIScreen
    // -- nothing on that path goes through the override -- and comes back with
    // the one size on this device that does not belong to the guest. A
    // splash film played across the entire phone while the rest of the guest
    // sat in its band.
    //
    // Corrected after the fact rather than presented some other way, because
    // what tells the guest the film is over is MediaPlayer's own notification
    // and a presentation of this side's devising posts none of them.
    UIWindow* guest = nil;
    if ([(id)receiver isKindOfClass:[UIViewController class]])
        guest = ((UIViewController*)receiver).viewIfLoaded.window;
    if (!guest) {
        for (auto it = guest_windows_.rbegin(); it != guest_windows_.rend(); ++it) {
            UIWindow* w = (UIWindow*)*it;
            if (!w.hidden) { guest = w; break; }
        }
    }
    if (!guest) return;

    [movie retain];
    [guest retain];
    // Once as soon as the run loop comes back round, and again as the
    // transition settles and as the film starts. Cheap enough to repeat, and
    // there is no callback that means "the presentation has finished moving".
    static const double kTaps[] = {0.0, 0.1, 0.5, 1.2, 2.5};
    __block int remaining = (int)(sizeof kTaps / sizeof *kTaps);
    for (size_t i = 0; i < sizeof kTaps / sizeof *kTaps; ++i) {
        bool first = i == 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(kTaps[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                           confineMovie(movie, guest, first);
                           if (--remaining == 0) {
                               [movie release];
                               [guest release];
                           }
                       });
    }
#else
    (void)receiver;
    (void)sel_name;
    (void)args;
#endif
}

// Whether a controller is the launcher's own rather than the guest's: one
// whose view is on screen in a window the guest never had. A guest that walks
// UIApplication's windows for a root controller can be handed the launcher's
// SwiftUI host -- a guest's own thread can ask it for -view -- and
// everything the bridge does to a guest's root view after that send would be
// done to the launcher's: resized to the guest's 320 points, its safe area
// taken away.
bool ObjCBridge::isLauncherController(void* receiver) const {
#if TARGET_OS_IPHONE
    if (!embedded_ || !receiver) return false;
    if (![(id)receiver isKindOfClass:[UIViewController class]]) return false;
    UIWindow* window = ((UIViewController*)receiver).viewIfLoaded.window;
    if (!window || std::find(guest_windows_.begin(), guest_windows_.end(),
                             (void*)window) != guest_windows_.end())
        return false;
    // A screen of the host's the guest presented, moved to the dialogue
    // window, is the host's however much of the guest is in it -- a guest's
    // subclass of a picker is all of it -- and is laid out at the host's
    // size, which a fit to the guest's points would undo. See
    // Ios32IsMovedToTheHost.
    if (Ios32IsMovedToTheHost((UIViewController*)receiver)) return true;
    // A guest can make a window without adoptWindow, so a window off that
    // list is not proof by itself: the controller tree has to hold nothing
    // of the guest's either. Asked only past the window test, which almost
    // every -view stops at.
    return !const_cast<ObjCBridge*>(this)->guestOwnsController(receiver);
#else
    (void)receiver;
    return false;
#endif
}

// A controller about to be presented, taken out of the parent today's UIKit
// gave it and the era's did not. Shared by the presentation made at once and
// the one that waited its turn (see the modal queue in msgSendBody).
void ObjCBridge::freeForPresentation(void* vc_v) {
#if TARGET_OS_IPHONE
    UIViewController* vc = (UIViewController*)vc_v;
    // A controller that came out of a nib inside another one.
    //
    // Today's nib loader makes such a controller a child of the one
    // it was archived under; the iOS of 2011 had no containment and
    // made it nothing, so an app of that age keeps one in its main
    // nib, holds it in an outlet, and presents it. UIKit now raises
    // "Application tried to present modally a view controller ...
    // that has a parent view controller". So a parent that does not
    // list the controller -- a navigation or tab controller does,
    // and presenting one of those is the guest's own mistake -- is
    // taken away first, which is the state the guest's nib meant.
    if (UIViewController* parent = vc.parentViewController) {
        NSArray* listed = nil;
        if ([parent isKindOfClass:[UINavigationController class]])
            listed = ((UINavigationController*)parent).viewControllers;
        else if ([parent isKindOfClass:[UITabBarController class]])
            listed = ((UITabBarController*)parent).viewControllers;
        if (![listed containsObject:vc]) {
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: %s is presented from under %s, which "
                      @"its nib made its parent; it is taken out "
                      @"first, as the era had it",
                      object_getClassName(vc), object_getClassName(parent));
            }
            [vc willMoveToParentViewController:nil];
            [vc removeFromParentViewController];
        } else if ([parent isKindOfClass:[UITabBarController class]]) {
            // One of a tab bar's own controllers, presented as
            // well. UIKit of 2011 let a tab be lent out that way
            // and gave it back when the presentation ended;
            // a guest may keep its settings as the second tab of
            // its root and present that tab from another
            // screen. So it is lent: out of the tab bar for the
            // length of the presentation, and back at the place
            // it had once nothing presents it.
            lendTabForPresentation((void*)vc, (void*)parent);
        } else {
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: %s is presented from under %s, which "
                      @"lists it among %lu; left where it is",
                      object_getClassName(vc), object_getClassName(parent),
                      (unsigned long)listed.count);
            }
        }
    } else if (getenv("IOS32_PRESENTWATCH")) {
        NSLog(@"ios32: %s is presented with no parent",
              object_getClassName(vc));
    }
    // And a controller whose view the guest already put into another view.
    // The era's modal transition added the presented view to the window,
    // which took it out of wherever it was; today's leaves it there, so the
    // view tree puts the controller below its presenter while the
    // presentation puts it above, and the responder chain runs round the two
    // for ever: -[UIResponder firstResponder] recursed through
    // -nextResponder until the launcher's stack was gone. A "more games"
    // screen did it: its controller added a second controller's view to its
    // own and then presented that second controller from -viewDidAppear:.
    // Taken out first, as the transition of the day would have.
    if (UIView* view = vc.viewIfLoaded; view.superview && !vc.presentingViewController) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
            NSLog(@"ios32: %s is presented with its view inside a %s; it is taken "
                  @"out first, as the era's transition did",
                  object_getClassName(vc), object_getClassName(view.superview));
        }
        [view removeFromSuperview];
    }
#else
    (void)vc_v;
#endif
}

// A UIApplication of the guest's own.
//
// An app of this age could subclass UIApplication and name the subclass to
// UIApplicationMain -- as the principal class, or as the delegate when the
// application was its own. There is one UIApplication in a process and it is
// the launcher's, and -[UIApplication init] raises "There can only be one
// UIApplication instance" for a second, which is where an application that is
// its own delegate ends. A subclass that keeps state in ivars of its own sends
// its setters to the launcher's application, which has no such method.
//
// So the subclass gets an instance UIApplication's -init never runs on:
// allocated as the guest's, initialised by the guest's own -init if it has
// one (its [super init] answered with itself; see msgSendBody), and handed out
// as +sharedApplication to the guest. A message its own classes do not
// implement goes on to the launcher's application.
// A tab bar's own controller, lent out for a presentation and given back.
// See the present arm in msgSendBody. Checked once a second rather than
// hooked, because the guest dismisses it however it likes -- from the
// presenter, from itself, through either spelling -- and the one question
// that matters, whether anything still presents it, UIKit answers directly.
void ObjCBridge::lendTabForPresentation(void* vc_v, void* tabs_v) {
#if TARGET_OS_IPHONE
    UIViewController* vc = (UIViewController*)vc_v;
    UITabBarController* tabs = (UITabBarController*)tabs_v;
    NSMutableArray* rest = [[tabs.viewControllers mutableCopy] autorelease];
    const NSUInteger at = [rest indexOfObject:vc];
    if (at == NSNotFound) return;
    UIViewController* selected = tabs.selectedViewController;
    [vc retain];
    [tabs retain];
    [rest removeObjectAtIndex:at];
    [tabs setViewControllers:rest animated:NO];
    if (selected && selected != vc) tabs.selectedViewController = selected;
    NSLog(@"ios32: tab %lu of %s is presented on its own; lent out of the tab bar "
          @"until it is dismissed", (unsigned long)at, object_getClassName(tabs));
    // Asked a turn at a time; a presentation that never went up is given back
    // on the first one.
    [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer* timer) {
        if (vc.presentingViewController || vc.isBeingPresented || vc.isBeingDismissed) return;
        [timer invalidate];
        if (!vc.parentViewController) {
            NSMutableArray* back = [[tabs.viewControllers mutableCopy] autorelease];
            [back insertObject:vc atIndex:std::min<NSUInteger>(at, back.count)];
            UIViewController* keep = tabs.selectedViewController;
            [tabs setViewControllers:back animated:NO];
            if (keep) tabs.selectedViewController = keep;
        }
        [vc release];
        [tabs release];
    }];
#else
    (void)vc_v;
    (void)tabs_v;
#endif
}

void* ObjCBridge::makeGuestApplication(void* cls_v) {
#if TARGET_OS_IPHONE
    Class cls = (Class)cls_v;
    if (!cls) return nullptr;
    id app = [cls alloc];
    if (!app) return nullptr;
    guest_application_ = (void*)app;
    IMP own = class_getMethodImplementation(cls, @selector(init));
    if (own != class_getMethodImplementation([UIApplication class], @selector(init))) {
        id done = nil;
        @try {
            done = [app init];
        } @catch (NSException* e) {
            NSLog(@"ios32: -[%s init] raised %@", class_getName(cls),
                  ios32::exceptionNameAndReasonForTheLog(e));
        }
        if (done) app = done;
    }
    guest_application_ = (void*)app;
    NSLog(@"ios32: the guest's application is its own %s; UIApplication's own "
          @"-init is not run on it, and what it does not implement goes to the "
          @"launcher's", class_getName(cls));
    return (void*)app;
#else
    (void)cls_v;
    return nullptr;
#endif
}

#if TARGET_OS_IPHONE
// What -[UITabBarController tabBar] is laid out at in a view the bridge has
// just brought to the told screen (fitControllerView): UIKit laid the bar
// along the bottom of the view as it made it, the host's display, and lays it
// out again only at the next pass. An iPhone of iOS 9 made the view the
// screen's size and said 0,519 320x49 for the bar straight after (tools/devprobe,
// fw.uikit.UITabBarController). A bar along the old bottom goes to the new
// one, and one across the old width across the new.
static CGRect tabBarInAFittedView(CGRect bar, CGSize was, CGSize now) {
    if (fabs(CGRectGetMaxY(bar) - was.height) < 0.5) bar.origin.y = now.height - bar.size.height;
    if (fabs(bar.origin.x) < 0.5 && fabs(bar.size.width - was.width) < 0.5) bar.size.width = now.width;
    return bar;
}
#endif

void ObjCBridge::fitControllerView(void* receiver) {
#if TARGET_OS_IPHONE
    const char* spec = screenOverride();
    unsigned want_w = 0, want_h = 0;
    if (!spec || sscanf(spec, "%ux%u", &want_w, &want_h) != 2) return;
    if (![(id)receiver isKindOfClass:[UIViewController class]]) return;
    UIView* view = ((UIViewController*)receiver).viewIfLoaded;
    if (!view) return;
    // One left upright has the size it was made with; see left_upright.mm.
    if ([view.layer valueForKey:@"ios32MadeUpright"] || [view.layer valueForKey:@"ios32LeftUpright"])
        return;

    // A root view nobody gave a size to is one UIKit made, and the only screen
    // UIKit can measure is the real one -- the override answers the guest, and
    // nothing inside the frameworks goes through it. So the guest is handed a
    // view the size of a display it has never been told exists, and everything
    // it then lays out against self.view.bounds is laid out for that display
    // while the window around it is still the 320x480 the guest asked for.
    // A splash film whose AVPlayerLayer is sized this way plays across the
    // whole phone, wider and taller than the app under it.
    //
    // Only a view that is exactly the screen is touched, because that is the
    // one size the guest cannot have chosen. A view controller whose view came
    // from a nib, or one the guest built itself, already measures the fiction.
    //
    // Or exactly the host's scene, which is a size the guest cannot have
    // chosen either and is the one UIKit measures against on a tablet in
    // Split View, where the scene is narrower than the screen it is on.
    CGSize screen = [UIScreen mainScreen].bounds.size;
    double scene_w = 0, scene_h = 0;
    const CGSize scene = hostSceneSize(&scene_w, &scene_h) ? CGSizeMake(scene_w, scene_h)
                                                           : screen;
    CGSize have = view.bounds.size;
    auto either_way = [&](CGSize s) {
        return CGSizeEqualToSize(have, s) ||
               CGSizeEqualToSize(have, CGSizeMake(s.height, s.width));
    };
    if (!either_way(screen) && !either_way(scene)) return;
    // The surface's size, which is the long side across for a landscape app
    // the host is turned for -- except for the view of a UIViewController
    // that is the framework's class itself, in a guest from before iOS 6
    // whose screen still answers upright. On its device -loadView made that
    // view at the application frame, upright, and nothing turned it after: a
    // controller turned its view only where it accepted the orientation, and
    // UIViewController's own answer was portrait and no other. A guest that
    // makes its GL view from that view's bounds made it upright, once, and
    // drew its own turn into it. Given the surface's 480x320 here, it made
    // the GL view 480x320, and when the settle found a controller that
    // refuses the turn and gave the app the upright screen it has on a
    // device, the GL view was made again 320x480 -- which a sample's surface
    // code of the day does not survive: it binds the framebuffer it has just
    // deleted and draws into nothing from then on. Which views those are is
    // aPlainControllersViewIsUpright's to say; IOS32_PLAIN_VIEW_UPRIGHT=0
    // gives every view the surface's size.
    //
    // And the view of a controller of the guest's that accepts no landscape,
    // made once another has been turned: see leavesItsViewUpright.
    const bool left_upright = leavesItsViewUpright(receiver);
    if (left_upright ||
        aPlainControllersViewIsUpright([(id)receiver class] == [UIViewController class],
                                       guestLinkedSdkTold(), screenBoundsUpright())) {
        unsigned up_w = 0, up_h = 0;
        const char* upright = screenBoundsOverride();
        if (upright && sscanf(upright, "%ux%u", &up_w, &up_h) == 2 && up_w && up_h &&
            (up_w != want_w || up_h != want_h)) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 4) {
                NSLog(@"ios32: %s's view is made %ux%u, the upright screen, and not the "
                      @"%ux%u surface: UIKit of the guest's day made it at the application "
                      @"frame and never turned it",
                      object_getClassName((id)receiver), up_w, up_h, want_w, want_h);
            }
            if (left_upright) [view.layer setValue:@YES forKey:@"ios32MadeUpright"];
            want_w = up_w;
            want_h = up_h;
        }
    }
    view.frame = CGRectMake(0, 0, want_w, want_h);
    // And a tab bar controller's bar, which UIKit laid out in the view as it
    // was; see tabBarInAFittedView.
    if ([(id)receiver isKindOfClass:[UITabBarController class]]) {
        UITabBar* bar = ((UITabBarController*)receiver).tabBar;
        const CGRect was = bar.frame;
        const CGRect now = tabBarInAFittedView(was, have, CGSizeMake(want_w, want_h));
        if (!CGRectEqualToRect(was, now)) bar.frame = now;
    }
#else
    (void)receiver;
#endif
}

// Tells the launcher about chrome the guest has just built.
//
// The launcher makes the bars of an app of before iOS 7 opaque unless it asked
// otherwise, because it lays its screens out below one and a translucent bar means
// the screen starts *behind* it instead; see GuestChrome.settleGuestBars. It sweeps at
// launch and cannot catch a controller the guest builds later: a navigation
// controller made the first time a menu is opened keeps a translucent bar, so
// its pane begins at the top of the bar and what the guest placed at the top of
// the pane is under it -- reachable only by pulling it down.
//
// Once per run loop turn at most. A view controller is asked for its view many
// times over, and the sweep walks every window the guest has.
void ObjCBridge::settleGuestChrome(void* receiver) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !g_chrome_hook || !receiver) return;
    // Only the two that carry a bar of their own, and the bars themselves and
    // what goes on them when the guest dresses one. Everything else the sweep
    // would reach anyway through the windows.
    //
    // The second half because a bar is dressed when its screen first loads,
    // and a tab's screen loads when the tab is first chosen -- by UIKit, with
    // no -view of the guest's own to bring this side round. A guest that gives
    // each tab its bar picture in that tab's -viewDidLoad has dressed none of
    // them when the sweep runs as the screen opens.
    if (![(id)receiver isKindOfClass:[UINavigationController class]] &&
        ![(id)receiver isKindOfClass:[UITabBarController class]] &&
        ![(id)receiver isKindOfClass:[UINavigationBar class]] &&
        ![(id)receiver isKindOfClass:[UITabBar class]] &&
        ![(id)receiver isKindOfClass:[UIToolbar class]] &&
        ![(id)receiver isKindOfClass:[UISearchBar class]] &&
        ![(id)receiver isKindOfClass:[UINavigationItem class]]) {
        return;
    }
    settleGuestBarsSoon();
#else
    (void)receiver;
#endif
}

BarWord barWordAfter(BarWord had, bool style, int value, bool seven) {
    if (!style) return value ? BarWord::kYes : BarWord::kNo;
    // From iOS 7 on a style is a colour and nothing else.
    if (seven) return had;
    if (value == 2) return BarWord::kStyle;
    return had == BarWord::kStyle ? BarWord::kNone : had;
}

bool barIsSeenThroughFor(BarWord word, bool seven, bool solid_picture) {
    switch (word) {
        case BarWord::kYes:
        case BarWord::kStyle: return true;
        case BarWord::kNo: return false;
        case BarWord::kNone: break;
    }
    return seven && !solid_picture;
}

#if TARGET_OS_IPHONE
// The word is kept on the bar's own layer, so that it goes when the bar does.
static NSString* const kBarWord = @"ios32BarWord";

// Whether no pixel of a picture lets anything through, which is what makes UIKit
// take a bar that wears it for an opaque one.
static bool hasNoClearPixel(UIImage* picture) {
    CGImageRef image = picture.CGImage;
    if (!image) return false;
    switch (CGImageGetAlphaInfo(image)) {
        case kCGImageAlphaNone:
        case kCGImageAlphaNoneSkipFirst:
        case kCGImageAlphaNoneSkipLast: return true;
        default: break;
    }
    const size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    std::vector<uint8_t> alpha(width * height);
    CGContextRef into = CGBitmapContextCreate(alpha.data(), width, height, 8, width, nullptr,
                                              kCGImageAlphaOnly);
    if (!into) return false;
    CGContextDrawImage(into, CGRectMake(0, 0, width, height), image);
    CGContextRelease(into);
    return std::all_of(alpha.begin(), alpha.end(), [](uint8_t a) { return a == 255; });
}

static UIImage* pictureOfABar(UIView* bar) {
    if ([bar isKindOfClass:[UINavigationBar class]])
        return [(UINavigationBar*)bar backgroundImageForBarMetrics:UIBarMetricsDefault];
    if ([bar isKindOfClass:[UIToolbar class]])
        return [(UIToolbar*)bar backgroundImageForToolbarPosition:UIBarPositionAny
                                                       barMetrics:UIBarMetricsDefault];
    if ([bar isKindOfClass:[UITabBar class]]) return [(UITabBar*)bar backgroundImage];
    return nil;
}
#endif

// Writes down what the guest has just said about seeing through a bar.
//
// The launcher gives every bar of the guest's an appearance and a translucency of
// its own, so by the time either is read back it is the launcher's word and not
// the app's. The app's is taken here, as it is said.
void ObjCBridge::noteABarsWord(void* receiver, const char* sel_name, uint32_t value) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !receiver) return;
    const bool style = strcmp(sel_name, "setBarStyle:") == 0;
    if (!style && strcmp(sel_name, "setTranslucent:") != 0) return;
    id bar = (id)receiver;
    if (![bar isKindOfClass:[UINavigationBar class]] && ![bar isKindOfClass:[UIToolbar class]] &&
        ![bar isKindOfClass:[UITabBar class]])
        return;
    CALayer* layer = [(UIView*)bar layer];
    const BarWord had = BarWord([[layer valueForKey:kBarWord] intValue]);
    const BarWord now = barWordAfter(had, style, style ? int(value) : int(value & 0xff),
                                     guestDrawsBehindItsBars());
    [layer setValue:@(int(now)) forKey:kBarWord];
#else
    (void)receiver;
    (void)sel_name;
    (void)value;
#endif
}

// Whether a bar of the guest's is one its page begins behind: the app's word, or
// what UIKit of the app's SDK made of a bar it said nothing about.
//
// A bar out of a nib was told by UIKit and not by the guest. An old one's says it
// by its style, which stays readable; a later one's says it by a translucency that
// is NO before the launcher has given it one, and that is written down as the
// app's word the first time the bar is asked about.
bool ObjCBridge::barIsSeenThrough(void* bar) {
#if TARGET_OS_IPHONE
    UIView* view = (UIView*)bar;
    if (!view) return false;
    const bool seven = guestDrawsBehindItsBars();
    const bool solid = seven && hasNoClearPixel(pictureOfABar(view));
    NSNumber* said = [view.layer valueForKey:kBarWord];
    if (!said) {
        // All three answer both; none of them inherits it from another.
        UINavigationBar* any = (UINavigationBar*)view;
        BarWord word = BarWord::kNone;
        if (!seven && any.barStyle == UIBarStyleBlackTranslucent) word = BarWord::kStyle;
        if (seven && !solid && !any.isTranslucent) word = BarWord::kNo;
        said = @(int(word));
        [view.layer setValue:said forKey:kBarWord];
    }
    return barIsSeenThroughFor(BarWord(said.intValue), seven, solid);
#else
    (void)bar;
    return false;
#endif
}

void ObjCBridge::settleGuestBarsSoon() {
#if TARGET_OS_IPHONE
    if (!embedded_ || !g_chrome_hook || chrome_settle_pending_) return;
    chrome_settle_pending_ = true;
    dispatch_async(dispatch_get_main_queue(), ^{
        chrome_settle_pending_ = false;
        if (shut_down_ || died_ || !g_chrome_hook) return;
        g_chrome_hook();
    });
#endif
}

void* ObjCBridge::groundOfABar(void* bar) {
#if TARGET_OS_IPHONE
    return bar ? (void*)Ios32GroundOfABar((UIView*)bar) : nullptr;
#else
    (void)bar;
    return nullptr;
#endif
}

bool ObjCBridge::isAFixedSpace(void* item) {
#if TARGET_OS_IPHONE
    return item && isASpace((UIBarButtonItem*)item) && !isASpaceThatGrows((UIBarButtonItem*)item);
#else
    (void)item;
    return false;
#endif
}

// The screen the guest just put up, which nothing else reaches.
//
// settleGuestBars says so itself: what its sweep cannot catch is a navigation
// controller the guest *presents* after the last sweep, because nothing tells
// the launcher that happened. Neither does keepControllerOutOfTheSafeArea,
// which runs when the guest asks a controller for its -view; a controller
// presented from a nib is never asked.
//
// A screen presented that way is both at once. The presented navigation
// controller's UILayoutContainerView is handed the scene's safe area, so UIKit
// lays the bar that far down -- well below where the guest's own screen puts it
// -- while content the nib placed stays where its nib said, and the title and
// back button land on it. With a web view underneath, the bar arrives
// translucent for want of the sweep as well: its background is the page's, and
// it changes as the page scrolls under it.
//
// Both halves on the turn after, because neither answer exists yet at the
// call: the presented view is not in a window, so its safe area reads zero,
// and its bar has not been built.
// Whether a controller about to be presented is the guest's screen.
//
// Asked of the whole tree rather than of the one object, because a storyboard
// presents a plain UINavigationController whose children are the guest's
// classes -- the container is UIKit's and everything inside it is not. The
// launcher's own presentations, and the share sheet and alert controller this
// side deliberately puts up on the host's window, contain none and are left
// alone.
bool ObjCBridge::guestOwnsController(void* controller) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !controller) return false;
    if (![(id)controller isKindOfClass:[UIViewController class]]) return false;
    __block bool guest = false;
    __block void (^look)(UIViewController*) = nil;
    look = ^(UIViewController* vc) {
        if (!vc || guest) return;
        // By classPrefix(), which is the session's from its start. See
        // classPrefixFor for the second launch that read it empty here.
        if (isThisAppsClassName(class_getName([vc class]))) {
            guest = true;
            return;
        }
        for (UIViewController* child in vc.childViewControllers) look(child);
    };
    look((UIViewController*)controller);
    look = nil;
    return guest;
#else
    (void)controller;
    return false;
#endif
}

// The guest's key window: what -[UIApplication keyWindow] is answered with,
// and the window a presentation of the guest's that has none yet is taken to
// be going into (see Ios32StandsAsItIs). Null while the guest has shown none.
void* ObjCBridge::guestKeyWindow() {
    if (guest_windows_.empty()) return nullptr;
    // The last one made key, which is the one -makeKeyAndVisible last
    // named; a guest with two windows means the second.
    //
    // Named, not the last one adopted. A window is adopted when its root
    // controller is set as well, and that is not being made key: a guest
    // shows an overlay window by -setHidden:NO alone, and its controller's
    // -prefersStatusBarHidden asks the key window's root which controller
    // is on top and then asks that one -- which, answered with the overlay,
    // was itself, until the stack ran out.
    void* key = key_window_ && std::find(guest_windows_.begin(), guest_windows_.end(),
                                         key_window_) != guest_windows_.end()
                    ? key_window_
                    : guest_windows_.back();
    // Not a window the guest has let go of, where it has another: on a
    // device that one was deallocated. See takeDownWindowLetGo.
    auto letGo = [&](void* w) {
        return std::find(let_go_windows_.begin(), let_go_windows_.end(), w) !=
               let_go_windows_.end();
    };
    if (!let_go_windows_.empty() && letGo(key)) {
        for (auto it = guest_windows_.rbegin(); it != guest_windows_.rend(); ++it) {
            if (!letGo(*it)) {
                key = *it;
                break;
            }
        }
    }
    return key;
}

void ObjCBridge::settleGuestPresentation(void* presented) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !presented) return;
    if (![(id)presented isKindOfClass:[UIViewController class]]) return;
    // And its shape, where it is a portrait screen put up over a landscape
    // one. On turns of its own: it waits for the transition.
    standAPortraitModalUpright(presented);
    // And its turn, in a window that is upright: UIKit made it as the page came,
    // whether the app had ever asked the controller for its view or not. It does
    // not for a navigation or a tab bar controller it only made to present, and a
    // game that draws its own landscape had every such page on its side
    // (fw.pagewithin.drawn.* in tools/devprobe). Each time it comes: UIKit lays
    // the view level again as it goes up.
    if (!screenFollowsOrientation()) tellControllerWhichWayUp(presented, true);
    // Retained across the hop: this is the guest's controller and the guest is
    // free to dismiss and release it in the same turn it presented it.
    UIViewController* top = [(UIViewController*)presented retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!shut_down_ && !died_) {
            // Every controller the presentation brought with it. A navigation
            // controller is the case that matters -- the inset lands on the
            // container and the children are laid out inside it -- but the
            // walk is the general one, because a tab controller presented the
            // same way has the same two problems.
            __block void (^walk)(UIViewController*) = nil;
            walk = ^(UIViewController* vc) {
                if (!vc) return;
                keepControllerOutOfTheSafeArea((void*)vc);
                for (UIViewController* child in vc.childViewControllers) {
                    walk(child);
                }
                walk(vc.presentedViewController);
            };
            walk(top);
            walk = nil;
            // And the bars it built, which are this year's until the launcher
            // has been round again.
            if (g_chrome_hook) g_chrome_hook();
        }
        [top release];
    });
#else
    (void)presented;
#endif
}

// Turns the main run loop until UIKit has made the transition it was asked for.
//
// UIKit of iOS 7 made a presentation without an animation, and a dismissal, in
// the call that asked for it: the controllers were told, the views changed
// places and the completion was called before it returned. An animated one was
// begun there. Since iOS 8 all of it waits for the end of the turn, and on iOS 9
// still not for an app linked before 8.0 (tools/devprobe's
// fw_present_at_once). Today there is no such difference.
//
// An app of the time goes on as if it were done. A game's plug-in shows a film
// over the world the game draws: it puts the view of a plain controller into
// the window, presents its player on that, and when the film is over dismisses
// the player and takes the view out again on the next line. Put off, the
// dismissal put the view back a moment later, over the game and for good, and
// no touch reached the game again.
//
// UIKit makes what it put off as its loop comes round, so the loop is turned
// here, in a mode of its own that has only what is in the common modes: a timer
// of the guest's default mode does not fire in it. What is in the common modes
// and is not UIKit's waits (in_transition_turn_): this side's pump, the end of
// the turn for the handles (its guest call is not over), the guest's display
// link, its timers and what its threads gave to the main thread.
//
// The turn ends with the transition, and with those the guest asked for in it,
// a second screen from the first one's -viewDidAppear:. Or once the loop has
// had nothing to do for a thirtieth of a second, where UIKit has a reason of
// its own to wait; and at once inside a block of the main queue, which the loop
// does not serve there and UIKit needs. It is made later then, as before.
//
// Not during the launch, which the launcher has things of its own waiting
// behind, and only where the presenter's view is in a window of the guest's.
void ObjCBridge::finishTransition(void* controller, bool up, bool animated) {
#if TARGET_OS_IPHONE
    if (!controller || !embedded_ || shut_down_ || died_ || launch_open_ ||
        !NSThread.isMainThread || !transitionsAreMadeAtOnce(guestLinkedSdkTold()))
        return;
    UIViewController* const vc = (UIViewController*)controller;
    if (in_transition_turn_) {
        transitions_asked_.push_back({(void*)[vc retain], up, animated});
        return;
    }
    // Refused, or put off behind another that is under way.
    if (!vc.presentingViewController || (!up && vc.isBeingPresented)) return;
    UIViewController* seen = up ? vc.presentingViewController : vc;
    while (!up && seen.presentedViewController) seen = seen.presentedViewController;
    UIWindow* const w = seen.viewIfLoaded.window;
    if (!w || std::find(guest_windows_.begin(), guest_windows_.end(), (void*)w) == guest_windows_.end())
        return;
    auto made = [](const TransitionAsked& t) -> bool {
        UIViewController* const it = (UIViewController*)t.controller;
        UIViewController* const by = it.presentingViewController;
        if (!t.up) return !by || (t.animated && by.viewIfLoaded.window);
        // One the guest has taken down again meanwhile is no longer waited for.
        return !by || (it.viewIfLoaded.window && (t.animated || !it.isBeingPresented));
    };
    auto queued = [] {
        size_t n = 0;
        for (NSValue* key in g_modal_queues) n += [g_modal_queues[key] count];
        return n;
    };
    const size_t queued_before = queued();
    auto all_made = [&] {
        for (const TransitionAsked& t : transitions_asked_)
            if (!made(t)) return false;
        return queued() <= queued_before;
    };
    static CFStringRef const mode = [] {
        CFStringRef const own = CFSTR("Ios32TransitionRunLoopMode");
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), own);
        return own;
    }();
    __block bool served = false;
    dispatch_async(dispatch_get_main_queue(), ^{ served = true; });
    const CFTimeInterval began = CACurrentMediaTime();
    int turns = 0, idle = 0;
    transitions_asked_.push_back({(void*)[vc retain], up, animated});
    in_transition_turn_ = true;
    bool whole = all_made();
    // A turn may be somebody else's: the one that turns the scene took the first
    // four once, and the queue was served on the fifth.
    while (!whole && turns < 100 && idle < 8 && (served || (idle < 3 && turns < 20))) {
        ++turns;
        if (CFRunLoopRunInMode(mode, 0.004, true) == kCFRunLoopRunTimedOut) ++idle;
        whole = all_made();
    }
    in_transition_turn_ = false;
    const size_t asked = transitions_asked_.size();
    static std::atomic<uint32_t> said{0};
    if (turns && said.fetch_add(1, std::memory_order_relaxed) < 8) {
        NSLog(@"ios32: the %s of %s%s %s: %d turn(s) of the loop, %.1f ms",
              up ? "presentation" : "dismissal", object_getClassName(vc),
              asked > 1 ? " and what it led to" : "",
              !whole     ? "could not be made before the call returns"
              : animated ? "is begun before the call returns"
                         : "is made before the call returns",
              turns, (CACurrentMediaTime() - began) * 1000);
    }
    for (const TransitionAsked& t : transitions_asked_) [(id)t.controller release];
    transitions_asked_.clear();
    // What was kept from running meanwhile.
    giveToMainLoop(^{});
#else
    (void)controller;
    (void)up;
    (void)animated;
#endif
}

// See the declaration.
bool ObjCBridge::keptForAfterTheTransition(void* target, const void* sel, void* arg) {
#if TARGET_OS_IPHONE
    if (!NSThread.isMainThread || !in_transition_turn_ || ![(id)arg isKindOfClass:NSTimer.class])
        return false;
    id to = [(id)target retain];
    id due = [(id)arg retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (this == g_bridge && !shut_down_ && !died_)
            ((void (*)(id, SEL, id))objc_msgSend)(to, (SEL)sel, due);
        [to release];
        [due release];
    });
    return true;
#else
    (void)target;
    (void)sel;
    (void)arg;
    return false;
#endif
}

// Gives the view of a presented controller that supports no landscape the
// guest's upright screen and a quarter turn, where the guest's window is the
// long side across.
//
// UIKit of the guest's day turned the interface to portrait for a controller
// like that as it was presented -- which was the trick of the time for
// forcing an orientation -- and its view was the whole upright screen. A
// landscape guest can put up a portrait picture that way with buttons along
// its bottom edge, from a nib of 320x480, under a controller whose
// -shouldAutorotateToInterfaceOrientation: is `return NO`. Here the scene is
// the launcher's and is not turned for one screen of the guest's, so today's
// UIKit laid the view out 480x320 with the window: the picture's top 320
// rows, and the buttons a hundred points below the bottom of the screen.
// Nothing could be pressed and the guest never got past it.
//
// The view is turned inside the window in the scene's place: its bounds the
// holder's size transposed, a quarter turn the opposite way to the one that
// makes a landscape view in an upright window, its centre the holder's. What
// the device showed is then all on the screen, on its side to a person who
// has not turned the device, and its controls take touches through the
// transform. A frame UIKit gives the view afterwards -- the holder's bounds,
// at any later layout -- leaves a turned view with the same upright bounds.
//
// Which controller. Before iOS 6 the whole of the question was
// -shouldAutorotateToInterfaceOrientation:, so in a guest linked before it:
// a controller with a method of the guest's own that refuses both
// landscapes. One with no such method is left alone; UIKit took that for
// portrait too, but it is also every controller a landscape guest never
// thought about. Unless the guest did: where it has given everything in the
// view the quarter turn its landscape asks for, it knew the view would come up
// upright, and level here that turn lay the screen on its side. From iOS 6, the controller Ios32StandsAsItIs answers for --
// one whose -supportedInterfaceOrientations leaves out the orientation the
// scene is in -- where it leaves out both landscapes.
//
// Not a view the guest has turned itself. A guest of the era that knew its
// screen would come up on its side set a transform, bounds and centre in
// -viewDidLoad, or sets them again before it dismisses, and what it set is
// its own arrangement: only a level view is turned, and which is
// aPortraitModalOnALandscapeScreen's to say.
//
// After the transition, because a transition animates the view's frame and
// some of them its transform; held weakly meanwhile, as
// tellControllerWhichWayUp holds its controller and for the same reason.
// IOS32_PORTRAIT_MODAL=0 leaves every view as UIKit laid it out.
void ObjCBridge::standAPortraitModalUpright(void* presented) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !presented || deallocating(presented)) return;
    id shown = (id)presented;
    if (![shown isKindOfClass:[UIViewController class]]) return;
    auto tries = std::make_shared<int>(0);
    auto again = std::make_shared<std::function<void()>>();
    ObjCBridge* self_ = this;
    id* slot = new id(nil);
    objc_storeWeak(slot, shown);
    std::shared_ptr<id> weak(slot, [](id* s) {
        objc_storeWeak(s, nil);
        delete s;
    });
    *again = [=]() {
        if (self_->shut_down_ || self_->died_) return;
        id vc = objc_loadWeak(weak.get());
        if (!vc) return;
        UIViewController* c = (UIViewController*)vc;
        UIView* view = c.viewIfLoaded;
        // Three seconds of tries: a transition is done in well under one,
        // and a presentation UIKit put off behind another is made within
        // the modal queue's own bound. One that still says it is being
        // presented after that ended part of the way up, and is decided as
        // it stands if it reached a window at all.
        const bool waiting = !view.window || (c.isBeingPresented && *tries < 60);
        if (waiting) {
            if (++*tries <= 60) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.05 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ (*again)(); });
            }
            return;
        }
        // Dismissed again already, or never presented at all.
        if (!c.presentingViewController) return;
        UIView* holder = view.superview;
        if (!holder) return;
        const long want = hostInterfaceOrientation();
        const CGAffineTransform t = view.transform;
        const CGSize has = view.bounds.size;
        const CGSize around = holder.bounds.size;
        // The shape first, which asks the guest nothing.
        if (!aPortraitModalOnALandscapeScreen(want, true, t.a, t.b, t.c, t.d, t.tx, t.ty,
                                              has.width, has.height, around.width,
                                              around.height).turned) {
            return;
        }
        const bool before_6 = guestLinkedSdkTold() < 6.0;
        bool refuses = false;
        const char* by = "";
        if (before_6) {
            if (self_->guestImplements((void*)vc, "shouldAutorotateToInterfaceOrientation:")) {
                // A guest's BOOL, read as its byte; see guestBoolAsThisSides.
                auto asks = (GuestBOOL (*)(id, SEL, long))objc_msgSend;
                SEL sel = @selector(shouldAutorotateToInterfaceOrientation:);
                refuses = !asks(vc, sel, (long)UIInterfaceOrientationLandscapeRight) &&
                          !asks(vc, sel, (long)UIInterfaceOrientationLandscapeLeft);
                by = "refuses both landscapes";
            } else if (aViewIsLaidOutOnItsSide((__bridge void*)view, true)) {
                refuses = true;
                by = "says nothing of it, with everything in it turned by its guest";
            }
        } else if (Ios32StandsAsItIs(c)) {
            const unsigned long supported = (unsigned long)c.supportedInterfaceOrientations;
            refuses = presentationHasNoWayUp(supported, UIInterfaceOrientationLandscapeRight) &&
                      presentationHasNoWayUp(supported, UIInterfaceOrientationLandscapeLeft);
            by = "supports no landscape";
        }
        const UprightModal to = aPortraitModalOnALandscapeScreen(
            want, refuses, t.a, t.b, t.c, t.d, t.tx, t.ty, has.width, has.height,
            around.width, around.height);
        if (!to.turned) return;
        view.bounds = CGRectMake(0, 0, to.width, to.height);
        view.transform = CGAffineTransformMakeRotation(to.quarter * M_PI_2);
        view.center = CGPointMake(CGRectGetMidX(holder.bounds), CGRectGetMidY(holder.bounds));
        // Marked, so a dump or a later pass can tell this turn from one the
        // guest made.
        [view.layer setValue:@YES forKey:@"ios32PortraitModal"];
        [view setNeedsLayout];
        NSLog(@"ios32: %s is presented on a screen in orientation %ld and %s; UIKit "
              @"turned the interface upright for it, so its view is %@ and a quarter "
              @"turn inside %@, all of it on the screen",
              object_getClassName(c), want, by, NSStringFromCGSize(view.bounds.size),
              NSStringFromCGSize(around));
    };
    dispatch_async(dispatch_get_main_queue(), ^{ (*again)(); });
#else
    (void)presented;
#endif
}

// A presentation of the guest's that UIKit has put off.
//
// -presentViewController: asked for while the presenter is in a transition
// is not made at the call: UIKit hangs it on the transition's coordinator and
// makes it when that is done. Until then the controller is nobody's -- no
// presenter, no parent, no window -- and the end of the session found nothing
// that said to leave it whole. A guest's sign-up screen can be a storyboard
// segue, pressed while the keyboard's password sheet was going; the session
// ended half a second later, the screen was taken apart, and when the sheet's
// transition finished UIKit made the presentation it had kept, walked the
// corpse for its traits and raised "missing its initial trait collection"
// out of the main queue, which ended the launcher.
//
// So such a presentation is written down here, with its presenter, and
// tearDownGuestInstances keeps a controller still waiting whole, as it keeps
// one in a presentation. Retained, because the guest may let go of both
// before UIKit does. One made since, or whose presenter has no transition
// left for it to wait on -- made, or refused for a presenter out of its
// window -- is let go of the next time one is written down.
void ObjCBridge::noteWaitingPresentation(void* shown, void* presenter) {
#if TARGET_OS_IPHONE
    if (!shown || !presenter) return;
    auto still = std::remove_if(
        waiting_presentations_.begin(), waiting_presentations_.end(),
        [](const std::pair<void*, void*>& w) {
            UIViewController* s = (UIViewController*)w.first;
            UIViewController* by = (UIViewController*)w.second;
            if (!s.presentingViewController && by.transitionCoordinator) return false;
            [s release];
            [by release];
            return true;
        });
    waiting_presentations_.erase(still, waiting_presentations_.end());
    waiting_presentations_.emplace_back([(id)shown retain], [(id)presenter retain]);
    NSLog(@"ios32: a presentation of %s on %s waits for a transition under way",
          object_getClassName((id)shown), object_getClassName((id)presenter));
#else
    (void)shown;
    (void)presenter;
#endif
}

// Where a navigation bar stands, and where the page under it begins.
//
// The bar of iOS 26 and later is 54 points high and begins 10 points down its
// controller's view, or at the top inset where that is more. An iPhone 5's was 44 high
// under a status bar of 20: both end at 64. But the page begins at the inset and the bar's
// height, so with no inset, which is what a guest's has here, it began at 54 and had its
// first ten points under the bar. An inset of those ten puts the page where the bar
// ends, and leaves the bar where it is.
//
// So a guest's navigation controller has that inset from when it is made, for as long as
// its bar is shown (installEraUIKitDefaults has -setNavigationBarHidden:animated: tell).
// What it has is noted on the controller: whoever takes back the scene's inset
// below, or in GuestTransition.takeBackTheSafeArea, leaves this one.
//
// How far down that is, is read off a controller nobody has done anything to. It is 0
// where a bar begins at the inset, as up to iOS 18, and nothing is given then.
#if TARGET_OS_IPHONE
static char kIos32BarsInset;
static char kIos32KeptOut;
// What keepControllerOutOfTheSafeArea last took a controller's part of the scene's insets back with,
// and what the view answered before that.
static char kIos32TakenBack, kIos32BeforeThat;
// What a page has at its foot for a toolbar it goes on under: see foot_bars.mm.
static char kIos32FootsInset;
static CGFloat g_bars_top = 0;

static void learnWhereABarStands() {
    UINavigationController* const plain = [[UINavigationController alloc] init];
    g_bars_top = MAX(0, plain.navigationBar.frame.origin.y);
    [plain release];
}

static void noteTheBarsInset(UIViewController* vc, CGFloat inset) {
    objc_setAssociatedObject(vc, &kIos32BarsInset, @(inset), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static CGFloat insetOfTheFoot(UIViewController* page) {
    return [objc_getAssociatedObject(page, &kIos32FootsInset) doubleValue];
}

static bool hasItsBarsInsetNoted(UIViewController* vc) {
    return objc_getAssociatedObject(vc, &kIos32BarsInset) != nil;
}

// The one a controller is to have with its bar shown or hidden. Without a bar it is
// nothing, or the status bar's for one that is presented: see
// keepControllerOutOfTheSafeArea.
static CGFloat insetForABar(UINavigationController* nav, bool hidden, bool status_bar) {
    if (!hidden) return g_bars_top;
    return status_bar && nav.presentingViewController && !nav.parentViewController ? 20 : 0;
}

static void giveTheBarItsInset(UINavigationController* nav, bool hidden, bool status_bar) {
    const CGFloat now = insetForABar(nav, hidden, status_bar);
    UIEdgeInsets more = nav.additionalSafeAreaInsets;
    more.top += now - (CGFloat)insetKeptForABar((const void*)nav);
    noteTheBarsInset(nav, now);
    if (!UIEdgeInsetsEqualToEdgeInsets(more, nav.additionalSafeAreaInsets)) nav.additionalSafeAreaInsets = more;
}

// Whether one of a tab bar controller's pages has a bar with an inset of its own.
static bool aTabHasItsBarsInset(UIViewController* vc) {
    if (![vc isKindOfClass:[UITabBarController class]]) return false;
    for (UIViewController* one in ((UITabBarController*)vc).viewControllers) {
        if (insetKeptForABar((const void*)one) > 0) return true;
    }
    return false;
}
#endif

double insetKeptForABar(const void* controller) {
#if TARGET_OS_IPHONE
    if (controller) return [objc_getAssociatedObject((id)controller, &kIos32BarsInset) doubleValue];
#else
    (void)controller;
#endif
    return 0;
}

#if TARGET_OS_IPHONE
// What a controller's insets have in them beside its bar's own, which comes and goes with the bar.
static UIEdgeInsets besideItsBarsInset(UIViewController* vc) {
    UIEdgeInsets more = vc.additionalSafeAreaInsets;
    more.top -= (CGFloat)insetKeptForABar((const void*)vc);
    return more;
}
#endif

// Keeps a guest view controller clear of a safe area it has already been kept
// clear of.
//
// UIKit gives a view controller's view the *scene's* insets -- 62 points at the
// top of an iPhone 17 Pro -- and lays the controller's own chrome out below
// them. The guest's window is not at the top of the screen, though: the
// launcher fits it under its own bar, so the notch was accounted for before the
// guest saw anything, and the window itself reports insets of zero. Applying
// them again inside it pushes the guest's chrome down into its own content by
// that much.
//
// A navigation controller with the bar across the top of its pane shows it:
// given a 62-point top inset the bar is laid out at y=62, across whatever the
// guest put on that row, and the back button on the screens below it is inset
// the same way.
//
// Measured and cancelled rather than assumed: `safeAreaInsets` already includes
// whatever was cancelled last time, so the natural value is the difference, and
// setting it again to the same cancellation costs nothing. That makes this safe
// to call on every -view, which is the one moment a controller is certain to
// have one.
void ObjCBridge::keepControllerOutOfTheSafeArea(void* receiver) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !receiver) return;
    if (![(id)receiver isKindOfClass:[UIViewController class]]) return;
    UIViewController* vc = (UIViewController*)receiver;
    // Before it has a view too: one that is presented may get it later than this.
    objc_setAssociatedObject(vc, &kIos32KeptOut, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView* v = vc.viewIfLoaded;
    if (!v) return;
    // A child's inset is its container's doing, and it is real: the bar above
    // it takes that space here exactly as it did on the guest's own phone.
    // Only the controller at the top of the tree is handed the scene's, so
    // that is the only one to take anything back -- and taking it back there
    // corrects every child at once, because what a child is handed is measured
    // from its container.
    //
    // A web view that fills the screen is what says so. iOS 7 gave its scroll
    // view a 64-point top inset for the status bar and the bar together, which
    // is why the page began below them; cancelling the child's 64 throws that
    // away and the first line of the text comes up underneath the bar.
    if (vc.parentViewController) {
        // Including one cancelled while it stood alone: a controller acquires
        // a parent after its view exists, and the number that was right then
        // is wrong now. What it has for a bar stays.
        if (hasItsBarsInsetNoted(vc))
            noteTheBarsInset(vc, insetForABar((UINavigationController*)vc,
                                              ((UINavigationController*)vc).navigationBarHidden, false));
        const UIEdgeInsets own = UIEdgeInsetsMake(insetKeptForABar(receiver), 0, insetOfTheFoot(vc), 0);
        if (!UIEdgeInsetsEqualToEdgeInsets(vc.additionalSafeAreaInsets, own)) {
            vc.additionalSafeAreaInsets = own;
        }
        return;
    }
    // In a window only. Out of one UIKit works nothing out: the view goes on
    // answering what it last had, whatever is set here, and the difference is
    // no inset of anybody's. A controller of 2008 with two navigation
    // controllers to flip between asks for the hidden one's -view a few times
    // a flip, and each took the last cancellation for the scene's own and gave
    // back the twenty points of the status bar once more, until the bar came
    // back fifty points down its page.
    if (!v.window) return;
    const UIEdgeInsets have = v.safeAreaInsets;
    const UIEdgeInsets add = vc.additionalSafeAreaInsets;
    const UIEdgeInsets natural = UIEdgeInsetsMake(
        have.top - add.top, have.left - add.left,
        have.bottom - add.bottom, have.right - add.right);
    if (natural.top == 0 && natural.left == 0 && natural.bottom == 0 &&
        natural.right == 0) {
        // Nothing to take back, and nothing that stays taken back either: see
        // installTheWatchOnTheSafeArea.
        if (add.top < 0 || add.left < 0 || add.bottom < 0 || add.right < 0)
            vc.additionalSafeAreaInsets = UIEdgeInsetsMake(insetKeptForABar(receiver), 0, 0, 0);
        return;
    }
    // Zero for a controller whose view simply fills the window, and the era's
    // status bar for one that positions a bar of its own from this number.
    //
    // A navigation controller puts its bar at the top inset, and in 2013 that
    // was twenty points -- the status bar the guest asked for and still
    // believes in. A nib of that year lays its content at y=64, which is the
    // status bar and the bar together, so a bar at zero leaves a white strip
    // between the two and a bar at twenty meets it exactly. UIKit paints the
    // bar's background up through the inset, so the strip is the bar's own
    // colour rather than a gap -- which is the picture an iPhone of that year
    // drew.
    //
    // Only for the two controllers that carry a bar. Everything else lays its
    // view out from zero whatever this says, and an app of this era reads
    // safeAreaInsets nowhere.
    //
    // Today's bar is ten points higher than that one was, and ends at y=64 with an
    // inset of its own: see insetForABar. A tab bar controller leaves it to its pages'.
    CGFloat keep_top = 0;
    if (hasItsBarsInsetNoted(vc)) {
        keep_top = insetForABar((UINavigationController*)vc, ((UINavigationController*)vc).navigationBarHidden,
                                !guestHidesTheStatusBar());
        noteTheBarsInset(vc, keep_top);
    } else if (aTabHasItsBarsInset(vc)) {
        keep_top = 0;
    } else if (([(id)receiver isKindOfClass:[UINavigationController class]] ||
         [(id)receiver isKindOfClass:[UITabBarController class]]) &&
        !guestHidesTheStatusBar()) {
        keep_top = 20;
    }
    const UIEdgeInsets want = UIEdgeInsetsMake(keep_top - natural.top, -natural.left,
                                               -natural.bottom, -natural.right);
    if (UIEdgeInsetsEqualToEdgeInsets(add, want)) return;
    if (safe_area_cancelled_.insert((const void*)receiver).second) {
        NSLog(@"ios32: %s was handed a safe area of %.0f/%.0f/%.0f/%.0f inside a "
              @"window that has none; taking it back",
              object_getClassName(vc), natural.top, natural.left,
              natural.bottom, natural.right);
    }
    vc.additionalSafeAreaInsets = want;
    objc_setAssociatedObject(vc, &kIos32TakenBack, [NSValue valueWithUIEdgeInsets:besideItsBarsInset(vc)],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(vc, &kIos32BeforeThat, [NSValue valueWithUIEdgeInsets:have],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#else
    (void)receiver;
#endif
}

// See installTheWatchOnTheSafeArea. On a turn of its own: UIKit is in the middle of
// handing the insets down the tree. Of the presented ones only those that were dealt with
// before, which leaves out what UIKit itself puts over the guest. Of the others those
// whose insets were taken back here, for an app that asked for the view: the launcher goes
// by what it took back itself and passes them over. A view that is being covered goes on
// naming the insets it had before that, which are not to be taken back a second time.
void ObjCBridge::measureTheSafeAreaAfresh(void* controller) {
#if TARGET_OS_IPHONE
    if (!embedded_ || shut_down_ || died_ || !controller) return;
    UIViewController* const vc = (UIViewController*)controller;
    UIView* const v = vc.viewIfLoaded;
    if (!v.window || vc.parentViewController ||
        std::find(guest_windows_.begin(), guest_windows_.end(), (void*)v.window) == guest_windows_.end()) {
        return;
    }
    const UIEdgeInsets own = UIEdgeInsetsMake(insetKeptForABar(controller), 0, 0, 0);
    if (UIEdgeInsetsEqualToEdgeInsets(v.safeAreaInsets, own)) return;
    NSValue* const taken = objc_getAssociatedObject(vc, &kIos32TakenBack);
    NSValue* const before = objc_getAssociatedObject(vc, &kIos32BeforeThat);
    const bool here = vc.presentingViewController
                          ? objc_getAssociatedObject(vc, &kIos32KeptOut) != nil
                          : taken && UIEdgeInsetsEqualToEdgeInsets(taken.UIEdgeInsetsValue, besideItsBarsInset(vc));
    if (!here) {
        if (!vc.presentingViewController) settleGuestBarsSoon();
    } else if (vc.presentingViewController ||
               !UIEdgeInsetsEqualToEdgeInsets(before.UIEdgeInsetsValue, v.safeAreaInsets)) {
        [vc retain];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!shut_down_ && !died_) keepControllerOutOfTheSafeArea((void*)vc);
            [vc release];
        });
    }
#else
    (void)controller;
#endif
}

// Tells a guest view controller which way up it is, because UIKit no longer
// does.
//
// An app of this era learns its orientation from four callbacks --
// shouldAutorotateToInterfaceOrientation:, willRotateToInterfaceOrientation:
// duration:, willAnimateRotationToInterfaceOrientation:duration: and
// didRotateFromInterfaceOrientation:. UIKit stopped sending every one of them
// in iOS 8. Nothing replaced them for such an app either: the modern callback
// is viewWillTransitionToSize:withTransitionCoordinator:, and a controller
// written in 2010 does not implement it. So a guest that lays itself out from
// the orientation it was last told about is laid out from whatever it was
// initialised with, for ever.
//
// A menu that is built landscape and then waits to be rotated shows it: it
// ships both sets of artwork and picks by the orientation it was last told.
// Never rotated, it builds a 480x320 menu inside the guest's 320x480 window,
// and the right-hand side of it runs off the screen.
//
// Sent from the main queue rather than from inside the send that triggered it:
// the guest is part way through building the controller here, and what these
// callbacks do is re-lay it out. Waiting for the view to reach a window is the
// same wait UIKit had -- it rotated a controller as it presented it, not as it
// allocated it -- and it is bounded, because a controller that is built and
// never shown must not hold a timer for the rest of the session.
// And the same for the application delegate, which learns the orientation the
// same way and is told by nobody either.
//
// -application:willChangeStatusBarOrientation:duration: and
// -application:didChangeStatusBarOrientation: were how an app of this era found
// out; both went with the status bar orientation API and a scene-based process
// receives neither. On the phone these apps were written for the pair fired
// during launch, as the status bar settled -- so a delegate that keeps its own
// copy of the orientation had one, and here it has whatever it was initialised
// with.
//
// Once per session, and only where the delegate asked for them.
void ObjCBridge::tellDelegateWhichWayUp() {
#if TARGET_OS_IPHONE
    if (told_delegate_orientation_ || !launched_delegate_) return;
    told_delegate_orientation_ = true;
    id del = (id)launched_delegate_;
    SEL will = @selector(application:willChangeStatusBarOrientation:duration:);
    SEL did = @selector(application:didChangeStatusBarOrientation:);
    if (![del respondsToSelector:will] && ![del respondsToSelector:did]) return;
    const long now = hostInterfaceOrientation();
    dispatch_async(dispatch_get_main_queue(), ^{
        if (shut_down_ || died_) return;
        UIApplication* app = UIApplication.sharedApplication;
        NSLog(@"ios32: telling %s the status bar is orientation %ld, which "
              @"UIKit no longer does", object_getClassName(del), now);
        if ([del respondsToSelector:will]) {
            ((void (*)(id, SEL, id, long, double))objc_msgSend)(del, will, app,
                                                                now, 0.0);
        }
        if ([del respondsToSelector:did]) {
            // The argument is the orientation it was *before*; a delegate that
            // compares reads the new one off UIApplication itself. And before
            // the bar settled during launch it was upright, as every status
            // bar began: handed `now`, a delegate that lays itself out where
            // the two differ saw a bar that had not moved. Told once a
            // session, so there is never a turn before this one.
            const long was = orientationTurnedFrom(false, 0, now);
            ((void (*)(id, SEL, id, long))objc_msgSend)(del, did, app, was);
        }
    });
#endif
}

// A URL whose scheme the guest declares itself, delivered back to the guest.
//
// An app of this era navigates by asking the system to open a URL of its own:
// a menu button ends in -openURL: with a scheme the app's own Info.plist claims
// under CFBundleURLTypes. On a phone the system looks that scheme up, finds the
// app that is already running, and calls its delegate straight back. Here the
// running app is the launcher, the scheme belongs to nobody iOS has heard of,
// and the open does nothing at all -- so the button runs its handler, returns
// YES, and the screen never changes.
//
// So the lookup is done on this side, against the guest's own declaration, and
// only for a scheme the guest claims: anything else is still somebody else's
// URL and still goes out to iOS.
//
// Queued rather than called inline. -openURL: returns before the delegate is
// called on a device -- it is the system that calls back, on a later turn of
// the run loop -- and a guest re-entered inside the send it is still in would
// be pushing a view controller from inside its own button handler.
// Whether the guest's own Info.plist claims this URL's scheme.
bool ObjCBridge::guestClaimsURL(void* url_v) {
#if TARGET_OS_IPHONE
    NSURL* url = (NSURL*)url_v;
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!url || !bundle) return false;
    NSString* scheme = url.scheme;
    if (scheme.length == 0) return false;
    id types = bundle.infoDictionary[@"CFBundleURLTypes"];
    if (![types isKindOfClass:[NSArray class]]) return false;
    for (id entry in (NSArray*)types) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        id list = ((NSDictionary*)entry)[@"CFBundleURLSchemes"];
        if (![list isKindOfClass:[NSArray class]]) continue;
        for (id one in (NSArray*)list) {
            // Compared without case, the way the system compares one.
            if ([one isKindOfClass:[NSString class]] &&
                [(NSString*)one caseInsensitiveCompare:scheme] == NSOrderedSame) {
                return true;
            }
        }
    }
    return false;
#else
    (void)url_v;
    return false;
#endif
}

bool ObjCBridge::openURLInsideTheGuest(void* url_v) {
#if TARGET_OS_IPHONE
    NSBundle* bundle = (NSBundle*)guestBundle();
    if (!bundle || !guestClaimsURL(url_v)) return false;
    // The bundle identifier the system would name as the opener: this app
    // opened its own URL, so it is its own source.
    return tellGuestToOpen(url_v, (void*)(bundle.bundleIdentifier ?: @""));
#else
    (void)url_v;
    return false;
#endif
}

bool ObjCBridge::tellGuestToOpen(void* url_v, void* from_v) {
#if TARGET_OS_IPHONE
    NSURL* url = (NSURL*)url_v;
    NSString* from = (NSString*)from_v;
    id del = (id)launched_delegate_;
    if (!url || !del) return false;
    // The three spellings, newest first, which is the order UIKit tries them
    // in -- and it calls exactly one. An app of 2011 implements the older two
    // and not the newest.
    SEL modern = @selector(application:openURL:options:);
    SEL sourced = @selector(application:openURL:sourceApplication:annotation:);
    SEL legacy = @selector(application:handleOpenURL:);
    SEL use = [del respondsToSelector:modern]    ? modern
              : [del respondsToSelector:sourced] ? sourced
              : [del respondsToSelector:legacy]  ? legacy
                                                 : nullptr;
    if (!use) {
        // Declared the scheme and cannot be told about it. Handing the URL to
        // iOS instead would be no better, but it is what would have happened
        // without this, so say why nothing is going to happen.
        NSLog(@"ios32: %@: is the guest's to open, but its delegate answers "
              @"to none of the three openURL callbacks",
              url.scheme);
        return false;
    }
    NSLog(@"ios32: %@ is the guest's to open; -[%s %s]",
          url, object_getClassName(del), sel_getName(use));
    UIApplication* app = UIApplication.sharedApplication;
    queueHostWork(^{
        if (shut_down_ || died_) return;
        if (use == modern) {
            ((BOOL (*)(id, SEL, id, id, id))objc_msgSend)(
                del, use, app, url, from ? @{UIApplicationOpenURLOptionsSourceApplicationKey : from} : @{});
        } else if (use == sourced) {
            ((BOOL (*)(id, SEL, id, id, id, id))objc_msgSend)(del, use, app, url,
                                                              from, nil);
        } else {
            ((BOOL (*)(id, SEL, id, id))objc_msgSend)(del, use, app, url);
        }
    });
    return true;
#else
    (void)url_v;
    (void)from_v;
    return false;
#endif
}

// See appearing_. The four calls a controller's appearance is made of, as
// UIKit sends them to the guest's own methods; a controller's -dealloc ends
// whatever it was in.
void ObjCBridge::noteDelayedPerform(const void* target) {
    if (!target) return;
    std::lock_guard<std::mutex> held(delayed_mutex_);
    // Kept in bounds by forgetting what is no longer an object; whatever is
    // still one may yet have a perform pending.
    if (delayed_targets_.size() >= 1024) {
        for (auto it = delayed_targets_.begin(); it != delayed_targets_.end();) {
            it = isNativeObject(*it) ? std::next(it) : delayed_targets_.erase(it);
        }
    }
    delayed_targets_.insert(target);
}

size_t ObjCBridge::cancelDelayedPerforms() {
    std::unordered_set<const void*> targets;
    {
        std::lock_guard<std::mutex> held(delayed_mutex_);
        targets.swap(delayed_targets_);
    }
    size_t asked = 0;
    for (const void* t : targets) {
        if (!isNativeObject(t)) continue;
        [NSObject cancelPreviousPerformRequestsWithTarget:(id)t];
        ++asked;
    }
    return asked;
}

void ObjCBridge::noteAppearanceCall(const void* controller, const std::string& selector) {
    if (!controller || ![NSThread isMainThread]) return;
    if (selector == "viewWillAppear:") {
        appearing_.insert(controller);
    } else if (selector == "viewDidAppear:") {
        appearing_.erase(controller);
        appeared_.insert(controller);
    } else if (selector == "viewWillDisappear:" || selector == "viewDidDisappear:" ||
               selector == "dealloc") {
        appearing_.erase(controller);
        appeared_.erase(controller);
        if (selector == "dealloc") moved_.erase(controller);
    }
}

// A window that is given a root controller whose view is in it already.
//
// An app that lays a library's page over its game puts the page's view straight
// into the window, which has no root. On a device the page's controller is told
// once that it appears, and once that it goes, when the app takes the view out
// (fw.added.*, tools/devprobe/cases/fw_added_to_shown.m). Here the launcher
// makes that controller the window's root at the next settle, and UIKit takes
// the view out and puts it back in a holder of its own: it says that the
// controller goes, that it will appear, a moment later that it is gone, and at
// the end of the appearance the launcher closes for it that it will and that it
// did. A library that makes a page's contents in -viewWillAppear: made them
// twice, and the second stood over the game once the first had been taken down.
//
// So the controllers in the view are noted as it is moved, and from then on hear
// only what they have not heard. What is said inside the move is kept back by
// setQuietDisappearance; and once UIKit says that one goes with no move under
// way, that is meant, and what follows is as well.
void ObjCBridge::controllersAreMoved(void* view) {
#if TARGET_OS_IPHONE
    if (!view || ![NSThread isMainThread]) return;
    @autoreleasepool {
        // Bounded: a window's views, not a table of them.
        std::vector<UIView*> look{(UIView*)view};
        for (size_t i = 0; i < look.size() && look.size() < 4096; ++i) {
            UIResponder* const next = look[i].nextResponder;
            if ([next isKindOfClass:UIViewController.class]) moved_.insert((const void*)next);
            for (UIView* sub in look[i].subviews) look.push_back(sub);
        }
    }
#else
    (void)view;
#endif
}

bool ObjCBridge::saidOfAMoveAlone(const void* controller, const std::string& selector) {
    if (moved_.empty() || !moved_.count(controller)) return false;
    if (selector == "viewWillAppear:")
        return appearing_.count(controller) || appeared_.count(controller);
    if (selector == "viewDidAppear:") return appeared_.count(controller) != 0;
    return selector == "viewDidDisappear:";
}

void ObjCBridge::noteItGoes(const void* controller) {
    if (quietDisappearance()) return;
    went_ = controller;
    moved_.erase(controller);
}

void ObjCBridge::tellControllerWhichWayUp(void* receiver, bool came_again) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !receiver) return;
    id vc = (id)receiver;
    if (![vc isKindOfClass:[UIViewController class]]) return;
    // Only an app that asks. A controller with no opinion about rotation is one
    // these callbacks would say nothing to.
    if (![vc respondsToSelector:@selector(shouldAutorotateToInterfaceOrientation:)])
        return;
    if (rotation_told_.count((const void*)receiver) && !came_again) return;
    // Nor one whose view a later controller was given: UIKit turned the
    // controller the view knows, and neither asked the other nor told it
    // anything (tools/devprobe/cases/fw_shared_view.m, on an iPhone 5). One
    // such controller's -willRotate gives the view its size in pixels, for a
    // device on which it is the only one, and twice as large a view showed the
    // game a quarter of its page, on its side.
    if (itsViewIsAnothers((UIViewController*)vc)) return;
    // Nor one whose view was in its window before it: see aControllerIsGivenAView.
    if (itsWindowNeverHeardOf((const void*)vc)) return;
    rotation_told_.insert((const void*)receiver);

    tellDelegateWhichWayUp();

    // Held through a shared_ptr rather than a __block block variable: a block
    // that re-arms itself has to outlive the stack frame it was written in, and
    // a __block variable still holding the *stack* copy dispatches a dangling
    // one the second time round. That is a fault in _Block_copy with nothing in
    // it to say where it came from.
    auto tries = std::make_shared<int>(0);
    auto again = std::make_shared<std::function<void()>>();
    // Whether the telling has been made, or given up: it is made once, and
    // it can be made from two places. See
    // tellControllerAsItsViewGoesIntoItsWindow.
    auto told = std::make_shared<bool>(false);
    ObjCBridge* self_ = this;
    // And the controller through a weak reference, not the pointer: the
    // retries run for a second and a controller can be gone well inside it.
    // With one dismissed in that second, the next retry sends -viewIfLoaded to
    // the freed block, which takes the launcher down in objc_msgSend. A weak
    // reference reads nil once -dealloc has begun.
    id* slot = new id(nil);
    objc_storeWeak(slot, vc);
    std::shared_ptr<id> weak(slot, [](id* s) {
        objc_storeWeak(s, nil);
        delete s;
    });
    *again = [=]() {
        if (self_->shut_down_ || self_->died_) return;
        // Once. The telling may have been made already, as the controller's
        // view went into its window, and this is then the queued one coming
        // round; and a telling under way is not begun again by a callback it
        // sends. One put off below is not made yet, and says so.
        if (*told) return;
        *told = true;
        // And no longer waiting to be made, unless it is put off.
        struct Forget {
            ObjCBridge* bridge;
            const void* controller;
            std::shared_ptr<bool> told;
            ~Forget() {
                if (*told) bridge->rotation_waiting_.erase(controller);
            }
        } forget{self_, (const void*)receiver, told};
        // Retained and autoreleased into the main queue's pool, which outlasts
        // this turn.
        id vc = objc_loadWeak(weak.get());
        if (!vc) return;
        TurnTeller::Telling telling(self_->turn_teller_);
        UIViewController* c = (UIViewController*)vc;
        // Given to a later one since this was queued. Not counted as told: the
        // guest may give it a view of its own yet.
        if (itsViewIsAnothers(c)) {
            self_->rotation_told_.erase((const void*)vc);
            return;
        }
        if (!c.viewIfLoaded.window) {
            // Not on screen yet. Twenty tries at 50 ms is a second, which is
            // longer than a present takes and short enough to give up on a
            // controller that is never shown.
            if (++*tries < 20) {
                *told = false;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)(0.05 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ (*again)(); });
            }
            return;
        }
        // The orientation it is actually in, and only that one. A controller
        // that refuses it is a screen the system it was written for would have
        // turned the phone for -- presenting a landscape-only view over a
        // portrait app rotated the whole interface and turned it back on
        // dismissal. Turning the guest's window here was tried and is wrong:
        // the window is the whole app, so a portrait game goes on its side
        // underneath its own landscape menu. Nothing is said to a controller
        // that will not have the orientation it is in, because there is nothing
        // true to say to it.
        const long want = hostInterfaceOrientation();
        // Nor one it has been told already: a turn after the launch, the app's
        // own (onGuestSetsItsDevice) or the device's, while this was waiting.
        // One presented again has heard it, and is owed the turn of its view alone.
        const bool heard = self_->controllerTurnedTo((const void*)vc, want);
        if (heard && !came_again) return;
        // From iOS 6 the question was the mask, and a controller whose mask
        // leaves this orientation out was neither turned nor told, whatever
        // it says to the older question. A game answers 3, the number of its
        // landscape, which as a mask is portrait alone; an iPhone 5 on iOS 9
        // leaves its view upright (fw.turned.number.gl in tools/devprobe),
        // and it draws its own world a quarter round in it. Turned as well,
        // its menu lay on its side.
        if (self_->guestImplements((__bridge void*)vc, "supportedInterfaceOrientations")) {
            const unsigned long allows =
                ((NSUInteger (*)(id, SEL))objc_msgSend)(vc, @selector(supportedInterfaceOrientations)) & 0x1eul;
            if (aRootRefusesTheBarOrientation(static_cast<int>(want), guestLinkedSdkTold() < 6.0, allows)) {
                NSLog(@"ios32: %s is told nothing about orientation %ld and its view is left as it "
                      @"stands: from iOS 6 its mask decided, and that is 0x%lx",
                      object_getClassName(c), want, allows);
                return;
            }
        }
        // A guest's BOOL, read as its byte; see guestBoolAsThisSides.
        auto asks = (GuestBOOL (*)(id, SEL, long))objc_msgSend;
        if (!asks(vc, @selector(shouldAutorotateToInterfaceOrientation:), want))
            return;
        // Nor anything to one that is upright. A controller of this era began
        // life portrait, and UIKit turned it -- with these three callbacks --
        // only on the way to some other orientation; a portrait app launched
        // portrait was asked and never turned. A guest's
        // -didRotateFromInterfaceOrientation: can register with a service
        // which its startup has not made yet at this point, and fault on the
        // null service.
        if (want == UIInterfaceOrientationPortrait) return;
        // Nor to the controller of a guest that turns its own picture in the
        // upright view it started with. Its yes is to the landscape the guest
        // put the bar in itself, and the launcher's settle has read it as an
        // answer about the bar (see aGuessedLandscapeIsTheGuestsOwnTurn): on
        // its device the app started upright and nothing was turned for it.
        // The turn below would lay its GL view the long side across by
        // another road, which is the one shape the guest does not draw for.
        if (keepsItsUprightView((const void*)vc)) {
            NSLog(@"ios32: %s is told nothing about orientation %ld and its view is "
                  @"left upright: the guest turns its own picture in it",
                  object_getClassName(c), want);
            return;
        }
        // Nor yet, while the window is the long side across on a guest screen
        // that is upright. That is a window the launcher has not put back:
        // UIKit lays a window out for its landscape scene as a root controller
        // is handed to it, and the settle then gives it the guest screen's
        // upright shape again with a turn. A controller asked in between has
        // its view 1024x768 in a 1024x768 window, so "not upright" and left
        // unturned -- and fifty milliseconds later the window is 768x1024
        // again, the view with it, and the guest's 1024x768 views inside it lie
        // on their side. Asked again once the window is upright.
        {
            unsigned sw = 0, sh = 0;
            if (const char* spec = ios32::screenOverride()) sscanf(spec, "%ux%u", &sw, &sh);
            const CGSize shape = c.viewIfLoaded.window.bounds.size;
            if (sh > sw && shape.width > shape.height + 0.5) {
                if (++*tries < 20) {
                    *told = false;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                                 (int64_t)(0.05 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{ (*again)(); });
                    return;
                }
                NSLog(@"ios32: %s's window stayed the long side across on an upright "
                      @"guest screen for a second; deciding its turn as it stands",
                      object_getClassName(c));
            }
        }
        // Nor to a controller the window of its day did not turn, whose view
        // the guest turned itself for that reason. That window turned its
        // root, or the controller of the first controller-backed view put
        // into it, and what that one presented or held; a second
        // controller's view added straight to the window was left as it
        // stood, so a library that shows its panel that way puts the quarter
        // turn on the panel's view by hand. One such panel's -willRotate
        // frames its view and the skin inside it to the landscape screen,
        // for the day it is the controller the window turns: sent to the
        // view its own turn is on, the frame transposed the bounds and moved
        // the centre, and the panel stood shifted up and to the left and cut,
        // its button's touch area off its picture. Nothing puts that back,
        // since a turned view is not ToldSizeGuard's. Which controller that
        // is, is aSelfTurnedViewIsToldTheTurn's to say; a root, a first
        // controller, a presented one and a child are told as before,
        // whatever is on their views.
        //
        // The same where the panel's controller has its view in a plain one that
        // carries the turn, and where the turn came off as the view went into a
        // window that lies across: a score library's page turned itself once more
        // on hearing of it, and lay shifted by half the difference of the sides. An
        // iPhone 5 tells such a controller nothing (fw.beside.* in tools/devprobe).
        // What a container holds, or lies in another controller's view, goes by that
        // one, whom UIKit told.
        {
            UIWindow* const its_window = c.viewIfLoaded.window;
            UIViewController* const first =
                (UIViewController*)self_->firstControllerIn((void*)its_window);
            UIViewController* outer = c;
            while (UIViewController* const its = controllerWhoseViewHolds(outer.viewIfLoaded)) outer = its;
            for (UIView* v = outer.viewIfLoaded; v && v != its_window; v = v.superview) {
                const CGAffineTransform t = v.transform;
                const bool marked = [[v.layer valueForKey:@"ios32EraTurned"] boolValue];
                const bool undone = [[v.layer valueForKey:@"ios32TurnUndone"] boolValue];
                if (aSelfTurnedViewIsToldTheTurn(t.a, t.b, t.c, t.d, marked, undone, its_window != nil,
                                                 its_window.rootViewController == outer, first == outer,
                                                 outer.presentingViewController != nil,
                                                 outer.parentViewController != nil))
                    continue;
                NSLog(@"ios32: %s's view carries a quarter turn of the guest's own and is "
                      @"not the one its window turned (%s is); it is told nothing about "
                      @"orientation %ld, as UIKit told it nothing",
                      object_getClassName(c),
                      its_window.rootViewController
                          ? object_getClassName(its_window.rootViewController)
                          : first ? object_getClassName(first) : "no controller",
                      want);
                return;
            }
        }
        // And first the one in whose view this one's lies. UIKit of the day
        // turned the view the window or a presentation had, and what lay in it
        // went with it: on an iPhone 5 a navigation controller's view put into a
        // page by -addSubview: had no turn of its own in any page, nor where the
        // page refused the landscape that it accepted itself (fw.pagewithin.* in
        // tools/devprobe). Each turned by itself, and the inner one first, a score
        // library's page lay on its side in a landscape game: the window's shape
        // was still the outer view's, so the inner one took it for the window.
        UIViewController* within = controllerWhoseViewHolds(c.viewIfLoaded);
        if (self_->isLauncherController((void*)within)) within = nil;
        if (within) self_->tellControllerNow((void*)within);
        NSLog(@"ios32: telling %s it is orientation %ld, which UIKit no longer "
              @"does", object_getClassName(c), want);
        // Written down: this controller has been turned, and a later no from
        // it is a controller declining to turn again, not one left upright.
        // See controllerTurnedTo.
        //
        // And where it is turned from, read before that is written over:
        // what it was turned to last, and portrait for a controller never
        // turned, which is how every controller of the era began. That is
        // -didRotateFromInterfaceOrientation:'s argument below.
        const auto turned = self_->rotation_accepted_.find((const void*)vc);
        const bool turned_before = turned != self_->rotation_accepted_.end();
        const long from =
            orientationTurnedFrom(turned_before, turned_before ? turned->second : 0, want);
        self_->rotation_accepted_[(const void*)vc] = want;
        self_->one_controller_turned_ = true;
        auto turn = (void (*)(id, SEL, long, double))objc_msgSend;
        // A size this callback writes into the view is put back as the
        // callback is left, here as where UIKit sends it: see ToldSizeGuard.
        // So the view the turn below reads is the one the controller had
        // before it was told, as the turn UIKit made read it.
        if (!heard && [vc respondsToSelector:@selector(willRotateToInterfaceOrientation:duration:)])
            turn(vc, @selector(willRotateToInterfaceOrientation:duration:), want, 0.0);
        // And the turn itself, which UIKit made between those two callbacks
        // and makes no more: the root controller's view given the long side
        // across -- its bounds swapped -- and a quarter rotation about its
        // centre, LandscapeRight a positive one. That is how a view of the era
        // came to be 480 wide, and a GL view builds its framebuffer from those
        // bounds in -layoutSubviews. Without it a GL view draws its landscape
        // menu into the upright 320x460 it is left with, squeezed, and the
        // launcher's turn of the window then puts that on its side. Only a view
        // the guest has not turned itself -- an app that sets its own transform
        // was never rotated by UIKit too -- and only the window's content view.
        bool turned_now = false;
        if (want == UIInterfaceOrientationLandscapeLeft ||
            want == UIInterfaceOrientationLandscapeRight) {
            UIView* view = c.viewIfLoaded;
            unsigned across = 0, down = 0;
            const char* const told = screenFollowsOrientation() ? screenOverride() : nullptr;
            if (told && sscanf(told, "%ux%u", &across, &down) == 2 &&
                layAcrossAgain(view.window, across, down))
                NSLog(@"ios32: %s's window was upright in passing, as its scene is, and is laid "
                      @"%ux%u again before the controller's view is turned",
                      object_getClassName(c), across, down);
            // The window's content, wherever today's UIKit hung it: straight
            // in the window, or in the presentation container it puts a
            // root controller's view in (UIDropShadowView), which is the
            // window's size.
            UIView* holder = view.superview;
            // The window's size to half a point, not exactly: a window that
            // has been through a turn and back reads 479.99999999999994 tall,
            // and compared exactly a view in its 320x480 UIDropShadowView is
            // left unturned -- its landscape menu drawn into the upright view,
            // then laid on its side with the window.
            auto aboutTheWindow = [](CGSize a, CGSize b) {
                return fabs(a.width - b.width) < 0.5 && fabs(a.height - b.height) < 0.5;
            };
            const bool content =
                view && holder && view.window && !within &&
                (holder == view.window ||
                 aboutTheWindow(holder.bounds.size, view.window.bounds.size));
            // A slant the guest left on it is taken off first. UIKit's turn
            // set the root view's transform outright, whatever was in it, so
            // a -viewDidLoad that turned the view by
            // CGAffineTransformMakeRotation(90) -- ninety radians, a slant of
            // about 117 degrees -- never showed it on a device. Left in, the
            // whole interface lay across the window at that slant with most
            // of it off the screen, and every press missed what it was aimed
            // at. A quarter turn in an upright window is not taken off: that
            // is the turn of an app that turns its own world, read as such
            // below.
            //
            // A quarter turn in a window that is the long side across is,
            // where the view has the window's bounds. That is the turn the
            // guest made by hand for an upright window -- its size transposed
            // and a quarter rotation -- and UIKit's turn set the transform to
            // that very one. On a guest handed the landscape screen the
            // window is that shape already, so UIKit's turn there is the size
            // and no rotation, and the guest's turn is one too many: the view
            // lies on its side and the window shows a corner of it. The
            // launcher's settle takes off one that was there when the window
            // was laid out (see GuestChrome.undoEraTurns); this is for one
            // the guest set afterwards. Only a guest whose screen follows its
            // orientation, as -addSubview: asks unturnWindowOverlay: any
            // other landscape guest has its window turned as a whole.
            //
            // And so is the same quarter turn where the view has the
            // window's bounds transposed. That is the guest's turn again,
            // made in the upright window it built -- the long side across
            // for its bounds, and a quarter rotation -- and then resized
            // with the window as it was laid on the landscape screen: a root
            // view is kept to its window's frame, and under a quarter turn
            // that leaves the bounds upright. One engine's controller turns
            // its GL view so in -loadView, from the status bar's
            // orientation, and makes the drawable 480x320 then; left "turned
            // already", that drawable was squeezed into a 320x480 layer
            // lying on its side, and its menu's buttons answered a quarter
            // turn from where they were drawn. The controller has just said
            // yes to this landscape, so UIKit's turn is owed here and it set
            // the transform and the bounds outright. Which views is
            // isARootTurnUIKitSetOutright's to say.
            if (content) {
                const CGAffineTransform t = view.transform;
                if (isASlantNoTurnMeant(t.a, t.b, t.c, t.d, t.tx, t.ty)) {
                    view.transform = CGAffineTransformIdentity;
                    // The window's content view is laid out to its holder,
                    // as UIKit lays out a root controller's view.
                    view.frame = holder.bounds;
                    NSLog(@"ios32: %s's view was turned %.4f rad, no quarter turn; "
                          @"UIKit's turn set the transform outright, so it is level "
                          @"again at %@",
                          object_getClassName(c), atan2(t.b, t.a),
                          NSStringFromCGRect(view.frame));
                } else if (screenFollowsOrientation() &&
                           isARootTurnUIKitSetOutright(
                               t.a, t.b, t.c, t.d, t.tx, t.ty, view.bounds.size.width,
                               view.bounds.size.height, view.window.bounds.size.width,
                               view.window.bounds.size.height)) {
                    view.transform = CGAffineTransformIdentity;
                    view.frame = holder.bounds;
                    NSLog(@"ios32: took the quarter turn %s's view was given by the "
                          @"guest off: its window is %@ already, and UIKit's turn set "
                          @"the transform outright; it is %@",
                          object_getClassName(c),
                          NSStringFromCGSize(view.window.bounds.size),
                          NSStringFromCGRect(view.frame));
                }
            }
            // And only a view still standing upright. An app the launcher put
            // on the landscape screen -- see reconsiderGuestRotation -- has a
            // window that is already the long side across, and its view with
            // it; swapped again, the view is turned to 320x568 inside a 568x320
            // window, and a landscape world comes out on its side in a portrait
            // strip.
            const CGRect upright = view.frame;
            const CGSize around = view.window.bounds.size;
            const bool on_its_side = aViewIsLaidOutOnItsSide((__bridge void*)view);
            if (content && !on_its_side && CGAffineTransformIsIdentity(view.transform) &&
                upright.size.height > upright.size.width &&
                around.width > around.height) {
                // An upright view in a window that is already the long side
                // across. UIKit's turn left the view 480 wide and level with
                // the screen; here the screen is the window, so the swap is
                // the whole of it and the quarter rotation is one too many.
                // The view has the window's middle, which is where the
                // rotation about its own centre would have put it. Through
                // -setBounds:, which is what a view of the era heard: Adobe
                // AIR's CTStandaloneView holds the bounds back while its
                // controller reorients and resizes its stage from them in
                // -didReorient. A view made from the upright applicationFrame
                // and turned anyway has its 480x320 picture lying on its side
                // across the middle of the window.
                const CGRect f = view.frame;
                resizeKeepingWhatFits((__bridge void*)view, f.size.height, f.size.width, [&] {
                    view.bounds = CGRectMake(0, 0, f.size.height, f.size.width);
                });
                view.center = CGPointMake(CGRectGetMidX(holder.bounds),
                                          CGRectGetMidY(holder.bounds));
                turned_now = true;
                NSLog(@"ios32: gave %s's view %@ without the quarter turn: its window "
                      @"is already %@",
                      object_getClassName(c), NSStringFromCGRect(CGRectMake(
                          0, 0, f.size.height, f.size.width)),
                      NSStringFromCGSize(around));
            } else if (content && !on_its_side && CGAffineTransformIsIdentity(view.transform) &&
                upright.size.height > upright.size.width) {
                const CGRect f = view.frame;
                const CGPoint centre = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
                resizeKeepingWhatFits((__bridge void*)view, f.size.height, f.size.width, [&] {
                    view.bounds = CGRectMake(0, 0, f.size.height, f.size.width);
                });
                view.transform = CGAffineTransformMakeRotation(
                    want == UIInterfaceOrientationLandscapeRight ? M_PI_2 : -M_PI_2);
                view.center = centre;
                // Marked, so the launcher can take the quarter turn off again
                // if the window is later laid on the landscape screen -- see
                // GuestTransition.undoEraTurns. The turn has to be made
                // now, while the window is upright, because a GL view sets its
                // viewport from the shape it has when it first draws: a window
                // that is only put on the screen seconds into the launch, and
                // left upright until then, sets 0 0 320 480 for good.
                [view.layer setValue:@YES forKey:@"ios32EraTurned"];
                turned_now = true;
                NSLog(@"ios32: turned %s's view to %@ as UIKit did then",
                      object_getClassName(c), NSStringFromCGRect(view.bounds));
            } else if (content && !on_its_side && CGAffineTransformIsIdentity(view.transform) &&
                       !screenFollowsOrientation() &&
                       (holder == view.window || view.window.rootViewController == c) &&
                       aLevelViewLiesAcross(upright.size.width, upright.size.height,
                                            around.width, around.height) &&
                       turnALevelViewLyingAcross(view, around,
                                                 want == UIInterfaceOrientationLandscapeRight)) {
                // Not on the landscape screen, where the window is laid across
                // itself and the view fits it as it is.
                turned_now = true;
                NSLog(@"ios32: turned %s's view, %@ already, as UIKit did then",
                      object_getClassName(c), NSStringFromCGSize(view.bounds.size));
            } else if (view) {
                // Said, because a turn not made reads as nothing at all: a menu
                // goes back on its side with no line to say which of these it
                // was.
                NSLog(@"ios32: left %s's view %@ unturned: %s (holder %s %@, window %@, "
                      @"transform %@)",
                      object_getClassName(c), NSStringFromCGRect(upright),
                      within ? "it lies in another controller's, which is the one to turn"
                      : !content ? "it is not the window's content"
                      : on_its_side ? "its guest laid everything in it on its side by hand"
                      : !CGAffineTransformIsIdentity(view.transform) ? "it is turned already"
                      : "it is not upright",
                      holder ? object_getClassName(holder) : "none",
                      NSStringFromCGSize(holder.bounds.size), NSStringFromCGSize(around),
                      NSStringFromCGAffineTransform(view.transform));
            }
        }
        if (heard) return;
        // And laid out, before the next callback: on an iPhone 5 the view's
        // -layoutSubviews ran inside the turn, and with it inside the send that
        // put the view into its window (fw.shown.layout.* in tools/devprobe).
        // An app that drops its surface there and makes it at its next frame
        // draws that frame before the launch is over. Laid out afterwards, a
        // game had set its viewport and its projection by the 640x960 surface it
        // was made with, once and for good, and lay on its side.
        //
        // The view, and then all else in its window that has not been: a view
        // that lay in the window before it was laid out there too, whether the
        // window was on the screen yet or not (fw.view_given.*). A game's GL
        // view was in its nib's window, and the scale of every picture it
        // loaded before its launch returned was a division by the size its
        // -layoutSubviews learns: by nothing, and none was drawn.
        if (turned_now) {
            noteTheUprightShape(c.viewIfLoaded, c.viewIfLoaded.bounds.size);
            [c.viewIfLoaded layoutIfNeeded];
            // Asked again: the guest ran, and may have given the view away.
            [c.viewIfLoaded.window layoutIfNeeded];
        }
        if ([vc respondsToSelector:@selector(willAnimateRotationToInterfaceOrientation:duration:)])
            turn(vc, @selector(willAnimateRotationToInterfaceOrientation:duration:), want, 0.0);
        if ([vc respondsToSelector:@selector(didRotateFromInterfaceOrientation:)]) {
            // From, not to. A controller that noted the new orientation in
            // -willRotate compares the two here; one engine's makes its GL
            // surface again only where one is a landscape and the other is
            // not, and handed the new orientation for both it kept the
            // upright surface of its launch under a landscape picture: the
            // left two thirds of it on the screen.
            auto done = (void (*)(id, SEL, long))objc_msgSend;
            done(vc, @selector(didRotateFromInterfaceOrientation:), from);
        }
        self_->notePagesTold((void*)vc, want, false);
    };
    rotation_waiting_[(const void*)receiver] = again;
    dispatch_async(dispatch_get_main_queue(), ^{ (*again)(); });
#else
    (void)receiver;
#endif
}

// See the declaration.
bool ObjCBridge::tellControllerNow(void* controller) {
#if TARGET_OS_IPHONE
    // Queued, if this controller has not been told or queued yet.
    tellControllerWhichWayUp(controller);
    const auto waiting = rotation_waiting_.find((const void*)controller);
    if (waiting == rotation_waiting_.end()) return false;
    // A reference of this frame's: the telling takes itself off the list.
    const std::shared_ptr<std::function<void()>> now = waiting->second;
    (*now)();
    return true;
#else
    (void)controller;
    return false;
#endif
}

// See the declaration.
void ObjCBridge::tellControllerAsItsViewGoesIntoItsWindow(void* controller) {
#if TARGET_OS_IPHONE
    if (!embedded_ || !controller || !tellControllerNow(controller)) return;
    const auto turned = rotation_accepted_.find((const void*)controller);
    if (turned == rotation_accepted_.end()) return;
    const long to = turned->second;
    turned_in_window_[(const void*)controller] = to;
    notePagesTold(controller, to, true);
#else
    (void)controller;
#endif
}

// See the declaration. A navigation controller handed each call on to its page, and
// the page, told of the same turn by itself and by UIKit as the host's window
// followed, heard of it three times. On an iPhone 5 it heard of it once
// (fw.holder.in.* in tools/devprobe).
void ObjCBridge::notePagesTold(void* container, long orientation, bool in_window) {
#if TARGET_OS_IPHONE
    for (UIViewController* page in ((UIViewController*)container).childViewControllers) {
        if (turn_teller_.reached((const void*)page)) {
            rotation_accepted_[(const void*)page] = orientation;
            if (in_window) turned_in_window_[(const void*)page] = orientation;
        }
        notePagesTold((void*)page, orientation, in_window);
    }
#else
    (void)container;
    (void)orientation;
    (void)in_window;
#endif
}

// See the declaration.
bool ObjCBridge::isKeptFromAController(const void* controller, const char* selector, void* const* args) {
    const char call = callOfATurn(selector);
    if (!call || !controller || ![NSThread isMainThread]) return false;
    if (call == 'z' || call == 't') {
#if TARGET_OS_IPHONE
        id const with = *static_cast<id*>(args[1]);
        return ![with isKindOfClass:[Ios32TurnCoordinator class]] && Ios32IsAWindowsChange(with) &&
               TurnTeller::keepsSizes();
#else
        return false;
#endif
    }
    if (turn_teller_.keeps(controller, call, callOfATurn(g_send_selector) != 0)) return true;
    if (call != 'w' && call != 'a' && call != 'd') return false;
    const auto it = turned_in_window_.find(controller);
    if (it == turned_in_window_.end()) return false;
    const long orientation = *static_cast<const long*>(args[0]);
    if (!isATurnToldAlready(&it->second, call, orientation)) return false;
    static std::atomic<int> said{0};
    if (call == 'w' && said.fetch_add(1, std::memory_order_relaxed) < 4)
        NSLog(@"ios32: %s is not told a second time that it is turned to %ld, as the host's window "
              @"follows the turn it was told of as its view went in",
              object_getClassName((id)controller), orientation);
    return true;
}
