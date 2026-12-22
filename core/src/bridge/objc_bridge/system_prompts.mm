// Part of core/src/bridge/objc_bridge.mm: the system's prompts a guest's iOS never showed, and the lifecycle a guest is not told while one may be up. See ios32/system_prompt_hold.h.
// Inside namespace ios32, as every part of the file is.

#if TARGET_OS_IPHONE
namespace {

double appEventClock() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

// A call of the guest's a held resign kept from it: an observer's method, or
// the block it observes with, and the notification. All three are held.
struct HeldAppEventCall {
    id target;
    SEL selector;  // nullptr for a block
    id note;
};

// A notification decided, newest last: what the guest's observers of it are
// answered from, whichever comes first, and for as long as a block on a queue
// of the guest's may still be handed it.
struct DecidedAppEvent {
    id note;  // held
    AppEvent event;
    AppEventVerdict verdict;
    uint64_t hold;     // the hold a Hold or a Drop is part of
    bool delivering;   // until the main queue next comes round, after the post
};

// One for the process, as the prompt and the launcher's defaults are. The
// held calls are the session's, and endAppEventHold lets them go with it.
struct AppEventGate {
    std::mutex mutex;
    SystemPromptHold hold;
    bool read = false;  // the launcher's defaults
    // The call that last opened or moved each kind's window, for the lines.
    std::string by[kSystemPromptKinds];
    bool said_answered[kSystemPromptKinds] = {};
    // Counts holds. The outcome is the latest one's.
    uint64_t hold_serial = 0;
    enum Outcome : uint8_t { Holding, Dropped, Told, Forgotten };
    Outcome outcome = Told;
    std::vector<DecidedAppEvent> decided;
    std::vector<HeldAppEventCall> held;
    bool end_asked = false;  // a look at the windows' end is on the main queue
};

AppEventGate& appEventGate() {
    static AppEventGate* const gate = new AppEventGate;
    return *gate;
}

// Whether trampolineCall looks at a call at all: a window open, a resign
// held, or a notification the guest is not told still being delivered. One
// relaxed load a call into the guest, and false nearly always.
std::atomic<bool> g_app_event_watch{false};
// Whether a notification the guest is not told is being delivered, which is
// when a method that takes no argument is asked about.
std::atomic<bool> g_app_event_delivering{false};
// Whether a resign is held, for -[UIApplication applicationState].
std::atomic<bool> g_app_event_holding{false};
// The kinds a call changes nothing for: answered, or with a sure call made in
// the open window already. What a socket's every packet reads, and all it
// reads then.
std::atomic<uint32_t> g_prompt_settled{0};

// A Hold or a Drop: what the guest is not told.
bool withheld(AppEventVerdict v) {
    return v == AppEventVerdict::Hold || v == AppEventVerdict::Drop;
}

void watchAppEventsLocked(AppEventGate& g) {
    bool delivering = false;
    for (const DecidedAppEvent& d : g.decided)
        delivering = delivering || (d.delivering && withheld(d.verdict));
    g_app_event_delivering.store(delivering, std::memory_order_relaxed);
    g_app_event_watch.store(delivering || g.hold.armed(), std::memory_order_relaxed);
    g_app_event_holding.store(g.hold.holding(), std::memory_order_relaxed);
    uint32_t settled = g.hold.answered();
    for (size_t i = 0; i < kSystemPromptKinds; ++i) {
        const SystemPrompt kind = static_cast<SystemPrompt>(i);
        if (g.hold.openAndSure(kind)) settled |= systemPromptBit(kind);
    }
    g_prompt_settled.store(g.read ? settled : 0, std::memory_order_relaxed);
}

// The kinds answered before, from the launcher's own defaults -- the host's
// NSUserDefaults, not the guest's (see Ios32UserDefaults).
void readAnsweredLocked(AppEventGate& g) {
    if (g.read) return;
    g.read = true;
    uint32_t bits = 0;
    @autoreleasepool {
        NSArray* kept = [[NSUserDefaults standardUserDefaults]
            arrayForKey:@(kSystemPromptsAnsweredDefault)];
        for (id name in kept) {
            if (![name isKindOfClass:[NSString class]]) continue;
            for (size_t i = 0; i < kSystemPromptKinds; ++i) {
                const SystemPrompt kind = static_cast<SystemPrompt>(i);
                if ([(NSString*)name isEqualToString:@(systemPromptKey(kind))])
                    bits |= systemPromptBit(kind);
            }
        }
    }
    g.hold.setAnswered(bits);
}

void writeAnswered(uint32_t bits) {
    @autoreleasepool {
        NSMutableArray* names = [NSMutableArray array];
        for (size_t i = 0; i < kSystemPromptKinds; ++i) {
            const SystemPrompt kind = static_cast<SystemPrompt>(i);
            if (bits & systemPromptBit(kind)) [names addObject:@(systemPromptKey(kind))];
        }
        [[NSUserDefaults standardUserDefaults] setObject:names
                                                  forKey:@(kSystemPromptsAnsweredDefault)];
    }
}

void lookAtAppEventWindowsLater(double after);

// The windows that have run out with no resign in them: closed, their kinds
// remembered, and said. On the main queue, a moment after the first window
// that is still open is to end.
void lookAtAppEventWindows() {
    AppEventGate& g = appEventGate();
    uint32_t remembered = 0, answered = 0;
    double next = 0, now = appEventClock();
    {
        std::lock_guard<std::mutex> lock(g.mutex);
        remembered = g.hold.expire(now);
        answered = g.hold.answered();
        next = g.hold.nextEnd();
        g.end_asked = next > 0;
        watchAppEventsLocked(g);
    }
    for (size_t i = 0; i < kSystemPromptKinds; ++i) {
        const SystemPrompt kind = static_cast<SystemPrompt>(i);
        if (!(remembered & systemPromptBit(kind))) continue;
        NSLog(@"ios32: no resign came within %.0f s of the guest's last call that may put up the "
              @"system's %s prompt: it is taken as answered before, and remembered; a resign is "
              @"told as it comes from now on",
              SystemPromptHold::kWindowSeconds, systemPromptName(kind));
    }
    if (remembered) writeAnswered(answered);
    if (next > 0) lookAtAppEventWindowsLater(next - now);
}

void lookAtAppEventWindowsLater(double after) {
    const double delay = std::max(after, 0.0) + 0.5;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       lookAtAppEventWindows();
                   });
}

