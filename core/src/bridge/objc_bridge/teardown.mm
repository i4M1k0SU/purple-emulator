// Part of core/src/bridge/objc_bridge.mm: the end of a session: tearDownGuestInstances() and releaseHandles().
// How many references a retired session gives back on an object: the two the
// table took and whatever the guest took itself and can no longer return --
// no guest code runs again, so a reference the guest holds in an ivar is now
// nobody's -- unless the object has fewer than that.
//
// It can. A guest's CFRelease reaches the object without the ledger that
// guards its -release, so a release of something it was only lent takes a
// reference that was not its to take; the second of the table's two was
// there to absorb exactly that. One session had an NSURL with a single
// reference left where the table held two, and an __NSCFString freed by the
// first of this function's releases and released again by the second. An object
// that has come up short is given back all but one: one leaked object, where
// freeing it would leave whoever else holds it a dangling pointer.
//
// The count is read before anything is released, while the object is
// certainly alive, and the ledger's entry goes with it.
// Whether a framework class is part of the system keyboard: UIKit's
// UIKeyboard*, its input views and its remote keyboard, and TextInputUI's
// candidate bar (TUI*). Asked of the class and each superclass, since what
// the keyboard makes is often a private subclass of one of these. See the
// keyboard rule in releaseHandles.
//
// Told by the names because nothing published says whether an object is the
// keyboard's. The classes these prefixes are after are not in the SDK, and
// the SDK's own would not stand in for them: the prefixes take in 277 classes
// of iOS 16.4's UIKitCore and 95 of its TextInputUI, and 350 and 185 of iOS
// 27.3's (counted in the simulator runtimes), and the SDK declares four of
// them -- UIKeyboardLayoutGuide, UIInputView, UIInputViewController and, in
// 27.3, UIInputSuggestion. The one the rule was written for,
// _UIKeyboardStateManager, is in 27.3's UIKitCore and Mac Catalyst 26.7's and
// not in 16.4's. A guest comes to hold such objects through published calls
// as well: +[UITextInputMode activeInputModes] answered forty of class
// UIKeyboardInputMode on Mac Catalyst 26.7. The image a class is in
// (class_getImageName, +[NSBundle bundleForClass:]) would tell TextInputUI's
// apart, but UIKit's keyboard is in UIKitCore with the rest of UIKit, so it
// would keep every UIKit object a session held.
[[maybe_unused]] static bool isKeyboardMachinery(const void* cls) {
    static const char* const kPrefixes[] = {
        "UIKeyboard", "_UIKeyboard", "UIRemoteKeyboard", "_UIRemoteKeyboard",
        "UIInput",    "_UIInput",    "TUI",
    };
    for (Class c = (Class)cls; c; c = class_getSuperclass(c)) {
        const char* name = class_getName(c);
        for (const char* p : kPrefixes)
            if (strncmp(name, p, strlen(p)) == 0) return true;
    }
    return false;
}

static long referencesToGiveBack(id obj, long table, long owed, bool* came_up_short) {
    const long ours = table + owed;
    *came_up_short = false;
    // A class keeps no count, and neither does a singleton answering
    // NSUIntegerMax or a placeholder: nothing here frees one or finds it short.
    if (object_isClass(obj)) return 0;
    const long count = (long)CFGetRetainCount((CFTypeRef)obj);
    // Nor does an object whose count is a sentinel rather than a count -- a
    // constant string, a static CF object -- whatever exact value its class
    // chose to answer: a billion references is not something anybody took.
    if (count >= (1L << 30)) return 0;
    if (count < 0 || count >= ours) return count < 0 ? 0 : ours;
    *came_up_short = true;
    return std::max(0L, count - 1);
}

namespace {
static void detachGuestViewForTeardown(id self);  // see its definition, below
static void detachControllerFromItsView(id vc);   // and this one's
bool viewTreeHasDeadStorage(id view, int depth);
}  // namespace

const void* volatile g_teardown_object = nullptr;
const char* volatile g_teardown_class = nullptr;
thread_local const char* g_send_selector = nullptr;
thread_local uint32_t g_send_word = 0;
thread_local const void* g_send_object = nullptr;

// See noteLetGo in the header. The table being collected is the teardown's
// own (one thread, no lock); the published one is swapped in whole, through
// atomics a signal handler may load, and the one before it is freed only
// after nothing can be handed it any more.
namespace {
struct LetGo {
    const void* obj;
    const char* cls;
    bool corpse;  // taken apart and marked, rather than only let go of
};
std::vector<LetGo>* g_let_go_building = nullptr;
std::unordered_set<const void*>* g_let_go_corpses = nullptr;
std::vector<LetGo>* g_let_go_kept = nullptr;
std::atomic<const LetGo*> g_let_go{nullptr};
std::atomic<size_t> g_let_go_count{0};
}  // namespace

void noteLetGo(const void* obj) {
    if (!obj) return;
    if (!g_let_go_building) g_let_go_building = new std::vector<LetGo>();
    g_let_go_building->push_back({obj, class_getName(object_getClass((id)obj)), false});
}

void noteLetGoCorpse(const void* obj) {
    if (!obj) return;
    if (!g_let_go_corpses) g_let_go_corpses = new std::unordered_set<const void*>();
    g_let_go_corpses->insert(obj);
}

void publishLetGo(bool adding) {
    std::vector<LetGo>* made = g_let_go_building;
    g_let_go_building = nullptr;
    std::unordered_set<const void*>* corpses = g_let_go_corpses;
    g_let_go_corpses = nullptr;
    if (made && corpses) {
        for (LetGo& e : *made)
            if (corpses->count(e.obj)) e.corpse = true;
    }
    delete corpses;
    if (!made) return;
    // What a stop left for later turns is added to what the stop published,
    // which is still the last session's.
    if (adding && g_let_go_kept)
        made->insert(made->end(), g_let_go_kept->begin(), g_let_go_kept->end());
    std::sort(made->begin(), made->end(),
              [](const LetGo& a, const LetGo& b) { return a.obj < b.obj; });
    g_let_go_count.store(0);
    g_let_go.store(nullptr);
    delete g_let_go_kept;
    g_let_go_kept = made;
    g_let_go.store(made->data());
    g_let_go_count.store(made->size());
}

const char* letGoClassOf(const void* obj, bool* corpse) {
    if (corpse) *corpse = false;
    const LetGo* table = g_let_go.load();
    const size_t n = g_let_go_count.load();
    if (!table || !obj) return nullptr;
    size_t lo = 0, hi = n;
    while (lo < hi) {
        const size_t mid = lo + (hi - lo) / 2;
        if (table[mid].obj < obj) lo = mid + 1;
        else hi = mid;
    }
    if (lo >= n || table[lo].obj != obj) return nullptr;
    if (corpse) *corpse = table[lo].corpse;
    return table[lo].cls;
}

void ObjCBridge::noteGuestInstance(const void* obj) {
    if (!obj) return;
    std::lock_guard<std::mutex> held(heap_mutex_);
    guest_instances_.insert(obj);
}

// One thread's sends that are out, innermost last. See SendOutside.
//
// Reached through a key and freed by its destructor, not a thread_local of a
// class: a pool that drains as its thread ends can still send, and those are
// destroyed before it does.
struct SendOutside::Thread {
    std::mutex lock;  // the thread's own and the stop's
    std::vector<const void*> used;
    // How many of them the stop has been through. One it took no reference to
    // is null from then on.
    size_t held = 0;

    struct All {
        std::mutex lock;
        std::vector<Thread*> threads;
    };
    static All& all() {
        static All* const made = new All;  // threads outlive the process's statics
        return *made;
    }
    static Thread* here() {
        static const pthread_key_t key = [] {
            pthread_key_t made;
            pthread_key_create(&made, [](void* p) { delete static_cast<Thread*>(p); });
            return made;
        }();
        auto* t = static_cast<Thread*>(pthread_getspecific(key));
        if (!t) {
            t = new Thread;
            pthread_setspecific(key, t);
        }
        return t;
    }
    Thread() {
        std::lock_guard<std::mutex> guard(all().lock);
        all().threads.push_back(this);
    }
    ~Thread() {
        {
            std::lock_guard<std::mutex> guard(all().lock);
            auto& threads = all().threads;
            threads.erase(std::find(threads.begin(), threads.end(), this));
        }
        // A thread that ended inside a send: pthread_exit unwinds nothing.
        backTo(0);
    }
    void backTo(size_t from) {
        std::vector<const void*> back;
        {
            std::lock_guard<std::mutex> guard(lock);
            for (size_t i = from; i < held; ++i)
                if (used[i]) back.push_back(used[i]);
            held = std::min(held, from);
            used.resize(from);
        }
        for (const void* o : back) [(id)o release];
    }
};

void SendOutside::uses(const void* const* objects, size_t count) {
    if (thread_ || !count) return;
    thread_ = Thread::here();
    std::lock_guard<std::mutex> guard(thread_->lock);
    from_ = thread_->used.size();
    thread_->used.insert(thread_->used.end(), objects, objects + count);
}

SendOutside::~SendOutside() {
    if (thread_) thread_->backTo(from_);
}

size_t SendOutside::holdAll(const GuestMemory& memory) {
    size_t took = 0;
    std::lock_guard<std::mutex> all(Thread::all().lock);
    for (Thread* t : Thread::all().threads) {
        std::lock_guard<std::mutex> guard(t->lock);
        for (; t->held < t->used.size(); ++t->held) {
            const void*& o = t->used[t->held];
            const auto* at = static_cast<const uint8_t*>(o);
            // An instance of the guest's own is taken apart whoever holds it,
            // and left as a corpse that answers.
            const bool guests =
                at >= memory.base() && at < memory.base() + GuestMemory::kAddressSpace;
            if (guests || (reinterpret_cast<uintptr_t>(o) >> 63) || !isNativeObject(o) ||
                !takeAReferenceIfAlive(const_cast<void*>(o))) {
                o = nullptr;
                continue;
            }
            ++took;
        }
    }
    return took;
}

