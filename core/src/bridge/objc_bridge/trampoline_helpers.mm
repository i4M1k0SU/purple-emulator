// Part of core/src/bridge/objc_bridge.mm: what a native-to-guest callback is told and what stands in when one is refused.
// Native -> guest callbacks, bounded like the outbound trace and raised by the
// same variable: the interesting ones (touches) arrive long after the first
// four hundred.
uint64_t trampolineLogLimit() { return traceLimit() > 3000 ? traceLimit() : 400; }

// ...and bounded per selector as well as in total, which on a real device is
// the bound that matters.
//
// A phone has an accelerometer and a simulator does not. A guest that installs
// itself as its delegate has -accelerometer:didAccelerate: arrive sixty times a
// second from the moment the app starts: in the device log this was written for
// it took 174 of the 400 lines by itself, and the budget was spent at the same
// second the menu finished appearing. Every callback a person could then cause
// -- every button, every touch -- was invisible, which is the only kind this
// trace exists for. The log said nothing about the taps and was read as saying
// the taps did nothing.
//
// So a selector already said eight times stops spending the budget, and one
// nobody has seen still gets its line however late it comes. The total is
// still bounded, an order of magnitude higher, because a flood of *distinct*
// selectors is a different failure and needs a different limit.
//
// Keyed by class and selector together, for the reason the line itself is:
// two of a guest's classes implement touchesEnded:withEvent:, and which one
// UIKit picked is the whole question when a button stops working.
std::mutex& trampolineSaidLock() {
    static std::mutex m;
    return m;
}
std::unordered_map<std::string, uint32_t>& trampolineSaid() {
    static std::unordered_map<std::string, uint32_t> said;
    return said;
}

// The call sites a performSelector... line has been written for, by the
// address the send returns to. Under trampolineSaidLock.
std::set<uint32_t>& performSaid() {
    static std::set<uint32_t> said;
    return said;
}

bool sayTrampolineCall(uint64_t seq, const char* key) {
    if (seq <= trampolineLogLimit()) return true;
    if (traceLimit() > 3000) return seq <= traceLimit();
    if (seq > trampolineLogLimit() * 10) return false;
    std::lock_guard<std::mutex> lock(trampolineSaidLock());
    return trampolineSaid()[key ? key : "?"]++ < 8;
}

// Both of those counters are the *session's*, and were the process's.
//
// A budget spent by the first app is a budget the second one does not have:
// g_trampoline_calls was past the opening allowance before the second guest
// ran an instruction, and the eight-per-selector allowance after it had
// already been spent on the same selector names. So a second session's
// callbacks were invisible by construction -- and the second session is the
// one anybody is reading, because "works the first time, not the second" is
// the whole class of fault this host has.
//
// It cost an afternoon: a run of the same app twice showed `-> guest
// [MainViewController mainLoop]` 392 times in the first session and none at
// all in the second, which reads exactly like a frame callback that stopped
// arriving. It had not stopped. Nothing was printing it.
//
// The same of the PERFORM line's call sites and of the eight lines each that
// a send carried to the main thread and a send made again there are given,
// which lasted for the process after these two did not: a second session sent
// the same selectors from the same addresses and said nothing, which reads as
// a launch that took another path.
void resetTrampolineTrace() {
    g_trampoline_calls = 0;
    g_main_thread_hops.store(0, std::memory_order_relaxed);
    g_main_thread_retries.store(0, std::memory_order_relaxed);
    std::lock_guard<std::mutex> lock(trampolineSaidLock());
    trampolineSaid().clear();
    performSaid().clear();
}

// The guest cell argument `arg` of a block call is pointed at. There is a set
// per live native -> guest call, because a block re-entered from inside itself
// must not write over the cell the outer call handed the framework -- and no
// two calls hold one slot at the same time, which is what makes the claimed
// slot the right index. See ObjCBridge::claimCallSlot.
uint32_t structOutSlot(ObjCBridge& b, Trampoline& t, size_t arg) {
    const size_t level = static_cast<size_t>(b.callSlot());
    while (t.struct_slots.size() <= level) {
        t.struct_slots.push_back(b.allocGuest(t.shape->args.size() * 64));
    }
    const uint32_t base = t.struct_slots[level];
    return base ? base + static_cast<uint32_t>(arg) * 64 : 0;
}

uint32_t blockOutSlot(ObjCBridge& b, Trampoline& t, size_t arg) {
    const size_t level = static_cast<size_t>(b.callSlot());
    while (t.out_slots.size() <= level) {
        t.out_slots.push_back(b.allocGuest(t.shape->args.size() * 8));
    }
    const uint32_t base = t.out_slots[level];
    return base ? base + static_cast<uint32_t>(arg) * 8 : 0;
}

// A declined callback the framework will not send a second time by itself.
//
// UIKit spends a view's layout the moment it calls -layoutSubviews: the flag
// is cleared on the way in, whether or not anything happened inside. So a
// decline there is not a late callback, it is a callback that never happens
// again -- and a guest may build its OpenGL framebuffer in -layoutSubviews. A
// guest's thread can be detached during -applicationDidFinishLaunching: and
// spend the next seconds loading textures with the guest turn held, which is
// exactly when the view's one and only layout pass arrived. It was declined; the
// framebuffer was never built; and the guest went on running its loop at full
// speed, drawing every frame into nothing.
//
// Asked for again rather than waited for. Waiting is what the decline is
// avoiding -- it is the main thread, and the holder may be seconds from
// letting go -- and a layout that lands a frame later is a layout that lands.
// Re-arming keeps costing an empty pass per frame for as long as the guest
// stays busy, which is what any view that invalidates itself costs, and it
// stops the moment the turn is free.
//
// Only the two passes that are recoverable this way. A declined touch or
// lifecycle callback has no equivalent of setNeedsLayout, and pretending
// otherwise would deliver it in the wrong order or twice.
// What a framework callback must never answer with, whatever went wrong.
//
// A trampoline that cannot run the guest -- because the turn was refused, or
// because the guest has stopped -- writes zero into the return and comes back.
// For nearly every selector that is nil, and nil is a fine answer to a
// question nobody can answer any more. For a handful it is a *raise*, and the
// raise happens inside UIKit with this bridge's boundary below it rather than
// above, so nothing catches it and the whole process aborts.
//
// That is how the emulator itself died on the phone. A guest faulted in a Swift
// dynamic cast; the session went down; UIKit went on laying out the table view
// it was already holding, asked the data source for a cell one turn of the run
// loop later, got nil, and raised "UITableView dataSource must return a cell
// from tableView:cellForRowAtIndexPath:". The report has -[NSAssertionHandler
// handleFailureInMethod:...] under _createPreparedCellForGlobalRow: and abort
// under that, with nothing of this project's in between except the signal
// handler.
//
// A blank cell for the moment before the session leaves the screen is not a
// good answer. It is only a very much better one than ending the process, and
// every one of these is a line in the log already: the decline and the stop
// both say so by name before this is reached.
//
// Only the selectors whose *documented* behaviour on nil is a raise. A guest
// that legitimately returns nil from -tableView:viewForHeaderInSection: is
// answering the question, and substituting there would put an empty view where
// the app wanted none.
id substituteForRefusedCallback(const char* sel, id self_obj) {
    // The receiver, for the selectors every implementation answers with it.
    // A class of the guest's that overrides -retain -- the singleton of this
    // era, whose -retain is `return self` and keeps no count -- is asked by
    // libobjc's objc_retain, and objc_retain's caller goes on with what came
    // back as the object it now holds. Zero, or the corpse after a death, was
    // then that object: a view's controller retained by UIKit's trait pass
    // in the turn after the guest died came back as the corpse, UIKit
    // updated the corpse's traits as a controller's, and "UIViewController
    // is missing its initial trait collection" ended the launcher out of the
    // CoreAnimation commit. -autorelease and -self make the same promise.
    if (self_obj && (strcmp(sel, "retain") == 0 || strcmp(sel, "autorelease") == 0 ||
                     strcmp(sel, "self") == 0)) {
        return self_obj;
    }
#if TARGET_OS_IPHONE
    if (strcmp(sel, "tableView:cellForRowAtIndexPath:") == 0) {
        return [[[UITableViewCell alloc] init] autorelease];
    }
    // An -initWithCoder: that answers nil is the other documented raise, and
    // it is the one that ended the process on the phone twice. NSKeyedUnarchiver
    // registers the object it is about to decode *before* calling this, so nil
    // is not "the guest declined to decode" -- it is a broken promise, and the
    // unarchiver says so: "This coder is expecting the replaced object
    // 0x155642840 to be returned from UIClassSwapper.initWithCoder instead of
    // <(null): 0x0>". The raise comes out through UIKit's nib loading, above
    // this bridge's boundary, so nothing catches it.
    //
    // The receiver is what a trivial implementation returns and it is the
    // object the unarchiver is already holding, so it is the one answer that
    // keeps the promise. But it must be *initialised* before it goes back:
    // UIKit decodes a view and then adds it to its superview, and
    // -[UIView _addSubview:positioned:relativeTo:] on a view whose UIKit half
    // was never built took the host down inside objc_setAssociatedObject at
    // address zero -- one guest fault, and the whole emulator with it.
    //
    // So the nearest class this side did *not* make is asked to do its own
    // -init on the object. That class is real UIKit: -[UIView init] is
    // -initWithFrame:CGRectZero and builds the layer, the bounds and the
    // rest. The object keeps its identity, which is what the unarchiver's
    // promise is about, and what comes back is something UIKit can use rather
    // than a block of zeros wearing a class name.
    if (strcmp(sel, "initWithCoder:") == 0 && self_obj) {
        Class up = object_getClass(self_obj);
        while (up && g_bridge && g_bridge->isSynthesisedClass((const void*)up)) {
            up = class_getSuperclass(up);
        }
        if (up && up != object_getClass(self_obj)) {
            struct objc_super sup = {self_obj, up};
            @try {
                // The superclass's own designated initialiser, sent *super*
                // so that the guest's override of it is not reached -- it
                // would be refused too, and what came back from
                // -[UIView init] was the corpse rather than the view:
                // "This coder is expecting the replaced object to be returned
                // from UIClassSwapper.initWithCoder instead of
                // <Ios32Corpse>", uncaught, out through the run loop.
                if ([up isSubclassOfClass:UIView.class]) {
                    ((id (*)(struct objc_super*, SEL, CGRect))objc_msgSendSuper)(
                        &sup, @selector(initWithFrame:), CGRectZero);
                } else {
                    ((id (*)(struct objc_super*, SEL))objc_msgSendSuper)(
                        &sup, @selector(init));
                }
            } @catch (NSException* e) {
                // A class whose designated initialiser is not -init says so by
                // raising, and there is nothing better to try; the receiver
                // still goes back, because nil is the raise this whole branch
                // exists to avoid.
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: %s could not be initialised after the guest "
                          @"stopped: %@",
                          class_getName(up), ios32::exceptionForTheLog(e));
                }
            }
        }
        // Always the receiver, whatever the initialiser answered. What the
        // unarchiver's promise is about is identity: it registered this object
        // before the call and will raise on anything else, including a
        // perfectly good object of the same class.
        return self_obj;
    }
    // A collection view is not the same case and is deliberately not answered
    // here. UIKit requires the cell to have come from
    // -dequeueReusableCellWithReuseIdentifier:, and there is no identifier to
    // dequeue with that this side knows -- the guest registered whatever it
    // registered. Substituting a plain UICollectionViewCell trades one raise
    // for another with a less useful message, so the name is written down and
    // the case is left.
    if (strcmp(sel, "collectionView:cellForItemAtIndexPath:") == 0) {
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: a collection view asked for a cell and the guest "
                  @"could not answer; UIKit will raise, and there is no "
                  @"identifier this side could dequeue with");
        }
        return nil;
    }