// Whether `obj` is an NSNotification, asked of the runtime and not of the
// object: this is asked of the argument of a framework's call into the
// guest, which may be the guest's own object.
bool isNotification(id obj) {
    if (!obj) return false;
    static Class const notification = [NSNotification class];
    for (Class c = object_getClass(obj); c; c = class_getSuperclass(c)) {
        if (c == notification) return true;
    }
    return false;
}

// Which of the four a notification is, by its name: false for any other, and
// for one whose -name is not Foundation's to answer.
bool appEventOf(id note, AppEvent* event, const char** name_out) {
    if (!isNotification(note) ||
        !frameworkObjectToAsk(note, [NSNotification class], {@selector(name)}))
        return false;
    id name = [(NSNotification*)note name];
    static const struct {
        NSNotificationName const* constant;
        const char* text;
        AppEvent event;
    } kFour[] = {
        {&UIApplicationWillResignActiveNotification, "UIApplicationWillResignActiveNotification",
         AppEvent::WillResignActive},
        {&UIApplicationDidBecomeActiveNotification, "UIApplicationDidBecomeActiveNotification",
         AppEvent::DidBecomeActive},
        {&UIApplicationDidEnterBackgroundNotification, "UIApplicationDidEnterBackgroundNotification",
         AppEvent::DidEnterBackground},
        {&UIApplicationWillEnterForegroundNotification, "UIApplicationWillEnterForegroundNotification",
         AppEvent::WillEnterForeground},
    };
    const char* text = nullptr;
    for (const auto& one : kFour) {
        bool same = name == *one.constant;
        if (!same && name) {
            if (!text) text = frameworkUTF8(name);
            same = text && strcmp(text, one.text) == 0;
        }
        if (!same) continue;
        *event = one.event;
        if (name_out) *name_out = one.text;
        return true;
    }
    return false;
}

