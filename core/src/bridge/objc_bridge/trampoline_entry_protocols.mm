// Part of core/src/bridge/objc_bridge.mm: the trampoline's entry, touches, guest protocols, and adding a guest class's methods and properties.
// Only the boundary, not every send: a @try costs nothing until something is
// thrown, but a catch that swallowed a raise mid-callback would leave the
// guest half way through a method with its own state inconsistent, which is
// the failure this is trying not to have.
#if TARGET_OS_IPHONE
namespace {
// Where each live touch was when the guest was last told about it.
//
// Keyed by the UITouch, which UIKit keeps for the life of the touch and reuses
// afterwards -- so an entry is made when a touch begins and dropped when it
// ends, and a move for a touch with no entry is passed on rather than guessed
// about.
std::mutex g_touch_seen_lock;
std::unordered_map<const void*, CGPoint> g_touch_seen;

// Whether any touch in a -touchesMoved: set is anywhere the guest has not
// already been told it is.
//
// An era compensation, and the one place a modern touch says more than the
// hardware these apps were built for could. A UITouch carries force, contact
// radius and tilt as well as a position, and iOS delivers -touchesMoved: when
// any of them changes. A finger resting on the glass therefore produces a
// stream of moves at exactly the position it was already at. A 2010 digitiser
// reported a move when the touch moved and at no other time.
//
// What the difference costs is a guest that records a press and a move as two
// states of one touch and reads the record as an edge once a frame. A
// -touchesMoved: that arrives with no frame at all between it and
// -touchesBegan: overwrites the press before the guest can see it, and the tap
// does nothing; a tap with no move works. The moved point is not near the
// pressed point, it is the same bits.
//
// Compared against what the guest was last told rather than against
// -previousLocationInView:. Those are not the same point: iOS revises a
// touch's estimated properties between deliveries, so the previous location
// can differ in its low bits from the location the guest was actually handed,
// and an equality test against it never fires.
//
// And compared at the guest's own precision, which is the whole of the second
// version of this. A CGPoint here is two doubles; a CGFloat over there is a
// float, and the bridge narrows it on the way. The two deliveries differ in
// the doubles by about a hundred-thousandth of a point and are the same
// number by the time the guest reads them -- 0x4184ea1c and 0x416cc9f1 in
// r2:r3 for both, out of IOS32_SELWATCH. A move the guest cannot tell from
// standing still is not a move.
bool sameToTheGuest(CGPoint a, CGPoint b) {
    return static_cast<float>(a.x) == static_cast<float>(b.x) &&
           static_cast<float>(a.y) == static_cast<float>(b.y);
}

bool touchSetMoved(id set) {
    if (![set isKindOfClass:[NSSet class]]) return true;
    NSSet* touches = (NSSet*)set;
    if (!touches.count) return true;
    std::lock_guard<std::mutex> lock(g_touch_seen_lock);
    bool moved = false;
    for (id one in touches) {
        if (![one isKindOfClass:[UITouch class]]) return true;
        UITouch* touch = (UITouch*)one;
        const CGPoint at = [touch locationInView:nil];
        auto it = g_touch_seen.find((__bridge const void*)touch);
        if (it == g_touch_seen.end()) return true;
        if (!sameToTheGuest(at, it->second)) {
            // Only where it moved: a stationary touch left as it was lets the
            // drift of many suppressed deliveries add up to a real move
            // instead of being thrown away one delivery at a time.
            it->second = at;
            moved = true;
        }
    }
    return moved;
}

// Remembered from the touch that begins it, forgotten with the one that ends
// it. Bounded by the number of fingers on the glass, and cleared outright if
// something ever leaks -- a stale entry would suppress a real move.
void noteTouchesDelivered(const char* selector, id set) {
    if (![set isKindOfClass:[NSSet class]]) return;
    const bool ending = strncmp(selector, "touchesEnded", 12) == 0 ||
                        strncmp(selector, "touchesCancelled", 16) == 0;
    std::lock_guard<std::mutex> lock(g_touch_seen_lock);
    if (g_touch_seen.size() > 64) g_touch_seen.clear();
    for (id one in (NSSet*)set) {
        if (![one isKindOfClass:[UITouch class]]) continue;
        UITouch* touch = (UITouch*)one;
        if (ending) {
            g_touch_seen.erase((__bridge const void*)touch);
        } else {
            g_touch_seen[(__bridge const void*)touch] =
                [touch locationInView:nil];
        }
    }
}
}  // namespace
#endif

static void trampolineEntryBody(ffi_cif* cif, void* ret, void** avalues, void* user);

// A -retain of the guest's own that keeps no count, under a -release that is
// NSObject's. The shape is a singleton of the iPhone OS 3 idiom with half its
// overrides: -retain answers self, -retainCount answers UINT_MAX, and -release
// is left to NSObject, which still decrements. On a phone of its day nothing
// paired a retain with a release on such an object but the app itself, which
// never did. Today's frameworks pair them around every use: such an object went
// from UITabBarController -setDelegate: straight to its -dealloc -- a retain
// that did nothing, a release that took the only count alloc had given it --
// and every send after reached the corpse. A framework's retain is made to
// count, then: if the guest's left the count where it was and no -release of
// the guest's stands behind it, NSObject's is added. A -release the guest wrote
// itself is that class's bookkeeping, and is left to it.
void trampolineEntry(ffi_cif* cif, void* ret, void** avalues, void* user) {
    Trampoline* t = static_cast<Trampoline*>(user);
    if (!t->plain_retain || !avalues[0]) {
        trampolineEntryBody(cif, ret, avalues, user);
        return;
    }
    id self = *static_cast<id*>(avalues[0]);
    static const SEL count_sel = sel_registerName("retainCount");
    static const SEL retain_sel = sel_registerName("retain");
    static const IMP real_count =
        method_getImplementation(class_getInstanceMethod([NSObject class], count_sel));
    static const IMP real_retain =
        method_getImplementation(class_getInstanceMethod([NSObject class], retain_sel));
    const auto count = [&] {
        return self ? ((NSUInteger (*)(id, SEL))real_count)(self, count_sel) : 0;
    };
    const NSUInteger before = count();
    trampolineEntryBody(cif, ret, avalues, user);
    if (!self || count() != before || (t->bridge && t->bridge->guestReleases((void*)self)))
        return;
    ((id (*)(id, SEL))real_retain)(self, retain_sel);
    static std::atomic<uint32_t> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
        NSLog(@"ios32: -[%s retain] kept no count and -release is NSObject's; "
              @"a framework's retain is counted",
              object_getClassName(self));
    }
}