#endif
    (void)sel;
    return nil;
}

// The same question once the guest is gone rather than merely busy, where the
// answer is different: nothing is coming back for any selector, and nil is
// what the frameworks choke on. See Ios32Corpse.
id substituteAfterDeath(const char* sel, id self_obj) {
    if (id known = substituteForRefusedCallback(sel, self_obj)) return known;
    // Where the framework will *use* the answer rather than message it, the
    // corpse is the wrong stand-in and nil is the right one.
    //
    // Ios32Corpse exists because a nil cell aborts the host: UIKit keeps
    // asking after the guest stops, and it wants something it can send
    // messages to. A framework that takes the answer as a concrete value is a
    // different bargain -- it will read the object's own fields, and a corpse
    // has none of them.
    //
    // This is what the user sees as "the emulator itself went". CFNetwork
    // goes on running a connection after the session that started it has
    // ended, calls -connection:willSendRequest:redirectResponse: from a
    // dispatch worker, and takes what comes back as the request to send next.
    // Handed a corpse it dereferences it as an NSURLRequest and dies inside
    // itself -- "fatal signal 11 ... in CFNetwork", twelve frames under
    // libdispatch with nothing of this process's own above it, and a run of
    // "connection:willSendRequest:redirectResponse: FAILED: the guest has
    // stopped" immediately before.
    //
    // nil is also what each of these means on a real phone: do not follow the
    // redirect, do not cache the response, have no body stream. So the honest
    // answer and the safe one are the same answer.
    static const char* const kValueNotReceiver[] = {
        "connection:willSendRequest:redirectResponse:",
        "connection:willCacheResponse:",
        "connection:needNewBodyStream:",
        "connectionShouldUseCredentialStorage:",
    };
    for (const char* one : kValueNotReceiver) {
        if (strcmp(sel, one) == 0) return nil;
    }
    return [Ios32Corpse shared];
}

// A selector's name, or null for a word that is not a selector at all.
//
// sel_isMapped was put here to be the safe question and is not one. It reaches
// _dyld_get_objc_selector, which hashes the string -- so it runs strlen on
// whatever it is handed, exactly as sel_getName does. With the word 0x103 in
// the register that was a SIGSEGV in _platform_strlen, under
// objc::StringHashTable::tryGetIndex, under sel_isMapped, in a trampoline UIKit
// entered from -[UIViewController dealloc].
//
// So the pointer is established before libobjc is asked anything about it. It
// has to be a pointer at all, it has to be readable, and it has to reach a NUL
// inside a sane bound -- and the reading is done with vm_read_overwrite, which
// answers rather than faulting, a page at a time so that a string ending near
// a boundary is still read and one running past it stops there. Only then is
// libobjc asked, and only then is the name taken.
const char* selectorNameIfMapped(SEL s) {
    const uintptr_t addr = reinterpret_cast<uintptr_t>(s);
    // Below the first page is not an address, and above the user half is only
    // legal for a tagged pointer, which a selector is not.
    if (addr < 0x1000 || (addr >> 47) != 0) return nullptr;
    constexpr size_t kMaxSelector = 512;
    char buf[64];
    bool terminated = false;
    for (size_t at = 0; at < kMaxSelector && !terminated; at += sizeof buf) {
        vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(),
                              static_cast<vm_address_t>(addr + at), sizeof buf,
                              reinterpret_cast<vm_address_t>(buf),
                              &got) != KERN_SUCCESS) {
            // The whole chunk is not readable. A selector that ends before the
            // unreadable part is still a selector, so the shorter read is
            // tried once rather than giving up on the string.
            got = 0;
            for (size_t n = sizeof buf / 2; n >= 8; n /= 2) {
                if (vm_read_overwrite(mach_task_self(),
                                      static_cast<vm_address_t>(addr + at), n,
                                      reinterpret_cast<vm_address_t>(buf),
                                      &got) == KERN_SUCCESS) {
                    break;
                }
                got = 0;
            }
            if (!got) return nullptr;
        }
        for (vm_size_t i = 0; i < got; ++i) {
            if (!buf[i]) { terminated = true; break; }
            // A selector is ASCII. Anything else says this is not one, and
            // saying so here is cheaper than letting libobjc hash it.
            if (static_cast<unsigned char>(buf[i]) < 0x20 ||
                static_cast<unsigned char>(buf[i]) > 0x7e) {
                return nullptr;
            }
        }
        if (got < sizeof buf && !terminated) return nullptr;
    }
    if (!terminated) return nullptr;
    return sel_isMapped(s) ? sel_getName(s) : nullptr;
}

void askDeclinedCallbackAgain(id obj, const char* sel) {
#if TARGET_OS_IPHONE
    if (!obj) return;
    const bool layout = strcmp(sel, "layoutSubviews") == 0;
    const bool display = strcmp(sel, "drawRect:") == 0;
    if (!layout && !display) return;
    // Validated rather than asked -- see classDescendsFrom -- because this
    // runs on the failure path and the receiver is whatever the framework had.
    if (!classDescendsFrom(nativeClassOf((const void*)obj), [UIView class])) {
        return;
    }
    UIView* view = (UIView*)obj;
    if ([NSThread isMainThread]) {
        if (layout) {
            [view setNeedsLayout];
        } else {
            [view setNeedsDisplay];
        }
        return;
    }
    [view retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (layout) {
            [view setNeedsLayout];
        } else {
            [view setNeedsDisplay];
        }
        [view release];
    });
#else
    (void)obj;
    (void)sel;
#endif
}

// The selectors the guest has named as the body of a thread of its own.
//
// A thread's body is said exactly once, as the network's callbacks are, and a
// decline is worse here than there: the thread runs its trampoline, is told
// no, and ends, and whatever the body was going to do is never done.
// A body detached from -applicationDidBecomeActive: while a loader is detached
// beside it waited its two seconds behind the loader and was dropped; the
// loading screen then sat waiting for work that had never started. Recorded by
// name from the send that starts the thread, because by the time the body
// arrives the trampoline knows only the selector it is for.
std::mutex g_thread_bodies_lock;
std::unordered_set<std::string> g_thread_bodies;
std::atomic<bool> g_any_thread_bodies{false};

void noteThreadBody(const char* sel) {
    if (!sel) return;
    std::lock_guard<std::mutex> held(g_thread_bodies_lock);
    if (g_thread_bodies.insert(sel).second && g_thread_bodies.size() <= 8) {
        NSLog(@"ios32: -%s is the body of a thread of the guest's; it waits for "
              @"the guest rather than being declined", sel);
    }
    g_any_thread_bodies.store(true, std::memory_order_release);
}

bool isThreadBody(const std::string& sel) {
    if (!g_any_thread_bodies.load(std::memory_order_acquire)) return false;
    std::lock_guard<std::mutex> held(g_thread_bodies_lock);
    return g_thread_bodies.count(sel) != 0;
}

// The selectors the guest has asked the main thread to perform later.
//
// -performSelector:withObject:afterDelay: and -performSelectorOnMainThread:
// queue one delivery and there is no second: the run loop sends the selector
// once, and a guest that does not receive it is not late, it is waiting for
// something that has already happened. A guest's launch can ask for the rest
// of its initialisation that way; a worker held the guest for two and a half
// seconds, the perform waited its two on the main thread and was dropped with
// a dozen more behind it, and the guest never finished starting. A loop that
// re-arms itself from inside the method it performs is the same contract said
// every frame: dropped once, it has ended for good.
//
// So such a selector waits as a delivery made once does, where it arrives on
// the main thread -- which is where both sends deliver for a guest whose only
// run loop is the main one, and the only thread whose wait holds up nothing
// but itself: a framework's own thread kept for a minute is one of a pool
// that fills. Recorded by name from the send, as a thread's body is, because
// the trampoline knows only the selector it is for; a timer or a display link
// on the same name waits with it.
//
// And only until one has waited its whole minute and lost. A holder that
// outlasts that is wedged, and a guest that performs every frame would
// otherwise keep the main thread a minute at a time for as long as it is:
// from then the selectors are callbacks like any other, two seconds and then
// refused at once, until the main thread next gets into the guest.
// IOS32_ONCE_PERFORM_WAITS=0 records none of them.
std::mutex g_once_performs_lock;
std::unordered_set<std::string> g_once_performs;
std::atomic<bool> g_any_once_performs{false};
std::atomic<bool> g_once_perform_lost{false};

bool oncePerformWaitsOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_ONCE_PERFORM_WAITS");
        return !(v && v[0] == '0');
    }();
    return on;
}

void noteOncePerform(const char* sel) {
    if (!sel || !oncePerformWaitsOn()) return;
    std::lock_guard<std::mutex> held(g_once_performs_lock);
    // A guest performs a handful of names; the bound is against one that
    // builds them.
    if (g_once_performs.size() >= 4096) return;
    if (g_once_performs.insert(sel).second && g_once_performs.size() <= 8) {
        NSLog(@"ios32: -%s is a perform the guest asked for once; on the main thread it "
              @"waits for the guest rather than being declined", sel);
    }
    g_any_once_performs.store(true, std::memory_order_release);
}

static bool isOncePerform(const std::string& sel) {
    if (!g_any_once_performs.load(std::memory_order_acquire)) return false;
    std::lock_guard<std::mutex> held(g_once_performs_lock);
    return g_once_performs.count(sel) != 0;
}

// Whether a callback of this name, arriving now on this thread, is such a
// perform and waits.
bool oncePerformWaits(const std::string& sel) {
    if (!g_any_once_performs.load(std::memory_order_acquire)) return false;
    return pthread_main_np() && !g_once_perform_lost.load(std::memory_order_relaxed) &&
           isOncePerform(sel);
}

// A callback that waited as one made once and was declined all the same.
void notePatientDecline(const std::string& sel) {
    if (!pthread_main_np() || !isOncePerform(sel)) return;
    if (!g_once_perform_lost.exchange(true, std::memory_order_relaxed)) {
        NSLog(@"ios32: -%s, a perform the guest asked for once, waited a minute for the "
              @"guest and was declined; performs wait as other callbacks do until the main "
              @"thread is in the guest again", sel.c_str());
    }
}

// The main thread has the turn: whatever held it for a minute has let go.
inline void noteMainHasTheTurn() {
    if (__builtin_expect(g_once_perform_lost.load(std::memory_order_relaxed), 0) &&
        pthread_main_np()) {
        g_once_perform_lost.store(false, std::memory_order_relaxed);
    }
}

