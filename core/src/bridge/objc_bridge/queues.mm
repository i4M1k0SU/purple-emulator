// Part of core/src/bridge/objc_bridge.mm: dispatch queues: making them, running their blocks, groups, and telling a guest it is going away.
uint32_t ObjCBridge::makeQueue(const char* label) {
    // A small guest allocation rather than a number: the guest holds the token,
    // compares it and passes it back, and an address of ours is the one shape
    // of value that can never be mistaken for anything else it holds -- or, if
    // it dereferences one, land anywhere that matters.
    uint32_t token = allocGuest(4);
    if (!token) return 0;
    memory_.write<uint32_t>(token, 0);
    queue_labels_[token] = label && *label ? label : "unlabelled";
    NSLog(@"ios32: dispatch queue %#x (%s)", token,
          label && *label ? label : "unlabelled");
    return token;
}

// A call as a block literal: the header every queue reads, an invoke that is
// the _dispatch_ios32_call trap, and the function and its words where a
// literal keeps what it captured. Global, so that nothing tries to copy or
// free it as a block; it is freed by noteGroupBlockFinished once it has run.
uint32_t ObjCBridge::dispatchCall(uint32_t fn, std::initializer_list<uint32_t> args) {
    static constexpr uint32_t kBlockIsGlobal = 1u << 28;
    const uint32_t trap = loader_.trapForSymbol("_dispatch_ios32_call");
    const uint32_t lit = fn && trap ? libc_.heap().alloc(40) : 0;
    if (!lit) return 0;
    memory_.write<uint32_t>(lit + 0, global_block_isa_);
    memory_.write<uint32_t>(lit + 4, kBlockIsGlobal);
    memory_.write<uint32_t>(lit + 8, 0);
    memory_.write<uint32_t>(lit + 12, trap);
    memory_.write<uint32_t>(lit + 16, 0);
    memory_.write<uint32_t>(lit + 20, fn);
    uint32_t i = 0;
    for (uint32_t a : args) memory_.write<uint32_t>(lit + 24 + 4 * i++, a);
    for (; i < 4; ++i) memory_.write<uint32_t>(lit + 24 + 4 * i, 0);
    dispatch_calls_.insert(lit);
    return lit;
}

// A dispatch_data handle for a run of guest memory. Like a queue's, a small
// guest allocation the guest can hold and compare and never mistake.
uint32_t ObjCBridge::makeDispatchData(uint32_t addr, uint32_t size) {
    const uint32_t token = allocGuest(4);
    if (!token) return 0;
    memory_.write<uint32_t>(token, 0);
    dispatch_data_[token] = {addr, size};
    return token;
}

// The clock every dispatch_time_t here is made of and read against.
//
// Nanoseconds since the unix epoch, which is neither of the two things a real
// dispatch_time_t is (mach ticks, or a walltime timespec with the sign bit
// set) and does not need to be: the guest never does anything with the value
// but hand it back, and a thread's wait_deadline is already an absolute
// unix-epoch second. What would be wrong is two clocks -- one making the
// deadlines and another testing them.
uint64_t ObjCBridge::dispatchNow() {
    struct timeval tv;
    gettimeofday(&tv, nullptr);
    return static_cast<uint64_t>(tv.tv_sec) * 1000000000ull +
           static_cast<uint64_t>(tv.tv_usec) * 1000ull;
}

bool ObjCBridge::queueRunnable(uint32_t queue) const {
    // A queue with a block out on a thread of its own is owed nothing here.
    // Said in this one place because it is the same answer to both of the
    // questions the drains ask -- runQueuedBlocks walks the deque with it and
    // dispatch_sync's runQueue empties one queue with it -- and a serial queue
    // whose second block ran while its first was still out would have
    // delivered them in the wrong order, which is the one promise a serial
    // queue makes. See queue_out_.
    if (queue_out_.count(queue)) return false;
    return !queueSuspended(queue);
}

// Whether a queue, or any queue its work goes through on the way to a
// thread, is suspended. libdispatch runs a queue's blocks as the work of its
// target, so a suspended target holds back every queue aimed at it, however
// far up the chain it is. The walk stops at the main queue and the global
// queues, which are neither suspended nor retargeted on a device (see
// dispatch_suspend), and is bounded because the chain is the guest's to make.
// A source is a queue here too: its count is the one the create set.
bool ObjCBridge::queueSuspended(uint32_t queue) const {
    for (int i = 0; queue && i < 16; ++i) {
        if (queue == main_queue_ || isGlobalQueue(queue)) return false;
        auto s = queue_suspends_.find(queue);
        if (s != queue_suspends_.end() && s->second) return true;
        auto t = queue_targets_.find(queue);
        if (t == queue_targets_.end()) return false;
        queue = t->second;
    }
    return false;
}

// What the resume that takes a count to nothing owes the blocks it held:
// they go now, and not at the next pump. Each serial queue it lets go puts
// its oldest out on a thread, and a block that is the main thread's ends a
// sleep the main context is in, as one submitted to a running queue does.
// Not from inside a drain, which walks the FIFO by position: the drain's own
// reap hands them out after it.
void ObjCBridge::queueResumed() {
    if (shut_down_ || draining_queues_) return;
    handOutWaitingBlocks();
    const double now = dispatchNow() / 1e9;
    bool wake = false;
    for (const QueuedBlock& b : queued_blocks_) {
        if (b.wants_thread || !blockDue(b, now)) continue;
        if (isMainQueues(b)) askMainQueue();
        else wake = true;
    }
    if (wake) wakeMainSleep();
}

// Whether a class from `from` up to (not including) `owner` has `sel` in its
// own method list -- which is where the runtime's lookup would stop -- and is
// not one of the guest's synthesised classes. Two lookups a class, compared:
// a Method that differs from its superclass's is the class's own.
bool ObjCBridge::nearerClassDefines(const void* from_class, const void* owner,
                                    const void* selector) const {
    SEL sel = (SEL)selector;
    for (Class k = (Class)from_class; k && (const void*)k != owner;
         k = class_getSuperclass(k)) {
        if (isSynthesisedClass((const void*)k)) continue;
        Method m = class_getInstanceMethod(k, sel);
        if (!m) return false;
        Class sup = class_getSuperclass(k);
        if (!sup || class_getInstanceMethod(sup, sel) != m) return true;
    }
    return false;
}

bool ObjCBridge::isForwardTrap(uint32_t word) {
    if (!word) return false;
    if (!forward_traps_known_) {
        // Only what the guest imports: trapForSymbol makes a trap for a name
        // it has never heard of, and an app that never named the forwarder
        // has no trap that could stand for it.
        for (const Import& imp : loader_.imports()) {
            if (imp.symbol == "__objc_msgForward") forward_traps_[0] = imp.trap_addr;
            if (imp.symbol == "__objc_msgForward_stret") forward_traps_[1] = imp.trap_addr;
        }
        forward_traps_known_ = true;
    }
    word &= ~1u;
    return word == forward_traps_[0] || word == forward_traps_[1];
}

bool ObjCBridge::targetsMainQueue(uint32_t queue) const {
    // Bounded, because the chain is the guest's to make and a cycle is a
    // guest bug rather than a reason to hang here.
    for (int i = 0; queue && i < 16; ++i) {
        if (queue == main_queue_) return true;
        auto it = queue_targets_.find(queue);
        if (it == queue_targets_.end()) return false;
        queue = it->second;
    }
    return false;
}

bool ObjCBridge::isGuestQueue(uint32_t queue) const {
    // queue_labels_ is written by makeQueue and nowhere else, so membership is
    // exactly "dispatch_queue_create or dispatch_get_global_queue made this".
    // The main queue is a bound data symbol rather than one of ours, and so is
    // never in it.
    return queue && queue_labels_.count(queue) && !isGlobalQueue(queue);
}

// One past the last instruction of the guest function that starts here.
//
// LC_FUNCTION_STARTS is the only description of a function's extent a stripped
// binary carries, and it is exact: the next entry is where this one ends. A
// scan rather than a search, because it is asked once a session and the table
// is not promised to be sorted here.
uint32_t ObjCBridge::guestFunctionEnd(uint32_t start) const {
    if (!img_ || !start) return 0;
    const uint32_t* fs = img_->functionStarts();
    const uint32_t n = img_->functionCount();
    if (!fs || !n) return 0;
    uint32_t best = 0;
    for (uint32_t i = 0; i < n; ++i) {
        const uint32_t a = fs[i] & ~1u;
        if (a <= start) continue;
        if (!best || a < best) best = a;
    }
    return best;
}