void ObjCBridge::holdWhatSendsUse() {
    if (const size_t took = SendOutside::holdAll(memory_)) {
        NSLog(@"ios32: %zu object%s kept for sends still out in a framework at the stop, until "
              @"they are back", took, took == 1 ? "" : "s");
    }
}

size_t ObjCBridge::tearDownGuestInstances() {
    // The same test releaseHandles makes: nothing of the guest's can run.
    if (!shut_down_ || img_) return 0;
    holdWhatSendsUse();
    // The presentations written down as waiting, let go of on the way out
    // whichever way that is: after the instances have been taken apart, so
    // the release of one that was is the corpse's, which moves nothing. See
    // noteWaitingPresentation.
    struct LetGoOfWaiting {
        std::vector<std::pair<void*, void*>>& list;
        ~LetGoOfWaiting() {
            for (const auto& w : list) {
                [(id)w.first release];
                [(id)w.second release];
            }
            list.clear();
        }
    } let_go_of_waiting{waiting_presentations_};
    std::vector<const void*> all;
    {
        std::lock_guard<std::mutex> held(heap_mutex_);
        all.assign(guest_instances_.begin(), guest_instances_.end());
        guest_instances_.clear();
    }
    if (all.empty()) return 0;
    const uint64_t corpse = reinterpret_cast<uint64_t>(objc_getClass("Ios32Corpse"));
    auto alive = [&](const void* p) {
        uint64_t isa = 0;
        memcpy(&isa, p, sizeof isa);
        return isa != corpse;
    };
    // Only what is still an object. The list is of every instance the session
    // made, and an instance the guest freed by hand -- free() on an object,
    // which an MRC app of this era can do -- leaves a block whose first word
    // is whatever the heap's next tenant wrote there. Read as an isa, that
    // gives object_getClass something that is no class, and class_getSuperclass
    // takes the launcher down as the session closes. Asked the careful way,
    // with no message; the corpse marker is a registered class and passes.
    all.erase(std::remove_if(all.begin(), all.end(),
                             [](const void* p) { return nativeClassOf(p) == nullptr; }),
              all.end());
    if (all.empty()) return 0;
    for (const void* p : all) {
        if (alive(p)) noteLetGo(p);
    }
    // Except a controller still in a presentation, on either end. UIKit runs
    // part of a presentation transition after the next commit, from a block
    // it queued while the guest was alive, and that block asks the controller
    // for its window -- a weak load out of the controller's own ivars. Taken
    // apart, those ivars hold the corpse marker, and libobjc aborts on a weak
    // slot whose value it never registered -- after the instances have been
    // taken apart, with nothing of the guest's on the stack. Left whole, the
    // controller is what UIKit expects, and it goes when UIKit lets go of it.
    // Asked through UIViewController's own getters, because an override is
    // guest code.
    std::unordered_set<const void*> presenting;
#if TARGET_OS_IPHONE
    static Class view_class = objc_getClass("UIView");
    // Which controllers have a view in a window, asked before any view is
    // moved: moving one out of its window is what makes UIKit queue the
    // controller's disappearance for after the next commit, and that block
    // asks the controller for its window -- a weak load out of its ivars.
    // With the controller taken apart under it, libobjc finds garbage in that
    // slot, from the after-commit queue. Those are left whole below, as a
    // presentation is.
    std::unordered_set<const void*> on_screen;
    {
        static Class vc_class = objc_getClass("UIViewController");
        IMP loaded = class_getMethodImplementation(vc_class, @selector(viewIfLoaded));
        IMP window_of = class_getMethodImplementation(view_class, @selector(window));
        // And a controller in the middle of a transition, whose own view may
        // already be out of the window: UIKit finishes the transition after
        // the session, from its animation's completion, and asks every
        // controller in it for what it shows. When a session runs out of time
        // during a push, the navigation controller's
        // -_hideShowNavigationBarDidStop:... collects each child's
        // navigationItem, a child taken apart answers nil, and -[__NSArrayM
        // insertObject:atIndex:] raises out of the main queue. The coordinator
        // is the parent's for a child, so one in a pushing navigation
        // controller is caught here and its family below.
        IMP coordinator =
            class_getMethodImplementation(vc_class, @selector(transitionCoordinator));
        for (const void* p : all) {
            if (!alive(p)) continue;
            if (!classDescendsFrom((const void*)object_getClass((id)p), vc_class)) continue;
            @autoreleasepool {
                @try {
                    id v = ((id (*)(id, SEL))loaded)((id)p, @selector(viewIfLoaded));
                    if ((v && ((id (*)(id, SEL))window_of)(v, @selector(window))) ||
                        ((id (*)(id, SEL))coordinator)((id)p, @selector(transitionCoordinator)))
                        on_screen.insert(p);
                } @catch (NSException*) {
                }
            }
        }
    }
    // Then what is left whole, and every view in its trees, asked before any
    // view is moved, as on_screen is. The views are taken out of their
    // hierarchies below, every one but these; asked after that, the walk of a
    // kept controller's tree found its root and nothing under it -- "and 0
    // views of theirs" -- and a guest date picker inside a kept popover was
    // taken apart while UIKit's calendar, presented from it, was still up.
    // UIKit finished that presentation after the session, and the glass
    // popover's SwiftUI graph cast the corpse to UIView: "Could not cast value
    // of type 'Ios32Corpse' to 'UIView'", and the launcher was gone.
    {
        static Class vc_class = objc_getClass("UIViewController");
        IMP by = class_getMethodImplementation(vc_class, @selector(presentingViewController));
        IMP of = class_getMethodImplementation(vc_class, @selector(presentedViewController));
        for (const void* p : all) {
            if (!alive(p)) continue;
            if (!classDescendsFrom((const void*)object_getClass((id)p), vc_class)) continue;
            @autoreleasepool {
                @try {
                    if (((id (*)(id, SEL))by)((id)p, @selector(presentingViewController)) ||
                        ((id (*)(id, SEL))of)((id)p, @selector(presentedViewController)))
                        presenting.insert(p);
                } @catch (NSException*) {
                }
            }
        }
        presenting.insert(on_screen.begin(), on_screen.end());
        // And every controller related to one of those, because UIKit's
        // trait propagation walks the family rather than the one: a
        // presented navigation controller's commit after the session updates
        // its children's cached traits, and a child taken apart answers it
        // with "UIViewController is missing its initial trait collection" out
        // of the CoreAnimation commit, past every handler, which ends the
        // launcher. Children, parent and both ends of a presentation, through
        // the same native getters.
        IMP kids = class_getMethodImplementation(vc_class, @selector(childViewControllers));
        IMP up = class_getMethodImplementation(vc_class, @selector(parentViewController));
        const std::unordered_set<const void*> guests(all.begin(), all.end());
        std::vector<const void*> work(presenting.begin(), presenting.end());
        // Through the framework's own containers as well: a guest controller
        // in a UINavigationController's stack, under a view out of sight, is
        // a child of a controller that is not the guest's, and walking only
        // the guest's family stopped at it. A window was kept with its
        // navigation controller, a child of that was taken apart, and the
        // launcher's own alert -- presented next -- walked the children for
        // their appearance and died in objc_retain. Framework controllers are
        // walked through and never kept; only the guest's are. The roots of the
        // guest's windows start the walk too.
        std::unordered_set<const void*> walked(presenting.begin(), presenting.end());
        // The framework's controllers met on the way, whose delegate may be a
        // guest object about to be taken apart; see below.
        std::vector<id> containers;
        for (void* w : guest_windows_) {
            @autoreleasepool {
                @try {
                    if (id root = [(UIWindow*)w rootViewController]) {
                        if (walked.insert((const void*)root).second) {
                            if (!guests.count((const void*)root) || alive((const void*)root)) {
                                if (guests.count((const void*)root)) presenting.insert((const void*)root);
                                else containers.push_back(root);
                                work.push_back((const void*)root);
                            }
                        }
                    }
                } @catch (NSException*) {
                }
            }
        }
        // And a presentation UIKit has put off until a transition under way
        // is done, which it makes after the session: the controller it will
        // present belongs to nothing yet, so nothing above reaches it. See
        // noteWaitingPresentation. Still waiting is what both getters say --
        // not made, and its presenter's transition not over -- asked through
        // UIViewController's own, as the rest are. Both were retained when
        // written down, so both are still objects.
        IMP coordinator =
            class_getMethodImplementation(vc_class, @selector(transitionCoordinator));
        size_t waiting = 0;
        for (const auto& w : waiting_presentations_) {
            @autoreleasepool {
                @try {
                    if (((id (*)(id, SEL))by)((id)w.first, @selector(presentingViewController)) ||
                        !((id (*)(id, SEL))coordinator)((id)w.second,
                                                       @selector(transitionCoordinator)))
                        continue;
                    const void* shown = w.first;
                    if (!walked.insert(shown).second) continue;
                    if (guests.count(shown)) {
                        if (!alive(shown)) continue;
                        presenting.insert(shown);
                    } else {
                        containers.push_back((id)shown);
                    }
                    work.push_back(shown);
                    ++waiting;
                } @catch (NSException*) {
                }
            }
        }
        if (waiting) {
            NSLog(@"ios32: %zu presentation(s) UIKit put off until a transition is "
                  @"done will be made after the session; kept whole with what they show",
                  waiting);
        }
        while (!work.empty()) {
            const void* p = work.back();
            work.pop_back();
            @autoreleasepool {
                @try {
                    NSMutableArray* near = [NSMutableArray array];
                    if (NSArray* c = ((id (*)(id, SEL))kids)((id)p, @selector(childViewControllers)))
                        [near addObjectsFromArray:c];
                    for (id o : {((id (*)(id, SEL))up)((id)p, @selector(parentViewController)),
                                 ((id (*)(id, SEL))by)((id)p, @selector(presentingViewController)),
                                 ((id (*)(id, SEL))of)((id)p, @selector(presentedViewController))}) {
                        if (o) [near addObject:o];
                    }
                    for (id o in near) {
                        if (!walked.insert((const void*)o).second) continue;
                        if (guests.count((const void*)o)) {
                            if (!alive((const void*)o)) continue;
                            presenting.insert((const void*)o);
                        } else if (!classDescendsFrom((const void*)object_getClass(o), vc_class)) {
                            continue;
                        } else {
                            containers.push_back(o);
                        }
                        work.push_back((const void*)o);
                    }
                } @catch (NSException*) {
                }
            }
        }
        // A framework controller kept with them keeps its delegate too, and a
        // navigation controller's is asked for orientations and the like
        // whenever anything is presented over it. A delegate of the guest's
        // that is not itself kept is taken apart below, so it is let go of
        // here, through UIViewController's family of setters.
        for (id c : containers) {
            @autoreleasepool {
                @try {
                    if (![c respondsToSelector:@selector(delegate)] ||
                        ![c respondsToSelector:@selector(setDelegate:)])
                        continue;
                    id d = ((id (*)(id, SEL))objc_msgSend)(c, @selector(delegate));
                    if (d && guests.count((const void*)d) && !presenting.count((const void*)d))
                        ((void (*)(id, SEL, id))objc_msgSend)(c, @selector(setDelegate:), nil);
                } @catch (NSException*) {
                }
            }
        }
        // And their views, whole trees of them. The transition UIKit finishes
        // after the commit puts the presenting controller's view back into
        // its container, and a view of the guest's class taken apart answers
        // -_backing_outermostLayer out of its layer ivar: a guest that
        // dismisses a modal screen from -applicationDidEnterBackground: on the
        // way out had the launcher end in objc_retain on that ivar's corpse
        // value.
        // Through UIViewController's -viewIfLoaded and UIView's -subviews,
        // because an override of either is guest code.
        IMP loaded = class_getMethodImplementation(vc_class, @selector(viewIfLoaded));
        IMP subs = class_getMethodImplementation([UIView class], @selector(subviews));
        const size_t controllers = presenting.size();
        std::vector<id> views;
        for (const void* p : presenting) {
            @autoreleasepool {
                @try {
                    if (id v = ((id (*)(id, SEL))loaded)((id)p, @selector(viewIfLoaded)))
                        views.push_back(v);
                } @catch (NSException*) {
                }
            }
        }
        // And the framework containers' views, which are laid out with the
        // presentation they are in: a view of the guest's in one -- a bar
        // item's custom view, a title view -- is in no guest controller's
        // tree.
        for (id c : containers) {
            @autoreleasepool {
                @try {
                    if (id v = ((id (*)(id, SEL))loaded)(c, @selector(viewIfLoaded)))
                        views.push_back(v);
                } @catch (NSException*) {
                }
            }
        }
        // And what a popover still up points at, which need be in no tree
        // walked here: a popover presentation holds its source -- a view, or
        // a bar button item -- and today's glass popover reads it again when
        // UIKit finishes the presentation after the commit. Asked of every
        // controller the walk reached, the framework's as well, since a
        // calendar a date picker shows is UIKit's own controller presented
        // from the guest's view. Through -activePresentationController, which
        // answers the one there is and makes none (-popoverPresentationController
        // makes one), and through the framework's own getters, because an
        // override is guest code. A bar button item of the guest's class is
        // neither a view nor a controller and nothing above keeps it; one a
        // kept popover is shown from is kept, with its custom view.
        static Class popover_class = objc_getClass("UIPopoverPresentationController");
        static Class item_class = objc_getClass("UIBarButtonItem");
        size_t kept_items = 0;
        if (popover_class && item_class &&
            class_respondsToSelector(vc_class, @selector(activePresentationController))) {
            IMP active =
                class_getMethodImplementation(vc_class, @selector(activePresentationController));
            IMP source_view = class_getMethodImplementation(popover_class, @selector(sourceView));
            const bool has_source_item =
                class_respondsToSelector(popover_class, @selector(sourceItem));
            IMP source_item = has_source_item
                                  ? class_getMethodImplementation(popover_class, @selector(sourceItem))
                                  : nullptr;
            IMP bar_item = class_getMethodImplementation(popover_class, @selector(barButtonItem));
            IMP custom_view = class_getMethodImplementation(item_class, @selector(customView));
            auto keepSource = [&](id from) {
                if (!from) return;
                const void* cls = (const void*)object_getClass(from);
                if (classDescendsFrom(cls, view_class)) {
                    views.push_back(from);
                    return;
                }
                if (!classDescendsFrom(cls, item_class)) return;
                if (guests.count((const void*)from)) {
                    if (!alive((const void*)from)) return;
                    if (presenting.insert((const void*)from).second) ++kept_items;
                }
                if (id shown = ((id (*)(id, SEL))custom_view)(from, @selector(customView)))
                    views.push_back(shown);
            };
            for (const void* c : walked) {
                if (guests.count(c) && !alive(c)) continue;
                if (!classDescendsFrom((const void*)object_getClass((id)c), vc_class)) continue;
                @autoreleasepool {
                    @try {
                        id pc = ((id (*)(id, SEL))active)((id)c,
                                                          @selector(activePresentationController));
                        if (!pc || !classDescendsFrom((const void*)object_getClass(pc), popover_class))
                            continue;
                        keepSource(((id (*)(id, SEL))source_view)(pc, @selector(sourceView)));
                        if (source_item)
                            keepSource(((id (*)(id, SEL))source_item)(pc, @selector(sourceItem)));
                        keepSource(((id (*)(id, SEL))bar_item)(pc, @selector(barButtonItem)));
                    } @catch (NSException*) {
                    }
                }
            }
        }
        if (kept_items) {
            NSLog(@"ios32: %zu bar button item(s) of the guest's a popover was still "
                  @"shown from; left whole with their custom views",
                  kept_items);
        }
        size_t kept_views = 0;
        while (!views.empty()) {
            id v = views.back();
            views.pop_back();
            const bool guest = guests.count((const void*)v);
            if (guest && !alive((const void*)v)) continue;
            if (guest && presenting.insert((const void*)v).second) ++kept_views;
            @autoreleasepool {
                @try {
                    for (id sub in ((NSArray * (*)(id, SEL)) subs)(v, @selector(subviews)))
                        views.push_back(sub);
                } @catch (NSException*) {
                }
            }
        }
        if (!presenting.empty()) {
            NSLog(@"ios32: %zu of the guest's controllers were still in a "
                  @"presentation or a window, or related to one, and %zu views of "
                  @"theirs; left whole for UIKit to finish with",
                  controllers, kept_views);
        }
    }
    // Then every other view out of every hierarchy, through UIView's own
    // implementation -- an override would be guest code -- and with its
    // subviews taken out of it, which is what clears their pointers back to
    // a view that is about to be a corpse. See detachGuestViewForTeardown.
    // What is left whole stays where it is, its tree as it was: UIKit
    // finishes with it. A kept view under a view that goes is taken out of
    // that one, which is the pointer that would have named a corpse.
    //
    // UIKit can refuse, and refuses by raising: a tab bar is managed by its
    // controller, and taking it out of its superview raises "Cannot modify
    // constraints for UITabBar managed by a controller" through this function
    // and ends the launcher. A view UIKit will not let go of is left where it
    // is; it is still destructed below, which is what gives back what it holds.
    IMP unparent = class_getMethodImplementation(view_class, @selector(removeFromSuperview));
    size_t refused = 0;
    for (const void* p : all) {
        if (!alive(p) || presenting.count(p)) continue;
        if (!classDescendsFrom((const void*)object_getClass((id)p), view_class)) continue;
        @autoreleasepool {
            g_teardown_object = p;
            g_teardown_class = class_getName(object_getClass((id)p));
            @try {
                ((void (*)(id, SEL))unparent)((id)p, @selector(removeFromSuperview));
                detachGuestViewForTeardown((id)p);
            } @catch (NSException*) {
                ++refused;
            }
            g_teardown_object = nullptr;
            g_teardown_class = nullptr;
        }
    }
    if (refused) {
        NSLog(@"ios32: %zu of the guest's views UIKit would not take out of their "
              @"hierarchy; destructed where they stand",
              refused);
    }
    // And the delegate and data-source links UIKit keeps on a guest object,
    // cut by UIKit's own setter while both ends are still alive. UIKit holds
    // a delegate weakly and hangs a _UIWeakHelper on it whose dealloc asks the
    // holder for its delegate. Destructed in an arbitrary order, with no
    // dealloc ever sent, a guest UINavigationController or UIScrollView
    // subclass went first, and its weak slot held a value libobjc no longer
    // knew. The helper's question then faulted in objc_retain when the
    // delegate followed. Four apps of the corpus crawl ended the launcher that
    // way as their session closed. The setter is the first native ancestor's,
    // because an override is guest code and the session is over.
    {
        static Class vc_class = objc_getClass("UIViewController");
        for (const void* p : all) {
            if (!alive(p)) continue;
            const void* cls = (const void*)object_getClass((id)p);
            if (!classDescendsFrom(cls, view_class) && !classDescendsFrom(cls, vc_class)) continue;
            Class native = (Class)cls;
            while (native && strncmp(class_getName(native), "ios32_", 6) == 0)
                native = class_getSuperclass(native);
            if (!native) continue;
            for (SEL s : {@selector(setDelegate:), @selector(setDataSource:)}) {
                if (!class_respondsToSelector(native, s)) continue;
                IMP imp = class_getMethodImplementation(native, s);
                @autoreleasepool {
                    @try {
                        ((void (*)(id, SEL, id))imp)((id)p, s, nil);
                    } @catch (NSException*) {
                    }
                }
            }
        }
    }
#endif
#if TARGET_OS_IPHONE
    // And every other controller's view told it has none, through
    // UIViewController's own -setView:, which is what its -dealloc does on a
    // device and what nothing here runs. A view holds its controller as an
    // unretained back pointer, and an app of this era puts a controller's
    // view inside another's without making it a child -- so the family above
    // does not reach it, and when UIKit moved the view of the one presentation
    // it was left to finish, it updated the traits of each view's controller
    // in turn and reached a corpse, raising "missing its initial trait
    // collection" out of the after-commit queue. Only where the view was ever
    // loaded, which is asked without loading one.
    //
    // Except a view with a dead object somewhere in its tree. -setView: walks
    // the whole tree it lets go of, and a view whose own storage is dead --
    // an ad view whose _layer had been freed -- cannot even be taken out of
    // its superview: UIKit asks the layer which superview it has, and the
    // view stays where it was. Told nil, one controller's view walked into it
    // and sent the freed layer -frame. Such a controller is cut from its view
    // by its ivars, as a refused -dealloc's is, and the tree is kept, as the
    // handles' teardown keeps one: let go of, its views would walk it again
    // in their own -dealloc.
    {
        static Class vc_class = objc_getClass("UIViewController");
        IMP loaded = class_getMethodImplementation(vc_class, @selector(viewIfLoaded));
        IMP set_view = class_getMethodImplementation(vc_class, @selector(setView:));
        size_t kept_trees = 0;
        for (const void* p : all) {
            if (!alive(p) || presenting.count(p)) continue;
            if (!classDescendsFrom((const void*)object_getClass((id)p), vc_class)) continue;
            @autoreleasepool {
                @try {
                    id view = ((id (*)(id, SEL))loaded)((id)p, @selector(viewIfLoaded));
                    if (view && viewTreeHasDeadStorage(view, 0)) {
                        detachControllerFromItsView((id)p);
                        [view retain];
                        ++kept_trees;
                    } else if (view) {
                        ((void (*)(id, SEL, id))set_view)((id)p, @selector(setView:), nil);
                    }
                } @catch (NSException*) {
                }
            }
        }
        if (kept_trees) {
            NSLog(@"ios32: kept %zu controller view tree(s) with a dead object in them "
                  @"rather than tell their controllers they have none",
                  kept_trees);
        }
    }
#endif
    // Nor a managed object, which belongs to its context rather than to the
    // guest: the context lets go of its registered objects when it is itself
    // let go of, reading each one's object ID on the way. When the context goes
    // after its session, -[NSManagedObjectContext _dispose:] faults in
    // _PFfastOidRetain on a corpse's ID. Left whole, as a presentation is, it
    // goes when Core Data lets go of it.
    static Class managed_object = objc_getClass("NSManagedObject");
    // Then each destructed and marked. A release from something that still
    // holds one now reaches the corpse class, whose retain and release are
    // nothing; a recycled instance has always been left in the same state.
    size_t torn = 0;
    @autoreleasepool {
        for (const void* p : all) {
            if (!alive(p) || presenting.count(p)) continue;
            if (managed_object &&
                classDescendsFrom((const void*)object_getClass((id)p), managed_object))
                continue;
            objc_destructInstance((id)p);
            memcpy(const_cast<void*>(p), &corpse, sizeof corpse);
            // So a crash that finds it in a register says it is one.
            noteLetGoCorpse(p);
            ++torn;
        }
    }
    return torn;
}