// What a call is to a thread or an operation of the guest's own class, when a
// thread the framework made for that object is what it arrives on.
//
// A thread's body is recognised above by the selector a send named. A guest
// that subclasses NSThread and overrides -main names nothing: it sends -start,
// and Foundation sends -main on the new thread. So does a guest that
// subclasses NSOperation and hands the instance to a queue, which sends
// -start on a thread of the queue's -- NSOperation's own, which sends the
// guest's -main, or the guest's own where it overrides that for an operation
// it finishes itself. Neither was a thread's body to this side, so each waited
// a callback's two seconds for the turn and was declined, and the thread or
// the operation then ended having done nothing.
//
// One engine starts a thread of its own class from a launch that then spins
// inside a guest mutex until the thread has said it is up. A main context
// inside a guest mutex lends the turn only to a waiter with an identity of
// its own, which a callback gets after the turn and a body before it; the
// -main was declined and the launch spun until the step limit ended it.
//
// And the state a queue reads of an operation, which is a different thing: a
// question, asked from the queue's threads as often as from the guest's, and
// answered by the guest wherever the operation keeps its own flags. Declined,
// -isFinished reads as NO, and that is an answer the queue acts on -- the
// operation is never taken off, and a queue that runs one at a time never
// runs another. So these wait for the guest too, as a delivery made once
// does, but as the callbacks they are: nothing about them is a thread's body.
//
// Asked of the class chain and of the thread, never of the receiver: this is
// before the turn, and a message to a guest's object is guest code.
// IOS32_OWN_THREAD_MAIN=0 puts back what there was, for the arm of
// `m32run --ownmain` that has to see it lose.
enum class OwnThreadCall { kNone, kBody, kState };

bool ownThreadMainOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_OWN_THREAD_MAIN");
        return !(v && v[0] == '0');
    }();
    return on;
}

OwnThreadCall ownThreadCall(const std::string& sel, id self_obj) {
    if (!self_obj || sel.size() < 4 || sel.size() > 14) return OwnThreadCall::kNone;
    const bool main = sel == "main";
    const bool start = !main && sel == "start";
    const bool state = !main && !start && sel[0] == 'i' && sel[1] == 's' &&
                       (sel == "isFinished" || sel == "isExecuting" || sel == "isReady" ||
                        sel == "isCancelled" || sel == "isConcurrent" ||
                        sel == "isAsynchronous");
    if (!main && !start && !state) return OwnThreadCall::kNone;
    if (!ownThreadMainOn() || object_isClass(self_obj)) return OwnThreadCall::kNone;
    const void* cls = (const void*)object_getClass(self_obj);
    static Class thread_class = [NSThread class];
    static Class operation_class = [NSOperation class];
    OwnThreadCall kind = OwnThreadCall::kNone;
    if (classDescendsFrom(cls, operation_class)) {
        kind = state ? OwnThreadCall::kState : OwnThreadCall::kBody;
    } else if (main && classDescendsFrom(cls, thread_class) &&
               self_obj == (id)[NSThread currentThread]) {
        // The thread this object *is*, and so the one -start made for it. A
        // -main sent to it from anywhere else is a send like any other.
        kind = OwnThreadCall::kBody;
    }
    if (kind == OwnThreadCall::kBody) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSLog(@"ios32: -[%s %s] is the body of a thread the framework made for it; "
                  @"it waits for the guest rather than being declined",
                  object_getClassName(self_obj), sel.c_str());
        }
    }
    return kind;
}

// The questions Foundation asks an object's class, or the object, with its
// observing lock held, or the lock of its table of accessors. Measured on iOS
// 27.3 and macOS 26 with a second thread: while any of these is answered,
// another thread's observation waits. While the affecting keys or a method to
// resolve are asked for, its -[NSOperation init] waits too, whose first
// observation is Foundation's own; and while a method to resolve or the
// instance variables are, so does a -valueForKey:. In an accessor, and in the
// observer's -observeValueForKeyPath:ofObject:change:context:, nothing waits.
//
// The answer is a few instructions of the guest's, and the turn is not offered
// in the middle of it: see ObjCBridge::KeepsTheTurn.
bool askedUnderALock(const std::string& sel) {
    static const char* const kAsked[] = {
        "automaticallyNotifiesObserversForKey:",
        "accessInstanceVariablesDirectly",
        "observationInfo",
        "setObservationInfo:",
        "resolveInstanceMethod:",
        "resolveClassMethod:",
    };
    for (const char* asked : kAsked) {
        if (sel == asked) return true;
    }
    // And the forms that have the key in their names, the second with the one
    // that takes it.
    return sel.rfind("automaticallyNotifiesObserversOf", 0) == 0 ||
           sel.rfind("keyPathsForValuesAffecting", 0) == 0;
}

// Whether losing this callback leaves the guest unable to carry on.
//
// The two-second bound is right for nearly everything: a frame, a touch, a
// timer -- the framework will send another, and a guest that misses one is a
// guest that missed one. It is wrong for a delivery the framework makes
// exactly once. NSURLConnection hands over its response, its bytes and its
// completion and never offers them again; a guest that misses them is not
// late, it is waiting for something that has already happened.
//
// A loading screen that parks a worker on a semaphore and waits for the
// download is that guest: the response arrived while repaintDisplayLink had
// held the guest for 2.3 seconds, all three callbacks were declined in the same
// millisecond, and the load never finished. The offer that is supposed to
// prevent this did not reach that callback -- see the counters in the heartbeat
// -- and even when it does, "usually" is not a property this class of callback
// can be built on.
//
// So these wait instead. Sixty seconds is not a deadline anyone is meant to
// reach: it is long enough that no display-link callback outlives it and
// short enough that a genuinely wedged holder still gives the thread back
// rather than keeping it for the life of the process. The list is names, and
// deliberately short -- a selector is on it only when the framework's
// contract is that it is said once.
bool declineIsFatal(const std::string& sel) {
    static const char* const kOnce[] = {
        "connection:didReceiveResponse:",
        "connection:didReceiveData:",
        "connectionDidFinishLoading:",
        "connection:didFailWithError:",
        "connection:willCacheResponse:",
        "connection:didSendBodyData:totalBytesWritten:totalBytesExpectedToWrite:",
        "URLSession:dataTask:didReceiveData:",
        "URLSession:dataTask:didReceiveResponse:completionHandler:",
        "URLSession:task:didCompleteWithError:",
        "URLSession:downloadTask:didFinishDownloadingToURL:",
        // And the application's own lifecycle, for the same reason the network
        // ones are here: each arrives once and there is no second delivery. A
        // guest that starts its engine when it becomes active and does not
        // receive that message never starts at all.
        //
        // A Unity controller draws a splash from
        // -application:didFinishLaunchingWithOptions: and starts the engine
        // afterwards. Where an analytics SDK spins a thread of its own that
        // holds the guest for longer than the two seconds an ordinary callback
        // waits, -applicationDidBecomeActive: is declined and dropped, the
        // splash stays on the screen and no GL call is ever made.
        "application:didFinishLaunchingWithOptions:",
        "applicationDidFinishLaunching:",
        "applicationDidBecomeActive:",
        "applicationWillResignActive:",
        "applicationDidEnterBackground:",
        "applicationWillEnterForeground:",
        "applicationWillTerminate:",
        // And the one an engine starts itself from, for exactly the reason
        // above: -startUnity: is sent once, from a perform the splash screen
        // queued, and an engine that does not receive it never runs a frame.
        // It is Unity's own name and nobody else's, which is the same test the
        // stand-in table applies to a symbol before it will answer for one.
        "startUnity:",
    };
    for (const char* one : kOnce)
        if (sel == one) return true;
    // And what the guest itself asked for once: a perform it queued for the
    // main thread, and a thread's body.
    if (oncePerformWaits(sel)) return true;
    return isThreadBody(sel);
}

// The native -> guest call itself. Everything it can raise is caught by
// trampolineEntry, which is the only reason it is a function of its own.
// The controllers this thread has already been asked the parent of, in the
// walk it is in the middle of now. See the note where it is read, in
// trampolineCall.
//
// Not a depth: the recursion this catches is UIKit's own, on its own stack.
// Each -parentViewController answers and returns, and UIKit climbs from the
// answer -- so nothing is ever nested and a counter around the call sees one
// every time. What repeats is the receiver.
static thread_local id g_parent_seen[32];
static thread_local unsigned g_parent_seen_n = 0;

// What a guest's -countByEnumeratingWithState:objects:count: last left in its
// state's itemsPtr and mutationsPtr, by the caller's state struct: the caller
// is handed host pointers in their place, and a continuing call has to see
// the guest's own again. Per thread, because an enumeration is; a handful,
// because an enumeration is short and nested ones are few.
//
// `lent` is the buffer that call was given. A guest that pointed itemsPtr at
// its buffer when the enumeration began, and only fills it after that, means
// the buffer of the call it is in.
struct FastEnumerationSaved {
    const void* state;
    uint32_t items, mutations, lent;
};
std::vector<FastEnumerationSaved>& fastEnumerationSaved() {
    static thread_local std::vector<FastEnumerationSaved> saved;
    return saved;
}

// Blocks of the guest's heap lent to it for one call, in place of memory of
// the caller's that it cannot reach. Zeroed, and freed as the call is left,
// whichever way that is: a method a framework asks of every string it lays
// out, or every dictionary it copies, is called for as long as the app is up.
struct GuestLoan {
    explicit GuestLoan(ObjCBridge* bridge) : b(bridge) {}
    GuestLoan(const GuestLoan&) = delete;
    GuestLoan& operator=(const GuestLoan&) = delete;
    ~GuestLoan() {
        for (const uint32_t at : blocks) b->libc().heap().free(at);
    }
    uint32_t take(uint32_t bytes) {
        const uint32_t at = b->libc().heap().alloc(bytes);
        if (!at) return 0;
        memset(b->memory().host(at), 0, bytes);
        blocks.push_back(at);
        return at;
    }
    ObjCBridge* const b;
    std::vector<uint32_t> blocks;
};

// The methods that hand a string or a data a buffer to fill, or an
// NSUInteger to write, both the caller's.
//
// A framework asks them of any NSString and any NSData, and a guest's own
// subclass answers for itself: a protocol library keeps the bytes it parsed
// and is an NSString over them. The encoding says `void*` or `char*` and not
// how long, so the guest was handed null, or for a char* a copy of the
// caller's uninitialised bytes up to the first zero, and wrote the text to
// one or over the other. The selector says how long.
struct CallersBuffer {
    const char* selector;
    uint8_t args;        // the arguments it has, self and _cmd among them
    int8_t length_word;  // the guest word that holds the buffer's length;
                         // kReceivers, the receiver's own; kNone, no buffer
    uint8_t unit;        // bytes to one of that length
    uint8_t extra;       // bytes past it: a terminator the length leaves out
    uint8_t counts[3];   // the arguments that point at an NSUInteger
};
constexpr int8_t kReceivers = 0, kNone = -1;
static const CallersBuffer kCallersBuffers[] = {
    {"getCharacters:range:", 4, 4, 2, 0, {}},
    {"getCharacters:", 3, kReceivers, 2, 0, {}},
    {"getBytes:maxLength:usedLength:encoding:options:range:remainingRange:", 9, 3, 1, 0, {4}},
    {"getCString:maxLength:encoding:", 5, 3, 1, 0, {}},
    {"getCString:maxLength:", 4, 3, 1, 1, {}},
    {"getBytes:length:", 4, 3, 1, 0, {}},
    {"getBytes:range:", 4, 4, 1, 0, {}},
    {"getBytes:", 3, kReceivers, 1, 0, {}},
    {"getLineStart:end:contentsEnd:forRange:", 6, kNone, 0, 0, {2, 3, 4}},
    {"getParagraphStart:end:contentsEnd:forRange:", 6, kNone, 0, 0, {2, 3, 4}},
};