static void trampolineEntryBody(ffi_cif* cif, void* ret, void** avalues, void* user) {
    Trampoline* t = static_cast<Trampoline*>(user);
#if TARGET_OS_IPHONE
    if (t->taken_from) {
        const bool object = cif->nargs > 2 && encodedArgType(t->encoding.c_str(), 0) == '@';
        if (calledByUIKitItself(object ? *static_cast<id*>(avalues[2]) : nil)) {
            const IMP own = class_getMethodImplementation(t->taken_from, sel_registerName(t->selector.c_str()));
            ffi_call(cif, FFI_FN(own), ret, avalues);
            return;
        }
    }
#endif
    // What a queue calls, an operation's block or its own body, runs after the
    // main queue's blocks whose places were ahead of it. Nothing else is held
    // to that: a framework can ask a guest's object about itself with a lock
    // of its own held, and no block may run there.
    if (t->bridge && (t->block || t->selector == "main" || t->selector == "start"))
        t->bridge->answerMainQueueFirst();
    // IOS32_SCROLLWATCH: which of a guest's touch methods actually ran. The
    // window's own line says what UIKit hit-tested; this says what the guest
    // was told, and the two are not the same question.
    static const bool watching = getenv("IOS32_SCROLLWATCH") != nullptr;
    if (watching && t->touches) {
        // With the set the guest is handed, because "the guest was called" and
        // "the guest was handed the touch" are different claims: a second
        // touch in the set, or a set the guest reads one member of, decides
        // what its own handler does with a tap that arrived correctly.
        NSString* held = @"";
#if TARGET_OS_IPHONE
        if (cif->nargs > 2 && avalues[2]) {
            id set = *static_cast<id*>(avalues[2]);
            if ([set respondsToSelector:@selector(anyObject)]) {
                NSMutableString* each = [NSMutableString string];
                for (UITouch* one in (NSSet*)set) {
                    const CGPoint at = [one locationInView:one.view];
                    // And which touch, by address: a guest that keeps the
                    // UITouch it began with and compares the one it ends with
                    // is answered by identity.
                    [each appendFormat:@" %ld@%.1f,%.1f tap %ld in %s (%p)",
                          (long)one.phase, at.x, at.y, (long)one.tapCount,
                          one.view ? object_getClassName(one.view) : "-", one];
                }
                held = [NSString stringWithFormat:@" %lu:%@",
                        (unsigned long)((NSSet*)set).count, each];
            }
        }
#endif
        NSLog(@"ios32: guest ran -%s%s%s%@", t->selector.c_str(),
              NSThread.isMainThread ? "" : " off the main thread",
              // The half a phone has and a simulator does not. A frame that
              // fills its budget has the turn lent out of it, the run loop
              // runs inside the frame, and the touch arrives in the middle of
              // the guest's own update instead of between two of them.
              t->bridge && t->bridge->insideDisplayTick()
                  ? " inside the guest's frame" : "", held);
    }
#if TARGET_OS_IPHONE
    // See touchSetMoved: a move that moved nothing is a modern touch reporting
    // its own force, and the guest is not told about it.
    if (t->touches && avalues[2]) {
        id set = *static_cast<id*>(avalues[2]);
        if (t->selector == "touchesMoved:withEvent:") {
            if (!touchSetMoved(set)) {
                if (watching) {
                    NSLog(@"ios32: a move that moved nothing; not passed on");
                }
                memset(ret, 0, t->shape->ret_fields.empty() ? sizeof(uint64_t)
                                                     : cif->rtype->size);
                return;
            }
        } else {
            noteTouchesDelivered(t->selector.c_str(), set);
        }
    }
#endif
#if TARGET_OS_IPHONE
    // A timer that comes due in a turn of the loop taken for a transition is
    // fired after it. See finishTransition.
    if (t->bridge && cif->nargs == 3 && avalues[2] &&
        encodedArgType(t->encoding.c_str(), 0) == '@' &&
        t->bridge->keptForAfterTheTransition(*static_cast<void**>(avalues[0]),
                                             *static_cast<const void**>(avalues[1]),
                                             *static_cast<void**>(avalues[2]))) {
        memset(ret, 0, t->shape->ret_fields.empty() ? sizeof(uint64_t) : cif->rtype->size);
        return;
    }
#endif
    // A frame that arrives while the last one is still running is dropped. See
    // ObjCBridge::claimDisplayTick: on hardware this cannot happen, and it
    // happens here only because a guest that blocks inside its frame has the
    // turn lent out from under it and the run loop then delivers the next
    // tick into the middle of the first.
    bool claimed = false;
    if (t->bridge && !t->bridge->claimDisplayTick(t->selector.c_str(), &claimed)) {
        memset(ret, 0,
               t->shape->ret_fields.empty() ? sizeof(uint64_t) : cif->rtype->size);
        return;
    }
    struct TickHeld {
        ObjCBridge* b;
        bool held;
        ~TickHeld() { if (held) b->releaseDisplayTick(); }
    } held{t->bridge, claimed};
#if TARGET_OS_IPHONE
    // And the CoreAnimation transaction a call off the main thread leaves
    // open, committed here -- the outermost call on the thread, on its way
    // back to the framework -- inside a handler. A guest of this era moved
    // views from threads of its own, which UIKit then allowed, and every such
    // change opens an implicit transaction on the thread that made it. Left
    // open it is committed by pthread's exit, from a thread-specific
    // destructor, and the layout that commit runs is refused there --
    // "Modifications to the layout engine must not be performed from a
    // background thread" -- with nothing above it that can catch: a guest's
    // NSThread did that as it finished and the launcher aborted. Here the
    // refusal is a line in the log.
    struct OffMainFlush {
        static int& depth() {
            static thread_local int n = 0;
            return n;
        }
        OffMainFlush() { ++depth(); }
        ~OffMainFlush() {
            if (--depth() != 0 || NSThread.isMainThread) return;
            @try {
                [CATransaction flush];
            } @catch (NSException* e) {
                static uint32_t said = 0;
                if (++said <= 10) {
                    NSLog(@"ios32: a guest call off the main thread left "
                          @"CoreAnimation a transaction it refused to commit: "
                          @"%@", ios32::exceptionNameAndReasonForTheLog(e));
                }
            }
        }
    } off_main_flush;
#endif
#if TARGET_OS_IPHONE
    // The touches and the event, counted on the way in and again on the way
    // out. Two phones have died in -[UITouchesEvent _clearTouches], releasing
    // a touch that was already gone, and once in
    // _UIEventHIDUIWindowForHIDEvent asking a dead event for its context --
    // both with nothing but UIKit on the stack. The only party that handles
    // those objects besides UIKit is the guest, inside exactly this call. A
    // count that comes back lower than it went in names the callback that
    // did it; a count that never moves rules the guest out.
    std::vector<std::pair<id, long>> counted;
    if (t->touches && avalues[2] && avalues[3]) {
        id set = *static_cast<id*>(avalues[2]);
        id event = *static_cast<id*>(avalues[3]);
        if ([set respondsToSelector:@selector(anyObject)]) {
            for (id one in (NSSet*)set) {
                counted.emplace_back(one, (long)CFGetRetainCount((CFTypeRef)one));
            }
        }
        if (event) counted.emplace_back(event, (long)CFGetRetainCount((CFTypeRef)event));
    }
    // Over the life of the touch, not per callback. cocos2d's dispatcher
    // retains a touch in -touchesBegan: and releases it in -touchesEnded:, so
    // a count that is one lower on the way out of Ended is the pair closing,
    // not a fault -- the first version of this line said "let go of one it
    // did not take" of exactly that, on every touch, and named nothing. The
    // sum from Began to Ended or Cancelled is what can be wrong.
    struct Recount {
        std::vector<std::pair<id, long>>& counted;
        const char* selector;
        ~Recount() {
            static std::unordered_map<const void*, long> life;
            const bool ends = !strcmp(selector, "touchesEnded:withEvent:") ||
                              !strcmp(selector, "touchesCancelled:withEvent:");
            for (const auto& [obj, was] : counted) {
                const long now = (long)CFGetRetainCount((CFTypeRef)obj);
                // The event is UIKit's one UITouchesEvent, alive for the
                // process; the guest has no business holding it across
                // callbacks, so for it any drop inside one is the finding.
                if ([obj isKindOfClass:[UIEvent class]]) {
                    if (now < was) {
                        static uint64_t said_event = 0;
                        if (++said_event <= 20) {
                            NSLog(@"ios32: %s let go of the %s it was handed "
                                  @"(%ld references where it had %ld)",
                                  selector, object_getClassName(obj), now, was);
                        }
                    }
                    continue;
                }
                long& net = life[(const void*)obj];
                net += now - was;
                if (!ends) continue;
                const long total = net;
                life.erase((const void*)obj);
                if (total >= 0) continue;
                static uint64_t said = 0;
                if (++said <= 20) {
                    NSLog(@"ios32: over its life a %s was let go of %ld more "
                          @"time%s than the guest took it, the last callback "
                          @"being %s; it will be released once too often when "
                          @"UIKit clears it",
                          object_getClassName(obj), -total,
                          total == -1 ? "" : "s", selector);
                }
            }
        }
    } recount{counted, t->selector.c_str()};
#endif
    @try {
        trampolineCall(cif, ret, avalues, t);
    } @catch (NSException* e) {
        // The same measure trampolineCall uses; see it for why a struct return
        // is the one case where the buffer is not a register's worth.
        memset(ret, 0,
               t->shape->ret_fields.empty() ? sizeof(uint64_t) : cif->rtype->size);
        char detail[320];
        // The selector, because the exception names the framework's complaint
        // and never the guest method the framework was in the middle of -- and
        // that method is the one thing a person or a log reader can act on.
        // The name and reason through the rule: what a guest's callback
        // raised may be the guest's own exception class, answering -reason
        // with its own code after it has stopped. See framework_object.h.
        NSString* const told = ios32::exceptionNameAndReasonForTheLog(e);
        snprintf(detail, sizeof detail, "%s raised %s", t->selector.c_str(),
                 ios32::utf8ForTheLog(told));
        NSLog(@"ios32: uncaught in guest %s: %@", t->selector.c_str(), told);
        // And where it was raised, which is the only thing that says *why*.
        //
        // The name and the reason are the framework's complaint about what it
        // was asked; the frames are what asked it. A session that ends on
        // "NSInternalInconsistencyException: Call must be made on main thread"
        // has those two, and neither says which framework minds, let alone
        // which of the guest's sends reached it. Captured at the raise, so
        // these are the frames as they were, and this runs once per session at
        // most -- the app is ending.
        if (!g_raise_guest_where.empty()) {
            NSLog(@"ios32:   %s", g_raise_guest_where.c_str());
            g_raise_guest_where.clear();
        }
        // The frames only where NSException's own method keeps them, and
        // each written only where it is a framework's string.
        if (ios32::frameworkMethodsOfKind(e, [NSException class],
                                          {@selector(callStackSymbols)})) {
            NSArray* frames = e.callStackSymbols;
            if (ios32::frameworkObjectToAsk(
                    frames, [NSArray class],
                    {@selector(countByEnumeratingWithState:objects:count:)})) {
                for (id frame in frames) {
                    NSLog(@"ios32:   raised at %@", ios32::forTheLog(frame, NSString.class));
                }
            }
        }
        t->bridge->noteGuestDeath(ObjCBridge::Death::Exception, detail);
    }
}

// protocol_t, as a 32-bit image lays it out. Read out of the staged binaries
// rather than taken from a header, because the header is the 64-bit one:
// a guest's __objc_protolist can have a couple of dozen of these, and every
// field below checks out across all of them -- isa zero, name into __cstring,
// and the four method lists where they are said to be.
// The size word at 32 is the record's own stride and it is not one number.
// Over the 1305 records in the staged corpus it is 40, 44, 48 or 52 -- the
// tail grew a field at a time, extendedMethodTypes and then _demangledName and
// then _classProperties -- and 255 of them stop at 40 with no extended types
// at all. Nothing here reads past 32, so all four are the same record as far
// as this is concerned; it is why the bound is 32 rather than the 52 a current
// header would give, which would refuse two hundred real protocols.
constexpr uint32_t kProtoName = 4;
constexpr uint32_t kProtoProtocols = 8;
constexpr uint32_t kProtoInstanceMethods = 12;
constexpr uint32_t kProtoClassMethods = 16;
constexpr uint32_t kProtoOptionalInstanceMethods = 20;
constexpr uint32_t kProtoOptionalClassMethods = 24;
// Through instanceProperties, which is the shortest a protocol_t can be and
// still have all four method lists in it.
constexpr uint32_t kProtoLeast = 32;

}  // namespace