// What a stop's give-back had not reached when its two seconds ran out.
//
// The stop let go of it unreturned: a leak of what was left and a stop that
// finishes, which was the right trade while what was left was little. A
// session whose table has four hundred thousand entries -- one that makes
// the same few dozen objects on every tick of a timer -- spent the two
// seconds counting what holds what, gave back five thousand, and left seven
// gigabytes of the rest in the launcher for as long as it ran.
//
// So what is left is kept, in the order the stop would have taken it, and
// given back on later turns of the main thread: a few milliseconds of it, then
// the run loop, then a few more, by the same giveBack and so with every
// decision the stop makes about what must be kept. See the turn in
// releaseHandles.
//
// Each entry carries what the stop knew of it and what goes with the session:
// how many references the table held and how many the ledger says the guest
// did. The table's own references are what keeps an entry's object alive
// until its turn, as they did during the stop; one that dies regardless is
// noticed as it was then, by its reaper, which finds the bridge by its
// generation -- see noteLeftHandleDied.
//
// And that is why none of this outlives the next launch. A reaper answers
// only while its bridge is the newest, the next session reuses the guest's
// memory, and a dealloc here can end in a callback the session before would
// have taken. Whatever is left when a launch begins is finished there, before
// the launch makes anything, with a bound of its own (finishGivingBack); a
// turn that finds a bridge made since lets go of the rest, as the stop used
// to. IOS32_GIVE_BACK_LATER=0 is the stop as it was: the count on the clock,
// and what is left let go of.
struct ObjCBridge::HandlesLeft {
    struct Entry {
        void* obj;
        long table;    // references the table, a shell or a map held
        long owed;     // ...and the guest, by the ledger, read at the stop
        size_t index;  // its slot in the table, for the watch's line
    };
    std::vector<Entry> entries;
    size_t next = 0;
    // The ones that died since, by their reapers. Under guest_owed_mutex_: a
    // reaper runs on whichever thread the last release was on.
    std::unordered_set<const void*> died;
    // What the turns have counted between them, in the order of `tallied` in
    // releaseHandles, and what the watch saw survive.
    size_t tally[12] = {};
    std::map<std::string, size_t> survivors;
    CFAbsoluteTime stopped = 0;  // when the stop was through with its own part
    double worked = 0;           // seconds the turns since have taken
    size_t turns = 0;
    // Of the turn being taken: how long it may run, and whether it is to let
    // go of the rest rather than give any of it back.
    double budget = 0;
    bool let_go = false;
    const char* why_let_go = "";
    // Whether a turn is being taken right now. A release can turn the run
    // loop, and the run loop can bring the next turn.
    bool in_turn = false;
    bool done = false;
};