// Whether this thread is inside the guest's own post: a guest of the era
// may post UIApplicationWillResignActiveNotification itself, to pause itself,
// and that is its own to hear whatever the launcher is doing. The system's
// come from the run loop, outside any send of the guest's.
bool insideTheGuestsOwnPost() {
    const char* sending = g_send_selector;
    return sending && strncmp(sending, "postNotification", 16) == 0;
}

}  // namespace
#endif

// See ios32/system_prompt_hold.h.
void guestMayRaiseSystemPrompt(SystemPrompt kind, const char* by, bool sure) {
#if TARGET_OS_IPHONE
    if (g_prompt_settled.load(std::memory_order_relaxed) & systemPromptBit(kind)) return;
    AppEventGate& g = appEventGate();
    SystemPromptHold::Use use;
    bool look_later = false, say_answered = false;
    {
        std::lock_guard<std::mutex> lock(g.mutex);
        readAnsweredLocked(g);
        use = g.hold.used(kind, appEventClock(), sure);
        if (use == SystemPromptHold::Use::Opened || use == SystemPromptHold::Use::Restarted) {
            g.by[static_cast<size_t>(kind)] = by ? by : "";
            look_later = !g.end_asked;
            g.end_asked = true;
        } else if (use == SystemPromptHold::Use::Answered &&
                   !g.said_answered[static_cast<size_t>(kind)]) {
            g.said_answered[static_cast<size_t>(kind)] = true;
            say_answered = true;
        }
        watchAppEventsLocked(g);
    }
    if (use == SystemPromptHold::Use::Opened || use == SystemPromptHold::Use::Restarted) {
        NSLog(@"ios32: %s %s put up the system's %s prompt, which the guest's iOS never showed: "
              @"for %.0f s from here a resign of the launcher is taken for it, and not told the "
              @"guest unless the launcher goes to the background",
              by, sure ? "may" : "might", systemPromptName(kind), SystemPromptHold::kWindowSeconds);
    } else if (say_answered) {
        NSLog(@"ios32: %s: the system's %s prompt was answered before (the launcher's %s), and "
              @"a resign is told the guest as it comes",
              by, systemPromptName(kind), kSystemPromptsAnsweredDefault);
    }
    if (look_later) lookAtAppEventWindowsLater(SystemPromptHold::kWindowSeconds);
#else
    (void)kind;
    (void)by;
    (void)sure;
#endif
}

#if TARGET_OS_IPHONE
// Whether a resign is held from the guest now: -[UIApplication
// applicationState] is answered Active then, which is what the guest's iOS,
// with no prompt up, would have said. See the arm in msgSend.
bool appEventResignHeld() {
    return g_app_event_holding.load(std::memory_order_relaxed);
}
#endif

#if TARGET_OS_IPHONE
// See the header.
void ObjCBridge::tellGuestDelegate(SEL sel, const char* why) {
    if (shut_down_ || died_ || !launched_delegate_) return;
    id delegate = (id)launched_delegate_;
    if (![delegate respondsToSelector:sel]) return;
    IMP imp = class_getMethodImplementation(object_getClass(delegate), sel);
    if (!imp) return;
    // Worth a line every time: there are four of these in a lock cycle, and
    // whether the guest was told is the first question about anything that
    // survives one.
    NSLog(@"ios32: telling the guest %s%s", sel_getName(sel), why ? why : "");
    ((void (*)(id, SEL, id))imp)(
        delegate, sel, guest_application_ ? (id)guest_application_ : (id)[UIApplication sharedApplication]);
}

