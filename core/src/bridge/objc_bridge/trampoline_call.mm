// Part of core/src/bridge/objc_bridge.mm: trampolineCall(): a native call into a guest method.
void trampolineCall(ffi_cif* cif, void* ret, void** avalues, Trampoline* t) {
    ObjCBridge* b = t->bridge;
    id self_obj = t->shape->args.empty() ? nil : *static_cast<id*>(avalues[0]);
    // A block that was wrapped to be held, called: nobody said what it takes,
    // so the guest's invoke gets the block and nothing after it. Said once a
    // block, because what its caller passed is lost here.
    if (t->unsigned_block && !t->unsigned_call_said.exchange(true)) {
        NSLog(@"ios32: %s has no signature and was wrapped to be held; it is called "
              @"with the block alone, whatever its caller passed",
              t->selector.c_str());
    }
#if TARGET_OS_IPHONE
    // Which view UIKit's current context is drawing, before the guest can
    // keep it. See CgBridge::noteDrawRect.
    //
    // And the other end of it, however this call is left: a view that has a
    // store of its own was given it as the current context, and it is taken
    // down and drawn into UIKit's while UIKit's is still there. After the
    // bytes below, which are drawn while the store is still current. See
    // CgBridge::keptContext.
    struct ViewDrawn {
        CgBridge* cg = nullptr;
        void* view = nullptr;
        void* ctx = nullptr;
        ~ViewDrawn() {
            if (cg) cg->endDrawRect(view, ctx);
        }
    } view_drawn;
    if (b && self_obj && t->selector == "drawRect:") {
        view_drawn.view = (__bridge void*)self_obj;
        view_drawn.ctx = (void*)UIGraphicsGetCurrentContext();
        b->cg().noteDrawRect((__bridge void*)self_obj, (void*)UIGraphicsGetCurrentContext());
        view_drawn.cg = &b->cg();
    }
#endif

    // A finished session's answers coming back into themselves.
    //
    // After the session no guest code runs, so a trampoline entered from inside
    // another one's answer can only have come round through an implementation
    // this side called on the guest's behalf -- a displaced framework method,
    // a framework class's answer to an introspection question -- that sent
    // the same kind of message on. Each of those paths stops itself where it
    // can see the loop; this is the bound for the one it cannot. A file
    // manager's stop ended the launcher on a stack of trampoline, ffi_call,
    // trampoline until the thread's stack ran out, with no refusal counted on
    // the way down.
    //
    // Thirty-two is far above any chain the frameworks make honestly -- a
    // refused callback answers without calling anything -- and far below what
    // a thread's stack holds. Past it the call is answered as a refusal, and
    // the first few say which messages made the loop.
    static thread_local int finished_depth = 0;
    static thread_local const char* finished_chain[8];
    struct FinishedDepth {
        bool on = false;
        ~FinishedDepth() {
            if (on) --finished_depth;
        }
    } finished_guard;
    const bool finished = b && (b->isShutDown() || b->isDead());
    if (finished) {
        constexpr int kFinishedDepth = 32;
        if (finished_depth >= kFinishedDepth) {
            static std::atomic<int> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 3) {
                std::string chain;
                for (int i = 0; i < 8; ++i) {
                    chain += i ? " > -" : "-";
                    chain += finished_chain[i] ? finished_chain[i] : "?";
                }
                NSLog(@"ios32: -%s after the session came back into itself %d deep "
                      @"(%s ...); answered as a refusal",
                      t->selector.c_str(), finished_depth, chain.c_str());
            }
            if (ret) {
                memset(ret, 0, t->shape->ret_fields.empty() ? sizeof(uint64_t)
                                                            : cif->rtype->size);
                if (t->shape->ret.is_object) {
                    id stand_in =
                        b->isDead() ? substituteAfterDeath(t->selector.c_str(), self_obj)
                                    : substituteForRefusedCallback(t->selector.c_str(), self_obj);
                    if (stand_in) *static_cast<id*>(ret) = stand_in;
                }
            }
            return;
        }
        if (finished_depth < 8) finished_chain[finished_depth] = t->selector.c_str();
        ++finished_depth;
        finished_guard.on = true;
    }

#if TARGET_OS_IPHONE
    // The delivery of a lifecycle notification the guest is not told now: a
    // resign that the system's own prompt made, a prompt the guest's iOS never
    // put up, and the active that ends it. One load while nothing may be held;
    // see system_prompts.mm. A block is handed the notification after itself,
    // a method after self and _cmd, and a method that takes nothing is matched
    // to what its object registered for.
    if (b && !finished && !t->function && g_app_event_watch.load(std::memory_order_relaxed)) {
        const size_t at = t->block ? 1 : 2, n = t->shape->args.size();
        bool withhold = false;
        if (n == at + 1 && t->shape->args[at].is_object && avalues[at]) {
            withhold = b->withholdAppEventCall(
                *static_cast<void**>(avalues[at]),
                t->block ? *static_cast<void**>(avalues[0]) : (void*)self_obj,
                t->block ? nullptr : t->selector.c_str(), true);
        } else if (n == 2 && !t->block && self_obj) {
            withhold = b->withholdAppEventCall(nullptr, (void*)self_obj, t->selector.c_str(), false);
        }
        if (withhold) {
            if (ret && cif->rtype != &ffi_type_void) memset(ret, 0, cif->rtype->size);
            return;
        }
    }
#endif

#if TARGET_OS_IPHONE
    // -setNeedsLayout from inside a label's setter, which the era's label never
    // sent. See GuestSetsALabel.
    if (b && self_obj && !finished && !t->block && !t->function && !t_labels_set.empty() &&
        cif->nargs == 2 && labelSetterSends(self_obj, *static_cast<SEL*>(avalues[1])))
        return;
#endif

    // A container getter's answer that is not the container's class is not
    // the frameworks' to have. Declared before the paths below, so that it
    // sees whatever they answered, and armed in place: it is this one's
    // destructor that reads the answer, when the call is left, and no other
    // guard's before then. Not armed for a send of the guest's own that came
    // the long way, nor under its -valueForKey:. See ContainerKindGuard.
    ContainerKindGuard container_kind;
    if (ret && self_obj && b && !t->block && !t->function && !t->imp_block) {
        uint8_t getter = t->container.load(std::memory_order_relaxed);
        if (getter == 0) {
            getter = 1;
            if (t->shape->args.size() == 2 && t->shape->ret.is_object &&
                !t->shape->ret.is_block && t->shape->ret_fields.empty() &&
                cif->rtype == &ffi_type_pointer) {
                if (const uint8_t which = containerGetterNamed(t->selector)) getter = which + 1;
            }
            t->container.store(getter, std::memory_order_relaxed);
        }
        if (getter > 1 && t_guest_asking_kvc == 0 && !object_isClass(self_obj) &&
            containerKindGuarded() && !guestAsksContainer(self_obj, getter - 1)) {
            container_kind.arm(b, ret, self_obj, static_cast<uint8_t>(getter - 1));
        }
    }

#if TARGET_OS_IPHONE
    // Declared first, so that it sees whatever the paths below answered.
    NilCellGuard nil_cell;
    if (ret && t->shape->ret.is_object && t->shape->args.size() >= 4 && !t->block &&
        !t->function && !t->imp_block) {
        if (t->selector == "collectionView:cellForItemAtIndexPath:") nil_cell.arm(ret, avalues, 2);
        else if (t->selector == "tableView:cellForRowAtIndexPath:") nil_cell.arm(ret, avalues, 1);
    }
    // And a height below zero, which today's UIKit raises for. See there.
    NegativeHeightGuard negative_height;
    if (ret && cif->rtype == &ffi_type_double && !t->block && !t->function && !t->imp_block) {
        if (t->selector == "tableView:heightForHeaderInSection:") negative_height.arm(ret, "header");
        else if (t->selector == "tableView:heightForFooterInSection:") negative_height.arm(ret, "footer");
        else if (t->selector == "tableView:heightForRowAtIndexPath:") negative_height.arm(ret, "row");
    }
    // A turn the controller hears of from the launcher. See isKeptFromAController.
    if (b && self_obj && !finished && !t->block && !t->function && !t->imp_block &&
        t->shape->args.size() >= 3 &&
        b->isKeptFromAController((const void*)self_obj, t->selector.c_str(), avalues + 2))
        return;
    // And the size a rotation callback writes into its controller's view,
    // which UIKit's turn wrote over. See there.
    ToldSizeGuard told_size;
    if (self_obj && !t->block && !t->function && !t->imp_block &&
        t->selector == "willRotateToInterfaceOrientation:duration:") {
        told_size.arm(self_obj);
    }
    // And the accelerometer's reading, turned half round for a guest that
    // draws for the one landscape while the device is held in the other: it
    // was told no turn between them, and steers by the device as held the way
    // it draws. Before the arguments are handed over, below. Said each time
    // it starts or stops. On the main thread, where UIKit delivers it and
    // where the scene may be asked. See accelerationIsTurnedHalfRound.
    ReleasedAfterTheCall turned_reading;
    if (self_obj && !t->block && !t->function && !t->imp_block &&
        t->shape->args.size() >= 4 && t->selector == "accelerometer:didAccelerate:" &&
        avalues[3] && *static_cast<id*>(avalues[3]) && [NSThread isMainThread]) {
        const int told = hostInterfaceOrientation(), scene = sceneInterfaceOrientation();
        const bool half = accelerationIsTurnedHalfRound(told, scene);
        static std::atomic<int> was{-1};
        if (was.exchange(half ? 1 : 0) != (half ? 1 : 0)) {
            NSLog(half ? @"ios32: the accelerometer the guest is handed is turned half round: it "
                         @"draws for orientation %d and the device is held in %d"
                       : @"ios32: the accelerometer the guest is handed is as the device reads it "
                         @"(it is told %d, the device is held in %d)",
                  told, scene);
        }
        if (half) {
            turned_reading.held = newTurnedAcceleration(*static_cast<id*>(avalues[3]));
            if (turned_reading.held) *static_cast<id*>(avalues[3]) = turned_reading.held;
        }
    }
#endif

#if TARGET_OS_IPHONE
    // A table's counts asked while the guest is still putting it into a view:
    // none yet, and the table loaded again on the next turn of the run loop.
    //
    // iOS 27's UITableView loads its data as it moves into a window, inside
    // the -addSubview: that moved it. The UIKit these apps were written for
    // did it at the table's first layout, after the code that added it had
    // returned -- and code of the era relied on that order without knowing it.
    // A controller that makes its list in its own -init and adds it to a view,
    // and whose row count asks a shared instance of itself that is set only
    // when -init returns, is asked inside -addSubview: before there is one: it
    // makes another, and that one's -init adds another list -- until every call
    // slice is taken. Answered here, the guest is asked the same question where
    // it used to be.
    if (t_guest_adding_views > 0 && b && !t->block && !t->function && !t->imp_block &&
        self_obj && (t->selector == "numberOfSectionsInTableView:" ||
                     t->selector == "tableView:numberOfRowsInSection:") &&
        t->shape->args.size() >= 3) {
        id table = *static_cast<id*>(avalues[2]);
        if (table && [table isKindOfClass:UITableView.class]) {
            if (cif->rtype->size <= sizeof(ffi_arg)) *static_cast<ffi_arg*>(ret) = 0;
            else memset(ret, 0, cif->rtype->size);
            static NSHashTable<UITableView*>* pending = [[NSHashTable weakObjectsHashTable] retain];
            // Held weakly: a table the guest let go of before the next turn
            // is not one to reload, and the table is what says it is still
            // there -- the address alone is not asked of anything. Asked and
            // named in a pool of its own, since a weak table reads back what
            // it finds as a retain and an autorelease and this is inside the
            // guest's -addSubview: (see g_ios32LiveWebViews); read again on a
            // turn of the main queue, in the run loop's pool.
            @autoreleasepool {
                if (![pending containsObject:table]) {
                    [pending addObject:table];
                    const void* later = (const void*)table;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        for (UITableView* now in pending.allObjects) {
                            if ((const void*)now != later) continue;
                            [pending removeObject:now];
                            [now reloadData];
                            break;
                        }
                    });
                }
            }
            return;
        }
    }
