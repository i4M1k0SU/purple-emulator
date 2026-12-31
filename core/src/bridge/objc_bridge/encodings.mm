// Part of core/src/bridge/objc_bridge.mm: class pairs allocated in reach, the selectors whose doubles and long longs are real, and type encodings and struct layouts on both sides.
// A class pair in memory of this side's choosing: see classReachHost for why.
//
// objc_initializeClassPair is libobjc's and not in the SDK's headers; it
// builds a pair in memory the caller gives it, and the libobjc of the iOS
// 16.4 simulator runtime and of iOS 27.3's both export it. What the SDK
// publishes for making a class takes the memory itself, from malloc:
// objc_allocateClassPair, and objc_duplicateClass. Measured on macOS 26.7.3,
// none of 160,000 classes and metaclasses objc_allocateClassPair made in four
// runs, nor of 40,000 classes objc_duplicateClass made in two, had the reach
// as its low half; their low halves ran from 0x00afc700 to 0xfc311f70,
// wherever malloc had room. objc_readClassPair, which reads a pair out of
// the caller's memory, is not in the SDK's headers either. So this stays,
// looked up rather than linked: where it is missing, or the reach could not
// be had, the classes are made by objc_allocateClassPair, and the faults
// classReachHost describes come back for a guest that carries Swift.
static Class allocateClassPairInReach(Class super, const char* name, size_t extra) {
    using Initialize = Class (*)(Class, const char*, Class, Class);
    static const Initialize initialize =
        reinterpret_cast<Initialize>(dlsym(RTLD_DEFAULT, "objc_initializeClassPair"));
    uint8_t* const region = classReachHost();
    if (!initialize || !region) return nil;
    // A class object is an objc_class -- isa, superclass, a two-word cache and
    // the bits -- plus whatever the caller asked to have after it; rounded
    // generously, since the region is zeros and costs nothing untouched.
    const size_t one = (64 + extra + 15) & ~size_t(15);
    static std::mutex used_mutex;
    static size_t used = 0;
    std::lock_guard<std::mutex> held(used_mutex);
    if (used + 2 * one > kClassReachSize) return nil;
    uint8_t* const cls = region + used;
    Class made = initialize(super, name, (Class)cls, (Class)(cls + one));
    if (made) used += 2 * one;
    else memset(cls, 0, 2 * one);
    return made;
}

Class allocateClassPairAsRegistered(Class super, const char* name, size_t extra) {
    g_registered_only = true;
    Class made = nil;
    if (g_bridge && g_bridge->swiftPresent())
        made = allocateClassPairInReach(super, name, extra);
    if (!made) made = objc_allocateClassPair(super, name, extra);
    g_registered_only = false;
    return made;
}

// The name a nib's custom class is looked up by, given the name the nib
// holds: the one the guest's class of that name is registered under, or the
// name itself when the guest defines no such class or no session is running.
// See the UIClassSwapper note in bindClasses.
//
// A name of UIKit's own can be written there too, where somebody made a plain
// view a web view by typing the class into Interface Builder. The swapper makes
// one, has the coder know it by that object and raises where -initWithCoder:
// answers another, which is how a web view and a search controller out of a nib
// become this side's (web_once and search_once in bindClasses). So the swapper
// is given the stand-in's name and makes that from the start.
#if TARGET_OS_IPHONE
static const char* standInDecodedInPlaceOf(const char* name);
id registeredGuestClassName(id name) {
    if (!g_bridge || g_bridge->isShutDown() || ![name isKindOfClass:[NSString class]]) return name;
    const char* c = [(NSString*)name UTF8String];
    Class guest = c ? (Class)g_bridge->classForGuestName(c) : nil;
    if (!guest) {
        const char* ours = c ? standInDecodedInPlaceOf(c) : nullptr;
        return ours && objc_getClass(ours) ? @(ours) : name;
    }
    const char* registered = class_getName(guest);
    if (!registered || strcmp(registered, c) == 0) return name;
    return @(registered);
}
#endif

BOOL guestClassForName(const char* name, Class* out) {
    if (g_registered_only) return g_next_get_class ? g_next_get_class(name, out) : NO;
    if (name && g_bridge && !g_bridge->isShutDown()) {
        if (void* cls = g_bridge->classForGuestName(name)) {
            *out = (Class)cls;
            return YES;
        }
        // A registered name from some other process, which is what a save file
        // holds: NSKeyedArchiver writes whatever the runtime calls the class,
        // so an archive made before these names were tied to the app asks for
        // `ios32_EAGLView` or `ios32_2_EAGLView`. Answering it with this
        // session's class of that name is what lets a person's existing saves
        // survive the change -- and it costs nothing to be right about, since
        // a lookup only arrives here after the runtime has already failed to
        // find anything actually registered under it.
        //
        // Every prefix this project has ever registered under, by trying each
        // suffix in turn rather than by knowing the list: `ios32_Foo`,
        // `ios32_2_Foo`, and `ios32_<app>_Foo` for an app whose name has any
        // number of underscores in it. The one that matters now is an app
        // moving between the two ways of being installed -- a save file written
        // while it was built into the host asks for the class under one prefix,
        // and the same app added from a bundle registers it under another. An
        // unarchive that raises there, in applicationDidFinishLaunching, is a
        // game that comes up a white screen.
        //
        // Safe to be this liberal because a lookup only arrives here after the
        // runtime has already failed to find anything registered under the
        // name, and because what it tries each suffix against is the guest's
        // *own* names -- so a hit is a class this app really did define.
        std::string n = name;
        if (n.compare(0, 6, "ios32_") == 0) {
            for (size_t at = 5; at != std::string::npos; at = n.find('_', at + 1)) {
                if (void* cls = g_bridge->classForGuestName(n.substr(at + 1))) {
                    *out = (Class)cls;
                    return YES;
                }
            }
        }
    }
    // And a UIKit name the guest's era had and this one does not. Outside the
    // session guard on purpose: a nib is decoded inside a session, but a class
    // lookup is not something to be right about only while one is running.
    for (unsigned i = 0; name && i < sizeof(kEraClasses) / sizeof(kEraClasses[0]);
         ++i) {
        if (strcmp(name, kEraClasses[i].gone) != 0) continue;
        // objc_getClass and not g_next_get_class: the replacement is a class
        // the runtime really has, so this finds it in the name table and never
        // reaches a hook at all.
        Class now = objc_getClass(kEraClasses[i].now);
        if (!now) break;
        static std::atomic<uint32_t> said{0};
        if (!(said.fetch_or(1u << i) & (1u << i))) {
            NSLog(@"ios32: %s is not a class this iOS has; the nib asking for "
                  @"it gets %s, which is what it archived anyway",
                  kEraClasses[i].gone, kEraClasses[i].now);
        }
        *out = now;
        return YES;
    }
    return g_next_get_class ? g_next_get_class(name, out) : NO;
}

// An app's synthesised classes, which outlast every session that runs it.
//
// A class cannot be taken back out of the runtime while instances of it are
// alive, and a stopped guest leaves plenty alive, so the classes an app gets on
// its first launch are the classes it keeps. Giving the second launch a second
// set is what a nib then resolves past: it asks the runtime for `EAGLView` by
// name and is handed the first set, whose methods lead into a session that has
// ended -- no view initialises, no display link is scheduled, and the relaunch
// shows nothing at all. Handing the same set back instead, with its trampolines
// aimed at whichever bridge is live, leaves the name with only one answer.
struct ClassRealm {
    std::unordered_map<uint32_t, void*> classes;  // guest class_t -> Class
    // (class or metaclass, selector) -> the trampoline standing as that
    // method's IMP, so a relaunch can re-aim one instead of building another.
    std::map<std::pair<const void*, const void*>, Trampoline*> imps;
    // And the one a guest's function was given to stand under a Method an
    // exchange put it on, where that is declared in other widths than the
    // function's own method; see ObjCBridge::standAsDeclared.
    std::map<std::pair<const void*, const void*>, Trampoline*> exchanged;
    // All of them by the code that is the IMP.
    std::unordered_map<const void*, Trampoline*> by_code;
    Trampoline* standing(const void* imp) const {
        const auto it = by_code.find(imp);
        return it == by_code.end() ? nullptr : it->second;
    }
    // The room the app's classes carry for framework ivars its code reaches
    // directly; see ObjCBridge::frameworkIvarCell. Here, with the classes,
    // because it is their layout: a class made on one launch is the class the
    // next launch runs on, and the offsets its code is given must still be
    // the ones that class was made with.
    struct FrameworkIvars {
        uint32_t base = 0;  // where the room starts, from self; 0 until laid out
        uint32_t size = 0;  // bytes of it handed out so far
        std::map<std::string, uint32_t> at;  // "Class.ivar" -> offset from self
        std::vector<const void*> owners;     // the framework classes named
        bool carried = false;                // a class has been made with it
    } framework_ivars;
};

// Keyed by the app's own directory: two apps in one host must not share a set,
// and a host that runs a single image shares its one realm with nobody.
std::unordered_map<std::string, ClassRealm> g_realms;

// (class or metaclass, selector) -> the selector the implementation a tweak
// displaced was reinstalled under. Process-global for the reason the realms
// are: the classes here are the host's own and outlive every session, so the
// record of what was moved aside has to outlive them too. See
// displacedImplementation and shutdown.
std::map<std::pair<const void*, const void*>, std::string> g_hook_aliases;

// (holder, selector, implementation) -> the selector that one implementation
// was given so that guest code can call it as it is; see
// class_getMethodImplementation. Kept apart from g_hook_aliases because those
// mean "the original a hook displaced" and are put back at teardown, and
// these mean only "this body, as it was when it was asked for".
std::map<std::tuple<const void*, const void*, const void*>, std::string> g_impl_aliases;

// An alias's name -> the name of the selector it stands for, for both kinds
// above. An alias is a selector like any other to everything that marshals
// its send, and it is not one to a test that reads a selector's name for what
// the method does: see selectorAnAliasStandsFor. For the process, as the
// aliases are, and under a mutex of its own because it is asked on the send
// path of every thread.
static std::mutex g_alias_names_mutex;
static std::unordered_map<std::string, const char*> g_alias_names;

void noteAliasStandsFor(const char* alias, const void* original) {
    if (!alias || !original) return;
    std::lock_guard<std::mutex> held(g_alias_names_mutex);
    g_alias_names[alias] = sel_getName((SEL)original);
}

// The selector an alias was made for, or null for a name that is no alias.
//
// A guest that replaces a framework method and calls through to the original
// is answered with a send of the alias the original was given -- see
// displacedImplementation -- so what reaches msgSend is named
// `ios32orig_-NSObject_performSelector:onThread:withObject:waitUntilDone:modes:`,
// with the original's arguments in the original's places. Read by name, that
// is not a perform and has no waitUntilDone:, so the send kept the turn while
// it waited for the main thread, and the main thread's perform was declined
// against it. IOS32_ALIAS_BLOCKS=0 reads the alias's own name again.
const char* selectorAnAliasStandsFor(const char* sel) {
    // Every send asks, and nearly none is an alias: both kinds begin "ios32".
    if (!sel || sel[0] != 'i' || strncmp(sel, "ios32", 5) != 0) return nullptr;
    static const bool off = [] {
        const char* v = getenv("IOS32_ALIAS_BLOCKS");
        return v && v[0] == '0';
    }();
    if (off) return nullptr;
    std::lock_guard<std::mutex> held(g_alias_names_mutex);
    auto it = g_alias_names.find(sel);
    return it == g_alias_names.end() ? nullptr : it->second;
}

// Selectors whose floating-point parameters really are doubles on both sides --
// NSTimeInterval and friends -- rather than CGFloat. Everything else defaults
// to the CGFloat reading, which is what the overwhelming majority of `d`
// parameters in UIKit and CoreGraphics actually are.
// Which argument of a perform selector is its waitUntilDone: flag, or 0 for a
// selector that has none -- 0 is self and never an answer.
//
// Counted out of the selector rather than tabulated because the family has
// several members and they put the flag in different places:
// -performSelectorOnMainThread:withObject:waitUntilDone: has it fourth,
// -performSelector:onThread:withObject:waitUntilDone: fifth, and both take a
// modes: variant after it. self and _cmd are arguments 0 and 1, so the flag is
// two past the keyword it follows.
size_t waitUntilDoneArg(const char* sel) {
    if (strncmp(sel, "performSelector", 15) != 0) return 0;
    size_t keyword = 0;
    for (const char* start = sel; *start; ++keyword) {
        const char* colon = strchr(start, ':');
        if (!colon) break;
        if (colon - start == 13 && strncmp(start, "waitUntilDone", 13) == 0) {
            return keyword + 2;
        }
        start = colon + 1;
    }
    return 0;
}

// Which argument of a collection's block selector is its options, or 0 for a
// selector that takes none: the ones that can ask Foundation to call the block
// from several threads at once. Listed, because the names are Foundation's and
// few; every send asks, so a name that begins like none of them is answered by
// its first letters.
size_t concurrentOptionsArg(const char* sel) {
    if (strncmp(sel, "enumerate", 9) != 0 && strncmp(sel, "index", 5) != 0 &&
        strncmp(sel, "objectsWithO", 12) != 0 && strncmp(sel, "keys", 4) != 0 &&
        strncmp(sel, "sort", 4) != 0)
        return 0;
    static const char* const kFirst[] = {
        "enumerateObjectsWithOptions:usingBlock:",
        "enumerateKeysAndObjectsWithOptions:usingBlock:",
        "enumerateIndexesWithOptions:usingBlock:",
        "enumerateRangesWithOptions:usingBlock:",
        "indexOfObjectWithOptions:passingTest:",
        "indexesOfObjectsWithOptions:passingTest:",
        "indexWithOptions:passingTest:",
        "indexesWithOptions:passingTest:",
        "objectsWithOptions:passingTest:",
        "keysOfEntriesWithOptions:passingTest:",
        "keysSortedByValueWithOptions:usingComparator:",
        "sortedArrayWithOptions:usingComparator:",
        "sortWithOptions:usingComparator:",
    };
    static const char* const kSecond[] = {
        "enumerateObjectsAtIndexes:options:usingBlock:",
        "indexOfObjectAtIndexes:options:passingTest:",
        "indexesOfObjectsAtIndexes:options:passingTest:",
    };
    // self and _cmd are arguments 0 and 1.
    for (const char* name : kFirst)
        if (strcmp(sel, name) == 0) return 2;
    for (const char* name : kSecond)
        if (strcmp(sel, name) == 0) return 3;
    return 0;
}