// The verdict on one notification of the four, decided once: by the first to
// ask -- observeAppLifecycle's observer, registered before the guest's launch
// callback and so called before the guest's own observers, or a guest
// observer of it that the centre came to first -- and answered from the
// record after that. What follows from it is done here, once: the lines, the
// launcher's defaults, and, for a background that ends a held resign, the
// telling of that resign.
static AppEventVerdict appEventVerdict(ObjCBridge* bridge, id note, AppEvent event,
                                       uint64_t* hold_out) {
    AppEventGate& g = appEventGate();
    AppEventVerdict verdict = AppEventVerdict::Tell;
    uint64_t hold = 0;
    std::vector<HeldAppEventCall> replay, dropped;
    SystemPrompt kind = SystemPrompt::LocalNetwork;
    std::string by;
    double now = appEventClock(), since = 0, asked = 0, next = 0;
    uint32_t answered = 0;
    bool write = false, look_later = false, new_hold = false;
    {
        std::lock_guard<std::mutex> lock(g.mutex);
        for (auto it = g.decided.rbegin(); it != g.decided.rend(); ++it) {
            if (it->note != note) continue;
            if (hold_out) *hold_out = it->hold;
            return it->verdict;
        }
        // Nothing to hold and nothing held, or the guest's own post: told,
        // and not written down.
        if (!g.hold.armed() || insideTheGuestsOwnPost()) return AppEventVerdict::Tell;
        readAnsweredLocked(g);
        const bool was_holding = g.hold.holding();
        const uint32_t before = g.hold.answered();
        kind = g.hold.heldFor();
        since = g.hold.heldSince();
        verdict = g.hold.event(event, now);
        answered = g.hold.answered();
        write = answered != before;
        if (verdict == AppEventVerdict::Hold && !was_holding) {
            new_hold = true;
            ++g.hold_serial;
            g.outcome = AppEventGate::Holding;
            kind = g.hold.heldFor();
            since = g.hold.heldSince();
            asked = g.hold.lastUse(kind);
            by = g.by[static_cast<size_t>(kind)];
        } else if (verdict == AppEventVerdict::Drop) {
            g.outcome = AppEventGate::Dropped;
            dropped.swap(g.held);
        } else if (verdict == AppEventVerdict::TellHeldFirst) {
            g.outcome = AppEventGate::Told;
            replay.swap(g.held);
        }
        hold = g.hold_serial;
        g.decided.push_back({[note retain], event, verdict, hold, true});
        while (g.decided.size() > 8) {
            [g.decided.front().note release];
            g.decided.erase(g.decided.begin());
        }
        // The windows other than the held one still end when they end.
        next = g.hold.nextEnd();
        if (verdict != AppEventVerdict::Hold && next > 0 && !g.end_asked) {
            g.end_asked = true;
            look_later = true;
        }
        watchAppEventsLocked(g);
    }
    if (hold_out) *hold_out = hold;
    // Delivered by the time the main queue comes round: the centre posts on
    // the main thread and calls its observers inside the post.
    const void* decided = (const void*)note;
    dispatch_async(dispatch_get_main_queue(), ^{
        AppEventGate& later = appEventGate();
        std::lock_guard<std::mutex> lock(later.mutex);
        for (DecidedAppEvent& d : later.decided)
            if ((const void*)d.note == decided) d.delivering = false;
        watchAppEventsLocked(later);
    });
    if (look_later) lookAtAppEventWindowsLater(next - now);
    const char* name = systemPromptName(kind);
    switch (verdict) {
        case AppEventVerdict::Tell:
            break;
        case AppEventVerdict::Hold:
            // A second resign inside the first is held with it, unsaid.
            if (new_hold) {
                NSLog(@"ios32: the guest is not told applicationWillResignActive:: the launcher "
                      @"resigned active %.1f s after %s, which is taken for the system's %s "
                      @"prompt, a prompt the guest's iOS never showed",
                      since - asked, by.empty() ? "the guest's last such call" : by.c_str(), name);
            }
            break;
        case AppEventVerdict::Drop: {
            static const char* const kMemory[] = {
                "and is remembered", "and the system says whether it asks again",
                "and may be asked again at the next such call"};
            NSLog(@"ios32: the guest is not told applicationDidBecomeActive: either: the system's "
                  @"%s prompt was answered after %.1f s, %s (%zu call%s of the guest's observers "
                  @"held with the resign let go)",
                  name, now - since, kMemory[static_cast<size_t>(systemPromptMemory(kind))],
                  dropped.size(), dropped.size() == 1 ? "" : "s");
            break;
        }
        case AppEventVerdict::TellHeldFirst:
            NSLog(@"ios32: the launcher went to the background %.1f s into the system's %s "
                  @"prompt: the guest is told the resign it was not told, and then the background",
                  now - since, name);
            break;
    }
    if (write) writeAnswered(answered);
    for (const HeldAppEventCall& c : dropped) {
        [c.target release];
        [c.note release];
    }
    if (verdict == AppEventVerdict::TellHeldFirst && bridge) {
        char why[96];
        snprintf(why, sizeof why, " (held %.1f s for the system's %s prompt)", now - since, name);
        bridge->tellGuestDelegate(@selector(applicationWillResignActive:), why);
        for (const HeldAppEventCall& c : replay) {
            if (c.selector) {
                ((void (*)(id, SEL, id))objc_msgSend)(c.target, c.selector, c.note);
            } else {
                ((void (^)(id))c.target)(c.note);
            }
        }
    }
    for (const HeldAppEventCall& c : replay) {
        [c.target release];
        [c.note release];
    }
    return verdict;
}

