// Part of core/src/bridge/objc_bridge.mm: handles: naming a native object to the guest and finding it again, tokens, and objectFor().
// The name of a validated object's class, for the log lines that want one.
// Never object_getClassName: that reads the isa itself, and a guest Swift
// object has four bytes there where the runtime reads eight. Anything this
// side cannot vouch for is "?" rather than a fault in a diagnostic.
// Whether a view is one of UIKit's own private views, which no app of the
// guest's era could have known: the Objective-C ones are spelled with a
// leading _UI, and the ones UIKit now writes in Swift carry its module in
// their mangled name (_TtCC5UIKit20ScrollEdgeEffectView12BackdropView) or before a
// dot (UIKit.NavigationBarContentView).
// Old UIKit's private views had neither spelling. The spelling is read
// because nothing published says whether a class is UIKit's own and
// unpublished; it names no class, and the SDK declares no class whose name
// begins with _UI.
static bool uikitPrivateView(const void* view) {
    const char* n = object_getClassName((id)view);
    if (!n) return false;
    if (n[0] == '_' && n[1] == 'U' && n[2] == 'I') return true;
    if (strncmp(n, "UIKit.", 6) == 0) return true;
    if (strncmp(n, "_Tt", 3) != 0) return false;
    const char* m = strstr(n, "5UIKit");
    return m && m - n < 8;
}

static const char* nativeClassName(const void* obj) {
    const void* cls = nativeClassOf(obj);
    if (!cls || !isRegisteredClass(cls)) return "?";
    return class_getName((Class)const_cast<void*>(cls));
}

// How deep this thread is inside a Core Animation draw callback that it is
// running itself, off the main thread: the guest's -drawLayer:inContext:,
// -drawRect:, -displayLayer: or -drawInContext:, called back by this thread's
// own -[CALayer display]. Raised around callGuest in trampolineCall and read
// by the sends below that would otherwise go to the main thread.
//
// While it is not zero this thread holds what Core Animation takes to draw a
// layer, and the main thread, committing its own transaction, may be waiting
// for exactly that. A send carried to the main thread from here then waits
// for a thread that is waiting for this one: a guest that draws with
// [layer display] on a thread of its own and asks its window for -bounds
// from -drawLayer:inContext: stood for ten seconds at a time, again and
// again, until runOnMainThread gave up and made the send where it
// was. On the device the send was simply made on the calling thread. So it is
// made in place at once. IOS32_DRAW_SENDS_IN_PLACE=0 sends them to the main
// thread again.
static thread_local uint32_t t_own_draw_callback = 0;

// The handle handleFor made last on this thread, for the send that is under way
// to know its answer's from: see msgSend and noteShownResult.
static thread_local uint32_t t_handle_made = 0;

// The four ways Core Animation asks for a layer's contents.
static bool drawCallbackSelector(const char* sel) {
    return sel && (!strcmp(sel, "drawLayer:inContext:") || !strcmp(sel, "drawRect:") ||
                   !strcmp(sel, "displayLayer:") || !strcmp(sel, "drawInContext:"));
}

// Asked only where UIKit is, so nothing on the host the suite runs on asks.
[[maybe_unused]] static bool insideOwnDrawCallback() {
    static const bool in_place = [] {
        const char* v = getenv("IOS32_DRAW_SENDS_IN_PLACE");
        return !(v && v[0] == '0');
    }();
    return in_place && t_own_draw_callback != 0;
}

// Around the guest's method, for the length of it.
struct OwnDrawCallbackScope {
    const bool on;
    explicit OwnDrawCallbackScope(bool raise) : on(raise) { if (on) ++t_own_draw_callback; }
    ~OwnDrawCallbackScope() { if (on) --t_own_draw_callback; }
    OwnDrawCallbackScope(const OwnDrawCallbackScope&) = delete;
    OwnDrawCallbackScope& operator=(const OwnDrawCallbackScope&) = delete;
};

// The names IOS32_SELWATCH lists: said as the guest's own methods are entered (msgSend),
// and once with the classes that have them (registerGuestClasses).
static const std::set<std::string>& watchedSends() {
    static const std::set<std::string> want = [] {
        std::set<std::string> names;
        const char* s = getenv("IOS32_SELWATCH");
        while (s && *s) {
            const char* end = strchr(s, ',');
            names.emplace(s, end ? end - s : strlen(s));
            s = end ? end + 1 : nullptr;
        }
        return names;
    }();
    return want;
}

// ` "text"` for IOS32_FFIWATCH, the first 80 characters, or nothing for what is
// no string. One still being made is a placeholder, which answers no -length.
// A line's end is written `\\n`, so that a line of the log stays one.
static std::string watchedText(id object) {
    if (!object || object_isClass(object) || ![object isKindOfClass:[NSString class]] ||
        strstr(object_getClassName(object), "Placeholder"))
        return "";
    NSString* text = (NSString*)object;
    if (text.length > 80) text = [text substringToIndex:80];
    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    text = [text stringByReplacingOccurrencesOfString:@"\0" withString:@"\\0"];
    return std::string(" \"") + (text.UTF8String ?: "?") + "\"";
}

#if TARGET_OS_IPHONE
// Whether a send to this receiver is one UIKit will only be *changed* through
// on the main thread, whether or not it says so when it is not.
//
// The rule that already existed catches the sends UIKit refuses: it raises,
// the raise comes back as a failed send, and the send is made again on the
// main thread. Most main-thread-only work is not refused. -setFrame:,
// -addSubview:, -[NSLayoutConstraint setConstant:] all *succeed* off the main
// thread and leave the layout engine changed; what fails is the CoreAnimation
// commit that comes later, on a thread with no guest frame under it, where
// nothing this side can catch it. A guest whose download runs on a thread of
// its own, and calls its own completion method from that thread, ends there:
// the layout that follows is committed by CoreAnimation's thread-exit hook
// after the guest thread has already gone -- "Modifications to the layout
// engine must not be performed from a background thread", uncaught, and the
// launcher with it.
//
// A list of families rather than "any class from UIKit", which was tried on
// paper and is wrong in one specific way that matters: UIImage is a UIKit
// class and decoding one is exactly the work an app of this age puts on a
// worker thread on purpose. A game may load its textures that way, a 1024x1024
// PNG at a time. Hopping those onto the main thread would serialise the loading
// it deliberately moved off it.
//
// CALayer is left out for the same kind of reason and is the closest call.
// Core Animation documents its own objects as thread-safe, and the layer a GL
// app talks to is its CAEAGLLayer -- on the render thread, every frame. What
// a layer touched off the main thread does leave behind is the implicit
// transaction described above, and that is dealt with where the thread ends
// instead; see hostedThreadMain.
//
// UIApplication was on the list and came off it, measured. A guest's download
// does send -setNetworkActivityIndicatorVisible: from a thread of its own,
// which is what put it there -- but that property has been a no-op since iOS 13
// took the indicator away, so the hop buys nothing; and a game loop, which is a
// hosted guest thread too, asks +sharedApplication several times a frame. The
// log said so in as many words: four of the first eight hops of a run were
// +[UIApplication sharedApplication]. A main-thread round trip per frame for an
// accessor that has never needed one is the wrong side of the trade.
//
// A class receiver is walked as itself: the metaclass chain says nothing about
// UIKit, and +[UIView animateWithDuration:animations:] is as much a
// main-thread call as everything it animates.
static bool mainThreadOnlyReceiver(id receiver) {
    if (!receiver) return false;
    const void* cls = nativeClassOf(receiver);
    if (!cls) return false;
    if (class_isMetaClass((Class)const_cast<void*>(cls))) {
        if (!isRegisteredClass(receiver)) return false;
        cls = receiver;
    }
    // Walked rather than asked -- see classDescendsFrom -- because the whole
    // point is to decide this about a pointer before anything messages it.
    static Class constraint = objc_getClass("NSLayoutConstraint");
    return classDescendsFrom(cls, [UIView class]) ||
           classDescendsFrom(cls, [UIViewController class]) ||
           (constraint && classDescendsFrom(cls, constraint));
}

// And the one UIApplication send that is not a no-op off the main thread but
// an assertion. -setIdleTimerDisabled: updates the scene's client settings,
// and FrontBoard asserts that happens on the queue it serves them on: sent from
// a game thread, BSServiceMainRunLoopQueue's assertBarrierOnQueue ends the
// launcher with a SIGTRAP. By selector rather than by class, for the reason
// UIApplication came off the list above: the same thread asks
// +sharedApplication several times a frame.
static bool mainThreadOnlyApplicationSend(id receiver, const char* sel) {
    if (!receiver || !sel || strcmp(sel, "setIdleTimerDisabled:") != 0) return false;
    const void* cls = nativeClassOf(receiver);
    return cls && !class_isMetaClass((Class)const_cast<void*>(cls)) &&
           classDescendsFrom(cls, [UIApplication class]);
}

// And loading a nib, which builds views as it decodes them -- and one of them
// does not raise off the main thread but asserts: -[UIImageView initWithCoder:]
// sets its hidden flag, which begins loading its image, which is
// dispatch_assert_queue on the main queue. A SIGTRAP, so the retry after a
// refusal below never has a refusal to retry. A guest may load a nib from the
// thread that starts its game. By selector, because the receiver is a bundle or
// a nib object and neither is a family that needs it otherwise: a bundle is
// asked for paths from every thread there is.
static bool mainThreadOnlyNibSend(id receiver, const char* sel) {
    if (!receiver || !sel) return false;
    const bool bundle = strcmp(sel, "loadNibNamed:owner:options:") == 0;
    if (!bundle && strcmp(sel, "instantiateWithOwner:options:") != 0) return false;
    const void* cls = nativeClassOf(receiver);
    return cls && !class_isMetaClass((Class)const_cast<void*>(cls)) &&
           classDescendsFrom(cls, bundle ? [NSBundle class] : [UINib class]);
}

// Not one of the sends above, whoever gets it: a perform that a run loop or a new
// thread is to take, and the taking back of one. Nothing of UIKit's is touched as it
// is asked for, and from which thread it is asked is part of what it says.
//
// Carried to the main thread and made there, one that waits until it is done was done
// on the spot, wherever the main thread had got to. A game asks for every frame so,
// from a thread that waits for it, and its view draws under a lock; the main thread was
// laying that view out, under the same lock, and never came to the end of either. On a
// device the frame waits for the main run loop.
static bool aRunLoopIsToTakeIt(const char* name) {
    if (!name || (*name != 'p' && *name != 'c')) return false;
    for (const char* asks : {"performSelectorOnMainThread:", "performSelector:onThread:", "performSelectorInBackground:",
                             "performSelector:withObject:afterDelay:", "cancelPreviousPerformRequestsWithTarget:"})
        if (strncmp(name, asks, strlen(asks)) == 0) return true;
    return false;
}

// And what this side's stand-ins do that are no views and put views up all the
// same: a film's player, a popover, a search display. Sent from a thread of the
// guest's, one got as far as UIKit let it and was sent again whole on the main
// thread, as a refused send is, though part of it was done: a game that starts
// its opening film from its own loop had the film's window made, and refused as
// it was filled, and found made already the second time, with nothing in it and
// not on the screen. The game drew the film's subtitles over black.
//
// What only reads a number stays where it is, for a game loop asks a film how far
// it is on every frame, and so does the making of one, which shows nothing.
static bool mainThreadOnlyStandInSend(id receiver, const char* name) {
    const void* cls = receiver && name ? nativeClassOf(receiver) : nullptr;
    if (!cls || class_isMetaClass((Class)const_cast<void*>(cls))) return false;
    static const Class kinds[] = {[Ios32MoviePlayer class], [Ios32PopoverController class],
                                  [Ios32SearchDisplay class]};
    bool ours = false;
    for (Class c = (Class)const_cast<void*>(cls); c && !ours; c = class_getSuperclass(c))
        for (Class kind : kinds) ours = ours || c == kind;
    const SEL sel = sel_registerName(name);
    if (!ours || strncmp(name, "init", 4) == 0 || class_getInstanceMethod([NSObject class], sel)) return false;
    Method method = class_getInstanceMethod((Class)const_cast<void*>(cls), sel);
    if (!method) return false;
    char answers[2] = {};
    method_getReturnType(method, answers, sizeof answers);
    return method_getNumberOfArguments(method) > 2 || answers[0] == 'v' || answers[0] == '@';
}

// See IOS32_DICTWATCH where it is called.
static NSHashTable* watchedCollections() {
    static NSHashTable* table = [[NSHashTable hashTableWithOptions:
        NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality] retain];
    return table;
}

static void watchCollection(id obj, const char* how) {
    static std::mutex mu;
    static std::set<Class> swizzled;
    std::lock_guard<std::mutex> lock(mu);
    [watchedCollections() addObject:obj];
    NSLog(@"ios32: dictwatch: %s %p made by %s, rc %ld", object_getClassName(obj), (void*)obj,
          how, (long)CFGetRetainCount((CFTypeRef)obj));
    Class cls = object_getClass(obj);
    if (!swizzled.insert(cls).second) return;
    for (const char* name : {"retain", "release", "autorelease", "dealloc"}) {
        SEL sel = sel_registerName(name);
        Method found = class_getInstanceMethod(cls, sel);
        if (!found) continue;
        IMP old = method_getImplementation(found);
        IMP mine = imp_implementationWithBlock(^id(id self) {
            if ([watchedCollections() containsObject:self]) {
                NSArray* stack = [NSThread callStackSymbols];
                NSRange keep = NSMakeRange(1, MIN((NSUInteger)14, stack.count - 1));
                NSLog(@"ios32: dictwatch: -%s %p rc %ld\n%@", name, (void*)self,
                      (long)CFGetRetainCount((CFTypeRef)self),
                      [[stack subarrayWithRange:keep] componentsJoinedByString:@"\n"]);
            }
            return ((id (*)(id, SEL))old)(self, sel);
        });
        // On the class itself, so that the class above it keeps its own.
        if (!class_addMethod(cls, sel, mine, method_getTypeEncoding(found)))
            method_setImplementation(class_getInstanceMethod(cls, sel), mine);
    }
}

// One line for the first few hops and then silence, the way the retry path
// counts: an app that does this does it constantly and the name is the same
// every time.
//
// The first few of the session: the count is put back with the other trace
// budgets, see resetTrampolineTrace.
static void noteMainThreadHop(id receiver, const char* sel) {
    if (g_main_thread_hops.fetch_add(1, std::memory_order_relaxed) < 8) {
        NSLog(@"ios32: [%s %s] came from a thread of its own; UIKit is only "
              @"changed on the main one, so it is made there",
              nativeClassName(receiver), sel);
    }
}
#endif

namespace {
// Defined with the wrapper it reads; see blockFor.
uint32_t guestBlockAddress(const void* native);
}  // namespace