static const CallersBuffer* callersBuffer(const std::string& selector, size_t args) {
    if (selector.compare(0, 3, "get") != 0) return nullptr;
    for (const CallersBuffer& c : kCallersBuffers) {
        if (c.args == args && selector == c.selector) return &c;
    }
    return nullptr;
}

// One such call: the guest's words pointed at blocks of its own before it,
// and what it wrote there put where the caller asked for it after.
struct LentToFill {
    LentToFill(ObjCBridge* b, const CallersBuffer* call, void** avalues,
               std::vector<uint32_t>& words)
        : loan(b), call_(call) {
        if (!call) return;
        for (int i = 0; i < 3; ++i) {
            const uint8_t arg = call->counts[i];
            auto* const to = arg ? *static_cast<unsigned long**>(avalues[arg]) : nullptr;
            if (!to) continue;
            const uint32_t cell = loan.take(4);
            if (!cell) continue;
            b->memory().write<uint32_t>(cell, static_cast<uint32_t>(*to));
            count_to_[i] = to;
            count_cell_[i] = cell;
            words[arg] = cell;
        }
        void* const to = call->length_word == kNone ? nullptr : *static_cast<void**>(avalues[2]);
        // A buffer of the guest's own, which went out through a framework
        // and has come back, is where it always was.
        if (!to || b->memory().holds(to)) return;
        size_t length = 0;
        if (call->length_word != kReceivers) {
            length = words[call->length_word];
        } else {
            const id receiver = *static_cast<id*>(avalues[0]);
            if ([receiver respondsToSelector:@selector(length)])
                length = [(NSString*)receiver length];
        }
        if (length >= (1u << 26)) return;
        const auto bytes = static_cast<uint32_t>(length * call->unit + call->extra);
        const uint32_t block = loan.take(bytes ? bytes : 1);
        if (!block) return;
        // The caller's bytes first, so that those the guest leaves alone
        // are what they were when all of them go back.
        memcpy(b->memory().host(block), to, bytes);
        to_ = to;
        block_ = block;
        bytes_ = bytes;
        words[2] = block;
    }
    void giveBack() const {
        GuestMemory& memory = loan.b->memory();
        for (int i = 0; i < 3; ++i)
            if (count_cell_[i]) *count_to_[i] = memory.read<uint32_t>(count_cell_[i]);
        if (!block_) return;
        memcpy(to_, memory.host(block_), bytes_);
        static const bool watch = getenv("IOS32_STRWATCH") != nullptr;
        if (__builtin_expect(watch, 0)) {
            std::string got;
            for (uint32_t i = 0; i + call_->unit <= bytes_ && got.size() < 40; i += call_->unit) {
                const uint8_t c = memory.read<uint8_t>(block_ + i);
                got.push_back(c >= 0x20 && c < 0x80 ? static_cast<char>(c) : '?');
            }
            NSLog(@"ios32: %s %u -> \"%s\"", call_->selector, bytes_, got.c_str());
        }
    }
    GuestLoan loan;

private:
    const CallersBuffer* const call_;
    void* to_ = nullptr;
    uint32_t block_ = 0, bytes_ = 0;
    unsigned long* count_to_[3] = {};
    uint32_t count_cell_[3] = {};
};

// What NSObject's protocol asks of any object about its type and identity:
// the questions a framework asks of an object it holds, whoever made its
// class. See the finished-session answer in trampolineCall.
static bool isIntrospectionSelector(const char* s) {
    static const std::unordered_set<std::string_view> kNames = {
        "class", "superclass", "self", "hash", "isEqual:",
        "isKindOfClass:", "isMemberOfClass:", "conformsToProtocol:",
        "respondsToSelector:", "instancesRespondToSelector:", "isSubclassOfClass:",
        "methodSignatureForSelector:", "instanceMethodSignatureForSelector:",
        "description", "debugDescription",
    };
    return s && kNames.count(s);
}

// Whether a method's encoding returns a Class: '#' after any of the type
// qualifiers (const, in, inout, out, bycopy, byref, oneway, atomic).
static bool encodingReturnsAClass(const char* enc) {
    if (!enc) return false;
    while (*enc && strchr("rnNoORVA", *enc)) ++enc;
    return *enc == '#';
}

// The framework's own implementation of a method a guest category took over,
// called in the guest's stead when the guest cannot answer -- and called once
// per object and method on a thread. That implementation can send the same
// selector to the same object, and while the guest still cannot answer, that
// comes back through the trampoline and is refused again. Under a guest
// category on UINavigationBar that takes over -addSubview:, the bar's own
// -addSubview: arrived at it again, and the host stack ran out one declined
// line at a time. The inner call is answered the way any refusal is, and the
// outer one still runs the framework's method whole.
bool callDisplacedOnce(ObjCBridge* b, const Trampoline* t, id self_obj, ffi_cif* cif,
                       void* ret, void** avalues, void* known_was = nullptr) {
    if (t->imp_block || t->block || t->function) return false;
    // Never a framework's -dealloc for an object whose memory is the guest's.
    // What it displaced ends in NSObject's, which hands the block to the
    // host's free: a guest object released while the guest could not answer had
    // its -dealloc come here, and malloc aborted the launcher on "pointer being
    // freed was not allocated". Left for the caller to ask again once the guest
    // can, which is where its own teardown runs.
    if (self_obj && t->selector == "dealloc") {
        const uint8_t* p = reinterpret_cast<const uint8_t*>(self_obj);
        const uint8_t* base = b->memory().base();
        if (base && p >= base && p < base + GuestMemory::kAddressSpace) return false;
    }
    struct Displaced { const void* self; const Trampoline* t; };
    static thread_local Displaced in_displaced[8];
    static thread_local unsigned displaced_n = 0;
    for (unsigned i = 0; i < displaced_n; ++i) {
        if (in_displaced[i].self == (const void*)self_obj && in_displaced[i].t == t)
            return false;
    }
    if (displaced_n == 8) return false;
    void* was = known_was ? known_was
                          : b->displacedImplementation((const void*)self_obj, t->selector.c_str());
    if (!was) return false;
    // Nor NSObject's own answer where that answer is a raise. Its
    // -observeValueForKeyPath:ofObject:change:context: exists to say "received
    // but not handled", and its undefined-key pair to say there is no such
    // key: as a stand-in for a guest that could not answer, each turns a
    // missed callback into an exception thrown through the framework that
    // made it. One KVO notification routed here while a guest's main thread was
    // deep in a class walk was enough: the raise ended the session and then the
    // launcher. Answered as a refusal instead -- nothing, which for these is
    // what a handled call returns.
    {
        static const IMP raising[] = {
            class_getMethodImplementation([NSObject class],
                                          @selector(observeValueForKeyPath:ofObject:change:context:)),
            class_getMethodImplementation([NSObject class], @selector(valueForUndefinedKey:)),
            class_getMethodImplementation([NSObject class],
                                          @selector(setValue:forUndefinedKey:)),
        };
        for (IMP r : raising) {
            if (r && (void*)r == was) {
                static std::atomic<int> said{0};
                if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                    NSLog(@"ios32: -%s was not answered by the guest; NSObject's own "
                          @"would raise, so nothing is answered",
                          t->selector.c_str());
                }
                return false;
            }
        }
    }
    in_displaced[displaced_n++] = {(const void*)self_obj, t};
    ffi_call(cif, FFI_FN(was), ret, avalues);
    --displaced_n;
    return true;
}

// A call that waited for the turn, looked up again. The runtime found this
// trampoline when the call was made, and the wait can be long enough for the
// guest to move the method meanwhile: on a device the lookup and the run are
// one moment, here the run is whenever the holder lets go. A guest that
// exchanges -objectAtIndex: with a method of its own twice over in its +load
// methods -- two copies of one category, so the pair cancels out -- had a
// framework thread's -objectAtIndex: arrive between the two. It waited out the
// second exchange and then ran the guest's method, whose send of its own name,
// meaning the original, now named itself until the stack ran out. A trampoline
// the receiver's classes no longer reach for the selector the caller sent is
// answered by what they do reach, as the same call made a moment later would
// have been. A send to super still reaches it from above the receiver's class,
// and so does an alias, so neither is touched; see movedWhileWaiting.
//
// Only at the first take of the turn, which is the only one that can have
// waited, and only for a method: a block or a function has no selector.
bool callMovedWhileWaiting(ObjCBridge* b, const Trampoline* t, id self_obj, ffi_cif* cif,
                           void* ret, void** avalues) {
    if (!self_obj || t->imp_block || t->block || t->function || cif->nargs < 2) return false;
    if (!b->ownsGuestTurn() || !ObjCBridge::turnWasWaitedFor()) return false;
    const SEL sent = *static_cast<SEL*>(avalues[1]);
    void* now = movedWhileWaiting((const void*)self_obj, (const void*)sent, t->code);
    if (!now) return false;
    b->noteMovedWhileWaiting(t->selector.c_str(), sel_getName(sent));
    ffi_call(cif, FFI_FN(now), ret, avalues);
    return true;
}

// How many sends of the guest's that put one view into another are running
// on this thread: -addSubview: and the -insertSubview: family. See the
// data-source answer at the top of trampolineCall, which is what reads it. And
// the view the innermost of them puts its subview into; see
// appearanceIsLeftUntold.
thread_local int t_guest_adding_views = 0;
thread_local void* t_guest_adding_into = nullptr;
// And the view it puts there.
thread_local void* t_guest_added_view = nullptr;

struct GuestAddsViews {
    bool on = false;
    void *outer = nullptr, *outer_view = nullptr;
    GuestAddsViews(void* receiver, const char* sel, void* view) {
        if (!sel || (strncmp(sel, "addSubview:", 11) != 0 &&
                     strncmp(sel, "insertSubview:", 14) != 0))
            return;
        ++t_guest_adding_views;
        outer = t_guest_adding_into;
        outer_view = t_guest_added_view;
        t_guest_adding_into = receiver;
        t_guest_added_view = view;
        on = true;
#if TARGET_OS_IPHONE
        if (view) Ios32PutsAViewIn((UIView*)view);
        if (view) aViewLeavesItsWindow(view, receiver);
        if (view) Ios32PutsAPartBack((UIView*)view);
        if (view && receiver && !object_isClass((id)receiver) && [(id)receiver isKindOfClass:UIView.class])
            Ios32PutsIntoAControl((UIView*)receiver, (UIView*)view);
#endif
    }
    ~GuestAddsViews() {
        if (!on) return;
        --t_guest_adding_views;
        t_guest_adding_into = outer;
        t_guest_added_view = outer_view;
    }
};

// The guest's own -removeFromSuperview, where the view is to go with the
// guest's last -release: what the framework autoreleased on the way is let go
// as the send returns. See aViewTakenDownGoesAtItsRelease.
//
// A view nothing holds by then was its superview's alone. The systems of the
// time freed it inside the send; it is kept until the pool is drained, as iOS 9
// keeps it, so that a guest that still names it finds it.
struct GuestTakesViewDown {
    id view = nil;
    NSAutoreleasePool* pool = nil;
    GuestTakesViewDown(id receiver, const char* sel) {
        if (!sel || strcmp(sel, "removeFromSuperview") != 0 || object_isClass(receiver) ||
            !aViewTakenDownGoesAtItsRelease(guestLinkedSdkTold()))
            return;
        view = [receiver retain];
        pool = [[NSAutoreleasePool alloc] init];
    }
    ~GuestTakesViewDown() {
        if (!view) return;
        [pool drain];
        if ([view retainCount] > 1) [view release];
        else [view autorelease];
    }
};