// Whether this send is one the guest sits inside until something outside it
// happens. That is the one call shape the turn must not be held across: no
// guest code is executing for the length of it, and whatever it is waiting for
// is on a thread that has to get into the guest to deliver it.
//
// Two families, and one SDK's UDP connection service is both at once -- which
// is how a guest hung on its first unlock with all four lifecycle callbacks
// delivered, sampled with the main thread inside -[UIApplication
// _applicationDidEnterBackground] and its UDP thread inside -[NSRunLoop
// runMode:beforeDate:] holding the turn:
//
//  - A perform that waits for another thread. Not the same question as "does
//    it say waitUntilDone:YES": a perform onto the thread that is already
//    running is called inline and waits for nothing, and giving the turn up
//    for one of those would only let another thread in ahead of this send's
//    own callback -- which could then be declined.
//  - A run loop. A guest that runs one is parked in mach_msg, and everything
//    the loop delivers re-enters through the trampoline and takes the turn for
//    itself. Holding it meanwhile is holding it for as long as the thread
//    lives, which for a worker whose whole body is a run loop is for ever.
bool sendBlocksOutsideTheGuest(id receiver, const char* sel,
                               const std::vector<uint64_t>& storage) {
    // An alias is the selector it stands for: the same method, sent the same
    // arguments. See selectorAnAliasStandsFor.
    if (const char* real = selectorAnAliasStandsFor(sel)) sel = real;
    // What the receiver is, read off its class and never asked of it. This
    // runs for every send, and -isKindOfClass: is a message: to a guest's own
    // NSProxy it is forwarded, through the guest's -methodSignatureForSelector:
    // and -forwardInvocation:. Such a proxy can come back with no signature
    // for it, and NSProxy's forwarding aborted the launcher. object_getClass and
    // not nativeClassOf: the receiver is about to be sent this very message, so
    // its isa is already as good as read, and this is every send.
    const void* cls = receiver ? (const void*)object_getClass(receiver) : nullptr;
    auto kind = [cls](Class want) { return classDescendsFrom(cls, want); };
    static const char* const kRunsALoop[] = {
        "run", "runMode:beforeDate:", "runUntilDate:",
        "acceptInputForMode:beforeDate:",
    };
    // A network round trip taken synchronously, which is the fourth way to
    // hold the guest without using it -- and the longest. Every socket path in
    // libc_bridge lends the turn already; this selector was the one hole, so a
    // request to a server that no longer answers held the turn *and* the bridge
    // for the whole of libc_bridge's five-second timeout, and nothing else in
    // the app could run for those five seconds. These apps talk to servers that
    // are mostly gone, so it is not a rare case.
    //
    // The receiver is asked for the same reason as `run` below: the name is
    // NSURLConnection's, but nothing stops a guest class having one of its own.
    if (strcmp(sel, "sendSynchronousRequest:returningResponse:error:") == 0) {
        return kind([NSURLConnection class]) || receiver == (id)[NSURLConnection class];
    }
    // And the same round trip one call further out: Foundation's
    // contents-of-URL readers are that request inside, the semaphore wait and
    // all. +[NSDictionary dictionaryWithContentsOfURL:] for an http URL is
    // -[NSData initWithContentsOfURL:options:maxLength:error:] and then
    // +[NSURLConnection sendSynchronousRequest:returningResponse:error:] --
    // one sample shows exactly that, a guest's download thread parked in
    // CFURLConnectionSendSynchronousRequest for two and a half seconds with the
    // turn in its hand. The main thread's rotation questions were declined
    // against it, and the menu was left upright. The NSData arm in msgSend
    // lends for the two spellings it builds itself; these are the rest.
    //
    // Only for Foundation's own receivers -- the four classes, their mutable
    // kinds and the placeholders their +alloc answers -- because the names are
    // ordinary words a guest class may have used for a method of its own.
    // And only for a URL that is not a file's: a file read is a disk read,
    // over as soon as it starts, and the turn is held across it as it always
    // was.
    if (strstr(sel, "ContentsOfURL:") &&
        (strncmp(sel, "dictionaryWith", 14) == 0 || strncmp(sel, "arrayWith", 9) == 0 ||
         strncmp(sel, "stringWith", 10) == 0 || strncmp(sel, "dataWith", 8) == 0 ||
         strncmp(sel, "initWith", 8) == 0)) {
        static const void* foundation[16] = {};
        static const bool measured = [] {
            const char* const names[] = {"NSDictionary", "NSMutableDictionary", "NSArray",
                                         "NSMutableArray", "NSString", "NSMutableString",
                                         "NSData", "NSMutableData"};
            size_t i = 0;
            for (const char* n : names) {
                Class k = objc_getClass(n);
                foundation[i++] = (const void*)k;
                // What +alloc answers, measured, as the NSData arm does: the
                // receiver of an -initWithContentsOfURL:... is that object.
                foundation[i++] = k ? (const void*)object_getClass([k alloc]) : nullptr;
            }
            return true;
        }();
        (void)measured;
        const void* const self_or_class =
            cls && class_isMetaClass((Class)const_cast<void*>(cls)) ? (const void*)receiver : cls;
        bool ours = false;
        for (const void* c : foundation) ours = ours || (c && c == self_or_class);
        if (!ours || storage.size() <= 2 || !storage[2]) return false;
        // Read off its class as the receiver's is, for the same reason: the
        // framework is about to send it -isFileURL itself.
        id const url = (id)reinterpret_cast<void*>(storage[2]);
        if (!classDescendsFrom((const void*)object_getClass(url), [NSURL class])) return false;
        return ![(NSURL*)url isFileURL];
    }
    // A lock, which is the sixth way -- and the one this bridge is most
    // exposed to, because a lock is the one thing a guest takes that another
    // *thread of the host's* can already be holding.
    //
    // The inversion is exact. The guest asks for a lock while it holds the
    // turn; the lock is held by a thread that is queued on the turn; neither
    // moves again. AFNetworking does it on every response --
    // `[self.lock lock]` around its task-to-delegate table -- so
    // a guest that carries it freezes on whichever callback happens to arrive
    // second, and the log has named three different ones on three runs, which
    // is what a lock-order inversion looks like from the outside: not one bad
    // call, but whichever call was unlucky.
    //
    // No guest code runs for the length of a lock wait, which is exactly the
    // test this whole function applies -- so lending is not a compromise
    // here, it is the correct reading. The receiver is asked because `lock`
    // and `wait` are words a guest class may have of its own.
    {
        static const char* const kWaitsOnALock[] = {
            "lock", "lockBeforeDate:", "lockWhenCondition:",
            "lockWhenCondition:beforeDate:", "wait", "waitUntilDate:",
            "waitUntilFinished", "waitUntilAllOperationsAreFinished",
        };
        for (const char* name : kWaitsOnALock) {
            if (strcmp(sel, name) != 0) continue;
            static Class kinds[6] = {
                objc_getClass("NSLock"), objc_getClass("NSRecursiveLock"),
                objc_getClass("NSConditionLock"), objc_getClass("NSCondition"),
                objc_getClass("NSOperation"), objc_getClass("NSOperationQueue"),
            };
            for (Class k : kinds) {
                if (kind(k)) return true;
            }
            // Not one of these is not "does not wait": it is "not this arm's
            // to say". The arms below ask the receiver again, and the Core
            // Data one answers for a managed object context whatever it is
            // sent -- -lock most of all, which is a wait for whichever
            // thread holds the context, and that thread may be queued on the
            // turn. Answering no from here kept the turn across it: an
            // operation that had taken the context's lock and lent the turn
            // inside a fetch never got it back from a main thread waiting
            // for the same lock, and neither moved again.
            // IOS32_CONTEXT_LOCK=0 is the arm that answers no from here.
            static const bool asks_on = [] {
                const char* v = getenv("IOS32_CONTEXT_LOCK");
                return !(v && *v == '0');
            }();
            if (!asks_on) return false;
            // A persistent store coordinator is a lock too -- NSLocking, as
            // a context is -- and the same code wraps its use of a shared
            // one in the coordinator's -lock and -unlock. No arm below knows
            // it, so it is answered for here.
            static Class coordinator = objc_getClass("NSPersistentStoreCoordinator");
            if (coordinator && kind(coordinator)) return true;
            break;
        }
    }
    // Work handed to other threads and waited for, all in one send.
    //
    // -[NSOperationQueue addOperations:waitUntilFinished:] is the two sends
    // the lock arm knows apart, an -addOperations: and a -waitUntilFinished,
    // under a name of its own; and an enumeration or a sort asked to be
    // concurrent calls the guest's block on as many threads as Foundation
    // likes and comes back when all of them have. The guest is in none of it
    // on this thread, and the threads it waits for need the turn for the
    // operation's body or the block. An analytics SDK saves its events so, a
    // block of one queue adding an operation to another and waiting for it:
    // the operation reached Core Data, lent the turn there and never got it
    // back from the block that was waiting for it, and the app stopped inside
    // its launch.
    //
    // Told by the flag and not by the name alone. Asked not to wait, or for
    // an enumeration in order, the send does everything on this thread.
    if (strcmp(sel, "addOperations:waitUntilFinished:") == 0) {
        return storage.size() > 3 && (storage[3] & 0xff) && kind([NSOperationQueue class]);
    }
    if (const size_t at = concurrentOptionsArg(sel)) {
        // NSEnumerationConcurrent and NSSortConcurrent are the same bit.
        static_assert(NSEnumerationConcurrent == 1 && NSSortConcurrent == 1);
        if (at >= storage.size() || !(storage[at] & NSEnumerationConcurrent)) return false;
        for (Class k : {[NSArray class], [NSDictionary class], [NSSet class],
                        [NSOrderedSet class], [NSIndexSet class]}) {
            if (kind(k)) return true;
        }
        return false;
    }
    // A notification post, which is the seventh way -- and the widest, because
    // what a post runs is not written down anywhere: it is every observer the
    // process has registered for that name, in whatever order, and any one of
    // them may wait.
    //
    // A guest can do exactly that. Coming back from another app, it posts a
    // notification whose observer reaches -[NSOperation waitUntilFinished], and
    // the operation it waits for needs the bridge that this thread is holding.
    // Nothing crashes -- the app simply stops taking touches, and so does the
    // launcher's own back button, because every context that could deliver one
    // is queued behind the turn. The sample is unambiguous: msgSend -> ffi_call
    // -> -[NSNotificationCenter postNotificationName:object:userInfo:] ->
    // _CFXNotificationPost -> -[NSOperation waitUntilFinished] ->
    // pthread_cond_wait, with five other threads in __psynch_cvwait under
    // enterBridge.
    //
    // The receiver is asked, because `post...` is a name a guest class may
    // have of its own -- and a guest's own method is not a call this side sits
    // inside, it is guest code that will take the turn back the moment it
    // starts.
    if (strncmp(sel, "postNotification", 16) == 0) {
        static Class centre = objc_getClass("NSNotificationCenter");
        return kind(centre);
    }
    // Core Data's blocking calls, which are the fifth way. A fetch on a
    // nested context is a dispatch_sync onto the parent's queue -- and the
    // block ahead of it there is a guest block waiting for the bridge this
    // send is holding. A guest's boot can sit like that for five minutes: one
    // thread inside executeFetchRequest:error: with the turn in its hand, every
    // other thread counting the seconds out loud in the log.
    // Any of it, and not by selector: a managed object faults its own values
    // on the first property access, and a fault on a nested context is a
    // dispatch_sync onto the parent's queue. There is no list of accessors to
    // write down -- the accessors are generated from the model -- so the
    // receiver is the whole of the test. A guest held the bridge for five
    // minutes inside a generated setter one time, and inside
    // executeFetchRequest:error: another.
    {
        static Class moc = objc_getClass("NSManagedObjectContext");
        static Class mo = objc_getClass("NSManagedObject");
        if (kind(moc) || kind(mo)) {
            return true;
        }
    }
    for (const char* name : kRunsALoop) {
        if (strcmp(sel, name) != 0) continue;
        // The names are NSRunLoop's, but `run` is a word any guest class may
        // have used, so the receiver is asked. Answered natively -- the class
        // chain is real on both sides -- so this does not re-enter the guest.
        return kind([NSRunLoop class]);
    }
    // A plain sleep, which is the third way to hold the guest without using
    // it.
    //
    // A game may run on a detached thread whose body is pool / [NSDate date] /
    // work / [NSThread sleepForTimeInterval:] / drain, which is how a frame
    // limiter was written before CADisplayLink. The sleep is short, but it is
    // taken with the turn and the bridge still held, and the loop takes them
    // straight back afterwards -- so the main thread's every attempt to get in
    // times out. UIKit never lays the guest's EAGLView out, so -layoutSubviews
    // and the -createFramebuffer inside it never run and the app draws nothing
    // at all.
    //
    // The receiver is checked because these read as ordinary words: a guest
    // class of its own with a -sleepUntilDate: would otherwise give its turn
    // away while it ran guest code, which is the one thing the turn exists to
    // prevent.
    if ((strcmp(sel, "sleepForTimeInterval:") == 0 ||
         strcmp(sel, "sleepUntilDate:") == 0) &&
        receiver == (id)[NSThread class]) {
        return true;
    }
    const size_t waits = waitUntilDoneArg(sel);
    if (!waits || waits >= storage.size() || !storage[waits]) return false;
    id target = nil;
    if (strncmp(sel, "performSelectorOnMainThread:", 28) == 0) {
        target = [NSThread mainThread];
    } else if (strncmp(sel, "performSelector:onThread:", 25) == 0 &&
               storage.size() > 3) {
        // Compared as a pointer and never messaged: NSThread hands out one
        // object per thread, and what the guest passed may not be an object at
        // all.
        target = (id)(void*)storage[3];
    }
    return target && target != [NSThread currentThread];
}