// See the header.
bool ObjCBridge::appEventToldToTheGuest(void* note_v) {
    AppEvent event;
    if (!appEventOf((id)note_v, &event, nullptr)) return true;
    const AppEventVerdict v = appEventVerdict(this, (id)note_v, event, nullptr);
    return v == AppEventVerdict::Tell || v == AppEventVerdict::TellHeldFirst;
}

// See the header. Asked by trampolineCall only while g_app_event_watch is
// set, and for a method that takes nothing only while a notification the guest
// is not told is being delivered.
bool ObjCBridge::withholdAppEventCall(void* arg, void* target, const char* selector,
                                      bool takes_note) {
    if (!g_app_event_watch.load(std::memory_order_relaxed)) return false;
    id note = nil;
    uint64_t hold = 0;
    AppEventVerdict verdict = AppEventVerdict::Tell;
    if (takes_note) {
        AppEvent event;
        if (!appEventOf((id)arg, &event, nullptr)) return false;
        note = (id)arg;
        verdict = appEventVerdict(this, note, event, &hold);
    } else {
        // A method that takes nothing has no notification to tell it by: it
        // is the delivery of one the guest is not told if the guest
        // registered it for that notification's name.
        if (!g_app_event_delivering.load(std::memory_order_relaxed) || !target || !selector)
            return false;
        std::vector<std::pair<id, std::string>> delivering;
        {
            AppEventGate& g = appEventGate();
            std::lock_guard<std::mutex> lock(g.mutex);
            for (const DecidedAppEvent& d : g.decided) {
                if (!d.delivering || !withheld(d.verdict)) continue;
                const char* name = nullptr;
                AppEvent event;
                if (appEventOf(d.note, &event, &name)) delivering.push_back({d.note, name});
            }
        }
        for (const auto& d : delivering) {
            if (!observesNotification(target, selector, d.second.c_str())) continue;
            AppEvent event;
            appEventOf(d.first, &event, nullptr);
            note = d.first;
            verdict = appEventVerdict(this, note, event, &hold);
            break;
        }
        if (!note) return false;
    }
    switch (verdict) {
        case AppEventVerdict::Tell:
        case AppEventVerdict::TellHeldFirst:
            return false;
        case AppEventVerdict::Drop:
            return true;
        case AppEventVerdict::Hold:
            break;
    }
    // A resign: kept while its hold lasts, to be made again if the launcher
    // goes to the background; not made at all if it was answered; and let
    // through once it has been told, which is how the kept ones are made.
    AppEventGate& g = appEventGate();
    std::lock_guard<std::mutex> lock(g.mutex);
    if (hold != g.hold_serial) return true;
    switch (g.outcome) {
        case AppEventGate::Holding:
            g.held.push_back(
                {[(id)target retain], selector ? sel_registerName(selector) : nullptr, [note retain]});
            return true;
        case AppEventGate::Dropped:
        case AppEventGate::Forgotten:
            return true;
        case AppEventGate::Told:
            return false;
    }
    return true;
}

// See the header.
void ObjCBridge::endAppEventHold() {
    AppEventGate& g = appEventGate();
    std::vector<HeldAppEventCall> held;
    bool was_holding = false;
    {
        std::lock_guard<std::mutex> lock(g.mutex);
        was_holding = g.hold.holding();
        if (was_holding) {
            g.hold.forgetHeld(appEventClock());
            g.outcome = AppEventGate::Forgotten;
        }
        held.swap(g.held);
        watchAppEventsLocked(g);
    }
    if (was_holding) {
        NSLog(@"ios32: the session ended with a resign held for a system prompt the guest's iOS "
              @"never showed; the guest was told what it is owed on the way out, and %zu held "
              @"call%s of its observers are let go",
              held.size(), held.size() == 1 ? "" : "s");
    }
    for (const HeldAppEventCall& c : held) {
        [c.target release];
        [c.note release];
    }
}
#endif