// A handle whose word was never written, because nothing could name
// the object's class when the handle was made -- the first few are
// made during the boot, before the class list is. Named now, where it
// can be, rather than handing out a word that reads as no class: a
// Swift guest reads that word as the object's class whatever it is.
// A Swift guest's Dictionary bridging can cast every value of an NSDictionary
// that way, and an early handle of the process, a value it held, sent
// swift_getObjectType to address 0x10. The handle itself is kept, so a guest
// that already holds it still compares equal.
//
// Only for a guest that carries Swift, which is the one that reads the
// word as metadata; every other app has run with these words as they
// are. And a root metaclass is its own class, so its word is its own
// handle rather than another round of this: asked of the handle being
// named, it recursed to the depth guard and wrote zero, sixty-four
// levels deep on every later ask, which cost three guests half their presses.
void ObjCBridge::nameHandleWord(uint32_t h, void* obj) {
    if (!obj) return;
    if (swift_present_ && !shut_down_ && !died_ && isHandle(h) &&
        memory_.read<uint32_t>(h) == 0 && !registering_) {
        const void* cls = nativeClassOf(obj);
        if (!cls && (reinterpret_cast<uintptr_t>(obj) >> 63))
            cls = (const void*)object_getClass((id)obj);
        const uint32_t word =
            !cls ? 0u : cls == obj ? h : handleFor(const_cast<void*>(cls));
        if (word) {
            memory_.write<uint32_t>(h, word);
            static std::atomic<uint32_t> named{0};
            if (named.fetch_add(1, std::memory_order_relaxed) < 8) {
                NSLog(@"ios32: handle %#x read as no class; it is a %s",
                      h, class_getName((Class)const_cast<void*>(cls)));
            }
        } else if (!cls) {
            // Still no class this side can name: what is it, then? The
            // isa and where it points, by address alone -- nothing here
            // may ask the object anything.
            static std::atomic<uint32_t> unnamed{0};
            if (unnamed.fetch_add(1, std::memory_order_relaxed) < 8) {
                uintptr_t isa = 0;
                const bool read = readIsa(obj, &isa);
                const void* in_isa = read ? classInIsa(isa) : nullptr;
                Dl_info where{};
                const bool named_at = in_isa && dladdr(in_isa, &where) && where.dli_sname;
                NSLog(@"ios32: handle %#x reads as no class and none can be named: "
                      @"object %p, isa %#lx (%s), class %p %s in %s",
                      h, obj, (unsigned long)isa, read ? "read" : "unreadable",
                      in_isa, named_at ? where.dli_sname : "?",
                      in_isa && where.dli_fname ? where.dli_fname : "?");
            }
        }
    }
}

// How long the handle table holds what it names.
//
// It held for the session whatever the guest was ever handed, with two
// references, and what the guest let go of was a leak and no more -- where
// it held nothing of the guest's. An array, a dictionary, a notification, an
// invocation, a view, a navigation controller hold the guest's own objects,
// and kept, they keep those: a controller popped off its stack never ran its
// -dealloc, because the copy of the stack's list the guest had once asked
// for was in the table, and the web view it owned went on running its page.
// On an iPhone 5 each of those goes when its last holder does.
//
// So an entry's two references are a turn's: given back at the end of the
// main run loop turn it was made in or crossed again in, unless the guest
// has taken one of its own (the ledger), and then at the end of the turn the
// guest lets go of its last in. What else holds the object still holds it,
// and the reaper empties the entry when it goes, whose word reads as nil
// from there.
//
// A turn, and not nothing, on the main thread: a guest of the era that uses
// what it has just released had the freed block's bytes to use, and got
// away with it.
//
// But nothing once the guest has let go of its last of an object whose end is
// something: a tab bar controller's is that of the pages it holds. An app
// closes a screen with `[window release]; [tabs release]; delete engine;`, and
// kept to the end of the turn the pages went after the engine their -dealloc
// takes itself off. So only an object that can hold nothing of the guest's --
// a string, a number, a date, a picture -- is held on for the turn from there
// (holdsNothingOfTheGuests); any other goes in the release, as on a device,
// or with the pool it was left to.
//
// Off the main thread, nothing. The turn is the main thread's, and ends when
// it ends: held until then, an object another thread was working with went
// or stayed by chance, and what it held was taken apart on the main thread
// beside the thread that had let go of it. There an object lives as it does
// on a device, by a pool, the guest's own references and whatever else has
// it, and what this side makes for the guest it leaves to the pool, as
// anything made for a caller is. The guest's last release off the main
// thread takes the table's two with it (guestLetGoOfItsLast).
//
// And nothing of a notification on any thread, which is the poster's for as
// long as it takes to deliver it. One posted from an object's own -dealloc
// has no reference to that object, for all that it releases it at its own
// end: held to the end of the turn, it released a block already freed, and a
// guest that listens to every notification there is died as it launched.
//
// Not a class, which nothing takes apart. And not an object of CoreFoundation's
// own class: a context, a layer, a run loop source, an address book are kept
// by their address in tables of this side's, and are given back by a rule of
// their own (givenBackOnceLetGo).
//
// IOS32_HANDLES_HELD=session holds everything but an animation for the
// session, as it was; =never holds nothing on the main thread either, which
// is how code that leans on the table is found: what it makes and hands over
// is gone before the guest has it.
enum class HandlesHeld { kSession, kTurn, kNever };
static HandlesHeld handlesHeld() {
    static const HandlesHeld held = [] {
        const char* v = getenv("IOS32_HANDLES_HELD");
        if (v && strcmp(v, "session") == 0) return HandlesHeld::kSession;
        if (v && strcmp(v, "never") == 0) return HandlesHeld::kNever;
        return HandlesHeld::kTurn;
    }();
    return held;
}

static bool heldForATurn(const void* obj, const void* cls) {
    static Class const animation = objc_getClass("CAAnimation");
    static Class const plain_cf = ios32::plainCFTypeClass();
    if (!cls) return false;
    if (handlesHeld() == HandlesHeld::kSession)
        return animation && classDescendsFrom(cls, animation);
    return cls != (const void*)plain_cf && !object_isClass((id)obj);
}

// Whether an object of such a class can hold nothing of the guest's, so that
// when it goes is nobody's business. See the note above.
static bool holdsNothingOfTheGuests(const void* cls) {
    static const std::vector<Class> values = [] {
        std::vector<Class> found;
        for (const char* name :
             {"NSString", "NSAttributedString", "NSValue", "NSData", "NSDate", "NSURL", "NSUUID",
              "NSCharacterSet", "NSIndexSet", "NSIndexPath", "NSLocale", "NSTimeZone", "NSCalendar",
              "NSDateComponents", "NSFormatter", "NSParagraphStyle", "NSShadow", "UIImage",
              "UIColor", "UIFont", "UIBezierPath"}) {
            if (Class c = objc_getClass(name)) found.push_back(c);
        }
        return found;
    }();
    for (Class c : values)
        if (classDescendsFrom(cls, c)) return true;
    return false;
}

// Whether the table takes its two of an object of such a class on this thread.
static bool heldOnThisThread(const void* cls) {
    static Class const notification = objc_getClass("NSNotification");
    if (handlesHeld() != HandlesHeld::kTurn) return handlesHeld() == HandlesHeld::kSession;
    return pthread_main_np() && !(notification && classDescendsFrom(cls, notification));
}

// What the guest made with a Create or a Copy and has given back its last
// reference to: the table's two go back as well, at the end of the turn.
//
// Held for the session, such an object was a leak like any other and usually
// a small one. Not a picture's. A game that draws its own frames makes a
// CGImage over its frame buffer every frame, shows it and releases it, and
// the bridge makes each of those images from a copy of the frame with the
// skipped byte filled (see SkipPad in cg_bridge.mm): the table kept every
// image and with it every copy, 614 KB a frame, and the host heap passed
// fifteen gigabytes in a minute of play.
//
// The ledger is what says the guest has let go, and it can be believed here
// for the same objects, and for the same reason, that a release it has no
// record of is declined for them (ledgerIsWholeFor, declinesUnownedRelease):
// every way a guest comes to own one is written down. So only those, only
// once a count the ledger held has gone to nothing by a release that reaches
// the object at once -- never an object the ledger has not counted, which is
// one the guest may be holding in memory with no reference at all, and never
// one left to a pool -- and only the kinds whose end is nobody's business
// but CoreGraphics': a pattern, a shading's function, a data consumer and a
// PDF context end in callbacks of the guest's, a context and a layer are
// drawn into through tables this side keeps by address, and those stay for
// the session as before. A run loop source of the guest's own is given back
// the other way round: its end is a callback of the guest's, its context's
// release, which a device made when the guest let it go and which a source
// kept for the session made never. See ledgerIsWholeFor.
//
// What the table gives back is its own two references and nothing of
// anybody else's. An image a UIImage or a layer still holds stays, its
// handle with it, and takes the table's two again if it is handed over
// again (takeTransientAgain); one nothing holds goes, and the reaper empties
// the entry, so the word the guest may still have reads as nil.
// IOS32_CG_GIVE_BACK=0 keeps them for the session.
static bool givesBackWhatTheGuestLetGo() {
    static const bool on = [] {
        const char* v = getenv("IOS32_CG_GIVE_BACK");
        return !(v && v[0] == '0');
    }();
    return on;
}

static bool givenBackOnceLetGo(const void* obj) {
    if (!ObjCBridge::ledgerIsWholeFor(obj)) return false;
    // What else holds a source -- a loop it is still on -- still does, and its
    // release comes when that lets go.
    if (ObjCBridge::isGuestsOwnRunLoopSource(obj)) return true;
    static const CFTypeID kinds[] = {
        CGImageGetTypeID(), CGDataProviderGetTypeID(), CGColorGetTypeID(),
        CGColorSpaceGetTypeID(), CGPathGetTypeID(), CGGradientGetTypeID(),
        CGFontGetTypeID(),
    };
    const CFTypeID type = CFGetTypeID((CFTypeRef)obj);
    for (CFTypeID k : kinds) {
        if (type == k) return true;
    }
    return false;
}

// The guest has given back its last reference to one of those, or to a
// container it made with callbacks of its own, whose end is the guest's
// business as such a source's is: CoreFoundation gives each member it
// still holds to the release callback, and a guest that puts a strdup of a
// name into a dictionary frees it there. On a device that is inside the
// guest's own last release, so the table's two go before that release reaches
// the container and not at the end of the turn: what the callback uses may be
// gone by then, and the turn is the main thread's.
void ObjCBridge::guestGaveBackWhatItMade(const void* obj) {
    if (!obj || !givesBackWhatTheGuestLetGo()) return;
    if (callsGuestContainerCallbacks(obj)) {
        std::vector<std::pair<uint32_t, void*>> entry;
        {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            auto it = handles_.find(const_cast<void*>(obj));
            if (it == handles_.end() || !isHandle(it->second)) return;
            const uint32_t i = (it->second - kHandleBase) / kHandleStride;
            if (i < objects_retained_.size() && objects_retained_[i]) entry.emplace_back(i, it->first);
        }
        giveBackTheTables(entry);
        return;
    }
    if (!givenBackOnceLetGo(obj)) return;
    // What this side keeps by the object's address goes now, while the
    // address is still this object's.
    cg_.forgetObject(obj);
    std::lock_guard<std::mutex> lock(handles_mutex_);
    auto it = handles_.find(const_cast<void*>(obj));
    if (it == handles_.end() || !isHandle(it->second)) return;
    const uint32_t i = (it->second - kHandleBase) / kHandleStride;
    if (i < objects_retained_.size() && objects_retained_[i]) transient_handles_.push_back(i);
}

// A UIImage first handed over when the picture under it is already one the
// guest was given: +imageWithCGImage: and its like, the wrapper a guest makes
// to show a picture of its own. It holds that picture, so kept for the session
// it kept what the rule above had just let go of. Held for a turn instead, as
// an animation is: nothing caches such an image, so on a device it lived as
// long as somebody held it, and here it lives as long as the pool it came
// out of, the view showing it, or a reference of the guest's that the ledger
// has. An image by name or out of a file is not one of these -- its picture
// has never crossed when the image first does -- and stays as it was.
bool ObjCBridge::imageOverAPictureOfTheGuests(void* obj, const void* cls) {
    static Class const image = objc_getClass("UIImage");
    if (!image || !cls || !givesBackWhatTheGuestLetGo() || !classDescendsFrom(cls, image))
        return false;
    static SEL const picture = sel_registerName("CGImage");
    if (![(id)obj respondsToSelector:picture]) return false;
    void* under = ((void* (*)(id, SEL))objc_msgSend)((id)obj, picture);
    if (!under || !givenBackOnceLetGo(under)) return false;
    std::lock_guard<std::mutex> lock(handles_mutex_);
    return handles_.count(under) != 0;
}

// A reference to an object, where one can still be had.
//
// -retain sent to an object that is deallocating does nothing and says
// nothing: the runtime answers self with the count where it was. The table
// sent it twice and wrote down two references, and for most entries that
// record was only wrong -- the reaper empties the entry when the object goes.
// Not for an entry the end of a turn gives back: two releases for two
// references that were never there, sent after the lock is dropped, which is
// when a reaper that was waiting for it takes the entry and the object's
// -dealloc goes on to free it. The first of them read a block malloc had
// already taken back.
//
// A guest hands this side a dying object as a matter of course. Its -dealloc
// is guest code and self crosses with every send it makes there; a crash
// guard of the era replaces -[UIView dealloc] and its like with code of its
// own that sends a dozen things first; and whatever a dying object lets go of
// can be sent to in turn while it is on its way out.
//
// So the first reference is taken the way a weak reference takes its own: by
// -_tryRetain, which is NSObject's over the runtime's _objc_rootTryRetain,
// which every class that counts through CoreFoundation answers with
// _CFTryRetain, and which says whether it took. A class that counts for
// itself and never said how to try -- a -retain of its own with NSObject's
// -_tryRetain, which would go round it -- is asked whether it is deallocating
// and sent its own -retain if not. What answers neither is retained as it
// always was.
//
// And so is a class, which never goes and is asked nothing. One being made
// is handed over between objc_allocateClassPair and objc_registerClassPair,
// and a method looked up on its metaclass then is the end of the process --
// "no class for metaclass"; -retain never looked one up, because the runtime
// answers it for a class before it sends anything.
//
// And a CoreFoundation object of a type that keeps its own count, which can
// be asked neither question. A data provider and a colour space are such
// types: CoreGraphics counts them through a callback of its own, the bits
// CoreFoundation would read are not a count at all, and a live one answers
// -_tryRetain with NO and -_isDeallocating with YES. Told by the type's class
// record, where the version word's fourth bit is _kCFRuntimeCustomRefCount.
// The class of such an object, __NSCFType, is read off a colour space of this
// side's own (runtime_classes.h) rather than asked for by name.
//
// _CFRuntimeGetClassWithTypeID is not in the SDK: the class record is
// CoreFoundation's own. The published way to tell a type is CFGetTypeID,
// compared with a fixed set of type IDs such as CGDataProviderGetTypeID's
// and CGColorSpaceGetTypeID's, and no fixed set could be shown to answer
// what the bit answers. Measured on macOS 26, after calling the 524
// functions named *GetTypeID that the iOS SDK's .tbd files export and macOS
// has: 31 of the 429 types then registered have the bit. Five of them have a
// type ID function the iOS SDK's headers declare -- CGColorSpace,
// CGDataProvider, ColorSyncProfile, CGRenderingBufferProvider and
// SecIdentity, the last macOS's own (today's SecPolicy, SecTrust,
// SecCertificate and SecKey there do not have it) -- and the iOS SDK
// declares none for the rest (IOHID*, SecCode*, the old keychain's types,
// CGColorTransform, CGBufferProvider). Which have it on iOS was not
// measured. A live object of a type left out of a set would be asked
// -_tryRetain, answer NO and be taken for one on its way out; a dying one of
// a type put in that counts the ordinary way would be retained without
// asking. So the record is read.
extern "C" const void* _CFRuntimeGetClassWithTypeID(CFTypeID type);