// IOS32_HOLDERS=<substring of a class name>: every fifteen seconds, how many
// instances of the guest's classes whose names have it are alive, and for up
// to three that were there two looks ago, who has them -- the scan above,
// with no tap on the class. IOS32_RRTRACE says who took each reference and
// slows a class that is retained thousands of times until the program does
// something else; what never goes is plain from who has it once everything
// else has let go.
void ObjCBridge::watchHolders(const char* name) {
    static std::map<const void*, int> looks;  // the main queue's
    std::vector<const void*> now;
    {
        std::lock_guard<std::mutex> held(heap_mutex_);
        for (const void* p : guest_instances_) {
            if (strstr(object_getClassName((id)p), name)) now.push_back(p);
        }
    }
    std::map<const void*, int> next;
    for (const void* p : now) next[p] = looks.count(p) ? looks[p] + 1 : 1;
    looks.swap(next);
    NSLog(@"ios32: %zu instances of the guest's %s classes are alive", now.size(), name);
    int scanned = 0;
    for (const auto& e : looks) {
        if (e.second != 3 || scanned++ >= 3) continue;
        id* slot = static_cast<id*>(calloc(1, sizeof(id)));
        objc_initWeak(slot, (id)e.first);
        scanHoldersOf(slot);
        objc_destroyWeak(slot);
        free(slot);
    }
    const uint64_t session = serial();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (g_bridge && g_bridge->serial() == session) g_bridge->watchHolders(name);
    });
}

// Which of the two kinds of protocol a guest word is.
//
// The two are not distinguished by inspecting what the word points at -- they
// are distinguished by where the word came from, and that is knowable: a
// protocol this side found for the guest went out through opaqueHandle, which
// tags the top bit and so can never be an address the guest could load from.
// Anything else that names a protocol is the guest's own protocol_t, which is
// what @protocol(Foo) compiles to, and reading it is the only way to answer
// for it: handing that address to libobjc reads a name pointer eight bytes in
// where the guest wrote one at four, and -conformsToProtocol: took the whole
// process down doing exactly that.
ObjCBridge::ProtocolArg ObjCBridge::readProtocolArg(uint32_t word) const {
    ProtocolArg out;
    if (!word) return out;
    if (const void* opaque = opaqueFor(word)) {
        auto p = (Protocol*)const_cast<void*>(opaque);
        out.host = (void*)p;
        const char* n = protocol_getName(p);
        out.name = n ? n : "";
        return out;
    }
    // A Protocol is an object, so one can also have crossed as an ordinary
    // handle -- a framework that answered with one would have gone through
    // handleFor. Checked by class rather than messaged: asking a pointer what
    // it is has been the source of every host crash in this bridge so far, and
    // object_getClass on something the handle table put there is a load.
    if (isHandle(word)) {
        id obj = (id)objectFor(word);
        if (obj && object_getClass(obj) == objc_getClass("Protocol")) {
            out.host = (void*)obj;
            const char* n = protocol_getName((Protocol*)obj);
            out.name = n ? n : "";
        }
        return out;
    }
    if (!memory_.isMapped(word) ||
        static_cast<uint64_t>(word) + kProtoLeast > memory_.regionEnd(word)) {
        return out;
    }
    // The name is the one field both runtimes agree on, and a protocol_t with
    // nothing readable there is a word that was never a protocol_t.
    std::string name = guestString(memory_.read<uint32_t>(word + kProtoName));
    if (name.empty()) return out;
    out.guest = word;
    out.name = std::move(name);
    return out;
}

// The protocols a guest protocol incorporates.
//
// protocol_list_t leads with its count, and the width of that count is the one
// thing about these structures a 64-bit header cannot be trusted for: it is
// declared uintptr_t, which is eight bytes where this runtime is compiled and
// four in the images being read. Settled by looking rather than by reasoning.
// A staged binary's UIApplicationDelegate carries one, and its words are a 1,
// an address, a 0 and a 12: read with a four-byte count that is one entry, the
// address, which is the protocol_t named "NSObject" -- correct, since the
// declaration is `UIApplicationDelegate <NSObject>`. Read with an eight-byte
// count it is some quadrillions of entries beginning with a null. So four,
// which is also what objc32.py's _protocol_list has been reading all along.
//
// The bound is the region rather than the count, for the same reason the ivar
// walk in materialiseClass uses one: a word read out of something that is not
// a protocol_list_t is not a count of anything.
std::vector<uint32_t> ObjCBridge::guestProtocolList(uint32_t proto) const {
    std::vector<uint32_t> out;
    if (!proto || !memory_.isMapped(proto) ||
        static_cast<uint64_t>(proto) + kProtoProtocols + 4 > memory_.regionEnd(proto)) {
        return out;
    }
    uint32_t list = memory_.read<uint32_t>(proto + kProtoProtocols);
    if (!list || !memory_.isMapped(list) ||
        static_cast<uint64_t>(list) + 4 > memory_.regionEnd(list)) {
        return out;
    }
    const uint32_t end = memory_.regionEnd(list);
    uint32_t count = memory_.read<uint32_t>(list);
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t at = list + 4 + i * 4;
        if (at < list || static_cast<uint64_t>(at) + 4 > end) break;
        uint32_t entry = memory_.read<uint32_t>(at);
        if (entry) out.push_back(entry);
    }
    return out;
}

// One of the four method lists a protocol declares, as the guest's own
// pointers.
//
// Four and not one: 525 of the 1305 protocols in the staged corpus declare no
// required instance method at all and everything they have in the optional
// list, UIApplicationDelegate among them. A reader that took offset 12 for
// "the methods" would find nothing for two fifths of them.
//
// The pair is handed on unchanged rather than copied through guestSelector and
// guestCString, and that is deliberate on both halves. The types string is
// already the guest's own 32-bit encoding -- offsets and frame size computed
// for four-byte words -- which is what the guest is about to build an
// invocation from, and this side's own encoding for the same selector would be
// the 64-bit one. The name is a pointer into the image's selector strings,
// which is exactly what @selector(foo) in that same image resolves to, so a
// guest comparing the description's SEL against one of its own gets the
// pointer equality it is entitled to; a fresh copy on the guest heap would
// not.
//
// The list itself is walked the way addGuestMethods walks a class's: entsize
// out of the record rather than assumed, and bounded by the region.
std::vector<std::pair<uint32_t, uint32_t>> ObjCBridge::guestProtocolMethods(
    uint32_t proto, bool required, bool instance) const {
    std::vector<std::pair<uint32_t, uint32_t>> out;
    const uint32_t off = required ? (instance ? kProtoInstanceMethods
                                              : kProtoClassMethods)
                                  : (instance ? kProtoOptionalInstanceMethods
                                              : kProtoOptionalClassMethods);
    if (!proto || !memory_.isMapped(proto) ||
        static_cast<uint64_t>(proto) + off + 4 > memory_.regionEnd(proto)) {
        return out;
    }
    uint32_t list = memory_.read<uint32_t>(proto + off);
    if (!list || !memory_.isMapped(list) ||
        static_cast<uint64_t>(list) + 8 > memory_.regionEnd(list)) {
        return out;
    }
    uint32_t entsize = memory_.read<uint32_t>(list) & 0xFFFF;
    uint32_t count = memory_.read<uint32_t>(list + 4);
    if (entsize == 0) entsize = 12;
    const uint32_t end = memory_.regionEnd(list);
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t rec = list + 8 + i * entsize;
        if (rec < list || static_cast<uint64_t>(rec) + 8 > end) break;
        uint32_t name = memory_.read<uint32_t>(rec);
        uint32_t types = memory_.read<uint32_t>(rec + 4);
        if (!name) continue;
        out.emplace_back(name, types);
    }
    return out;
}

// The description of one selector, searched as libobjc searches: this
// protocol's own list, and then the protocols it incorporates. The recursion
// is what a delegate protocol needs -- one that says `<NSObject>` and declares
// nothing of its own still answers for -respondsToSelector: -- and it is
// bounded rather than trusted, because a malformed list can point at itself.
bool ObjCBridge::guestProtocolMethod(uint32_t proto, const std::string& selector,
                                     bool required, bool instance, uint32_t* name,
                                     uint32_t* types, int depth) const {
    if (!proto || selector.empty() || depth > 8) return false;
    for (const auto& m : guestProtocolMethods(proto, required, instance)) {
        if (guestString(m.first) != selector) continue;
        if (name) *name = m.first;
        if (types) *types = m.second;
        return true;
    }
    for (uint32_t sub : guestProtocolList(proto)) {
        if (guestProtocolMethod(sub, selector, required, instance, name, types,
                                depth + 1)) {
            return true;
        }
    }
    return false;
}