// ---- The kinds the guest's calls reach through the frameworks: the
// pasteboard, a Bluetooth manager, LocalAuthentication.

#if TARGET_OS_IPHONE
namespace {

// The general pasteboard's changeCount as the guest's own last write left
// it, or -1 before the guest has written; and whether a write has been sent
// since a read last looked. Set at the write's send, which is before it is
// made, and taken at the next read, which is after: content the guest put
// there itself is not another app's, and the system asks nothing of it.
std::atomic<long long> g_paste_own_count{-1};
std::atomic<bool> g_paste_written{false};

// Puts `block` in front of `cls`'s method `sel`: over the class's own, or as
// an override of the one it inherits, so that nothing it inherits from
// changes -- a Method is its holder's. `*was` is what it stands in front of,
// set before the block is put in, and what the block calls on. False where
// the class has no such method.
bool putInFront(Class cls, SEL sel, IMP* was, id block) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return false;
    *was = method_getImplementation(m);
    IMP now = imp_implementationWithBlock(block);
    if (!class_addMethod(cls, sel, now, method_getTypeEncoding(m))) method_setImplementation(m, now);
    return true;
}

// A Bluetooth manager being made, by `by`: the window opens, sure, while
// +[CBManager authorization] (iOS 13.1, which a manager's class inherits)
// says the system has not asked -- the system asks as the manager is made
// -- and not once it has an answer, when the system asks nothing; a power
// alert the manager may put up then is one iOS 5 put up as well.
void bluetoothManagerMade(id manager, const char* by) {
    Class cls = manager ? object_getClass(manager) : nil;
    SEL authorization = sel_registerName("authorization");
    if (!cls || !class_respondsToSelector(object_getClass((id)cls), authorization)) {
        guestMayRaiseSystemPrompt(SystemPrompt::Bluetooth, by, false);
        return;
    }
    const NSInteger answer = ((NSInteger (*)(id, SEL))objc_msgSend)((id)cls, authorization);
    if (answer == 0 /* CBManagerAuthorizationNotDetermined */) {
        guestMayRaiseSystemPrompt(SystemPrompt::Bluetooth, by, true);
        return;
    }
    static std::atomic<bool> said{false};
    if (!said.exchange(true)) {
        NSLog(@"ios32: %s: the system has asked about Bluetooth for the launcher before "
              @"(CBManager.authorization %ld), and asks nothing now: a resign is told the guest "
              @"as it comes",
              by, (long)answer);
    }
}

// The three initialisers of a Bluetooth manager's class, each watched.
void watchBluetoothManager(Class cls, const char* name) {
    static const char* const kInits[] = {"init", "initWithDelegate:queue:",
                                         "initWithDelegate:queue:options:"};
    for (int i = 0; i < 3; ++i) {
        SEL sel = sel_registerName(kInits[i]);
        IMP* was = new IMP(nullptr);  // the process's, as the method is
        const char* by = strdup((std::string("-[") + name + " " + kInits[i] + "]").c_str());
        if (i == 0) {
            putInFront(cls, sel, was, ^id(id self) {
                bluetoothManagerMade(self, by);
                return ((id (*)(id, SEL))*was)(self, sel);
            });
        } else if (i == 1) {
            putInFront(cls, sel, was, ^id(id self, id delegate, id queue) {
                bluetoothManagerMade(self, by);
                return ((id (*)(id, SEL, id, id))*was)(self, sel, delegate, queue);
            });
        } else {
            putInFront(cls, sel, was, ^id(id self, id delegate, id queue, id options) {
                bluetoothManagerMade(self, by);
                return ((id (*)(id, SEL, id, id, id))*was)(self, sel, delegate, queue, options);
            });
        }
    }
}

// See guestBiometryAvailable: read once, as the environment is the process's.
bool guestBiometryOn() {
    static const bool on = guestBiometryAvailable(getenv("IOS32_BIOMETRY"));
    return on;
}