static bool countsThroughACallback(void* obj, Class cls) {
    static Class const plain_cf = ios32::plainCFTypeClass();
    if (!plain_cf || !classDescendsFrom((const void*)cls, plain_cf)) return false;
    const void* record = _CFRuntimeGetClassWithTypeID(CFGetTypeID((CFTypeRef)obj));
    return record && (*static_cast<const CFIndex*>(record) & (CFIndex(1) << 3)) != 0;
}

// Neither -_tryRetain nor -_isDeallocating is in the SDK. They are NSObject's
// over libobjc's own, there in the libobjc of the iOS 16.4 simulator runtime
// and of iOS 27.3's, and the SDK declares the same two questions under other
// names, -retainWeakReference and -allowsWeakReference, only as unavailable.
// Nothing published asks them. A weak reference would, but forming one to an
// object on its way out ends the process (see objc_storeWeakOrNil in
// camera_windows_register.mm). The count does not answer either. Measured on
// macOS 26.7.3, inside its -dealloc, an object whose isa is the runtime's
// non-pointer one answers -retainCount and CFGetRetainCount with 0; but one
// whose isa is its class pointer, written as the object's first word, answers
// 1, as a live object with one reference does, and so does a run loop timer
// inside its finaliser; -_isDeallocating answered YES and -_tryRetain NO for
// all three. And asking the count and then sending -retain is two steps where
// -_tryRetain is one: with one thread letting the last reference to each of
// 2,000,000 objects go while another took one, 1,404 to 2,432 of the
// references taken the first way were to objects whose -dealloc ran all the
// same (four runs), and none of those taken with -_tryRetain. So both stay,
// and so does the reference noteRegistration takes to a registrar that
// refuses weak references.
static bool objectIsDeallocating(void* obj) {
    static SEL const dying = sel_registerName("_isDeallocating");
    if (object_isClass((id)obj)) return false;
    Class cls = object_getClass((id)obj);
    return cls && class_respondsToSelector(cls, dying) && !countsThroughACallback(obj, cls) &&
           ((BOOL (*)(id, SEL))objc_msgSend)((id)obj, dying);
}

static bool takeAReferenceIfAlive(void* obj) {
    static SEL const attempt = sel_registerName("_tryRetain");
    static IMP const plain_retain =
        class_getMethodImplementation([NSObject class], @selector(retain));
    static IMP const plain_attempt = class_getMethodImplementation([NSObject class], attempt);
    if (object_isClass((id)obj)) {
        [(id)obj retain];
        return true;
    }
    Class cls = object_getClass((id)obj);
    if (cls && countsThroughACallback(obj, cls)) {
        [(id)obj retain];
        return true;
    }
    if (!cls || !class_respondsToSelector(cls, attempt) ||
        (class_getMethodImplementation(cls, @selector(retain)) != plain_retain &&
         class_getMethodImplementation(cls, attempt) == plain_attempt)) {
        if (objectIsDeallocating(obj)) return false;
        [(id)obj retain];
        return true;
    }
    return ((BOOL (*)(id, SEL))objc_msgSend)((id)obj, attempt);
}

// Said for the first few, with the class: which objects cross on their way
// out is worth a line.
static void sayHandedOverDying(void* obj, const char* where) {
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
        NSLog(@"ios32: a %s was handed over while it was deallocating (%s); its handle "
              @"holds no reference and goes when it does",
              object_getClassName((id)obj), where);
    }
}

static bool heldToTheLast(void* obj);  // see sweepLastHeld

// The guest's last reference, given back: the table's two go with it, on the
// thread that let go, so that what the object holds is taken apart then and
// there. But for what holds nothing, on the main thread. See heldForATurn.
void ObjCBridge::tableLetsGoWithTheGuest(const void* obj) {
    const void* const cls = nativeClassOf(obj);
    if (!heldForATurn(obj, cls) || (heldOnThisThread(cls) && holdsNothingOfTheGuests(cls))) return;
    tableLetsGoOf(obj);
}

// The table's two of one object, given back now.
void ObjCBridge::tableLetsGoOf(const void* obj) {
    std::vector<std::pair<uint32_t, void*>> entry;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        auto it = handles_.find(const_cast<void*>(obj));
        if (it == handles_.end() || !isHandle(it->second)) return;
        const uint32_t i = (it->second - kHandleBase) / kHandleStride;
        if (i < objects_retained_.size() && objects_retained_[i]) entry.emplace_back(i, it->first);
    }
    if (!entry.empty()) giveBackTheTables(entry);
}

void ObjCBridge::sweepTransientHandles() {
    if (shut_down_ || died_) return;
    std::vector<std::pair<uint32_t, void*>> look;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        std::vector<const void*> let_go;
        if (any_let_go_.exchange(false, std::memory_order_acq_rel)) {
            std::lock_guard<std::mutex> held(let_go_mutex_);
            let_go.swap(let_go_);
        }
        for (const void* p : let_go) {
            auto it = handles_.find(const_cast<void*>(p));
            if (it != handles_.end() && isHandle(it->second) && heldForATurn(p, nativeClassOf(p)))
                transient_handles_.push_back((it->second - kHandleBase) / kHandleStride);
        }
        if (transient_handles_.empty() && last_held_.empty() && !any_gone_.load()) return;
        look.reserve(transient_handles_.size());
        for (uint32_t i : transient_handles_) {
            if (i < objects_.size() && objects_[i] && i < objects_retained_.size() &&
                objects_retained_[i]) {
                look.emplace_back(i, objects_[i]);
            }
        }
        transient_handles_.clear();
    }
    giveBackTheTables(look);
    if (any_gone_.load(std::memory_order_acquire)) {
        const BridgeSection section(*this);
        dropRecordsOfTheGone();
    }
}

// The table's two references to each of these entries, where the guest has
// none of its own.
void ObjCBridge::giveBackTheTables(const std::vector<std::pair<uint32_t, void*>>& look) {
    // The ledger after the table, never inside it: see forgetHandle.
    std::vector<std::pair<uint32_t, void*>> owned, free_of;
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        for (const auto& e : look) (guest_owed_.count(e.second) ? owned : free_of).push_back(e);
    }
    std::vector<std::pair<void*, int>> give;
    std::vector<std::pair<uint32_t, void*>> gone;
    std::vector<uint32_t> fresh;
    size_t dying = 0;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        for (const auto& e : free_of) {
            if (objects_[e.first] == e.second && objects_retained_[e.first]) {
                // Not what is no longer an object: one that went with no
                // reaper to say so, whose block's first word is malloc's now.
                // Asked the careful way, which sends nothing; its entry is
                // emptied below as its reaper would have emptied it.
                if (!isNativeObject(e.second)) {
                    objects_retained_[e.first] = 0;
                    gone.push_back(e);
                    continue;
                }
                // And not one that is on its way out. Whatever the entry
                // says, a deallocating object has no reference of the table's
                // to give back -- one that held would have kept it -- and its
                // reaper is at most waiting for this lock: asked under it,
                // while the entry still names the object, the object has not
                // been freed yet. The entry is left to that reaper, holding
                // nothing.
                if (objectIsDeallocating(e.second)) {
                    objects_retained_[e.first] = 0;
                    ++dying;
                    continue;
                }
                objects_retained_[e.first] = 0;
                transient_dropped_.insert(e.first);
                // All but one, of an object that would go without a word:
                // see sweepLastHeld, which has the one from here. Both, where
                // the entry has that one already and these were taken again.
                int back = 2;
                if (heldToTheLast(e.second)) {
                    if (last_held_.insert(e.first).second) {
                        last_held_queue_.push_back(e.first);
                        back = 1;
                    }
                    fresh.push_back(e.first);
                }
                give.emplace_back(e.second, back);
            }
        }
    }
    for (const auto& e : gone) forgetHandle(kHandleBase + e.first * kHandleStride, e.second);
    if (dying || !gone.empty()) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
            NSLog(@"ios32: the end of a turn found %zu deallocating and %zu already gone "
                  @"among the objects the handle table had down as held; nothing was "
                  @"given back to those",
                  dying, gone.size());
        }
    }
    // Outside the lock: the last release takes the object apart, its
    // delegate and values with it -- the guest's own objects, whose -dealloc
    // is guest code -- and the reaper takes the lock to empty the entry.
    // IOS32_TURNWATCH=<part of a class's name> says which of them nobody else
    // had: what goes here is what only the table was keeping.
    static const char* const watch = getenv("IOS32_TURNWATCH");
    for (const auto& e : give) {
        if (__builtin_expect(watch != nullptr, 0) &&
            strstr(object_getClassName((id)e.first), watch) &&
            CFGetRetainCount((CFTypeRef)e.first) <= e.second) {
            NSLog(@"ios32: turn: only the table had %#x, a %s %p", existingHandleFor(e.first),
                  object_getClassName((id)e.first), e.first);
        }
        for (int n = 0; n < e.second; ++n) [(id)e.first release];
    }
    if (!give.empty() && transient_given_back_.fetch_add(give.size()) == 0) {
        NSLog(@"ios32: the handle table gave back its references to %zu object%s at the "
              @"end of a turn",
              give.size(), give.size() == 1 ? "" : "s");
    }
    // After those: an image given back above has let go of its provider.
    sweepLastHeld(fresh);
}

// The last reference to an object that goes without emptying its entry.
//
// A data provider and a colour space keep their own count and are freed by
// CoreGraphics, which takes no association off: the reaper every entry is
// emptied by never runs for them (see entryOutlivedItsObject, and
// countsThroughACallback for how the type is told; those two are the ones a
// guest is handed as a matter of course, and every type with the bit is
// held the same way -- on the Mac a SecIdentity, which a credential hands
// over, and a ColorSyncProfile have it too). Given back both of the
// table's references, such an object went whenever its last holder let go --
// the image made from it, usually -- and nothing could say when: the entry
// went on naming the address for the rest of the session, one for every
// provider a guest made and released, which for a game that builds its
// pictures from bytes is one for every picture.
//
// So the end of a turn gives back one of the two and the table keeps the
// other, and looks at the count at the end of each turn after. While
// anything else holds the object it is not the table's business. Once the
// count is one, the reference left is the table's own and nobody else has
// one: the entry is emptied, as its reaper would have emptied it, the
// associations are taken off, which is where that reaper goes, and the
// table's reference is given back -- the object's end, a turn's end later at
// most than it would have been. Nothing is asked of an address the table
// holds no reference to; the count is read while the table's own keeps the
// object alive, and the entry is emptied before the release and never after.
//
// A count of one cannot grow behind the table's back by anything that plays
// by the rules: a reference is taken by somebody who holds one or was handed
// the object by somebody who does, and nobody does. The guest holds a handle
// and no reference -- the ledger said so, which is how the entry came to be
// given back -- and a handle is turned into the address through the entry,
// which is emptied under the same lock the count is read under: it reads as
// nil from there, as the handle of anything that has gone does. If
// CoreGraphics kept such an object in a table of its own without a
// reference and handed it out again in the moment between the count and the
// release, the object would live on without its entry and be filed anew when
// it next crossed; nothing freed is touched either way.
//
// The careful question first, outside the lock, because it costs a trap into
// the kernel: whether what is there is still a CoreFoundation object with
// its header. Something that took a reference it was not owed can have taken
// the table's, and then the count is not there to read. So not every entry
// every turn where there are many: the ones given back this turn, which is
// where a provider made and released within a turn ends as it did, and then
// the longest-unlooked-at of the rest, a quarter of them or 256, whichever is
// more -- all of them every turn for a guest with fewer than that, and every
// one within four turns for any. A shared colour space answers a count of
// four thousand million and stays.
//
// IOS32_HELD_TO_LAST=0 gives both back as before.
static bool holdsToTheLast() {
    static const bool on = [] {
        const char* v = getenv("IOS32_HELD_TO_LAST");
        return !(v && v[0] == '0');
    }();
    return on;
}

// Asked of an object the caller has found to be one.
static bool heldToTheLast(void* obj) {
    if (!holdsToTheLast() || object_isClass((id)obj)) return false;
    Class cls = object_getClass((id)obj);
    return cls && countsThroughACallback(obj, cls);
}

// Whether an address still holds what such an entry was made for: an object
// of CoreFoundation's own class, with the word CoreFoundation keeps its type
// and flags in, which a freed block has lost (see cfHeaderIsGone). Both words
// in one read that cannot fault, and nothing sent.
static bool stillHasItsHeader(const void* obj) {
    static Class const plain_cf = ios32::plainCFTypeClass();
    uintptr_t words[2] = {0, 0};
    vm_size_t got = 0;
    if (!plain_cf ||
        vm_read_overwrite(mach_task_self(),
                          static_cast<vm_address_t>(reinterpret_cast<uintptr_t>(obj)),
                          sizeof words, reinterpret_cast<vm_address_t>(words),
                          &got) != KERN_SUCCESS ||
        got != sizeof words) {
        return false;
    }
    const void* cls = classInIsa(words[0]);
    return isRegisteredClass(cls) && classDescendsFrom(cls, plain_cf) && words[1] != 0;
}

void ObjCBridge::sweepLastHeld(const std::vector<uint32_t>& fresh) {
    std::vector<std::pair<uint32_t, void*>> ask;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        if (last_held_.empty()) {
            last_held_queue_.clear();
            return;
        }
        auto consider = [&](uint32_t i) {
            if (i < objects_.size() && objects_[i] && i < objects_retained_.size() &&
                !objects_retained_[i]) {
                ask.emplace_back(i, objects_[i]);
            }
        };
        for (uint32_t i : fresh) {
            if (last_held_.count(i)) consider(i);
        }
        size_t turn = std::max<size_t>(256, last_held_queue_.size() / 4);
        if (turn > last_held_queue_.size()) turn = last_held_queue_.size();
        for (size_t n = 0; n < turn; ++n) {
            const uint32_t i = last_held_queue_.front();
            last_held_queue_.pop_front();
            // One that was emptied meanwhile leaves the queue here.
            if (!last_held_.count(i)) continue;
            last_held_queue_.push_back(i);
            consider(i);
        }
    }
    if (ask.empty()) return;
    std::sort(ask.begin(), ask.end());
    ask.erase(std::unique(ask.begin(), ask.end()), ask.end());
    std::vector<uint8_t> there(ask.size(), 0);
    for (size_t k = 0; k < ask.size(); ++k) {
        there[k] = stillHasItsHeader(ask[k].second);
    }
    std::vector<std::pair<uint32_t, void*>> last, gone;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        for (size_t k = 0; k < ask.size(); ++k) {
            const uint32_t i = ask[k].first;
            void* const obj = ask[k].second;
            if (!last_held_.count(i) || i >= objects_.size() || objects_[i] != obj ||
                objects_retained_[i]) {
                continue;
            }
            if (there[k] && CFGetRetainCount((CFTypeRef)obj) != 1) continue;
            // The entry, emptied here as forgetHandle empties one: nothing
            // finds the object through it from this line on.
            auto named = handles_.find(obj);
            if (named != handles_.end() && named->second == kHandleBase + i * kHandleStride)
                handles_.erase(named);
            objects_[i] = nullptr;
            ++handles_outlived_;
            transient_dropped_.erase(i);
            last_held_.erase(i);
            (there[k] ? last : gone).emplace_back(i, obj);
        }
    }
    // What forgetHandle does after the table, for both kinds; and for the
    // ones that are there, the end. Outside the lock: the last release runs
    // the provider's release callback, which can be the guest's.
    for (const auto& e : gone) forgetHandle(kHandleBase + e.first * kHandleStride, e.second);
    for (const auto& e : last) {
        cg_.forgetObject(e.second);
        forgetHandle(kHandleBase + e.first * kHandleStride, e.second);
        t_entry_emptied_by_hand = e.second;
        objc_removeAssociatedObjects((id)e.second);
        t_entry_emptied_by_hand = nullptr;
        [(id)e.second release];
    }
    if (!gone.empty()) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
            NSLog(@"ios32: %zu of the objects the handle table held one last reference "
                  @"to had gone all the same; their entries are emptied and nothing "
                  @"was given back to those",
                  gone.size());
        }
    }
    if (!last.empty() && last_held_let_go_.fetch_add(last.size()) == 0) {
        NSLog(@"ios32: the handle table let go of the last reference to %zu object%s of "
              @"a type that goes without emptying its entry (a data provider, a "
              @"colour space), and emptied the entr%s itself",
              last.size(), last.size() == 1 ? "" : "s", last.size() == 1 ? "y" : "ies");
    }
}