// The initialiser UIKit now insists on, for a guest that was written when it
// did not.
//
// A guest's view controller may have an -init that stores an ivar, makes itself
// a delegate, and returns self, and never calls [super init]. In 2013 that was
// merely untidy: UIViewController's ivars stayed zero and nothing read them,
// because -view went straight to the -loadView the subclass wrote. Modern UIKit
// checks the trait collection first and raises -- "UIViewController is missing
// its initial trait collection populated during initialization" -- so the first
// message to such an object throws instead of answering.
//
// The initialiser is run here rather than at +allocWithZone: so that a guest
// that *does* chain pays nothing and is initialised once, by its own code, in
// its own order. And it is the nearest host class's own designated
// initialiser, called by implementation: -[UIViewController init] would send
// -initWithNibName:bundle: back through the guest's override, at a moment the
// guest believes it is already built.
// Only view controllers are marked. They are the ones that raise, and a mark
// per allocation would be a set the size of every object the session ever made
// -- 220,000 in one run of a guest -- for a question that has a right answer
// for about eight of them. Everything else this bridge synthesises has worked
// with a zeroed host half for as long as there has been one, and a bare -init
// is not always the right thing to send a framework's class.
// Whether the target of an -addTarget: is the object currently in its own
// -dealloc, and so a weak reference libobjc will not allow. Said once per
// class, on a small budget: an app that does this does it for every control it
// owns, and the first line is the whole of the news.
bool ObjCBridge::weakTargetIsDying(uint32_t target_handle, void* control) {
    if (deallocating_.empty() || !target_handle) return false;
    const void* target = objectFor(target_handle);
    if (!deallocating(target)) return false;
    if (++weak_refused_ <= 8) {
        NSLog(@"ios32: [%s addTarget:] names %s, which is inside its own "
              @"-dealloc; dropped, because a weak reference to one of those "
              @"ends the process",
              control ? object_getClassName((id)control) : "?",
              object_getClassName((id)const_cast<void*>(target)));
    }
    return true;
}

// What an app of this era is owed on the way out, so that one which saves at
// that moment still can.
//
// The four lifecycle notifications are forwarded when the *launcher* moves
// between foreground and background. Closing a guest is neither: the session is
// torn down where it stands and the guest is told nothing at all -- so an app
// whose only save is in -applicationWillTerminate: never writes anything, and
// everything it did that session goes with it.
//
// The delegate's own methods and not the notifications. Posting
// UIApplicationDidEnterBackgroundNotification would reach the host's
// frameworks as well as the guest's observers, and telling AVAudioSession and
// UIKit that the launcher is going away when it is not is a bigger claim than
// this needs to make.
//
// In iOS's own order, and never after the guest has died: a session that
// faulted has nothing left to ask, and the last thing that should follow a
// crash is more guest code.
void ObjCBridge::tellGuestItIsGoingAway() {
#if TARGET_OS_IPHONE
    // Before the refusal below, and not after it: the flag is about the
    // session, not about whether this particular app has a delegate to tell.
    // A guest that put work on a queue of its own earlier is still out there
    // and still liable to ask the main thread for something.
    going_away_.store(true, std::memory_order_relaxed);
    if (shut_down_ || died_ || !launched_delegate_) return;
    if (guest_told_of_the_end_) return;
    id delegate = (id)launched_delegate_;
    // The guest's own application where it made one -- see
    // makeGuestApplication -- because the argument is what the guest casts to
    // its subclass and sends its own selectors to.
    UIApplication* app = guest_application_ ? (UIApplication*)guest_application_
                                            : [UIApplication sharedApplication];
    goodbye_cut_short_.store(false, std::memory_order_relaxed);
    for (const char* name : {"applicationWillResignActive:",
                             "applicationDidEnterBackground:",
                             "applicationWillTerminate:"}) {
        if (died_) break;
        // One that was left has been told it is not active, and an app that
        // ended there never heard of a background.
        if (guest_was_left_ && strcmp(name, "applicationWillTerminate:") != 0) continue;
        // Nor after one that was cut short. It was stopped wherever it stood,
        // with whatever it had taken still taken -- the lock a wait gives back
        // to its caller among them -- and the next one is the same app's code
        // walking into that: a goodbye abandoned in -[NSCondition wait] holds
        // the condition's lock, and the next one to ask for that lock on the
        // same thread never has it. A phone ends an app whose goodbye overruns
        // and tells it nothing more, which is what this does.
        if (goodbye_cut_short_.load(std::memory_order_relaxed)) {
            NSLog(@"ios32: a goodbye was cut short; %s is not told", name);
            continue;
        }
        SEL sel = sel_registerName(name);
        if (![delegate respondsToSelector:sel]) continue;
        IMP imp = class_getMethodImplementation(object_getClass(delegate), sel);
        if (!imp) continue;
        NSLog(@"ios32: telling the guest %s on the way out", name);
        // Each of the three gets its own budget rather than the three
        // sharing one: a slow first callback must not spend the budget of
        // -applicationWillTerminate:, which is the one an app of this era
        // saves in.
        going_away_until_.store(CFAbsoluteTimeGetCurrent() + kGoingAwayBudget,
                                std::memory_order_relaxed);
        @try {
            ((void (*)(id, SEL, id))imp)(delegate, sel, app);
        } @catch (NSException* e) {
            // A raise here is the app's last word and not a reason to leave
            // the session half torn down.
            NSLog(@"ios32: %s raised on the way out: %@", name, ios32::exceptionForTheLog(e));
        }
    }
    // Cleared, because the budget belongs to the telling and not to the rest
    // of the teardown: anything the guest is asked after this -- a dealloc,
    // a -supportedInterfaceOrientations UIKit wants on the way down -- is
    // short by nature and is stopped by shut_down_ a moment later anyway.
    going_away_until_.store(0.0, std::memory_order_relaxed);
#endif
}

// The notification too, unlike above: the process is the guest's and ends with
// it, so what else is listening is told the truth.
void ObjCBridge::tellGuestItWasLeft() {
#if TARGET_OS_IPHONE
    guest_was_left_ = true;
    tellGuestItIsGoingAway();
    guest_told_of_the_end_ = true;
    if (shut_down_ || died_ || goodbye_cut_short_.load(std::memory_order_relaxed)) return;
    going_away_until_.store(CFAbsoluteTimeGetCurrent() + kGoingAwayBudget, std::memory_order_relaxed);
    @try {
        [[NSNotificationCenter defaultCenter]
            postNotificationName:UIApplicationWillTerminateNotification
                          object:[UIApplication sharedApplication]];
    } @catch (NSException* e) {
        NSLog(@"ios32: an observer of the end raised: %@", ios32::exceptionForTheLog(e));
    }
    going_away_until_.store(0.0, std::memory_order_relaxed);
#endif
}

bool ObjCBridge::goodbyeOverran() const {
    const double until = going_away_until_.load(std::memory_order_relaxed);
    return until != 0.0 && CFAbsoluteTimeGetCurrent() > until;
}

void ObjCBridge::beginGoodbyeBudgetForProbe(double seconds) {
    going_away_until_.store(seconds > 0.0 ? CFAbsoluteTimeGetCurrent() + seconds : 0.0,
                            std::memory_order_relaxed);
    goodbye_cut_short_.store(false, std::memory_order_relaxed);
}

void ObjCBridge::noteDeathOnTheWayOut(const char* detail) {
    NSLog(@"ios32: the guest faulted on the way out, which is not reported as a crash: %s",
          detail ? detail : "");
}

void ObjCBridge::noteUninitialised(const void* obj, const void* cls) {
    if (!obj || !cls) return;
    // Walked rather than asked, for the same reason every other test of a
    // class here is: see classDescendsFrom. By name because this file compiles
    // for the host tool too, where UIKit is not linked and the answer is
    // simply no.
    static Class vc = objc_getClass("UIViewController");
    if (!vc || !classDescendsFrom(cls, vc)) return;
    uninitialised_.insert(obj);
}