// The four answers below come from the SDK's own headers rather than from a
// list somebody kept up: see tools/generate_double_selectors.py, which reads them
// out of clang's AST because a method's type encoding cannot tell a CGFloat
// from a double, or an NSInteger from a long long, and the headers can. 423
// selectors take a real double and 211 return one; a list written by hand
// reached sixteen and twenty-two, and the first thing missing from it was
// -setDouble:forKey:, which left a guest handing CoreFoundation half a number
// where its preference key should have been -- and CFEqual traps rather than
// returning false when it is given one. 83 take a real long long and 66 return
// one, against a hand-written twelve that had every one it needed on the taking
// side and used that same list for the returning side.
//
// Thirteen of the doubles were the generator's own mistake, not a hand-written
// one: it read only the outermost spelling of a type, so a CGFloat under a
// name of its own -- `typedef CGFloat UIWindowLevel` -- desugared to `double`
// and mentioned CGFloat nowhere. A guest can raise a window at UIWindowLevelAlert,
// which kSizedConstants below already hands it as four bytes; handed back
// through -setWindowLevel: those four became the low half of eight and the
// level came out 5.7175e-315, a denormal that sorts among the level-0 windows.
// Such a guest's home screen drew and then sat under an empty window that ate
// every touch.
// See docs/cgfloat-under-another-name.md for the other twelve.
//
// The hand-written names stay underneath as a supplement: they cover a few
// selectors from frameworks the generator does not parse, and one that is a
// bare name rather than a method (`deviceCurrentTime`).
// Built at load rather than on first use. A function-local static costs a
// guard check on every call, and both of these sit on the message-send path;
// at namespace scope there is no guard and no first call that pays for the
// rest. See the note in selectorTakesRealDouble for how the cost was measured.
const std::unordered_set<std::string_view> g_takes_real_double(
    std::begin(kSelectorsTakingRealDouble), std::end(kSelectorsTakingRealDouble));
const std::unordered_set<std::string_view> g_returns_real_double(
    std::begin(kSelectorsReturningRealDouble),
    std::end(kSelectorsReturningRealDouble));
const std::unordered_set<std::string_view> g_takes_real_long_long(
    std::begin(kSelectorsTakingRealLongLong),
    std::end(kSelectorsTakingRealLongLong));
const std::unordered_set<std::string_view> g_returns_real_long_long(
    std::begin(kSelectorsReturningRealLongLong),
    std::end(kSelectorsReturningRealLongLong));
const std::unordered_map<std::string_view, uint32_t> g_real_double_pointees = [] {
    std::unordered_map<std::string_view, uint32_t> args;
    for (const RealDoublePointerArgs& e : kSelectorsTakingRealDoublePointers)
        args.emplace(e.selector, e.args);
    return args;
}();

bool selectorTakesRealDouble(std::string_view sel) {
    // A view and a view-keyed set, because this is asked on every message send
    // that carries a `d`: taking a std::string here builds one out of the
    // selector's name -- an allocation, since these names are past the small
    // buffer -- and hashing it. Measured: with the set keyed on std::string the
    // suite's "a callback that polls leaves the guest thread a real share"
    // failed three interleaved runs out of three and passed all three with the
    // lookup switched off. Nothing about the answer changed; only what it cost
    // to ask.
    if (g_takes_real_double.count(sel)) {
        if (getenv("IOS32_DOUBLETRACE")) {
            NSLog(@"ios32: GENDOUBLE takes %.*s", (int)sel.size(), sel.data());
        }
        return true;
    }
    static const char* kNames[] = {
        "scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:",
        "timerWithTimeInterval:target:selector:userInfo:repeats:",
        "initWithFireDate:interval:target:selector:userInfo:repeats:",
        "dateWithTimeIntervalSinceNow:",
        "dateWithTimeIntervalSince1970:",
        "initWithTimeIntervalSinceNow:",
        "sleepForTimeInterval:",
        "setAnimationDuration:",
        "animateWithDuration:animations:",
        "animateWithDuration:animations:completion:",
        "animateWithDuration:delay:options:animations:completion:",
        "setCurrentTime:",
        "playAtTime:",
        "deviceCurrentTime",
        "encodeDouble:forKey:",
        "decodeDoubleForKey:",
    };
    for (const char* n : kNames) {
        if (sel == n) return true;
    }
    return false;
}

// And the same ambiguity on the way back. A CGFloat comes home in r0 alone; a
// genuine double occupies the r0/r1 pair, and handing one back as the other
// leaves the guest reading half a number beside whatever r1 last held. Times
// are nearly the whole of this list -- NSTimeInterval is a double on both
// sides, while every geometry accessor in UIKit is a CGFloat.
bool selectorReturnsRealDouble(std::string_view sel) {
    // Keyed on a view for the reason the one above gives.
    if (g_returns_real_double.count(sel)) {
        if (getenv("IOS32_DOUBLETRACE")) {
            NSLog(@"ios32: GENDOUBLE returns %.*s", (int)sel.size(), sel.data());
        }
        return true;
    }
    static const char* kNames[] = {
        "timeIntervalSinceNow",
        "timeIntervalSinceDate:",
        "timeIntervalSince1970",
        "timeIntervalSinceReferenceDate",
        "currentTime",
        "deviceCurrentTime",
        "duration",
        "doubleValue",
        "decodeDoubleForKey:",
    };
    for (const char* n : kNames) {
        if (sel == n) return true;
    }
    return false;
}

// The same ambiguity in the integers, and read out of the same headers. On a
// 64-bit host NSInteger is `long`, so it and a genuine `long long` both encode
// as `q` -- and in the guest the first is one core register and the second a
// pair. Reading a real one as an NSInteger takes a word where two were passed
// and shifts every argument after it; there are 83 selectors that take one.
bool selectorTakesRealLongLong(std::string_view sel) {
    // Keyed on a view for the reason selectorTakesRealDouble gives: this is
    // asked on every send that carries a `q`, which is every NSUInteger.
    if (g_takes_real_long_long.count(sel)) return true;
    // The supplement, for the same reason the double lists keep one.
    static const char* kNames[] = {
        "setValue:forUndefinedKey:",
    };
    for (const char* n : kNames) {
        if (sel == n) return true;
    }
    return false;
}

// And the same question on the way back. An NSInteger comes home in r0 alone;
// a genuine long long occupies the r0/r1 pair, and answering one as the other
// leaves the guest with the low half of the value and whatever r1 last held
// for the high one.
//
// A guest can pack a five-character name as one index per byte of an `unsigned
// long long` and keep it in NSUserDefaults. It stored the whole of it --
// +[NSNumber numberWithUnsignedLongLong:] was already on the list above -- and
// read it back through -[NSNumber unsignedLongLongValue], which was on no list
// at all: the fifth character lives in bits 32..39, so every name came back
// with its fifth letter reset to index 0.
bool selectorReturnsRealLongLong(std::string_view sel) {
    return g_returns_real_long_long.count(sel) != 0;
}

// And the same ambiguity behind a pointer: `^d` is a CGFloat * -- four bytes
// in the guest, so the callee's double goes through a cell of this side's
// width and comes back a float (see ArgType::pointee) -- and it is a double *,
// which is eight bytes on both sides. -[NSScanner scanDouble:] and NSCalendar's
// NSTimeInterval * are the second. Read as the first, the guest's double had a
// float's bits written into its low word and its high word left as it was: a
// tempo of 150 that -scanDouble: read came back as 5.56e-315, and whatever a
// guest timed by it stood still at its first step.
//
// Which arguments of the selector point at a real double, a bit each, bit 0
// the first after _cmd; zero for every other selector. From the same headers,
// by the same generator.
uint32_t selectorRealDoublePointees(std::string_view sel) {
    const auto it = g_real_double_pointees.find(sel);
    return it == g_real_double_pointees.end() ? 0u : it->second;
}

// The five questions above for one send, asked of its selector and of the
// framework selector the guest exchanged it with, if any.
//
// An exchange moves a framework body under the guest's name, and a send of
// that name runs the framework's body with the framework's arguments. The
// lists only know the framework's name. A guest that swaps +[UIView
// animateWithDuration:delay:options:animations:completion:] with a twin of its
// own calls the twin's name for the original. Asked of that name, both
// NSTimeIntervals were read as one CGFloat word each: the animations block came
// from the delay's high word and the completion from the options.
//
// Either name answering yes is enough: the two methods have one signature, or
// the exchange would not work on the device either.
struct SendWidths {
    bool double_args = false, double_ret = false;
    bool ll_args = false, ll_ret = false;
    // The arguments that are pointers to a real double; see
    // selectorRealDoublePointees.
    uint32_t double_pointees = 0;
    // The guest's own encoding of the method the send runs, from the table
    // by class (kGuestWidths), where it has one: then every argument and the
    // return are read from it, position by position, and the five answers
    // above are what a send whose encoding does not pair with it falls back
    // to. See guestWidthsOf.
    const GuestWidths* guest = nullptr;
};
//
// And a send of the name a framework's body was given so that the guest can
// call it is the framework's method as surely: the lists know it by the name
// it stands for. A guest that replaced -minimumPressDuration and called the
// original was answered the low half of the double with its own r1 on top.
SendWidths sendWidths(const char* sel, const char* exchanged) {
    if (const char* real = selectorAnAliasStandsFor(sel)) sel = real;
    auto ask = [&](bool (*q)(std::string_view)) {
        return (sel && q(sel)) || (exchanged && q(exchanged));
    };
    SendWidths w;
    w.double_args = ask(selectorTakesRealDouble);
    w.double_ret = ask(selectorReturnsRealDouble);
    w.ll_args = ask(selectorTakesRealLongLong);
    w.ll_ret = ask(selectorReturnsRealLongLong);
    w.double_pointees = (sel ? selectorRealDoublePointees(sel) : 0u) |
                        (exchanged ? selectorRealDoublePointees(exchanged) : 0u);
    return w;
}
// Whether any of the five lists knows the name: sendWidths of it alone would
// answer with something set. Asked once per selector, for
// CachedSel::kNamedWidths. The sets are asked directly and not through the
// four questions, which say what they found when IOS32_DOUBLETRACE is set and
// are still what a send of such a name asks.
// ---- the guest's own encoding, by the class that declares the method
//
// The five lists above are keyed by the selector and answer one yes or no for
// every argument of it at once. Both halves of that are wrong somewhere in
// the SDK: +[UIView animateWithDuration:delay:usingSpringWithDamping:
// initialSpringVelocity:options:animations:completion:] takes two doubles and
// two CGFloats, so reading all four as doubles took every argument after the
// first CGFloat a word late -- the options from a CGFloat's word and the
// completion block from the animations' -- and -[NSLayoutConstraint constant]
// is a CGFloat while -[NSUnitConverterLinear constant] is a double, so a
// constraint's constant came home as r0 and r1 together and the guest read
// the low half of a double, nought for 20.
//
// kGuestWidths (core/include/ios32/guest_widths.h) is the answer read out of
// the headers the way the guest's own compiler read them: clang's @encode of
// every parameter and return as armv7 and as arm64, for every declaration of
// every selector that has any declaration the reading without a table gets
// wrong, by the class that declares it. A send asks it by the class it looks
// the method up in -- the receiver's, a metaclass for a class -- walking up
// to the first class that declares the selector, and takes the selector's own
// entry where none of them does. A selector the table does not have is read
// as it always was, by the lists above.
//
// IOS32_WIDTHS_BY_SELECTOR=1 leaves the table unread and every send to the
// lists, as before it existed.
bool widthsBySelector() {
    static const bool on = [] {
        const char* v = getenv("IOS32_WIDTHS_BY_SELECTOR");
        return v && *v && strcmp(v, "0") != 0;
    }();
    return on;
}

struct SelectorGuestWidths {
    // The selector's own answer, for a receiver none of whose classes
    // declares it.
    const GuestWidths* any = nullptr;
    // One for each class that declares it.
    std::vector<const GuestWidths*> classes;
};
// Built at load, as the lists are; see g_takes_real_double.
const std::unordered_map<std::string_view, SelectorGuestWidths> g_guest_widths = [] {
    std::unordered_map<std::string_view, SelectorGuestWidths> by;
    by.reserve(std::size(kGuestWidths));
    for (const GuestWidths& e : kGuestWidths) {
        SelectorGuestWidths& s = by[e.selector];
        if (!*e.cls) s.any = &e;
        else s.classes.push_back(&e);
    }
    return by;
}();

// The classes a framework hands out in place of the ones its headers name,
// and which descend from none of them: SpriteKit's physics is PhysicsKit's,
// and -[SKScene physicsWorld] answers a PKPhysicsWorld, a spring joint is a
// PKPhysicsJointDistance, each a subclass of NSObject or of PKPhysicsJoint
// (read off SpriteKit's runtime on macOS, where each answers -speed or
// -frequency with the SK class's encoding). Each is asked by the name it
// stands in for, after its own.
const char* standsInFor(const char* name) {
    if (strncmp(name, "PKPhysics", 9) != 0) return nullptr;
    static const char* const kStandIns[][2] = {
        {"PKPhysicsWorld", "SKPhysicsWorld"},
        {"PKPhysicsBody", "SKPhysicsBody"},
        {"PKPhysicsJoint", "SKPhysicsJoint"},
        {"PKPhysicsJointDistance", "SKPhysicsJointSpring"},
        {"PKPhysicsJointRevolute", "SKPhysicsJointPin"},
        {"PKPhysicsJointWeld", "SKPhysicsJointFixed"},
        {"PKPhysicsJointPrismatic", "SKPhysicsJointSliding"},
        {"PKPhysicsJointRope", "SKPhysicsJointLimit"},
        {"PKPhysicsContact", "SKPhysicsContact"},
    };
    for (const auto& pair : kStandIns) {
        if (strcmp(name, pair[0]) == 0) return pair[1];
    }
    return nullptr;
}

// The table's entry for a send of `sel` to an object of `cls_v` (a metaclass
// for a class method), or null where the table has none of the selector.
// Answered from the class names alone, so nothing is sent to the receiver:
// the walk stops where a metaclass's chain turns into its root class.
const GuestWidths* guestWidthsOf(const void* cls_v, const char* sel) {
    if (!sel || widthsBySelector()) return nullptr;
    const auto it = g_guest_widths.find(sel);
    if (it == g_guest_widths.end()) return nullptr;
    const SelectorGuestWidths& s = it->second;
    if (Class c = (Class)cls_v) {
        const bool meta = class_isMetaClass(c);
        for (; c && class_isMetaClass(c) == meta; c = class_getSuperclass(c)) {
            const char* name = class_getName(c);
            const char* const stands_for = standsInFor(name);
            for (const char* n : {name, stands_for}) {
                if (!n) continue;
                for (const GuestWidths* e : s.classes) {
                    if (e->meta == meta && strcmp(e->cls, n) == 0) return e;
                }
            }
        }
    }
    return s.any;
}

void skipAggregate(const char*& p);