size_t ObjCBridge::handleEntriesNaming() const {
    std::lock_guard<std::mutex> lock(handles_mutex_);
    size_t n = 0;
    for (size_t i = 1; i < objects_.size(); ++i) n += objects_[i] != nullptr;
    return n;
}

size_t ObjCBridge::handleEntriesHeldToTheLast() const {
    std::lock_guard<std::mutex> lock(handles_mutex_);
    return last_held_.size();
}

// An entry the end of a turn gave back, whose address is no longer the
// object's it was made for.
//
// An entry is emptied by its reaper, an object held by association that goes
// when the object does. Not every object takes its associations with it. A
// CoreFoundation type that keeps its own count (see countsThroughACallback)
// is freed by its own callback, which knows nothing of the runtime's: a data
// provider and a colour space go and their reapers are never run. Both are
// kinds the table gives back once the guest has let go (givenBackOnceLetGo),
// so each one a guest makes and releases -- one for every picture it builds
// from bytes -- left an entry that held nothing, was down as given back, and
// named an address malloc then gave to somebody else.
//
// What came to that address next and crossed was taken for the provider:
// handleFor found the entry, saw it had been given back, and took the table's
// two again without looking. A guest can exchange -[__NSCFArray
// objectAtIndex:] with a method of its own, so every array in the process is
// read through guest code, CFNetwork's among them, on CFNetwork's threads --
// and those are made with no callbacks and hold C++ objects, whose first word
// is a vtable. Asked for its class, the vtable was walked as one, its second
// slot as its superclass, and the launcher died in class_getSuperclass on a
// function's instructions. Sent -retain instead, as it was before the class
// was asked for, a block is retained by whatever the runtime makes of its
// first word, and the entry then says the table holds two: the end of the
// turn releases twice a block its owner may have freed by then.
//
// So before anything is taken again the address is read, the careful way,
// which sends nothing: what is there must be an object of a class the runtime
// knows, and of the class the entry was made for or one below it -- the word
// the guest reads through the handle names that class, and a subclass made
// under an object while it lives, as key-value observing makes one, is still
// that object. Anything else has only the address in common with what the
// entry named. A word of the guest's that is not a class's handle, or no
// word, decides nothing, and the object is taken as it was.
bool ObjCBridge::entryOutlivedItsObject(uint32_t handle, void* obj) {
    if (reinterpret_cast<uintptr_t>(obj) >> 63) return false;
    const void* now = nativeClassOf(obj);
    const void* made_for = nullptr;
    if (now && isHandle(handle) && !shut_down_ && !died_) {
        const uint32_t word = memory_.read<uint32_t>(handle);
        void* named = word && isHandle(word) ? objectFor(word) : nullptr;
        if (named && isRegisteredClass(named)) made_for = named;
    }
    const bool outlived =
        !now || (made_for && !classDescendsFrom(now, (Class)const_cast<void*>(made_for)));
    if (outlived) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
            uintptr_t first = 0;
            const bool read = readIsa(obj, &first);
            NSLog(@"ios32: %p was handed over under handle %#x, made for %s%s that "
                  @"went without its entry being emptied; what is there now is %s%s "
                  @"(first word %#lx%s). The old handle names nothing from here, and "
                  @"this is filed for what it is",
                  obj, handle, made_for ? "a " : "an object",
                  made_for ? class_getName((Class)const_cast<void*>(made_for)) : "",
                  now ? "a " : "no object",
                  now ? class_getName((Class)const_cast<void*>(now)) : "",
                  (unsigned long)first, read ? "" : ", unreadable");
        }
    }
    return outlived;
}

// An entry the sweep gave back, crossing again: the object is alive -- it is
// being handed over -- so the table takes its two again, and the next turn's
// end looks at it as it did the first. Taken before the entry is touched, so
// that a sweep on another thread can never give back references that are not
// there yet; and given back at once if the entry was taken care of meanwhile.
//
// Unless it is crossing on its way out, when there is nothing to take: the
// entry stays as the sweep left it, holding nothing, and the reaper has it
// next.
void ObjCBridge::takeTransientAgain(uint32_t handle, void* obj) {
    const void* const cls = nativeClassOf(obj);
    if (!heldOnThisThread(cls) && heldForATurn(obj, cls)) return;
    // Nothing is asked of what is not an object: handleFor has looked already
    // (entryOutlivedItsObject), and this is here for whoever calls it next.
    if (!isNativeObject(obj)) return;
    if (!takeAReferenceIfAlive(obj)) {
        sayHandedOverDying(obj, "its handle had been given back at a turn's end");
        return;
    }
    [(id)obj retain];
    bool kept = false;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        const uint32_t i = (handle - kHandleBase) / kHandleStride;
        if (i < objects_.size() && objects_[i] == obj && i < objects_retained_.size() &&
            !objects_retained_[i] && transient_dropped_.erase(i)) {
            objects_retained_[i] = 1;
            transient_handles_.push_back(i);
            kept = true;
        }
    }
    if (!kept) {
        [(id)obj release];
        [(id)obj release];
    }
}

// A tagged number of a 64-bit integer that fits in 32 bits, as the tagged
// SInt32 of the same value; null for anything else. `obj` has the tagged bit.
static void* narrowedHostNumber(void* obj) {
    static Class const tagged_number = [] {
        const int64_t one = 1;
        CFNumberRef n = CFNumberCreate(nullptr, kCFNumberSInt64Type, &one);
        Class c = (reinterpret_cast<uintptr_t>(n) >> 63) ? object_getClass((id)n) : Nil;
        if (n) CFRelease(n);
        return c;
    }();
    if (!tagged_number || object_getClass((id)obj) != tagged_number) return nullptr;
    CFNumberRef n = static_cast<CFNumberRef>(obj);
    if (CFNumberGetType(n) != kCFNumberSInt64Type) return nullptr;
    int64_t v = 0;
    CFNumberGetValue(n, kCFNumberSInt64Type, &v);
    if (v < INT32_MIN || v > INT32_MAX) return nullptr;
    const int32_t w = static_cast<int32_t>(v);
    CFNumberRef narrow = CFNumberCreate(nullptr, kCFNumberSInt32Type, &w);
    if (narrow && !(reinterpret_cast<uintptr_t>(narrow) >> 63)) {
        // Not tagged after all: nothing would hold it, so the guest is
        // handed the number as it was.
        CFRelease(narrow);
        return nullptr;
    }
    return const_cast<void*>(static_cast<const void*>(narrow));
}