void ObjCBridge::hostInitIfRaw(void* receiver, const void* start,
                               const char* sel_name) {
    // `init`, `initWithX:`, `initForX:` -- but not `initialize` or a getter
    // called `initialised`, which are not initialisers and would spend the
    // mark on nothing.
    const bool initialiser = sel_name && strncmp(sel_name, "init", 4) == 0 &&
                             (sel_name[4] == '\0' || isupper((unsigned char)sel_name[4]));
    if (initialiser && !only_allocated_.empty()) only_allocated_.erase(receiver);
    if (uninitialised_.empty() || !receiver) return;
    auto it = uninitialised_.find(receiver);
    if (it == uninitialised_.end()) return;
    // The nearest class the host owns. A guest class may inherit from another
    // guest class -- an ad SDK's house-ad controller from its ad controller -- and
    // neither of those has an initialiser UIKit knows about. Above every guest
    // class, for the reason nearestHostClass gives: an observed object's class
    // is a host class under a guest one.
    Class host = nullptr;
    for (Class c = (Class)start; c; c = class_getSuperclass(c)) {
        if (isSynthesisedClass((const void*)c)) host = nullptr;
        else if (!host) host = c;
    }
    uninitialised_.erase(it);
    // The mark is by address and the guest heap recycles addresses, so this is
    // asked again here rather than trusted from the allocation: a mark left on
    // a freed view controller is spent on nothing by whatever is made there
    // next.
    static Class vc = objc_getClass("UIViewController");
    if (!host || !vc || !classDescendsFrom((const void*)host, vc)) return;
    if (initialiser) return;
    // ...and only if nothing has been in there yet. The mark says the guest
    // never sent an initialiser through this bridge, which is not the same as
    // nobody having initialised the object: UIKit builds a controller out of a
    // nib with -initWithCoder: and sends it -view, and neither of those two
    // sends comes anywhere near this file. Reading the mark alone, a controller
    // its main nib decodes, nib name and all, is handed a second initialiser
    // with no nib name in it, and comes up as the wrong screen.
    //
    // So the object is asked rather than the bookkeeping. What +allocWithZone:
    // hands out is zeroed and then given an isa, and every initialiser UIKit
    // has writes something into the ivars between that isa and the end of its
    // own instance -- the trait collection this is all about among them. All
    // zero is the only state that means nobody has been here.
    const uint8_t* bytes = static_cast<const uint8_t*>(receiver);
    const size_t upto = class_getInstanceSize(host);
    for (size_t i = sizeof(void*); i < upto; ++i) {
        if (bytes[i]) return;
    }
    auto imp = (id (*)(id, SEL, NSString*, NSBundle*))class_getMethodImplementation(
        host, @selector(initWithNibName:bundle:));
    if (!imp) return;
    ++host_inits_;
    if (host_inits_ <= 8 || getenv("IOS32_TRACE")) {
        NSLog(@"ios32: %s never called [super init]; giving its %s half the "
              @"initialiser UIKit wants, before %s%s",
              object_getClassName((id)receiver), class_getName(host),
              sel_name ? "-" : "a framework is handed it as an argument",
              sel_name ? sel_name : "");
    }
    only_allocated_.insert(receiver);
    imp((id)receiver, @selector(initWithNibName:bundle:), nil, nil);
}

void ObjCBridge::remarkIfStillRaw(uint32_t word) {
    static Class vc = objc_getClass("UIViewController");
    if (!vc || !word) return;
    void* obj = objectFor(word);
    if (!obj || object_isClass((id)obj)) return;
    const void* cls = nativeClassOf(obj);
    if (!cls || !isSynthesisedClass(cls) || !classDescendsFrom(cls, vc)) return;
    Class host = nullptr;
    for (Class c = (Class)cls; c; c = class_getSuperclass(c)) {
        if (isSynthesisedClass((const void*)c)) host = nullptr;
        else if (!host) host = c;
    }
    if (!host || !classDescendsFrom((const void*)host, vc)) return;
    const uint8_t* bytes = static_cast<const uint8_t*>(obj);
    const size_t upto = class_getInstanceSize(host);
    for (size_t i = sizeof(void*); i < upto; ++i) {
        if (bytes[i]) return;
    }
    uninitialised_.insert(obj);
}

// A recycled slot keeps its identity (see createThread), so finding the
// identity in threads_ does not find the thread: the slot may be on a later
// start, with a thread in it that has nothing to do with the block and may
// never end. The run says which start it is. A slot that has moved on from
// the block's run is a thread that is over, whatever the one there now is
// doing; a slot still on it answers for itself.
bool ObjCBridge::guestThreadDone(const QueueOut& out) const {
    for (const GuestThread& t : threads_) {
        if (t.identity == out.thread) return t.run != out.run || t.done;
    }
    // Not there at all, which no identity createThread answered is while the
    // session lasts: over, as far as anything waiting for it can be told.
    return true;
}

uint64_t ObjCBridge::guestThreadRun(uint32_t identity) const {
    for (const GuestThread& t : threads_) {
        if (t.identity == identity) return t.run;
    }
    return 0;
}

uint64_t ObjCBridge::nextThreadRun() {
    static std::atomic<uint64_t> runs{0};
    return runs.fetch_add(1, std::memory_order_relaxed) + 1;
}

// Never a timed one: it is owed nothing until startTimedBlocks has given it
// to its queue, behind whatever that queue was given before its time came.
bool ObjCBridge::blockDue(const QueuedBlock& b, double now) const {
    return !b.timed && (b.due == 0.0 || now >= b.due) && queueRunnable(b.queue);
}

// The real queue behind a token, for a framework that wants one.
//
// A dispatch queue here is a token and a place in one FIFO -- see makeQueue --
// which is everything the guest needs and nothing a framework does. UIKit and
// CoreBluetooth take a dispatch_queue_t and *retain* it:
// -[CBCentralManager initWithDelegate:queue:options:] does it on its first
// instruction, and handed one of these tokens it read a guest address as an
// isa and the process went down inside objc_retain.
//
// So a token that crosses to a framework becomes a real queue, made once and
// kept. The main queue is the host's own, because that is what the guest means
// by it; everything else gets a serial queue of its own, which is what the
// guest's own FIFO is. Work the framework puts on one arrives on a host thread
// and enters the guest the way every other callback does -- by taking the
// turn.
void* ObjCBridge::hostQueueFor(uint32_t token) {
    if (!token) return nullptr;
    auto it = host_queues_.find(token);
    if (it != host_queues_.end()) return it->second;
    if (token != main_queue_ && !isGlobalQueue(token) &&
        !queue_labels_.count(token)) {
        return nullptr;
    }
    dispatch_queue_t q =
        token == main_queue_
            ? dispatch_get_main_queue()
            : (isGlobalQueue(token)
                   ? dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0)
                   : dispatch_queue_create("ios32.guest", DISPATCH_QUEUE_SERIAL));
    // Retained for the session: the guest holds the token for as long as it
    // likes and the framework holds the queue, and neither tells this side
    // when it is done with it.
    host_queues_[token] = (__bridge_retained void*)q;
    return host_queues_[token];
}

bool ObjCBridge::isGlobalQueue(uint32_t queue) const {
    for (const auto& q : global_queues_)
        if (q.second == queue) return true;
    return false;
}

// A dispatch_async block, onto the FIFO or onto a thread.
//
// The FIFO is right for the main queue: its blocks run on the context that has
// everything else to do, and the drain is that context coming back for them.
// It is wrong for every other kind, and wrong in a way that stops the app.
//
// A *global* queue is concurrent, which makes it the one place a guest is
// entitled to put work that never returns -- an artwork loader whose body is
// `sleep(0.1); take the semaphore; ...` around a `while (!stop)`, say. Run from
// the drain that block never gives the main context back, and the whole app is
// one frame old for ever.
//
// A queue the *guest made* is serial, and the FIFO is wrong for it for a
// quieter reason: a serial queue is a thread, and a guest puts on it exactly
// the work it does not want on the one it is on. The PartyTrack SDK puts a
// sixty-second run loop there from inside
// -application:didFinishLaunchingWithOptions:.
//
// So both get a guest thread, which is what libdispatch's own queues are made
// of. There are only kMaxGuestThreads of them; when they are all spoken for
// the block goes on the FIFO after all, because a dispatch_async that silently
// dropped its block is worse than one that runs it late -- and a queue with no
// free thread is a real libdispatch state too.
//
// IOS32_DISPATCH_THREADS=0 puts the old behaviour back. That is the
// falsification arm rather than a compatibility switch: with it set, a block
// that never returns must be seen to wedge its app, and check_dispatch's serial
// queue must be seen to run all three of its blocks through the drain instead.
void ObjCBridge::startAsyncBlock(uint32_t queue, uint32_t block, bool owned, uint32_t group) {
    static const bool threads = [] {
        const char* v = getenv("IOS32_DISPATCH_THREADS");
        return !v || strcmp(v, "0") != 0;
    }();
    // A dispatch_after whose time has come was given to its queue then, on a
    // device, and so before this block: it goes first.
    startTimedBlocks();
    // The guest's own queues go the same way, one block at a time.
    //
    // The PartyTrack SDK puts `[conn start]` and `[[NSRunLoop currentRunLoop]
    // runUntilDate:+60]` on its own it.partytrack.NetworkQueue from inside
    // -application:didFinishLaunchingWithOptions:, and drained from this FIFO
    // that minute belongs to the main context: the launch took sixty seconds.
    // On a device the block is on a thread and the launch returns in well under
    // one.
    //
    // The difference from a global queue is the ordering promise. A global
    // queue is concurrent and makes none, so every block may go out at once; a
    // serial queue promises its blocks run one after another in the order they
    // were submitted, and the whole of keeping that promise is the rule that
    // at most one of its blocks is ever out. queue_out_ holds that one, and
    // queueRunnable answers no for a queue while it does -- so the rest of the
    // queue's work sits in this FIFO in submission order and neither drain
    // touches it. reapThreadedQueues is what lets the next one go.
    //
    // This was written twice before and taken out twice, and both objections
    // are now answered rather than argued past. The first was that
    // -[dispatch_sync] drains the FIFO and then runs its own block, so a block
    // already out on a thread is one it would run *past*: runQueue now waits
    // for it, lending the turn while it does, which is the wait a device
    // makes. The second was that moving a block off the FIFO makes the order
    // it ran in invisible, because the drain's "queue X runs block Y" line was
    // the only record -- so a thread that runs one now says so in a line of
    // the same shape, and check_dispatch reads both. What made that check
    // possible at all is a probe that can hold a block open: m32run --dispatch
    // gives one block an invoke of _pthread_mutex_lock on a mutex the probe
    // is already holding, so the moment the block ends is the probe's to
    // choose and nothing here depends on the clock.
    // Not a queue aimed at the main queue, whose work is the main thread's:
    // a browser makes its deferred-initialisation queue that way and its blocks
    // register with its notification service, which exists on the main thread
    // and nowhere else.
    const bool threaded = threads && !targetsMainQueue(queue) &&
                          (isGlobalQueue(queue) || isGuestQueue(queue));
    // A queue the guest has suspended, or one aimed at a suspended queue,
    // starts nothing: the block waits here, in the order it came, and the
    // resume that takes the count to nothing puts it out (queueResumed). It
    // used to go straight out to a thread whatever the count said, which
    // only the drains asked, so a block given to a serial queue between its
    // dispatch_suspend and its dispatch_resume ran before the resume where
    // an iPhone of iOS 9 ran it after.
    const bool suspended = queueSuspended(queue);
    if (threaded && !suspended) {
        // A serial queue may only have one out, and only once the blocks
        // submitted to it before this one have gone: one held by a suspend
        // that has just been lifted, or one waiting for a thread, is still on
        // the FIFO and is owed its turn first. A global queue is concurrent
        // and has no such bound.
        const double now = dispatchNow() / 1e9;
        const bool first =
            isGlobalQueue(queue) ||
            (queueRunnable(queue) &&
             std::none_of(queued_blocks_.begin(), queued_blocks_.end(),
                          [&](const QueuedBlock& b) {
                              return b.queue == queue && blockDue(b, now);
                          }));
        if (first && handQueueBlockToThread(queue, block, owned, group)) return;
    }
    // Left here, a block that is a thread's waits for a thread: marked, so
    // that the main thread's drain steps over it and the reap puts it out when
    // one is free. A device has a fixed pool too, and what is behind a full
    // pool waits for it -- it never runs on the main thread. A network scanner
    // puts one blocking connect per address of its subnet on a global queue,
    // 254 of them with a timeout each; the first 64 had threads, and the main
    // thread's drain took the rest one at a time and did not come back to its
    // run loop for five minutes.
    queued_blocks_.push_back({queue, block, 0.0, threaded, owned, false, group});
    // One a suspend holds back is nothing to run yet. The main thread's is
    // run when it is back at its run loop; any other the main context is to
    // run ends a sleep it is in, see waitOutMainSleep.
    if (threaded || suspended) return;
    if (queue == main_queue_ || targetsMainQueue(queue)) askMainQueue();
    else wakeMainSleep();
}