// LAErrorTouchIDNotAvailable, as an iPhone 5 answered it. With no userInfo:
// what the device's says is tools/devprobe's fw.localauth line to read.
NSError* noBiometryError() {
    return [NSError errorWithDomain:@(kLAErrorDomainName) code:kLAErrorTouchIDNotAvailable userInfo:nil];
}

void sayBiometryWithheld(const char* by) {
    static std::atomic<int> said{0};
    if (said.fetch_add(1) < 2) {
        NSLog(@"ios32: %s answered as an iPhone 5, which had no Touch ID: "
              @"LAErrorTouchIDNotAvailable (-6), and nothing put up (IOS32_BIOMETRY=0)",
              by);
    }
}

// An evaluation of a LAContext, `cls` being LAContext, by `by`: the Face ID window
// opens where the host may use Face ID for the launcher -- asked of a context
// of this side's own, -canEvaluatePolicy: of the biometric policy, which
// puts nothing up, then -biometryType -- and the system has not been
// answered (remembered, or a window's sure call made). A phone with Touch ID
// asks nothing: the dialogue it puts up is the evaluation's, which a phone
// of the guest's day with Touch ID put up as well; and one where Face ID
// cannot be used -- none, none enrolled, or the person said no to it for
// the launcher -- asks nothing either.
//
// The question is put to LocalAuthentication's own -canEvaluatePolicy:error:,
// `can`, and not to the one in front of it, which answers as an iPhone 5
// where the guest may not use the host's biometry: the deviceOwner policy
// still goes to the host then, which may use Face ID for it.
void evaluationMayAskForFaceID(Class cls, IMP can, const char* by, bool sure) {
    if (g_prompt_settled.load(std::memory_order_relaxed) & systemPromptBit(SystemPrompt::FaceID)) return;
    SEL can_sel = sel_registerName("canEvaluatePolicy:error:");
    SEL type_sel = sel_registerName("biometryType");
    id probe = can ? [[cls alloc] init] : nil;
    NSError* why = nil;
    const BOOL can_use = probe && ((BOOL (*)(id, SEL, NSInteger, NSError**))can)(
                                      probe, can_sel, (NSInteger)kLAPolicyBiometrics, &why);
    const NSInteger type = probe && [probe respondsToSelector:type_sel]
                               ? ((NSInteger (*)(id, SEL))objc_msgSend)(probe, type_sel)
                               : 0;
    const long code = why ? (long)why.code : 0;
    [probe release];
    if (can_use && type == kLABiometryTypeFaceID) {
        guestMayRaiseSystemPrompt(SystemPrompt::FaceID, by, sure);
        return;
    }
    static std::atomic<int> said{0};
    if (said.fetch_add(1) < 2) {
        NSLog(@"ios32: %s: no window for the system's Face ID prompt: the host %s (biometry "
              @"type %ld, error %ld)",
              by, can_use ? "uses Touch ID or another, which asks nothing"
                      : "cannot use biometry for the launcher now, and asks nothing",
              (long)type, code);
    }
}