uint32_t ObjCBridge::handleFor(void* obj) {
    if (!obj) return 0;
    // This can re-enter: every path below that sends an object anything can
    // reach guest code, and the first thing guest code does with a receiver is
    // ask for its handle. Where the answer is already in a table that is a
    // lookup and stops; where it is not, it is a loop, and a loop here does
    // not fail anywhere it can be reported -- it runs to the guard page, and
    // the crash report says "Could not determine thread index for stack guard
    // region" with a thousand identical frames above anything that names the
    // object. Registering before sending is the rule (see guestShellFor,
    // which broke it); this is the backstop for the next place that does.
    struct Depth {
        static int& count() {
            static thread_local int n = 0;
            return n;
        }
        Depth() { ++count(); }
        ~Depth() { --count(); }
    } depth;
    if (Depth::count() > 64) {
        static uint64_t deep = 0;
        if (++deep <= 5) {
            NSLog(@"ios32: handleFor is %d deep on %s; the guest is told nil",
                  Depth::count(),
                  nativeClassOf(obj) ? object_getClassName((id)obj) : "?");
        }
        return 0;
    }
    // A handle of this table's own, handed back as though it were a host
    // object. No object lives below 4 GiB -- __PAGEZERO is the whole of it --
    // so a live handle's number arriving here is a word that was already in
    // the guest's terms. Making a handle *for* it filed the word as a host
    // object, and the next send through that handle read it as one: a guest's
    // errors, 0x4c0015a4 coming back as 0x4c0015a8 and the launcher dying in
    // object_getClass. Only a live handle, though, and not every small value:
    // an opaque token is allowed to be one -- an AudioConverterRef is
    // 0x161de000 -- and it is filed here like any other.
    {
        const uintptr_t v = reinterpret_cast<uintptr_t>(obj);
        if (v < (1ull << 32)) {
            const bool ours = isHandle(static_cast<uint32_t>(v)) &&
                              objectFor(static_cast<uint32_t>(v));
            if (ours) {
                // Whatever it stands for may have reached the table before its
                // class could be named, and a guest that kept the word -- in a
                // container of plain pointers -- hands it back here rather
                // than the object: an NSDictionary of Swift values is one.
                nameHandleWord(static_cast<uint32_t>(v), objectFor(static_cast<uint32_t>(v)));
                static std::atomic<uint64_t> told{0};
                if (told.fetch_add(1, std::memory_order_relaxed) < 3) {
                    NSLog(@"ios32: handleFor was handed %#lx, a live handle; answered "
                          @"as itself, from:\n%@",
                          (unsigned long)v, [NSThread callStackSymbols]);
                }
                return static_cast<uint32_t>(v);
            }
            // And the guest's own address of a live object in the window --
            // the word a container of plain pointers holds, handed back by a
            // framework as an id. A guest's map can be a CFDictionary whose value
            // callbacks are its own, so it holds the guest's words, and the
            // guest walks it with -objectEnumerator: the enumerator answered
            // 0x40005ab0, an object's guest address, and a handle made for that
            // as a host pointer named __PAGEZERO, so the first send to the
            // object stopped the launch. The same object reached by its host
            // address is answered with this word below; reached by this word it
            // is answered with the word. Read by nativeClassOf, which only
            // reads the isa and only accepts a class this process has
            // registered, so a plain struct in the same kind of container --
            // one whose first word is a double -- is filed as before.
            if (v >= 0x1000 && !Loader::isTrap(static_cast<uint32_t>(v)) &&
                memory_.isMapped(static_cast<uint32_t>(v)) &&
                memory_.regionEnd(static_cast<uint32_t>(v)) >= v + 8 &&
                nativeClassOf(memory_.host(static_cast<uint32_t>(v)))) {
                return static_cast<uint32_t>(v);
            }
            // And the address of a constant string in the guest's image, which
            // is the same kind of word: the guest's name for an object this
            // side answers with one of its own. An enumerator over a
            // container of plain pointers hands it back as it went in; filed
            // as a host object it was a handle to 32-bit bytes in the image.
            if (image_objects_.count(static_cast<uint32_t>(v))) return static_cast<uint32_t>(v);
        }
    }
    // A pointer no allocation in this process could be: userspace here is the
    // low 47 bits, and above them only a tagged pointer is legal and that sets
    // the top one.
    //
    // -[NSObject performSelector:withObject:withObject:] promises an `id`
    // whatever it is given, and cocos2d gives it ccTouchEnded:withEvent:,
    // which returns nothing at all -- so what came back was a register the
    // callee never set, holding this side's own reading of the guest's r0 and
    // r1 as one 64-bit word. The retain below dereferences it, and that ended
    // the host inside libobjc on the first tap of the menu, several frames
    // under anything that could name the send.
    // A word with the tagged bit that the runtime gives no class is not a
    // tagged pointer: it is two 32-bit registers read as one id -- a guest
    // method answering something other than the object its encoding says.
    // Filed, it was a handle whose every send failed as "no class this side
    // can vouch for". The guest is told nil, as the one register it would have
    // read on its phone could not be anything this side can name either.
    if ((reinterpret_cast<uintptr_t>(obj) >> 63) && !object_getClass((id)obj)) {
        static std::atomic<uint64_t> told{0};
        if (told.fetch_add(1, std::memory_order_relaxed) < 3) {
            NSLog(@"ios32: handleFor was handed %p, which has the tagged bit and no "
                  @"class; the guest is told nil, from:\n%@",
                  obj, [NSThread callStackSymbols]);
        }
        return 0;
    }
    // A number this side made of a 64-bit integer an int holds is an int to
    // the guest. 32-bit Foundation makes the integers it makes -- a property
    // list's and JSON's, a formatter's, key-value coding's of an NSInteger or
    // an NSUInteger, +numberWithUnsigned...: of one that fits -- as SInt32s:
    // an iPhone 5 on iOS 9 answers -objCType "i", CFNumberGetType 3 and a byte
    // size of 4 for every one of those holding 7, where this side's are
    // SInt64s, `q`, 4 and 8. Only a tagged number: every one this side's
    // frameworks make of a value an int holds is tagged, and a number the
    // guest itself made of a long long -- +numberWithLongLong:, CFNumberCreate
    // of kCFNumberSInt64Type, which a device leaves an SInt64 -- is made on the
    // heap so that it is not narrowed here (see the arm in msgSendBody and
    // foundation_typed_values.mm). The int is tagged as well, so nothing is
    // held of either.
    if (reinterpret_cast<uintptr_t>(obj) >> 63) {
        if (void* narrow = narrowedHostNumber(obj)) obj = narrow;
    }
    // A stand-in for a guest Swift object is that object, as far as the guest
    // is concerned: it never sees the stand-in and must not start.
    if (uint32_t g = swiftObjectOf(obj)) return g;
    // A class this side synthesised is, to the guest, the class_t it was made
    // from. Handing back a handle instead gave libswiftCore something it could
    // not read: it asked _TtCs24_ContiguousArrayStorage1 for its class and
    // dereferenced the answer sixteen bytes in.
    {
        auto sg = synthesised_guest_.find(obj);
        if (sg != synthesised_guest_.end()) return sg->second;
    }
    // A framework class a Swift guest has already been given as memory. The
    // same value has to come back every time or its own comparisons stop
    // agreeing with themselves.
    //
    // Only where the guest carries a Swift runtime. Elsewhere a shadow is made
    // for one place alone -- the superclass word of the guest's own class_t,
    // which code walks as memory; see bindClasses -- and the class's handle
    // stays what everything else is given, so that a class reference and a
    // class asked for at run time are still the same word.
    if (swift_present_) {
        auto sh = shadow_classes_.find(obj);
        if (sh != shadow_classes_.end()) return sh->second;
    }
    // Any class at all, once the guest has brought libraries of its own. It
    // reads a class rather than messaging it, so a handle is a number it will
    // dereference -- and which class it happens to be holding is not
    // something this side can predict. Instances are untouched: those it does
    // message, and a handle is the right answer for one.
    // The window test first, and not only for tidiness: isRegisteredClass has
    // to ask the runtime the first time it sees an address, and every object
    // the guest allocates is an address it has never seen. A pointer inside
    // the guest window is not a host class -- it cannot be, the window is the
    // guest's own mapping -- so the question does not have to be asked at all.
    const bool in_window =
        static_cast<const uint8_t*>(obj) >= memory_.base() &&
        static_cast<const uint8_t*>(obj) < memory_.base() + GuestMemory::kAddressSpace;
    if (swift_present_ && !in_window && isRegisteredClass(obj)) {
        if (uint32_t shadow = guestShadowClass(obj)) return shadow;
    }
    // And an instance gets a head it can read, for the same reason. Only for
    // an object this side can name the class of: anything else is a token
    // that was never an object, and giving it a head would say otherwise.
    if (swift_present_) {
        // Through guestShellFor rather than the table, so that a shell handed
        // out a second time is checked the way one handed out the first time
        // is. It makes no shell that is not there already -- the object is not
        // one of this side's registered classes by this point, or the branch
        // above would have taken it -- and it is where the isa a guest is
        // about to walk is verified. See guestShellFor.
        if (object_shells_.count(obj)) return guestShellFor(obj);
    }
    // Anything allocated inside the guest window is already representable in
    // 32 bits: the guest address is just the offset from the window base.
    if (in_window) {
        // Kept alive if the guest is being handed it by an initialiser. The
        // table's retain below is never taken for an object in the window,
        // and a guest's static initialiser may keep what it is given in a
        // static without one: on a device that code runs before main() with
        // no pool, so the autoreleased object leaks and the static stays
        // good for the life of the process. Here the host's pool drained it.
        // A guest's initialiser can keep [NSArray arrayWithObjects:...] so,
        // and later send -objectAtIndex: to whatever the address became next:
        // a CCArray, then an __NSDictionaryI.
        // The retain outside the lock: a framework's thread may be asking
        // for a handle at the same moment, and nothing is sent anything with
        // a lock of this table's held.
        if (__builtin_expect(initialisers_running_, 0) && nativeClassOf(obj)) {
            bool fresh;
            {
                std::lock_guard<std::mutex> lock(held_for_initialisers_mutex_);
                fresh = held_for_initialisers_.insert(obj).second;
            }
            if (fresh) [(id)obj retain];
        }
        return static_cast<uint32_t>(static_cast<const uint8_t*>(obj) - memory_.base());
    }
    // Only now: a pointer into the window above is plausible whatever its
    // numeric value, and the window is wherever the host's mmap put it. On
    // this simulator that was 0x2480ac00000000, so every instance
    // _class_createInstance and _NSCopyObject build in the guest heap was
    // called implausible and the guest was handed nil for it -- which is a
    // Swift array's storage, among other things, and the guest read an isa
    // out of the nil.
    uintptr_t addr = reinterpret_cast<uintptr_t>(obj);
    if (addr >= (uintptr_t(1) << 47) && !(addr >> 63)) {
        static uint64_t implausible = 0;
        if (++implausible <= 20) {
            NSLog(@"ios32: %p cannot be an object; the guest is told nil", obj);
        }
        return 0;
    }
    // A constant string already has a guest address: the one it occupies in
    // the image. Returning that keeps guest pointer comparisons working.
    uint32_t had = 0;
    bool again = false;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        auto it = handles_.find(obj);
        if (it != handles_.end()) {
            had = it->second;
            again = !transient_dropped_.empty() &&
                    transient_dropped_.count((had - kHandleBase) / kHandleStride) != 0;
        }
    }
    // Unless the entry is no longer this address's: see entryOutlivedItsObject.
    // It is forgotten as its reaper would have forgotten it, and what has the
    // address now is filed below as whatever it is.
    if (had && again && entryOutlivedItsObject(had, obj)) {
        forgetHandle(had, obj);
        had = 0;
    }
    if (had) {
        nameHandleWord(had, obj);
        if (again) takeTransientAgain(had, obj);
        return had;
    }
    // The table has to own a reference. A guest holding the 32-bit token is
    // invisible to the native runtime, so without this an autoreleased object
    // handed to the guest dies at the next pool drain and the token becomes a
    // dangling pointer -- which is exactly what happened the first time the
    // guest drained its pool.
    //
    // This leaks: the guest's own release will not free the object. It is also
    // not a guarantee -- see Ios32HandleReaper, which is what notices when the
    // object goes regardless.
    //
    // Nothing is sent anything while the class list is being built. Sending a
    // freshly registered class so much as `retain` is what makes the runtime
    // run its +initialize, and at that point the classes that method messages
    // are the ones still to come: they resolve to raw guest addresses rather
    // than to objects, and asking one what kind of thing it is took the host
    // down inside libobjc rather than failing anywhere it could be reported.
    // The class is given its handle here all the same, so nothing later has to
    // make one and nothing later sends it anything either.
    //
    // Everywhere else the send stays. It is also how a framework class comes
    // to be initialised before the bridge calls one of its methods: the bridge
    // resolves the IMP and calls it directly, which is a lookup the runtime
    // never sees and never initialises anything for.
    //
    // NSAutoreleasePool is the one Foundation class that raises rather than
    // being retained, and the guest holds exactly one of those.
    //
    // And not everything given a handle is an object at all. AudioConverterRef,
    // AUGraph, MusicPlayer and ExtAudioFileRef are opaque pointers to plain
    // allocations -- AudioConverterNew answers one at 0x6477000 and its first
    // eight bytes are not a class -- so `retain` reads an isa out of whatever
    // is there and branches through it. Every one of those is a token the
    // guest can hold, and none of them is autoreleased or freed by anything
    // but its own Dispose, which is what the retain below is for.
    const void* obj_class = nativeClassOf(obj);
    // A wrapper this side made for one of the guest's blocks is, to the guest,
    // that block. Handing it a handle instead gave it a token it would branch
    // through: a block put into a host container comes back out of it, and the
    // guest calls the fourth word of what it is given. Asked of a global block
    // only, because that is the class every wrapper has and reading a
    // descriptor out of anything else is not safe.
    //
    // Before the Swift shell, not after it. A shell is sixteen bytes with an
    // isa and nothing else, so a guest that carries Swift and enumerated a
    // host array of its own blocks called the word at +12 of a shell, which
    // is zero: a guest that ran every continuation of its tasks through it
    // died at pc 0.
    //
    // The global block class is the storage Block.h declares for it
    // (runtime_classes.h), not a class asked for by name.
    {
        static Class global_block = ios32::globalBlockClass();
        // Or the class of a wrapper made for a block that is only held,
        // which is laid out the same way; see Ios32HeldBlock.
        static Class held_block = objc_getClass("Ios32HeldBlock");
        if (obj_class && (obj_class == (const void*)global_block ||
                          obj_class == (const void*)held_block)) {
            if (uint32_t guest = guestBlockAddress(obj)) return guest;
        }
    }
    if (swift_present_) {
        if (uint32_t shell = guestShellFor(obj)) return shell;
    }
    // And a managed object of one of the guest's own classes, which Core Data
    // allocated on the native heap -- see guestAllocWithZone, which leaves
    // them to it. The guest reads and writes its own ivars as memory, through
    // its synthesised getters and objc_setProperty alike, and a handle has
    // nothing behind it but the next handle's word: a guest's managed object
    // read a timer ivar out of the handle table, got a placeholder string, and
    // sent it -invalidate. A shell is laid out as the guest's class says, and
    // is the one place those ivars live.
    if (!swift_present_ && obj_class && managedObjectOfAGuestClass(obj_class)) {
        if (uint32_t shell = guestShellFor(obj)) return shell;
    }
    // And a thread object the guest did not make, for a guest with a thread
    // class of its own that keeps something in each instance.
    //
    // +[NSThread currentThread] answers the framework's own NSThread on the
    // main thread and on every thread a framework started, and code of the
    // era reads its subclass's ivars off whatever that answers, as off one
    // of its own. An engine can keep each thread's context in an ivar of its
    // NSThread subclass, write the main thread's there at launch -- into
    // the main thread's NSThread, which is no instance of that subclass --
    // and read the current thread's back at every switch between its
    // threads. On a device that works by where malloc put the object: an
    // NSThread was 52 bytes in a 64-byte block, the subclass's three words
    // start at 52, and the word written is the word read.
    //
    // A handle has nothing behind it but the next handle's word. The context
    // was written over one, and what came back at the next switch was a
    // class: the engine took it for its thread, walked the handle table as
    // that thread's list of references, and went round the metaclasses until
    // the step limit ended the launch with the engine's one mutex still
    // held, where every thread it started then waited.
    //
    // So such an object is a shell, with room for the guest's largest thread
    // class and zeroes in it -- which is what the slack of a fresh block
    // reads as, and what a thread nobody gave a context has to read as.
    // Asked of the shells first: the same object is asked for at every
    // switch, and the answer for one that has a shell is that shell.
    if (!swift_present_ && obj_class &&
        (object_shells_.count(obj) || plainThreadShellBytes(obj_class))) {
        if (uint32_t shell = guestShellFor(obj)) return shell;
    }
    // Nothing on record of what was at this address before it. A thread that is
    // not in the section leaves it to the next that is.
    if (bridge_depth_ > 0) dropRecordsOfTheGone();
    const bool object = obj_class != nullptr || isNativeObject(obj);
    // Asked before the entry is made, and outside the lock: it sends.
    const bool over_a_picture =
        object && !registering_ && imageOverAPictureOfTheGuests(obj, obj_class);
    bool took = false;
    // Of an object the table holds nothing of on this thread, one reference
    // until the entry is made and its reaper is in place: see heldForATurn.
    bool passing = false;
    if (object && !registering_) {
        static Class pool_class = objc_getClass("NSAutoreleasePool");
        // Two references, not one. One is the table's own, as ever. The other
        // absorbs a count that comes up short somewhere in two runtimes'
        // worth of mirrored retains: a guest's first screen lost a real host
        // view out of a live subview array -- the crash's receiver was a freed
        // malloc block with the free list's obfuscated link where the isa had
        // been -- and one spurious release is exactly the kind of wound a
        // session cannot be audited out of from here. The cost is a leak per
        // handle on top of the leak per handle the table always was, and the
        // reaper still notices anything that dies regardless.
        //
        // And none where none can be had: an object handed over while it is
        // deallocating gets its handle and no references, and the entry says
        // so -- see takeAReferenceIfAlive. The reaper below still empties it.
        if (!classDescendsFrom(obj_class, pool_class)) {
            if (takeAReferenceIfAlive(obj)) {
                if (heldOnThisThread(obj_class) || !heldForATurn(obj, obj_class)) {
                    [(id)obj retain];
                    took = true;
                } else {
                    passing = true;
                }
            } else {
                sayHandedOverDying(obj, "a new handle");
            }
        }
    }
    // The index is taken and the entry made together, so that the handle is
    // never a promise about a slot something else went on to fill. Outside the
    // sends above rather than around them: a first message to a class runs its
    // +initialize, and this lock must not be held through guest code.
    uint32_t handle;
    bool raced = false;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        auto it = handles_.find(obj);
        if (it != handles_.end()) {
            handle = it->second;
            raced = true;
        } else {
            handle = kHandleBase + static_cast<uint32_t>(objects_.size()) * kHandleStride;
            objects_.push_back(obj);
            objects_retained_.push_back(took ? 1 : 0);
            objects_shown_.push_back(0);
            handles_.emplace(obj, handle);
            if (passing) transient_dropped_.insert(static_cast<uint32_t>(objects_.size() - 1));
            if (took && heldForATurn(obj, obj_class)) {
                if (!before_application_main_)
                    transient_handles_.push_back(static_cast<uint32_t>(objects_.size() - 1));
            } else if (took && over_a_picture) {
                transient_handles_.push_back(static_cast<uint32_t>(objects_.size() - 1));
            }
        }
    }
    // Another thread made the entry between the sends above and the lock. Its
    // two references are the table's; these two are nobody's, and nothing
    // would ever have given them back. The entry holds the object, so neither
    // release can be its last.
    if (raced) {
        if (took) {
            [(id)obj release];
            [(id)obj release];
        }
        if (passing) [(id)obj release];
        return handle;
    }
    // The table has a last slot, and running past it is silent otherwise: the
    // handle comes out above the range isHandle answers for, so every send to
    // it -- and to every handle given out after -- is refused as "not a live
    // object handle", and the session is poisoned rather than the one call.
    //
    // A guest can reach it. A migration of its own looped sixteen million times
    // and allocated one handle per turn, and what ended the launch was not the
    // loop but the wrap: `receiver 0xe4000000 is not a live object handle`,
    // with thirty thousand objects actually alive. Nothing said so, and the
    // loop above it was the more visible problem, so this is the line that
    // would have named it. Once, because after the first there is nothing left
    // to say.
    // What the guest finds if it reads one: the object's class, as the
    // handle it would be given for it. A handle is a token and was a fault to
    // load from, but code of this era reads an isa as often as it asks for
    // one. JSONKit's serializer compares `object->isa` against classes it has
    // cached; a category's class method sends super to the isa of the class
    // it extends, which is how an old compiler spelled the metaclass -- a guest
    // that took UINavigationBar's that way from a +alloc of its own faulted on
    // 0xe0000030. Nine apps of the first 246 crawled died reading a handle.
    //
    // Only the first word, and only for an object this side can name the
    // class of. The rest of the range reads as other handles' words, which is
    // what a walk past the isa would have found garbage in on a phone too.
    // After the entry is made, so that a root metaclass -- its own isa -- finds
    // itself rather than going round.
    //
    // A tagged pointer as well, whose class is in its bits rather than behind
    // it -- nativeClassOf does not say, so the runtime is asked, which reads
    // only the bits. Left at zero, every short string and every small number
    // read as the same class: a serialiser that caches the isa of the first
    // number it meets and compares the next object against it sent -objCType to
    // an NSTaggedPointerString.
    const void* word_class = obj_class;
    if (!word_class && object && (reinterpret_cast<uintptr_t>(obj) >> 63)) {
        word_class = (const void*)object_getClass((id)obj);
    }
    if (word_class && isHandle(handle)) {
        memory_.write<uint32_t>(handle, handleFor(const_cast<void*>(word_class)));
    } else if (swift_present_) {
        // Something whose class this side cannot name -- which, in a guest that
        // carries Swift, is the only kind still given a handle rather than a
        // shell. See nameHandleWord, which says what it is.
        nameHandleWord(handle, obj);
    }
    if (objects_.size() == kHandleLimit) {
        NSLog(@"ios32: the handle table is full at %zu entries; every handle "
              @"from here is outside the range and every send to one will be "
              @"refused. This is exhaustion of the index, not of memory.",
              objects_.size());
    }
    // And the notice that it has gone anyway, which the retain above is not
    // enough to prevent: see Ios32HandleReaper. A class never deallocates and a
    // tagged pointer is immortal; neither needs watching. Nor does something
    // that is not an object: objc_setAssociatedObject would reach the same
    // isa the retain above did.
    if (object && !object_isClass((id)obj) &&
        !(reinterpret_cast<uintptr_t>(obj) & (uintptr_t(1) << 63))) {
        static const char kReaperKey = 0;
        Ios32HandleReaper* reaper = [[Ios32HandleReaper alloc] init];
        reaper->reaper_generation = ios32::bridgeGeneration();
        reaper->reaper_object = obj;
        reaper->reaper_handle = handle;
        objc_setAssociatedObject((id)obj, &kReaperKey, reaper, OBJC_ASSOCIATION_RETAIN);
        [reaper release];
    }
    if (passing) {
        static const char* const watch = getenv("IOS32_TURNWATCH");
        if (__builtin_expect(watch != nullptr, 0) && obj_class &&
            strstr(class_getName((Class)obj_class), watch)) {
            NSLog(@"ios32: turn: %#x is a %s %p the table does not hold, rc %ld with this one %@",
                  handle, class_getName((Class)obj_class), obj,
                  (long)CFGetRetainCount((CFTypeRef)obj), [NSThread callStackSymbols]);
        }
        [(id)obj release];
    }
    t_handle_made = handle;
    return handle;
}