#endif

    // -release from the frameworks on a guest instance whose class overrides
    // it, and not the last one: answered by the native class's own, which is
    // the count going down and nothing else. iOS 27's UIKit retains and
    // releases a view all through layout, hit-testing and trait updates, where
    // the UIKit of 2010 hardly touched one once it was in its window -- and a
    // class of that era could put teardown in -release, expecting it to come
    // once. A view that clears its controller there is released hundreds of
    // times by UIKit after the controller is set, and the next button press
    // calls into a controller that is nil. The last release still goes to the
    // guest's, which is where its teardown was meant to run, and only where the
    // class keeps the native -retain: one that overrides that too -- a
    // singleton's no-op pair -- is left to answer for both.
    if (b && !t->block && !t->function && !t->imp_block && self_obj &&
        t->selector == "release" && !object_isClass(self_obj)) {
        Class cls = object_getClass(self_obj);
        Class native = cls;
        while (native && b->isSynthesisedClass((const void*)native))
            native = class_getSuperclass(native);
        const SEL retain_sel = @selector(retain), count_sel = @selector(retainCount);
        const SEL release_sel = @selector(release);
        if (native && native != cls &&
            class_getMethodImplementation(cls, retain_sel) ==
                class_getMethodImplementation(native, retain_sel)) {
            using CountFn = NSUInteger (*)(id, SEL);
            const NSUInteger count =
                ((CountFn)class_getMethodImplementation(native, count_sel))(self_obj, count_sel);
            if (count > 1 && count < (NSUInteger(1) << 30)) {
                ((void (*)(id, SEL))class_getMethodImplementation(native, release_sel))(
                    self_obj, release_sel);
                static std::atomic<bool> said{false};
                if (!said.exchange(true)) {
                    NSLog(@"ios32: -[%s release] from the frameworks counts down natively "
                          @"until the last one, which is the guest's",
                          class_getName(cls));
                }
                return;
            }
        }
    }

    // -navigationItem asked again from inside the guest's own, for the same
    // controller on the same thread: answered with the item UIKit holds, from
    // the native class's own -navigationItem. A controller of the era builds
    // its bar in an override that begins with [super navigationItem] and goes
    // on to set the buttons, and iOS 27's UIKit answers a
    // -setRightBarButtonItem: by asking the controller for its navigationItem
    // there and then -- the override again, which sets them again, level under
    // level, and the screen never comes up. The outermost call still builds the
    // bar; only the echo is answered here.
    struct NavItemGuard {
        std::vector<id>* inside = nullptr;
        ~NavItemGuard() { if (inside) inside->pop_back(); }
    } nav_item_guard;
    if (b && !t->block && !t->function && !t->imp_block && self_obj &&
        t->selector == "navigationItem" && !object_isClass(self_obj)) {
        static thread_local std::vector<id> inside;
        if (std::find(inside.begin(), inside.end(), self_obj) != inside.end()) {
            Class native = object_getClass(self_obj);
            while (native && b->isSynthesisedClass((const void*)native))
                native = class_getSuperclass(native);
            const SEL item_sel = @selector(navigationItem);
            // UIKit's own, and not whatever now answers on the native class:
            // a guest category can have taken that over too, and then the
            // native class's implementation is this trampoline. Asking it here
            // would send the echo back into the guard, which asks it again,
            // until the host stack runs out under -setRightBarButtonItem:.
            // And bounded, for a category that added the method where UIKit
            // had none to displace: an echo of an echo is answered with nil.
            static thread_local int echoing = 0;
            IMP item_imp = (IMP)b->displacedImplementation((const void*)self_obj, "navigationItem");
            if (!item_imp && native) item_imp = class_getMethodImplementation(native, item_sel);
            if (item_imp && ret && t->shape->ret.is_object) {
                if (echoing > 0) {
                    *static_cast<id*>(ret) = nil;
                    return;
                }
                ++echoing;
                *static_cast<id*>(ret) = ((id (*)(id, SEL))item_imp)(self_obj, item_sel);
                --echoing;
                static std::atomic<bool> said{false};
                if (!said.exchange(true)) {
                    NSLog(@"ios32: -[%s navigationItem] was asked again from inside "
                          @"itself; UIKit's item is the answer",
                          class_getName(object_getClass(self_obj)));
                }
                return;
            }
        }
        inside.push_back(self_obj);
        nav_item_guard.inside = &inside;
    }

    // An override of the guest's sent to the same object from inside its own
    // [super ...]: answered by the implementation that super send reached,
    // and not by the override again.
    //
    // A subclass of the era overrode a setter to call super and nothing else,
    // and the UIKit it called did not come back. iOS 27's does: a text field
    // subclass writes -setKeyboardType:, -setAutocorrectionType: and
    // -setAutocapitalizationType: as one line each, [super ...], and
    // -[UITextField setKeyboardType:] now sends -setKeyboardType: to the field
    // again -- the override, which sent super, which sent it again, until every
    // call slice was taken. The override's own work was done by the outer call;
    // the echo only wanted UIKit's. An echo of that echo is left alone, so a
    // framework that calls back once more cannot loop here either.
    //
    // An echo is a fresh send to the object, so it starts at the object's
    // class and finds the override first. A trampoline reached any other way
    // is the super chain going on up, and is no echo: AppleGuice puts its own
    // -init on NSObject, AFNetworking's -initWithRequest: sends [super init] to
    // -[NSOperation init], and that sends [super init] on to NSObject's -- the
    // guest's, the same object, the same selector. Taken for an echo it was
    // answered with -[NSOperation init] again, whose own [super init] then came
    // back nil, and the operation's lock was made at nil + 0x78.
    if (b && !t->block && !t->function && !t->imp_block && self_obj &&
        !t_super_sends.empty()) {
        static thread_local int answering = 0;
        for (auto it = t_super_sends.rbegin(); it != t_super_sends.rend(); ++it) {
            if (it->receiver != (void*)self_obj || t->selector != it->sel) continue;
            if (!sentAfresh(self_obj, t)) break;
            if (answering > 0) {
                if (ret && cif->rtype->size) {
                    if (cif->rtype->size <= sizeof(ffi_arg)) *static_cast<ffi_arg*>(ret) = 0;
                    else memset(ret, 0, cif->rtype->size);
                    // An initialiser answers the object it was given rather
                    // than nil, which would unmake the object in the outer one.
                    if (t->shape->ret.is_object && t->selector.compare(0, 4, "init") == 0)
                        *static_cast<id*>(ret) = self_obj;
                }
                return;
            }
            ++answering;
            ffi_call(cif, FFI_FN(it->imp), ret, avalues);
            --answering;
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 3) {
                NSLog(@"ios32: -[%s %s] was sent again from inside its own super send; "
                      @"answered by the implementation super reached",
                      class_getName(object_getClass(self_obj)), t->selector.c_str());
            }
            return;
        }
    }

    // An initialiser of the guest's entered again for the same object from
    // inside itself: answered by the framework class's own initialiser of
    // that name.
    //
    // A framework's designated initialiser is not the one it was. A media query
    // subclass overrides -init as `return [self initWithFilterPredicates:nil]`,
    // which was the designated one when it was written; iOS 27's -[MPMediaQuery
    // initWithFilterPredicates:] sends -init to the object, which is the
    // override, which sends it back until the call slices run out. The
    // override's work is the outer call's; the inner one only wanted the
    // framework's. An echo of that echo answers the object.
    struct InitEchoGuard {
        std::vector<std::pair<id, const Trampoline*>>* inside = nullptr;
        ~InitEchoGuard() { if (inside) inside->pop_back(); }
    } init_echo_guard;
    if (b && !t->block && !t->function && !t->imp_block && self_obj && ret &&
        t->shape->ret.is_object && t->selector.compare(0, 4, "init") == 0 &&
        !object_isClass(self_obj)) {
        static thread_local std::vector<std::pair<id, const Trampoline*>> inside;
        static thread_local int answering = 0;
        if (std::find(inside.begin(), inside.end(),
                      std::make_pair(self_obj, (const Trampoline*)t)) != inside.end()) {
            if (answering > 0) {
                *static_cast<id*>(ret) = self_obj;
                return;
            }
            Class native = object_getClass(self_obj);
            while (native && b->isSynthesisedClass((const void*)native))
                native = class_getSuperclass(native);
            const SEL init_sel = sel_registerName(t->selector.c_str());
            if (native && class_respondsToSelector(native, init_sel)) {
                ++answering;
                ffi_call(cif, FFI_FN(class_getMethodImplementation(native, init_sel)), ret,
                         avalues);
                --answering;
                static std::atomic<int> said{0};
                if (said.fetch_add(1) < 3) {
                    NSLog(@"ios32: -[%s %s] was entered again for the same object from "
                          @"inside itself; answered by -[%s %s]",
                          class_getName(object_getClass(self_obj)), t->selector.c_str(),
                          class_getName(native), t->selector.c_str());
                }
                return;
            }
        }
        inside.emplace_back(self_obj, t);
        init_echo_guard.inside = &inside;
    }

    // A getter a guest category gave a framework class, asked again by
    // key-value coding from inside itself: answered as the class answers
    // without the category -- its own implementation where it had one, nil
    // where it had none.
    //
    // A guest may give CAAnimation a -name that is one line, `return [self
    // valueForKey:@"name"]`, for the name it sets on each animation it makes.
    // For a name that was set, Core Animation answers out of its own storage
    // and the accessor is never looked for. For one that was not, today's Core
    // Animation goes on to the ordinary search, which finds the category's
    // -name, which asks again, until every call slice is taken. The UIKit it
    // was written against answered an unset key with nil, and that is the
    // answer here. Only for the shape that loops -- the same object, the same
    // category method, and a -valueForKey: of the guest's still running on this
    // thread -- so a getter that legitimately calls itself on another object is
    // untouched.
    struct KVCEchoGuard {
        std::vector<std::pair<id, const Trampoline*>>* inside = nullptr;
        ~KVCEchoGuard() { if (inside) inside->pop_back(); }
    } kvc_echo_guard;
    if (b && !t->block && !t->function && !t->imp_block && self_obj && ret &&
        t->shape->args.size() == 2 && t->shape->ret.is_object && !object_isClass(self_obj) &&
        !b->isSynthesisedClass((const void*)object_getClass(self_obj))) {
        static thread_local std::vector<std::pair<id, const Trampoline*>> inside;
        const bool echo =
            t_guest_asking_kvc > 0 &&
            std::find(inside.begin(), inside.end(), std::make_pair(self_obj, (const Trampoline*)t)) !=
                inside.end();
        if (echo) {
            IMP own = (IMP)b->displacedImplementation((const void*)self_obj, t->selector.c_str());
            *static_cast<id*>(ret) =
                own ? ((id (*)(id, SEL))own)(self_obj, sel_registerName(t->selector.c_str())) : nil;
            static std::atomic<int> said{0};
            if (said.fetch_add(1) < 3) {
                NSLog(@"ios32: -[%s %s] (a category of the guest's) was asked again by "
                      @"key-value coding from inside itself; answered %s",
                      class_getName(object_getClass(self_obj)), t->selector.c_str(),
                      own ? "by the class's own" : "nil");
            }
            return;
        }
        inside.emplace_back(self_obj, t);
        kvc_echo_guard.inside = &inside;
    }

    // A framework calling a Foundation method a guest category took over gets
    // the framework's own. The guest's category is its re-implementation of an
    // API its OS lacked -- -[NSArray firstObject] from before iOS 7 had one,
    // say -- and the guest's own sends never come this way, they branch to its
    // function directly. What does come here is UIKit, from inside its own
    // locks: +[UIScreen mainScreen] asks [[UIScreen screens] firstObject]
    // holding UIScreen's, and the guest's answer has to wait for a bridge
    // another thread holds while it waits for that very lock. Same answer, no
    // wait, nothing for a dead session to refuse.
    if (b && !t->block && !t->function && !t->imp_block && self_obj) {
        uint8_t known = t->polyfill.load(std::memory_order_relaxed);
        if (known == 0) {
            const bool is = b->displacedFoundationMethod((const void*)self_obj,
                                                         t->selector.c_str()) != nullptr;
            known = is ? 2 : 1;
            t->polyfill.store(known, std::memory_order_relaxed);
            if (is) {
                NSLog(@"ios32: the guest's category %s is its own; the frameworks are "
                      @"answered by theirs",
                      t->selector.c_str());
            }
        }
        if (known == 2 && callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;
        // And a replacement on NSObject itself, which is the launcher's root
        // class as much as the guest's. An injection library takes over
        // -[NSObject init] with class_replaceMethod and calls the original
        // through what it was handed: every -init the launcher, UIKit and
        // Foundation made then ran the guest's function, and the first of them
        // inside handleFor recursed until the host stack ran out. The guest's
        // own sends still reach its replacement -- they never come through
        // here.
        //
        // The framework's own objects, that is, and not the guest's. A
        // guest's view controller is initialised by UIKit -- -initWithStyle:
        // to -initWithNibName:bundle: to -[NSObject init] -- and on a device
        // that last call is the one AppleGuice injects from. Answered by the
        // original for everybody, a guest's controller was never given what the
        // library injects, and a button of its sent its message to nil.
        if (known == 1 && !b->belongsToTheGuest((const void*)self_obj)) {
            if (void* root = b->displacedRootMethod((const void*)self_obj, t->selector.c_str())) {
                if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues, root)) return;
            }
        }
    }
    // How much of the result buffer is ours to write. A struct return is
    // exactly as wide as the struct -- for the wide ones it is the caller's own
    // memory and nothing beyond it belongs to us -- while every other return
    // arrives in a register's worth of space.
    const size_t ret_size =
        t->shape->ret_fields.empty() ? sizeof(uint64_t) : cif->rtype->size;

    // A finished session answers here, before any argument is translated.
    // Translating reads what the session kept -- its handles, its constant
    // strings, its selectors -- and those are given back as the session is
    // reclaimed (see releaseHandles), on the main thread, while a framework's
    // thread may be calling in. The answer is the one callGuest's refusal
    // gives further down: zero, and for a caller that wants an object the
    // stand-in it is owed. Counted rather than written each time, as a dead
    // session's refusals are: a timer can go on arriving for good.
    if (b && (b->isShutDown() || b->isDead())) {
        // A framework method a category of the guest's took over is still the
        // framework's for everybody else, and the frameworks go on calling it
        // after the guest has gone. Facebook's NSArray -firstObject was asked
        // by +[UIScreen mainScreen] a moment after the guest died, answered
        // nil, and UIKit raised "firstObject in screens array ... is not a
        // UIScreen object" out of a CoreAnimation commit -- the launcher with
        // it. The method it displaced answers instead; see the declined case
        // below, which is the same answer for the same reason.
        if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;
        // And what NSObject's protocol asks of an object, on a class the guest
        // made, answered by the first framework class above it. A hooking SDK
        // swaps a framework object's class for a runtime subclass of its own
        // and overrides -class and -respondsToSelector: on it, as KVO does;
        // UIKit goes on asking those after the session, and a refusal's nil
        // -class is "not one of mine". An alert controller of that kind
        // (Apptimize's __ABT_UIAlertController) whose presentation finishes
        // after the session is asked its class, and UIKit raises
        // "presentedViewController of _UIAlertControllerPresentationController
        // does not contain an alert controller" out of the commit. The
        // framework's own answer names the guest's subclass, which is still a
        // UIAlertController.
        //
        // And any method that answers a class. The stand-in a refusal is owed
        // for an object is Ios32Corpse's shared instance, which is an object
        // and not a class: a guest UIView subclass's +layerClass, asked by
        // -initWithFrame: after the guest had died inside a nib load, came
        // back as the corpse, and UIKit's objc_alloc_init of it "realized" an
        // instance as a class and jumped into its garbage. The framework's own
        // +layerClass is the answer a dead subclass can give.
        if (self_obj && !t->imp_block && !t->block && !t->function &&
            (isIntrospectionSelector(t->selector.c_str()) ||
             encodingReturnsAClass(t->encoding.c_str()))) {
            SEL sel = sel_registerName(t->selector.c_str());
            Class native = object_getClass(self_obj);
            while (native && strncmp(class_getName(native), "ios32_", 6) == 0)
                native = class_getSuperclass(native);
            Method m = native ? class_getInstanceMethod(native, sel) : nullptr;
            static void* const forwarder = dlsym(RTLD_DEFAULT, "_objc_msgForward");
            if (IMP imp = m ? method_getImplementation(m) : nullptr) {
                if ((void*)imp != forwarder) {
                    ffi_call(cif, FFI_FN(imp), ret, avalues);
                    return;
                }
            }
        }
        // A -dealloc refused here leaves the object neither torn down nor
        // given back, and libobjc has already marked it as deallocating. A
        // controller's view still names it, so the next thing UIKit tells the
        // view it tells a controller nobody may take a weak reference to:
        // a controller released by the guest's applicationWillTerminate: had
        // its view moved by the window's teardown, which ended the launcher in
        // weak_register_no_lock. Cut as the guest's own teardown would have had
        // it cut; see detachControllerFromItsView.
        if (self_obj && t->selector == "dealloc") detachControllerFromItsView((id)self_obj);
        const uint64_t n = b->refusedAfterDeath();
        bool round = false;
        for (uint64_t p = 10; p <= n; p *= 10) if (n == p) round = true;
        if (n <= 3) {
            NSLog(@"ios32: guest %s refused: the session has ended", t->selector.c_str());
        } else if (round) {
            NSLog(@"ios32: %llu callbacks refused since the session ended; the "
                  @"last was %s", n, t->selector.c_str());
        }
        if (ret) memset(ret, 0, ret_size);
        if (ret && t->shape->ret.is_object) {
            id stand_in = b->isDead()
                              ? substituteAfterDeath(t->selector.c_str(), self_obj)
                              : substituteForRefusedCallback(t->selector.c_str(), self_obj);
            if (stand_in) *static_cast<id*>(ret) = stand_in;
        }
        return;
    }

    // A framework's class method the guest exchanged its own into, called by
    // the framework. The guest's own sends reach the hook through the
    // guest-to-guest table and never come this way, so a trampoline here is
    // the host asking -- and the host is the launcher as well as the app's
    // frameworks. A guest can exchange +[NSBundle bundleWithPath:] so that
    // every bundle is a shim of its own under another name, which iOS 5's UIKit
    // did not mind and today's does: its artwork bundle came back as one, and
    // UIKit raised that its artwork manager was nil. The framework's own body
    // answers the framework. An instance method stays the guest's, because a
    // hook on one is how an app of this era drew its own bars and tracked its
    // own screens, and the receiver says whose object it is.
    if (b && self_obj && object_isClass(self_obj) && !b->isSynthesisedClass((const void*)self_obj) &&
        !t->imp_block && !t->block && !t->function) {
        if (void* orig = b->exchangedOriginal((const void*)self_obj,
                                              (const void*)sel_registerName(t->selector.c_str()))) {
            ffi_call(cif, FFI_FN(orig), ret, avalues);
            return;
        }
    }

    // A method whose implementation the guest made the forwarder, which is
    // how a hooking library routes a framework's own calls to it through
    // -forwardInvocation:. Answered by the host's forwarder with the call
    // exactly as it arrived -- that is what the IMP is on a device -- so the
    // runtime builds the invocation and hands it to whatever the guest put
    // under -forwardInvocation:. No guest code runs here, so no turn either.
    if (b && t->guest_imp && !t->imp_block && !t->block && !t->function &&
        b->isForwardTrap(t->guest_imp)) {
        static void* const forwarder = dlsym(RTLD_DEFAULT, "_objc_msgForward");
        if (forwarder) {
            ffi_call(cif, FFI_FN(forwarder), ret, avalues);
            return;
        }
    }

    // A parent chain that comes back to a controller it has already named.
    //
    // A guest's controller may override -parentViewController with a plain ivar
    // getter, which in 2011 was a harmless thing to write: the property then
    // meant "whoever put me on screen", and nothing of UIKit's own walked it.
    // Modern UIKit walks it -- -[UIViewController
    // _rootAncestorViewControllerInWindow:] climbs it looking for the window --
    // and takes the guest's answer as containment, so a chain that leads back
    // to where it started is climbed until the stack runs out. That is the
    // whole of the crash the launcher took: the same UIKit frame repeating,
    // EXC_BAD_ACCESS, "Could not determine thread index for stack guard
    // region".
    //
    // Cut rather than detected, because what is wanted here is only that the
    // host stops asking: no containment is anywhere near this deep, every
    // answer above the cut would have been a page fault, and nil is what the
    // top of a chain answers anyway.
    //
    // Before the turn is asked for, because this answers without running any
    // guest code and so needs nothing that the turn protects.
    const bool parent_walk = t->selector == "parentViewController";
    if (!parent_walk) {
        // Any other question ends whatever walk was in progress. UIKit climbs
        // this chain in one go and asks nothing else while it does.
        g_parent_seen_n = 0;
    } else {
        bool again = false;
        for (unsigned i = 0; i < g_parent_seen_n; ++i) {
            if (g_parent_seen[i] == self_obj) {
                again = true;
                break;
            }
        }
        if (again || g_parent_seen_n == 32) {
            static bool said = false;
            if (!said) {
                said = true;
                NSLog(@"ios32: a -parentViewController chain that names %s "
                      @"twice, which is a loop; answered nil so the host stops "
                      @"climbing it", object_getClassName(self_obj));
            }
            g_parent_seen_n = 0;
            if (ret) memset(ret, 0, ret_size);
            return;
        }
        g_parent_seen[g_parent_seen_n++] = self_obj;
    }

    // Ahead of every other thing this function does, because every other thing
    // it does reads or writes state that only one guest run may own -- see
    // ObjCBridge::takeGuestTurn(). Recursive, so the ordinary case (a guest
    // call sending a message that comes back through another trampoline)
    // passes straight through; contended only when a framework calls back on a
    // thread of its own.
    //
    // Two seconds, unchanged now that offerGuestTurn exists. It is tempting to
    // read the wait down to a frame once a holder stands aside every 4 ms, and
    // that reads the bound backwards: it is not how long a caller is willing
    // to wait, it is how long the holder is allowed to be un-standable-aside.
    // What is still left holding for seconds is the case the offer cannot
    // reach -- a guest inside its own critical section, a compiled body that
    // does not come back to the interpreter -- and a shorter bound would not
    // rescue those, it would only turn a callback that was going to arrive
    // late into one that never arrives. The number to watch is the decline
    // count: with the offer in place it went from two per run to none.
    //
    // The one callback that does not queue for it is the framework calling
    // back into the guest from inside a host call this same thread made -- see
    // ObjCBridge::answeringOwnHostCall. That is not an entry into the guest,
    // it is the middle of one, and the wait for it can only ever run out: what
    // the holder is blocked on may be a lock this very thread took on its way
    // in -- Foundation's KVO lock is one -- and the turn is still asked for
    // where it is free, so nothing about the ordinary case changes.
    const bool answering_own_call = b->answeringOwnHostCall();
    const bool patient = !answering_own_call && declineIsFatal(t->selector);
    // The -main of a thread or an operation of the guest's own class, and the
    // state a queue reads of one; see ownThreadCall. Only of a method, and
    // only on a thread that is neither the main one nor the guest's: there
    // the call is a send among the guest's own and waits for nothing. Both
    // wait for the turn as a delivery made once does, and the first is a
    // thread's body in every way one named by a send is.
    const OwnThreadCall own_thread =
        !answering_own_call && !t->block && !t->function && !t->imp_block &&
                !pthread_main_np() && !b->haveGuestContext()
            ? ownThreadCall(t->selector, self_obj)
            : OwnThreadCall::kNone;
    const bool body = own_thread == OwnThreadCall::kBody ||
                      (!answering_own_call && isThreadBody(t->selector));
    const bool waits_it_out = patient || own_thread != OwnThreadCall::kNone;
    if (body && !b->haveGuestContext()) b->startBehindMain(t->selector, self_obj);
    // A thread's body takes its context before it waits for the turn rather
    // than after, so that the wait is counted as one with an identity of its
    // own. A holder inside a guest mutex lends the turn only to waiters like
    // that (see offerGuestTurn), and the body of a thread the guest started is
    // the waiter a spinning main context is most often waiting on. Released
    // after the turn, as the later adoption below is; that one then finds this
    // context and leaves it.
    struct EarlyAdoption {
        ObjCBridge* b;
        bool on;
        ~EarlyAdoption() { if (on) b->releaseGuestContext(); }
    } early{b, false};
    // And marked as a body, which is what keeps its mutex waits unbounded; see
    // GuestThread::thread_body.
    //
    // A queue's question about an operation takes its context early as well,
    // for the first of those reasons and not the second: the main context
    // that holds a guest mutex while it waits for an operation is waiting for
    // this answer. It is a callback all the same, and is not marked.
    if ((body || own_thread == OwnThreadCall::kState) && !pthread_main_np() &&
        !b->haveGuestContext() && b->callbackIdentityOn()) {
        // A body says so: with the callback pool full it has the guest's
        // threads' room to take from. See adoptGuestContext.
        early.on = b->adoptCallbackContext(body);
        if (early.on && body) b->markThreadBody();
    }
    GuestTurn turn(*b, answering_own_call ? 0.0 : waits_it_out ? 60.0 : kCallbackTurnWait,
                   waits_it_out);
    if (!turn.held() && !answering_own_call) {
        b->noteDeclinedCall(t->selector.c_str());
        // A perform that waited its minute says so; see noteOncePerform.
        if (patient) notePatientDecline(t->selector);
        // A framework method a category took over, asked by somebody while
        // the guest cannot answer: answered by the framework's own
        // implementation rather than by zero. A category on NSString is a
        // category every caller in the process meets, ImageIO among them, and a
        // -containsString: answering NO for want of a turn fails `[matching
        // containsString:routed]` inside IIOAnalytics -- an assertion, and the
        // launcher with it. Same signature, same cif: the closure was prepared
        // from the method it displaced.
        if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;
        askDeclinedCallbackAgain(self_obj, t->selector.c_str());
        memset(ret, 0, ret_size);
        if (t->shape->ret.is_object) {
            if (id stand_in = substituteForRefusedCallback(t->selector.c_str(), self_obj)) {
                *static_cast<id*>(ret) = stand_in;
            }
        }
        return;
    }
    if (turn.held()) noteMainHasTheTurn();
    const ObjCBridge::KeepsTheTurn keeps(t->under_a_lock);
    // A call that waited for the turn runs what its method is now, which can
    // have moved while it waited. See callMovedWhileWaiting.
    if (turn.held() && callMovedWhileWaiting(b, t, self_obj, cif, ret, avalues)) return;
    // And the bridge, because the turn is no longer the mutex and everything
    // below this line is bridge state: the struct-return slices, the selector
    // and C-string arenas, the block out-cells, the handle table, the trace
    // counters. It used to be covered by the turn itself; now it has to be
    // asked for, and asking is one thread-local load once callGuest's own
    // section is inside this one.
    //
    // Held *across* callGuest deliberately. That does not put the wide section
    // back: callGuest gives up whatever depth it finds -- see GuestRun -- for
    // the length of the guest run and takes it back for its epilogue. So the
    // marshalling either side of the call is as serialised as it ever was and
    // the guest code between them is not.
    BridgeSection section(*b);
    // Only where the turn was free a moment ago, so that the re-entrant sends
    // of a call already inside the guest leave the name of the call that owns
    // it standing. Whoever takes it next overwrites this; nothing has to clear
    // it, because one context holds the turn at a time and the last writer is
    // by construction the one holding it.
    if (b->ownsGuestTurn()) b->noteTurnHolder(t->selector.c_str());
    const bool off_main = ![NSThread isMainThread];
    if (off_main) b->noteOffMainCall(t->selector.c_str());
    // IOS32_CBSTACK=sel,sel: who on this side is calling the guest's method.
    // The guest's own frames end at the trampoline (0xffff0000), and the
    // question a callback the guest did not expect raises is which framework
    // path sent it: a -viewWillDisappear: that arrives a moment after the
    // window comes up has nothing in the log to say from where.
    {
        static const std::set<std::string> kStackFor = [] {
            std::set<std::string> want;
            const char* s = getenv("IOS32_CBSTACK");
            while (s && *s) {
                const char* end = strchr(s, ',');
                want.emplace(s, end ? end - s : strlen(s));
                s = end ? end + 1 : nullptr;
            }
            return want;
        }();
        static std::atomic<uint32_t> told{0};
        if (!kStackFor.empty() && kStackFor.count(t->selector) &&
            told.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSArray<NSString*>* stack = [NSThread callStackSymbols];
            NSLog(@"ios32: callback -%s arrived from:\n%@", t->selector.c_str(),
                  [[stack subarrayWithRange:NSMakeRange(0, MIN(stack.count, (NSUInteger)40))]
                      componentsJoinedByString:@"\n"]);
        }
    }
    // A disappearance the launcher's own root adoption makes and puts back at
    // once; see ObjCBridge::setQuietDisappearance. UIViewController's own
    // -viewWillDisappear: and -viewDidDisappear: do nothing, so a guest
    // method that is not run leaves nothing of the framework's undone.
    if (b->quietDisappearance() && !t->block && !t->function &&
        (t->selector == "viewWillDisappear:" || t->selector == "viewDidDisappear:")) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
            NSLog(@"ios32: -[%s %s] not passed on: the launcher is giving the window its "
                  @"root, and the view is put straight back",
                  object_getClassName(self_obj), t->selector.c_str());
        }
        memset(ret, 0, ret_size);
        return;
    }
    // Nor yet, where the window is going and may take the controller with it.
    if (!off_main && !t->block && !t->function &&
        b->waitsForAWindowsEnd((const void*)self_obj, t->selector)) {
        memset(ret, 0, ret_size);
        return;
    }
    // Nor what UIKit says again of a view that has only been moved.
    if (!off_main && !t->block && !t->function && t->selector.compare(0, 4, "view") == 0) {
        if (t->selector == "viewWillAppear:") b->noteItComes((const void*)self_obj);
        if (t->selector == "viewWillDisappear:") {
            b->noteItGoes((const void*)self_obj);
        } else if (b->saidOfAMoveAlone((const void*)self_obj, t->selector)) {
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: -[%s %s] not passed on: its view was only moved, as its window was "
                      @"given a root", object_getClassName(self_obj), t->selector.c_str());
            }
            memset(ret, 0, ret_size);
            return;
        }
    }