// What may follow the `@` of an object: a block's `?`, and behind it the
// block's own types where the compiler wrote them -- `@?<v@?@"NSError">`, in
// the signature of a block that is handed a block -- or the class the object
// is declared as, in quotes. All of it is the one argument.
void skipObjectDetail(const char*& p) {
    if (*p == '"') {
        ++p;
        while (*p && *p != '"') ++p;
        if (*p) ++p;
        return;
    }
    if (*p != '?') return;
    if (*++p != '<') return;
    // A protocol's name has brackets of its own, inside its quotes.
    bool quoted = false;
    for (int depth = 0; *p; ++p) {
        if (*p == '"') quoted = !quoted;
        else if (quoted) continue;
        else if (*p == '<') ++depth;
        else if (*p == '>' && --depth == 0) { ++p; return; }
    }
}

// A struct's opening brace, as a code point for the reason kEncStruct gives.
constexpr char kEncStructOpen = 0x7B;

// Where the encoded type at `p` ends: its qualifiers, what a pointer points
// at, an aggregate's body and the frame offset after it.
const char* endOfEncodedType(const char* p) {
    while (*p && strchr("rnNoORV", *p)) ++p;
    if (*p == '^') {
        ++p;
        // A function pointer has nothing behind it to step over, but has its
        // frame offset after it, as every other type does: left there, the
        // offset was read as a type of its own and every position after a
        // `^?` was the one before it.
        if (*p == '?') {
            ++p;
            while (*p >= '0' && *p <= '9') ++p;
            return p;
        }
        return endOfEncodedType(p);
    }
    if (*p == '@') {
        ++p;
        skipObjectDetail(p);
    } else if (*p == '{' || *p == '(' || *p == '[') {
        skipAggregate(p);
    } else if (*p == 'b') {
        ++p;
        while (*p >= '0' && *p <= '9') ++p;
        return p;
    } else if (*p) {
        ++p;
    }
    while (*p >= '0' && *p <= '9') ++p;
    return p;
}

// A method encoding a type at a time -- the return, self, _cmd and each
// argument -- each without the frame offset after it.
std::vector<std::string> encodedTypes(const char* enc) {
    std::vector<std::string> out;
    for (const char* p = enc; p && *p;) {
        const char* end = endOfEncodedType(p);
        if (end == p) break;
        const char* last = end;
        while (last > p && last[-1] >= '0' && last[-1] <= '9' && *p != 'b') --last;
        out.emplace_back(p, static_cast<size_t>(last - p));
        p = end;
    }
    return out;
}

const char* withoutQualifiers(const char* t) {
    while (*t && strchr("rnNoORV", *t)) ++t;
    return t;
}

// The guest's types of a send, position by position against `enc` -- the
// encoding the send is made by -- or empty where they do not pair: a count
// that differs, or a `d` or `q` of this side's that the guest's encoding has
// as something that is neither of its two readings. An entry made from
// another declaration than the method that runs is not used for it.
std::vector<std::string> pairedGuestTypes(const char* enc, const char* guest_enc) {
    if (!guest_enc || !*guest_enc || !enc) return {};
    std::vector<std::string> host = encodedTypes(enc), guest = encodedTypes(guest_enc);
    if (host.size() != guest.size()) return {};
    for (size_t i = 0; i < host.size(); ++i) {
        const char h = *withoutQualifiers(host[i].c_str());
        const char k = *withoutQualifiers(guest[i].c_str());
        if (h == 'd' && k != 'd' && k != 'f') return {};
        if ((h == 'q' || h == 'Q') && !strchr("qQiIlL", k)) return {};
        if (h == kEncStructOpen && k != kEncStructOpen) return {};
    }
    return guest;
}
std::vector<std::string> pairedGuestTypes(const char* enc, const GuestWidths* g) {
    return g ? pairedGuestTypes(enc, g->guest) : std::vector<std::string>{};
}

bool selectorHasNamedWidths(const char* sel) {
    if (const char* real = selectorAnAliasStandsFor(sel)) sel = real;
    if (!sel) return false;
    const std::string_view name(sel);
    if (!widthsBySelector() && g_guest_widths.count(name)) return true;
    if (g_takes_real_double.count(name) || g_returns_real_double.count(name)) return true;
    const SendWidths w = sendWidths(sel, nullptr);
    return w.double_args || w.double_ret || w.ll_args || w.ll_ret || w.double_pointees;
}

uint64_t g_guest_allocs = 0;

// Outbound message trace bound, raised by IOS32_TRACE.
uint64_t traceLimit() {
    static uint64_t limit = [] {
        const char* v = getenv("IOS32_TRACE");
        return v ? strtoull(v, nullptr, 0) : 3000ull;
    }();
    return limit;
}

// Objective-C type encodings, reduced to what the marshaller needs to know.
struct ArgType {
    ffi_type* native;
    uint32_t guest_size;  // bytes the value occupies in the AAPCS32 arg area
    bool is_object;       // '@' or '#': needs handle translation
    bool is_float;
    bool ok;
    // ':' -- a SEL. The guest's selector is a pointer to a name string inside
    // its own image, which is meaningless to the native runtime; it has to be
    // registered on the way in and given a guest-side copy on the way out.
    bool is_selector = false;
    // '*' or '^' -- a raw pointer. A guest pointer is an offset into the guest
    // window, so it has to be turned into a host address before any native
    // function dereferences it. This is the same failure mode as a SEL: the
    // value looks like a pointer and is silently wrong.
    bool is_pointer = false;
    // '*' specifically: a C string, and therefore the one pointer kind that
    // can be copied into the guest when it travels the other way. A '^' has no
    // knowable length, so guessing would mean reading until some arbitrary
    // zero byte.
    bool is_cstring = false;
    // '^{Name=}' -- a pointer to a named struct with no members, which is how
    // every CoreFoundation type encodes: CGImageRef is `^{CGImage=}` and
    // CGColorRef is `^{CGColor=}`. Nothing on either side ever reads through
    // one; it is a token that comes from one framework call and goes into the
    // next, which is exactly what the handle table is for. A pointer to a
    // struct that does declare members is a real buffer and stays a pointer.
    bool is_opaque = false;
    // '@?' -- a block. It encodes as an object and is not one: what the caller
    // will do with it is load a function pointer out of it and call that, so a
    // handle is no use and the guest's own literal is not callable natively.
    // See blockFor.
    bool is_block = false;
    // '^?' -- a pointer to a function, which encodes as a pointer and is not
    // one in any sense that matters: the callee branches to it, and a guest
    // address translated into the window is ARM32 code the host cannot
    // execute. See functionFor.
    bool is_function = false;
    // Bytes behind a '^' whose target is a scalar the bridge can move between
    // the two address spaces. Zero for everything else, which travels as the
    // pointer it is. A block's `BOOL *stop` is the reason this exists.
    uint32_t pointee_size = 0;
    // A '^' whose target is one value that is eight bytes on this side and
    // four in the guest: every object and pointer, and NSInteger, NSUInteger
    // and CGFloat with them. Null for everything else. `NSError **` is the one
    // every app hits, and what makes it a defect rather than a lost value is
    // the write's width -- see the '^' argument in msgSend. A `^d` the
    // selector declares as a pointer to a real double is not one, and a send
    // takes it off again; see keepRealDoublePointee.
    ffi_type* pointee = nullptr;
    bool pointee_object = false;
    // That `^d`: a pointer to a real double, handed over as the guest's
    // address. Eight bytes must be mapped behind it, or it goes over as nil;
    // see keepRealDoublePointee.
    bool pointee_real_double = false;
    // And a `^q` or `^Q` the guest declares as a pointer to a real long long
    // -- -[NSScanner scanLongLong:], -[NSFileHandle getOffset:error:] -- the
    // same way: eight bytes on both sides, laid out alike, so the guest's
    // own. See takeGuestWidth.
    bool pointee_real_long_long = false;
    // A '^' at a struct whose fields change width between the two sides --
    // NSRange's two NSUIntegers, CGPoint's two CGFloats -- spelled as the
    // struct's own encoding. Empty for every other pointer. The callee reads
    // and writes the whole struct through it, so it has to be bounced
    // through the other side's layout both ways; see the '^' argument in
    // msgSend and in trampolineCall.
    std::string pointee_struct;
    // The same struct as the guest's own encoding spells it, where the table
    // by class has the send: `{?=iiif}` beside this side's `{?=qqqd}`. Its
    // fields' widths are the guest's; see takeGuestLayout.
    std::string pointee_guest_struct;
    // '[4i]' as a method's argument: an array parameter, which C passes as a
    // pointer to its first element whatever the encoding spells. It travels
    // as a '^' does, and `pointee_struct` holds the array's own encoding --
    // which does say how long it is. See parseType.
    bool is_array = false;
    // 'B' -- a bool, which holds 0 or 1 on this side and nothing else. A
    // guest's BOOL is a byte that is YES when it is not zero; see
    // guestBoolAsThisSides for what a trampoline's return does about it.
    bool is_bool = false;
};

// Advances `p` past one encoded type and describes it. Qualifiers (r, n, o, N,
// R, V) and the trailing frame offsets that method_getTypeEncoding emits are
// skipped here rather than by the caller.
// Steps over a struct, union or array body, nesting included. Stopping short
// leaves the cursor inside the body, and every argument after it misparses.
void skipAggregate(const char*& p) {
    int depth = 0;
    while (*p) {
        if (*p == '{' || *p == '(' || *p == '[') ++depth;
        else if (*p == '}' || *p == ')' || *p == ']') {
            if (--depth == 0) { ++p; return; }
        }
        ++p;
    }
}

// A pointer to a named struct that declares no members, which is how every
// CoreFoundation type encodes and how nothing else does: a struct the guest
// or a framework really lays out carries its fields between the braces.
bool opaqueStructPointer(const char* p) {
    while (*p == 'r' || *p == 'n' || *p == 'o' || *p == 'N' || *p == 'O' ||
           *p == 'R' || *p == 'V') {
        ++p;
    }
    if (*p++ != '^' || *p++ != '{') return false;
    while (*p && *p != '=' && *p != '}') ++p;
    return *p == '=' && p[1] == '}';
}

// Width of a '^' target that means the same thing in both address spaces, and
// which can therefore be carried across rather than left behind. An out
// parameter -- `BOOL *stop` above all -- is only useful if the callee's write
// arrives back at the caller, and a value this narrow can be copied both ways
// around the call. Nothing wider qualifies: a pointer or an object inside the
// buffer would need translating too, and a length that is not in the encoding
// cannot be guessed.
uint32_t scalarPointeeSize(char c) {
    switch (c) {
        case 'c': case 'C': case 'B': return 1;
        case 's': case 'S': return 2;
        case 'i': case 'I': case 'f': return 4;
        default: return 0;
    }
}

// The qualifier a `d`, a `q` or a `Q` has in the signatures this side makes for
// the guest, where the guest's is eight bytes too: a double or a long long, not
// a CGFloat or an NSInteger. It is `byref`'s, which no number is declared with,
// and Foundation steps over it. See ObjCBridge::signatureTheGuestReads.
constexpr char kWholeMark = 'R';

ArgType parseType(const char*& p) {
    bool whole = false;
    while (*p == 'r' || *p == 'n' || *p == 'o' || *p == 'N' || *p == 'O' ||
           *p == 'R' || *p == 'V') {
        whole = whole || *p == kWholeMark;
        ++p;
    }
    whole = whole && (*p == 'd' || *p == 'q' || *p == 'Q');
    ArgType t{nullptr, 4, false, false, true, false, false, false};
    switch (*p) {
        case 'c': t.native = &ffi_type_schar; ++p; break;
        case 'C': t.native = &ffi_type_uchar; ++p; break;
        case 's': t.native = &ffi_type_sshort; ++p; break;
        case 'S': t.native = &ffi_type_ushort; ++p; break;
        case 'i': t.native = &ffi_type_sint; ++p; break;
        case 'I': t.native = &ffi_type_uint; ++p; break;
        case 'B': t.native = &ffi_type_uchar; t.is_bool = true; ++p; break;
        // NSInteger is `l`/`q` depending on the platform that produced the
        // encoding. The host is 64-bit so `l` is 8 bytes natively, but only 4
        // in the guest -- this asymmetry is exactly what the marshaller exists
        // for.
        case 'l': t.native = &ffi_type_sint64; ++p; break;
        case 'L': t.native = &ffi_type_uint64; ++p; break;
        // On LP64 `NSInteger` and `NSUInteger` encode as q/Q, and so does a
        // genuine long long. The first two are four bytes in the guest and are
        // overwhelmingly the common case, so that is the default; a real 64-bit
        // parameter is named explicitly (see kLongLongSelectors). Getting this
        // wrong reads one argument as two and shifts everything after it.
        case 'q': t.native = &ffi_type_sint64; ++p; break;
        case 'Q': t.native = &ffi_type_uint64; ++p; break;
        case 'f': t.native = &ffi_type_float; t.is_float = true; ++p; break;
        // A native `d` is a double, but on the guest side it is far more often
        // a CGFloat -- which is `float` there, four bytes and one register.
        // The encoding cannot tell the two apart, so the common case is the
        // default and genuine doubles are named explicitly (see kDoubleSelectors).
        case 'd': t.native = &ffi_type_double; t.guest_size = 4; t.is_float = true; ++p; break;
        // `long double`, which is a double on both sides -- eight bytes on
        // armv7 and on arm64 alike -- and never a CGFloat: two words in the
        // guest, r0 and r1 when it is returned.
        case 'D': t.native = &ffi_type_double; t.guest_size = 8; t.is_float = true; ++p; break;
        case 'v': t.native = &ffi_type_void; t.guest_size = 0; ++p; break;
        // An array parameter. `- (void)use:(int[4])v` is declared with an
        // array and takes a pointer: the compiler writes `[4i]` in the
        // encoding, counts four bytes for it in the frame, and loads the
        // argument as an address. So it is a pointer here too, and the
        // encoding is kept for what a pointer's never says -- how much is
        // behind it. Nothing returns an array; see parseReturnType.
        case '[': {
            const char* from = p;
            skipAggregate(p);
            t.native = &ffi_type_pointer;
            t.is_pointer = true;
            t.is_array = true;
            t.pointee_struct.assign(from, static_cast<size_t>(p - from));
            break;
        }
        case '*':
            t.native = &ffi_type_pointer;
            t.is_pointer = true;
            t.is_cstring = true;
            ++p;
            break;
        case ':': t.native = &ffi_type_pointer; t.is_selector = true; ++p; break;
        case '^':
            t.native = &ffi_type_pointer;
            t.is_opaque = opaqueStructPointer(p);
            t.is_pointer = !t.is_opaque;
            ++p;
            // A function pointer. Nothing is pointed at that can be stepped
            // over as a type, and `?` is not one on its own -- left where it
            // is, the next round of this loop reads it as the argument after
            // this one and refuses the whole encoding. That is what
            // sortUsingFunction:context: did, and a guest that sorts that way
            // while it builds a screen never builds it.
            if (*p == '?') {
                t.is_pointer = false;
                t.is_function = true;
                ++p;
                break;
            }
            // What is pointed at does not affect how the pointer travels, but
            // it does have to be stepped over -- `^{CloudTexture=i[2I]...}` is
            // one argument, not a struct the caller failed to understand.
            if (*p == '{' || *p == '(' || *p == '[') {
                const char* from = p;
                skipAggregate(p);
                if (*from == '{' && !t.is_opaque)
                    t.pointee_struct.assign(from, static_cast<size_t>(p - from));
            } else if (*p) {
                t.pointee_size = scalarPointeeSize(*p);
                ArgType to = parseType(p);
                // `^d` included, read as the CGFloat * it usually is: the
                // encoding cannot say, and only a send knows its selector.
                if (to.ok && to.native && to.native->size == 8 && to.guest_size == 4) {
                    t.pointee = to.native;
                    t.pointee_object = to.is_object;
                }
            }
            break;
        case '@':
            t.native = &ffi_type_pointer;
            t.is_object = true;
            ++p;
            t.is_block = *p == '?';
            // `@"NSError"` -- the class the object is declared as. The runtime
            // strips these from method encodings and the compiler leaves them
            // in a block's, so this is the form the guest's own blocks arrive
            // in. Both quotes have to go: stopping on the opening one left the
            // cursor at `NSError"`, where the next round read `N` as the inout
            // qualifier, `S` as an unsigned short and `E` as nothing at all --
            // and refused the whole signature. A guest may hand Foundation a
            // `void(^)(NSError *)`, and a block with no trampoline is a branch
            // into a wrapper that was never built. A block's own types, in
            // brackets behind its `?`, are refused the same way when they
            // stay.
            skipObjectDetail(p);
            break;
        case '#': t.native = &ffi_type_pointer; t.is_object = true; ++p; break;
        default:
            // A struct, union or array is not a single value and cannot be
            // described by one ArgType, so callers spot the bracket themselves
            // and flatten it; anything else is not marshalled at all.
            t.ok = false;
            break;
    }
    if (whole) t.guest_size = 8;
    while (*p >= '0' && *p <= '9') ++p;  // frame offset
    return t;
}