uint32_t ObjCBridge::existingHandleFor(const void* obj) const {
    if (!obj) return 0;
    std::lock_guard<std::mutex> lock(handles_mutex_);
    auto it = handles_.find(const_cast<void*>(obj));
    return it == handles_.end() ? 0 : it->second;
}

// An object the table named has deallocated. Both containers stop naming it, so
// that objectFor answers nil rather than a freed address and the next object to
// land on that address gets a handle -- and a retain -- of its own.
// An object that has died, of which something may be on record by its address.
void ObjCBridge::noteGone(const void* obj) {
    if (shut_down_) return;
    std::lock_guard<std::mutex> held(guest_owed_mutex_);
    gone_.push_back(obj);
    any_gone_.store(true, std::memory_order_release);
}

// Everything the bridge keeps by an object's address, dropped for the objects
// that have died: the next object malloc puts there is another one, and is not
// to be answered with the bytes of a data that went, or taken for a controller
// that has been told of a turn. Their deaths come on any thread and these
// tables are the bridge's section's, so a death is only written down; it is gone
// through at the end of a turn, and before an object at a new address is
// handed over (see handleFor), which is before anything here can be asked about
// it. Inside the section.
void ObjCBridge::dropRecordsOfTheGone() {
    if (!any_gone_.load(std::memory_order_acquire)) return;
    std::vector<const void*> gone;
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        gone.swap(gone_);
        any_gone_.store(false, std::memory_order_relaxed);
    }
    auto bytesOf = [&](std::unordered_map<const void*, GuestBuffer>& kept, const void* obj) {
        const auto it = kept.find(obj);
        if (it == kept.end()) return;
        libc_.heap().free(it->second.addr);
        kept.erase(it);
    };
    for (const void* obj : gone) {
        if (!guest_buffers_.empty()) bytesOf(guest_buffers_, obj);
        if (!cfdata_mirrors_.empty()) bytesOf(cfdata_mirrors_, obj);
        libc_.forgetSurface(obj);
#if TARGET_OS_IPHONE
        if (!renderbuffer_of_context_.empty()) renderbuffer_of_context_.erase(const_cast<void*>(obj));
        if (!contexts_with_a_drawable_.empty() &&
            contexts_with_a_drawable_.erase(const_cast<void*>(obj)))
            gles_.ffForget(obj);
#endif
        if (!appearing_.empty()) appearing_.erase(obj);
        if (!appeared_.empty()) appeared_.erase(obj);
        if (!moved_.empty()) moved_.erase(obj);
        if (!roots_kept_.empty()) roots_kept_.erase(obj);
        if (!safe_area_cancelled_.empty()) safe_area_cancelled_.erase(obj);
        if (!rotation_told_.empty()) rotation_told_.erase(obj);
        if (!rotation_accepted_.empty()) rotation_accepted_.erase(obj);
        if (!controller_entered_.empty()) controller_entered_.erase(obj);
        if (!controller_came_.empty()) controller_came_.erase(obj);
        if (!rotation_waiting_.empty()) rotation_waiting_.erase(obj);
        if (!turned_in_window_.empty()) turned_in_window_.erase(obj);
        turn_teller_.forget(obj);
        if (!delayed_targets_.empty()) delayed_targets_.erase(obj);
    }
}

size_t ObjCBridge::calloutObjectsToEnd() const {
    std::lock_guard<std::mutex> lock(handles_mutex_);
    return cf_callout_objects_.size();
}

void ObjCBridge::forgetHandle(uint32_t handle, void* obj) {
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        auto it = handles_.find(obj);
        if (it != handles_.end() && it->second == handle) handles_.erase(it);
        uint32_t idx = (handle - kHandleBase) / kHandleStride;
        if (isHandle(handle) && idx < objects_.size() && objects_[idx] == obj) {
            objects_[idx] = nullptr;
            ++handles_outlived_;
            // Nothing crosses again that is gone; see takeTransientAgain.
            if (!transient_dropped_.empty()) transient_dropped_.erase(idx);
            // Nor is a last reference held to it; see sweepLastHeld.
            if (!last_held_.empty()) last_held_.erase(idx);
        }
        // Nor is a timer that has gone invalidated by the session's end.
        if (!cf_callout_objects_.empty()) cf_callout_objects_.erase(obj);
    }
    // And whatever the ledger says the guest still holds of it. The ledger is
    // keyed by the address, and an object that dies with references still
    // counted against it -- one the guest autoreleased, whose pool then let
    // it go -- would leave the count to the next object malloc puts there,
    // which the session's end would then give back once too often. After the
    // handle lock, never inside it.
    std::lock_guard<std::mutex> held(guest_owed_mutex_);
    if (guest_owed_.erase(obj)) ++owed_when_gone_;
    // Nobody asks a session that has ended.
    if (!shut_down_) {
        gone_.push_back(obj);
        any_gone_.store(true, std::memory_order_release);
    }
    guest_declined_.erase(obj);
    if (!watched_for_last_.empty()) watched_for_last_.erase(obj);
    // And a stop's give-back that still has this object to come to, on a
    // later turn; see HandlesLeft.
    noteLeftHandleDied(obj);
}

}  // namespace ios32

// What +[NSData alloc] answers a guest with: an allocation of its own.
//
// Foundation's +[NSData alloc] answers one placeholder the whole process
// shares, and the initialiser sent to it answers the data. That is fine for
// a caller that keeps what the initialiser answers, and every caller written
// since has. The Foundation of iPhone OS 2 and 3 answered +alloc with the
// instance itself and its initialisers filled it in place, so code of that
// age could drop the initialiser's answer and go on with what +alloc gave
// it:
//
//     NSData* d = [NSData alloc];
//     [d initWithContentsOfFile:path];
//     image = [[UIImage alloc] initWithData:d];
//
// Here `d` was the shared placeholder, and the first thing asked of it
// raised "-length only defined for abstract class".
//
// So each +alloc is an object of this class, with a handle of its own, and
// when an initialiser sent to it answers, the handle is made to name the
// answer -- see ObjCBridge::handleBecame. The guest that kept the +alloc
// word and the guest that kept the initialiser's answer hold the same word
// for the same data, which is what they held on a device.
//
// Every initialiser the placeholder or NSData declares is forwarded to the
// placeholder, so that what is made is exactly what Foundation makes today;
// the ones the bridge answers by hand (see msgSendBody) never get this far.
// Forwarded through -forwardInvocation: rather than written out one by one,
// so that an initialiser nobody listed is not left filling nothing.
@interface Ios32DataAllocation : NSData
@end

@implementation Ios32DataAllocation
+ (void)initialize {
    if (self != [Ios32DataAllocation class]) return;
    Class placeholder = object_getClass([NSData alloc]);
    for (Class from = placeholder; from && from != [NSObject class];
         from = class_getSuperclass(from)) {
        unsigned count = 0;
        Method* list = class_copyMethodList(from, &count);
        for (unsigned i = 0; i < count; ++i) {
            const char* name = sel_getName(method_getName(list[i]));
            if (strncmp(name, "init", 4) != 0) continue;
            if (name[4] && !(name[4] >= 'A' && name[4] <= 'Z')) continue;
            char answers[8] = {0};
            method_getReturnType(list[i], answers, sizeof answers);
            if (answers[0] != '@') continue;
            // The first one found is the most derived, and stays.
            class_addMethod(self, method_getName(list[i]), (IMP)_objc_msgForward,
                            method_getTypeEncoding(list[i]));
        }
        free(list);
    }
    class_addMethod(self, @selector(init), (IMP)_objc_msgForward, "@@:");
}

- (void)forwardInvocation:(NSInvocation*)invocation {
    if (strncmp(sel_getName(invocation.selector), "init", 4) != 0) {
        [super forwardInvocation:invocation];
        return;
    }
    [invocation invokeWithTarget:[NSData alloc]];
    id made = nil;
    [invocation getReturnValue:&made];
    // Last, and nothing after it: this can give back every reference there
    // is to self.
    if (ios32::ObjCBridge* b = ios32::ObjCBridge::live()) {
        b->dataAllocationBecame(self, made);
    }
}
@end

namespace ios32 {

static const void* dataAllocationClass() {
    static const void* const cls = (const void*)[Ios32DataAllocation class];
    return cls;
}

// References to an object an initialiser has replaced, given back a little
// later than they stop being owed. The send that replaced it still has its
// receiver in hand on the way out -- the marshalled call's own epilogue, the
// ledger's note -- and the last release would free it under that. Given
// back at the next allocation or replacement instead, which is a different
// send.
//
// The next on the same thread, which is what makes it a send that has
// finished: a marshalled initialiser runs outside the bridge's section, and
// one that reads a URL lends the turn as well, so another thread's
// allocation can come between this one's replacement and its way out. A
// thread that ends gives back what it still holds.
namespace {
struct ReplacedReferences {
    std::vector<std::pair<void*, long>> owed;
    void giveBack() {
        std::vector<std::pair<void*, long>> going;
        going.swap(owed);
        for (const auto& e : going) {
            for (long n = 0; n < e.second; ++n) [(id)e.first release];
        }
    }
    ~ReplacedReferences() { giveBack(); }
};
thread_local ReplacedReferences t_replaced;

void giveBackReplaced() { t_replaced.giveBack(); }

void giveBackLater(void* obj, long count) {
    if (!obj || count <= 0) return;
    t_replaced.owed.emplace_back(obj, count);
}
}  // namespace

void* ObjCBridge::newDataAllocation() {
    giveBackReplaced();
    return (void*)[Ios32DataAllocation alloc];
}

// A handle made to name another object: the one an initialiser answered in
// place of the receiver the handle was made for. Only for a receiver that is
// one allocation's own -- an Ios32DataAllocation, or the instance
// +[NSMutableData alloc] answers -- and never for a placeholder a class
// shares, whose handle is every caller's.
//
// Everything said of `from` through the handle is said of `to` from here:
//
//   - the table's entry, and with it the table's two references, taken on
//     `to` and given back on `from`;
//   - the reverse entry, so that `to` handed back by a framework is answered
//     with this word. Where `to` has a handle already -- an initialiser may
//     answer an object the process shares, the empty data for one -- that
//     one stays its word and this handle names it as well;
//   - the ledger: what the guest owned of `from`, the reference +alloc gave
//     it, it owns of `to`, which is the reference the initialiser's answer
//     carries. That is what makes the guest's one -release reach the data
//     and makes it the only one that does;
//   - the word a guest reads through the handle, the class of what it names;
//   - a reaper, so that the entry is cleared if `to` goes regardless.
//
// Answers the word the guest is to be given for `to`: the handle, or what
// handleFor says where the handle could not be moved (a guest that carries
// Swift is handed shells, not handles, and is left as it was).
uint32_t ObjCBridge::handleBecame(uint32_t handle, void* from, void* to, bool initialised) {
    if (!to) return 0;
    if (to == from) return handle;
    giveBackReplaced();
    const void* to_class = nativeClassOf(to);
    const bool in_window =
        static_cast<const uint8_t*>(to) >= memory_.base() &&
        static_cast<const uint8_t*>(to) < memory_.base() + GuestMemory::kAddressSpace;
    if (!from || !to_class || in_window || swift_present_ || registering_ ||
        shut_down_ || died_ || !isHandle(handle) || object_isClass((id)to)) {
        return handleFor(to);
    }
    // Taken before the entry names it, as takeTransientAgain takes them, and
    // given back at once if the entry turns out not to be this one's. An
    // answer that is already deallocating has none to take, and is filed the
    // way any dying object is.
    if (!takeAReferenceIfAlive(to)) return handleFor(to);
    [(id)to retain];
    bool moved = false, held = false;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        const uint32_t i = (handle - kHandleBase) / kHandleStride;
        if (i < objects_.size() && objects_[i] == from && i < objects_retained_.size()) {
            auto old = handles_.find(from);
            if (old != handles_.end() && old->second == handle) handles_.erase(old);
            handles_.emplace(to, handle);  // kept as it is where `to` has one
            objects_[i] = to;
            held = objects_retained_[i] != 0;
            moved = true;
        }
    }
    if (!moved || !held) {
        [(id)to release];
        [(id)to release];
    }
    if (!moved) return handleFor(to);
    long owed = 0;
    {
        std::lock_guard<std::mutex> lock(guest_owed_mutex_);
        auto it = guest_owed_.find(from);
        if (it != guest_owed_.end()) {
            owed = it->second;
            guest_owed_.erase(it);
            if (owed) guest_owed_[to] += static_cast<uint32_t>(owed);
        }
        guest_declined_.erase(from);
    }
    // The answer came with one reference, which is the first the guest owns;
    // any more it had taken on the allocation it has on the data too.
    for (long n = 1; n < owed; ++n) [(id)to retain];
    giveBackLater(from, owed + (held ? 2 : 0));
    // Keyed by the handle: one object can come to be named by several, and
    // each entry has to be cleared when it goes.
    {
        Ios32HandleReaper* reaper = [[Ios32HandleReaper alloc] init];
        reaper->reaper_generation = ios32::bridgeGeneration();
        reaper->reaper_object = to;
        reaper->reaper_handle = handle;
        objc_setAssociatedObject(
            (id)to, (const void*)((uintptr_t(1) << 62) | uintptr_t(handle)), reaper,
            OBJC_ASSOCIATION_RETAIN);
        [reaper release];
    }
    memory_.write<uint32_t>(handle, handleFor(const_cast<void*>(to_class)));
    static std::atomic<int> said{0};
    if (initialised && said.fetch_add(1, std::memory_order_relaxed) < 2) {
        NSLog(@"ios32: handle %#x, made for a +alloc, names the %s its initialiser "
              @"answered; a guest that kept the +alloc word has the data",
              handle, class_getName((Class)const_cast<void*>(to_class)));
    }
    return handle;
}

// From Ios32DataAllocation, for an initialiser the marshalled send reached.
void ObjCBridge::dataAllocationBecame(void* allocation, void* made) {
    if (!allocation || !made || made == allocation) return;
    if (const uint32_t handle = existingHandleFor(allocation)) {
        handleBecame(handle, allocation, made);
    }
}