// Conformance by name, which is the one thing the two runtimes agree on: the
// guest's protocol_t and the host's Protocol for the same declaration share
// nothing else.
bool ObjCBridge::guestProtocolConforms(uint32_t proto, const std::string& want,
                                       int depth) const {
    if (!proto || want.empty() || depth > 8) return false;
    if (memory_.isMapped(proto) &&
        static_cast<uint64_t>(proto) + kProtoName + 4 <= memory_.regionEnd(proto) &&
        guestString(memory_.read<uint32_t>(proto + kProtoName)) == want) {
        return true;
    }
    for (uint32_t sub : guestProtocolList(proto)) {
        if (guestProtocolConforms(sub, want, depth + 1)) return true;
    }
    return false;
}

int ObjCBridge::addGuestMethods(void* cls_v, uint32_t method_list, bool class_methods,
                                bool category) {
    Class cls = (Class)cls_v;
    if (!method_list || !memory_.isMapped(method_list) ||
        method_list + 8 > memory_.regionEnd(method_list)) {
        return 0;
    }
    Class target = class_methods ? object_getClass(cls) : cls;
    ClassRealm& realm = *static_cast<ClassRealm*>(class_realm_);

    uint32_t entsize = memory_.read<uint32_t>(method_list) & 0xFFFF;
    uint32_t count = memory_.read<uint32_t>(method_list + 4);
    if (entsize == 0) entsize = 12;

    // What the classes above the target already answer, read off their method
    // lists rather than asked of the runtime. A miss in class_getInstanceMethod
    // is a +resolveInstanceMethod: -- on a metaclass, +resolveClassMethod: --
    // sent to a guest class at bind, before the guest has run at all; it is
    // refused for want of a running guest, and the runtime remembers the miss.
    // One SDK's protobuf classes resolve their class methods that way and were
    // asked nine times over for each subclass built under them. Only the
    // guest's own classes are read like this; the first class of the host's
    // above them is asked the ordinary way, its resolver being the host's. Read
    // once per list rather than once per method, because a class of a few
    // hundred methods under a few guest classes would otherwise copy their
    // lists a few hundred times over.
    std::unordered_map<SEL, Method> above;
    Class host_above = nullptr;
    {
        auto guests = [&](Class k) {
            Class plain = class_isMetaClass(k) ? objc_getClass(class_getName(k)) : k;
            return plain && isSynthesisedClass((const void*)plain);
        };
        Class k = category ? target : class_getSuperclass(target);
        for (; k && guests(k); k = class_getSuperclass(k)) {
            unsigned n = 0;
            Method* ms = class_copyMethodList(k, &n);
            for (unsigned j = 0; j < n; ++j) above.emplace(method_getName(ms[j]), ms[j]);
            free(ms);
        }
        host_above = k;
    }

    int made = 0;
    bool keyed = false;
    // The selectors this list has named already. One list can name a selector
    // twice: ld64 merges a category defined in the same image into its class,
    // and the category's methods go in at the front of the class's own list,
    // ahead of the ones they replace. The runtime's lookup takes the first
    // entry of a list, so the category's is the one a device ran. Here every
    // entry overwrote the one before it, in the send table and in the realm's
    // trampoline both: a guest whose .png files have WebP inside had its
    // texture cache load them with the class's own -addImage: instead of the
    // category's, which decodes WebP itself, and its first scene was never
    // made.
    std::unordered_set<SEL> named;
    // Bounded by the region rather than by the count, for the reason the ivar
    // walk in materialiseClass gives: a word read out of something that is not
    // a method_list_t is not a count of anything.
    const uint32_t list_end = memory_.regionEnd(method_list);
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t rec = method_list + 8 + i * entsize;
        if (rec < method_list || rec + 12 > list_end) break;
        std::string name = guestString(memory_.read<uint32_t>(rec));
        std::string enc = guestString(memory_.read<uint32_t>(rec + 4));
        uint32_t imp = memory_.read<uint32_t>(rec + 8);
        if (name.empty() || !imp) continue;

        SEL sel = sel_registerName(name.c_str());
        if (!named.insert(sel).second) {
            NSLog(@"ios32: %c[%s %s] is in its list twice; the first entry is kept, as the "
                  @"runtime's lookup takes it (a category merged at link time)",
                  class_methods ? '+' : '-', class_getName((Class)target), name.c_str());
            continue;
        }
        // Recorded whether or not a trampoline can be built for it: a send
        // from guest code does not need one.
        noteGuestImpSelector((const void*)sel);
        guest_imps_[{(const void*)target, (const void*)sel}] = imp;
        // Ahead of the realm's trampoline, which a relaunch inherits: the debt
        // is this session's, and the address the method fills is too.
        // The guest's own screen capture, remembered by name so that the one
        // answer it needs differently can be aimed at it and at nothing else.
        // See capture_lo_.
        if (!class_methods && name == "captureScreenImageUIKit" && !capture_lo_) {
            capture_lo_ = imp & ~1u;
            capture_hi_ = guestFunctionEnd(capture_lo_);
            NSLog(@"ios32: the guest captures its screen in -[%s %s] at "
                  @"%#x..%#x", class_getName((Class)target), name.c_str(),
                  capture_lo_, capture_hi_);
        }
        const bool is_initialize = class_methods && name == "initialize";
        // Not for a class that came out of a library. The debt exists because
        // a send from the app's own code never reaches objc_msgSend and so
        // never gives the runtime the chance -- but libswiftCore's classes are
        // messaged by libswiftCore, which has its own order for setting itself
        // up and does not want ours. Driving SwiftObject's +initialize from
        // here, before anything else in that library had run, faulted on guest
        // memory that was not mapped yet and took the host down with it.
        //
        // Only the Swift runtime's own libraries, though. An embedded
        // framework is the app's code as much as its executable is, and its
        // classes are initialised on a device at their first message like any
        // other: MagicalRecord turns on its model's automatic creation in
        // +[MagicalRecord initialize], and an in-memory store, which never
        // names a model, raised "Cannot create an NSPersistentStoreCoordinator
        // with a nil model" when that never ran.
        const Image* lib = method_list >= kLibraryBase ? libraryHolding(method_list) : nullptr;
        const bool swift_runtime =
            method_list >= kLibraryBase &&
            (!lib || lib->installName().substr(0, 8) == "libswift");
        if (is_initialize && !swift_runtime) {
            guest_initialisers_[(const void*)cls] = imp;
        }
        // A class whose instances hold C++ objects, which the runtime builds
        // by sending .cxx_construct on allocation -- but only for a class its
        // image marked RO_HAS_CXX_STRUCTORS, and a class made at run time
        // carries no such mark. .cxx_destruct still runs, because the flag
        // that calls it is inherited from a framework superclass; the
        // constructor's never is. A delegate that embeds a C++ object and calls
        // through its vtable finds the zero an unconstructed object has.
        // Remembered for the process, as the class is; see guestAllocWithZone,
        // which sends it.
        if (!class_methods && name == ".cxx_construct") {
            std::lock_guard<std::mutex> held(cxxCtorMutex());
            cxxCtorClasses().insert((const void*)target);
        }

        // A trampoline the realm already holds stands on a class this session
        // inherited rather than built. Pointing it at this bridge, and at this
        // session's address for the method, is the whole of what the class
        // needs to belong to the launch that is starting.
        auto known = realm.imps.find({(const void*)target, (const void*)sel});
        if (known != realm.imps.end()) {
            known->second->bridge = this;
            known->second->guest_imp = imp;
            // A category's trampoline may stand on a class no realm owns, where
            // a second app's category on that same class can have taken the
            // selector over since -- and a realm entry that is no longer the
            // installed IMP is a method this app silently loses. Everywhere
            // else the class already holds this very closure, and the call
            // costs a cache flush and nothing else.
            if (known->second->by_key_only) {
                // Not on the class: see keyed_accessors.mm.
            } else if (category) {
                IMP was = class_replaceMethod(target, sel, (IMP)known->second->code,
                                              known->second->encoding.c_str());
                // Second launch of the same app: shutdown put the framework's
                // own implementation back, so this is the one to remember --
                // unless what was there is this trampoline itself, which is a
                // method the framework never had. Recorded, a declined call
                // would be handed straight back to the trampoline it came
                // through.
                if (was != (IMP)known->second->code)
                    noteDisplaced((const void*)target, (const void*)sel, (void*)was);
            } else if (Method had = class_getInstanceMethod(target, sel);
                       !had || method_getImplementation(had) != (IMP)known->second->code) {
                // And a class's own method, which a previous session may have
                // exchanged: method_exchangeImplementations swaps what the
                // host methods hold, the class outlives the session, and
                // nothing put the swap back -- while guest_imps_ above starts
                // over from the compiled list. A second launch then found
                // -application:didFinishLaunchingWithOptions: still standing on
                // the hook's trampoline and the hook's own name answering with
                // the hook, and recursed off the stack. A session starts from
                // the class as it was compiled, which is what a fresh process
                // would give it.
                //
                // Asked through class_getInstanceMethod and not
                // class_getMethodImplementation, which sends +initialize first.
                // Initialising a metaclass looks its class up by name, and a
                // name with two classes behind it -- the launcher's
                // ADBannerView stand-in and the one iAd.framework brings when
                // it loads after it -- is objc's fatal "no class for
                // metaclass", which took the launcher down as a guest's classes
                // were built.
                class_replaceMethod(target, sel, (IMP)known->second->code,
                                    known->second->encoding.c_str());
            }
            ++trampolines_;
            ++made;
            continue;
        }

        // The guest's own encoding uses 32-bit widths, so it cannot say whether
        // an `i` was an int or an NSInteger. Where the native runtime already
        // knows the selector -- every UIKit delegate callback does -- take its
        // encoding, which is what the caller will actually use. A category
        // arrives at a class that is already furnished, and the method it is
        // about to displace is the one authority on how that method is called,
        // so the search starts one step lower for it; a class being built has
        // nothing of its own there yet and the two readings agree.
        const char* native_enc = nullptr;
        Method m = nullptr;
        if (auto a = above.find(sel); a != above.end()) m = a->second;
        else if (host_above) m = class_getInstanceMethod(host_above, sel);
        if (m) native_enc = method_getTypeEncoding(m);
        // Unless it is another method for all its name. See keyed_accessors.mm.
        Method theirs = !class_methods && host_above ? class_getInstanceMethod(host_above, sel) : nullptr;
        const unsigned taken_in = theirs ? versionThatTookTheName(host_above, name) : 0;
        const bool by_key_only =
            !class_methods && (accessorOfAnotherKind(name, native_enc, enc) ||
                               (taken_in && !enc.empty() && isAnAccessor(name, method_getTypeEncoding(theirs))));
        const bool to_a_framework = category && !isSynthesisedClass((const void*)cls);
        if (taken_in)
            NSLog(@"ios32: -[%s %s] (%s) has a name its framework took in iOS %u (%s); %s",
                  class_getName(cls), name.c_str(), enc.c_str(), taken_in, method_getTypeEncoding(theirs),
                  by_key_only || to_a_framework ? "the framework's stays on the class" : "the framework calls its own");
        else if (by_key_only)
            NSLog(@"ios32: -[%s %s] (%s) is not the framework's (%s), which stays on the class",
                  class_getName(cls), name.c_str(), enc.c_str(), native_enc);
        if (to_a_framework && (by_key_only || taken_in)) continue;
        // A protocol's declaration where no class has one: see
        // hostAgreedEncoding. This is the delegate case, and it is most of
        // what a guest of this era registers.
        std::string use_enc = by_key_only  ? enc
                              : native_enc ? std::string(native_enc)
                                           : hostAgreedEncoding(enc, name.c_str());
        if (use_enc.empty()) continue;
        if (!native_enc && use_enc != enc) {
            static std::unordered_set<std::string> told;
            if (told.insert(name).second) {
                NSLog(@"ios32: -[%s %s] registered as %s, not the guest's %s"
                      @" (%s)",
                      class_getName(cls), name.c_str(), use_enc.c_str(),
                      enc.c_str(),
                      use_enc == widenFrameworkStructs(enc)
                          ? "the framework's structs, at today's width"
                          : "a protocol declares it");
            }
        }

        // Except a resolver on a framework class. +resolveInstanceMethod: and
        // +resolveClassMethod: are not messages anybody sends: libobjc calls
        // them from inside method lookup, on whatever thread asked, for every
        // selector the class lacks -- and on a host class that is every
        // -respondsToSelector: the system's own code asks of one of its
        // dictionaries. A guest can backfill the subscripting methods of iOS 6
        // with a resolver on NSArray, NSDictionary and their mutable and
        // ordered kin; os_log, flattening an object on PlugInKit's queue,
        // landed in it while the main context sat inside alcOpenDevice waiting
        // for that very queue, and the launch never finished. The methods it
        // exists to add are this host's own, so it would never have had
        // anything to do. The guest's sends still reach it -- guest_imps_ has
        // it above -- and a guest class's own resolver is untouched.
        if (category && class_methods &&
            (name == "resolveInstanceMethod:" || name == "resolveClassMethod:") &&
            !isSynthesisedClass((const void*)cls)) {
            NSLog(@"ios32: category +[%s %s] is not attached; a framework "
                  @"class's resolver is the runtime's",
                  class_getName(cls), name.c_str());
            continue;
        }
        // Nor the identity of a framework class's instances. -hash and
        // -isEqual: are what every hash table in the process is built on, and
        // a table only works while each object gives the same answer every
        // time it is asked -- which a trampoline cannot promise: a call made
        // while the guest is busy is declined and answered by the method it
        // displaced. A guest's category on NSObject can be -hash as `self`
        // rotated by four, which on a device is the same identity hash as the
        // runtime's; here it rotated a handle when the guest answered and the
        // host gave a pointer when it did not, and UIKit's text layout found
        // nil in a table it had just filled and raised out of a CoreAnimation
        // commit, the launcher with it. The guest's own sends still reach its
        // method through guest_imps_ above.
        if (category && !class_methods && (name == "hash" || name == "isEqual:") &&
            !isSynthesisedClass((const void*)cls)) {
            NSLog(@"ios32: category -[%s %s] is not attached; a framework "
                  @"object's identity is the runtime's",
                  class_getName(cls), name.c_str());
            continue;
        }
        auto* t = new Trampoline();
        t->bridge = this;
        t->guest_imp = imp;
        t->selector = name;
        t->encoding = use_enc;
        t->guest_encoding = enc;
        t->class_initialize = is_initialize;
        t->cxx_structors = name == ".cxx_destruct" || name == ".cxx_construct";
        t->plain_retain = !class_methods && name == "retain";
        t->by_key_only = by_key_only;
        if (taken_in && !by_key_only) t->taken_from = host_above;
        t->under_a_lock = askedUnderALock(name);

        if (!prepareTrampoline(t, 2)) {
            ++trampolines_failed_;
            if (trampolines_failed_ <= 20) {
                NSLog(@"ios32: no trampoline for %s %s", name.c_str(),
                      t->encoding.c_str());
            }
            delete t;
            continue;
        }
        if (by_key_only) {
            noteKeyedAccessor(target, name, enc, t->code);
            keyed = true;
            realm.imps[{(const void*)target, (const void*)sel}] = t;
            realm.by_code[t->code] = t;
            ++trampolines_;
            ++made;
            continue;
        }

        // A category displaces what the class already had, which is the whole
        // reason an app writes one and is precisely what class_addMethod
        // declines to do: it fails outright when the class itself already
        // answers the selector, leaving the original in place and the override
        // nowhere. class_replaceMethod adds where there is nothing and takes
        // over where there is, so the method always ends up installed.
        if (category) {
            // What the class answered before, its own or an ancestor's.
            void* inherited = inheritedForCategory((const void*)target, (const void*)sel);
            IMP was = class_replaceMethod(target, sel, (IMP)t->code,
                                          t->encoding.c_str());
            // An override of a real framework method is a change to behaviour
            // the whole host process shares, so it says so. A guest method
            // being displaced is ordinary and already accounted for above.
            if (was) {
                NSLog(@"ios32: category %c[%s %s] displaces the host's own",
                      class_isMetaClass(target) ? '+' : '-', class_getName(cls),
                      name.c_str());
                noteDisplaced((const void*)target, (const void*)sel, (void*)was);
            } else if (inherited) {
                // A method the class did not have of its own but answered all
                // the same, from a superclass: -[NSMutableArray firstObject]
                // is NSArray's. Added, it takes over for the framework as
                // surely as a replacement does -- and nothing recorded it, so
                // the framework's own sends went to the guest, and once the
                // session ended they went to a trampoline with nothing to
                // answer: UIScreen asked its screens for the first, was told
                // nil, and raised "returning nil screen from mainScreen". So
                // the inherited one is what it displaced; the teardown sets
                // the added method to it, which is as near to taking a method
                // away as the runtime allows.
                NSLog(@"ios32: category %c[%s %s] stands over the inherited one",
                      class_isMetaClass(target) ? '+' : '-', class_getName(cls),
                      name.c_str());
                noteDisplaced((const void*)target, (const void*)sel, inherited);
            }
            realm.imps[{(const void*)target, (const void*)sel}] = t;
            realm.by_code[t->code] = t;
            ++trampolines_;
            ++made;
            continue;
        }
        // Remembered only once it is really the method's IMP: a duplicate entry
        // in the guest's own method list loses the race to install itself, and
        // a later launch re-aiming the loser would leave the winner pointing at
        // a bridge that is gone.
        if (class_addMethod(target, sel, (IMP)t->code, t->encoding.c_str())) {
            realm.imps[{(const void*)target, (const void*)sel}] = t;
            realm.by_code[t->code] = t;
            ++trampolines_;
            ++made;
        } else {
            ++trampolines_failed_;
        }
    }
    if (keyed) leadKeysToTheirAccessors(target);
    return made;
}