// Whether one encoded type is "integer-like", which is the word iOS's armv7
// convention (APCS) uses for the small aggregates it returns in r0: nothing
// in it that can be addressed but at offset zero, and no floating point. A
// struct of four bytes or fewer that is not comes back through a pointer the
// caller passes ahead of the arguments, exactly as a wide one does.
//
// The rule is the compiler's own, read off clang's (ARMABIInfo's
// isIntegerLikeType) and checked against what clang -target armv7-apple-ios5
// emits for each shape below. An integer or a pointer is; a float or a double
// is not, alone or inside anything; an array is not, even of one. A struct is
// if each member is and no member follows another -- bitfields aside, which
// cannot be addressed: any number may come first or follow one member, but a
// member after a bitfield is at an offset of its own. A union is if every
// member is. So `{?=i}`, `{?=S}`, `{?={?=i}}`, `{?=b1b1b1}`, `{?=cb1}` and
// `(?=ic)` are returned in r0, and `{?=SS}`, `{?=CC}`, `{?=sc}`, `{?=f}`,
// `{?=[4c]}`, `{?=b1c}`, `(?=if)` and `(?={?=ss}i)` are not.
//
// One difference from that compiler is left as it was: it does not count an
// object pointer inside a struct as a pointer, so its `{?=@}` is returned
// through memory, where gcc -- which built everything up to iOS 4 -- returns
// it in r0. Here it is r0.
//
// Advances `p` over the type either way.
bool integerLikeType(const char*& p) {
    while (*p && strchr("rnNoORV", *p)) ++p;
    if (*p == '[') {
        skipAggregate(p);
        return false;
    }
    if (*p == '{' || *p == '(') {
        const bool is_union = *p == '(';
        const char close = is_union ? ')' : '}';
        ++p;
        while (*p && *p != '=' && *p != close) ++p;
        if (*p != '=') {
            if (*p == close) ++p;
            return true;  // no members: nothing to address
        }
        ++p;
        bool like = true, had = false;
        while (*p && *p != close) {
            if (*p == 'b') {
                ++p;
                while (*p >= '0' && *p <= '9') ++p;
                if (!is_union) had = true;
                continue;
            }
            // Walked to the end whatever is found, for the cursor's sake.
            if (!integerLikeType(p)) like = false;
            if (!is_union) {
                if (had) like = false;
                had = true;
            }
        }
        if (*p == close) ++p;
        return like;
    }
    const char kind = *p;
    if (!kind) return false;
    const char* const before = p;
    const bool known = parseType(p).ok;  // steps over what a pointer points at
    if (!known) {
        if (p == before) ++p;
        return false;
    }
    return kind != 'f' && kind != 'd' && kind != 'D';
}

// Whether a guest function returns an aggregate of `guest_size` bytes through
// a pointer in r0 rather than in r0 itself. `enc` is the aggregate's encoding.
bool returnedThroughPointer(const char* enc, uint32_t guest_size) {
    if (guest_size > 4) return true;
    if (guest_size == 0) return false;
    return !integerLikeType(enc);
}

// A return type. An array is an argument only: C has no function that returns
// one, so an encoding that starts with a bracket is not a method's.
ArgType parseReturnType(const char*& p) {
    ArgType t = parseType(p);
    if (t.is_array) t.ok = false;
    return t;
}

// The character an Objective-C type encoding starts a struct with, written as
// its code point.
//
// Not as a character literal, and the reason is the suite rather than taste:
// check_msgsend_gate finds where msgSend's special-case gate ends by counting
// braces line by line, and a brace inside a literal is one it counts. The one
// arm that needed this test is in msgSend, so it would have moved the end of
// the gate and taken the arms after it out of the count.
constexpr char kEncStruct = 0x7B;

// The two halves of one conversion: what a '^' points at when that is one
// value of eight bytes here and four in the guest. See ArgType::pointee and
// the '^' argument in msgSend, which is the only caller.
uint64_t widenPointee(ObjCBridge& b, const ArgType& t, uint32_t word) {
    if (t.pointee_object) return reinterpret_cast<uint64_t>(b.slotObject(word));
    if (t.pointee == &ffi_type_double) {
        float f;
        memcpy(&f, &word, 4);
        double d = f;
        uint64_t bits;
        memcpy(&bits, &d, 8);
        return bits;
    }
    // Signed, because an NSInteger the guest is handing in is as likely to be
    // negative as not and the top half is the callee's whole reading of it.
    if (t.pointee == &ffi_type_sint64) {
        return static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(word)));
    }
    // Some other pointer. Narrowed on the way back as a returned pointer is
    // (narrowPointer); the guest can pass it on and not read through it.
    return word;
}

// A pointer of this side's as the word the guest is handed for it. An address
// in the window is a word of the guest's own widened on the way out -- the
// '^' argument in msgSend hands the callee base + word, and +valueWithPointer:
// keeps exactly that -- so the guest is given the word back: its distance
// from the base (GuestMemory::holds). Anything else keeps its low 32 bits, as
// every pointer here always did: a word the guest gave that was never
// widened, a token's, or a host address the guest can pass on and not read
// through. The callers ask for a token's handle first where one may come
// back. Cut to its low half, a window address was the guest's word only
// where the base's low half is zero; see IOS32_GUEST_MEMORY_SKEW.
uint32_t narrowPointer(const GuestMemory& m, uint64_t v) {
    const void* p = reinterpret_cast<const void*>(static_cast<uintptr_t>(v));
    return m.holds(p) ? m.guestAddressOf(p) : static_cast<uint32_t>(v);
}

uint32_t narrowPointee(ObjCBridge& b, const ArgType& t, uint64_t v) {
    // The cell is guest memory, so the callee may be the guest: a send that
    // native code routes back -- a KVO subclass of a guest class is a host
    // class, and its methods are trampolines -- hands the guest method the
    // cell's guest address, and it writes four bytes of its own there. What
    // comes back is then a word in the guest's terms, a handle or the address
    // of an object of its own, and no host object is ever below 4 GiB. Made a
    // handle *for*, it was filed as a host object: a guest's errors came back
    // as handles of handles and of guest addresses, and the launcher died in
    // object_getClass sending one on.
    if (t.pointee_object && v < (1ull << 32)) return static_cast<uint32_t>(v);
    if (t.pointee_object) return b.handleFor(reinterpret_cast<void*>(v));
    if (t.pointee == &ffi_type_double) {
        double d;
        memcpy(&d, &v, 8);
        float f = static_cast<float>(d);
        uint32_t bits;
        memcpy(&bits, &f, 4);
        return bits;
    }
    // A `void **` and its kin: what the callee wrote, or the word the cell
    // was filled with if it wrote nothing (see widenPointee). An NSInteger
    // is a number, and only cut.
    if (t.pointee == &ffi_type_pointer) return narrowPointer(b.memory(), v);
    return static_cast<uint32_t>(v);
}

// A '^' argument carried through a cell of this side's width: the guest's own
// slot, the cell, and what the cell was given to hold.
struct OutCell {
    uint32_t slot = 0, cell = 0;
    uint64_t was = 0;
};

// An out parameter the guest cannot itself write, which goes over as nil. A
// device's call that succeeds never touches it, and a guest that does not want
// the answer passes whatever its register held. A log writer gives
// -writeToFile:atomically:encoding:error: an `error:` of 0xffff0100, which is
// not mapped: reading what it pointed at, to widen it, took the launcher down.
bool outSlotUnusable(const GuestMemory& m, const ArgType& t, uint32_t g) {
    return t.pointee && g && (m.regionEnd(g) < static_cast<uint64_t>(g) + 4 || !m.isWritable(g));
}

OutCell lendOutCell(ObjCBridge& b, const ArgType& t, uint32_t slot, uint32_t cell) {
    const OutCell out{slot, cell, widenPointee(b, t, b.memory().read<uint32_t>(slot))};
    b.memory().write<uint64_t>(cell, out.was);
    b.lendWideArgSlot(cell, slot);
    return out;
}

// What the callee wrote into the cell, in the guest's own width, in the slot
// the guest passed -- and nothing where it wrote nothing. An iPhone 5's calls
// leave the slot alone when they succeed, but for the few that write nil
// (devprobe's fw.out), and a guest gets away with a slot it never meant: the
// value of an error variable for its address, which was the count of
// references an object of the guest's kept, written over with nil by a file
// saved without fault, and the object freed under everything that drew it.
void takeOutCellBack(ObjCBridge& b, const ArgType& t, const OutCell& out) {
    GuestMemory& memory = b.memory();
    b.lendWideArgSlot(out.cell, 0);
    const uint64_t now = memory.read<uint64_t>(out.cell);
    if (now == out.was) return;
    const uint32_t word = narrowPointee(b, t, now);
    // Not where the guest cannot write: a guest that hands over a pointer into
    // its own __text had the word copied into a read-only page from bridge
    // code, which took the launcher down from a timer.
    if (word == memory.read<uint32_t>(out.slot) || !memory.isWritable(out.slot)) return;
    memory.write<uint32_t>(out.slot, word);
}

// A `^d` the send's selector declares as a pointer to a real double -- the
// argument at `index`, self 0 and _cmd 1 -- is the guest's own eight bytes,
// laid out as this side's: it goes over as the guest's address, and the callee
// reads and writes the double there whole, a buffer of them included. Neither
// cell nor narrowing, which is what parseType made of it and what a CGFloat *
// still has. See selectorRealDoublePointees.
//
// Marked, because the cell was also where a pointer the guest cannot write
// through became nil, and a host write through a guest address that is not
// mapped lands in memory that is not the guest's, or ends the host where
// there is none. Both paths hand over nil instead where fewer than
// eight bytes are mapped at the address: realDoublePointeeUnmapped. Mapped is
// enough, and writable is not asked: the table does not say which arguments
// are written, and a `const double *` -- an array of times handed to Model
// I/O -- may be read from a read-only page.
void keepRealDoublePointee(ArgType& t, const SendWidths& w, size_t index) {
    if (t.pointee == &ffi_type_double && index >= 2 && index - 2 < 32 &&
        (w.double_pointees >> (index - 2) & 1u)) {
        t.pointee = nullptr;
        t.pointee_real_double = true;
    }
}

// Whether a pointer to a real double -- or a real long long -- the guest
// passed has fewer than its eight bytes mapped behind it, and so goes over as
// nil. See keepRealDoublePointee.
bool realDoublePointeeUnmapped(const GuestMemory& m, const ArgType& t, uint32_t g) {
    return (t.pointee_real_double || t.pointee_real_long_long) && g &&
           m.regionEnd(g) < static_cast<uint64_t>(g) + 8;
}

// One argument or the return as the guest's own encoding has it at that
// position, from the table by class: `t` was read from this side's encoding,
// `guest` is the same position's type in the guest's. A `d` is eight bytes
// where the guest has a `d` and the CGFloat's four where it has an `f`; a
// `q` or `Q` eight where the guest has one and the NSInteger's four where it
// has an `i` or an `l`. A pointer to either is the guest's own address where
// the guest's is the eight-byte one -- the cell, and the narrowing back
// through it, is for a CGFloat * and an NSInteger * -- and a pointer to a
// struct is read and written in the guest's layout of it. Everything else is
// as `t` already has it: an object, a selector, a block and an enum are the
// same thing either side of the letter.
void takeGuestWidth(ArgType& t, const std::string& guest) {
    const char* g = withoutQualifiers(guest.c_str());
    if (t.native == &ffi_type_double && !t.is_pointer) {
        if (*g == 'd') t.guest_size = 8;
        else if (*g == 'f') t.guest_size = 4;
        return;
    }
    if ((t.native == &ffi_type_sint64 || t.native == &ffi_type_uint64) && !t.is_pointer) {
        t.guest_size = (*g == 'q' || *g == 'Q') ? 8 : 4;
        return;
    }
    if (!t.is_pointer || *g != '^') return;
    const char* to = withoutQualifiers(g + 1);
    if (t.pointee == &ffi_type_double) {
        t.pointee_real_double = *to == 'd';
        if (t.pointee_real_double) t.pointee = nullptr;
    } else if (t.pointee == &ffi_type_sint64 || t.pointee == &ffi_type_uint64) {
        t.pointee_real_long_long = *to == 'q' || *to == 'Q';
        if (t.pointee_real_long_long) t.pointee = nullptr;
    } else if (!t.pointee_struct.empty() && *to == kEncStructOpen) {
        t.pointee_guest_struct = to;
    }
}