// What an initialiser the bridge answered by hand hands the guest: the
// receiver's own handle, naming what was built, where the receiver was one
// allocation's own; a handle for what was built otherwise.
uint32_t ObjCBridge::initialisedDataHandle(uint32_t word, void* receiver, void* built) {
    if (!built) return 0;
    // +[NSMutableData alloc] answers an instance, not a placeholder; see
    // msgSendBody, which measures the same.
    static const void* const mutable_alloc =
        (const void*)object_getClass([NSMutableData alloc]);
    const void* cls = receiver ? nativeClassOf(receiver) : nullptr;
    if (cls && (cls == dataAllocationClass() || cls == mutable_alloc)) {
        return handleBecame(word, receiver, built);
    }
    return handleFor(built);
}

// Whether the word objectFor is being asked about was offered as an object at
// all, or is one this side picked up on the chance that it might be one.
//
// Most callers have the guest's word for it: an argument whose encoding says
// '@', a receiver, a return the signature calls an object. A few do not --
// they are searching an argument area, or asking what an assigned word turns
// out to be -- and for those the guest has claimed nothing, so a word that is
// not an object is not the guest's mistake and must not be reported as one.
//
// Text measurement is what this is for. Each one goes through -[NSString
// boundingRectWithSize:options:attributes: context:], the attributes search
// below asks objectFor about each of the eight words after the receiver, and
// one of them is the options argument -- NSStringDrawingUsesLineFragmentOrigin,
// which is 1. The log then said "the guest offered 0x1 as an object" beside
// every string measured, and that line sent a whole investigation after a block
// whose captures were not wrong: the same 1 turns up in a fault report for an
// unrelated reason, and two facts that look like one are worse than no fact at
// all.
//
// Per thread, because bridge calls arrive on several and one thread's guess
// must not silence another thread's real report.
static thread_local int g_asked_on_spec = 0;

struct AskedOnSpec {
    AskedOnSpec() { ++g_asked_on_spec; }
    ~AskedOnSpec() { --g_asked_on_spec; }
    AskedOnSpec(const AskedOnSpec&) = delete;
    AskedOnSpec& operator=(const AskedOnSpec&) = delete;
};

// An address no mapping in this process could be at.
//
// Everything this side of the guest -- the heap, the shared cache, every
// mapped image -- lives inside the first few hundred gigabytes of the address
// space, and a tagged pointer sets the top bit and is not an address at all.
// A value between the two was never a pointer, and the only thing to be
// learned by reading it is which thread the process died on: one session ended
// in objc_retain on 0xf800000020, handed to -[NSMutableArray
// insertObject:atIndex:] from a game thread.
//
// Deliberately loose. Something that is mapped but is not an object is a
// different question, and the answer to it is below.
static bool couldBeAnAddress(const void* p) {
    const uintptr_t v = reinterpret_cast<uintptr_t>(p);
    if (v >> 63) return true;  // tagged: not an address, but a real object
    // The bound is 2^47 and not 2^39, which is where handleFor draws it too.
    //
    // "The first few hundred gigabytes" was true of the malloc zone this was
    // written against and is not true of every zone: libmalloc's nano zone
    // hands out addresses from 0x600000000000 on, well past 2^39, and the
    // objects it serves are ordinary objects. The two checks disagreeing meant
    // handleFor would happily make a handle for one and objectFor would refuse
    // to resolve it -- and what that looks like is an app that will not start
    // at all: one died on its first [NSAutoreleasePool alloc], on one simulator
    // and not another, because only one of them served that allocation out of
    // the nano zone.
    //
    // Still loose enough to do the job it was written for: 0xf800000020 is
    // above this bound as well.
    return v < (1ull << 47);
}

// A class the runtime has realized, or nil for anything that is not a class.
//
// The introspection calls -- class_getProperty, class_copy*List,
// class_getInstanceVariable -- assume a realized class and only assert it in a
// debug libobjc: handed one that is not, they read its read-only data as the
// writable kind and fault. A class in the shared cache that this process has
// never used is exactly that. A guest may observe a CLLocation key path through
// ReactiveCocoa, which asks class_getProperty first, and the launcher does not
// use CoreLocation: the read was 0x40 bytes into nothing.
// class_getInstanceMethod realizes the class it is asked about, and does it
// without +initialize, which is why it is the call made here.
static Class realizedClass(Class cls) {
    if (!cls || !object_isClass((id)cls)) return nil;
    (void)class_getInstanceMethod(cls, @selector(class));
    return cls;
}

// Whether an app built before iOS 8 knows nothing of a property its runtime names
// today. hash, superclass, description and debugDescription were methods until
// then, and so was all else NSObject lists: an app's own model of 2011 that walked
// its classes up to NSObject found only what it had declared itself. Today's list
// has names key-value coding refuses, as an iPhone 5's has had.
static bool aPropertySince8(Class of, objc_property_t prop) {
    if (!prop || !(guestLinkedSdkTold() < 8.0)) return false;
    if (of == [NSObject class]) return true;
    if (g_bridge && g_bridge->isSynthesisedClass((const void*)of)) return false;
    for (const char* name : {"hash", "superclass", "description", "debugDescription"})
        if (strcmp(property_getName(prop), name) == 0) return true;
    return false;
}

const void* ObjCBridge::propertyOf(const void* of, const char* name) const {
    for (Class c = (Class)of; c; c = class_getSuperclass(c)) {
        auto aside = properties_aside_.find((const void*)c);
        if (aside != properties_aside_.end())
            for (const void* p : aside->second)
                if (strcmp(property_getName((objc_property_t)p), name) == 0) return p;
        objc_property_t p = class_getProperty(c, name);
        if (!p) return nullptr;
        Class up = class_getSuperclass(c);
        if (!up || class_getProperty(up, name) != p) return aPropertySince8(c, p) ? nullptr : p;
    }
    return nullptr;
}

std::vector<const void*> ObjCBridge::propertiesOf(const void* of) const {
    std::vector<const void*> all;
    unsigned int n = 0;
    objc_property_t* props = of ? class_copyPropertyList((Class)of, &n) : nullptr;
    for (unsigned int i = 0; i < n; ++i)
        if (!aPropertySince8((Class)of, props[i])) all.push_back(props[i]);
    free(props);
    auto aside = properties_aside_.find(of);
    if (aside != properties_aside_.end()) all.insert(all.end(), aside->second.begin(), aside->second.end());
    return all;
}

// An Info.plist as the guest's own device read it.
//
// CFBundle does not hand out the file. A key may be written for one platform
// or one kind of device -- `key-iphoneos`, `key~ipad`, `key-iphoneos~ipad` --
// and the dictionary a bundle answers with has those folded into `key`: the
// most particular form that names this platform and this device wins, both
// suffixes over the device's over the platform's over none, and every
// suffixed key is then taken out, whichever device it was for.
//
// The fold is done for the device the process is on, and this process is on
// a phone. An iPad app's dictionary came out as a phone would read it: the
// `~ipad` keys gone and never applied, `~iphone` ones standing in for keys
// the iPad never had under that name. An app that lists its orientations
// only as UISupportedInterfaceOrientations~ipad had none, and one whose own
// code reads that key had two methods ask each other for the answer until
// the stack ran out.
//
// So the fold is redone from the file, for the device the guest is told it
// is. A suffix counts only when it is one CFBundle knew -- a '-' or a '~' in
// a key is otherwise part of its name.
static NSDictionary* ios32InfoForDevice(NSDictionary* raw, bool pad) {
    static NSSet<NSString*>* const products =
        [[NSSet alloc] initWithObjects:@"iphone", @"ipod", @"ipad", nil];
    static NSSet<NSString*>* const platforms =
        [[NSSet alloc] initWithObjects:@"iphoneos", @"macos", @"windows", @"linux",
                                       @"freebsd", @"solaris", @"hpux", nil];
    NSString* const mine = pad ? @"ipad" : @"iphone";
    NSMutableDictionary* out = [NSMutableDictionary dictionaryWithCapacity:raw.count];
    // How particular the form that filled each key was: 0 for the plain key.
    NSMutableDictionary<NSString*, NSNumber*>* rank = [NSMutableDictionary dictionary];
    for (id k in raw) {
        if (![k isKindOfClass:NSString.class]) continue;
        NSString* base = k;
        NSString* product = nil;
        NSString* platform = nil;
        NSRange r = [base rangeOfString:@"~" options:NSBackwardsSearch];
        if (r.location != NSNotFound && r.location > 0) {
            NSString* tail = [base substringFromIndex:NSMaxRange(r)];
            if ([products containsObject:tail]) {
                product = tail;
                base = [base substringToIndex:r.location];
            }
        }
        r = [base rangeOfString:@"-" options:NSBackwardsSearch];
        if (r.location != NSNotFound && r.location > 0) {
            NSString* tail = [base substringFromIndex:NSMaxRange(r)];
            if ([platforms containsObject:tail]) {
                platform = tail;
                base = [base substringToIndex:r.location];
            }
        }
        if (product && ![product isEqualToString:mine]) continue;
        if (platform && ![platform isEqualToString:@"iphoneos"]) continue;
        const int particular = (product ? 2 : 0) + (platform ? 1 : 0);
        NSNumber* had = rank[base];
        if (had && had.intValue > particular) continue;
        out[base] = raw[k];
        rank[base] = @(particular);
    }
    return out;
}

#if TARGET_OS_IPHONE
// An Info.plist key as the guest's own device would read it, for this side's
// own reads: the main nib, the principal class, the storyboard. An iPad app
// that names its main nib only as NSMainNibFile~ipad had no main nib at all on
// a phone, and its launch was refused for want of a delegate; one that names
// it only as NSMainNibFile-iphoneos, the same. Read from the file through
// ios32InfoForDevice, which is the fold the guest's own questions are
// answered with -- see ObjCBridge::guestInfoDictionary -- so the two cannot
// disagree about which form of a key wins.
//
// The other device's form is the last resort, and only here: a device would
// not have read it, but a launch with a nib meant for the other device is
// more than a launch with none.
static NSString* guestInfoKey(NSBundle* bundle, NSString* key) {
    NSDictionary* info = [NSDictionary dictionaryWithContentsOfURL:
        [bundle.bundleURL URLByAppendingPathComponent:@"Info.plist"]];
    if (!info) return [bundle objectForInfoDictionaryKey:key];
    id found = ios32InfoForDevice(info, ios32::guestIsPad())[key];
    if ([found isKindOfClass:[NSString class]]) return (NSString*)found;
    NSString* other = ios32::guestIsPad() ? @"~iphone" : @"~ipad";
    for (NSString* suffix in @[[@"-iphoneos" stringByAppendingString:other], other]) {
        found = info[[key stringByAppendingString:suffix]];
        if ([found isKindOfClass:[NSString class]]) return (NSString*)found;
    }
    return nil;
}
#endif

// What a guest's +alloc of a dispatch class is given: one plain object for
// the process, never freed, so the table's references to it and the
// overlay's object_dispose of it are both nothing. See the allocWithZone: arm
// of msgSendBody.
static void* osObjectPlaceholder() {
    static id placeholder = [[NSObject alloc] init];
    return (__bridge void*)placeholder;
}

// Every answer objectFor gives, checked once against what an address can be.
//
// Cheap enough to sit on the hot path -- one compare -- and the only place all
// five of the resolutions below meet, which is what it is for: a guest handed
// -[NSMutableArray insertObject:atIndex:] the address 0xf800000020 and the
// process died in objc_retain, and the guard at the argument site never saw it
// because the argument site is not the only way an answer from here reaches a
// framework.
static void* checkedObject(void* obj, uint32_t handle, const char* how) {
    if (couldBeAnAddress(obj)) return obj;
    static std::atomic<uint64_t> reported{0};
    if (reported.fetch_add(1, std::memory_order_relaxed) < 20) {
        NSLog(@"ios32: handle %#x resolved through %s to %p, which is not an "
              @"address; answering nil",
              handle, how, obj);
    }
    return nullptr;
}

void* ObjCBridge::tokenFor(uint32_t token, bool* an_object) const {
    if (an_object) *an_object = false;
    if (!token) return nullptr;
    // The handle table first, because it is the ordinary answer and objectFor
    // already does every check that belongs to it. What goes in it is an
    // Objective-C or CoreFoundation object -- retOut<'h'> puts one there --
    // so this is the arm that may be asked its type.
    if (isHandle(token)) {
        void* p = objectFor(token);
        if (an_object && p) *an_object = true;
        return p;
    }
    if (const void* opaque = opaqueFor(token)) {
        return checkedObject(const_cast<void*>(opaque), token, "an opaque token");
    }
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        auto sh = shell_objects_.find(token);
        if (sh != shell_objects_.end()) {
            if (an_object) *an_object = true;
            return checkedObject(sh->second, token, "a shell");
        }
    }
    auto it = image_objects_.find(token);
    if (it != image_objects_.end()) {
        if (an_object) *an_object = true;
        return checkedObject(it->second, token, "the image's own objects");
    }
    auto cls = guest_classes_.find(token);
    if (cls != guest_classes_.end()) {
        return checkedObject(cls->second, token, "a synthesised class");
    }
    // Except a guest Objective-C instance: a word in mapped guest memory whose
    // first word is a class_t this side knows is an object at that address,
    // here as much as for an `@` argument, and toll-free bridging is what lets
    // a CFStringRef be any NSString at all. The Swift runtime of 2016 hands
    // its own string storage -- an _NSContiguousString it allocated itself --
    // to CFStringGetLength, and refused, a guest built every path it unzipped
    // to out of a length of 0. Anything else still falls through: see the
    // declaration.
    //
    // And only what the host can message once resolved. A guest block's isa
    // is a guest class too -- the cell __NSConcreteStackBlock was bound to --
    // and ReactiveCocoa keeps its blocks as CFBridgingRetain(copy) and lets
    // them go with CFRelease: resolved, the first -[RACDisposable dealloc] took
    // libobjc into a 32-bit isa and the launcher with it. Refused, it is the
    // leak it always was.
    if (memory_.isMapped(token) && memory_.regionEnd(token) >= uint64_t(token) + 4 &&
        !isGuestBlockLiteral(token)) {
        const uint32_t isa = memory_.read<uint32_t>(token);
        if (isa && guest_classes_.count(isa)) {
            void* o = objectFor(token);
            if (o && messageable(o)) {
                if (an_object) *an_object = true;
                return o;
            }
        }
        // And one this side's +alloc made, whose first word is the class as
        // the host has it: the input stream of an HTTP library's own, handed
        // to CFReadStreamCreateForStreamedHTTPRequest. Only for a caller that
        // tells an object from an opaque token, which goes on to ask its kind.
        if (an_object && memory_.regionEnd(token) >= uint64_t(token) + 8) {
            void* o = objectFor(token);
            if (o && isNativeObject(o)) {
                *an_object = true;
                return o;
            }
        }
    }
    return nullptr;
}

bool ObjCBridge::tokenKindDiffers(const void* token, unsigned long want) const {
    // IOS32_TOKENKIND=0 puts the old answer back, so that an app which stops
    // working with this on can be run with it off and the two compared.
    static const bool on = [] {
        const char* v = getenv("IOS32_TOKENKIND");
        return !v || strcmp(v, "0") != 0;
    }();
    if (!on || !token || !want) return false;
    // CFGetTypeID answers a CF object out of its header and sends -_cfTypeID
    // to anything else. Toll-free bridging is what makes this right rather
    // than merely tolerable -- an NSString handed over as a CFStringRef
    // answers CFStringGetTypeID, which is the same number the callee wanted.
    // It reads the header either way, so what is not a live object is the
    // wrong kind by definition: see nativeObject.
    if (!isNativeObject(token)) return true;
    return CFGetTypeID(static_cast<CFTypeRef>(token)) !=
           static_cast<CFTypeID>(want);
}