// The guest's autorelease pools on the calling thread. See the declaration.
std::vector<void*>& ObjCBridge::guestPoolStack() {
    static thread_local std::vector<void*> mine;
    return mine;
}

uint32_t ObjCBridge::impBlockFor(uint32_t imp) const {
    auto it = imp_blocks_.find(imp);
    return it == imp_blocks_.end() ? 0u : it->second;
}

// What a guest-only protocol declares, by the class that adopts it.
//
// A protocol only the guest declares is registered empty -- see
// addGuestProtocols -- so NSObject's -methodSignatureForSelector:, which looks
// through the receiver's protocols for a selector its class does not
// implement, finds nothing there. The declarations are kept here instead, as
// the guest wrote them, for the one question that needs them: a class that
// answers its protocol's methods through -forwardInvocation:.
namespace {
std::mutex g_protocol_sigs_mutex;
std::unordered_map<const void*, std::unordered_map<std::string, std::string>> g_protocol_sigs;
std::unordered_set<std::string> g_guest_only_protocols;
}  // namespace

// -methodSignatureForSelector: on a class that adopts a guest-only protocol:
// what the runtime answers first, and then the protocol's own declaration --
// but only for a class that forwards, which is the only reason to ask. A
// configuration object may declare its keys as properties of a protocol,
// implement none of them, and answer each from a dictionary in
// -forwardInvocation:; without this every one of them is an unknown selector.
static id guestProtocolSignature(id self, SEL _cmd, SEL want) {
    Class cls = object_getClass(self);
    const IMP mine = (IMP)guestProtocolSignature;
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        Method m = class_getInstanceMethod(c, _cmd);
        IMP imp = m ? method_getImplementation(m) : nullptr;
        if (!imp || imp == mine) continue;
        if (id sig = ((id (*)(id, SEL, SEL))imp)(self, _cmd, want)) return sig;
        break;
    }
    static const IMP plain_forward =
        class_getMethodImplementation([NSObject class], @selector(forwardInvocation:));
    if (!want || class_getMethodImplementation(cls, @selector(forwardInvocation:)) == plain_forward)
        return nil;
    std::string types;
    {
        std::lock_guard<std::mutex> held(g_protocol_sigs_mutex);
        const std::string name = sel_getName(want);
        for (Class c = cls; c && types.empty(); c = class_getSuperclass(c)) {
            auto it = g_protocol_sigs.find((const void*)c);
            if (it == g_protocol_sigs.end()) continue;
            auto m = it->second.find(name);
            if (m != it->second.end()) types = m->second;
        }
    }
    if (types.empty()) return nil;
    @try {
        return [NSMethodSignature signatureWithObjCTypes:types.c_str()];
    } @catch (NSException*) {
        return nil;
    }
}