// A dispatch_after's block, as libdispatch makes one: a timer which, when it
// fires, gives the block to its queue as dispatch_async gives one -- behind
// what that queue was given before the moment, on a thread of its own where
// the queue's blocks go to threads, held while the queue or a queue up its
// target chain is suspended. So it waits here timed (QueuedBlock::timed),
// and is given to its queue when its time comes (startTimedBlocks).
//
// It used to wait on the FIFO where it was given, for whichever drain found
// it due, and that was the main thread's: a global queue's or a serial
// queue's dispatch_after ran on the main thread, where a device runs it on a
// thread of its pool -- and a serial queue's ran ahead of the blocks given
// to that queue after it and before its time, which a device runs first.
//
// The main queue's alone still waits that way. Its blocks are the main
// thread's drain's whatever happens, and the drain runs it at the first
// turn its time has come, as the main queue's own timer would. A time that
// has already come -- DISPATCH_TIME_NOW above all -- is a dispatch_async
// now, which is what libdispatch makes of one.
void ObjCBridge::queueAfter(uint32_t queue, uint32_t block, double due, bool owned) {
    if (queue == main_queue_) {
        queued_blocks_.push_back({queue, block, due, false, owned});
        askMainQueue(due);
        return;
    }
    if (due <= dispatchNow() / 1e9) {
        startAsyncBlock(queue, block, owned);
        return;
    }
    QueuedBlock b{queue, block, due, false, owned};
    b.timed = true;
    queued_blocks_.push_back(b);
    ++timed_blocks_;
}

// The timed blocks whose time has come, each given to its queue as
// dispatch_async gives a block, the earliest time first: the order their
// timers fire in on a device, and so the order they join their queues in.
// Asked wherever a queue's order is about to be acted on -- each reap, a
// dispatch_async, a dispatch_sync -- so that a block given after one's time
// has come goes behind it, as on a device, and not ahead of it for having
// come before the next pump.
void ObjCBridge::startTimedBlocks() {
    if (!timed_blocks_ || starting_timed_ || shut_down_) return;
    starting_timed_ = true;
    const double now = dispatchNow() / 1e9;
    for (;;) {
        // Looked for again each time: giving one to its queue can make a
        // thread, and making one can queue work of its own.
        auto next = queued_blocks_.end();
        for (auto it = queued_blocks_.begin(); it != queued_blocks_.end(); ++it) {
            if (it->timed && now >= it->due &&
                (next == queued_blocks_.end() || it->due < next->due)) {
                next = it;
            }
        }
        if (next == queued_blocks_.end()) break;
        const QueuedBlock b = *next;
        queued_blocks_.erase(next);
        --timed_blocks_;
        startAsyncBlock(b.queue, b.block, b.owned, b.group);
    }
    starting_timed_ = false;
}

// One block, out on a guest thread. False when there was no thread to be had,
// and then the caller must leave the block where the FIFO can still reach it:
// a dispatch_async that silently dropped its block is worse than one that runs
// it late, and a queue with no free thread is a real libdispatch state too.
bool ObjCBridge::handQueueBlockToThread(uint32_t queue, uint32_t block, bool owned,
                                        uint32_t group) {
    // The literal standing where the block's own argument stands is the whole
    // ABI of a no-argument block, the same way callGuestBlock calls one -- the
    // difference here is only which context runs it. Guest data, so the
    // literal has to be shown to fit in a mapped region before its invoke is
    // believed.
    const uint32_t end = memory_.regionEnd(block);
    const uint32_t invoke = end > block && end - block >= kGuestBlockHeader
                                ? memory_.read<uint32_t>(block + 12)
                                : 0;
    if (!invoke) return false;
    const uint32_t thread = createThread(invoke, block, queue);
    if (!thread) return false;
    // "hands", not "runs": the drain says "queue X runs block Y" and that line
    // is read as the record of what the FIFO did -- by the suite, and by
    // anyone reading a log. This one is the opposite claim and must not be
    // mistaken for it. It still carries the order, because it is printed at
    // the moment the hand-over happens and the drain's lines are printed at
    // theirs; what a serial queue's order needs is the two read together.
    NSLog(@"ios32: queue %#x hands block %#x (invoke %#x) to a thread of its own",
          queue, block, invoke);
    // A global queue keeps no order, so its blocks are not in queue_out_ --
    // nothing is waiting behind them and queueRunnable must go on saying yes.
    // They are still remembered, because a block dispatched into a group has
    // to leave it when it ends whichever side ran it.
    // With the run the slot is on, read here in the section the thread was
    // made in: the identity is the slot's and outlives the thread.
    const QueueOut out{block, thread, guestThreadRun(thread), owned, group};
    if (isGlobalQueue(queue)) blocks_out_.push_back(out);
    else queue_out_[queue] = out;
    return true;
}