void ObjCBridge::noteWrongKindToken(const char* symbol, unsigned arg,
                                    uint32_t word, const void* to) {
    static std::set<std::string> said;
    if (said.size() >= 64 || !said.insert(symbol ? symbol : "?").second) return;
    NSLog(@"ios32: %s was handed %#x for argument %u, which is a %s and not "
          @"the kind of token it asked for; the call is refused rather than "
          @"made. Whatever was supposed to produce that token is not bridged.",
          symbol ? symbol : "?", word, arg,
          messageable(to) ? object_getClassName((id)const_cast<void*>(to))
                          : "value of another kind");
}

void ObjCBridge::watchTokenArgument(const char* symbol, unsigned arg,
                                   uint32_t word, const void* to) {
    static const char* const watch = getenv("IOS32_TOKENWATCH");
    if (!watch || !symbol) return;
    if (*watch && !strstr(symbol, watch)) return;
    NSLog(@"ios32: %s argument %u: %#x -> %p, a %s", symbol, arg, word, to,
          messageable(to) ? object_getClassName((id)const_cast<void*>(to))
                          : "not a class this runtime knows");
}

void ObjCBridge::noteRefusedToken(const char* symbol, unsigned arg,
                                  uint32_t word) {
    // One line per symbol, for ever. A guest that gets this wrong gets it
    // wrong in a loop -- one asks for the same key on every request -- and the
    // name of the call is the whole of what the line has to say.
    static std::set<std::string> said;
    if (said.size() >= 64 || !said.insert(symbol ? symbol : "?").second) return;
    NSLog(@"ios32: %s was handed %#x for argument %u, which is not a token "
          @"this side ever gave out; the call is refused rather than made. "
          @"Whatever was supposed to produce that token is not bridged.",
          symbol ? symbol : "?", word, arg);
}

void ObjCBridge::noteNullInput(const char* symbol, unsigned arg) {
    // Once per symbol, as the token refusal is.
    static std::set<std::string> said;
    if (said.size() >= 64 || !said.insert(symbol ? symbol : "?").second) return;
    NSLog(@"ios32: %s was handed a null buffer for argument %u with a length that "
          @"says it holds something; on a device the read of address zero ends the "
          @"app, here it would end the launcher, so the call is refused",
          symbol ? symbol : "?", arg);
}

std::string ObjCBridge::sendName(const SendKey& k) const {
    if (!k.sel) return {};
    if (!k.cls) return k.sel;
    return std::string(class_getName((Class)const_cast<void*>(k.cls))) + " " + k.sel;
}

void* ObjCBridge::objectFor(uint32_t handle) const {
    if (handle == 0) return nullptr;
    if (isHandle(handle)) {
        uint32_t idx = (handle - kHandleBase) / kHandleStride;
        std::lock_guard<std::mutex> lock(handles_mutex_);
        if (idx >= objects_.size()) return nullptr;
        // What the reaper is worth, counted: a token the guest is still using
        // for an object that has gone. Every one of these used to be answered
        // with the freed address instead.
        if (!objects_[idx]) ++handles_used_after_;
        return checkedObject(objects_[idx], handle, "the handle table");
    }
    // A head this side gave a host object, so that a guest which reads
    // objects rather than messaging them has four bytes to read.
    //
    // Checked like the four below it, which it was not. It is the only
    // resolution here whose answer is a pointer this side stored earlier and
    // never looks at again -- a shell outlives the send that made it, by
    // design -- so it is also the one most able to answer with something that
    // has since stopped being an address. A guest died in objc_retain on
    // 0x55550b825e1980 with `[obj retain]` two lines under a messageable() that
    // had said yes: the value is above the 2^47 an address can reach, so every
    // other path here would have answered nil for it, and messageable would
    // then never have been asked.
    {
        auto sh = shell_objects_.find(handle);
        if (sh != shell_objects_.end()) {
            return checkedObject(sh->second, handle, "a shell");
        }
    }
    // An object the compiler laid out inside the image -- a constant NSString.
    auto it = image_objects_.find(handle);
    if (it != image_objects_.end()) {
        return checkedObject(it->second, handle, "the image's own objects");
    }
    // A guest class_t is not an object at that address; it stands for the
    // native class synthesised from it.
    auto cls = guest_classes_.find(handle);
    if (cls != guest_classes_.end()) {
        return checkedObject(cls->second, handle, "a synthesised class");
    }
    // And so does the word an instance of it begins with.
    if (handle & 1u) {
        if (void* named = classAnIsaWordNames(handle)) return named;
    }
    // A token for something that is not an object at all -- an AudioFileID, an
    // AudioQueueRef, a rune table. These used to be answerable only by the
    // bridge that minted them, and the generated bridges all resolve through
    // here: a file a guest opened with the hand-written AudioFileOpenURL was
    // handed to the generated AudioFileReadBytes, which asked this and got
    // nothing, so the read failed and the app asserted in its sound engine. One
    // resolver for both is what stops that being a property of which bridge
    // happened to own which call.
    if (const void* opaque = opaqueFor(handle)) {
        return checkedObject(const_cast<void*>(opaque), handle, "an opaque token");
    }
    // Anything else that is mapped guest memory is an object living in the
    // guest window: the heap, but also singletons the guest keeps in its own
    // __data or __bss. Its native address is the window base plus the guest
    // address. Restricting this to the heap ranges made every statically
    // allocated object look like nil.
    if (Loader::isTrap(handle)) return nullptr;
    // Never the guest's null page. The main image starts at 0x1000 and the
    // page under it is deliberately unreadable, so that a guest dereferencing
    // nil faults where the guest's own handler can report it. Nothing is an
    // object there -- but `memory_.base() + handle` is a perfectly good *host*
    // address, and handing one over sends a framework into a page that faults
    // on this side, where there is no handler and the whole process goes.
    //
    // That is a guest's crash after the screen is unlocked: SwiftUI rebuilding
    // the launcher's own tab bar, in
    // ViewTraitCollection.value(for:defaultValue:), on 0x300000014 -- which is
    // the guest window's base plus twenty. The guest had handed over the word
    // 0x14 where an object belonged, and this turned it into an address.
    if (handle < 0x1000) {
        static uint32_t low = 0;
        // Not where this side is the one guessing; see AskedOnSpec.
        if (!g_asked_on_spec && ++low <= 20) {
            // With the send it came out of. Nothing about a word says which
            // argument of which method it was, and "the guest offered 1"
            // without that is a fact nobody can act on -- see recent_sends_,
            // which the fault report already reads for the same reason.
            const std::string in =
                sendName(recent_sends_[(recent_send_at_ + kRecentSends - 1) % kRecentSends]);
            NSLog(@"ios32: the guest offered %#x as an object; nothing is one "
                  @"below the first page, so it is nil (in or around %s)",
                  handle, in.empty() ? "?" : in.c_str());
        }
        return nullptr;
    }
    // A guest Swift object carries the guest's own class_t in its first word,
    // because that is where Swift's inline dispatch looks. The host cannot be
    // handed it: its runtime reads eight bytes there and wants a Class. It
    // gets the stand-in instead -- see swiftProxyFor.
    //
    // The same map holds the boxes the collection guard made for guest words
    // a host collection keeps, and a box is only any use if the *next*
    // mention of that address is the same box: -containsObject: and
    // -objectForKey: compare by identity. So this one lookup answers both;
    // there used to be a second, under the same lock, below.
    //
    // Never for a guest block literal, though. A literal's first word is the
    // cell __NSConcreteStackBlock or __NSConcreteGlobalBlock was bound to,
    // which is mapped and names no class, so the opaque stand-in below took
    // it -- and the map never forgets an address, and a stack literal's
    // address is the next literal's too. A guest that sent -copy to each block
    // it registered got the stand-in back, so everything it registered held no
    // block and its first lookup found null.
    //
    // Asked after the lock is let go. A literal whose isa is a handle is
    // looked up through this function (isStackBlockIsa), and the mutex is not
    // recursive: a guest word whose first word was a handle was boxed, and the
    // main thread waited on itself for good.
    {
        void* proxy = nullptr;
        {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            auto p = swift_proxies_.find(handle);
            if (p != swift_proxies_.end() && standInIsForAnother(handle, p->second)) {
                const_cast<ObjCBridge*>(this)->putStandInAway(handle);
                p = swift_proxies_.end();
            }
            if (p != swift_proxies_.end()) proxy = p->second;
        }
        if (proxy && !isGuestBlockLiteral(handle)) return proxy;
    }
    if (memory_.isMapped(handle)) {
        // A Swift object this side never allocated: libswiftCore's own
        // swift_allocObject makes them, and what it writes into the first word
        // is the guest's class_t. Handing that to the host is what took the
        // process down inside objc_class::demangledName -- it read the word as
        // a Class. Recognised by the word itself and given a stand-in, however
        // it came to exist.
        if (memory_.regionEnd(handle) >= static_cast<uint64_t>(handle) + 4 &&
            !isGuestBlockLiteral(handle)) {
            const uint32_t isa = memory_.read<uint32_t>(handle);
            if (isa && !isHandle(isa)) {
                auto k = guest_classes_.find(isa);
                // A class the guest built at run time and never handed to
                // objc_readClassPair -- Swift makes plenty of those and only
                // registers the ones the Objective-C side has to see. Made
                // here on demand, because the alternative is what happened
                // without it: the object went to -addObject: as raw guest
                // bytes and NSMutableArray retained them.
                // Not while one is already being made. materialiseClass
                // reads the guest's metadata, and reading it can come back
                // through here for the superclass or an ivar's type -- which
                // is a host thread that stops with the turn in its hand and
                // the guest not running, and the watchdog taking it back
                // twenty seconds later.
                static thread_local bool making = false;
                // And not twice for the same one. A refusal is not cached
                // anywhere else, so every object of a class that cannot be
                // made sent this down look_up_class again -- the guest was
                // not blocked at all, it was spending every turn in the
                // runtime's class table.
                static std::unordered_set<uint32_t> refused;
                static std::mutex refused_mutex;
                // Asked only of a class that is not known, which is not the
                // common case: an instance of a synthesised class is every
                // guest-to-guest send, and taking a lock for each to answer a
                // question about something else was a cost on all of them.
                bool already_refused = false;
                if (k == guest_classes_.end()) {
                    std::lock_guard<std::mutex> g(refused_mutex);
                    already_refused = refused.count(isa) != 0;
                }
                if (k == guest_classes_.end() && !making && !already_refused &&
                    !loader_.images().empty() &&
                    memory_.isMapped(isa) &&
                    memory_.regionEnd(isa) >= static_cast<uint64_t>(isa) + 20) {
                    const uint32_t ro = memory_.read<uint32_t>(isa + 16) & ~3u;
                    // And a name that reads back. Inventing one for a class
                    // out of __objc_classlist is safe -- the list says it is a
                    // class -- but nothing says that about a word read out of
                    // an object here, and materialiseClass walked a garbage
                    // ivar list off the end of a read-only mapping.
                    //
                    // And not the low half of a host class: an instance of a
                    // class this side registered begins with eight bytes of
                    // one, wherever the allocator put it, and in one launch of
                    // many the four read here are a mapped address whose data
                    // has something for a name. The instance then stood for one
                    // of Swift's, of a class with none of its methods, for the
                    // rest of the process: the class lies where it lies.
                    const bool named =
                        ro && memory_.isMapped(ro) &&
                        memory_.regionEnd(ro) >= static_cast<uint64_t>(ro) + 24 &&
                        !messageable(memory_.base() + handle) &&
                        !guestString(memory_.read<uint32_t>(ro + 16)).empty();
                    if (named) {
                        making = true;
                        void* made = const_cast<ObjCBridge*>(this)->materialiseClass(
                            isa, *loader_.images().front().first, 0);
                        making = false;
                        // Remembered here, because materialiseClass answers a
                        // class it has already made without ever reaching the
                        // line that records one -- so asking again did the
                        // whole name lookup again, and every object of that
                        // class put another look_up_class between the guest
                        // and its next instruction.
                        if (made) {
                            const_cast<ObjCBridge*>(this)->guest_classes_
                                .emplace(isa, made);
                        }
                        k = guest_classes_.find(isa);
                        if (k == guest_classes_.end()) {
                            std::lock_guard<std::mutex> g(refused_mutex);
                            refused.insert(isa);
                        }
                    }
                }
                // A string is copied out whole rather than proxied. A proxy's
                // every method re-enters the guest, and the host files strings
                // into structures it locks: the notification registrar
                // compared names under its own unfair lock, the comparison
                // was a guest method, the guest's turn was held by the main
                // thread inside a nib decode, and the main thread's next
                // label wanted the registrar. Two locks, two owners, one
                // deadlock -- a guest's home screen, every launch. A host copy
                // is inert: CF can hash it, compare it and hold it under any
                // lock it likes.
                if (k != guest_classes_.end() &&
                    strstr(class_getName((Class)k->second),
                           "_TtCs19_NSContiguousString")) {
                    if (void* s = hostCopyOfSwiftString(handle)) return s;
                }
                if (k != guest_classes_.end() && swiftMetadataFor(k->second)) {
                    return const_cast<ObjCBridge*>(this)->swiftProxyFor(
                        handle, k->second);
                }
                // A class this side cannot make -- the word where a
                // class_ro_t belongs held a handle, which is Swift laying out
                // metadata the Objective-C runtime was never meant to read.
                // The object is still an object to the guest and still goes
                // into arrays that retain it, so it gets the one stand-in
                // that needs nothing from the class at all.
                // Only where the class really is one this side has never
                // heard of. A guest Objective-C instance whose class was
                // registered is fine as it stands -- its isa is the class
                // this side synthesised -- and giving it the stand-in took
                // every one of its own methods away with it.
                // And only where the whole isa is not already a class this
                // runtime knows. An instance of a synthesised class carries a
                // host Class pointer in its first eight bytes, and reading
                // four of them gives its low half -- which can look like a
                // guest address and did, so every one of those objects lost
                // its own methods to the stand-in.
                if (isa && memory_.isMapped(isa) && k == guest_classes_.end() &&
                    !messageable(memory_.base() + handle)) {
                    return const_cast<ObjCBridge*>(this)->swiftProxyFor(
                        handle, [Ios32OpaqueSwiftObject class]);
                }
            }
        }
        // An address this side has already had to stand for -- a box the
        // collection guard made -- was answered by the lookup above, before
        // anything here. See the container asked for with null callbacks.
        void* out = checkedObject(memory_.base() + handle, handle, "the guest window");
        // What should never leave here: a raw window pointer nothing can
        // message. Everything the host does with an id -- retain, pool,
        // compare classes -- reads the first word, and a cell whose first
        // word is not a class is a fault on whatever thread touches it next.
        static const bool raww = getenv("IOS32_RAWWATCH") != nullptr;
        if (__builtin_expect(raww, 0) && out && !messageable(out)) {
            NSLog(@"ios32: RAW %#x -> %p (isa %#x %#x)", handle, out,
                  memory_.read<uint32_t>(handle),
                  memory_.regionEnd(handle) >= static_cast<uint64_t>(handle) + 8
                      ? memory_.read<uint32_t>(handle + 4)
                      : 0);
        }
        return out;
    }
    return nullptr;
}