// A guest Block_literal's `invoke`, which is its fourth word.
// The protocols a guest class_ro_t adopts, onto the host stand-in.
//
// -conformsToProtocol: already resolves a guest protocol_t to a host Protocol
// by name and then walks the receiver's chain asking class_conformsToProtocol,
// and its comment says "a class this side synthesised carries the guest's
// protocol list". It did not: nothing here had ever called class_addProtocol,
// so every such question answered no. Fabric asks it of each kit it is handed
// and raises for the ones that say no.
//
// A protocol the host already has resolves to the host's own, which is the
// one every framework compares against. A protocol only the guest declares is
// registered here, and registered **empty**: identity is the whole of what
// conformsToProtocol: asks, and a protocol carrying the guest's own 32-bit
// method encodings is exactly what the encoding fixer reads back out of the
// runtime to correct a guest encoding with -- so filling one in would feed
// that its own input.
// The host's Protocol for a guest protocol_t: the runtime's own where it has
// one of that name, otherwise made here -- and made with the protocols the
// guest's declaration incorporates, ahead of its registration, because that
// is the one part of a declaration conformsToProtocol: reads. A class conforms
// to whatever its protocols conform to: Firebase's FIRInstallations declares
// only FIRInstallationsInstanceProvider, which incorporates FIRLibrary, and
// with that protocol registered empty FIRApp raised "Class FIRInstallations
// attempted to register components, but it does not conform to FIRLibrary"
// at launch. Still no method descriptions: see addGuestProtocols.
void* ObjCBridge::hostProtocolForGuest(uint32_t entry, int depth) {
    if (!entry || depth > 8 || !memory_.isMapped(entry) ||
        static_cast<uint64_t>(entry) + 12 > memory_.regionEnd(entry)) {
        return nullptr;
    }
    const std::string name = guestString(memory_.read<uint32_t>(entry + 4));
    if (name.empty()) return nullptr;
    if (Protocol* known = objc_getProtocol(name.c_str())) return (void*)known;
    Protocol* made = objc_allocateProtocol(name.c_str());
    // Refused for a name another app's guest protocol already took, which is
    // the same question asked twice.
    if (!made) return (void*)objc_getProtocol(name.c_str());
    // protocol_t: isa, name, protocols -- the incorporated list is the third
    // word, a count and then the records.
    const uint32_t list = memory_.read<uint32_t>(entry + 8);
    if (list && memory_.isMapped(list) && static_cast<uint64_t>(list) + 4 <= memory_.regionEnd(list)) {
        const uint32_t count = memory_.read<uint32_t>(list);
        for (uint32_t i = 0; i < count && i < 64; ++i) {
            const uint32_t at = list + 4 + i * 4;
            if (static_cast<uint64_t>(at) + 4 > memory_.regionEnd(list)) break;
            if (Protocol* inner = (Protocol*)hostProtocolForGuest(memory_.read<uint32_t>(at), depth + 1))
                protocol_addProtocol(made, inner);
        }
    }
    objc_registerProtocol(made);
    std::lock_guard<std::mutex> held(g_protocol_sigs_mutex);
    g_guest_only_protocols.insert(name);
    return (void*)made;
}

void ObjCBridge::addGuestProtocols(void* cls_v, uint32_t ro) {
    Class cls = (Class)cls_v;
    constexpr uint32_t kRoProtocols = 24;
    if (!memory_.isMapped(ro) || ro + kRoProtocols + 4 > memory_.regionEnd(ro)) return;
    const uint32_t list = memory_.read<uint32_t>(ro + kRoProtocols);
    if (!list || !memory_.isMapped(list) ||
        static_cast<uint64_t>(list) + 4 > memory_.regionEnd(list)) {
        return;
    }
    const uint32_t end = memory_.regionEnd(list);
    const uint32_t count = memory_.read<uint32_t>(list);
    if (count > 512) return;
    for (uint32_t i = 0; i < count; ++i) {
        const uint32_t at = list + 4 + i * 4;
        if (at < list || static_cast<uint64_t>(at) + 4 > end) break;
        const uint32_t entry = memory_.read<uint32_t>(at);
        if (!entry || !memory_.isMapped(entry) ||
            static_cast<uint64_t>(entry) + 8 > memory_.regionEnd(entry)) {
            continue;
        }
        const std::string name = guestString(memory_.read<uint32_t>(entry + 4));
        if (name.empty()) continue;
        Protocol* p = (Protocol*)hostProtocolForGuest(entry, 0);
        if (p) class_addProtocol(cls, p);
        // An empty one's declarations, kept for guestProtocolSignature.
        bool guest_only = false;
        {
            std::lock_guard<std::mutex> held(g_protocol_sigs_mutex);
            guest_only = g_guest_only_protocols.count(name) != 0;
        }
        if (guest_only) collectProtocolSignatures(cls_v, entry, 0);
    }
    bool any = false;
    {
        std::lock_guard<std::mutex> held(g_protocol_sigs_mutex);
        auto it = g_protocol_sigs.find(cls_v);
        any = it != g_protocol_sigs.end() && !it->second.empty();
    }
    if (any)
        class_addMethod(cls, @selector(methodSignatureForSelector:), (IMP)guestProtocolSignature,
                        "@@::");
}

// A guest protocol_t's instance methods, required and optional, and those of
// the protocols it inherits, into the table guestProtocolSignature reads.
void ObjCBridge::collectProtocolSignatures(void* cls_v, uint32_t proto, int depth) {
    if (depth > 8 || !proto || !memory_.isMapped(proto) ||
        static_cast<uint64_t>(proto) + 24 > memory_.regionEnd(proto))
        return;
    for (uint32_t field : {12u, 20u}) {
        const uint32_t list = memory_.read<uint32_t>(proto + field);
        if (!list || !memory_.isMapped(list) ||
            static_cast<uint64_t>(list) + 8 > memory_.regionEnd(list))
            continue;
        const uint32_t entsize = memory_.read<uint32_t>(list) & ~3u;
        const uint32_t count = memory_.read<uint32_t>(list + 4);
        if (entsize < 8 || count > 4096) continue;
        for (uint32_t i = 0; i < count; ++i) {
            const uint32_t at = list + 8 + i * entsize;
            if (static_cast<uint64_t>(at) + 8 > memory_.regionEnd(list)) break;
            const std::string sel = guestString(memory_.read<uint32_t>(at));
            const std::string types = guestString(memory_.read<uint32_t>(at + 4));
            if (sel.empty() || types.empty()) continue;
            std::lock_guard<std::mutex> held(g_protocol_sigs_mutex);
            g_protocol_sigs[cls_v].emplace(sel, types);
        }
    }
    const uint32_t inherited = memory_.read<uint32_t>(proto + 8);
    if (!inherited || !memory_.isMapped(inherited) ||
        static_cast<uint64_t>(inherited) + 4 > memory_.regionEnd(inherited))
        return;
    const uint32_t n = memory_.read<uint32_t>(inherited);
    for (uint32_t i = 0; i < n && i < 64; ++i) {
        const uint32_t at = inherited + 4 + i * 4;
        if (static_cast<uint64_t>(at) + 4 > memory_.regionEnd(inherited)) break;
        collectProtocolSignatures(cls_v, memory_.read<uint32_t>(at), depth + 1);
    }
}

// The properties a guest class_ro_t declares, onto the host stand-in.
//
// A property_list_t is an entsize and a count and then that many
// `{const char* name; const char* attributes;}` pairs -- eight bytes each in
// the guest, and the entsize says so rather than this assuming it.
void ObjCBridge::addGuestProperties(void* cls_v, uint32_t ro) {
    Class cls = (Class)cls_v;
    constexpr uint32_t kRoProperties = 36;
    if (!memory_.isMapped(ro) || ro + kRoProperties + 4 > memory_.regionEnd(ro)) return;
    const int added = addGuestPropertyList(cls_v, memory_.read<uint32_t>(ro + kRoProperties));
    if (added) {
        NSLog(@"ios32: %s declares %d propert%s", class_getName(cls), added,
              added == 1 ? "y" : "ies");
    }
}