#if TARGET_OS_IPHONE
    // Which page it was that a navigation controller's delegate last heard was shown.
    if (!off_main && !t->block && !t->function &&
        t->selector == "navigationController:didShowViewController:animated:")
        noteThePageShown(*(id*)avalues[2], *(id*)avalues[3]);
    // Nor one that UIKit of the guest's day did not make.
    if (!off_main && !t->block && !t->function &&
        appearanceIsLeftUntold(self_obj, t->selector, (UIView*)t_guest_adding_into,
                               guestLinkedSdkTold())) {
        if (t->selector == "viewDidAppear:") aNavigationControllerSaysItShowed(self_obj, *(BOOL*)avalues[2]);
        memset(ret, 0, ret_size);
        return;
    }
#endif

    // An entry into guest code on a host thread that has no context of its
    // own. contextId() will answer it with the main context's identity, and
    // for the length of this call the two are indistinguishable to every
    // `owner == self` in the mutex table. Marked here so that the mutex paths
    // can say whether that ever matters; see ObjCBridge::callback_probe_.
    //
    // Not the main thread, which *is* the main context and borrows nothing.
    // Not answering_own_call either: that thread was running guest code a
    // moment ago and either has a context or is the main one, and in both
    // cases this is the middle of an entry and not a new one.
    struct BorrowedEntry {
        ObjCBridge* b;
        bool on;
        ~BorrowedEntry() { if (on) b->endBorrowedEntry(); }
    } borrowed{b, false};
    // And the answer to it: a context of this thread's own for the length of
    // the entry, so that the mutex table sees two contexts where there are
    // two. Released at the end, which puts the slot back for the next
    // callback -- a thread pool that calls back one at a time uses one slot
    // however many threads it has.
    //
    // The order matters: adopt first, so the probe above sees a thread that
    // no longer borrows and stops counting it. With the change on, the
    // probe's numbers are the ones the pool could not serve.
    struct AdoptedEntry {
        ObjCBridge* b;
        bool on;
        ~AdoptedEntry() { if (on) b->releaseGuestContext(); }
    } adopted{b, false};
    if (off_main && !answering_own_call && !b->haveGuestContext()) {
        if (b->callbackIdentityOn() && b->adoptCallbackContext(body)) {
            adopted.on = true;
            if (body) b->markThreadBody();
            // The first few by name and then never again, like every other
            // first-few line here. logProgress carries the totals, but it runs
            // once per five hundred callbacks -- and an app that spends its
            // first minute inside one of them would finish its loading screen
            // without the log ever saying whether this fired at all. A change
            // nothing can see having happened is one that gets argued about
            // from its source.
            static std::atomic<uint64_t> said{0};
            const uint64_t n = said.fetch_add(1, std::memory_order_relaxed);
            if (n < 4) {
                NSLog(@"ios32: %s runs on a context of its own (%#x)",
                      t->selector.c_str(), ObjCBridge::currentContextIdentity());
            }
        } else if (b->callbackProbeOn()) {
            borrowed.on = true;
            b->beginBorrowedEntry();
        }
    }

    // A wrapper of a send's block argument that is no longer the guest's to
    // call: the wrapper itself once the sends that handed it over have ended,
    // whose guest copy went with them, or a framework's copy made after that,
    // which holds nothing. Its guest bytes may be another object's by now.
    // See scopedBlockFor.
    if (t->block && cif->nargs && !scopedWrapperCallable(*static_cast<void**>(avalues[0]))) {
        static std::atomic<uint32_t> said{0};
        if (said.fetch_add(1, std::memory_order_relaxed) < 20) {
            NSLog(@"ios32: a call of the block %s through a wrapper whose send is over and "
                  @"which holds nothing of it; declined", t->selector.c_str());
        }
        memset(ret, 0, ret_size);
        return;
    }
    // A view left in a hierarchy, or anything else a finished session made, can
    // still be messaged -- and the class it is an instance of now answers for
    // the session that is running. Its ivars are in the old window and its
    // world is gone, so there is nothing to run the method against; the honest
    // answer is the one a stopped session gives, and it is given here because
    // the live session would otherwise give a plausible wrong one. A block has
    // no receiver to ask: the first argument is the wrapper this side made, and
    // what it stands for is settled by whether callGuest still has a guest.
    if (!t->block && !t->function && b->isStaleGuestInstance(self_obj)) {
        static uint64_t stale = 0;
        if (++stale <= 20) {
            NSLog(@"ios32: [%s %s] belongs to a finished session; declined",
                  object_getClassName(self_obj), t->selector.c_str());
        }
        memset(ret, 0, ret_size);
        return;
    }

    // The runtime reaching a class the bridge has already initialised, or
    // reaching one while the class list is still being built. Either way the
    // method does not run from here; see claimClassInitialize.
    std::optional<ObjCBridge::ClassInitialising> initialising;
    if (t->class_initialize) {
        if (!b->claimClassInitialize(self_obj)) {
            memset(ret, 0, ret_size);
            return;
        }
        initialising.emplace(*b, self_obj);
    }

    // The crash test's third mode, here because here is where what it stands
    // for happens: a raise under a callback the framework is part way through,
    // with this bridge's boundary the only handler above it. See
    // IOS32_CRASHTEST, and trampolineEntry for what catches it.
    if (b->takeRaiseInCallback()) {
        [NSException raise:@"Ios32CrashTest"
                    format:@"a raise under %@", @(t->selector.c_str())];
    }

    uint64_t seq = ++g_trampoline_calls;
    // A flood of callbacks names itself. The heartbeat says how many there
    // have been and never which: a guest can make four million in three
    // minutes, two new handles each, and run the guest heap out with nothing in
    // the log past the trace cap to say what was calling. Every hundred
    // thousandth call of one trampoline is a line.
    {
        const uint64_t mine = t->calls.fetch_add(1, std::memory_order_relaxed) + 1;
        if (mine % 100000 == 0) {
            NSLog(@"ios32: %s%s has been called back %llu times (%llu callbacks in all)",
                  t->block ? "a block for " : "", t->selector.c_str(),
                  (unsigned long long)mine, (unsigned long long)seq);
        }
    }
    // With the class, because a selector on its own is ambiguous exactly
    // where it matters: two of the guest's classes implement
    // touchesEnded:withEvent:, one forwards to the scene and one measures
    // the touch and returns, and which one UIKit picked is the whole
    // question when a button stops working. A block is named by the
    // address the guest built it at, which is the only name it has.
    const char* self_cls =
        (!t->block && !t->function && self_obj) ? object_getClassName(self_obj) : nullptr;
    std::string trace_key =
        t->block ? "block" : (self_cls ? std::string(self_cls) + " " : std::string())
                                 + t->selector;
    const bool say = sayTrampolineCall(seq, trace_key.c_str());
    if (say) {
        if (t->block) {
            NSLog(@"ios32: -> guest block %#x", t->block);
        } else if (t->function) {
            NSLog(@"ios32: -> guest %s", t->selector.c_str());
        } else {
            NSLog(@"ios32: -> guest [%s %s]", self_cls ? self_cls : "?",
                  t->selector.c_str());
        }
    }
    // What a failed request failed with, said whatever the trace budget is
    // doing. A request App Transport Security refused, a host that does not
    // resolve, a server that has been switched off and a certificate nobody
    // renewed all reach the guest as the same selector, and the app's own
    // answer to all four is one alert -- so from outside there is no telling a
    // dead server from a live one this side cannot reach.
    // How much of the answer reached the guest, and whether it was told the
    // answer had finished. A 200 in the log and an empty list on the screen
    // are the two halves of one question -- did the bytes arrive -- and the
    // status line alone answers neither.
    //
    // The selector is asked first and the budget second, here and below: the
    // budget counts each time it is asked, and asked twice on every callback
    // of every kind it was spent by the first thirty of a launch, before any
    // connection had answered.
    //
    // Each line reads the argument its selector puts the data or the error
    // at, counted from 1 after self and _cmd, and asks it nothing unless it is
    // a framework's object: see framework_object.h. These lines once took the
    // first argument of the right kind, from self on, and asked it with a
    // send. Self is the delegate, a class of the guest's, and it can be a class
    // of its own below NSData with no -length, so the line found self, asked
    // it its -length, and Foundation raised out of connection:didReceiveData:
    // at the app's first download. Nil for a block or a function, which have
    // no self or _cmd, and where the shape has no object at that place.
    auto netArgument = [&](size_t place) -> id {
        const size_t i = place + 1;
        if (t->block || t->function || i >= t->shape->args.size() ||
            !t->shape->args[i].is_object || !avalues[i])
            return nil;
        return *static_cast<id*>(avalues[i]);
    };
    if ((t->selector == "connection:didReceiveData:" ||
         t->selector == "connectionDidFinishLoading:") &&
        b->netSaidLessThan(60)) {
        if (t->selector == "connectionDidFinishLoading:") {
            NSLog(@"ios32: net: finished");
        } else if (id data = netArgument(2)) {
            if (ios32::frameworkObjectToAsk(data, NSData.class, {@selector(length)})) {
                NSLog(@"ios32: net: %lu bytes to the guest",
                      (unsigned long)[(NSData*)data length]);
            } else {
                NSLog(@"ios32: net: a %s to the guest, not asked its length",
                      object_getClassName(data));
            }
        }
    }
    // IOS32_NETBODY=n: the first n bytes of what a connection or a session's
    // task hands the guest, for an app that takes a server's answer badly.
    // With no budget, as it is asked for.
    static const long net_body = getenv("IOS32_NETBODY") ? atol(getenv("IOS32_NETBODY")) : 0;
    if (__builtin_expect(net_body > 0, 0)) {
        id const data = t->selector == "connection:didReceiveData:" ? netArgument(2)
                        : t->selector == "URLSession:dataTask:didReceiveData:" ? netArgument(3)
                                                                               : nil;
        if (data && ios32::frameworkObjectToAsk(data, NSData.class,
                                                {@selector(length), @selector(getBytes:length:)})) {
            const size_t have = [(NSData*)data length];
            std::vector<uint8_t> head(std::min(have, static_cast<size_t>(net_body)));
            [(NSData*)data getBytes:head.data() length:head.size()];
            // As an object: %s is read in the system's encoding, and a Japanese one has a yen
            // sign where a backslash is.
            NSLog(@"ios32: net: body (%zu of %zu) %@", head.size(), have,
                  @(ios32::netBodyLine(head.data(), head.size()).c_str()));
        }
    }
    // connection:didFailWithError: puts the error second and
    // URLSession:task:didCompleteWithError: third, nil there for a task that
    // succeeded. No framework sends a third selector: the
    // connection:didFailWithError:error: these lines also listed is in no SDK.
    //
    // The error is read before the budget is asked: a task that succeeded is
    // handed nil, writes nothing, and must not spend a line of the budget --
    // a launch's URL sessions finishing well would otherwise leave no line
    // for the one that failed.
    //
    // NSError is concrete and its domain, code and user info are its own
    // storage, so a class of the guest's below it that answers none of those
    // itself is asked as well. The description is the one the error carries
    // under NSLocalizedDescriptionKey, which is where CFNetwork puts it, and
    // not -localizedDescription, which for an error without the key asks the
    // domain's user-info provider -- and that may be a block of the guest's.
    id const net_error = t->selector == "connection:didFailWithError:" ? netArgument(2)
                         : t->selector == "URLSession:task:didCompleteWithError:"
                             ? netArgument(3)
                             : nil;
    if ((t->selector == "connection:didFailWithError:" ||
         t->selector == "URLSession:task:didCompleteWithError:") &&
        net_error && b->netSaidLessThan(60)) {
        if (!ios32::frameworkMethodsOfKind(
                net_error, NSError.class,
                {@selector(domain), @selector(code), @selector(userInfo)})) {
            NSLog(@"ios32: net: failed -- with a %s, not asked what it says",
                  object_getClassName(net_error));
        } else {
            NSError* e = (NSError*)net_error;
            NSDictionary* info = e.userInfo;
            const bool readable = ios32::frameworkObjectToAsk(info, NSDictionary.class,
                                                              {@selector(objectForKey:)});
            id said = readable ? [info objectForKey:NSLocalizedDescriptionKey] : nil;
            id url = readable ? [info objectForKey:NSURLErrorFailingURLStringErrorKey] : nil;
            NSLog(@"ios32: net: failed -- %@ %ld: %@ (%@)",
                  ios32::forTheLog(e.domain, NSString.class), (long)e.code,
                  ios32::forTheLog(said, NSString.class) ?: @"no description",
                  ios32::forTheLog(url, NSString.class) ?: @"no url");
        }
    }
    if (!say && seq % 500 == 0 && progressIsDue()) {
        // Past the trace cap the log stops saying anything about whether the
        // app is still running. A count that keeps climbing is the difference
        // between "the frame loop stopped" and "the trace did".
        b->logProgress(seq);
    }

    // While this is a -dealloc, the object it is for is a thing no framework
    // may take a weak reference to. libobjc ends the process for that -- see
    // ObjCBridge::deallocating and the addTarget: arm that reads it -- and a
    // guest of this era reconfigures its controls in -dealloc as a matter of
    // course, because in 2011 a control's target was unsafe_unretained and
    // taking one cost nothing.
    //
    // Here rather than in guestDealloc, because that is only one of the ways
    // in: UIKit releasing the last reference calls the class's own -dealloc
    // IMP, which is this trampoline, and the abort came down exactly that
    // path -- an autorelease pool drain, three frames above.
    const bool in_dealloc = !t->block && !t->function && self_obj &&
                            t->selector == "dealloc";
    const DeallocScope dealloc_scope(*b, in_dealloc ? self_obj : nullptr);
    // And a controller's view lets go of it first; see
    // detachControllerFromItsView.
    if (in_dealloc) detachControllerFromItsView(self_obj);
    // Where a controller is in its appearance, as UIKit has told it.
    if (self_obj && !t->block && !t->function && !t->selector.empty() &&
        (t->selector[0] == 'v' || in_dealloc))
        b->noteAppearanceCall(self_obj, t->selector);

    // Native (AAPCS64) arguments in, guest (AAPCS32) words out: r0-r3 then the
    // stack. self and _cmd are arguments 0 and 1 on both sides.
    std::vector<uint32_t> words;
    // Struct pointers lent a guest cell: which word carries the cell, so that
    // an arm below that hands the guest something else for that argument
    // keeps the copy-back from writing the untouched cell over its answer.
    struct StructBounce {
        size_t arg, word;
        uint32_t cell;
        std::vector<Field> fields;
        // An array's bytes as the guest was lent them. An array parameter is
        // as often the caller's constant as its buffer, so it is copied back
        // only where the guest changed it. Empty for a struct, which is
        // always copied back.
        std::vector<uint8_t> lent;
    };
    std::vector<StructBounce> struct_bounces;

    // A struct too wide for a register is not returned at all: the guest is
    // given the address of a buffer to fill, ahead of self, and every argument
    // moves along one register. That is the shape its own compiler emits for a
    // method whose sends go through objc_msgSend_stret.
    //
    // And so is a struct that fits a register and is not "integer-like" --
    // two shorts, two chars, a float on its own. The size alone used to
    // decide, so such a method was entered with self in r0, took it for the
    // buffer, and wrote its answer over the first word of its receiver. See
    // returnedThroughPointer.
    uint32_t ret_slot = 0;
    if (t->shape->ret_through_pointer && !t->shape->ret_fields.empty()) {
        ret_slot = b->structReturnSlot(t->shape->ret.guest_size);
        if (!ret_slot) {
            static uint64_t no_room = 0;
            if (++no_room <= 20) {
                NSLog(@"ios32: no room for the %u-byte struct %s returns",
                      t->shape->ret.guest_size, t->selector.c_str());
            }
            memset(ret, 0, ret_size);
            return;
        }
        words.push_back(ret_slot);
    }

    // A stream of the guest's that a framework reads or writes: its buffer is
    // lent a block of the guest's after this loop, so it is not read here as
    // the C string its encoding calls it. See the arm after the loop.
    const bool stream_bounce = !t->block && !ret_slot &&
                               (t->selector == "read:maxLength:" ||
                                t->selector == "write:maxLength:");
    // And a buffer a string or a data of the guest's is to fill, the same.
    const CallersBuffer* const to_fill =
        t->block || ret_slot ? nullptr : callersBuffer(t->selector, t->shape->args.size());

    // The host blocks among the arguments that are still in the caller's
    // frame. Each call has its own list, so a call made from inside this one
    // forgets its own blocks when it returns and leaves these; this one's are
    // forgotten when the function is left, by whichever way.
    ObjCBridge::NativeBlockScope native_block_scope;

    for (size_t i = 0; i < t->shape->args.size(); ++i) {
        const ArgType& a = t->shape->args[i];
        // A block standing in as an IMP is entered the way libobjc enters one:
        // the literal takes the place of self, self moves along to where the
        // block's own first declared parameter is, and _cmd is not passed at
        // all -- a block has nowhere to put it. Everything after that lines up
        // without moving, which is why the method's encoding describes both.
        if (t->imp_block && i < 2) {
            words.push_back(i == 0 ? t->imp_block : b->handleFor((void*)self_obj));
            continue;
        }
        if (!t->shape->arg_fields[i].empty()) {
            // By value, in consecutive core registers and then on the stack --
            // so it is narrowed into the guest's layout first and then read out
            // a word at a time, with nothing skipped in front of it: on iOS
            // even a struct holding a double is four-byte aligned, so it starts
            // wherever the previous argument left off.
            const std::vector<Field>& f = t->shape->arg_fields[i];
            std::vector<uint8_t> gbuf(a.guest_size + 4, 0);
            nativeStructToGuest(b->memory(), f, static_cast<const uint8_t*>(avalues[i]),
                                gbuf.data());
            for (uint32_t off = 0; off < a.guest_size; off += 4) {
                uint32_t w;
                memcpy(&w, gbuf.data() + off, 4);
                words.push_back(w);
            }
            continue;
        }
        if (a.is_selector) {
            // Established as a pointer before it is asked what it is called.
            // sel_getName is a load and a strlen, and an encoding that claims
            // a selector where the caller passed something else puts that
            // strlen on whatever was in the register: a guest went down
            // there while UIKit was tearing a view controller down, inside
            // object_cxxDestructFromClass, with nothing on the stack that
            // named the method. sel_isMapped is not the safe question either
            // -- see selectorNameIfMapped, which is.
            // The known caller that passes fewer arguments than the method
            // declares, rather than a guess about a broken encoding: libobjc
            // enters .cxx_destruct through a void(*)(id), so x1 still holds
            // whatever the last call left in it -- 0x103, once.
            // ARC's destructor does not read _cmd, so a zero is the whole
            // truth and there is nothing to report.
            if (t->cxx_structors && i == 1) {
                words.push_back(0);
                continue;
            }
            SEL s = *static_cast<SEL*>(avalues[i]);
            const char* name = s ? selectorNameIfMapped(s) : nullptr;
            if (s && !name) {
                static uint64_t bad = 0;
                if (++bad <= 20) {
                    // With the receiver's class, because the encoding is what
                    // is wrong here and the method it belongs to is the thing
                    // to go and look at.
                    NSLog(@"ios32: [%s %s] arg%zu is not a selector (%p); the "
                          @"guest is given none",
                          self_obj ? object_getClassName(self_obj) : "?",
                          t->selector.c_str(), i, (void*)s);
                }
            }
            words.push_back(name ? b->guestSelector(name) : 0);
            continue;
        }
        if (a.is_block) {
            // The block travelling back the way it came: argument zero of a
            // block's own invoke is the block, and what the guest is owed
            // there is its own literal.
            void* blk = *static_cast<void**>(avalues[i]);
            if (uint32_t own = guestBlockAddress(blk)) {
                words.push_back(own);
                continue;
            }
            // A guest block that went out through a send typed as an object
            // and comes back typed as a block. performSelector:onThread:
            // withObject:waitUntilDone: is the one: its argument is an id, so
            // the guest's copied block -- a word whose isa this side does not
            // know -- travelled as a stand-in, and the stand-in is not a
            // block. Block_copy of it read past the end of the object and
            // took the launcher down. The guest is owed the address the
            // stand-in carries, which is its own block.
            if (uint32_t word = blk ? b->swiftObjectOf(blk) : 0) {
                words.push_back(word);
                continue;
            }
            // A block of the host's, which the guest is meant to call. It
            // used to arrive as null -- and a guest compiled to read `invoke`
            // out of it read address zero. It gets a literal of its own whose
            // invoke is a trap; see guestBlockForNative.
            //
            // In this call's scope, and with no reference taken: the block is
            // the caller's unless the guest keeps it, and one still in the
            // caller's frame is the guest's to call until this call returns.
            // See ObjCBridge::NativeBlockScope.
            words.push_back(blk ? b->guestBlockForNative(blk, nativeBlockSignature(blk),
                                                         &native_block_scope)
                                : 0);
            // The signature is read from the block as it arrives; a copy of
            // a stack block, where one is made, keeps the same invoke and the
            // same descriptor, so the two agree.
            continue;
        }
        if (a.is_opaque) {
            words.push_back(b->handleFor(*static_cast<void**>(avalues[i])));
            continue;
        }
        if (a.is_pointer) {
            // A host pointer is not representable in the guest. A C string can
            // be copied across; anything else has no knowable length, so it
            // arrives as null rather than as a wild address.
            void* p = *static_cast<void**>(avalues[i]);
            if ((stream_bounce || (to_fill && !b->memory().holds(p))) && i == 2) {
                words.push_back(0);
                continue;
            }
            // Except a struct the callee reads and writes through it, whose
            // length the encoding does say: UIScrollView hands
            // -scrollViewWillEndDragging:withVelocity:targetContentOffset: a
            // CGPoint to move, and a paging guest read null and wrote
            // through it. A guest cell in the guest's layout carries it both
            // ways around the call; see the copy back after the guest returns.
            //
            // And an array parameter, which is a pointer whose length the
            // encoding says as well: `[4i]` is sixteen bytes of the caller's,
            // lent the same way whether or not the two sides lay them out
            // alike -- a host array is nowhere the guest can read otherwise.
            {
                std::vector<Field> fields;
                if (p && reinterpret_cast<uintptr_t>(p) >= 0x1000 && !b->memory().holds(p) &&
                    (pointeeStructFields(a, fields) || arrayArgumentFields(a, fields))) {
                    if (uint32_t cell = structOutSlot(*b, *t, i)) {
                        nativeStructToGuest(b->memory(), fields, static_cast<const uint8_t*>(p),
                                            b->memory().host(cell));
                        std::vector<uint8_t> lent;
                        if (a.is_array) {
                            const uint8_t* at = b->memory().host(cell);
                            lent.assign(at, at + guestStructSize(fields));
                        }
                        struct_bounces.push_back({i, words.size(), cell, fields, std::move(lent)});
                        words.push_back(cell);
                        continue;
                    }
                }
            }
            if (t->block && p && a.pointee_size && !b->memory().holds(p)) {
                // Except where the caller is going to read the answer back the
                // moment the call returns, which is what an out parameter on a
                // block is: `BOOL *stop` is how a guest ends an enumeration
                // early, and a null there is a fault rather than a lost
                // feature. A cell in guest memory carries the value both ways
                // around the call. Only a block gets this: a method may keep
                // the pointer it is handed and read it long afterwards, and a
                // copy that stopped being updated is worse than none.
                uint32_t cell = blockOutSlot(*b, *t, i);
                // And only where the word really is an address. A signature
                // that disagrees with the caller by one register does not
                // announce itself: what arrives is the *previous* argument's
                // value in the slot an out parameter was expected in, and
                // reading it is a fault in the host with the guest nowhere in
                // the report. Nothing legitimate lives in the first page, so
                // that is the line -- one compare against the whole class of
                // small integers arriving where a pointer was meant.
                if (cell && reinterpret_cast<uintptr_t>(p) >= 0x1000) {
                    b->memory().writeBytes(cell, p, a.pointee_size);
                    words.push_back(cell);
                    continue;
                }
            }
            // Except a pointer that still lies inside the guest window, which
            // is a word of the guest's own widened on the way out -- see the
            // '^' case in sendMessage, which is exactly `base + word`. Sending
            // it back as null loses a value the guest can only have got from
            // itself, and the legacy animation API is built on doing precisely
            // that: `context` goes into +beginAnimations:context: and comes
            // back out of animationDidStop:finished:context: for the guest to
            // compare against what it passed. A guest can hand it the view
            // being animated and make every arm of that callback such a
            // comparison -- so every arm was dead, and with them whatever the
            // animation's end was to set going.
            // Its distance from the base, which is not its low half: see
            // GuestMemory::holds.
            if (b->memory().holds(p)) {
                words.push_back(b->guestWordFor(p));
                continue;
            }
            // And a token the guest handed over, which went out as the object
            // it stands for (see the '^' argument in msgSend) and comes back
            // as the token, for the same comparisons.
            if (uint32_t token = b->existingHandleFor(p)) {
                words.push_back(token);
                continue;
            }
            words.push_back(p && a.is_cstring
                                ? b->guestCString(static_cast<const char*>(p))
                                : 0);
            continue;
        }
        if (a.is_float) {
            // Apple's armv7 convention passes floating point in the core
            // registers, so a value arriving in a v register has to be
            // repacked as plain words -- and a native double that the guest
            // knows as a CGFloat narrows to a single word on the way.
            if (a.native == &ffi_type_double && a.guest_size == 8) {
                double v = *static_cast<double*>(avalues[i]);
                uint64_t bits;
                memcpy(&bits, &v, 8);
                words.push_back(static_cast<uint32_t>(bits));
                words.push_back(static_cast<uint32_t>(bits >> 32));
            } else {
                float v = a.native == &ffi_type_double
                              ? static_cast<float>(*static_cast<double*>(avalues[i]))
                              : *static_cast<float*>(avalues[i]);
                uint32_t bits;
                memcpy(&bits, &v, 4);
                words.push_back(bits);
            }
        } else if (a.is_object) {
            void* obj = *static_cast<void**>(avalues[i]);
            words.push_back(b->handleFor(obj));
        } else if (a.guest_size == 8) {
            uint64_t v = *static_cast<uint64_t*>(avalues[i]);
            words.push_back(static_cast<uint32_t>(v));
            words.push_back(static_cast<uint32_t>(v >> 32));
        } else if (a.native == &ffi_type_sint64 || a.native == &ffi_type_uint64) {
            // NSInteger: 64 bits natively, 32 in the guest.
            words.push_back(static_cast<uint32_t>(*static_cast<uint64_t*>(avalues[i])));
        } else {
            words.push_back(*static_cast<uint32_t*>(avalues[i]));
        }
    }

    // -getCharacters:range: hands the callee a buffer to fill, and the buffer
    // is the *caller's* -- UIKit's stack, most often. A guest cannot write
    // there, so it is given one of its own and what it writes is copied back.
    //
    // By selector, rather than a rule about `^` arguments: the length is
    // not in the encoding, and here it is the range that comes after. Swift's
    // strings are NSStrings to UIKit, so this is on the path of every layout
    // that measures one: a Swift guest dies on it with a null buffer before a
    // window is ever on screen. See kCallersBuffers for the others.
    LentToFill lent_to_fill(b, to_fill, avalues, words);

    // -read:maxLength: and -write:maxLength: of a stream of the guest's,
    // which is how a framework moves bytes through one: CFNetwork reads an
    // upload's body out of the NSInputStream a guest set as HTTPBodyStream.
    // The buffer is the caller's and its length is the argument after it.
    //
    // It used to cross as what its encoding says, a char*, so the guest was
    // handed a copy of the caller's uninitialised buffer up to its first zero
    // -- a block of a few bytes -- and wrote up to maxLength into it. With
    // AFNetworking's AFMultipartBodyStream as an upload's body, the body went
    // over the guest's heap, over the stream itself among other things, and its
    // next -read:maxLength: found its own isa was multipart text. And none of
    // what it read reached the caller, whose buffer was never written.
    //
    // The guest is lent a block that long: filled from the caller's for a
    // write, copied back into it for a read, up to the count the guest
    // answers. Given back after the call either way.
    uint32_t stream_buf = 0, stream_len = 0;
    void* stream_dst = nullptr;
    if (stream_bounce && words.size() >= 4) {
        stream_dst = *static_cast<void**>(avalues[2]);
        stream_len = words[3];  // self, _cmd, buffer, length
        if (stream_dst && stream_len && stream_len < (1u << 26)) {
            stream_buf = b->libc().heap().alloc(stream_len);
            if (stream_buf) {
                if (t->selector[0] == 'w') {
                    memcpy(b->memory().host(stream_buf), stream_dst, stream_len);
                }
                words[2] = stream_buf;
            }
        }
    }
    struct StreamBlock {
        ObjCBridge* b;
        uint32_t addr;
        ~StreamBlock() { if (addr) b->libc().heap().free(addr); }
    } stream_block{b, stream_buf};

    // NSCoder's own primitive, which every other decode and encode is built
    // on: a type string and a pointer to the value. Both are the caller's --
    // -[NSCoder decodeObject] passes the address of a local of its own -- so
    // the guest was handed the type as a string it could read and the address
    // as null, and wrote the value it decoded to address zero. A coder of the
    // guest's, asked by the framework's -decodeObject, ends the launch that
    // way.
    //
    // The value crosses in a cell of the guest's: filled from the caller's
    // before an encode, read back into the caller's after a decode, and
    // converted on the way for what is wider here -- an object, a class, a
    // C string. Only the types that are one value; an array or a structure is
    // still handed a null, which is what it was handed before.
    GuestLoan loan(b);
    struct CoderValue {
        bool decode = false;
        char code = 0;
        void* dst = nullptr;
        uint32_t cell = 0;
    } coder;
    if (words.size() >= 4 && (t->selector == "decodeValueOfObjCType:at:" ||
                              t->selector == "decodeValueOfObjCType:at:size:" ||
                              t->selector == "encodeValueOfObjCType:at:")) {
        const char* type = *static_cast<const char**>(avalues[2]);
        void* at = *static_cast<void**>(avalues[3]);
        while (type && *type && strchr("rnNoORV", *type)) ++type;
        const char c = type ? *type : 0;
        const bool one = c && type[1] == 0 && strchr("cCBsSiIlLfqQd@#:*", c);
        if (one && at) {
            // One of this call's own: decoding an object decodes its values.
            const uint32_t cell = loan.take(16);
            if (cell) {
                coder.decode = t->selector[0] == 'd';
                coder.code = c;
                coder.dst = at;
                coder.cell = cell;
                if (!coder.decode) {
                    uint32_t w = 0;
                    switch (c) {
                        case '@':
                        case '#': w = b->handleFor(*static_cast<void**>(at)); break;
                        case ':': {
                            SEL sel = *static_cast<SEL*>(at);
                            w = sel ? b->guestSelector(sel_getName(sel)) : 0;
                            break;
                        }
                        case '*': {
                            const char* str = *static_cast<const char**>(at);
                            w = str ? b->guestCString(str) : 0;
                            break;
                        }
                        default: break;
                    }
                    if (strchr("@#:*", c)) b->memory().write<uint32_t>(cell, w);
                    else
                        memcpy(b->memory().host(cell), at,
                               strchr("qQd", c) ? 8 : strchr("sS", c) ? 2 : strchr("cCB", c) ? 1 : 4);
                }
                words[3] = cell;
            }
        }
    }

    // -getObjects:range: is the same bounce one type up: the buffer belongs
    // to the caller -- CFArray's stack, copying an array -- and what the
    // callee writes into it are its own addresses, which the caller will read
    // as `id`. The guest fills a buffer of its own and each word is translated
    // on the way back out, the way fast enumeration's items are. Swift keeps
    // this method in the category its array extension compiled to, so the
    // first callers arrived with the categories of the guest's libraries.
    uint32_t objs_buf = 0, objs_len = 0, keys_buf = 0;
    void** objs_dst = nullptr;
    void** keys_dst = nullptr;
    if (words.size() >= 5 && t->selector == "getObjects:range:") {
        objs_dst = *static_cast<void***>(avalues[2]);
        objs_len = words[4];  // self, _cmd, buffer, location, length
        if (objs_dst && objs_len && objs_len < (1u << 20)) {
            objs_buf = loan.take(objs_len * 4);
            if (objs_buf) words[2] = objs_buf;
        }
    }
    // The dictionary's half of the same thing, and the one that had no
    // bounce at all.
    //
    // CoreText validates a text attributes dictionary by emptying it into two
    // buffers of its own and hashing each key against the ones it knows. When
    // the dictionary is the guest's -- a bridged Swift dictionary is -- the
    // guest fills those buffers with its own 32-bit words and CoreText reads
    // them as host pointers, so the first thing it hashes is not an object.
    // The abort is inside __NSValidateCoreTextAttributes with nothing on the
    // stack that names the dictionary.
    //
    // How many is not in the arguments here: it is the receiver's own count,
    // which is a send back into the guest -- legal, because this is already a
    // native -> guest call with the turn in hand. The later spelling says it.
    const bool counted_pairs = words.size() >= 5 && t->selector == "getObjects:andKeys:count:";
    if (counted_pairs || (words.size() >= 4 && t->selector == "getObjects:andKeys:")) {
        objs_dst = *static_cast<void***>(avalues[2]);
        keys_dst = *static_cast<void***>(avalues[3]);
        id recv = *static_cast<id*>(avalues[0]);
        objs_len = counted_pairs ? words[4]
                   : recv        ? static_cast<uint32_t>([recv count])
                                 : 0;
        if (objs_len && objs_len < (1u << 20)) {
            objs_buf = objs_dst ? loan.take(objs_len * 4) : 0;
            keys_buf = keys_dst ? loan.take(objs_len * 4) : 0;
            if (objs_dst && objs_buf) words[2] = objs_buf;
            if (keys_dst && keys_buf) words[3] = keys_buf;
        } else {
            objs_len = 0;
        }
    }

    // Fast enumeration, which is two host pointers and a count: the state
    // struct and the buffer to put objects in both belong to the caller --
    // CoreFoundation's stack when a Swift dictionary is copied into an
    // NSDictionary. The guest is given a pair of its own, and what it fills in
    // is translated back: the objects it names are guest addresses and the
    // caller is going to read them as `id`.
    uint32_t fe_state = 0, fe_items = 0, fe_count = 0;
    void* fe_state_dst = nullptr;
    void** fe_items_dst = nullptr;
    if (words.size() >= 5 &&
        t->selector == "countByEnumeratingWithState:objects:count:") {
        fe_state_dst = *static_cast<void**>(avalues[2]);
        fe_items_dst = *static_cast<void***>(avalues[3]);
        fe_count = words[4];
        if (fe_state_dst && fe_items_dst && fe_count && fe_count < 4096) {
            fe_state = loan.take(32);
            fe_items = loan.take(fe_count * 4);
            if (fe_state && fe_items) {
                // The state travels in as the caller left it -- the guest
                // reads `state` to know where it got to -- but narrowed: every
                // field is a long, which is eight bytes there and four here.
                // Every field, not just the first. Swift keeps where it got
                // to in `extra`, and zeroing those between calls handed it an
                // index into a dictionary it had already moved past --
                // "attempting to access Dictionary elements using an invalid
                // Index", which is a fatalError and takes the guest with it.
                const unsigned long* src =
                    static_cast<const unsigned long*>(fe_state_dst);
                for (int i = 0; i < 8; ++i) {
                    b->memory().write<uint32_t>(fe_state + i * 4,
                                                static_cast<uint32_t>(src[i]));
                }
                // Except the two pointers, which the caller holds as this
                // side rewrote them: its own buffer and a word that never
                // moves. Narrowed, they are nothing the guest ever wrote, and
                // a guest that sets itemsPtr only when `state` is zero --
                // JSONKit's JKDictionary does -- left the narrowed one where it
                // was on the next call, so its keys were read back from there:
                // nil, and -addEntriesFromDictionary: raised "key cannot be
                // nil". What the guest left in them is put back.
                auto& saved = fastEnumerationSaved();
                auto it = std::find_if(saved.begin(), saved.end(), [&](const FastEnumerationSaved& e) {
                    return e.state == fe_state_dst;
                });
                if (src[0] == 0) {
                    if (it != saved.end()) saved.erase(it);
                } else if (it != saved.end() &&
                           src[1] == reinterpret_cast<unsigned long>(fe_items_dst)) {
                    b->memory().write<uint32_t>(
                        fe_state + 4, it->items == it->lent ? fe_items : it->items);
                    b->memory().write<uint32_t>(fe_state + 8, it->mutations);
                }
                words[2] = fe_state;
                words[3] = fe_items;
            } else {
                fe_state = fe_items = 0;
            }
        }
    }

    std::vector<uint32_t> core(words.begin(),
                               words.begin() + std::min<size_t>(4, words.size()));
    std::vector<uint32_t> stack(words.size() > 4 ? words.begin() + 4 : words.end(),
                                words.end());

    uint64_t raw = 0;
    std::string why;
    // A draw callback Core Animation makes on a thread that is not the main
    // one is that thread's own -display, and for the length of the guest's
    // method its UIKit sends are made where they are; see t_own_draw_callback.
    const OwnDrawCallbackScope own_draw(off_main && !t->block && !t->function &&
                                        drawCallbackSelector(t->selector.c_str()));
    if (!b->callGuest(t->guest_imp, core, stack, &raw, &why)) {
        // A run stopped by an exception on its way out to a handler further up
        // never gets here: callGuest answers that as the ordinary return an
        // unwind through this frame looks like from the outside. See the test
        // in it, and returnToGuest for where the exception then lands.
        // Once the session is over every callback is refused, and some of
        // them arrive on a timer. A guest's CoreMotion handler can keep coming a
        // hundred times a second for as long as the process lived, and each
        // refusal wrote a line -- so the log of whatever the person played next
        // was mostly the app before it saying it was not there. The first few
        // are the interesting ones; after that only the round numbers, which is
        // enough to see that something is still arriving and how fast.
        if (b->isDead()) {
            const uint64_t n = b->refusedAfterDeath();
            bool round = false;
            for (uint64_t p = 10; p <= n; p *= 10) if (n == p) round = true;
            if (n <= 3) {
                NSLog(@"ios32: guest %s FAILED: %s", t->selector.c_str(),
                      why.c_str());
            } else if (round) {
                NSLog(@"ios32: %llu callbacks refused since the session ended; "
                      @"the last was %s", n, t->selector.c_str());
            }
        } else {
            // And the same budget while it is alive. A failure that answers
            // immediately can be asked again immediately: an -init that failed
            // on a branch to address zero, in a loop that retried it, wrote 1.9
            // GB of the same line in four minutes and filled the disk. The
            // first two hundred, then the round numbers with the last one's
            // reason.
            const uint64_t n = b->failedWhileAlive();
            bool round = false;
            for (uint64_t p = 1000; p <= n; p *= 10) if (n == p) round = true;
            if (n <= 200) {
                NSLog(@"ios32: guest %s FAILED: %s", t->selector.c_str(), why.c_str());
            } else if (round) {
                NSLog(@"ios32: %llu guest callbacks have failed; the last was %s: %s", n,
                      t->selector.c_str(), why.c_str());
            }
            // A framework method a category took over, asked by the framework
            // and failed in the guest: answered by the framework's own, as a
            // declined one is. The category was written for an OS that did
            // not have the method yet and never asked it of anything but the
            // guest's own objects. An NSArray -firstObject written as [self
            // objectAtIndex:0] is asked by iOS 27's UIKit of empty arrays, and
            // every answer is a raise turned into nil; a launch can sit in that
            // for good.
            if (callDisplacedOnce(b, t, self_obj, cif, ret, avalues)) return;
            // A class method of the guest's asked before the guest can run at
            // all -- by a framework setting the class up while it is being
            // registered -- is answered by the class above it that the host
            // owns: what [super ...] would have said, rather than zero. Core
            // Animation asks a layer subclass's +defaultValueForKey: for every
            // property the first time it sees the class, and keeps the
            // answers; a layer class asked during its registration and answered
            // zero has every default nil from then on.
            if (why == "no interpreter context" && self_obj &&
                class_isMetaClass(object_getClass(self_obj))) {
                Class up = class_getSuperclass((Class)self_obj);
                while (up && b->isSynthesisedClass((const void*)up)) up = class_getSuperclass(up);
                const SEL sel = sel_registerName(t->selector.c_str());
                if (up && class_getClassMethod(up, sel)) {
                    void* imp = (void*)method_getImplementation(class_getClassMethod(up, sel));
                    if (imp && callDisplacedOnce(b, t, self_obj, cif, ret, avalues, imp)) return;
                }
            }
        }
        memset(ret, 0, ret_size);
        // Only where the caller is expecting an object, because that is the
        // only shape this can be written into. A guest class of the same
        // selector name with a different return is not the framework's method
        // and is not this function's business.
        if (t->shape->ret.is_object) {
            id stand_in = b->isDead()
                              ? substituteAfterDeath(t->selector.c_str(), self_obj)
                              : substituteForRefusedCallback(t->selector.c_str(),
                                                             self_obj);
            if (stand_in) *static_cast<id*>(ret) = stand_in;
        }
        return;
    }
    if (fe_state) {
        unsigned long* dst = static_cast<unsigned long*>(fe_state_dst);
        for (int i = 0; i < 8; ++i) {
            dst[i] = b->memory().read<uint32_t>(fe_state + i * 4);
        }
        {
            auto& saved = fastEnumerationSaved();
            auto it = std::find_if(saved.begin(), saved.end(), [&](const FastEnumerationSaved& e) {
                return e.state == fe_state_dst;
            });
            if (it == saved.end()) {
                if (saved.size() >= 16) saved.erase(saved.begin());
                saved.push_back({fe_state_dst, 0, 0, 0});
                it = saved.end() - 1;
            }
            it->items = b->memory().read<uint32_t>(fe_state + 4);
            it->mutations = b->memory().read<uint32_t>(fe_state + 8);
            it->lent = fe_items;
        }
        const uint32_t n =
            static_cast<uint32_t>(raw) < fe_count ? static_cast<uint32_t>(raw) : fe_count;
        const uint32_t named = b->memory().read<uint32_t>(fe_state + 4);
        for (uint32_t i = 0; i < n; ++i) {
            // Whatever the guest pointed itemsPtr at -- its own buffer as
            // often as the one it was handed.
            const uint32_t at = (named ? named : fe_items) + i * 4;
            id item = (id)b->objectFor(b->memory().read<uint32_t>(at));
            // Kept, the way the handle table keeps what it hands out: the
            // caller pools and releases what it enumerates, and the guest's
            // own bookkeeping neither sees that nor survives it -- the pool
            // popped cells the guest had already recycled into closure
            // contexts. A reference this side owns turns that into a leak the
            // size of a config dictionary.
            if (item && b->messageable(item)) [item retain];
            fe_items_dst[i] = item;
        }
        dst[1] = reinterpret_cast<unsigned long>(fe_items_dst);
        // A mutations pointer the caller can read without faulting. Nothing
        // here changes under it, so a word that never moves is the truth.
        static unsigned long never_mutates = 0;
        dst[2] = reinterpret_cast<unsigned long>(&never_mutates);
    }
    if (objs_buf || keys_buf) {
        auto fill = [&](uint32_t from, void** into) {
            if (!from || !into) return;
            for (uint32_t i = 0; i < objs_len; ++i) {
                id item =
                    (id)b->objectFor(b->memory().read<uint32_t>(from + i * 4));
                // Kept for the same reason fast enumeration's items are; see
                // there. And only something the host can hold: what fills
                // one of these goes to whoever asked for it, and the first
                // thing they do with it is ask it what it is.
                if (item && !b->messageable(item)) item = nil;
                if (item) [item retain];
                into[i] = item;
            }
        };
        fill(objs_buf, objs_dst);
        fill(keys_buf, keys_dst);
    }
    if (coder.decode && coder.cell) {
        const uint32_t w = b->memory().read<uint32_t>(coder.cell);
        switch (coder.code) {
            case '@':
            case '#': {
                id v = (id)b->objectFor(w);
                if (v && !b->messageable(v)) v = nil;
                *static_cast<id*>(coder.dst) = v;
                break;
            }
            case ':':
                *static_cast<SEL*>(coder.dst) =
                    w && b->memory().isMapped(w)
                        ? sel_registerName(reinterpret_cast<const char*>(b->memory().host(w)))
                        : nullptr;
                break;
            case '*':
                // The guest's own bytes, which it keeps for as long as the
                // coder does -- the same lifetime the framework promises.
                *static_cast<const char**>(coder.dst) =
                    w && b->memory().isMapped(w)
                        ? reinterpret_cast<const char*>(b->memory().host(w))
                        : nullptr;
                break;
            default:
                memcpy(coder.dst, b->memory().host(coder.cell),
                       strchr("qQd", coder.code)   ? 8
                       : strchr("sS", coder.code)  ? 2
                       : strchr("cCB", coder.code) ? 1
                                                   : 4);
                break;
        }
    }
    if (stream_buf && t->selector[0] == 'r') {
        // NSInteger: the count read, or -1 for an error and 0 for the end.
        const int32_t got = static_cast<int32_t>(raw);
        if (got > 0) {
            memcpy(stream_dst, b->memory().host(stream_buf),
                   std::min<uint32_t>(static_cast<uint32_t>(got), stream_len));
        }
    }
    lent_to_fill.giveBack();