// ---- struct and float marshalling ---------------------------------------

// Geometry structs are the reason this exists: CGFloat is `float` in a 32-bit
// guest and `double` natively, so CGRect is 16 bytes on one side and 32 on the
// other. The narrowing only applies inside these types -- a genuine `double`
// field in some other struct keeps its width.
bool isCGFloatStruct(const std::string& name) {
    // Read out of the SDK rather than remembered: a struct qualifies when
    // every `double` field in it is written CGFloat, which is a question only
    // the headers can answer. The list this replaced had twelve names and was
    // missing CATransform3D -- sixteen CGFloats, and every -[CALayer
    // setTransform:] from a guest was reading a 64-byte matrix as 128.
    // CLLocationCoordinate2D is the other side of the same question and is
    // deliberately absent: its `d` fields are real doubles.
    static const std::unordered_set<std::string_view> kGenerated(
        std::begin(kCGFloatStructs), std::end(kCGFloatStructs));
    if (kGenerated.count(name)) return true;
    // The supplement is aliases and containers, neither of which the scan can
    // produce: a struct whose own fields are other structs has no `double` in
    // it to classify, and the leading-underscore spellings are what some SDK
    // versions put in an encoding.
    static const char* kNames[] = {
        "CGRect", "_CGRect", "_CGPoint", "_CGSize", "CGFloat",
    };
    for (const char* n : kNames) {
        if (name == n) return true;
    }
    return false;
}

struct Field {
    char kind;
    uint32_t native_size;
    uint32_t guest_size;
};

uint32_t align_to(uint32_t off, uint32_t a) { return (off + a - 1) & ~(a - 1); }

// Where a field sits in the guest. iOS's armv7 ABI is APCS, not AAPCS: a double
// or a 64-bit integer inside a struct is four-byte aligned, and so is the
// struct holding it. Aligned to its own width here, comScore's
// {CSTimer=@:@cdc@@} came out forty bytes where the guest's compiler gave it
// thirty-six, with the frame's saved registers right behind them -- so the four
// bytes more that -getValue: wrote landed on a saved r8. (The struct stat shim
// lays out its 64-bit members the same way, for the same reason.)
uint32_t guestAlign(const Field& f) { return f.guest_size < 4 ? f.guest_size : 4u; }

// What a flattened run of fields occupies, in one address space's widths. Both
// spaces have to be asked separately: a CGFloat field is four bytes in the
// guest and eight here, so the same members can be the widest of a union on
// one side and not on the other.
struct Extent {
    uint32_t size;
    uint32_t align;
};

Extent extentOf(const std::vector<Field>& fields, bool guest) {
    uint32_t off = 0, a = 1;
    for (const Field& f : fields) {
        const uint32_t w = guest ? f.guest_size : f.native_size;
        const uint32_t al = guest ? guestAlign(f) : w;
        off = align_to(off, al) + w;
        if (al > a) a = al;
    }
    return {align_to(off, a), a};
}

// Which register file a flattened aggregate travels in on arm64. A small
// aggregate of nothing but one floating-point type is *homogeneous* and rides
// in the SIMD registers; anything else of the same size rides in the core
// ones. Nothing calls this to decide how to pass a value -- libffi works that
// out from the element list -- it exists so that two descriptions of the same
// union can be compared, because a union described by the wrong member lands
// in the wrong register file and nothing anywhere reports it.
enum class RegFile { Empty, Core, Float, Double };

RegFile regFileOf(const std::vector<Field>& fields) {
    RegFile r = RegFile::Empty;
    for (const Field& f : fields) {
        RegFile k = f.kind == 'f'   ? RegFile::Float
                    : f.kind == 'd' ? RegFile::Double
                                    : RegFile::Core;
        if (r == RegFile::Empty) r = k;
        else if (r != k) return RegFile::Core;  // mixed, so not homogeneous
    }
    return r;
}

// An aggregate with more fields than this is not a parameter anybody passes by
// value, and the encoding claiming it is came out of a guest binary, which is
// only as trustworthy as the binary. Each field costs an entry in the libffi
// element list and a copy in each direction. `[8c]` in sockaddr_in is the real
// shape of these.
constexpr size_t kMaxAggregateFields = 1024;

// Flattens an aggregate encoding into its scalar fields, recording the width
// each side expects.
//
// Structs, unions and arrays all reduce to the same list, and deliberately so:
// what both ABIs want to know is which scalars travel in what order, and a
// pair of floats is that answer whether the encoding wrote it `ff`, `[2f]` or
// a union of the two. A guest's own Vector2D can be `union { struct { float x,
// y; }; float v[2]; }`, which encodes as `{Vector2D=(?={?=ff}[2f])}`; such a
// type is in the signature of every method that takes a position, and until this understood
// unions those methods got no trampoline, which is to say native code could not
// call them at all.
//
// Returns false for an aggregate wider than the bound above, for a bitfield
// the two sides lay out differently (see flattenBitfields), and for a union
// whose members disagree about where the value travels -- see flattenUnion,
// which is the case worth refusing rather than guessing at.
bool flattenStruct(const char*& p, std::vector<Field>& out, bool cgfloat_ctx);
bool flattenBitfields(const char*& p, std::vector<Field>& out, bool run);

// Where the next field would start, in one address space's widths, before
// any rounding up to the aggregate's own alignment.
uint32_t endOf(const std::vector<Field>& fields, bool guest) {
    uint32_t off = 0;
    for (const Field& f : fields) {
        const uint32_t w = guest ? f.guest_size : f.native_size;
        off = align_to(off, guest ? guestAlign(f) : w) + w;
    }
    return off;
}

// A run of bitfields -- `b8b4b1b1b18` -- as the bytes it occupies.
//
// iOS's armv7 ABI is APCS, and there a bitfield's declared type has no say in
// where it goes: each takes the next bits, the run is as many bytes as its
// bits need, and its alignment is a byte's. `struct { unsigned a:1, b:1,
// c:1; }` is one byte, returned in r0; NSDecimal's thirty-two bits of
// exponent, length and flags are four bytes ahead of its mantissa, twenty in
// all. The bits of each byte are the same bits on both sides, so the run
// crosses as bytes: `C` fields, which also keeps a small one in the core
// registers on arm64, where the host's own compiler puts it.
//
// Refused where the two sides cannot agree byte for byte. A zero width
// (`int : 0`) aligns what follows, to a word in the guest. And on arm64 a
// bitfield does not straddle a unit of its declared type: `unsigned a:20,
// b:20` is five bytes in the guest and eight here, b moved up to bit 32. The
// encoding does not carry the declared type, so the unit is taken to be the
// usual one, an int's -- a run that would cross a multiple of thirty-two bits
// from the start of its aggregate, on either side, is not carried. (One
// declared with a narrower type that crosses a byte of its own is not seen by
// this, and none has been met.)
//
// `run` is false for a union's member, which is one bitfield: the next is
// laid over it, not after it.
bool flattenBitfields(const char*& p, std::vector<Field>& out, bool run) {
    uint32_t guest_bit = endOf(out, true) * 8, native_bit = endOf(out, false) * 8;
    uint32_t bits = 0;
    while (*p == 'b' && (run || bits == 0)) {
        ++p;
        if (*p < '0' || *p > '9') return false;
        uint32_t n = 0;
        while (*p >= '0' && *p <= '9') {
            n = n * 10 + static_cast<uint32_t>(*p++ - '0');
            if (n > 64) return false;
        }
        if (n == 0) return false;
        if ((guest_bit + bits) % 32 + n > 32 || (native_bit + bits) % 32 + n > 32) return false;
        bits += n;
    }
    const uint32_t bytes = (bits + 7) / 8;
    if (out.size() + bytes > kMaxAggregateFields) return false;
    for (uint32_t i = 0; i < bytes; ++i) out.push_back({'C', 1, 1});
    return true;
}

// One encoded member, appended to `out`. A struct's member, a union's member
// and an array's element are the same thing in three places, so they are the
// same code in one.
bool flattenMember(const char*& p, std::vector<Field>& out, bool cg) {
    if (*p == '{' || *p == '(' || *p == '[') return flattenStruct(p, out, cg);
    const bool whole = *p == kWholeMark && p[1] && strchr("dqQ", p[1]);
    if (whole) ++p;
    char k = *p++;
    switch (k) {
        case 'c': case 'C': out.push_back({k, 1, 1}); break;
        case 's': case 'S': out.push_back({k, 2, 2}); break;
        case 'i': case 'I': case 'f': out.push_back({k, 4, 4}); break;
        // Inside a struct, `q`/`Q` is NSInteger/NSUInteger just as `l`/`L`
        // is -- NSRange encodes as {_NSRange=QQ} and is two guest words,
        // not four. A genuinely 64-bit struct field would need naming, the
        // same way a 64-bit argument does.
        case 'q': case 'Q': case 'l': case 'L': out.push_back({k, 8, whole ? 8u : 4u}); break;
        case 'd': out.push_back({k, 8, cg && !whole ? 4u : 8u}); break;
        // A long double is a double on both sides, never a CGFloat.
        case 'D': out.push_back({'d', 8, 8}); break;
        // A bitfield on its own -- a union's member, since a struct's are
        // taken a run at a time by flattenStruct.
        case 'b': --p; return flattenBitfields(p, out, /*run=*/false);
        // A selector is a pointer on both sides as well: the guest's is the
        // address of its name. comScore keeps one in {CSTimer=@:@cdc@@}, and
        // without this the whole struct could not be laid out, so its NSValue
        // crossed at the host's width.
        case '@': case '#': case '*': case ':': out.push_back({k, 8, 4}); break;
        case '^':
            // A pointer field travels as a pointer whatever it points at, but
            // the target still has to be stepped over, and stepping over it is
            // exactly what parseType's '^' already does -- including `^?`,
            // `^^i`, `^@"NSString"` and a pointer to an aggregate, each of
            // which stopped this loop in a different wrong place when it had
            // its own copy of the walk.
            --p;
            if (!parseType(p).ok) return false;
            out.push_back({'^', 8, 4});
            return true;  // parseType has already eaten any trailing digits
        case 'B': out.push_back({k, 1, 1}); break;
        default: return false;
    }
    while (*p >= '0' && *p <= '9') ++p;
    return true;
}

// `[N T]` -- N of T, one after another. The count is the whole of it: read as
// a single field, the `[8c]` at the end of `{sockaddr_in=CCS{in_addr=I}[8c]}`
// leaves the struct seven bytes short and every argument after it misplaced.
bool flattenArray(const char*& p, std::vector<Field>& out, bool cg) {
    ++p;  // '['
    if (*p < '0' || *p > '9') return false;
    uint32_t n = 0;
    while (*p >= '0' && *p <= '9') {
        n = n * 10 + static_cast<uint32_t>(*p++ - '0');
        // Bounded here as well as below, so that a count long enough to wrap
        // around cannot come back out the far side as a small one.
        if (n > kMaxAggregateFields) return false;
    }
    // Parsed once and repeated. Parsing it N times would give the same answer
    // and let a four-character encoding cost whatever N says.
    std::vector<Field> elem;
    if (!flattenMember(p, elem, cg)) return false;
    if (*p != ']') return false;
    ++p;
    if (elem.empty()) return true;  // an array of something with no members
    if (static_cast<uint64_t>(n) * elem.size() + out.size() > kMaxAggregateFields) {
        return false;
    }
    for (uint32_t i = 0; i < n; ++i) out.insert(out.end(), elem.begin(), elem.end());
    return true;
}

// `(Name=members)` -- every member laid over every other. The union is as wide
// as its widest member and as strictly aligned as its strictest, so for
// passing purposes it *is* one of them: whichever is both at once. Vector2D's
// two members are two floats each however they are spelled, so either
// describes it, and describing it at all is what gets a method taking one a
// trampoline.
//
// The refusal is the point of the rest. On arm64 an aggregate of nothing but
// `float` rides in the SIMD registers and one of the same size holding
// anything else rides in the core ones, so `union { int i; float f; }`
// described by the wrong member arrives in the wrong register file -- no
// crash, no diagnostic, just a value that is not the one that was sent. Same
// for a member that is widest but not the most aligned: `union { long long q;
// int i[2]; }` is eight-aligned in the guest through `q` and four through
// `i`, and neither member describes both. A refused encoding prints a method
// name somebody can act on; a wrongly marshalled one prints nothing.
bool flattenUnion(const char*& p, std::vector<Field>& out, bool cg) {
    struct Member {
        std::vector<Field> fields;
        Extent guest, native;
    };
    std::vector<Member> members;
    RegFile file = RegFile::Empty;
    while (*p && *p != ')') {
        Member m;
        if (!flattenMember(p, m.fields, cg)) return false;
        RegFile f = regFileOf(m.fields);
        if (f != RegFile::Empty) {
            if (file == RegFile::Empty) file = f;
            else if (file != f) return false;
        }
        m.guest = extentOf(m.fields, true);
        m.native = extentOf(m.fields, false);
        members.push_back(std::move(m));
    }
    if (*p == ')') ++p;
    if (members.empty()) return true;

    Extent max_guest{0, 0}, max_native{0, 0};
    for (const Member& m : members) {
        max_guest = {std::max(max_guest.size, m.guest.size),
                     std::max(max_guest.align, m.guest.align)};
        max_native = {std::max(max_native.size, m.native.size),
                      std::max(max_native.align, m.native.align)};
    }
    for (const Member& m : members) {
        if (m.guest.size != max_guest.size || m.guest.align != max_guest.align ||
            m.native.size != max_native.size || m.native.align != max_native.align) {
            continue;
        }
        if (out.size() + m.fields.size() > kMaxAggregateFields) return false;
        out.insert(out.end(), m.fields.begin(), m.fields.end());
        return true;
    }
    return false;  // no single member is the whole union's size and alignment
}