int ObjCBridge::addGuestPropertyList(void* cls_v, uint32_t list, bool from_category) {
    Class cls = (Class)cls_v;
    if (!cls || !list || !memory_.isMapped(list) ||
        static_cast<uint64_t>(list) + 8 > memory_.regionEnd(list)) {
        return 0;
    }
    const uint32_t entsize = memory_.read<uint32_t>(list);
    const uint32_t count = memory_.read<uint32_t>(list + 4);
    if (entsize < 8 || count > 4096) return 0;
    int added = 0;
    for (uint32_t i = 0; i < count; ++i) {
        const uint32_t at = list + 8 + i * entsize;
        if (static_cast<uint64_t>(at) + 8 > memory_.regionEnd(at)) break;
        const std::string name = guestString(memory_.read<uint32_t>(at));
        const std::string attrs = guestString(memory_.read<uint32_t>(at + 4));
        if (name.empty()) continue;
        // The attribute string is a comma-separated list, each item a letter
        // and then its value: `T@"NSString",&,N,Vid`. The runtime wants it
        // taken apart again, and the pieces have to outlive the call, which is
        // what the two vectors of strings are for.
        std::vector<std::string> keep;
        for (size_t s = 0; s <= attrs.size();) {
            const size_t e = attrs.find(',', s);
            keep.push_back(attrs.substr(s, e == std::string::npos
                                               ? std::string::npos
                                               : e - s));
            if (e == std::string::npos) break;
            s = e + 1;
        }
        // A layer's @dynamic property is the one whose type the host reads:
        // Core Animation makes its accessors from it in +resolveInstanceMethod:
        // and knows a CGSize only at today's width. For a property declared as
        // T{CGSize=ff},D Core Animation makes nothing, and -display ends on
        // "unknown selector" for the layer's own getter. The framework's
        // structs are respelled there, as a method's are; every other property
        // keeps the guest's spelling, which is what the guest reads back.
        static Class const layer_class = objc_getClass("CALayer");
        const bool layer_dynamic =
            layer_class && !class_isMetaClass(cls) &&
            std::find(keep.begin(), keep.end(), "D") != keep.end() &&
            classDescendsFrom((const void*)cls, layer_class);
        std::vector<std::string> letters(keep.size());
        std::vector<objc_property_attribute_t> pairs;
        for (size_t k = 0; k < keep.size(); ++k) {
            if (keep[k].empty()) continue;
            letters[k] = keep[k].substr(0, 1);
            keep[k] = keep[k].substr(1);
            if (layer_dynamic && letters[k] == "T") keep[k] = widenFrameworkStructs(keep[k]);
            pairs.push_back({letters[k].c_str(), keep[k].c_str()});
        }
        if (pairs.empty()) continue;
        const unsigned int letters_n = static_cast<unsigned int>(pairs.size());
        if (class_addProperty(cls, name.c_str(), pairs.data(), letters_n)) {
            ++added;
        } else if (Class up = class_getSuperclass(cls);
                   up && class_getProperty(up, name.c_str()) == class_getProperty(cls, name.c_str())) {
            // Refused for the one a class above has. See properties_aside_.
            auto takes = [&](void* holder) {
                return class_addProperty((Class)holder, name.c_str(), pairs.data(), letters_n);
            };
            auto holder = std::find_if(property_holders_.begin(), property_holders_.end(), takes);
            if (holder == property_holders_.end()) {
                Class made = objc_allocateClassPair(nil, "Ios32PropertiesOfTheGuest", 0);
                if (!made || !takes((void*)made)) continue;
                holder = property_holders_.insert(holder, (void*)made);
            }
            properties_aside_[cls_v].push_back(class_getProperty((Class)*holder, name.c_str()));
            ++added;
        }
        if (from_category) addLayerDynamicAccessors(cls, name, letters, keep);
    }
    return added;
}