namespace {
// The bridges with something left, oldest first, and whether a turn is on its
// way. The main thread's.
std::vector<ObjCBridge*> g_handles_left;
bool g_left_turn_due = false;

// How long one later turn gives back for, and how long the run loop has
// between two of them.
constexpr double kLeftTurnSeconds = 0.008;
constexpr int64_t kLeftTurnGapNs = 4 * 1000 * 1000;

bool givesBackLater() {
    static const bool on = [] {
        const char* v = getenv("IOS32_GIVE_BACK_LATER");
        return !(v && v[0] == '0');
    }();
    return on;
}

void scheduleLeftTurn() {
    if (g_left_turn_due) return;
    g_left_turn_due = true;
    // After a gap and not at once: a block that queues its successor on the
    // main queue is run by the same drain, and the run loop would not turn
    // until the last of them.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kLeftTurnGapNs), dispatch_get_main_queue(), ^{
      g_left_turn_due = false;
      ObjCBridge::giveBackOnALaterTurn();
    });
}
}  // namespace

// Called with guest_owed_mutex_ held, by forgetHandle.
void ObjCBridge::noteLeftHandleDied(const void* obj) {
    if (handles_left_) handles_left_->died.insert(obj);
}

size_t ObjCBridge::handlesLeftForLater() const {
    return handles_left_ ? handles_left_->entries.size() - handles_left_->next : 0;
}

// One turn at what is left, for `seconds`; or, with a reason, the rest let
// go of. Answers whether that was the last of it.
bool ObjCBridge::takeLeftTurn(double seconds, const char* why_let_go) {
    if (!handles_left_) return true;
    if (handles_left_->in_turn) return false;
    handles_left_->budget = std::max(0.0, std::min(seconds, 2.0));
    handles_left_->let_go = why_let_go != nullptr;
    handles_left_->why_let_go = why_let_go ? why_let_go : "";
    handles_left_->in_turn = true;
    // A pool of the turn's own, so that what its releases autorelease goes
    // with the turn and not with whatever the main thread does next.
    @autoreleasepool {
        releaseHandles();
    }
    handles_left_->in_turn = false;
    if (!handles_left_->done) return false;
    HandlesLeft* was = handles_left_;
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        handles_left_ = nullptr;
    }
    delete was;
    return true;
}

void ObjCBridge::giveBackOnALaterTurn() {
    if (g_handles_left.empty()) return;
    ObjCBridge* b = g_handles_left.front();
    // A bridge made since means a session that may be running: nothing of an
    // earlier one is released beside it. A launch finishes what is left
    // before it makes one, so this is the case that should not come up.
    if (b->takeLeftTurn(kLeftTurnSeconds, g_bridge == b ? nullptr : "a session made since"))
        g_handles_left.erase(g_handles_left.begin());
    if (!g_handles_left.empty()) scheduleLeftTurn();
}

void ObjCBridge::finishGivingBack(double seconds) {
    if (g_handles_left.empty()) return;
    const CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
    size_t left = 0;
    for (ObjCBridge* b : g_handles_left) left += b->handlesLeftForLater();
    while (!g_handles_left.empty()) {
        ObjCBridge* b = g_handles_left.front();
        // Called from inside one of its turns, which no launch is: nothing
        // here can finish what the caller's caller is in the middle of.
        if (b->handles_left_ && b->handles_left_->in_turn) return;
        const double remaining = seconds - (CFAbsoluteTimeGetCurrent() - began);
        const bool last = b->takeLeftTurn(
            std::min(remaining, 0.5),
            g_bridge != b ? "a session made since"
                          : remaining <= 0 ? "a launch that had waited long enough" : nullptr);
        if (last) g_handles_left.erase(g_handles_left.begin());
    }
    NSLog(@"ios32: finished with the %zu handles an earlier stop had left for later turns "
          @"before this launch, in %.2f s",
          left, CFAbsoluteTimeGetCurrent() - began);
}