// LAContext's three, watched: the two evaluations open the Face ID window;
// -canEvaluatePolicy:error: and -evaluatePolicy:localizedReason:reply: of the
// biometric policy are answered as an iPhone 5 where the guest may not use
// the host's biometry. An evaluation with no reason still raises as the
// framework's does, and the reply of one answered here comes from a queue
// that is not the main one, as LocalAuthentication's private queue's does.
void watchLocalAuthentication(Class cls) {
    NSLog(@"ios32: LocalAuthentication: %s", guestBiometryOn()
              ? "the guest may use the host's biometry (IOS32_BIOMETRY=0 answers as an iPhone 5, "
                "which had none)"
              : "the biometric policy is answered as an iPhone 5, which had no Touch ID "
                "(IOS32_BIOMETRY=0)");
    // LocalAuthentication's own -canEvaluatePolicy:error:, for the question
    // evaluationMayAskForFaceID puts.
    IMP* can = new IMP(nullptr);
    {
        SEL sel = sel_registerName("canEvaluatePolicy:error:");
        IMP* was = can;
        putInFront(cls, sel, was, ^BOOL(id self, NSInteger policy, NSError** error) {
            if (policy == kLAPolicyBiometrics && !guestBiometryOn()) {
                sayBiometryWithheld("-[LAContext canEvaluatePolicy:error:]");
                if (error) *error = noBiometryError();
                return NO;
            }
            return ((BOOL (*)(id, SEL, NSInteger, NSError**))*was)(self, sel, policy, error);
        });
    }
    {
        SEL sel = sel_registerName("evaluatePolicy:localizedReason:reply:");
        IMP* was = new IMP(nullptr);
        putInFront(cls, sel, was, ^(id self, NSInteger policy, id reason, void (^reply)(BOOL, NSError*)) {
            const bool has_reason = [reason isKindOfClass:[NSString class]] && [(NSString*)reason length];
            const bool withheld = policy == kLAPolicyBiometrics && !guestBiometryOn();
            if (withheld && has_reason && reply) {
                sayBiometryWithheld("-[LAContext evaluatePolicy:localizedReason:reply:]");
                void (^answer)(BOOL, NSError*) = reply;
                NSError* error = noBiometryError();
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    answer(NO, error);
                });
                return;
            }
            // One the framework will evaluate, and not refuse for its
            // arguments, which puts nothing up.
            if (!withheld && has_reason && reply &&
                (policy == kLAPolicyBiometrics || policy == kLAPolicyDeviceOwner))
                evaluationMayAskForFaceID(cls, *can, "-[LAContext evaluatePolicy:localizedReason:reply:]",
                                          true);
            ((void (*)(id, SEL, NSInteger, id, id))*was)(self, sel, policy, reason, reply);
        });
    }
    {
        SEL sel = sel_registerName("evaluateAccessControl:operation:localizedReason:reply:");
        IMP* was = new IMP(nullptr);
        putInFront(cls, sel, was, ^(id self, const void* access, NSInteger operation, id reason, id reply) {
            // Whatever the access control asks for, which nothing here can
            // read back out of it: a window that may.
            if ([reason isKindOfClass:[NSString class]] && [(NSString*)reason length] && reply)
                evaluationMayAskForFaceID(
                    cls, *can, "-[LAContext evaluateAccessControl:operation:localizedReason:reply:]",
                    false);
            ((void (*)(id, SEL, const void*, NSInteger, id, id))*was)(self, sel, access, operation,
                                                                      reason, reply);
        });
    }
}

}  // namespace
#endif

// See ios32/system_prompt_hold.h.
void noteGuestPasteboardSend(void* pasteboard, const char* selector) {
#if TARGET_OS_IPHONE
    const PasteboardSend send = pasteboardSend(selector);
    if (send == PasteboardSend::Writes) {
        g_paste_written.store(true, std::memory_order_relaxed);
        return;
    }
    if (send != PasteboardSend::Reads || !pasteboard) return;
    // What changed it last, which the system answers without asking anyone.
    const long long count = (long long)((NSInteger (*)(id, SEL))objc_msgSend)(
        (id)pasteboard, sel_registerName("changeCount"));
    if (g_paste_written.exchange(false, std::memory_order_relaxed))
        g_paste_own_count.store(count, std::memory_order_relaxed);
    if (count == g_paste_own_count.load(std::memory_order_relaxed)) return;
    const std::string by = std::string("-[UIPasteboard ") + selector + "]";
    guestMayRaiseSystemPrompt(SystemPrompt::Paste, by.c_str(), true);
#else
    (void)pasteboard;
    (void)selector;
#endif
}

// See ios32/system_prompt_hold.h.
void watchClassForSystemPrompts(const char* name, void* cls) {
#if TARGET_OS_IPHONE
    if (!name || !cls) return;
    enum : int { kCentral = 1, kPeripheral = 2, kLocalAuthentication = 4 };
    const int which = strcmp(name, "CBCentralManager") == 0      ? kCentral
                      : strcmp(name, "CBPeripheralManager") == 0 ? kPeripheral
                      : strcmp(name, "LAContext") == 0           ? kLocalAuthentication
                                                                 : 0;
    if (!which) return;
    static std::mutex mutex;
    static int watched = 0;
    {
        std::lock_guard<std::mutex> lock(mutex);
        if (watched & which) return;
        watched |= which;
    }
    if (which == kLocalAuthentication) {
        watchLocalAuthentication((Class)cls);
    } else {
        watchBluetoothManager((Class)cls, name);
    }
#else
    (void)name;
    (void)cls;
#endif
}