#if TARGET_OS_IPHONE
    // A -drawRect: that wrote into its context's bytes has them drawn into the
    // context now, while it is still the current one; see
    // CgBridge::flushViewBytes. And a layer delegate's -drawLayer:inContext:,
    // whose context is its second argument rather than the current one, and
    // which is also given the bytes of the view its layer belongs to: a guest
    // that keeps its first -drawRect: context, writes every frame into its
    // bytes and asks a sublayer to display had nothing reach the screen.
    if (t->selector == "drawRect:") {
        b->cg().flushViewBytes((void*)UIGraphicsGetCurrentContext(),
                               (__bridge void*)self_obj);
    } else if (t->selector == "drawLayer:inContext:" && t->shape->args.size() >= 4 &&
               avalues[2] && avalues[3]) {
        void* layer = *static_cast<void**>(avalues[2]);
        void* ctx = *static_cast<void**>(avalues[3]);
        b->cg().flushViewBytes(ctx, layer);
        b->cg().flushLayerBytes(layer, ctx);
    }
#endif
    // A controller the guest only allocated: UIKit asks it, and turns its view
    // for no answer. The framework and this side's own askers are told no for
    // any way but upright, as they are by a controller that refuses. The
    // guest's own sends do not come through here. See only_allocated_.
    if (!t->block && !t->function && words.size() > 2 && words[2] != 1 /* portrait */ &&
        (raw & 0xff) && t->selector == "shouldAutorotateToInterfaceOrientation:" &&
        b->onlyAllocated((const void*)self_obj)) {
        raw = 0;
        static uint32_t said = 0;
        if (++said <= 4) {
            NSLog(@"ios32: %s accepts orientation %u and was never initialised, and UIKit "
                  @"turned no such controller: the answer is no",
                  object_getClassName(self_obj), words[2]);
        }
    }
    // The same budget as the line that opened this call, so a return never
    // appears without its call or a call without its return.
    if (say) {
        NSLog(@"ios32: <- guest %s = %#llx", t->selector.c_str(),
              (unsigned long long)raw);
    }

    // A struct the guest was lent a cell for, back in this side's layout --
    // unless an arm above gave the guest something else in its place. Fast
    // enumeration's state is a struct pointer too, and its arm fills the
    // caller's state itself; the cell the guest never saw was copied over that
    // afterwards, so mutationsPtr came back null and CoreFoundation's
    // -getObjects:andKeys:count: read through it (a guest's MOBFJDictionary,
    // copied by -initWithDictionary:).
    for (const StructBounce& sb : struct_bounces) {
        if (sb.word >= words.size() || words[sb.word] != sb.cell) continue;
        // An array the guest only read is not written over its caller's.
        if (!sb.lent.empty() &&
            memcmp(sb.lent.data(), b->memory().host(sb.cell), sb.lent.size()) == 0)
            continue;
        void* p = *static_cast<void**>(avalues[sb.arg]);
        guestStructToNative(sb.fields, b->memory().host(sb.cell), static_cast<uint8_t*>(p));
    }
    // Whatever the guest wrote into an out parameter, back where the caller
    // will look for it. This is the half of the bounce that makes it one.
    for (size_t i = 0; t->block && i < t->shape->args.size(); ++i) {
        const ArgType& a = t->shape->args[i];
        if (!a.is_pointer || !a.pointee_size) continue;
        void* p = *static_cast<void**>(avalues[i]);
        // The same line as on the way in: a word in the first page is the
        // previous argument read one register early, not an address, and the
        // way in already declined to lend it a cell -- but blockOutSlot hands
        // the slot's cell back regardless, and the copy here went to 0x17.
        if (reinterpret_cast<uintptr_t>(p) < 0x1000 || b->memory().holds(p)) continue;
        uint32_t cell = p ? blockOutSlot(*b, *t, i) : 0;
        if (cell) memcpy(p, b->memory().host(cell), a.pointee_size);
    }

    if (!t->shape->ret_fields.empty()) {
        // Out of the buffer the guest was given, or out of r0 when the struct
        // was small enough to travel in it, and widened to the layout the
        // native caller is expecting to read.
        std::vector<uint8_t> gbuf(t->shape->ret.guest_size + 8, 0);
        if (ret_slot) {
            memcpy(gbuf.data(), b->memory().host(ret_slot), t->shape->ret.guest_size);
        } else {
            memcpy(gbuf.data(), &raw, std::min<size_t>(t->shape->ret.guest_size, 8));
        }
        memset(ret, 0, ret_size);
        guestStructToNative(t->shape->ret_fields, gbuf.data(), static_cast<uint8_t*>(ret));
    } else if (t->shape->ret.native == &ffi_type_void) {
        // nothing to write
    } else if (t->shape->ret.is_float) {
        if (t->shape->ret.native == &ffi_type_double && t->shape->ret.guest_size == 8) {
            double v;
            memcpy(&v, &raw, 8);
            *static_cast<double*>(ret) = v;
        } else {
            float v;
            uint32_t bits = static_cast<uint32_t>(raw);
            memcpy(&v, &bits, 4);
            // A CGFloat return has to widen back out for the native caller.
            if (t->shape->ret.native == &ffi_type_double) *static_cast<double*>(ret) = v;
            else *static_cast<float*>(ret) = v;
        }
    } else if (t->shape->ret.is_block) {
        *static_cast<void**>(ret) =
            b->blockFor(static_cast<uint32_t>(raw), nullptr);
    } else if (t->shape->ret.is_object || t->shape->ret.is_opaque) {
        // A word the guest cannot have meant as an object, said where it
        // happens. Below the first page there is nothing to be one -- see
        // objectFor, which now answers nil -- and a method that returns one
        // has either been reached with the wrong signature or has read a
        // capture that came out wrong. A run that ends in
        // swift_dynamicCastClass on the word 1, one instruction after a class
        // method returned, does not say which of the two it was.
        if (t->shape->ret.is_object && static_cast<uint32_t>(raw) &&
            static_cast<uint32_t>(raw) < 0x1000) {
            static uint32_t small = 0;
            if (++small <= 20) {
                NSLog(@"ios32: guest %s answered %#x, which is no object; the "
                      @"caller is given nil",
                      t->selector.c_str(), static_cast<uint32_t>(raw));
            }
        }
        *static_cast<void**>(ret) = b->objectFor(static_cast<uint32_t>(raw));
        // A block answered as an id goes out as its native wrapper, the way
        // an argument does; the raw literal is no object to the caller.
        if (t->shape->ret.is_object && static_cast<uint32_t>(raw) &&
            b->isGuestBlockLiteral(static_cast<uint32_t>(raw))) {
            if (void* w = b->blockFor(static_cast<uint32_t>(raw), t->selector.c_str()))
                *static_cast<void**>(ret) = w;
        }
        if (t->returns_owned) b->guestHandedOverReference(static_cast<uint32_t>(raw));
    } else if (t->shape->ret.is_pointer) {
        // A pointer the guest answers with is a word of its own: an offset
        // into the window, which the caller on this side is about to read
        // through. Widened as a number it is an address below the window
        // that nothing is mapped at -- a guest's NSData subclass whose
        // -bytes answers its own buffer had Foundation's -getBytes:length:
        // memmove from the bare word, and the launcher died of a fault
        // "outside the guest". So the rule the arguments already travel by,
        // in msgSend's '^' case: the window's base plus the word, null for
        // null, and for a token or one of the image's constant objects the
        // object it stands for -- a `void *` is how a CFTypeRef is spelled.
        // Handed back to the guest, each of the three is the word it was;
        // see the pointer arguments above. A word that is mapped nowhere
        // still becomes base + word: read, it faults inside the window and
        // is reported as the guest's address, which is what it is.
        const uint32_t g = static_cast<uint32_t>(raw);
        void* p = g ? static_cast<void*>(b->memory().host(g)) : nullptr;
        if (g && (ObjCBridge::isHandle(g) || b->isImageLiteral(g))) {
            if (void* o = b->objectFor(g)) p = o;
        }
        *static_cast<void**>(ret) = p;
    } else if (t->shape->ret.is_selector) {
        // And a SEL is the address of its name in the guest's image, which
        // this side's runtime knows by registering the name: as the ':'
        // argument of a guest's send does. Bounded by the mapping it starts
        // in; a word that is no name of the guest's is no selector.
        const uint32_t g = static_cast<uint32_t>(raw);
        SEL s = nullptr;
        const uint32_t end = g ? b->memory().regionEnd(g) : 0;
        if (end > g) {
            const char* name = reinterpret_cast<const char*>(b->memory().host(g));
            const size_t room = std::min<size_t>(end - g, 4096);
            const size_t n = strnlen(name, room);
            if (n && n < room) s = sel_registerName(name);
        }
        *static_cast<SEL*>(ret) = s;
    } else if (t->shape->ret.is_bool) {
        // A BOOL the caller on this side reads as a bool: YES for any byte
        // that is not zero, as the guest's callers read it, and written as
        // the 1 a bool can hold. The guest's word went out as it was, and a
        // method that answers `orientation & supported` answered 2 -- which
        // `if (!accepts)` on this side read as a refusal. A `c` is not
        // touched; see guestBoolAsThisSides.
        *static_cast<uint64_t*>(ret) = guestBoolAsThisSides(raw);
    } else if (t->shape->ret.native == &ffi_type_sint64) {
        *static_cast<int64_t*>(ret) =
            t->shape->ret.guest_size == 8
                ? static_cast<int64_t>(raw)
                : static_cast<int64_t>(static_cast<int32_t>(raw));
    } else if (t->shape->ret.native == &ffi_type_uint64) {
        *static_cast<uint64_t*>(ret) =
            t->shape->ret.guest_size == 8 ? raw : static_cast<uint32_t>(raw);
    } else {
        *static_cast<uint64_t*>(ret) = static_cast<uint32_t>(raw);
    }
}

// The native -> guest boundary, and the last frame an Objective-C exception
// raised under a guest callback can be caught in.
//
// Below here are the guest's own frames -- recompiled C and interpreter state,
// neither of which has a handler or ever could -- and below those is a libffi
// closure. An exception that reaches this frame has therefore passed every
// @try the bridge has and everything the guest might have had, and above it is
// the framework that made the call and then the top of the process: the run
// ends in std::terminate.
//
// Fatal, and deliberately not the same answer the send path gives. There a
// raise is the guest asking a framework for something it will not do -- a nil
// dictionary key out of Scoreloop's error path is the standing example -- the
// send fails, the callback stops, and the app carries on; making those fatal
// would end sessions that work today. Here the raise has already gone past
// that catch, and past whatever the guest itself was doing, and there is
// nothing left for it to mean but the end of the app. So the session is told
// it has died and the launcher takes it away, which is the one difference
// between this and the phone the app was written for.
//