// A bridge that goes while it has some left -- a harness's; the launcher's are
// kept -- takes them with it unreturned.
void ObjCBridge::abandonHandlesLeft() {
    g_handles_left.erase(std::remove(g_handles_left.begin(), g_handles_left.end(), this),
                         g_handles_left.end());
    HandlesLeft* was = handles_left_;
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        handles_left_ = nullptr;
    }
    delete was;
}

size_t ObjCBridge::releaseHandles() {
    // Only once releaseGuestCode has said yes, which is what img_ says: from
    // then nothing of the guest's can run, so nothing can hold a token or be
    // about to make one.
    if (!shut_down_ || img_) return 0;
    static const bool watching = getenv("IOS32_HANDLEWATCH") != nullptr;
    // A later turn at what a stop left, or -- with none left -- the stop
    // itself. See HandlesLeft.
    HandlesLeft* const later = handles_left_;
    if (!later) holdWhatSendsUse();
    // What a stop leaves is left only where it can be come back to safely:
    // while this bridge is the newest, which is while its reapers answer.
    const bool leaving = !later && givesBackLater() && g_bridge == this;
    // Made now where anything may be left, so that a reaper's notice of a
    // death has somewhere to go from the first entry left to the last.
    HandlesLeft* const left = leaving ? new HandlesLeft : nullptr;
    if (left) {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        handles_left_ = left;
    }
    std::vector<HandlesLeft::Entry> none_left;
    std::vector<HandlesLeft::Entry>& left_for_later = left ? left->entries : none_left;
    // What the ledger said at the stop of the entry a later turn is on; the
    // ledger itself went with the stop.
    long later_owed = 0;
    auto owedFor = [&](const void* obj) -> long {
        if (later) return std::exchange(later_owed, 0L);
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        auto it = guest_owed_.find(obj);
        if (it == guest_owed_.end()) return 0;
        const long owed = it->second;
        guest_owed_.erase(it);
        return owed;
    };
    // Entry by entry, each taken out of the table under the lock and released
    // outside it -- a release can be an object's last, and its dealloc reaches
    // back into this bridge -- and never by moving the table out first.
    //
    // A dealloc is not one object's business. An array the table held lets go
    // of what it holds, and some of that is in the table too; that object's
    // reaper then finds its entry and clears it, which is the only thing that
    // stops this loop from releasing it again. Taking the whole table out
    // before the loop took that away from it.
    size_t released = 0, gone = 0, short_counted = 0, cf_gone = 0;
    // See the loop below for both. Two seconds for a stop, and for a later
    // turn what it was given: the same clock, started that much nearer its end.
    const CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime began = started - (2.0 - (later ? later->budget : give_back_budget_));
    bool out_of_time = false;
    std::map<std::string, size_t> survivors;  // under IOS32_HANDLEWATCH
    size_t coders_kept = 0;
    size_t contexts_kept = 0, managed_kept = 0;
    size_t views_kept = 0;
    size_t controllers_kept = 0;
    size_t windows_kept = 0;
    size_t keyboard_kept = 0;
    size_t collections_kept = 0;
    // The counts a later turn goes on from, and hands to the next.
    size_t* const tallied[12] = {&released,     &gone,          &short_counted,
                                 &cf_gone,      &coders_kept,   &contexts_kept,
                                 &managed_kept, &views_kept,    &controllers_kept,
                                 &windows_kept, &keyboard_kept, &collections_kept};
    if (later) {
        for (size_t k = 0; k < 12; ++k) *tallied[k] = later->tally[k];
        survivors.swap(later->survivors);
    }
    // A framework collection's members, read with CF's getters, which take
    // pointers out without messaging or retaining them. Used twice: by
    // giveBack, to keep a collection that holds something no longer an
    // object, and by the ranking below.
    static Class array_class = objc_getClass("NSArray");
    static Class dictionary_class = objc_getClass("NSDictionary");
    static Class set_class = objc_getClass("NSSet");
    auto membersOf = [&](void* obj, const void* cls, auto&& visit) {
        std::vector<const void*> them;
        if (classDescendsFrom(cls, array_class)) {
            const CFIndex n = CFArrayGetCount((CFArrayRef)obj);
            if (n <= 0 || n > 100000) return;
            them.resize(static_cast<size_t>(n));
            CFArrayGetValues((CFArrayRef)obj, CFRangeMake(0, n), them.data());
        } else if (classDescendsFrom(cls, dictionary_class)) {
            const CFIndex n = CFDictionaryGetCount((CFDictionaryRef)obj);
            if (n <= 0 || n > 100000) return;
            them.resize(2 * static_cast<size_t>(n));
            CFDictionaryGetKeysAndValues((CFDictionaryRef)obj, them.data(),
                                         them.data() + n);
        } else if (classDescendsFrom(cls, set_class)) {
            const CFIndex n = CFSetGetCount((CFSetRef)obj);
            if (n <= 0 || n > 100000) return;
            them.resize(static_cast<size_t>(n));
            CFSetGetValues((CFSetRef)obj, them.data());
        }
        for (const void* m : them) visit(m);
    };
    // Nor a key-value proxy: -mutableArrayValueForKey: and its kin answer an
    // NSKeyValueSlowMutableArray whose every count is a question put to its
    // owner, and at the end the owner's answer may be gone. A navigation
    // controller that has let go of its viewControllers makes the count raise
    // "value for key viewControllers ... is nil" out of the stop.
    auto isCollection = [&](const void* cls) {
        return cls && !isSynthesisedClass(cls) &&
               strncmp(class_getName((Class)cls), "NSKeyValue", 10) != 0 &&
               (classDescendsFrom(cls, array_class) ||
                classDescendsFrom(cls, dictionary_class) ||
                classDescendsFrom(cls, set_class));
    };
    // Whether a framework collection holds, itself or in a collection it
    // holds, something that is not an object any more. Asked the careful way
    // -- isNativeObject reads a first word and sends nothing -- and two
    // levels down at most, which is as far as a dealloc's releases go before
    // they reach an object of the guest's that has its own -dealloc to say
    // what it holds.
    std::function<bool(const void*, int)> collectionHoldsTheDead =
        [&](const void* obj, int depth) -> bool {
        const void* cls = nativeClassOf(obj);
        if (!isCollection(cls)) return false;
        bool dead = false;
        @try {
            membersOf(const_cast<void*>(obj), cls, [&](const void* m) {
                if (dead || !m || m == obj) return;
                if (!isNativeObject(m) || cfHeaderIsGone(m)) {
                    dead = true;
                    return;
                }
                if (depth < 2 && collectionHoldsTheDead(m, depth + 1)) dead = true;
            });
        } @catch (NSException*) {
        }
        return dead;
    };
    auto giveBack = [&](void* obj, long table, size_t index) {
        // Checked the careful way first, for anything a reaper did not see go:
        // a freed object's first word is malloc's free-list link, not a class.
        if (!isNativeObject(obj)) {
            ++gone;
            return;
        }
        // And for a bridged object, the CF header too: a dead one's isa
        // survives the free, and its count cannot even be asked for. See
        // cfHeaderIsGone.
        if (cfHeaderIsGone(obj)) {
            ++gone;
            ++cf_gone;
            return;
        }
        noteLetGo(obj);
        // Except an archiver or unarchiver, which is kept. A coder holds every
        // object it was given until it goes, and one lives this long only
        // because a guest -encodeWithCoder: was handed it and the table took a
        // reference -- on a phone it goes with the call that made it. By the
        // end of the session what it holds can include a guest instance that
        // died while it was still being held, whose block has since been
        // handed out again: the coder releases it at the session's end, the
        // block by then can hold something that is not an object, and the
        // launcher goes with it. Which release took the coder's reference is
        // not known; what is known is that the coder's release is the first to
        // be hurt by it. Kept, it is one archiver and what it encoded, per
        // session.
        static Class coder_class = objc_getClass("NSCoder");
        if (classDescendsFrom(nativeClassOf(obj), coder_class)) {
            owedFor(obj);
            ++coders_kept;
            return;
        }
        // And a managed object context, for the same reason again. Its last
        // release disposes of every object registered with it, reading each
        // one's object ID, and some of those are the guest's own instances:
        // let go at the session's end, -[NSManagedObjectContext _dispose:]
        // faults in _PFfastOidRetain on Core Data's own queue and takes the
        // launcher with it. Kept, it is one context and its objects, per
        // session.
        static Class context_class = objc_getClass("NSManagedObjectContext");
        if (context_class && classDescendsFrom(nativeClassOf(obj), context_class)) {
            owedFor(obj);
            ++contexts_kept;
            return;
        }
        // And the objects in it, which the context does not hold. A managed
        // object's last release does not free it: Core Data queues it on its
        // context, and the context forgets it later, in a block on its own
        // queue, reading its object ID on the way. Released here, that block
        // ran after the stop and raised from -[_PFManagedObjectReferenceQueue
        // _processReferenceQueue:] -- inserting a nil into an array -- and
        // Core Data's performBlock: rethrew it into the run loop, which ended
        // the launcher. Kept with the context they belong to.
        static Class managed_class = objc_getClass("NSManagedObject");
        if (managed_class && classDescendsFrom(nativeClassOf(obj), managed_class)) {
            owedFor(obj);
            ++managed_kept;
            return;
        }
        // And a framework collection holding something that is no longer an
        // object, a level or two down. Its last release releases every
        // member, and libobjc reads a dead one's first word as a class. A
        // guest of this era can free an instance by hand, or release one an
        // array still names; the block is handed out again and its first word
        // is the next tenant's. The stop then goes through -[__NSArrayM
        // dealloc] into objc_release on it and takes the launcher with it. On a
        // phone the array lived until the process did. Kept, it is that
        // collection and what it holds, per session.
        if (collectionHoldsTheDead(obj, 0)) {
            owedFor(obj);
            if (++collections_kept <= 4)
                NSLog(@"ios32: kept a %s %p that holds something no longer an object",
                      object_getClassName((id)obj), obj);
            return;
        }
        // And a framework controller whose view is still in a window. A view
        // keeps only an unretained pointer to its controller, so once the
        // session's handles let the controller go, the view in the window
        // points at freed memory: a UINavigationController went that way, and
        // the launcher's alert, presented next, walked to it from the window
        // for its appearance and died in objc_retain. Kept for the session, as
        // the window it is in is.
#if TARGET_OS_IPHONE
        {
            static Class const vc_class = objc_getClass("UIViewController");
            static IMP const loaded =
                class_getMethodImplementation(vc_class, @selector(viewIfLoaded));
            static IMP const window_of =
                class_getMethodImplementation(objc_getClass("UIView"), @selector(window));
            if (classDescendsFrom(nativeClassOf(obj), vc_class) && !ownsInstance(obj)) {
                bool shown = false;
                @try {
                    id v = ((id (*)(id, SEL))loaded)((id)obj, @selector(viewIfLoaded));
                    shown = v && ((id (*)(id, SEL))window_of)(v, @selector(window));
                } @catch (...) {
                }
                if (shown) {
                    owedFor(obj);
                    ++controllers_kept;
                    return;
                }
            }
        }
#endif
        // And a window, whatever is in it. By now it is hidden and off the
        // scene, but UIKit and the launcher's own closures still hold it for
        // a while -- an after-commit transition block, a deferred placement --
        // and the last of those to let go runs -[UIWindow dealloc], which
        // releases what its ivars still name. A window can go that way a few
        // seconds into the next session, its dealloc releasing an object of the
        // session before that is no longer an object, or from a transition
        // context's block released after the stop. The handle table's
        // references and the guest's are kept instead: one emptied window per
        // session, which nothing will ever show again.
#if TARGET_OS_IPHONE
        {
            static Class const window_class = objc_getClass("UIWindow");
            if (classDescendsFrom(nativeClassOf(obj), window_class)) {
                owedFor(obj);
                ++windows_kept;
                return;
            }
        }
        // And the keyboard's own objects, which are the process's and never
        // the session's: there is one keyboard, it outlives every app that
        // types into it, and parts of it point at each other without a
        // reference. Once a guest's text fields have been typed into, the table
        // can come to hold a _UIKeyboardStateManager UIKit itself has stopped
        // holding -- count 2, both the table's -- while the keyboard still
        // names it. Given back, it goes: its -dealloc faults in a dictionary of
        // AutoFill's, or the next commit's -[UIApplication
        // _immediatelyUpdateSerializableKeyCommands] walks the responder chain
        // into it and asks the freed object for its -inputDelegateManager.
        // Kept, it is a few keyboard objects per session that typed.
        if (isKeyboardMachinery(nativeClassOf(obj))) {
            owedFor(obj);
            ++keyboard_kept;
            return;
        }
#endif
        // And a view with a dead object somewhere in its tree, for the same
        // reason: its last release is the subviews' -dealloc, and theirs read
        // what they hold. One stop went from -[UIView dealloc] through the
        // destructor's release of a subview into _IsKindOfUIView on a pointer
        // that was no object any more -- after the guest's own views holding
        // dead subview caches had been left alone just above, see
        // detachGuestViewForTeardown. Kept, it is that tree, per session.
        static Class view_class = objc_getClass("UIView");
        if (classDescendsFrom(nativeClassOf(obj), view_class) &&
            viewTreeHasDeadStorage((id)obj, 0)) {
            owedFor(obj);
            // A web view kept this way is still a page WebKit draws: its
            // content process goes on sending layer tree commits, and each
            // one lays the kept tree out again. One took the launcher down five
            // seconds after the stop, in -[WKWebView
            // _updateScrollGeometryWithContentOffset:contentSize:] reading a
            // frame through the dead object. Closed the way its own -dealloc
            // would close it, so the page stops and nothing more arrives. The
            // tree itself is still kept.
            //
            // -_close is not in the SDK, and nothing that is stops the
            // commits. Counted on Mac Catalyst's WebKit, out of a window, for
            // a page that animates (about one commit a second there): after
            // -stopLoading, or with the view hidden, they went on as before;
            // with the delegates taken off, -stopLoading, the media paused and
            // an empty page loaded, two more came -- the empty page's own --
            // and then none; after -_close, none. Two more commits are two
            // more layouts of the kept tree, and a call that took the view out
            // of the tree would be a message into what is kept because it is
            // not safe to touch.
            static Class const web_view = objc_getClass("WKWebView");
            static SEL const close = sel_registerName("_close");
            if (web_view && classDescendsFrom(nativeClassOf(obj), web_view) &&
                class_respondsToSelector(web_view, close)) {
                @try {
                    ((void (*)(id, SEL))objc_msgSend)((id)obj, close);
                    NSLog(@"ios32: closed the page of a kept WKWebView %p", obj);
                } @catch (...) {
                }
            }
            // Where it hangs, read without a message to anything that may be
            // dead: a kept tree still in a window is one UIKit and SwiftUI go
            // on laying out and rendering, which is the half of the stop a
            // crash after it is usually about.
#if TARGET_OS_IPHONE
            if (++views_kept <= 6) {
                UIView* v = (UIView*)obj;
                NSLog(@"ios32: kept %s %p, in window %p, its superview a %s",
                      object_getClassName(v), (void*)v, (void*)v.window,
                      v.superview ? object_getClassName(v.superview) : "none");
            }
#else
            ++views_kept;
#endif
            return;
        }
        const long owed = owedFor(obj);
        bool came_up_short = false;
        const long give = referencesToGiveBack((id)obj, table, owed, &came_up_short);
        if (came_up_short) ++short_counted;
        if (watching) {
            const long before = (long)CFGetRetainCount((CFTypeRef)obj);
            NSLog(@"ios32: handlewatch %zu %p %s count %ld, giving back %ld of "
                  @"%ld + %ld",
                  index, obj, object_getClassName((id)obj), before, give, table, owed);
            if (before > give && !object_isClass((id)obj)) ++survivors[object_getClassName((id)obj)];
        }
        // Bounded, and said when the bound is reached: a ledger that says the
        // guest owes a hundred thousand references to one object is a ledger
        // that heard retains it never heard released, and paying all of them
        // back one message at a time is how a stop sits in this loop until the
        // crawl gives up on it.
        constexpr long kMostGivenBack = 100000;
        if (give > kMostGivenBack) {
            static int said = 0;
            if (said++ < 8) {
                NSLog(@"ios32: %s %p is owed %ld references at the session's end "
                      @"(%ld the table's, %ld the guest's); giving back %ld",
                      object_getClassName((id)obj), obj, give, table, owed,
                      kMostGivenBack);
            }
        }
        const long paid = std::min(give, kMostGivenBack);
        for (long n = 0; n < paid; ++n) {
            [(id)obj release];
            // A class's own -release can be slow enough that even the bound
            // is minutes; the clock below ends the give-back as a whole.
            if ((n & 63) == 63 && CFAbsoluteTimeGetCurrent() - began > 2.0) {
                out_of_time = true;
                break;
            }
        }
        ++released;
    };
    // What was kept and what was found gone, said once: by the stop of its
    // own part, and by the last of the later turns of theirs.
    auto sayWhatWasKept = [&] {
        if (coders_kept) {
            NSLog(@"ios32: kept %zu coder(s) the session's handles held, with what "
                  @"they encoded", coders_kept);
        }
        if (contexts_kept) {
            NSLog(@"ios32: kept %zu managed object context(s) the session's handles "
                  @"held, with their objects", contexts_kept);
        }
        if (managed_kept) {
            NSLog(@"ios32: kept %zu managed object(s) the session's handles held",
                  managed_kept);
        }
        if (views_kept) {
            NSLog(@"ios32: kept %zu view(s) the session's handles held, each with a "
                  @"dead object in its tree", views_kept);
        }
        if (collections_kept) {
            NSLog(@"ios32: kept %zu collection(s) the session's handles held, each "
                  @"holding something no longer an object", collections_kept);
        }
        if (controllers_kept) {
            NSLog(@"ios32: kept %zu framework controller(s) the session's handles "
                  @"held, each with its view in a window", controllers_kept);
        }
        if (windows_kept) {
            NSLog(@"ios32: kept %zu window(s) the session's handles held, emptied and "
                  @"off the scene", windows_kept);
        }
        if (keyboard_kept) {
            NSLog(@"ios32: kept %zu of the keyboard's own object(s) the session's "
                  @"handles held", keyboard_kept);
        }
    };
    auto sayWhatWasGone = [&] {
        if (gone || short_counted) {
            NSLog(@"ios32: of the session's handles, %zu named objects already gone "
                  @"(%zu of them bridged objects whose CF header was), "
                  @"and %zu had fewer references than the session held -- each of "
                  @"those keeps one",
                  gone, cf_gone, short_counted);
        }
    };
    // A later turn. What the stop left, in the stop's order, each given back
    // as the stop gives one back -- the same giveBack, so what the stop would
    // have kept is kept -- until the turn's time is up. An entry whose object
    // has died since is passed over: its reaper said so.
    if (later) {
        std::vector<HandlesLeft::Entry>& entries = later->entries;
        size_t taken = 0;
        while (!later->let_go && !out_of_time && later->next < entries.size()) {
            const HandlesLeft::Entry e = entries[later->next++];
            bool died = false;
            {
                std::lock_guard<std::mutex> held(guest_owed_mutex_);
                died = later->died.count(e.obj) != 0;
            }
            if (died) {
                ++gone;
                continue;
            }
            later_owed = e.owed;
            giveBack(e.obj, e.table, e.index);
            later_owed = 0;
            if ((++taken & 15) == 0 && CFAbsoluteTimeGetCurrent() - began > 2.0)
                out_of_time = true;
        }
        ++later->turns;
        later->worked += CFAbsoluteTimeGetCurrent() - started;
        for (size_t k = 0; k < 12; ++k) later->tally[k] = *tallied[k];
        survivors.swap(later->survivors);
        if (later->let_go || later->next >= entries.size()) {
            const size_t unreturned = entries.size() - later->next;
            malloc_statistics_t heap = {};
            malloc_zone_statistics(nullptr, &heap);
            NSLog(@"ios32: of the %zu handles a stop left for later turns, %zu objects were "
                  @"let go of over %zu turns and %.2f s of them, %.1f s after the stop%s; "
                  @"the host heap has %zu MB in use",
                  entries.size(), released, later->turns, later->worked,
                  CFAbsoluteTimeGetCurrent() - later->stopped,
                  unreturned ? [[NSString stringWithFormat:
                                    @", and %zu references let go of unreturned for %s",
                                    unreturned, later->why_let_go] UTF8String]
                             : "",
                  heap.size_in_use >> 20);
            sayWhatWasKept();
            sayWhatWasGone();
            publishLetGo(true);
            later->done = true;
        }
        return released;
    }
    // Watched, and bounded in time. A stop can sit in this loop for longer than
    // the crawl will wait with no single object owed enough to explain it -- so
    // the table's own shape is said when it is unusual: how many slots it had
    // for how many objects, and which objects filled the most of them. Past two
    // seconds the rest are let go of without being given back, which is a leak
    // of what is left and a stop that finishes.
    size_t slots = 0;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        slots = objects_.size();
    }
    // In an order, not just as the table happens to hold them: what holds
    // things first, what is only held last.
    //
    // Every object here was retained twice by the table, the second to absorb
    // a release somewhere that was not owed -- and at the end that second one
    // is given back as though it were still there. When it was not, the object
    // reaches zero while something else still holds it, and that something's
    // own last release then lands on a corpse: a member still in an array that
    // goes later, and "message sent to deallocated instance" under -[__NSArrayM
    // dealloc]. Taken in this order, the array's dealloc lets go of its member
    // first, and the member, now shorter than what is owed on it, is found to
    // have come up short and is left with one reference -- see
    // referencesToGiveBack. A leaked member instead of a dead launcher; the
    // release that was never owed is still somewhere to be found.
    //
    // Four ranks: collections no other one here contains, then collections
    // that are contained, then everything else, then values, which hold
    // nothing. A collection's members are read with CF's getters, which take
    // pointers out without messaging or retaining them, and only for the
    // framework's own collections -- a guest subclass would answer in guest
    // code, which is refused now.
    auto isValue = [&](const void* cls) {
        static Class kinds[] = {objc_getClass("NSString"), objc_getClass("NSValue"),
                                objc_getClass("NSDate"), objc_getClass("NSURL"),
                                objc_getClass("NSData"), objc_getClass("NSNull")};
        if (!cls) return false;
        for (Class k : kinds) {
            if (k && classDescendsFrom(cls, k)) return true;
        }
        return false;
    };
    // Which of `those` one of the others holds. Asked once, before anything
    // is given back, while every one of them is still certainly alive.
    auto containedAmong = [&](const std::vector<void*>& those) {
        std::unordered_set<const void*> all(those.begin(), those.end()), inside;
        for (void* o : those) {
            if (!isNativeObject(o) || cfHeaderIsGone(o)) continue;
            const void* cls = nativeClassOf(o);
            if (!isCollection(cls)) continue;
            // And whatever else a framework's collection does to answer, which
            // is only an order here: one that raises is ranked as if empty.
            @try {
                membersOf(o, cls, [&](const void* m) {
                    if (m != o && all.count(m)) inside.insert(m);
                });
            } @catch (NSException*) {
            }
        }
        return inside;
    };
    // Each object's rank is asked once for a set and remembered: the passes
    // below ask it of every entry still in the table, four times over, and
    // the class behind it is read through the kernel. With four hundred
    // thousand entries that was two seconds of a stop already out of time.
    std::unordered_map<const void*, int> rank_known;
    const std::unordered_set<const void*>* ranked_inside = nullptr;
    auto rankOf = [&](void* obj, const std::unordered_set<const void*>& inside) {
        if (ranked_inside != &inside) {
            rank_known.clear();
            ranked_inside = &inside;
        }
        auto known = rank_known.find(obj);
        if (known != rank_known.end()) return known->second;
        const void* cls = nativeClassOf(obj);
        const int rank = isCollection(cls) ? (inside.count(obj) ? 1 : 0) : isValue(cls) ? 3 : 2;
        rank_known.emplace(obj, rank);
        return rank;
    };
    std::unordered_set<const void*> table_inside;
    // What the table holds nothing of and the guest does, by the ledger: an
    // object first handed over off the main thread, which the table only names
    // (see heldForATurn). Those references are the stop's to give back too.
    std::unordered_set<uint32_t> the_guests_alone;
    {
        std::vector<std::pair<uint32_t, const void*>> named;
        {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            for (uint32_t i : transient_dropped_) {
                if (i < objects_.size() && objects_[i] && !objects_retained_[i])
                    named.emplace_back(i, objects_[i]);
            }
        }
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        for (const auto& [i, obj] : named) {
            if (guest_owed_.count(obj)) the_guests_alone.insert(i);
        }
    }
    {
        std::vector<void*> held;
        {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            held.reserve(objects_.size());
            for (size_t i = 1; i < objects_.size(); ++i) {
                if (objects_[i] && ((i < objects_retained_.size() && objects_retained_[i]) ||
                                    the_guests_alone.count(static_cast<uint32_t>(i))))
                    held.push_back(objects_[i]);
            }
        }
        table_inside = containedAmong(held);
        // And each one's rank, asked here where the count is off the clock:
        // the first pass below asks it of every entry before it gives one
        // back, which is the same reading of the table over again.
        if (leaving) {
            for (void* o : held) rankOf(o, table_inside);
        }
    }
    // The count is off the clock where what the clock runs out on is kept for
    // later: it reads every entry once and releases nothing, so it is as long
    // as the table and no longer, and two seconds that went on it were two
    // seconds in which nothing was given back.
    const double counting = CFAbsoluteTimeGetCurrent() - started;
    if (leaving) began += counting;
    std::unordered_map<void*, std::pair<uint32_t, const char*>> seen;
    size_t repeated = 0, left_held = 0;
    for (int rank = 0; rank < 4; ++rank)
    for (size_t i = 1;; ++i) {
        void* obj = nullptr;
        bool took = false, the_guests = false;
        // What the table holds of it: its two, and the one kept of an object
        // held to the last where the end of a turn gave the others back (see
        // sweepLastHeld) -- which is all of them for an entry not taken again
        // since, and that one goes in the last pass with what holds nothing.
        long table = 0;
        {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            if (i >= objects_.size()) break;
            obj = objects_[i];
            took = i < objects_retained_.size() && objects_retained_[i];
            // An entry of another rank waits for its pass, and an entry the
            // table never took a reference for goes in the last one.
            if (!obj) continue;
            the_guests = !took && the_guests_alone.count(static_cast<uint32_t>(i));
            const int its = took || the_guests ? rankOf(obj, table_inside) : 3;
            if (its != rank) continue;
            table = (took ? 2 : 0) + (last_held_.erase(static_cast<uint32_t>(i)) ? 1 : 0);
            objects_[i] = nullptr;
            handles_.erase(obj);
        }
        if (obj && (table || the_guests)) {
            auto& seen_here = seen[obj];
            if (seen_here.first++ == 0) {
                const void* cls = nativeClassOf(obj);
                seen_here.second = cls ? class_getName((Class)cls) : "?";
            } else {
                ++repeated;
            }
            if (out_of_time) {
                ++left_held;
                if (leaving) left_for_later.push_back({obj, table, owedFor(obj), i});
                continue;
            }
            giveBack(obj, table, i);
            if ((i & 255) == 0 && CFAbsoluteTimeGetCurrent() - began > 2.0) out_of_time = true;
        } else if (obj && isNativeObject(obj) &&
                   classDescendsFrom(nativeClassOf(obj), objc_getClass("NSAutoreleasePool"))) {
            // A pool the guest never sent -release, which the table never
            // held; see disposeOfGuestPool.
            disposeOfGuestPool(obj);
        }
    }
    if (repeated || out_of_time || slots > 200000) {
        std::vector<std::pair<uint32_t, const char*>> most;
        for (const auto& [o, entry] : seen) {
            if (entry.first > 1) most.push_back(entry);
        }
        std::sort(most.begin(), most.end(),
                  [](const auto& x, const auto& y) { return x.first > y.first; });
        std::string top;
        for (size_t k = 0; k < most.size() && k < 4; ++k) {
            char one[160];
            snprintf(one, sizeof one, "%s%s x%u", k ? ", " : "", most[k].second, most[k].first);
            top += one;
        }
        NSLog(@"ios32: the handle table had %zu slots for %zu objects (%zu repeats%s%s); "
              @"%.2f s, %.2f of it counting what holds what%s",
              slots, seen.size(), repeated, top.empty() ? "" : ": ", top.c_str(),
              CFAbsoluteTimeGetCurrent() - started, counting,
              out_of_time ? [[NSString stringWithFormat:
                                @", out of time with %zu references %s",
                                left_held,
                                leaving ? "left for later turns"
                                        : "let go of unreturned"] UTF8String]
                          : "");
    }
    {
        // Swapped with empty ones rather than cleared, which would keep every
        // bucket the session ever needed.
        std::lock_guard<std::mutex> lock(handles_mutex_);
        std::vector<void*>(1, nullptr).swap(objects_);  // index 0 stays reserved
        std::vector<uint8_t>(1, 0).swap(objects_retained_);
        std::vector<uint8_t>(1, 0).swap(objects_shown_);
        std::unordered_map<void*, uint32_t>().swap(handles_);
        std::unordered_set<uint32_t>().swap(last_held_);
        std::deque<uint32_t>().swap(last_held_queue_);
        decltype(transient_handles_)().swap(transient_handles_);
        decltype(transient_dropped_)().swap(transient_dropped_);
    }
    // The shells hold two each, for the same reason and on the same terms;
    // see guestShellFor. A shell's object has no reaper of its own, so the
    // careful check is all there is.
    std::vector<void*> shelled;
    shelled.reserve(object_shells_.size());
    for (const auto& [obj, shell] : object_shells_) shelled.push_back(const_cast<void*>(obj));
    // In the table's order of ranks, and more needed here than there: the map
    // has no order at all, and nothing reaps a shell's object.
    {
        const auto inside = containedAmong(shelled);
        std::vector<std::pair<int, void*>> ranked;
        ranked.reserve(shelled.size());
        for (void* o : shelled) {
            const bool alive = isNativeObject(o) && !cfHeaderIsGone(o);
            ranked.emplace_back(alive ? rankOf(o, inside) : 3, o);
        }
        std::stable_sort(ranked.begin(), ranked.end(),
                         [](const auto& x, const auto& y) { return x.first < y.first; });
        for (size_t k = 0; k < ranked.size(); ++k) shelled[k] = ranked[k].second;
    }
    object_shells_.clear();
    shell_objects_.clear();
    shell_names_.clear();
    shell_isa_.clear();
    // The rest of the give-back is on the same clock as the table's, and says
    // how much it was asked to do when that is a lot: a stop that is through
    // with the table can sit in this one.
    auto boundedGiveBack = [&](const std::vector<void*>& those, long table, const char* what) {
        size_t skipped = 0;
        for (void* obj : those) {
            if (out_of_time || CFAbsoluteTimeGetCurrent() - began > 2.0) {
                out_of_time = true;
                ++skipped;
                if (leaving) left_for_later.push_back({obj, table, owedFor(obj), 0});
                continue;
            }
            giveBack(obj, table, 0);
        }
        if (skipped || those.size() > 100000) {
            NSLog(@"ios32: %zu %s to give back at the session's end; %zu %s when the "
                  @"time ran out (%.2f s in)",
                  those.size(), what, skipped,
                  leaving ? "left for later turns" : "let go of unreturned",
                  CFAbsoluteTimeGetCurrent() - started);
        }
    };
    boundedGiveBack(shelled, 2, "shelled objects");
    // And the stand-ins, of which the map holds one reference each; see
    // swiftProxyFor. Out of the map first, so that the last release of one is
    // a dealloc that finishes -- see -[Ios32OpaqueSwiftObject dealloc] -- and
    // only the opaque kind: a stand-in of a synthesised Swift class ends in the
    // guest's own dealloc chain, which is refused now and is guestDealloc's
    // business, so those stay as they always have. A counted one -- an
    // instance laid out the guest's way, whose stand-in is in the window --
    // was taken apart with the guest's other instances
    // (tearDownGuestInstances), and the map holds no reference of it.
    std::vector<void*> stood_in;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        static Class opaque = objc_getClass("Ios32OpaqueSwiftObject");
        for (const auto& [word, proxy] : swift_proxies_) {
            if (object_getClass((id)proxy) == opaque) stood_in.push_back(proxy);
        }
        decltype(swift_proxies_)().swap(swift_proxies_);
        decltype(swift_proxy_of_)().swap(swift_proxy_of_);
        decltype(swift_proxy_isa_)().swap(swift_proxy_isa_);
        decltype(earlier_swift_proxies_)().swap(earlier_swift_proxies_);
        decltype(counted_stand_ins_)().swap(counted_stand_ins_);
        any_counted_stand_in_.store(false, std::memory_order_release);
    }
    boundedGiveBack(stood_in, 1, "Swift stand-ins");
    // And the guest's constant strings, one NSString for every @"..." in its
    // image, made by bindConstantStrings as the session booted and held by
    // nothing but this map: 9,708 of them in one measured session, and every
    // one still alive in the process five launches later. The map's one
    // reference and whatever the guest still held, the careful way the handles
    // go back: a literal the session freed regardless is not released twice,
    // and one a framework kept is kept. Before the ledger goes, so that what
    // the guest held can be read off it.
    //
    // That is of the strings IOS32_LITERAL_RECORDS=0 makes. A record is the
    // process's and is not given back -- see hostConstantString: a release of
    // one is nothing, a framework may hold it for good, and the next launch
    // of the same app finds the same records -- so only the map goes.
    std::vector<void*> literals;
    {
        std::lock_guard<std::mutex> lock(handles_mutex_);
        if (!literalRecordsWanted()) {
            literals.reserve(image_objects_.size());
            for (const auto& [addr, str] : image_objects_) literals.push_back(str);
        }
        std::unordered_map<uint32_t, void*>().swap(image_objects_);
    }
    boundedGiveBack(literals, 1, "constant strings");
    sayWhatWasKept();
    if (owed_when_gone_) {
        NSLog(@"ios32: %llu object(s) died with references the guest was "
              @"counted as holding; their counts went with them",
              (unsigned long long)owed_when_gone_);
    }
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        std::unordered_map<const void*, uint32_t>().swap(guest_owed_);
        std::vector<const void*>().swap(gone_);
        std::unordered_map<const void*, uint32_t>().swap(guest_declined_);
        std::unordered_set<const void*>().swap(watched_for_last_);
        for (WatchedInstance& w : watched_instances_) w.obj.store(nullptr);
        any_watched_instances_.store(false);
    }
    // What the heartbeat says of a guest that is stuck, said once of one that
    // was not: the declined releases past each class's first lines.
    reportDeclinedReleases();
    {
        std::lock_guard<std::mutex> held(guest_owed_mutex_);
        decltype(declined_by_class_)().swap(declined_by_class_);
    }
    if (watching && !survivors.empty()) {
        std::vector<std::pair<size_t, std::string>> most;
        for (const auto& [name, n] : survivors) most.emplace_back(n, name);
        std::sort(most.rbegin(), most.rend());
        std::string line;
        for (size_t i = 0; i < most.size() && i < 20; ++i)
            line += " " + most[i].second + " " + std::to_string(most[i].first);
        NSLog(@"ios32: handlewatch: still held by something else after this:%s",
              line.c_str());
    }
    // And the books only guest code reads -- which method of the guest's a
    // send lands on, what each selector it named resolved to, which class owns
    // a method it asked for: a node per method, 6,656 of them in one measured
    // session, and the bridge that holds them is kept for the life of the
    // process. Read by dispatch and msgSend and nothing a framework's callback
    // reaches, so nothing can be reading them now.
    decltype(guest_imps_)().swap(guest_imps_);
    decltype(guest_imp_blocks_)().swap(guest_imp_blocks_);
    decltype(sel_cache_)().swap(sel_cache_);
    decltype(method_owner_)().swap(method_owner_);
    decltype(methods_given_)().swap(methods_given_);
    decltype(body_before_)().swap(body_before_);
    // And the rest of what the session wrote down about the guest's image, on
    // the same terms: the address each selector name and C string was
    // interned at, the class each guest class_t became and the guest class
    // each host one stands for, which ivars hold objects, the buffers the
    // guest was lent copies of data in, the tokens its opaque pointers were
    // given, and the census of what it sent. A guest's selectors alone were a
    // third of a megabyte in one measured session, and more for an app with
    // more of them. The classes stay registered; that is the runtime's to keep,
    // and a second launch of the same app finds them by name.
    //
    // Read on the guest's behalf and by nothing else -- a framework's call
    // into a finished session is turned away before it translates anything;
    // see trampolineCall -- and the stall watch that reads the census was
    // joined at the stop.
    decltype(guest_selectors_)().swap(guest_selectors_);
    decltype(guest_cstrings_)().swap(guest_cstrings_);
    string_encodings_ = 0;
    decltype(method_descriptions_)().swap(method_descriptions_);
    decltype(guest_classes_)().swap(guest_classes_);
    decltype(classes_by_guest_name_)().swap(classes_by_guest_name_);
    decltype(synthesised_guest_)().swap(synthesised_guest_);
    decltype(object_ivars_)().swap(object_ivars_);
    decltype(guest_buffers_)().swap(guest_buffers_);
    decltype(cfdata_mirrors_)().swap(cfdata_mirrors_);
    decltype(opaques_)().swap(opaques_);
    decltype(opaque_tokens_)().swap(opaque_tokens_);
    {
        std::lock_guard<std::mutex> held(opaque_plain_mutex_);
        decltype(opaque_plain_)().swap(opaque_plain_);
        for (auto& word : opaque_plain_bits_) word.store(0, std::memory_order_relaxed);
    }
    decltype(selector_counts_)().swap(selector_counts_);
    sends_counted_since_ = 0.0;
    // And the ring the fault report reads, whose classes may be among those
    // just disposed of.
    for (SendKey& k : recent_sends_) k = SendKey{};
    if (unownedReleasesDeclined() || unownedTypedReleasesPassed()) {
        NSLog(@"ios32: the guest released %llu references it did not "
              @"hold, which were declined, and %llu of other kinds through a "
              @"type's own release, which went through",
              (unsigned long long)unownedReleasesDeclined(),
              (unsigned long long)unownedTypedReleasesPassed());
    }
    sayWhatWasGone();
    // And what the time ran out on, kept for later turns. The entries hold
    // what the ledger said of them; the ledger has gone, above.
    if (left && left->entries.empty()) {
        {
            std::lock_guard<std::mutex> held(guest_owed_mutex_);
            handles_left_ = nullptr;
        }
        delete left;
    } else if (left) {
        left->stopped = CFAbsoluteTimeGetCurrent();
        g_handles_left.push_back(this);
        scheduleLeftTurn();
    }
    return released;
}