#if TARGET_OS_IPHONE
// The guest's sends that move the view of a window's root controller.
//
// -setRootViewController: with a controller whose view is in the window already,
// which is how an app wrote it that ran on iOS 3 as well as on 4: the view first,
// for the one, and the controller for the other. To an app linked before iOS 6
// iOS 9 says nothing for it; to a later one that the view goes and that it will
// appear, both inside the send, and that it did a moment later, once
// (fw.added.root). Today's says more. See ObjCBridge::controllersAreMoved.
//
// And -removeFromSuperview of a root's view. The view was the window's own then,
// and its controller was told that it goes. Today's UIKit keeps it in a holder
// inside the window, and says nothing of one that is taken out of that.
//
// And -addSubview: and its like that bring it back, by itself or in another view. The
// controller was told that it appears, all of it inside the send (fw.putback.*), and
// today's UIKit says nothing of that either. A navigation controller that has not appeared
// tells its delegate of no page any more: an app that took its view out for a page of help,
// and that hides the bar as the delegate, was left with the bar over its first page.
//
// Which way the launcher turns a window may go by a view that goes: the page of a
// score library, turned for the other landscape than the game under it, had the
// window stay turned for itself, and the game upside down.
struct GuestMovesARoot {
    ObjCBridge& b;
    UIViewController* moved = nil;
    UIViewController* leaving = nil;
    UIViewController* coming = nil;
    UIWindow* left = nil;
    bool kept_back = false, outer = false;
    GuestMovesARoot(ObjCBridge& bridge, id receiver, const char* sel, id given) : b(bridge) {
        const bool puts_in = sel && (strcmp(sel, "addSubview:") == 0 || strncmp(sel, "insertSubview:", 14) == 0);
        if (!sel || (!puts_in && strcmp(sel, "setRootViewController:") != 0 && strcmp(sel, "removeFromSuperview") != 0) ||
            object_isClass(receiver) || !NSThread.isMainThread)
            return;
        if (puts_in) {
            if (![receiver isKindOfClass:UIView.class]) return;
            UIWindow* const w = [receiver isKindOfClass:UIWindow.class] ? receiver : ((UIView*)receiver).window;
            UIViewController* const c = w.rootViewController;
            if (!c || w.hidden || !c.isViewLoaded || c.view.window || c.presentedViewController) return;
            coming = [c retain];
            b.forgetWhoCame();
            return;
        }
        if (sel[0] == 's') {
            if (![receiver isKindOfClass:UIWindow.class] || ![given isKindOfClass:UIViewController.class]) return;
            UIWindow* const w = receiver;
            UIViewController* const c = given;
            if (w.hidden || !c.isViewLoaded || c.view.superview != w || w.rootViewController == c) return;
            const double sdk = guestLinkedSdkTold();
            kept_back = sdk < 6.0;
            moved = [c retain];
            if (!kept_back) return;
            b.controllersAreMoved((void*)c.view);
            outer = b.quietDisappearance();
            b.setQuietDisappearance(true);
        } else {
            if (![receiver isKindOfClass:UIView.class]) return;
            UIView* const v = receiver;
            b.aViewIsTakenOut((void*)v);
            aViewLeavesItsWindow((void*)v, nullptr);
            Ios32TakesTheTransitionOut(v);
            UIWindow* const w = v.window;
            const auto& ours = b.guestWindows();
            if (w && (v.superview == w || !CGAffineTransformIsIdentity(v.transform)) &&
                std::find(ours.begin(), ours.end(), (void*)w) != ours.end())
                Ios32AGuestTurnsAView(w);
            UIViewController* const c = w.rootViewController;
            const bool roots = c && c.isViewLoaded && c.view == v;
            if (g_view_taken_out_hook && w && (v.superview == w || roots)) left = [w retain];
            if (!roots || w.hidden || v.superview == w || c.presentedViewController) return;
            leaving = [c retain];
            b.forgetWhoWent();
        }
    }
    ~GuestMovesARoot() {
        if (kept_back) b.setQuietDisappearance(outer);
        else if (moved) b.controllersAreMoved((void*)moved.view);
        if (leaving && !leaving.view.window && !b.heardItGo((const void*)leaving)) {
            [leaving beginAppearanceTransition:NO animated:NO];
            [leaving endAppearanceTransition];
        }
        if (coming && coming.view.window && !b.heardItCome((const void*)coming)) {
            [coming beginAppearanceTransition:YES animated:NO];
            [coming endAppearanceTransition];
        }
        if (left) g_view_taken_out_hook((void*)left);
        [coming release];
        [moved release];
        [leaving release];
        [left release];
    }
};
#endif

// The guest's super sends running on this thread: the receiver, the selector
// and the implementation the send resolved. See the echo guard in
// trampolineCall that reads them.
struct SuperSend {
    void* receiver;
    const char* sel;
    IMP imp;
};
thread_local std::vector<SuperSend> t_super_sends;

// Whether a send of the trampoline's selector to the object, made afresh,
// would find this trampoline: the receiver's class answers with it. A key-value
// observing subclass is looked through, since a fresh send passes through its
// setter to the class it observes. See the echo guard in trampolineCall.
bool sentAfresh(id self_obj, const Trampoline* t) {
    Class cls = object_getClass(self_obj);
    while (cls && strncmp(class_getName(cls), "NSKVONotifying_", 15) == 0)
        cls = class_getSuperclass(cls);
    if (!cls || !t->code) return false;
    return class_getMethodImplementation(cls, sel_registerName(t->selector.c_str())) ==
           reinterpret_cast<IMP>(t->code);
}

struct GuestSendsSuper {
    bool on = false;
    GuestSendsSuper(bool super, void* receiver, const char* sel, IMP imp) {
        if (!super || !receiver || !sel || !imp) return;
        t_super_sends.push_back({receiver, sel, imp});
        on = true;
    }
    ~GuestSendsSuper() {
        if (on) t_super_sends.pop_back();
    }
};

#if TARGET_OS_IPHONE
// The guest's sends that set a property of a label, running on this thread.
//
// A label of the era drew itself and laid nothing out: a property that changed
// sent the label -setNeedsDisplay, once, and one set to what it was sent
// nothing. Today's sends -setNeedsLayout instead, and never the other. Both
// are methods an app of the era overrides. One whose -setNeedsLayout sets the
// label's font to fit its text was called back by each font it set, until
// every call slice was taken; one whose -setNeedsDisplay drops a picture it
// keeps of the text would go on showing the old one. So the guest's
// -setNeedsLayout is not what the setter's reaches (labelSetterSends, asked
// by trampolineCall), and its -setNeedsDisplay is sent once the setter is
// back, where the property changed.
//
// Which setters, and that the same value sends nothing, as an iPhone 5 of
// iOS 9 answered (tools/devprobe, fw.callsback.UILabel.*). IOS32_LABEL_SETS=0
// leaves both to today's UIKit.
struct LabelProperty {
    const char* setter;
    const char* getter;
    // '@' an object, 'q' an NSInteger, 'd' a CGFloat, 'B' a BOOL, 's' a CGSize,
    // 'r' the size of the bounds, and 0 for one that redraws nothing.
    char kind;
};
constexpr LabelProperty kLabelProperties[] = {
    {"setText:", "text", '@'},
    {"setAttributedText:", "attributedText", '@'},
    {"setFont:", "font", '@'},
    {"setTextColor:", "textColor", '@'},
    {"setHighlightedTextColor:", "highlightedTextColor", '@'},
    {"setShadowColor:", "shadowColor", '@'},
    {"setTextAlignment:", "textAlignment", 'q'},
    {"setLineBreakMode:", "lineBreakMode", 'q'},
    {"setNumberOfLines:", "numberOfLines", 'q'},
    {"setBaselineAdjustment:", "baselineAdjustment", 'q'},
    {"setMinimumFontSize:", "minimumFontSize", 'd'},
    {"setShadowOffset:", "shadowOffset", 's'},
    {"setHighlighted:", "isHighlighted", 'B'},
    {"setEnabled:", "isEnabled", 'B'},
    {"setUserInteractionEnabled:", "isUserInteractionEnabled", 'B'},
    {"setFrame:", nullptr, 'r'},
    {"setBounds:", nullptr, 'r'},
    {"sizeToFit", nullptr, 'r'},
    {"setAdjustsFontSizeToFitWidth:", nullptr, 0},
    {"setMinimumScaleFactor:", nullptr, 0},
    {"setPreferredMaxLayoutWidth:", nullptr, 0},
};

struct GuestSetsALabel;
thread_local std::vector<GuestSetsALabel*> t_labels_set;

struct GuestSetsALabel {
    UILabel* label = nil;
    const LabelProperty* property = nullptr;
    id object = nil;
    double numbers[2] = {0, 0};
    bool displayed = false;

    // UILabel's own getter, so that one the guest overrides is not run for a
    // question of this side's.
    void read(id* o, double* n) const {
        const Class ui = [UILabel class];
        const SEL sel = property->getter ? sel_registerName(property->getter) : nullptr;
        const IMP imp = sel ? class_getMethodImplementation(ui, sel) : nullptr;
        switch (property->kind) {
            case '@': *o = ((id (*)(id, SEL))imp)(label, sel); break;
            case 'q': n[0] = (double)((NSInteger (*)(id, SEL))imp)(label, sel); break;
            case 'd': n[0] = ((CGFloat (*)(id, SEL))imp)(label, sel); break;
            case 'B': n[0] = ((BOOL (*)(id, SEL))imp)(label, sel); break;
            case 's':
            case 'r': {
                const CGSize s = property->kind == 's' ? ((CGSize (*)(id, SEL))imp)(label, sel)
                                                       : label.layer.bounds.size;
                n[0] = s.width;
                n[1] = s.height;
                break;
            }
            default: break;
        }
    }

    static bool overrides(id o, const char* name) {
        const SEL sel = sel_registerName(name);
        return class_getMethodImplementation(object_getClass(o), sel) !=
               class_getMethodImplementation([UILabel class], sel);
    }

    GuestSetsALabel(id receiver, const char* sel) {
        // An override put on at run time goes on to UILabel's own by the alias
        // that was given; see selectorAnAliasStandsFor.
        if (const char* original = selectorAnAliasStandsFor(sel)) sel = original;
        if (!sel || sel[0] != 's' || !receiver || object_isClass(receiver)) return;
        static const Class ui = [UILabel class];
        bool is = false;
        for (Class k = object_getClass(receiver); k && !is; k = class_getSuperclass(k)) is = k == ui;
        if (!is) return;
        for (const LabelProperty& p : kLabelProperties) {
            if (strcmp(sel, p.setter) == 0) {
                property = &p;
                break;
            }
        }
        static const bool off = [] {
            const char* v = getenv("IOS32_LABEL_SETS");
            return v && strcmp(v, "0") == 0;
        }();
        if (!property || off || ![NSThread isMainThread] ||
            (!overrides(receiver, "setNeedsLayout") && !overrides(receiver, "setNeedsDisplay")))
            return;
        // A setter of a label inside another of the same one is the outer
        // one's work: -sizeToFit sets the frame.
        for (const GuestSetsALabel* s : t_labels_set)
            if (s->label == receiver) return;
        label = [(UILabel*)receiver retain];
        read(&object, numbers);
        [object retain];
        t_labels_set.push_back(this);
    }