bool flattenStruct(const char*& p, std::vector<Field>& out, bool cgfloat_ctx) {
    if (*p == '[') return flattenArray(p, out, cgfloat_ctx);
    // Callers reach this with a brace, or with a parenthesis for a union a
    // method takes or returns by value; no C function takes an array at all
    // (an array parameter is a pointer; see parseType), so a bracket turns up
    // only nested.
    const bool is_union = *p == '(';
    if (!is_union && *p != '{') return false;
    const char close = is_union ? ')' : '}';
    ++p;
    std::string name;
    while (*p && *p != '=' && *p != close) name.push_back(*p++);
    bool cg = cgfloat_ctx || isCGFloatStruct(name);
    if (*p == close) { ++p; return true; }  // opaque, no fields
    if (*p != '=') return false;
    ++p;

    if (is_union) return flattenUnion(p, out, cg);
    // CMTime, whose value and epoch are int64_t in the guest as here -- the
    // "genuinely 64-bit struct field" flattenMember says needs naming. It is
    // an anonymous struct, so its encoding names nothing, and what names it
    // is its shape: {?=qiIq}, which nothing else in the SDK has. Read as
    // NSIntegers it was four words where the guest passes six, so the flags
    // landed in the timescale's place: Everyplay's -startSessionAtSourceTime:
    // raised CMTIME_IS_NUMERIC on every frame the game drew, and every
    // CMTimeRange and CMTimeMapping is two and four of these.
    if ((name == "?" || name == "CMTime") && strncmp(p, "qiIq}", 5) == 0) {
        out.push_back({'q', 8, 8});
        out.push_back({'i', 4, 4});
        out.push_back({'I', 4, 4});
        out.push_back({'q', 8, 8});
        p += 5;
        return true;
    }
    while (*p && *p != '}') {
        // A run of bitfields is taken whole: they share their bytes.
        if (*p == 'b' ? !flattenBitfields(p, out, /*run=*/true) : !flattenMember(p, out, cg))
            return false;
        if (out.size() > kMaxAggregateFields) return false;
    }
    if (*p == '}') ++p;
    return true;
}

// The widths of a struct's fields in the guest's own encoding of it, in the
// order flattenStruct lists this side's: `q`, `Q` and `d` eight bytes, `l`,
// `L`, `f`, an object and a pointer four. False for a union and a bitfield,
// which flattenStruct lays out by rules of its own, and for what it does not
// take either.
bool guestFieldWidths(const char*& p, std::vector<uint32_t>& out) {
    if (out.size() > kMaxAggregateFields) return false;
    if (*p == '[') {
        ++p;
        uint32_t n = 0;
        while (*p >= '0' && *p <= '9') {
            n = n * 10 + static_cast<uint32_t>(*p++ - '0');
            if (n > kMaxAggregateFields) return false;
        }
        std::vector<uint32_t> elem;
        if (!guestFieldWidths(p, elem) || *p != ']') return false;
        ++p;
        if (out.size() + static_cast<uint64_t>(n) * elem.size() > kMaxAggregateFields) return false;
        for (uint32_t i = 0; i < n; ++i) out.insert(out.end(), elem.begin(), elem.end());
        return true;
    }
    if (*p == '{') {
        ++p;
        while (*p && *p != '=' && *p != '}') ++p;
        if (*p == '}') { ++p; return true; }
        if (*p != '=') return false;
        ++p;
        while (*p && *p != '}') {
            if (!guestFieldWidths(p, out)) return false;
        }
        if (*p == '}') ++p;
        return true;
    }
    switch (*p) {
        case 'c': case 'C': case 'B': out.push_back(1); ++p; return true;
        case 's': case 'S': out.push_back(2); ++p; return true;
        case 'i': case 'I': case 'l': case 'L': case 'f':
        case '#': case '*': case ':':
            out.push_back(4); ++p; return true;
        case 'q': case 'Q': case 'd': case 'D': out.push_back(8); ++p; return true;
        case '@': case '^':
            p = endOfEncodedType(p);
            out.push_back(4);
            return true;
        default: return false;
    }
}

// A struct's fields, flattened from this side's encoding, given the widths
// the guest's own encoding of the struct says: MKTileOverlayPath's last field
// is a CGFloat, which a struct with no name is not read as by flattenStruct,
// and AudioTimeStamp's UInt64s are eight bytes in the guest too, where a `Q`
// inside a struct is read as an NSUInteger. Only a field eight bytes wide on
// this side changes, to the guest's four or eight; where the two encodings do
// not flatten to the same fields with the rest the same widths, nothing does
// and false is answered.
bool takeGuestLayout(std::vector<Field>& fields, const char* guest) {
    if (!guest || !*guest) return false;
    std::vector<uint32_t> widths;
    const char* p = withoutQualifiers(guest);
    if (*p == '^') p = withoutQualifiers(p + 1);
    if (!guestFieldWidths(p, widths) || widths.size() != fields.size()) return false;
    for (size_t i = 0; i < fields.size(); ++i) {
        if (widths[i] == fields[i].guest_size) continue;
        if (fields[i].native_size != 8 || (widths[i] != 4 && widths[i] != 8)) return false;
    }
    for (size_t i = 0; i < fields.size(); ++i) {
        if (fields[i].native_size == 8) fields[i].guest_size = widths[i];
    }
    return true;
}

// Rewrites a natively-laid-out struct into the guest's layout, narrowing
// CGFloat and NSInteger fields as it goes -- and pointers, by the window they
// may point into (narrowPointer).
void nativeStructToGuest(const GuestMemory& memory, const std::vector<Field>& fields,
                         const uint8_t* src, uint8_t* dst) {
    uint32_t so = 0, dofs = 0;
    for (const Field& f : fields) {
        so = align_to(so, f.native_size);
        dofs = align_to(dofs, guestAlign(f));
        if (f.kind == 'd' && f.guest_size == 4) {
            double v;
            memcpy(&v, src + so, 8);
            float g = static_cast<float>(v);
            memcpy(dst + dofs, &g, 4);
        } else if (f.native_size == 8 && f.guest_size == 4 &&
                   (f.kind == '@' || f.kind == '#' || f.kind == '*' || f.kind == ':' ||
                    f.kind == '^')) {
            // A pointer, an object, a class, a selector, a C string. A word
            // the guest laid out in the struct crossed as itself and comes
            // back as itself; one that went over as an address in the window
            // -- the pointer +valueWithPointer: keeps, which is base + word --
            // comes back as the word, where its low half was the word only
            // on a base whose low half is zero.
            uint64_t v;
            memcpy(&v, src + so, 8);
            const uint32_t g = narrowPointer(memory, v);
            memcpy(dst + dofs, &g, 4);
        } else if (f.native_size == 8 && f.guest_size == 4) {
            uint64_t v;
            memcpy(&v, src + so, 8);
            uint32_t g = static_cast<uint32_t>(v);
            // NSNotFound is NSIntegerMax, so it does not survive truncation:
            // the guest compares against ITS NSIntegerMax and 0xFFFFFFFF is
            // not it. rangeOfString: misreporting "found" sent every label
            // down a guest's multi-line path, which draws into the wrong
            // font texture area -- strings merged together on buttons.
            if (v == 0x7FFFFFFFFFFFFFFFull) g = 0x7FFFFFFFu;
            memcpy(dst + dofs, &g, 4);
        } else {
            memcpy(dst + dofs, src + so, f.guest_size);
        }
        so += f.native_size;
        dofs += f.guest_size;
    }
}

// The floats and doubles of a struct a framework's method answered, already
// in the guest's layout, as the device's framework left them: each denormal
// the zero of its sign where the caller's FPSCR has FZ (frameworkAnswer, in
// fp_mode.h). A CGRect's four CGFloats, a CATransform3D's sixteen. An
// answer only, and not a struct written through a pointer -- -getValue:, an
// invocation's -getReturnValue: -- which is a value handed back as it was
// stored, and was kept on the device.
void frameworkStructAnswer(const CpuState& cpu, const std::vector<Field>& fields, uint8_t* guest) {
    if (!guestFlushesToZero(cpu)) return;
    uint32_t at = 0;
    for (const Field& f : fields) {
        at = align_to(at, guestAlign(f));
        if (f.kind == 'f' || (f.kind == 'd' && f.guest_size == 4)) {
            float v;
            memcpy(&v, guest + at, 4);
            v = frameworkAnswer(cpu, v);
            memcpy(guest + at, &v, 4);
        } else if (f.kind == 'd') {
            double v;
            memcpy(&v, guest + at, 8);
            v = frameworkAnswer(cpu, v);
            memcpy(guest + at, &v, 8);
        }
        at += f.guest_size;
    }
}

// The reverse of nativeStructToGuest: widen a guest-laid-out struct into the
// native one. CGRect arrives from the guest as four floats and has to reach
// UIKit as four doubles.
void guestStructToNative(const std::vector<Field>& fields, const uint8_t* src,
                         uint8_t* dst) {
    uint32_t so = 0, dofs = 0;
    for (const Field& f : fields) {
        so = align_to(so, guestAlign(f));
        dofs = align_to(dofs, f.native_size);
        if (f.kind == 'd' && f.guest_size == 4) {
            float g;
            memcpy(&g, src + so, 4);
            double v = g;
            memcpy(dst + dofs, &v, 8);
        } else if (f.native_size == 8 && f.guest_size == 4) {
            uint32_t g;
            memcpy(&g, src + so, 4);
            // NSInteger and pointers are the signed/unsigned-agnostic case;
            // sign-extend, which is right for NSInteger and harmless for the
            // rest since guest pointers never set the top bit.
            int64_t v = static_cast<int32_t>(g);
            memcpy(dst + dofs, &v, 8);
        } else {
            memcpy(dst + dofs, src + so, f.guest_size);
        }
        so += f.guest_size;
        dofs += f.native_size;
    }
}

// The same walk the union used to weigh its members against each other, which
// is the point of it being one function: a struct laid out one way here and
// another way there is exactly the bug this file exists to avoid.
uint32_t guestStructSize(const std::vector<Field>& fields) {
    return extentOf(fields, true).size;
}

uint32_t nativeStructSize(const std::vector<Field>& fields) {
    return extentOf(fields, false).size;
}

// ` {0, 0, 320, 480}` for IOS32_FFIWATCH: this side's copy of a struct, a number
// as one and anything else as its word.
static std::string watchedStruct(const std::vector<Field>& fields, const uint8_t* at) {
    std::string text;
    uint32_t off = 0;
    for (const Field& f : fields) {
        off = align_to(off, f.native_size);
        char one[32];
        if (f.kind == 'd' || f.kind == 'f') {
            double number = 0;
            float narrow = 0;
            if (f.native_size == 8) memcpy(&number, at + off, 8);
            else memcpy(&narrow, at + off, 4), number = narrow;
            snprintf(one, sizeof one, "%g", number);
        } else {
            uint64_t word = 0;
            memcpy(&word, at + off, std::min<size_t>(f.native_size, sizeof word));
            snprintf(one, sizeof one, "%#llx", (unsigned long long)word);
        }
        text += (text.empty() ? " {" : ", ") + std::string(one);
        off += f.native_size;
    }
    return text.empty() ? text : text + "}";
}

// A pointer argument's struct, laid out, when its two layouts differ: the
// case where a callee on one side reads or writes the whole struct through a
// pointer the other side filled in its own widths. False for every other
// pointer, including one at a struct both sides lay out alike.
// What one encoded type occupies in the guest, worked out from the encoding's
// own nesting rather than from the flattened fields: a nested struct starts
// on its own alignment and ends on it, which the flat list forgets. Asked of
// a union that is newly carried, to refuse the one whose two readings
// disagree; see buildTrampolineShape.
bool guestLayoutOf(const char*& p, bool cg, uint32_t* size, uint32_t* align) {
    if (*p == '[') {
        ++p;
        if (*p < '0' || *p > '9') return false;
        uint64_t n = 0;
        while (*p >= '0' && *p <= '9') {
            n = n * 10 + static_cast<uint32_t>(*p++ - '0');
            if (n > (1u << 20)) return false;
        }
        uint32_t each = 0, a = 1;
        if (!guestLayoutOf(p, cg, &each, &a) || *p != ']') return false;
        ++p;
        *size = static_cast<uint32_t>(n * each);
        *align = a;
        return true;
    }
    if (*p == '{' || *p == '(') {
        const bool is_union = *p == '(';
        const char close = is_union ? ')' : '}';
        ++p;
        std::string name;
        while (*p && *p != '=' && *p != close) name.push_back(*p++);
        const bool inner_cg = cg || isCGFloatStruct(name);
        *size = 0;
        *align = 1;
        if (*p == close) {
            ++p;
            return true;
        }
        if (*p != '=') return false;
        ++p;
        uint32_t off = 0, a = 1, widest = 0;
        while (*p && *p != close) {
            uint32_t s = 0, al = 1;
            if (*p == 'b') {
                uint32_t bits = 0;
                do {
                    ++p;
                    uint32_t n = 0;
                    while (*p >= '0' && *p <= '9') n = n * 10 + static_cast<uint32_t>(*p++ - '0');
                    bits += n;
                } while (!is_union && *p == 'b');
                s = (bits + 7) / 8;
            } else if (!guestLayoutOf(p, inner_cg, &s, &al)) {
                return false;
            }
            if (is_union) widest = std::max(widest, s);
            else off = align_to(off, al) + s;
            a = std::max(a, al);
        }
        if (*p == close) ++p;
        *size = align_to(is_union ? widest : off, a);
        *align = a;
        return true;
    }
    std::vector<Field> one;
    if (!flattenMember(p, one, cg) || one.size() != 1) return false;
    *size = one[0].guest_size;
    *align = guestAlign(one[0]);
    return true;
}

// Whether an aggregate's encoding has a bitfield anywhere in it: a `b` and a
// digit where a member goes, which is not inside a name.
bool encodesBitfield(const char* from, const char* to) {
    bool in_name = false;
    for (const char* q = from; q < to; ++q) {
        if (*q == '{' || *q == '(') in_name = true;
        else if (*q == '=' || *q == '}' || *q == ')') in_name = false;
        else if (!in_name && *q == 'b' && q + 1 < to && q[1] >= '0' && q[1] <= '9') return true;
    }
    return false;
}

// An array argument's elements, laid out, where a cell of sixty-four bytes
// holds them: what a callee on the other side reads through the pointer the
// array arrives as, and may write.
bool arrayArgumentFields(const ArgType& t, std::vector<Field>& fields) {
    if (!t.is_array) return false;
    const char* sp = t.pointee_struct.c_str();
    fields.clear();
    return flattenStruct(sp, fields, false) && !fields.empty() &&
           guestStructSize(fields) <= 64;
}