// The queues whose out block has finished, and the next block of each.
//
// Polled rather than signalled. A guest thread's own host thread publishes
// `done` under the section, at the end of hostedThreadMain, which is code
// that must not run guest work of its own -- and handing the next block over
// would be.
void ObjCBridge::reapThreadedQueues() {
    if (shut_down_) return;
    // The dispatch_afters whose time has come, first: on a device each was
    // given to its queue at its time, and is owed its place in the queue's
    // order before anything below hands that queue's next block out.
    startTimedBlocks();
    // The concurrent queues' blocks first, which are here only for the group
    // accounting: a group nothing ever leaves is one whose notify never runs,
    // and the screen waiting for that notify stays empty.
    // The references the queues held to the blocks that have finished, given
    // back once both walks are over: a dispose helper the release runs may
    // submit work of its own, onto these very lists.
    std::vector<uint32_t> finished;
    for (size_t i = 0; i < blocks_out_.size();) {
        if (!guestThreadDone(blocks_out_[i])) {
            ++i;
            continue;
        }
        const QueueOut out = blocks_out_[i];
        blocks_out_.erase(blocks_out_.begin() + i);
        noteGroupBlockFinished(out.block, out.group);
        if (out.owned) finished.push_back(out.block);
    }
    std::vector<uint32_t> freed;
    for (auto it = queue_out_.begin(); it != queue_out_.end();) {
        if (!guestThreadDone(it->second)) {
            ++it;
            continue;
        }
        // A block dispatched into a group leaves it as it finishes, whether it
        // ran here or on a thread: callGuestBlock does this for the ones it
        // runs, and a group nothing ever leaves is one whose notify never runs.
        noteGroupBlockFinished(it->second.block, it->second.group);
        freed.push_back(it->first);
        if (it->second.owned) finished.push_back(it->second.block);
        it = queue_out_.erase(it);
    }
    for (uint32_t block : finished) queueLetGoOf(block, true);
    const double now = freed.empty() ? 0.0 : dispatchNow() / 1e9;
    for (uint32_t q : freed) {
        // The next one this queue is owed goes out the same way, so that which
        // side runs a block does not depend on how far along the one before it
        // was. Erased only once the hand-over has succeeded: a block put back
        // at the front would jump the queues submitted before it, and the
        // deque's order across queues is the guest's submission order.
        auto n = std::find_if(
            queued_blocks_.begin(), queued_blocks_.end(),
            [&](const QueuedBlock& b) { return b.queue == q && blockDue(b, now); });
        if (n == queued_blocks_.end()) continue;
        if (targetsMainQueue(q)) continue;  // the main thread's drain runs it
        const uint32_t block = n->block;
        // And the rest of what the entry was, since one block -- a copy the
        // guest submits twice, or a source's handler beside an async of the
        // same copy -- can be on the same queue more than once, held or not.
        const bool owned = n->owned;
        const double due = n->due;
        const uint32_t group = n->group;
        if (handQueueBlockToThread(q, block, owned, group)) {
            // Found again rather than held: handQueueBlockToThread runs
            // createThread, which allocates out of the guest heap and can
            // queue work of its own.
            auto again = std::find_if(queued_blocks_.begin(), queued_blocks_.end(),
                                      [&](const QueuedBlock& b) {
                                          return b.queue == q && b.block == block &&
                                                 b.owned == owned && b.due == due &&
                                                 b.group == group && !b.timed;
                                      });
            if (again != queued_blocks_.end()) queued_blocks_.erase(again);
        }
    }
    handOutWaitingBlocks();
}

bool ObjCBridge::aGuestThreadToBeHad() const {
    size_t live = 0;
    for (const GuestThread& t : threads_) {
        if (t.countsAsGuestThread()) ++live;
    }
    return live < kMaxGuestThreads;
}

// The blocks that were owed a thread when there was none, put out as threads
// come free. Oldest first across the whole FIFO, which is the order the guest
// submitted them in; and a serial queue's only when it is that queue's oldest
// due block and the queue has nothing out, so a queue's own order holds
// whichever side runs its blocks. Stops at the first refusal: createThread
// refusing one is refusing all of them, and the rest wait for the next reap.
void ObjCBridge::handOutWaitingBlocks() {
    if (queued_blocks_.empty() || !aGuestThreadToBeHad()) return;
    const double now = dispatchNow() / 1e9;
    for (size_t tries = queued_blocks_.size(); tries; --tries) {
        std::set<uint32_t> serial_seen;
        uint32_t queue = 0, block = 0, group = 0;
        bool owned = false;
        double due = 0.0;
        for (const QueuedBlock& b : queued_blocks_) {
            if (!blockDue(b, now)) continue;
            const bool global = isGlobalQueue(b.queue);
            if (!global && !serial_seen.insert(b.queue).second) continue;
            if (!b.wants_thread) continue;
            if (!global && queue_out_.count(b.queue)) continue;
            queue = b.queue;
            block = b.block;
            owned = b.owned;
            due = b.due;
            group = b.group;
            break;
        }
        if (!block) return;
        if (!handQueueBlockToThread(queue, block, owned, group)) return;
        // Found again rather than held, for the reason the freed queues' are,
        // and by all of what it was: one waiting for a thread, as the one
        // taken was.
        auto again = std::find_if(queued_blocks_.begin(), queued_blocks_.end(),
                                  [&](const QueuedBlock& b) {
                                      return b.queue == queue && b.block == block &&
                                             b.owned == owned && b.due == due &&
                                             b.group == group && b.wants_thread;
                                  });
        if (again != queued_blocks_.end()) queued_blocks_.erase(again);
    }
}

void ObjCBridge::callGuestBlock(uint32_t queue, uint32_t block, uint32_t group) {
    // A block dispatched into a group leaves it as it finishes, whether it
    // finished well or not, and whether it could be called at all: a group
    // nothing ever leaves is one whose notify never runs, and the screen
    // waiting for that stays empty.
    struct Finish {
        ObjCBridge& bridge;
        uint32_t block, group;
        ~Finish() { bridge.noteGroupBlockFinished(block, group); }
    } finish{*this, block, group};
    if (!block) return;
    // Guest data, read with the fault handler disarmed, so the literal has to
    // be shown to fit in a mapped region before its invoke is believed.
    const uint32_t end = memory_.regionEnd(block);
    if (end <= block || end - block < kGuestBlockHeader) {
        NSLog(@"ios32: block %#x queued on %#x is not in mapped memory", block, queue);
        return;
    }
    const uint32_t invoke = memory_.read<uint32_t>(block + 12);
    if (!invoke) return;
    // Bounded, like every other native -> guest trace here: the first few say
    // whether the queues are running at all and in what order, and after that
    // they are one line per frame.
    if (queue_blocks_run_ < 20) {
        NSLog(@"ios32: queue %#x runs block %#x (invoke %#x)", queue, block, invoke);
    }
    ++queue_blocks_run_;
    const uint32_t was = current_queue_;
    current_queue_ = queue;
    // Running, for a dispatch_block_wait on another context: it has left the
    // FIFO and is not out on a thread, and is not finished either.
    ++blocks_running_[block];
    std::string why;
    // The literal standing where the block's own argument stands is the whole
    // ABI of a no-argument block.
    if (!callGuest(invoke, {block}, {}, nullptr, &why)) {
        NSLog(@"ios32: block %#x on queue %#x FAILED: %s", block, queue, why.c_str());
    }
    if (auto running = blocks_running_.find(block);
        running != blocks_running_.end() && --running->second == 0)
        blocks_running_.erase(running);
    current_queue_ = was;
}

// Everywhere a submitted block can be before it has finished. A block that
// is none of these has finished, or was never submitted anywhere this side
// can see -- which includes one the guest called itself, since a block object
// here is the block (see dispatch_block_create).
bool ObjCBridge::blockStillOwed(uint32_t block) {
    if (!block) return false;
    for (const QueuedBlock& b : queued_blocks_)
        if (b.block == block) return true;
    for (const auto& [queue, out] : queue_out_)
        if (out.block == block && !guestThreadDone(out)) return true;
    for (const QueueOut& out : blocks_out_)
        if (out.block == block && !guestThreadDone(out)) return true;
    if (blocks_running_.count(block)) return true;
    for (const auto& [group, waiting] : group_waiters_)
        for (const GroupWaiter& w : waiting)
            if (w.block == block) return true;
    return false;
}

void ObjCBridge::noteGroupBlockFinished(uint32_t block, uint32_t g) {
    // A call literal of this side's making has run and is nobody's now.
    if (dispatch_calls_.erase(block)) libc_.heap().free(block);
    // The group was looked up by the block, which has one group at most: a
    // block submitted twice -- the same copy, or a literal in a loop, whose
    // copies are one while nothing in it changes -- left it once, and the
    // group was never empty again.
    if (!g || !dispatch_groups_.count(g)) return;
    uint32_t n = memory_.read<uint32_t>(g);
    if (n) memory_.write<uint32_t>(g, --n);
    if (!n) runGroupWaiters(g);
}

void ObjCBridge::runGroupWaiters(uint32_t group) {
    auto it = group_waiters_.find(group);
    if (it == group_waiters_.end()) return;
    std::vector<GroupWaiter> waiting;
    waiting.swap(it->second);
    group_waiters_.erase(it);
    for (const GroupWaiter& w : waiting) startAsyncBlock(w.queue, w.block, w.owned);
}