    void leave() {
        t_labels_set.erase(std::remove(t_labels_set.begin(), t_labels_set.end(), this), t_labels_set.end());
    }

    // Once the setter is back, and has not raised.
    void set() {
        if (!label) return;
        leave();
        id now = nil;
        double n[2] = {0, 0};
        read(&now, n);
        const bool changed = now != object ? ![now isEqual:object]
                                           : n[0] != numbers[0] || n[1] != numbers[1];
        if (changed && !displayed && overrides(label, "setNeedsDisplay")) [label setNeedsDisplay];
    }

    ~GuestSetsALabel() {
        if (!label) return;
        leave();
        [object release];
        [label release];
    }
    GuestSetsALabel(const GuestSetsALabel&) = delete;
    GuestSetsALabel& operator=(const GuestSetsALabel&) = delete;
};

// Whether `sel`, which UIKit has sent an object the guest implements it for, is
// a label's setter's -setNeedsLayout: UIKit's own is run and the guest's is
// not. And a -setNeedsDisplay seen on the way is the one that was owed.
bool labelSetterSends(id self_obj, SEL sel) {
    static const SEL layout = @selector(setNeedsLayout), display = @selector(setNeedsDisplay);
    if (sel != layout && sel != display) return false;
    for (GuestSetsALabel* s : t_labels_set) {
        if (s->label != self_obj) continue;
        if (sel == display) {
            s->displayed = true;
            return false;
        }
        ((void (*)(id, SEL))class_getMethodImplementation([UILabel class], layout))(self_obj, layout);
        return true;
    }
    return false;
}
#endif

// And of its -valueForKey: and -valueForKeyPath:, for the echo guard in
// trampolineCall that reads it.
thread_local int t_guest_asking_kvc = 0;

struct GuestAsksKVC {
    bool on = false;
    explicit GuestAsksKVC(const char* sel) {
        if (!sel || (strcmp(sel, "valueForKey:") != 0 && strcmp(sel, "valueForKeyPath:") != 0))
            return;
        ++t_guest_asking_kvc;
        on = true;
    }
    ~GuestAsksKVC() {
        if (on) --t_guest_asking_kvc;
    }
};

// A view controller's container, answered by the guest with an object that is
// not one: the frameworks are answered by the framework class's own getter.
//
// -navigationController, -tabBarController, -splitViewController and
// -parentViewController are UIKit's own questions as much as an app's. A
// controller of the era could override one to answer an object of its own
// that only imitates the container -- a class with -topViewController,
// -viewControllers and -pushViewController:animated: whose superclass is
// UIViewController -- and the UIKit it ran on sent that object nothing but
// the public messages it imitates. iOS 27's takes the answer for the class
// the getter is declared to return and sends it private messages of that
// class: laying out safe areas, -[UIViewController
// _navControllerIsLayingOutTopViewController] sends
// -_isLayingOutTopViewController to whatever -navigationController answered,
// the imitation does not recognize it, and the raise comes out of UIKit's
// layout with no frame of this bridge's above it.
//
// So an answer that is not of the declared class is not handed to the
// frameworks: they get what the first class under the guest's answers --
// UIKit's own getter, which is nil for a controller no real container holds.
// The guest's own sends never come through a trampoline (they branch to its
// function) and keep its answer. So does a send of the guest's that does go
// the long way, which is on this thread's list below, and anything asked
// while a -valueForKey: of the guest's is running.
//
// The classes are looked up by name, so a host without UIKit has none and
// guards nothing. IOS32_CONTAINER_KIND=0 hands every answer on as it is.
struct ContainerGetter {
    const char* name;
    const char* kind;
    SEL sel;
    Class cls;
};
static ContainerGetter g_container_getters[] = {
    {"navigationController", "UINavigationController", sel_registerName("navigationController"), Nil},
    {"tabBarController", "UITabBarController", sel_registerName("tabBarController"), Nil},
    {"splitViewController", "UISplitViewController", sel_registerName("splitViewController"), Nil},
    {"parentViewController", "UIViewController", sel_registerName("parentViewController"), Nil},
};
constexpr uint8_t kContainerGetters = sizeof(g_container_getters) / sizeof(g_container_getters[0]);

// One more than the getter's place in the table, and zero for every other
// selector: four pointers compared, on the way out of a guest's send.
static inline uint8_t containerGetterOf(SEL sel) {
    for (uint8_t i = 0; i < kContainerGetters; ++i)
        if (g_container_getters[i].sel == sel) return i + 1;
    return 0;
}

// The same by name, for a trampoline, which keeps the answer; see
// Trampoline::container.
static uint8_t containerGetterNamed(const std::string& name) {
    for (uint8_t i = 0; i < kContainerGetters; ++i)
        if (name == g_container_getters[i].name) return i + 1;
    return 0;
}

static bool containerKindGuarded() {
    static const bool on = [] {
        const char* v = getenv("IOS32_CONTAINER_KIND");
        if (v && v[0] == '0') return false;
        for (ContainerGetter& g : g_container_getters) g.cls = objc_getClass(g.kind);
        return true;
    }();
    return on;
}

// The guest's own sends of those getters that reached a framework's send on
// this thread: the receiver and which getter. A trampoline entered for the
// same receiver and getter meanwhile is that send arriving, and its answer
// is the guest's to have.
thread_local std::vector<std::pair<void*, uint8_t>> t_guest_asking_container;

struct GuestAsksContainer {
    bool on = false;
    GuestAsksContainer(void* receiver, SEL sel) {
        const uint8_t which = containerGetterOf(sel);
        if (!which || !receiver) return;
        t_guest_asking_container.emplace_back(receiver, which);
        on = true;
    }
    ~GuestAsksContainer() {
        if (on) t_guest_asking_container.pop_back();
    }
};

#if TARGET_OS_IPHONE
static id parentForTheFrameworks(UIViewController* vc, id said, bool own);  // said_parents.mm
#endif

static bool guestAsksContainer(id self_obj, uint8_t which) {
    for (const auto& [receiver, getter] : t_guest_asking_container)
        if (receiver == (void*)self_obj && getter == which) return true;
    return false;
}

struct ContainerKindGuard {
    ObjCBridge* b = nullptr;
    void* ret = nullptr;
    id self_obj = nil;
    uint8_t which = 0;
    ContainerKindGuard() = default;
    // One guard for one call, armed where it stands. A guard made to be
    // assigned from is destroyed where it was made, before the guest has run,
    // and its check then reads a return slot nothing has written: whatever
    // the closure's frame held, which was once two words of the guest's side
    // by side and ended the launcher inside object_getClass.
    ContainerKindGuard(const ContainerKindGuard&) = delete;
    ContainerKindGuard& operator=(const ContainerKindGuard&) = delete;
    // Only for a method that answers an object: the slot is then one pointer,
    // which every way out of trampolineCall writes with the object the
    // caller is to have. Emptied here, so that a way out which wrote nothing
    // is read as nil and not as what was left there.
    void arm(ObjCBridge* bridge, void* slot, id receiver, uint8_t getter) {
        *static_cast<id*>(slot) = nil;
        b = bridge;
        ret = slot;
        self_obj = receiver;
        which = getter;
    }
    // The class of an answer, where it is an object with one: by reading the
    // isa, which refuses an address nothing is mapped at and a word that
    // names no class, and never by object_getClass, which reads whatever it
    // is given. See nativeClassOf and classDescendsFrom.
    static const void* classOf(id obj) { return nativeClassOf((const void*)obj); }
    ~ContainerKindGuard() {
        if (!which || !ret || std::uncaught_exceptions()) return;
        const ContainerGetter& g = g_container_getters[which - 1];
        const id answered = *static_cast<id*>(ret);
        if (!answered || !g.cls) return;
        // What cannot be read as an object is not judged, and is handed on
        // as it is. By the class chain and not by -isKindOfClass:, which the
        // answer's own class may have written.
        const void* answered_cls = classOf(answered);
        if (!answered_cls) return;
        if (classDescendsFrom(answered_cls, g.cls)) {
#if TARGET_OS_IPHONE
            if (g.sel == @selector(parentViewController))
                *static_cast<id*>(ret) = parentForTheFrameworks(self_obj, answered, true);
#endif
            return;
        }
        // The first class under the guest's, found as the -release guard in
        // trampolineCall finds it; and what a guest category displaced there
        // before that, since the class's own may then be a trampoline too.
        // One level only: a trampoline reached from inside this answer is
        // left alone, and what it answered is checked here like the first.
        static thread_local int answering = 0;
        Class cls = object_getClass(self_obj);
        Class native = cls;
        while (native && b->isSynthesisedClass((const void*)native))
            native = class_getSuperclass(native);
        id theirs = nil;
        const void* theirs_cls = nullptr;
        if (answering == 0) {
            IMP imp = (IMP)b->displacedImplementation((const void*)self_obj, g.name);
            if (!imp && native && class_respondsToSelector(native, g.sel))
                imp = class_getMethodImplementation(native, g.sel);
            ++answering;
            @try {
                if (imp) theirs = ((id (*)(id, SEL))imp)(self_obj, g.sel);
            } @catch (NSException*) {
                theirs = nil;
            }
            --answering;
            theirs_cls = theirs ? classOf(theirs) : nullptr;
            if (!classDescendsFrom(theirs_cls, g.cls)) theirs = nil;
        }
        *static_cast<id*>(ret) = theirs;
        static std::mutex said_lock;
        static std::set<std::pair<const void*, uint8_t>> said;
        bool first = false;
        {
            std::lock_guard<std::mutex> hold(said_lock);
            first = said.size() < 64 && said.emplace((const void*)cls, which).second;
        }
        if (first) {
            NSLog(@"ios32: -[%s %s] answered an object of class %s, which is no %s; "
                  @"the frameworks are answered by -[%s %s] (%s)",
                  class_getName(cls), g.name, class_getName((Class)answered_cls), g.kind,
                  native ? class_getName(native) : "?", g.name,
                  theirs ? class_getName((Class)theirs_cls) : "nil");
        }
    }
};

#if TARGET_OS_IPHONE
// A cell for a table or collection view whose data source answered nil, by
// whatever road: refused because the session ended, failed inside the guest,
// or nil from the guest itself. UIKit raises for every one of those from
// inside its own layout, above any frame of this bridge's, and the launcher
// ends with "The collection view's data source returned nil when asked to
// provide a cell". A blank cell is not the app's picture; it is the difference
// between one empty cell and no launcher.
//
// A collection view will not take a cell it did not dequeue, so one is
// dequeued: a plain UICollectionViewCell registered under an identifier of
// this side's own, once per collection view.
static id blankCellFor(int kind, void** avalues) {
    if (kind == 1) return [[[UITableViewCell alloc] init] autorelease];
    UICollectionView* cv = *static_cast<id*>(avalues[2]);
    NSIndexPath* ip = *static_cast<id*>(avalues[3]);
    if (![cv isKindOfClass:UICollectionView.class] || ![ip isKindOfClass:NSIndexPath.class])
        return nil;
    static NSString* const kBlank = @"ios32.blank-cell";
    static NSHashTable<UICollectionView*>* registered =
        [[NSHashTable weakObjectsHashTable] retain];
    // Asked and named in a pool of its own: a weak table reads back the
    // collection views it finds as a retain and an autorelease, and a layout
    // the guest asked for is a pool of the guest's (see g_ios32LiveWebViews).
    // The cell is answered outside it, autoreleased as a data source's is.
    @autoreleasepool {
        if (![registered containsObject:cv]) {
            [cv registerClass:UICollectionViewCell.class forCellWithReuseIdentifier:kBlank];
            [registered addObject:cv];
        }
    }
    return [cv dequeueReusableCellWithReuseIdentifier:kBlank forIndexPath:ip];
}