bool pointeeStructFields(const ArgType& t, std::vector<Field>& fields) {
    if (t.pointee_struct.empty()) return false;
    const char* sp = t.pointee_struct.c_str();
    fields.clear();
    if (!flattenStruct(sp, fields, false) || fields.empty()) return false;
    // In the guest's layout where the table by class has the send.
    if (!t.pointee_guest_struct.empty()) takeGuestLayout(fields, t.pointee_guest_struct.c_str());
    for (const Field& f : fields)
        if (f.guest_size != f.native_size) return guestStructSize(fields) <= 64;
    return false;
}

ffi_type* fieldFfiType(const Field& f) {
    switch (f.kind) {
        case 'c': return &ffi_type_schar;
        case 'C': case 'B': return &ffi_type_uchar;
        case 's': return &ffi_type_sshort;
        case 'S': return &ffi_type_ushort;
        case 'i': return &ffi_type_sint;
        case 'I': return &ffi_type_uint;
        case 'f': return &ffi_type_float;
        case 'd': return &ffi_type_double;
        case 'l': case 'q': return &ffi_type_sint64;
        case 'L': case 'Q': return &ffi_type_uint64;
        case '@': case '#': case '*': case '^': case ':': return &ffi_type_pointer;
        default: return nullptr;
    }
}

// Owns the ffi_types describing one signature's by-value structs.
//
// libffi reads the element array during the call, not just while preparing the
// cif, so both it and the ffi_type itself have to outlive ffi_call -- and the
// addresses handed out must survive every later addition, which is why the
// capacity is fixed at construction rather than grown on demand.
//
// The fields arrive already flattened, and a flattened aggregate classifies
// the same way the nested one does: {CGRect={CGPoint=dd}{CGSize=dd}} and four
// bare doubles are both a homogeneous float aggregate of the same size, so
// they land in the same registers. Flattening also means the layout libffi
// computes is exactly the layout guestStructToNative wrote.
// What one send marshals, a row per argument: the first N rows are in the
// frame and only a longer send goes to the heap. msgSendBody kept a dozen
// std::vectors of this kind, each one malloc and one free a send -- more than
// a quarter of an ordinary send's time, measured, for rows that are nearly
// always two to four. Only what the marshaller uses of a vector is here. Not
// copied: a row may be pointed into (see `values`), and stays where it is
// until the send is over unless a row is added.
template <typename T, size_t N>
class SendVec {
public:
    SendVec() = default;
    explicit SendVec(size_t n) {
        reserve(n);
        for (; size_ < n; ++size_) new (data() + size_) T();
    }
    SendVec(size_t n, const T& v) {
        reserve(n);
        for (; size_ < n; ++size_) new (data() + size_) T(v);
    }
    SendVec(const SendVec&) = delete;
    SendVec& operator=(const SendVec&) = delete;
    ~SendVec() {
        for (size_t i = 0; i < size_; ++i) data()[i].~T();
        if (heap_) ::operator delete(heap_);
    }
    size_t size() const { return size_; }
    bool empty() const { return size_ == 0; }
    T* data() { return heap_ ? heap_ : reinterpret_cast<T*>(inline_); }
    const T* data() const { return heap_ ? heap_ : reinterpret_cast<const T*>(inline_); }
    T& operator[](size_t i) { return data()[i]; }
    const T& operator[](size_t i) const { return data()[i]; }
    T* begin() { return data(); }
    T* end() { return data() + size_; }
    const T* begin() const { return data(); }
    const T* end() const { return data() + size_; }
    T& back() { return data()[size_ - 1]; }
    template <typename... A>
    T& emplace_back(A&&... a) {
        if (size_ == cap_) reserve(cap_ * 2);
        T* at = new (data() + size_) T(std::forward<A>(a)...);
        ++size_;
        return *at;
    }
    void push_back(const T& v) { emplace_back(v); }
    void push_back(T&& v) { emplace_back(std::move(v)); }

private:
    void reserve(size_t want) {
        if (want <= cap_) return;
        T* fresh = static_cast<T*>(::operator new(want * sizeof(T)));
        T* old = data();
        for (size_t i = 0; i < size_; ++i) {
            new (fresh + i) T(std::move(old[i]));
            old[i].~T();
        }
        if (heap_) ::operator delete(heap_);
        heap_ = fresh;
        cap_ = want;
    }
    alignas(T) unsigned char inline_[N * sizeof(T)];
    T* heap_ = nullptr;
    size_t size_ = 0, cap_ = N;
};

// Each call the libffi path of a send has had laid out; see
// ObjCBridge::sendCifsPrepared.
std::atomic<uint64_t> g_send_cifs_prepared{0};

struct StructTypes {
    std::vector<ffi_type> types;
    std::vector<std::vector<ffi_type*>> elements;

    // Nothing is set aside for an encoding with no struct in it, which is
    // nearly every send's: add() then answers nullptr, and is not asked.
    explicit StructTypes(size_t capacity) {
        if (!capacity) return;
        types.reserve(capacity);
        elements.reserve(capacity);
    }

    ffi_type* add(const std::vector<Field>& fields) {
        if (fields.empty() || types.size() == types.capacity()) return nullptr;
        std::vector<ffi_type*> elems;
        elems.reserve(fields.size() + 1);
        for (const Field& f : fields) {
            ffi_type* t = fieldFfiType(f);
            if (!t) return nullptr;
            elems.push_back(t);
        }
        elems.push_back(nullptr);  // libffi terminates the list with a null
        elements.push_back(std::move(elems));
        types.push_back(ffi_type{0, 0, FFI_TYPE_STRUCT, elements.back().data()});
        return &types.back();
    }
};

// What the libffi path of a send knows before it reads a word of the send:
// the return and each argument as the marshaller sees them, the layout of
// every struct among them, and the call as libffi is told of it.
//
// All of it is the encoding's and the selector's widths', and none of it the
// send's -- but it was read out of the encoding again for every send: the
// string parsed a type at a time, each struct flattened into a vector of its
// fields and given a libffi type of its own, and ffi_prep_cif asked to lay
// the call out. A send's rows are its words; these are not rows.
//
// Read once for an encoding and the widths (sendShape), kept for the
// process as a trampoline's shape is, and never written again: a send holds
// a pointer to it across the call it makes, on whatever thread, and through
// the end of the session if the call outlasts it. An encoding that could not
// be read is kept too, with what was wrong with it, so the next send spelled
// that way is refused in the same words without reading it again.
struct SendShape {
    ArgType ret{};
    // Non-empty only when the return is a struct, and then it is also what
    // says how to narrow the result back into the guest's layout.
    std::vector<Field> ret_fields;
    // self, _cmd and the arguments; `fields` is parallel to it, non-empty
    // where the argument is a struct passed by value.
    std::vector<ArgType> types;
    std::vector<std::vector<Field>> fields;
    std::vector<ffi_type*> ffi_types;
    SendWidths widths;
    // The ffi_types describing those structs, which the cif points into.
    std::unique_ptr<StructTypes> struct_types;
    ffi_cif cif;
    // Empty where the encoding was read and the call laid out.
    std::string error;
};

void buildSendShape(SendShape& s, const char* enc, const SendWidths& widths) {
    s.widths = widths;
    // The guest's own types, position by position, where the table by class
    // has the send and its entry pairs with this encoding: then they decide
    // every argument and the return, and the lists' answers nothing. See
    // takeGuestWidth.
    const std::vector<std::string> guest = pairedGuestTypes(enc, widths.guest);
    const bool by_guest = !guest.empty();
    const char* p = enc;
    // At most one ffi_type per by-value struct, and a signature cannot hold
    // more of those than it has opening braces. Nothing is set aside for an
    // encoding with no struct in it, which is nearly every send's.
    size_t braces = 0;
    for (const char* q = enc; *q; ++q) {
        if (*q == '{') ++braces;
    }
    if (braces) s.struct_types = std::make_unique<StructTypes>(braces + 1);

    if (*p == '{') {
        if (!flattenStruct(p, s.ret_fields, false) || !s.struct_types ||
            (s.ret.native = s.struct_types->add(s.ret_fields)) == nullptr) {
            s.ret_fields.clear();
            s.error = std::string("cannot lay out struct return in '") + enc + "'";
            return;
        }
        while (*p >= '0' && *p <= '9') ++p;  // frame size
        s.ret.ok = true;
        if (by_guest) takeGuestLayout(s.ret_fields, guest[0].c_str());
    } else {
        s.ret = parseReturnType(p);
        if (by_guest) takeGuestWidth(s.ret, guest[0]);
    }
    if (!s.ret.ok) {
        s.error = std::string("unsupported return type in encoding '") + enc + "'";
        return;
    }
    // A `q`/`Q` return that is a genuine long long rather than an NSInteger
    // comes home in the r0/r1 pair. Only this path had no reading of that at
    // all -- every `q` return left r0 alone and r1 untouched -- and it is the
    // path a plain scalar return takes, so -[NSNumber unsignedLongLongValue]
    // handed back its low half and nothing else. The float return in
    // msgSendBody is the same question answered for `d`.
    if (!by_guest && (s.ret.native == &ffi_type_sint64 || s.ret.native == &ffi_type_uint64) &&
        widths.ll_ret) {
        s.ret.guest_size = 8;
    }
    // And a `d` the same way, which msgSendBody's return reads as the pair
    // of registers where it is eight: the lists' answer, where the table's
    // is not had.
    if (!by_guest && s.ret.native == &ffi_type_double && widths.double_ret) s.ret.guest_size = 8;

    // Guest arguments: r0..r3 then the stack, AAPCS32. self and _cmd are
    // always the first two, and both are already in r0/r1.
    const bool real_double = widths.double_args;
    const bool real_ll = widths.ll_args;
    while (*p) {
        // The guest's type at this position: the return is its first.
        const std::string* const at_guest =
            by_guest && s.types.size() + 1 < guest.size() ? &guest[s.types.size() + 1] : nullptr;
        if (*p == '{') {
            std::vector<Field> f;
            ArgType t{};
            if (!flattenStruct(p, f, false) || !s.struct_types ||
                (t.native = s.struct_types->add(f)) == nullptr) {
                s.error = std::string("cannot lay out struct argument in '") + enc + "'";
                return;
            }
            while (*p >= '0' && *p <= '9') ++p;  // frame offset
            if (at_guest) takeGuestLayout(f, at_guest->c_str());
            t.ok = true;
            t.guest_size = guestStructSize(f);
            s.types.push_back(t);
            s.fields.push_back(std::move(f));
            continue;
        }
        ArgType t = parseType(p);
        if (at_guest) {
            takeGuestWidth(t, *at_guest);
        } else {
            if (t.native == &ffi_type_double && real_double) t.guest_size = 8;
            if (real_ll && (t.native == &ffi_type_sint64 || t.native == &ffi_type_uint64)) {
                t.guest_size = 8;
            }
            keepRealDoublePointee(t, widths, s.types.size());
        }
        if (!t.ok) {
            s.error = std::string("unsupported argument type in encoding '") + enc + "'";
            return;
        }
        s.types.push_back(t);
        s.fields.emplace_back();
    }
    if (s.types.size() < 2) {
        s.error = "encoding is missing self/_cmd";
        return;
    }
    s.ffi_types.reserve(s.types.size());
    for (const ArgType& t : s.types) s.ffi_types.push_back(t.native);
    g_send_cifs_prepared.fetch_add(1, std::memory_order_relaxed);
    if (ffi_prep_cif(&s.cif, FFI_DEFAULT_ABI, static_cast<unsigned>(s.ffi_types.size()),
                     s.ret.native, s.ffi_types.data()) != FFI_OK) {
        s.error = "ffi_prep_cif failed";
    }
}

// The shape of an encoding sent with these widths: read the first time and
// handed out again after. Asked by text, which is what a shape is of; a
// Method's own encoding is found without it, by ObjCBridge::sendShapeFor.
const SendShape* sendShape(const char* enc, const SendWidths& w) {
    // Made once and never taken down, not even as the process exits: a send
    // on another thread may be inside its call then, and reads its shape
    // when the call comes back.
    static std::mutex& lock = *new std::mutex;
    static auto& shapes = *new std::unordered_map<std::string, std::unique_ptr<SendShape>>;
    std::string key = enc;
    if (w.double_args || w.double_ret || w.ll_args || w.ll_ret || w.double_pointees) {
        key += '|';
        key += static_cast<char>('0' + (w.double_args | w.double_ret << 1 |
                                        w.ll_args << 2 | w.ll_ret << 3));
        // And which pointers are a real double's: `^d` read with and without
        // that are two shapes of one encoding.
        if (w.double_pointees) key += std::to_string(w.double_pointees);
    }
    // And the table's entry, by its place in the table: one encoding is the
    // shape of a CGFloat's send for one class and a double's for another.
    if (w.guest) {
        key += '#';
        key += std::to_string(w.guest - kGuestWidths);
    }
    std::lock_guard<std::mutex> held(lock);
    auto it = shapes.find(key);
    if (it != shapes.end()) return it->second.get();
    auto made = std::make_unique<SendShape>();
    buildSendShape(*made, enc, w);
    return shapes.emplace(std::move(key), std::move(made)).first->second.get();
}

}  // namespace

// Which session a handle belongs to. Sessions come and go while the objects
// they named stay behind, so a number that never repeats is what tells the
// bridge that is live now from the one a stale reaper was made by.
namespace {
uint64_t g_generation = 0;
}

uint64_t bridgeGeneration() { return g_generation; }

ObjCBridge* bridgeOfGeneration(uint64_t generation) {
    return generation == g_generation ? g_bridge : nullptr;
}

std::atomic<uint32_t> ObjCBridge::sessions_{0};

namespace { void resetTrampolineTrace(); }
// How many sends this session has carried to the main thread for a thread of
// the guest's own; see noteMainThreadHop. Here because resetTrampolineTrace
// puts it back and both hosts compile that, though only the phone counts.
static std::atomic<uint64_t> g_main_thread_hops{0};
// ...and how many it made again there after UIKit refused them on a worker;
// see the retry in msgSend.
static std::atomic<uint64_t> g_main_thread_retries{0};

// The guest window readIsa may copy an isa straight out of; see readIsa.
static std::atomic<const GuestMemory*> g_isa_window{nullptr};