// What a dispatch_sync waits for when the queue already has a block out on a
// thread of its own.
//
// A sync block is the last of its queue's work, not a jump to the front of it,
// so it goes behind the one that is out -- which on a device means blocking
// for exactly as long as that block runs. On the main context the wait
// pumps and hands the turn over between looks, the way the main-context
// semaphore wait does: the block's thread may want the turn, or queued work
// only the pump runs.
//
// Bounded, though, where a device is not. Five seconds is longer than any
// block a guest sync's behind on purpose, and the case this protects against
// is the one a device does not have -- a block that never ends, which would
// otherwise be a hang rather than a wait. Going on without it breaks the
// queue's order, so it says so.
//
// A suspended queue is waited for the same way, and for its resume: a sync
// block is a block the queue starts, and a suspended queue starts none, so
// on a device the caller waits until another thread lets the queue go. It
// used to run at once, ahead of the blocks the suspend was holding.
//
// And for as long as the resume takes, which is not bounded: a device waits
// for it however long it is, and for ever if it never comes, and a guest
// that sleeps on a worker before it resumes is a guest a device waits for.
// The five seconds were spent on the resume too until 2026-12-17, and the
// sync then ran ahead of the blocks the suspend held. The clock above runs
// only while nothing holds the queue, so it is the out block's alone. What
// does end this wait is the session's end, wherever its teardown has got to
// -- shut_down_, a guest that has died, the hosted threads being stopped, a
// goodbye whose budget is spent -- since a launcher that cannot close an app
// is worse than an app that hangs. A wait for a resume is said once at five
// seconds, and again when it ends, so that a hang is in the log.
void ObjCBridge::waitForQueueBlockOut(uint32_t queue) {
    auto out = queue_out_.find(queue);
    if (out == queue_out_.end() && !queueSuspended(queue)) return;
    // Onto its own thread from that thread: libdispatch calls this deadlock
    // and aborts. There is nothing to wait for -- the waiter *is* the block --
    // so the sync runs inline, which is what lets the guest survive it.
    // The block's own thread, by its run: a later thread in the same slot has
    // the same identity and is behind the block like anybody else -- or, the
    // slot having moved on, behind nothing, which the reap below finds.
    if (out != queue_out_.end() && current_thread_ &&
        current_thread_->identity == out->second.thread &&
        current_thread_->run == out->second.run) {
        NSLog(@"ios32: dispatch_sync on queue %#x from the block it would wait "
              @"for; running it inline", queue);
        queue_out_.erase(out);
        return;
    }
    constexpr double kQueueSyncWait = 5.0;
    auto now = [] {
        struct timeval tv;
        gettimeofday(&tv, nullptr);
        return tv.tv_sec + tv.tv_usec / 1e6;
    };
    const double began = now();
    double give_up = began + kQueueSyncWait;
    // Whether the wait for a resume has been said, which it is once.
    bool said = false;
    // Nothing out and nothing holding the queue: the sync block is next.
    auto clear = [&] { return !queue_out_.count(queue) && !queueSuspended(queue); };
    // The session's end, at whichever step of the teardown it is.
    auto ending = [&] {
        return shut_down_ || died_ || stop_threads_.load(std::memory_order_relaxed) ||
               goodbyeOverran();
    };
    // Whether to wait on: always while the queue is held, the five seconds
    // starting again from each look that finds it held; and otherwise until
    // they are up.
    auto waitOn = [&] {
        const double t = now();
        if (!queueSuspended(queue)) return t < give_up;
        give_up = t + kQueueSyncWait;
        if (!said && t - began >= kQueueSyncWait) {
            said = true;
            NSLog(@"ios32: dispatch_sync on queue %#x has waited %.0f s for the resume "
                  @"of a suspended queue; it waits on until the queue is resumed or the "
                  @"session ends, as a device waits",
                  queue, kQueueSyncWait);
        }
        return true;
    };
    auto done = [&] {
        if (said) {
            NSLog(@"ios32: dispatch_sync on queue %#x is let go after %.1f s", queue,
                  now() - began);
        }
    };
    auto goOnWithout = [&] {
        NSLog(@"ios32: dispatch_sync on queue %#x waited %.0fs for the block it "
              @"is behind and is going on without it; that queue's order is "
              @"broken from here",
              queue, kQueueSyncWait);
        queue_out_.erase(queue);
    };
    // A guest thread with a host thread of its own waits the way a thread
    // waits: out of the bridge and without the turn, for the whole of it. The
    // block it is behind is on another host thread and needs both for every
    // trap it makes, and the pump below is the main context's business. Spun in here instead, a guest thread holds the bridge from one
    // queue's dispatch_barrier_sync while the block it waits for sits at its
    // next send, and the main thread queues behind both.
    if (current_thread_ && current_thread_->hosted) {
        for (;;) {
            if (ending()) return;
            reapThreadedQueues();
            if (clear()) return done();
            if (!waitOn()) break;
            yieldGuestTurn(0.001);
        }
        goOnWithout();
        return;
    }
    // The main thread is blocked in the dispatch_sync on a device, so no block
    // of the main queue's runs until it returns: the drain this pumps runs
    // none while this is counted (runQueuedBlocks). What a worker or a
    // queue's thread would do meanwhile goes on, because the resume or the
    // block this waits for may be theirs -- a worker's UI send, which a device
    // makes on the worker and this side makes here, and the blocks of the
    // other queues the FIFO holds for the main thread to run
    // (runPoolBlocksFromMainWait), which a drain this wait is inside cannot.
    struct Waiting {
        uint32_t& n;
        explicit Waiting(uint32_t& count) : n(count) { ++n; }
        ~Waiting() { --n; }
    } waiting(main_sync_waits_);
    for (uint64_t spin = 0;; ++spin) {
        if (ending()) return;
        runPendingMainHops();
        if (!pumping_) pumpThreads();
        runPoolBlocksFromMainWait(queue);
        // A block out on a host thread of its own is advanced by nothing here;
        // what it is short of is this core. See handOverGuestTurn.
        handOverGuestTurn();
        reapThreadedQueues();
        if (clear()) return done();
        if (!waitOn()) break;
        // Past the five seconds, a millisecond a pass, as the main context's
        // sleep waits: the same pump, the same hops, a core given back. A
        // resume that never comes is a wait that never ends, and spun at a
        // quarter of a millisecond it is a core spent on it for as long.
        if (spin >= kMainWaitSpins) yieldGuestTurn(said ? 0.001 : kMainWaitYield);
    }
    goOnWithout();
}

// The FIFO's blocks that a device runs on a thread of its pool and this side
// runs from the main thread's drain -- a timer's, a descriptor source's or a
// registration handler, on a global queue or a guest queue, and a data
// source's on a global queue -- run from a main-context dispatch_sync that
// waits for something one of them may do, such as the resume of the queue it
// is behind. (A dispatch_after on such a queue was one of them until
// 2026-12-17; it goes to a thread now, which the reap in the wait hands it,
// see queueAfter.) Not the main queue's, nor
// those of a queue aimed at it, which wait for the main thread as they do on
// a device; not the queue waited for, whose blocks runQueue runs in order
// once the wait is over; and only what is here when it is asked, for the
// reason runQueuedBlocks takes only that. A source that comes due is queued
// first, since the pump that queues it may be the one this wait is inside.
void ObjCBridge::runPoolBlocksFromMainWait(uint32_t except) {
    pumpDispatchSources();
    const double now = dispatchNow() / 1e9;
    auto pools = [&](const QueuedBlock& b) {
        return b.queue != except && !b.wants_thread && b.queue != main_queue_ &&
               !targetsMainQueue(b.queue) && blockDue(b, now);
    };
    for (size_t n = std::count_if(queued_blocks_.begin(), queued_blocks_.end(), pools); n; --n) {
        auto it = std::find_if(queued_blocks_.begin(), queued_blocks_.end(), pools);
        if (it == queued_blocks_.end()) return;
        const QueuedBlock b = *it;
        queued_blocks_.erase(it);
        callGuestBlock(b.queue, b.block, b.group);
        queueLetGoOf(b.block, b.owned);
        if (shut_down_ || died_) return;
    }
}

void ObjCBridge::runQueue(uint32_t queue) {
    // Inside a drain too. A guest's dispatch_sync made from a block the main
    // thread's drain is running -- any main-queue block, a case of a
    // measurement app among them -- used to return here at once, so its block
    // ran ahead of the block out on the queue's thread, past the blocks a
    // suspend held and before the resume, where a device waits for all three.
    // And the wait without the drain's latch, which is the bridge's and not
    // this thread's: held for the wait, it kept the main thread's drain from
    // running anything while a worker waited here, the main-queue block that
    // was to resume the queue among them.
    //
    // After a dispatch_after whose time has come: given to the queue then on
    // a device, it is ahead of the sync block, and waited for.
    startTimedBlocks();
    waitForQueueBlockOut(queue);
    const bool was_draining = draining_queues_;
    // Except the main thread's own queues' blocks, inside a drain: those are
    // main-queue blocks, and run here they would run inside the one the drain
    // is running, which no device does. A worker's dispatch_sync onto the main
    // queue, made on the main thread by a hop that came inside a drain, goes
    // ahead of them as it always has.
    if (was_draining && (queue == main_queue_ || targetsMainQueue(queue))) return;
    draining_queues_ = true;
    const double now = dispatchNow() / 1e9;
    // A dispatch_after block on this queue is not work the queue is owed yet,
    // and a suspended queue is owed none at all -- so a dispatch_sync that
    // went behind either would be waiting on the clock or on a resume rather
    // than on the queue.
    auto owedNow = [&](const QueuedBlock& q) { return q.queue == queue && blockDue(q, now); };
    // And only what it was owed when this began, for the reason
    // runQueuedBlocks takes only what is already there. A sync block goes
    // behind the blocks submitted before it, not behind the ones submitted
    // while it waits: a thread that posts to the main queue in a loop, as fast
    // as the main thread runs them, kept this drain going for a minute while
    // the thread sync'd onto the same queue waited for a block that was
    // always one more behind. New ones go on the back, so the first `owed`
    // found from the front are the ones that were here.
    for (size_t owed = std::count_if(queued_blocks_.begin(), queued_blocks_.end(), owedNow);
         owed; --owed) {
        auto it = std::find_if(queued_blocks_.begin(), queued_blocks_.end(), owedNow);
        if (it == queued_blocks_.end()) break;
        QueuedBlock b = *it;
        queued_blocks_.erase(it);
        callGuestBlock(b.queue, b.block, b.group);
        queueLetGoOf(b.block, b.owned);
    }
    draining_queues_ = was_draining;
    if (!was_draining) drainEnded();
}