struct NilCellGuard {
    void* ret = nullptr;
    void** avalues = nullptr;
    int kind = 0;  // 1 a table's cell, 2 a collection view's
    NilCellGuard() = default;
    // One guard for one call, armed where it stands. A guard made to be
    // assigned from is destroyed where it was made, before the guest has run,
    // and its check then reads a return slot nothing has written: where that
    // was a zero word a blank cell was dequeued and said to have been given,
    // for a data source that had not yet been asked.
    NilCellGuard(const NilCellGuard&) = delete;
    NilCellGuard& operator=(const NilCellGuard&) = delete;
    // Only for a method that answers an object: the slot is then one pointer.
    // Emptied here, so that a way out which wrote nothing is read as nil and
    // answered with a blank cell, and not as what was left there.
    void arm(void* slot, void** values, int which) {
        *static_cast<id*>(slot) = nil;
        ret = slot;
        avalues = values;
        kind = which;
    }
    ~NilCellGuard() {
        if (!kind || !ret || std::uncaught_exceptions()) return;
        if (const id cell = *static_cast<id*>(ret)) {
            // What is behind it is the table's to say, for an older guest.
            if (kind == 1) aTableIsGivenACell(cell, *static_cast<void**>(avalues[2]), guestLinkedSdkTold());
            return;
        }
        @try {
            *static_cast<id*>(ret) = blankCellFor(kind, avalues);
        } @catch (NSException*) {
            return;
        }
        static std::atomic<int> said{0};
        if (said.fetch_add(1) < 3) {
            NSLog(@"ios32: a %s asked for a cell and was answered nil; given a blank one",
                  kind == 1 ? "table" : "collection view");
        }
    }
};

// A table's row, header or footer height answered below zero. An app that
// shipped answering one ran on the UIKit of its day; today's raises "Invalid
// section header height (-10) provided by table delegate" from inside its
// layout, above any frame of this bridge's, and the launcher ends. A guest can
// answer -10 for the header of a section it shows without one. Answered as
// the least positive height, which draws as none, rather than zero, which a
// grouped table has long read as "the default height".
// UITableViewAutomaticDimension is -1 and is left alone.
struct NegativeHeightGuard {
    void* ret = nullptr;
    const char* what = nullptr;  // "row", "header", "footer"
    NegativeHeightGuard() = default;
    // One guard for one call, armed where it stands, as NilCellGuard is and
    // for its reason: a guard assigned from another had that one's check run
    // on the spot, on a slot the guest had not answered into, and a height
    // nobody had answered was said to be below zero.
    NegativeHeightGuard(const NegativeHeightGuard&) = delete;
    NegativeHeightGuard& operator=(const NegativeHeightGuard&) = delete;
    // Only for a method that answers a double: the slot is then one. Emptied
    // here, so that a way out which wrote nothing is read as a height of
    // zero and not as what was left there.
    void arm(void* slot, const char* which) {
        *static_cast<double*>(slot) = 0.0;
        ret = slot;
        what = which;
    }
    ~NegativeHeightGuard() {
        if (!ret || std::uncaught_exceptions()) return;
        double& h = *static_cast<double*>(ret);
        if (!(h < 0) || h == UITableViewAutomaticDimension) return;
        static std::atomic<int> said{0};
        if (said.fetch_add(1) < 3) {
            NSLog(@"ios32: a table delegate answered a %s height of %g, which today's "
                  @"UIKit raises for; answered as none", what, h);
        }
        h = DBL_MIN;
    }
};

// A size a controller's -willRotateToInterfaceOrientation:duration: writes
// into its view, which UIKit's turn wrote over. On iPhone OS 3 to iOS 7 the
// callback came first and the turn after it, and the turn set the root
// view's bounds to the window's turned size whatever the callback had left
// there: a size written in -willRotate never showed on a device. A game
// template of 2010 writes the screen's size times the content scale factor
// there -- 960x640 into a view of 480x320 on a screen of scale two, and
// 480x320, its own size, on a screen of scale one.
//
// Nothing writes over it now. Today's UIKit sends the callback itself, from
// the rotation of the scene, to a controller that is its window's root, and
// resizes the window afterwards: the guest's window went 480x320 to 320x480
// with the scene and was given 480x320 again by the launcher's settle, and
// the view followed both by its autoresizing mask from the size the callback
// had left -- 960x640 to 800x800 to 960x640, a drawable of 1920x1280 with
// the scene in the quarter of it the window does not show. The bridge's own
// telling (tellControllerWhichWayUp) makes the turn after this callback but
// leaves a view that is level already as it finds it. So the view is put
// back as the callback is left, by whichever road it was sent: its bounds
// and its centre as they were, through -setBounds: and -setCenter:, which is
// what a view of the era heard from the turn.
//
// Only the window's content, as the turn's was: a view that is level, held
// by its window or by something the window's size (the container today's
// UIKit hangs a root controller's view in). A view the guest turned itself,
// before the callback or in it, is the guest's to size, and so is every view
// further down. And only on the main thread, where views are touched.
//
// The place is put back with the size. The same template on a screen of
// scale one writes the size the view already has, and writes it with
// -setFrame: from a rect whose origin its landscape branch never set: what
// the stack held, two points to the right in one launch and thirty million
// points down in the next, the view out of its window and every touch
// stopping at the window. The turn set the root view's centre as it set its
// bounds, so that never showed either. Which views are put back is
// isAFrameUIKitsTurnWroteOver's to say.
struct ToldSizeGuard {
    UIView* view = nil;  // retained while armed
    CGRect bounds = CGRectZero;
    CGPoint center = CGPointZero;
    ToldSizeGuard() = default;
    // One guard for one call, armed where it stands, as NilCellGuard is: a
    // guard assigned from another would put a view back before the guest
    // had been told anything, and release it twice.
    ToldSizeGuard(const ToldSizeGuard&) = delete;
    ToldSizeGuard& operator=(const ToldSizeGuard&) = delete;
    void arm(id controller) {
        if (!controller || object_isClass(controller) || ![NSThread isMainThread]) return;
        if (![controller isKindOfClass:UIViewController.class]) return;
        UIView* v = ((UIViewController*)controller).viewIfLoaded;
        if (!v || !CGAffineTransformIsIdentity(v.transform)) return;
        UIView* holder = v.superview;
        UIWindow* window = v.window;
        if (!holder || !window) return;
        // To half a point, as tellControllerWhichWayUp asks it: a window
        // that has been through a turn and back reads 479.99999999999994.
        const bool content =
            holder == window ||
            (fabs(holder.bounds.size.width - window.bounds.size.width) < 0.5 &&
             fabs(holder.bounds.size.height - window.bounds.size.height) < 0.5);
        if (!content) return;
        view = [v retain];
        bounds = v.bounds;
        center = v.center;
    }
    ~ToldSizeGuard() {
        if (!view) return;
        UIView* v = view;
        view = nil;
        if (!std::uncaught_exceptions() && CGAffineTransformIsIdentity(v.transform)) {
            const CGSize left = v.bounds.size;
            const CGPoint at = v.center;
            if (isAFrameUIKitsTurnWroteOver(bounds.size.width, bounds.size.height,
                                            center.x, center.y, left.width, left.height,
                                            at.x, at.y)) {
                v.bounds = bounds;
                v.center = center;
                static std::atomic<int> said{0};
                if (said.fetch_add(1) < 4) {
                    NSLog(@"ios32: put %s back to %@ about %@ from the %@ about %@ its "
                          @"controller's -willRotateToInterfaceOrientation: left it: "
                          @"UIKit's turn set the bounds and the centre after that callback",
                          object_getClassName(v), NSStringFromCGSize(bounds.size),
                          NSStringFromCGPoint(center), NSStringFromCGSize(left),
                          NSStringFromCGPoint(at));
                }
            }
        }
        [v release];
    }
};
#endif

#if TARGET_OS_IPHONE
// The accelerometer's reading turned half round, handed to a guest in place
// of the device's where it draws for the one landscape and the device is
// held in the other (or upright and upside down): x and y the other way
// round, z and the time as they are. See accelerationIsTurnedHalfRound.
//
// A UIAcceleration of this side's, as the level one the simulator is sent is
// (see levelAcceleration): the class has no initialiser to give it values,
// so a subclass made here answers them, from four doubles of its own. A new
// one a reading, as UIKit makes a new one a reading: a guest that keeps the
// last one keeps what it was. Owned by the caller and released when the call
// is over (see ReleasedAfterTheCall), never autoreleased: a guest's pool may
// be one it never drains. Nil where there is no UIAcceleration to turn, and
// the device's is handed on as it was.
static id newTurnedAcceleration(id reading) {
    static ptrdiff_t values = -1;
    static Class const turned = [] () -> Class {
        Class base = objc_getClass("UIAcceleration");
        if (!base) return Nil;
        Class c = objc_allocateClassPair(base, "Ios32TurnedAcceleration", 0);
        if (!c) {
            c = objc_getClass("Ios32TurnedAcceleration");
        } else {
            class_addIvar(c, "ios32_reading", sizeof(double) * 4, 3, "[4d]");
            objc_registerClassPair(c);
        }
        Ivar iv = c ? class_getInstanceVariable(c, "ios32_reading") : nullptr;
        if (!iv) return Nil;
        values = ivar_getOffset(iv);
        const char* const names[] = {"x", "y", "z", "timestamp"};
        for (int i = 0; i < 4; ++i) {
            const ptrdiff_t at = values + static_cast<ptrdiff_t>(sizeof(double)) * i;
            class_replaceMethod(c, sel_registerName(names[i]),
                                imp_implementationWithBlock(^double(id self) {
                                    return *reinterpret_cast<double*>(
                                        reinterpret_cast<char*>(self) + at);
                                }),
                                "d16@0:8");
        }
        return c;
    }();
    if (!turned || values < 0 || ![reading isKindOfClass:objc_getClass("UIAcceleration")])
        return nil;
    auto read = [reading](const char* name) {
        return ((double (*)(id, SEL))objc_msgSend)(reading, sel_registerName(name));
    };
    id one = [[turned alloc] init];
    double* r = reinterpret_cast<double*>(reinterpret_cast<char*>(one) + values);
    r[0] = -read("x");
    r[1] = -read("y");
    r[2] = read("z");
    r[3] = read("timestamp");
    return one;
}

// An object the bridge made for a call into the guest, released as the call
// is left: the guest holds it past that only where it retained it.
struct ReleasedAfterTheCall {
    id held = nil;
    ~ReleasedAfterTheCall() { [held release]; }
};

// What goes from parent to parent, running on this thread: a parent the app says
// is told as it is meanwhile. See said_parents.mm.
thread_local int t_climbing_parents = 0;