namespace {
// The accessors of one @dynamic layer property, kept as an associated object
// under `key`; see addLayerDynamicAccessors. Scalars go through NSNumber both
// ways.
template <typename T>
void addLayerScalarAccessors(Class cls, SEL get, SEL set, const void* key, const std::string& enc) {
    IMP g = imp_implementationWithBlock(^T(id self) {
        id v = objc_getAssociatedObject(self, key);
        if (![v isKindOfClass:[NSNumber class]]) return T(0);
        if (std::is_floating_point<T>::value) return static_cast<T>([(NSNumber*)v doubleValue]);
        return static_cast<T>([(NSNumber*)v longLongValue]);
    });
    class_addMethod(cls, get, g, (enc + "@:").c_str());
    if (!set) return;
    IMP s = imp_implementationWithBlock(^(id self, T value) {
        objc_setAssociatedObject(self, key, @(value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
    class_addMethod(cls, set, s, ("v@:" + enc).c_str());
}
}  // namespace

// A @dynamic property a guest category declares on a layer class, given
// accessors when the class has none.
//
// CALayer makes a @dynamic property's accessors itself, in
// +resolveInstanceMethod:, from what it has learned of the class's
// properties -- and it learns that once, the first time the class is used,
// which for CALayer was long before the guest's categories were attached.
// A guest may declare one that way on CALayer (AsyncDisplayKit's @dynamic
// trick); with the property added to the class but not to what CALayer had
// cached, its layers still answered "unknown selector" to their own getter in
// -display. Only a category's: a guest subclass's own @dynamic properties are
// known to CALayer when it first uses that class, and its accessors -- with
// implicit animation and the rest -- are the ones to keep.
void ObjCBridge::addLayerDynamicAccessors(void* cls_v, const std::string& name,
                                          const std::vector<std::string>& letters,
                                          const std::vector<std::string>& values) {
    Class cls = (Class)cls_v;
    static Class const layer = objc_getClass("CALayer");
    if (!cls || !layer || class_isMetaClass(cls) || ![cls isSubclassOfClass:layer]) return;
    bool dynamic = false, readonly = false;
    std::string type, getter, setter;
    for (size_t k = 0; k < letters.size(); ++k) {
        if (letters[k] == "D") dynamic = true;
        else if (letters[k] == "R") readonly = true;
        else if (letters[k] == "T") type = values[k];
        else if (letters[k] == "G") getter = values[k];
        else if (letters[k] == "S") setter = values[k];
    }
    if (!dynamic || type.empty() || name.empty()) return;
    if (getter.empty()) getter = name;
    if (setter.empty() && !readonly) {
        setter = "set" + name + ":";
        setter[3] = static_cast<char>(toupper(static_cast<unsigned char>(setter[3])));
    }
    SEL get = sel_registerName(getter.c_str());
    SEL set = readonly ? nullptr : sel_registerName(setter.c_str());
    // Only where nothing answers already: the guest may have written the
    // accessor after all, or the class may have one of its own.
    if (class_getInstanceMethod(cls, get)) return;
    if (set && class_getInstanceMethod(cls, set)) set = nullptr;
    // Kept beside the layer as an associated object, under the getter's
    // selector -- a pointer unique to the property for the process. Not the
    // layer's own key-value store: -valueForKey: calls an accessor whose name
    // is the key, and for a property whose getter is its name that accessor
    // is this one, which then asked again -- an endless recursion that took
    // the launcher down in CAInternAtom.
    const void* key = (const void*)get;
    switch (type[0]) {
        case '@': {
            IMP g = imp_implementationWithBlock(^id(id self) {
                return objc_getAssociatedObject(self, key);
            });
            class_addMethod(cls, get, g, "@@:");
            if (set) {
                IMP s = imp_implementationWithBlock(^(id self, id value) {
                    objc_setAssociatedObject(self, key, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                });
                class_addMethod(cls, set, s, "v@:@");
            }
            break;
        }
        // A guest long is 32 bits, so 'l' and 'L' are an int here.
        case 'c': addLayerScalarAccessors<char>(cls, get, set, key, "c"); break;
        case 'C': addLayerScalarAccessors<unsigned char>(cls, get, set, key, "C"); break;
        case 'B': addLayerScalarAccessors<bool>(cls, get, set, key, "B"); break;
        case 's': addLayerScalarAccessors<short>(cls, get, set, key, "s"); break;
        case 'S': addLayerScalarAccessors<unsigned short>(cls, get, set, key, "S"); break;
        case 'i': case 'l': addLayerScalarAccessors<int>(cls, get, set, key, "i"); break;
        case 'I': case 'L': addLayerScalarAccessors<unsigned>(cls, get, set, key, "I"); break;
        case 'q': addLayerScalarAccessors<long long>(cls, get, set, key, "q"); break;
        case 'Q': addLayerScalarAccessors<unsigned long long>(cls, get, set, key, "Q"); break;
        case 'f': addLayerScalarAccessors<float>(cls, get, set, key, "f"); break;
        case 'd': addLayerScalarAccessors<double>(cls, get, set, key, "d"); break;
        default: return;  // a struct or a pointer: no NSNumber holds it
    }
    NSLog(@"ios32: %s gets accessors for its @dynamic %s (%s)", class_getName(cls),
          name.c_str(), type.c_str());
}

uint32_t ObjCBridge::blockInvokeOf(uint32_t block) const {
    if (!block || !memory_.isMapped(block) ||
        memory_.regionEnd(block) < static_cast<uint64_t>(block) + 20) {
        return 0;
    }
    return memory_.read<uint32_t>(block + 12);
}

// The address a swizzler's "call the original" branches to, worked out at the
// moment the original is still installed.
//
// Two quite different answers, because there are two kinds of method here.
//
// The app's own is easy: it is already a guest address, the caller branches
// straight to it, and a second hook on the same method gets the first hook's
// implementation -- which is the chaining MSHookMessageEx promises. The chain
// is walked because a guest class inherits its superclass's methods and the
// send path walks it too.
//
// A framework's method is the hard one. It is a host address, so there is no
// width at which guest code could branch to it, and the send trap is not an
// answer either: installing the replacement is exactly what makes an ordinary
// send find the replacement, so calling through it would come straight back
// and never stop. The implementation being displaced is therefore given a
// selector of its own on the same class *first*, and what the caller gets is a
// trap that re-sends under that name -- a swizzle, the shape libobjc itself
// would use. Nothing else here has to know: the alias send is marshalled by
// the ordinary path, whatever the signature, struct arguments and struct
// returns included.
//
// Zero when there is no implementation to displace, which a caller should
// hand back as a null rather than as something to branch to.
uint32_t ObjCBridge::displacedImplementation(void* target_v, const void* sel_v,
                                             const char* name,
                                             const char** through) {
    Class target = (Class)target_v;
    SEL sel = (SEL)sel_v;
    const char* unused = nullptr;
    if (!through) through = &unused;
    *through = nullptr;
    if (!target || !sel || !name) return 0;

    // Up the chain only as far as the first class that implements the
    // selector itself: past that, a guest method on a superclass is not what
    // this class runs. ReactiveCocoa hooks -dealloc on UIView and then on
    // UILabel, and asked for UILabel's original it was handed UIView's hook --
    // the block's invoke, as a plain function -- because UIView's entry was
    // found before UILabel's own -dealloc was looked at. The next UILabel
    // teardown called it with self where the block belongs, and the block read
    // its __block variable out of a handle.
    for (Class c = target; c; c = class_getSuperclass(c)) {
        auto it = guest_imps_.find({(const void*)c, (const void*)sel});
        if (it != guest_imps_.end()) {
            *through = "the guest's own";
            return it->second;
        }
        // Not a -dealloc or +allocWithZone: of this side's, which every
        // synthesised class carries and the guest cannot see; see below.
        unsigned n = 0;
        Method* list = class_copyMethodList(c, &n);
        bool own = false;
        for (unsigned i = 0; i < n && !own; ++i) {
            const IMP imp = method_getImplementation(list[i]);
            own = method_getName(list[i]) == sel && imp != (IMP)guestDealloc &&
                  imp != (IMP)guestAllocWithZone;
        }
        free(list);
        if (own) break;
    }

    // A framework's body an exchange put under a name the guest declared in
    // other widths, by the name that has the framework's; see nameTheBody.
    if (const std::string* body = exchangedBody((const void*)target, sel_v)) {
        const Method m = class_getInstanceMethod(target, sel_registerName(body->c_str()));
        const uint32_t addr = m ? trapForAlias(*body, method_getTypeEncoding(m)) : 0;
        if (addr) {
            *through = "the framework's, under an alias";
            return addr;
        }
    }

    Method prior = class_getInstanceMethod(target, sel);
    // Past a method this side put there itself. Every class synthesised from
    // the guest's gets -dealloc and +allocWithZone: of this side's, and the
    // guest cannot see either: on a device its class without a -dealloc of
    // its own answers UIView's. A guest may ask a view subclass of its own for
    // -dealloc and hook UIView with the answer; the alias went onto the
    // subclass, holder of guestDealloc, and every other view's -dealloc re-sent
    // a selector only the subclass had.
    while (prior && (method_getImplementation(prior) == (IMP)guestDealloc ||
                     method_getImplementation(prior) == (IMP)guestAllocWithZone)) {
        Class up = class_getSuperclass(target);
        while (up && class_getInstanceMethod(up, sel) == prior) up = class_getSuperclass(up);
        if (!up) break;
        target = up;
        prior = class_getInstanceMethod(up, sel);
    }
    const char* types = prior ? method_getTypeEncoding(prior) : nullptr;
    if (!prior || !types || !*types) return 0;

    // On the class that holds the method, not the one that was asked about.
    // An inherited implementation is its holder's -- see
    // [[ios32-a-method-is-its-holders]] -- and the alias has to be where every
    // instance that runs the original can be sent it. A guest may ask its own
    // UIView subclass for -dealloc's implementation and hook UIView with the
    // answer: with the alias on the subclass, every other view's dealloc
    // re-sent a selector only the subclass had, and UIKit's own views raised
    // "unrecognized selector" from inside their teardown.
    Class holder = target;
    for (Class up = class_getSuperclass(holder);
         up && class_getInstanceMethod(up, sel) == prior;
         up = class_getSuperclass(up)) {
        holder = up;
    }
    target = holder;

    // The alias is named after the pair rather than counted, and remembered
    // for the process rather than for the session, because the class is the
    // process's own: a relaunch that hooks the same method must find the
    // alias its first launch installed. Counting would add a second alias
    // holding this session's replacement as though it were the original, and
    // the third launch would call through to the second's dead guest code.
    const auto key = std::make_pair((const void*)target, (const void*)sel);
    auto known = g_hook_aliases.find(key);
    if (known == g_hook_aliases.end()) {
        char made[256];
        snprintf(made, sizeof made, "ios32orig_%c%s_%s",
                 class_isMetaClass(target) ? '+' : '-', class_getName(target),
                 name);
        if (!class_addMethod(target, sel_registerName(made),
                             method_getImplementation(prior), types)) {
            return 0;
        }
        known = g_hook_aliases.emplace(key, made).first;
        // For the framework's own name of the body, which its lists of argument widths go by.
        const auto was = body_before_.find((const void*)prior);
        noteAliasStandsFor(made, was == body_before_.end() ? (const void*)sel : was->second.sel);
    }
    aliasWhereTheBodyWas((const void*)prior, (const void*)target, known->second.c_str());
    // One trap per alias, named after it, rather than one per question. A
    // swizzling SDK asks method_getImplementation of the same framework method
    // again and again, and each answer used to be a trap of its own out of a
    // reserve the GLES table and the facet vtables draw on as well, which a
    // guest could spend. The same alias is the same answer.
    const std::string trap = "_ios32_msgorig_" + known->second;
    const bool fresh = orig_send_.find(trap) == orig_send_.end();
    const uint32_t addr = loader_.trapForSymbol(trap);
    if (!addr) return 0;
    if (fresh) {
        orig_send_[trap] = {guestCString(known->second.c_str()),
                            encodingReturnsStret(types)};
        ++orig_sends_;
        // What this session will have to put back. See shutdown.
        host_hooks_.push_back(key);
    }
    *through = "the framework's, under an alias";
    return addr;
}

int ObjCBridge::performBlocksForProbe(bool under_alias) {
    const SEL perform = @selector(performSelector:onThread:withObject:waitUntilDone:modes:);
    const char* name = sel_getName(perform);
    std::string sent = name;
    if (under_alias) {
        // The alias as a guest's swizzle would have it made, and its name as
        // the send trap carries it.
        const BridgeSection section(*this);
        Class holder = [NSObject class];
        if (!displacedImplementation((void*)holder, (const void*)perform, name, nullptr))
            return -1;
        auto known = g_hook_aliases.find({(const void*)holder, (const void*)perform});
        if (known == g_hook_aliases.end()) return -1;
        sent = known->second;
    }
    NSObject* receiver = [[[NSObject alloc] init] autorelease];
    // self, _cmd, the selector to perform, the thread, the object, the flag
    // and the modes: the original's arguments in the original's places.
    const std::vector<uint64_t> words = {
        (uint64_t)(uintptr_t)receiver,
        (uint64_t)(uintptr_t)sel_registerName(sent.c_str()),
        (uint64_t)(uintptr_t)@selector(description),
        (uint64_t)(uintptr_t)[NSThread mainThread],
        0,
        1,
        (uint64_t)(uintptr_t)@[NSRunLoopCommonModes],
    };
    return sendBlocksOutsideTheGuest(receiver, sent.c_str(), words) ? 1 : 0;
}

int ObjCBridge::lockBlocksForProbe(const char* class_name) {
    return sendBlocksForProbe(class_name, "lock", 0, 0);
}

int ObjCBridge::sendBlocksForProbe(const char* class_name, const char* selector,
                                   uint64_t first, uint64_t second) {
    Class cls = objc_getClass(class_name);
    if (!cls) return -1;
    // Made and never initialised or messaged: the classifier reads the
    // receiver's class and sends it nothing, and a coordinator's initialiser
    // wants a model this has no use for.
    id const receiver = class_createInstance(cls, 0);
    if (!receiver) return -1;
    const std::vector<uint64_t> words = {
        (uint64_t)(uintptr_t)receiver,
        (uint64_t)(uintptr_t)sel_registerName(selector),
        first,
        second,
    };
    const int answer = sendBlocksOutsideTheGuest(receiver, selector, words) ? 1 : 0;
    object_dispose(receiver);
    return answer;
}