// See host_work_. Only what is already here, for the reason runQueuedBlocks
// takes only what is already there: work that queues more must not hold the
// pump, and nothing this side synthesises is owed a same-turn successor.
void ObjCBridge::queueHostWork(void (^work)()) {
    if (!work || shut_down_) return;
    host_work_.push_back([work copy]);
}

void ObjCBridge::runHostWork() {
    if (host_work_.empty()) return;
    std::deque<void (^)()> due;
    due.swap(host_work_);
    for (void (^work)() : due) {
        if (!shut_down_) work();
        [work release];
    }
}

// The main queue's work, run inside a turn of the main run loop the guest
// asked for, as a device's main queue is drained from inside that loop. The
// pump drains it at the guest's traps, and inside a turn there are none: the
// guest is waiting in the host's run loop for the turn to end. A guest may
// dispatch a block to the main queue from
// -application:didFinishLaunchingWithOptions: and spin -runMode:beforeDate:
// until the block has run -- which, with nothing to run it, is for ever, its
// launch never returning. Posted into the turn rather than run before it, so
// that it runs as any source of that loop would, in the turn's own mode.
void ObjCBridge::drainMainQueueInTurn(const void* mode) {
    if (!pthread_main_np() || shut_down_ || died_) return;
    const bool owed = std::any_of(queued_blocks_.begin(), queued_blocks_.end(),
                                  [&](const QueuedBlock& b) { return isMainQueues(b); });
    if (!owed) return;
    ObjCBridge* self_ = this;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), mode ? (CFTypeRef)mode : kCFRunLoopDefaultMode, ^{
        if (self_->shut_down_ || self_->died_) return;
        GuestTurn turn(*self_, -1.0);
        // And the bridge, because the FIFO is bridge state and the turn is not
        // the mutex: a guest thread with a host thread of its own interprets
        // without the turn and pushes onto queued_blocks_ from its
        // dispatch_async trap, under the section. See the dispatch_sync hop.
        BridgeSection section(*self_);
        self_->runQueuedBlocks(true, true);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

// The main queue's blocks, where a device runs them.
//
// A device's main thread comes to its main queue between the callouts of its
// run loop and nowhere else. The FIFO was drained by the pump, which runs at
// the guest's traps, at the end of each of its callbacks and in its waits, so
// a block given to the main queue ran in the middle of what the main thread
// was doing: one dispatched from -application:didFinishLaunchingWithOptions:
// ran as that returned, before UIApplicationDidFinishLaunchingNotification and
// -applicationDidBecomeActive:, where an iPhone 5 on iOS 9 ran it after both,
// after the first layout and after the timers that were due
// (tools/devprobe/cases/fw_launch_order.m), and one dispatched from a table's
// -cellForRow ran between two rows of the same layout.
//
// So each block the guest gives its main queue takes one place on the host's,
// which the host's run loop serves as a device's does -- in its order among
// the framework's own work there, an NSOperationQueue's, and inside a loop a
// framework turns -- and for the place the oldest block that is due is run.
// The FIFO stays what holds them: a suspend, a dispatch_sync that goes behind
// them and the end of the session all look there.
//
// Not in the place itself, though. A guest's block can turn the loop until
// its dialogue is answered, and inside a block of the host's main queue that
// loop would serve nothing of the queue's: not the dialogue's presentation,
// and not the launcher, which shares the queue with the guest here and does
// not on a device. The place gives the run to the loop (giveToMainLoop), and
// where the host's queue has something of the guest's behind it in the same
// pass, that call finds the place reached and runs the block first
// (answerMainQueueFirst), so the order is the queue's.
void ObjCBridge::askMainQueue(double due) {
    if (shut_down_) return;
    ObjCBridge* self_ = this;
    const double left = due > 0.0 ? due - dispatchNow() / 1e9 : 0.0;
    if (left > 0.0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(left * 1e9)),
                       dispatch_get_main_queue(), ^{
                           if (g_bridge != self_) return;
                           self_->main_queue_asks_.fetch_add(1, std::memory_order_relaxed);
                           self_->mainQueueReached();
                       });
        return;
    }
    main_queue_asks_.fetch_add(1, std::memory_order_relaxed);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_bridge == self_) self_->mainQueueReached();
    });
}

void ObjCBridge::mainQueueReached() {
    ++main_queue_reached_;
    main_queue_reached_depth_ = host_call_depth_;
    haveReachedAnswered();
}

void ObjCBridge::haveReachedAnswered() {
    ObjCBridge* self_ = this;
    giveToMainLoop(^{
        if (g_bridge == self_) self_->answerMainQueue();
    });
}

// Not inside another block's run: a loop turned by a block of the main queue
// does not serve the main queue, on a device either. What was reached
// meanwhile is answered as that block ends, here or by drainEnded.
void ObjCBridge::answerMainQueue() {
    while (main_queue_reached_ > 0 && !draining_queues_) {
        --main_queue_reached_;
        main_queue_asks_.fetch_sub(1, std::memory_order_relaxed);
        serveMainQueue();
    }
    if (main_queue_reached_ > 0) main_queue_put_off_.store(true, std::memory_order_relaxed);
}

void ObjCBridge::drainEnded() {
    if (main_queue_put_off_.exchange(false, std::memory_order_relaxed)) haveReachedAnswered();
}

void ObjCBridge::serveMainQueue() {
    if (shut_down_ || died_) return;
    GuestTurn turn(*this, -1.0);
    // Turned away, it is left to the idle pump, which asks again.
    if (!turn.held()) return;
    BridgeSection section(*this);
    // Not inside a once; see runQueuedBlocks.
    if (shut_down_ || died_ || draining_queues_ || onces_here_ > 0) return;
    const double now = dispatchNow() / 1e9;
    auto it = std::find_if(queued_blocks_.begin(), queued_blocks_.end(), [&](const QueuedBlock& b) {
        return isMainQueues(b) && blockDue(b, now);
    });
    if (it == queued_blocks_.end()) return;
    const QueuedBlock b = *it;
    queued_blocks_.erase(it);
    draining_queues_ = true;
    callGuestBlock(b.queue, b.block, b.group);
    queueLetGoOf(b.block, b.owned);
    draining_queues_ = false;
}

void ObjCBridge::runQueuedBlocks(bool from_wait, bool main_too) {
    if (draining_queues_) return;
    // Before the emptiness test, not after it: a queue whose out block has
    // just finished may have its next one waiting here, and a session whose
    // only remaining guest work is that block would otherwise never look.
    reapThreadedQueues();
    if (queued_blocks_.empty()) return;
    // Not from inside a framework call, either. The pump runs at the guest's
    // slow traps, and a guest method a framework calls back holds whatever
    // lock the framework took around the call. -[CALayer init] holds
    // QuartzCore's class-description lock while it asks the guest's layer class
    // about itself; a trap in that answer pumped, the drain ran a block that
    // made a web view, and that view's -[CALayer init] waited on the same lock
    // on the same thread for ever. A device never runs a queued block in the
    // middle of a framework's call. A run loop the guest turns is the
    // exception, being where a device does run them, and so is a guest's own
    // wait, which may be waiting for exactly such a block.
    if (!from_wait && host_call_depth_ > g_run_loop_turns) return;
    draining_queues_ = true;
    const double now = dispatchNow() / 1e9;
    // Only what is already here. A block that queues another must not be able
    // to hold the pump for ever, and on a real queue its successor would not
    // have run in this turn either.
    //
    // Stepped over rather than stopped at: a timer that is not due yet, and a
    // queue the guest has suspended, hold nothing back from the queues behind
    // them. Which is why this walks the deque instead of popping the front --
    // the ones left over are exactly the ones nothing is owed for.
    //
    // And the main queue's blocks only where the main thread is at its run
    // loop (askMainQueue), which a trap, a wait and the end of a callback are
    // not, and only on the main thread. This drain runs
    // wherever the pump does, which includes a guest thread with a host
    // thread of its own waiting in a lock -- and a main-queue block run
    // there is UI and main-thread state touched from a worker. A browser's
    // deferred initialisation went to the main queue by dispatch_after and ran
    // on its Breakpad queue's thread, where its notification service does not
    // exist. Stepped over here and left for the main thread.
    //
    // Nor while this thread is inside a dispatch_once block. The main queue's
    // work waits for the main thread to come back to its run loop, and a main
    // thread inside a once has not. A guest's shared instance can be made in
    // one, by an -init that waits for its worker threads; that wait pumps,
    // and a main-queue block drained from it asked +sharedInstance for the
    // instance still being made. The once was this thread's own, so it was
    // answered as a recursion -- at once, with nil -- and the block faulted at
    // nil+0x5c.
    //
    // And never, on the main thread, a block that is waiting for a thread of
    // its own (see startAsyncBlock): its queue is a background one, and what
    // the guest put there may block for as long as it likes.
    //
    // Nor the main queue's while the main thread waits in a dispatch_sync,
    // where a device's main thread is blocked and runs no block of its queue.
    const bool on_main = pthread_main_np() != 0;
    const bool main_queue_waits = !main_too || !on_main || onces_here_ > 0 || main_sync_waits_ > 0;
    size_t at = 0;
    for (size_t n = queued_blocks_.size(); n && at < queued_blocks_.size(); --n) {
        if (!blockDue(queued_blocks_[at], now) ||
            (on_main && queued_blocks_[at].wants_thread) ||
            (main_queue_waits && isMainQueues(queued_blocks_[at]))) {
            ++at;
            continue;
        }
        QueuedBlock b = queued_blocks_[at];
        queued_blocks_.erase(queued_blocks_.begin() + at);
        callGuestBlock(b.queue, b.block, b.group);
        queueLetGoOf(b.block, b.owned);
    }
    draining_queues_ = false;
    drainEnded();
}