struct ClimbsParents {
    ClimbsParents() { ++t_climbing_parents; }
    ~ClimbsParents() { --t_climbing_parents; }
};

// Asked for this side and not for UIKit: a getter of the app's own as well.
thread_local int t_asking_the_app = 0;

struct AsksTheApp {
    ClimbsParents climbing;
    AsksTheApp() { ++t_asking_the_app; }
    ~AsksTheApp() { --t_asking_the_app; }
};

// On a controller whose parent the app said by its key.
char kIos32SaidParent;

// Whether `vc` is in a container of UIKit's, whatever parent the app says it has.
// An app linked before iOS 5 that finds -addChildViewController: there and makes a
// child is not told of its appearance on a device either (fw.nested.child).
bool controllerIsContained(UIViewController* vc) {
    const SEL asks = @selector(parentViewController);
    const ClimbsParents climbing;
    UIViewController* const kept =
        ((id (*)(id, SEL))class_getMethodImplementation(UIViewController.class, asks))(vc, asks);
    if (!kept || ofTheClassOrTheGuests(kept, UIViewController.class) ||
        ofTheClassOrTheGuests(kept, UITableViewController.class))
        return false;
    return !objc_getAssociatedObject(vc, &kIos32SaidParent) ||
           [kept.childViewControllers containsObject:vc];
}

// Whether the app says `vc` has a parent, which holds it in no container.
bool saysItHasAParent(UIViewController* vc) {
    if (controllerIsContained(vc)) return false;
    const AsksTheApp asking;
    return vc.parentViewController != nil;
}

// Whether the view of `vc` is inside the view of another controller that is
// none of UIKit's containers to it: put there with -addSubview:, which was all
// there was before iOS 5. `into` is the view it is going into, by itself or in a
// view that is in none yet: UIKit says -viewWillAppear: before there is a superview.
bool controllerIsNested(UIViewController* vc, UIView* into) {
    if (!vc.isViewLoaded || controllerIsContained(vc) || vc.presentingViewController ||
        vc.isBeingPresented || vc.isBeingDismissed)
        return false;
    for (UIView* v = vc.view.superview ?: into; v && ![v isKindOfClass:UIWindow.class];) {
        UIResponder* const next = v.nextResponder;
        if (next != vc && [next isKindOfClass:UIViewController.class]) return true;
        if (UIView* const up = v.superview) {
            v = up;
        } else {
            v = v == into ? nil : into;
            into = nil;
        }
    }
    return false;
}

// Whether a controller whose view holds `vc`'s has another presented over it.
bool isUnderAnothersPresented(UIViewController* vc) {
    for (UIView* v = vc.view.superview; v; v = v.superview) {
        UIResponder* const next = v.nextResponder;
        if (next != vc && [next isKindOfClass:UIViewController.class] &&
            ((UIViewController*)next).presentedViewController)
            return true;
    }
    return false;
}

// What appearanceIsLeftUntold knows of a controller. The first half of a pair,
// -viewWillAppear: or -viewWillDisappear:, settles it for both, since by the
// second the view may be in nothing. A -viewWillAppear: that comes while the view
// is in nothing and on its way to nothing known settles nothing: the second is
// asked where the view is by then.
char kIos32AppearanceSaid;
enum AppearanceSaid : unsigned {
    kComingUntold = 1,
    kGoingUntold = 2,
    kAwayUnderItsOwn = 4,
    kBackFromItsOwn = 8,
    kComingUnsettled = 16,
};

unsigned appearanceSaid(UIViewController* vc) {
    return [objc_getAssociatedObject(vc, &kIos32AppearanceSaid) unsignedIntValue];
}

void noteAppearanceSaid(UIViewController* vc, unsigned was, unsigned now) {
    if (now != was)
        objc_setAssociatedObject(vc, &kIos32AppearanceSaid, now ? @(now) : nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// UIKit says `vc` will come (`will`), its view going into `into`, or go: whether
// that, and the second half after it, are left untold.
bool appearanceBeginsUntold(UIViewController* vc, bool will, UIView* into) {
    const unsigned was = appearanceSaid(vc);
    const bool its_own = will ? (was & kAwayUnderItsOwn) != 0 : vc.presentedViewController != nil;
    const bool nested = !its_own && controllerIsNested(vc, will ? into : nil);
    const bool taken_out = !will && (was & kBackFromItsOwn) && !isUnderAnothersPresented(vc) &&
                           !saysItHasAParent(vc);
    const bool untold = nested && !taken_out;
    const unsigned half = will ? kComingUntold : kGoingUntold;
    unsigned now = (was & ~half) | (untold ? half : 0);
    if (!will && its_own) now |= kAwayUnderItsOwn;
    if (will && its_own) now |= kBackFromItsOwn;
    if (will) {
        const bool settled = its_own || into || (vc.isViewLoaded && vc.view.superview);
        now = settled ? now & ~kComingUnsettled : now | kComingUnsettled;
    }
    if (!will) now &= ~kBackFromItsOwn;
    noteAppearanceSaid(vc, was, now);
    return untold;
}

// Whether UIKit of the guest's day would not have said `selector`, one of
// -viewWillAppear:, -viewDidAppear: and the two of a disappearance, to `obj`.
//
// Since iOS 5 a controller hears of its view in another controller's view
// whether or not it was made a child. Before it heard nothing, and an app told
// it itself or did without -- and an app linked before iOS 5 is still told
// nothing on iOS 9 (tools/devprobe's fw_nested_appearance). A picture book
// takes a page's pictures out in the page controller's -viewWillDisappear:,
// which it sends as it turns the page. Told again by UIKit as the settings
// went up over the page, it came back to a black one, its timers sending to
// what had been freed.
//
// A controller nested so that presents another is told of that, going and
// coming, as any that presents is; and once it has come back it is told as its
// view is taken out, unless another has been up over the outer one since or it has
// a parent, which only the app can have said (fw.parentkey.own). The
// second half of each pair goes with the first (appearanceBeginsUntold), which
// is noted of a class that has no method for it too: hearTheFirstHalves.
//
// Not the pages of a container that is nested: an app of the time sent
// -viewWillAppear: to its navigation controller by hand, and what that says to
// its page is not to be told from what UIKit says.
// IOS32_NESTED_UNTOLD=0 passes everything on.
bool appearanceIsLeftUntold(id obj, const std::string& selector, UIView* into, double linked_sdk) {
    if (linked_sdk <= 0 || linked_sdk >= 5.0 || selector.size() < 14 ||
        selector.compare(0, 4, "view") != 0)
        return false;
    const bool will = selector == "viewWillAppear:", did = selector == "viewDidAppear:";
    const bool will_go = selector == "viewWillDisappear:", gone = selector == "viewDidDisappear:";
    if (!will && !did && !will_go && !gone) return false;
    static const bool off = [] {
        const char* v = getenv("IOS32_NESTED_UNTOLD");
        return v && *v == '0';
    }();
    if (off || ![obj isKindOfClass:UIViewController.class]) return false;
    UIViewController* const vc = obj;
    bool untold = false;
    if (will || will_go) {
        untold = appearanceBeginsUntold(vc, will, into);
    } else {
        const unsigned was = appearanceSaid(vc);
        untold = (was & (did ? kComingUntold : kGoingUntold)) != 0;
        if (did && (was & kComingUnsettled)) untold = controllerIsNested(vc, nil);
        if (did) noteAppearanceSaid(vc, was, was & ~(kAwayUnderItsOwn | kComingUnsettled));
    }
    if (untold) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSLog(@"ios32: -[%s %s] not passed on: its view is in another controller's, which "
                  @"UIKit before iOS 5 said nothing of to an app",
                  object_getClassName(vc), selector.c_str());
        }
    }
    return untold;
}

// That the delegate of `nav` has heard that `page` was shown, by one mark on both: a
// page made later at the address of one that is gone has none.
char kIos32PageShown;

void noteThePageShown(id nav, id page) {
    NSObject* const mark = [NSObject new];
    objc_setAssociatedObject(nav, &kIos32PageShown, mark, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (page) objc_setAssociatedObject(page, &kIos32PageShown, mark, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [mark release];
}

// What UIKit's navigation controller does in the -viewDidAppear: that `obj`, of a
// class of the guest's, is not told of: its delegate hears there that the page was
// shown. UIKit of the guest's day said so once the page was laid out, whether or not
// the controller heard that it appeared, and not again of the same page as the view
// came back (tools/devprobe's fw_nested_shows); that of iOS 16 says it at the layout
// still. A library's pages are in one, its own delegate, that places their frame as
// it hears it: the frame kept the upright page's size over the landscape one.
void aNavigationControllerSaysItShowed(id obj, BOOL animated) {
    if (![obj isKindOfClass:UINavigationController.class]) return;
    const id told = objc_getAssociatedObject(obj, &kIos32PageShown);
    if (told && told == objc_getAssociatedObject([obj topViewController], &kIos32PageShown)) return;
    const SEL did = @selector(viewDidAppear:);
    const IMP uikits = method_getImplementation(class_getInstanceMethod(UINavigationController.class, did));
    ((void (*)(id, SEL, BOOL))uikits)(obj, did, animated);
}

// The first half of each pair as UIKit's own method hears it, noted for a guest's
// controller with a method for the second. Its class may have none for the first,
// and then no trampoline is there to ask; and the guest may send the first by
// hand, before it puts the view in, which UIKit takes for its own and does not
// send again. A game changes its screens so. One has a -viewDidAppear: that asks
// for its opening title: the game sent it by hand, UIKit sent it again, and the
// first level was begun twice over, on two threads. A pilot had been moved out
// of a craft by the time that craft fought. (fw_nested_late.)
void hearTheFirstHalves() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (const bool will : {true, false}) {
            const SEL said = will ? @selector(viewWillAppear:) : @selector(viewWillDisappear:);
            const char* const after = will ? "viewDidAppear:" : "viewDidDisappear:";
            Method const m = class_getInstanceMethod(UIViewController.class, said);
            const IMP uikits = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^(UIViewController* self, BOOL animated) {
                ObjCBridge* const b = g_bridge;
                const double sdk = guestLinkedSdkTold();
                if (b && NSThread.isMainThread) will ? b->noteItComes((const void*)self) : b->noteItGoes((const void*)self);
                if (b && sdk < 5.0 && NSThread.isMainThread &&
                    b->guestImplements((void*)self, after))
                    appearanceBeginsUntold(self, will, (UIView*)t_guest_adding_into);
                ((void (*)(id, SEL, BOOL))uikits)(self, said, animated);
            }));
        }
    });
}

// -splitViewController of a page of Ios32SplitViewController's, answered for the
// guest alone. UIKit asks too, and sends what it is answered messages of its own
// that a stand-in has no method for: it is told what it knows, that there is none.
void tellTheGuestOfItsSplitView() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const SEL asks = @selector(splitViewController);
        Method const m = class_getInstanceMethod(UIViewController.class, asks);
        const IMP uikits = method_getImplementation(m);
        const uint8_t which = containerGetterOf(asks);
        method_setImplementation(m, imp_implementationWithBlock(^id(UIViewController* self) {
            if (id const known = ((id (*)(id, SEL))uikits)(self, asks)) return known;
            return t_guest_asking_kvc || guestAsksContainer(self, which) ? Ios32SplitViewOf(self) : nil;
        }));
    });
}
#endif