bool ObjCBridge::haveLiveSources() const {
    if (!notify_watches_.empty() || !ended_watches_.empty()) return true;
    for (const auto& e : dispatch_sources_) {
        const DispatchSource& s = e.second;
        // A cancel handler a suspend is holding is still to run.
        if (s.cancelled) {
            if (s.cancel_owed) return true;
            continue;
        }
        if (s.registration && !s.registered) return true;
        if (s.handler && (s.kind == DispatchSource::Kind::Read ||
                          s.kind == DispatchSource::Kind::Write || s.watch))
            return true;
        if (s.handler && (s.kind == DispatchSource::Kind::Timer ? s.armed : s.merged))
            return true;
    }
    return false;
}

// The timer sources, fired onto the FIFO they were created against.
//
// Called from the pump immediately before runQueuedBlocks, so a handler that
// comes due now is run in the same turn rather than one pump later. That
// ordering is the whole reason this is a separate pass and not something
// _dispatch_source_set_timer does once: a repeating timer has to put itself
// back after every firing, and the only place that knows the clock has moved
// is the pump.
void ObjCBridge::pumpDispatchSources() {
    pumpNotifications();
    if (dispatch_sources_.empty()) return;
    const double now = dispatchNow() / 1e9;
    const size_t before = queued_blocks_.size();
    for (auto& entry : dispatch_sources_) {
        const uint32_t token = entry.first;
        DispatchSource& s = entry.second;
        // A source cancelled while it was suspended has its cancel handler
        // run once it is resumed, as libdispatch delivers it from the
        // source's own invocation, which a suspended source does not have.
        if (s.cancelled) {
            if (s.cancel_owed && !queueSuspended(token)) {
                s.cancel_owed = false;
                if (s.cancel_handler) startAsyncBlock(s.queue, s.cancel_handler);
            }
            continue;
        }
        // The registration handler goes first and once, the first time the
        // source is running: that is when the real one says the source has
        // been installed.
        if (s.registration && !s.registered && queueRunnable(token)) {
            s.registered = true;
            queued_blocks_.push_back({s.queue, s.registration, 0.0});
        }
        // A descriptor's source fires while the descriptor is ready, asked
        // here without waiting. Level-triggered, as libdispatch's are: once
        // per turn while there is something to read, not once per arrival,
        // and never twice outstanding. A read delivers how many bytes are
        // waiting -- zero with the descriptor readable is the far end gone,
        // which is how GCDAsyncSocket tells EOF from data.
        if (s.kind == DispatchSource::Kind::Read || s.kind == DispatchSource::Kind::Write) {
            if (!s.handler || !queueRunnable(token)) continue;
            bool queued = false;
            for (const QueuedBlock& q : queued_blocks_) {
                if (q.block == s.handler) queued = true;
            }
            if (queued) continue;
            const bool reading = s.kind == DispatchSource::Kind::Read;
            struct pollfd pfd = {static_cast<int>(s.handle),
                                 static_cast<short>(reading ? POLLIN : POLLOUT), 0};
            if (::poll(&pfd, 1, 0) <= 0 || (pfd.revents & POLLNVAL)) continue;
            if (reading) {
                int waiting = 0;
                if (::ioctl(pfd.fd, FIONREAD, &waiting) < 0) waiting = 0;
                s.data = static_cast<uint32_t>(waiting > 0 ? waiting : 0);
            } else {
                // Room in the send buffer is what libdispatch estimates; its
                // size is the honest upper bound.
                int room = 0;
                socklen_t len = sizeof room;
                if (::getsockopt(pfd.fd, SOL_SOCKET, SO_SNDBUF, &room, &len) < 0) room = 1;
                s.data = static_cast<uint32_t>(room > 0 ? room : 1);
            }
            queued_blocks_.push_back({s.queue, s.handler, 0.0});
            continue;
        }
        // A data source delivers what was merged into it, coalesced the way
        // libdispatch coalesces: everything since the handler last ran, in
        // one call. The handler reads it with dispatch_source_get_data. And
        // so does one the kernel feeds, which is asked first.
        if (s.kind != DispatchSource::Kind::Timer) {
            if (!queueRunnable(token)) continue;
            askTheKernel(s);
            // Never two runs of one handler out. libdispatch has it so, and a
            // second would change under the first what
            // dispatch_source_get_data answers it.
            if (!s.handler || !s.merged || blockStillOwed(s.handler)) continue;
            s.data = s.pending;
            s.pending = 0;
            s.merged = false;
            // On a queue of the guest's own, the handler is that queue's work
            // and goes where the queue's other blocks go: to a thread, one at
            // a time. Run from the drain it ran on whichever thread pumped,
            // which is the main thread, and a handler is entitled to block
            // its queue. Parse fires -[PFEventuallyQueue _runCommands] from a
            // DATA_ADD source on its processing queue and waits there for a
            // network command; on the main thread that wait holds the launch
            // for good. A timer is not this: see below. A global queue's
            // go to a thread too, where a handler that reads the directory it
            // was told of is not the main thread's to wait for.
            if ((isGuestQueue(s.queue) && !targetsMainQueue(s.queue)) || isGlobalQueue(s.queue))
                startAsyncBlock(s.queue, s.handler);
            else
                queued_blocks_.push_back({s.queue, s.handler, 0.0});
            continue;
        }
        if (!s.armed || !s.handler) continue;
        // A source is *born* suspended -- dispatch_source_create sets the
        // count to one and only the guest's own dispatch_resume brings it back
        // to zero -- so this is what keeps a timer from firing between
        // dispatch_source_create and the resume that starts it. All five apps
        // that create a source import dispatch_resume; see the create.
        if (!queueRunnable(token)) continue;
        if (now < s.next_fire) continue;
        // Never two firings of one source outstanding at once. libdispatch
        // coalesces a timer whose deadline passed several times over into a
        // single delivery, and here the alternative is unbounded: a handler
        // that takes longer than its own interval would be queued again on
        // every pump for ever.
        bool already = false;
        for (const QueuedBlock& q : queued_blocks_) {
            if (q.block == s.handler) already = true;
        }
        if (!already) queued_blocks_.push_back({s.queue, s.handler, 0.0});
        // How many times it fired since the handler last ran, which coalesced
        // is one.
        s.data = 1;
        // Onto the FIFO directly rather than through startAsyncBlock, which is
        // the one thing this must not reuse. That function hands a block on a
        // *global* queue a guest thread of its own, which is right for work
        // entitled never to return and wrong for a tick: a 60 Hz timer on a
        // global queue would ask for sixty threads a second and there are
        // kMaxGuestThreads of them altogether.
        if (s.interval <= 0.0) {
            // A one-shot. Left armed it would fire again on the next pump,
            // which is two milliseconds later.
            s.armed = false;
            continue;
        }
        s.next_fire += s.interval;
        // A deadline already in the past again means the app was away for
        // longer than one interval -- backgrounded, or held by a long guest
        // call -- and the ticks it slept through are not owed to it.
        if (s.next_fire <= now) s.next_fire = now + s.interval;
    }
    // What came for the main queue has its place there, as a block has.
    for (size_t i = before; i < queued_blocks_.size(); ++i) {
        if (isMainQueues(queued_blocks_[i])) askMainQueue();
    }
}
