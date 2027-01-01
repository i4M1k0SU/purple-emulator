// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 9 of 9: performs, then the send itself and its answer handed back.
    // Once per call site, and never again from that site.
    //
    // This was said every time, and a perform is not a rare shape: Unity polls
    // +[GCController controllers] through one, so a Unity guest printed a
    // PERFORM line sixty times a second for the length of the session. NSLog on
    // a phone writes to the unified log *and* to stderr and takes a lock to do
    // it; the device log for one short session was 8 MB, most of it this line.
    // Nor was the line the whole of the cost -- everything above it is, a
    // std::string built per call and a messageable() per object argument, and
    // messageable() is the isRegisteredClass the same log reports 3.2 million
    // calls of.
    //
    // What the line is read for is which selector a site performs and what it
    // was handed the first time, and the return address is what leads back to
    // the code that asked -- so one line per site keeps all of that and the
    // repeats say nothing new. Bounded as well as deduplicated: a guest that
    // performs from a thousand sites is not a guest whose log should be a
    // thousand lines long.
    //
    // Guarded by a mutex of its own rather than leaning on the bridge section,
    // because a perform can arrive on a framework's thread; see the same
    // pattern at the not-an-object trace above.
    // A send that starts a thread on one of the guest's methods names that
    // method as a thread's body; see noteThreadBody. The selector argument is
    // the one typed as a SEL, wherever the send puts it.
    if ((cs.more & CachedSel::kLateCase) &&
        (sel_name[0] == 'd' || sel_name[0] == 'p' || sel_name[0] == 'i') &&
        (strcmp(sel_name, "detachNewThreadSelector:toTarget:withObject:") == 0 ||
         strcmp(sel_name, "performSelectorInBackground:withObject:") == 0 ||
         strcmp(sel_name, "initWithTarget:selector:object:") == 0 ||
         strncmp(sel_name, "performSelector:onThread:", 25) == 0)) {
        for (size_t i = 2; i < types.size(); ++i) {
            if (types[i].is_selector && storage[i]) {
                noteThreadBody(sel_getName((SEL)reinterpret_cast<void*>(storage[i])));
                break;
            }
        }
    }
    if (cs.more & CachedSel::kStartsAThread) noteAStartByAThread(receiver, sel_name, storage);
    bool say_perform = false;
    if ((cs.more & CachedSel::kLateCase) &&
        strncmp(sel_name, "performSelector", 15) == 0) {
        // The session's call sites, not the process's; see
        // resetTrampolineTrace.
        std::lock_guard<std::mutex> held(trampolineSaidLock());
        std::set<uint32_t>& said = performSaid();
        say_perform = said.size() < 200 && said.insert(cpu.lr() & ~1u).second;
    }
    if (say_perform) {
        // Only asked of a pointer this side has already vouched for: a token
        // resolves to an object the table retains, and a guest-window address
        // is checked for a host isa first. Anything else is named as what it
        // is rather than messaged to find out.
        auto describeArg = [&](const void* p) -> std::string {
            if (!p) return "nil";
            char buf[128];
            if (!messageable(p)) {
                snprintf(buf, sizeof buf, "%p NOT-AN-OBJECT", p);
                return buf;
            }
            snprintf(buf, sizeof buf, "%p %s", p,
                     object_getClassName((id)const_cast<void*>(p)));
            return buf;
        };
        std::string line;
        for (size_t i = 2; i < types.size(); ++i) {
            char buf[192];
            const void* p = reinterpret_cast<const void*>(storage[i]);
            if (types[i].is_object || types[i].is_opaque) {
                snprintf(buf, sizeof buf, " arg%zu=%s", i,
                         describeArg(p).c_str());
            } else if (types[i].is_selector) {
                snprintf(buf, sizeof buf, " arg%zu=SEL(%s)", i,
                         p ? sel_getName((SEL)const_cast<void*>(p)) : "nil");
            } else {
                snprintf(buf, sizeof buf, " arg%zu=%#llx", i,
                         (unsigned long long)storage[i]);
            }
            line += buf;
        }
        // The raw guest words too: what the guest passed and what it resolved
        // to are different questions, and only the pair says which side lost
        // the object.
        NSLog(@"ios32: PERFORM [%s %s]%s (raw r2=%#x r3=%#x, from %#x, main=%d)",
              object_getClassName(receiver), sel_name, line.c_str(), cpu.r[2],
              cpu.r[3], cpu.lr() & ~1u, (int)[NSThread isMainThread]);
    }

    // A perform onto a thread that has ended, or onto any thread but this one
    // and the main one once the session is closing. A guest's
    // -applicationWillTerminate: may perform its shutdown on its game thread
    // and wait for it; that thread is a guest thread the teardown has already
    // stopped, and Foundation read the pthread behind it to ask its quality of
    // service -- a fault in pthread_get_qos_class_np, and the launcher with it.
    // A perform that cannot run is answered as one that ran and did nothing:
    // there is no thread left to do it, and waiting for one is what closing
    // must not do.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && storage.size() > 3 &&
        strncmp(sel_name, "performSelector:onThread:", 25) == 0) {
        id target = (id)reinterpret_cast<void*>(storage[3]);
        if (target && messageable(target) &&
            classDescendsFrom(nativeClassOf(target), [NSThread class]) &&
            target != [NSThread currentThread] && target != [NSThread mainThread] &&
            (going_away_.load(std::memory_order_relaxed) || ((NSThread*)target).isFinished)) {
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: [%s %s] onto a thread that %s; not performed",
                      object_getClassName(receiver), sel_name,
                      ((NSThread*)target).isFinished ? "has ended" : "the closing session has stopped");
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
    }
    // A perform the main thread waits for, onto a thread of the guest's own:
    // queued without waiting, and waited for here instead, running the UI
    // sends that thread hands to the main one while it waits.
    //
    // Foundation's own wait parks the main thread on a condition, and nothing
    // queued for it runs until the perform is over. A worker of this era makes
    // its UI calls from its own thread; here each one is remade on the main
    // thread -- see runOnMainThread -- and so waits for a thread that is
    // waiting for it. The iDC runtime starts its MIDlet with
    // -performSelector:@selector(startApp) onThread:... waitUntilDone:YES, and
    // -startApp's first -subviews waited the full ten seconds before it was
    // made on the worker after all; every UI send after it did the same, and
    // the launch never finished.
    if ((cs.more & CachedSel::kLateCase) &&
        embedded_ && !super && !stret && storage.size() > 5 &&
        strcmp(sel_name, "performSelector:onThread:withObject:waitUntilDone:") == 0 &&
        [NSThread isMainThread] && (storage[5] & 0xFF) != 0) {
        id thread = (id)reinterpret_cast<void*>(storage[3]);
        SEL wanted = (SEL)reinterpret_cast<void*>(storage[2]);
        if (wanted && thread && messageable(thread) &&
            classDescendsFrom(nativeClassOf(thread), [NSThread class]) &&
            thread != [NSThread mainThread] && !((NSThread*)thread).isFinished) {
            Ios32ThreadPerform* job = [[Ios32ThreadPerform alloc] init];
            job->target_ = [(id)receiver retain];
            job->sel_ = wanted;
            job->arg_ = [(id)reinterpret_cast<void*>(storage[4]) retain];
            job->done_ = dispatch_semaphore_create(0);
            dispatch_semaphore_t done = job->done_;
            dispatch_retain(done);
            [job performSelector:@selector(ios32_run)
                        onThread:(NSThread*)thread
                      withObject:nil
                   waitUntilDone:NO];
            [job release];
            static std::atomic<bool> said{false};
            if (!said.exchange(true)) {
                NSLog(@"ios32: [%s %s] waits on the main thread with that thread's UI "
                      @"sends still answered",
                      object_getClassName(receiver), sel_name);
            }
            const LentTurn lent = lendGuestTurn();
            NSDate* began = [NSDate date];
            while (dispatch_semaphore_wait(
                       done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_MSEC)) != 0) {
                runPendingMainHops();
                // A thread that ends with the perform still queued never runs
                // it, and Foundation's own wait would then be for ever too.
                if (((NSThread*)thread).isFinished ||
                    going_away_.load(std::memory_order_relaxed))
                    break;
                // Nor one whose run loop is not turning. A renderer thread may
                // never take the perform a -viewDidMoveToWindow: waits for, and
                // the main thread would sit here for good. Half a minute is far
                // past any wait a launch makes; past it the main thread goes on
                // and the perform, still queued, runs when it can.
                if (-[began timeIntervalSinceNow] > 30.0) {
                    NSLog(@"ios32: [%s %s] waited 30 s for its thread to take the perform; "
                          @"the main thread goes on without it",
                          object_getClassName(receiver), sel_getName(wanted));
                    break;
                }
            }
            regainGuestTurn(lent);
            dispatch_release(done);
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
    }

    // And a perform for later asked for on the way out: onto the main thread
    // without waiting, or after a delay. On a device it never runs -- the
    // process ends when -applicationWillTerminate: returns -- and here it ran
    // after the teardown, on a session that no longer exists. A guest's
    // -applicationWillTerminate: can perform its shutdown that way, and the
    // autorelease pool the perform ran in released a dictionary that was
    // already gone, which ended the launcher in ___forwarding___. Answered as
    // one that was queued, which is all the guest could have seen.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && going_away_.load(std::memory_order_relaxed)) {
        const bool for_later =
            (strncmp(sel_name, "performSelectorOnMainThread:withObject:waitUntilDone:", 53) == 0 &&
             storage.size() > 4 && (storage[4] & 0xFF) == 0) ||
            strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0;
        if (for_later) {
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: [%s %s] asked for on the way out; it would run after the "
                      @"session, so it was not queued",
                      object_getClassName(receiver), sel_name);
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
    }

    // And a perform for later of a selector the receiver does not answer,
    // when the receiver is wholly the host's. Nothing of the guest's is on the
    // stack when it comes due -- a run loop timer or the main queue sends it --
    // so the raise it ends in is caught by nothing and ends the launcher. A
    // guest's quit button can perform -terminate: on the UIApplication after a
    // delay. Not queued, and said; the guest sees a perform that was queued
    // and never ran, which it has no way to tell from one that ran. A class
    // of the guest's own is left alone: it may answer through its resolver or
    // its forwarding.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && types.size() >= 3 && types[2].is_selector &&
        (strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0 ||
         strncmp(sel_name, "performSelectorOnMainThread:withObject:waitUntilDone:", 53) == 0 ||
         strncmp(sel_name, "performSelector:onThread:withObject:waitUntilDone:", 50) == 0 ||
         strncmp(sel_name, "performSelectorInBackground:withObject:", 39) == 0)) {
        SEL wanted = (SEL)reinterpret_cast<void*>(storage[2]);
        bool guests = false;
        for (Class c = object_getClass(receiver); c && !guests; c = class_getSuperclass(c))
            guests = isSynthesisedClass((const void*)c);
        if (wanted && !guests && ![(id)receiver respondsToSelector:wanted]) {
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 4) {
                NSLog(@"ios32: [%s %s] asks for -%s, which it does not answer; the "
                      @"raise would come from a run loop with nothing to catch it, "
                      @"so it was not queued",
                      object_getClassName(receiver), sel_name, sel_getName(wanted));
            }
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
    }
    // The call as libffi was told of it when the shape was read. libffi
    // reads the cif and does not write it; the shape is shared, and outlives
    // the send.
    //
    // A send with a list of objects after its declared arguments is laid out
    // for its own length, and as the variadic call it is: on arm64 the list goes
    // on the stack wherever the declared arguments go. See nilTerminatedName.
    // The dialogues' titles and the collections' members among them where the
    // send is to super, which the arms that build those leave to this one: an
    // alert view of the guest's own hands its titles on from its initialiser.
    std::vector<uint64_t> listed;
    std::vector<ffi_type*> listed_types;
    ffi_cif listed_cif;
    const bool has_list = ((cs.more & CachedSel::kNilTerminated) ||
                           (super && (cs.flags & (CachedSel::kVariadicButtons | CachedSel::kVariadicCollection)))) &&
                          m && !stret &&
                          types.size() > 2 && !shape.ffi_types.empty() &&
                          (strcmp(sel_name, "apply:") != 0 ||
                           [(id)receiver isKindOfClass:objc_getClass("CIFilter")]);
    if (has_list) {
        // The guest's own list, on from where the declared arguments stopped,
        // unless the last of those was already its end.
        while (storage.back() && listed.size() < 512) {
            const uint32_t w = nextWord();
            if (!w) break;
            id obj = (id)objectOrBlockFor(w);
            if (!obj) break;
            if (!messageable(obj)) {
                NSLog(@"ios32: %#x is not an object and ends the list handed to %s", w, sel_name);
                break;
            }
            listed.push_back(reinterpret_cast<uint64_t>(obj));
        }
        listed.push_back(0);
        listed_types = shape.ffi_types;
        listed_types.resize(types.size() + listed.size(), &ffi_type_pointer);
        for (uint64_t& w : listed) values.push_back(&w);
        if (ffi_prep_cif_var(&listed_cif, FFI_DEFAULT_ABI, static_cast<unsigned>(types.size()),
                             static_cast<unsigned>(listed_types.size()), shape.cif.rtype,
                             listed_types.data()) != FFI_OK) {
            result.error = std::string("ffi_prep_cif_var failed for ") + sel_name;
            return result;
        }
    }
    ffi_cif& cif = has_list ? listed_cif : const_cast<ffi_cif&>(shape.cif);

    // The IMP is called directly rather than going through objc_msgSend again:
    // the lookup already happened, and this keeps the call shape explicit. A
    // super send has no alternative: objc_msgSend would begin its search at the
    // receiver's own class and land straight back in the override that sent it.
    //
    // A selector that only a signature could describe has no implementation to
    // call, and objc_msgSend is the whole point there: the miss is what starts
    // the forwarding the proxy exists to do.
    IMP imp = m ? method_getImplementation(m) : (IMP)objc_msgSend;
    // libffi stores a narrow return widened to a whole register, and a struct
    // return as itself, so the buffer has to satisfy whichever is larger. The
    // size is only known once ffi_prep_cif has laid the struct out.
    SendVec<uint8_t, 48> ret_buf(
        std::max<size_t>(cif.rtype->size, sizeof(ffi_arg)) + 8, 0);
    // The eight spare bytes are a canary, and they are here for a class of
    // bug this process has no other way to see.
    //
    // A struct return larger than the registers is written by the callee
    // through a hidden pointer -- ret_buf -- and the callee writes as many
    // bytes as *its* declaration says, not as many as the cif here says. So a
    // return type this side gets too small does not fail; it writes past the
    // buffer into whatever the allocator put next, and the crash arrives
    // later, somewhere else, in a framework's own object. Host crashes of that
    // shape -- an isa that fails pointer authentication, in SwiftUI's text
    // cache and in a UIKit block's destroy helper -- named no suspect.
    //
    // Eight bytes and one comparison per send. The overflow is contiguous
    // from the start of the struct, so anything that runs past rtype->size at
    // all lands on these.
    static constexpr uint64_t kReturnCanary = 0xA5C1'ADE5'A5C1'ADE5ull;
    memcpy(ret_buf.data() + ret_buf.size() - 8, &kReturnCanary, 8);
    auto returnFitted = [&] {
        uint64_t seen = 0;
        memcpy(&seen, ret_buf.data() + ret_buf.size() - 8, 8);
        if (seen == kReturnCanary) return;
        memcpy(ret_buf.data() + ret_buf.size() - 8, &kReturnCanary, 8);
        static uint64_t overflowed = 0;
        if (++overflowed <= 20) {
            NSLog(@"ios32: -[%s %s] wrote past the %u bytes this side said its "
                  @"return is; the process's memory is damaged from here. It "
                  @"was given %u argument types",
                  class_getName(object_getClass(receiver)), sel_name,
                  (unsigned)cif.rtype->size,
                  (unsigned)types.size());
        }
    };
    // A send the guest will sit inside until another thread acts, which is the
    // one shape of native call that must not be made holding the turn: the
    // thread that would end the wait reaches the trampoline, fails to get the
    // turn for two seconds, and is declined. Lent rather than handed over
    // because the wait is Foundation's, on a condition no import trap of ours
    // is ever reached from. See lendGuestTurn.
    //
    // waitUntilDone:NO is unaffected: the send queues the perform and returns,
    // and the far thread takes the turn when it gets one the ordinary way.
    // +[NSThread exit] does not return, and a guest thread that never returns
    // takes everything it is holding with it.
    //
    // A guest runs a method from +detachNewThreadSelector:toTarget:withObject:
    // and ends it with +[NSThread exit], which is how a detached thread was
    // finished in 2012. The call terminates the thread where it stands: the
    // trampoline that took the guest turn on the way in never drops it, and --
    // the part that actually deadlocks the app -- the bridge's own recursive
    // mutex is never unlocked either. A mutex whose owner has gone cannot be
    // unlocked by anyone else, so every context afterwards blocks re-acquiring
    // it inside takeGuestTurn. The sample is unambiguous: two threads waiting
    // there, nobody running the guest.
    //
    // Ended the way _pthread_exit is ended, which is the same call by another
    // name: the pc goes to the address the start routine's own `bx lr` would
    // have reached, the thread stops with StopReason::Returned, and the pump
    // retires it exactly as it retires one that ran off its own end. The
    // trampoline unwinds on the way out, so the lock is released and the turn
    // is given back.
    //
    // Simply returning was tried first and is wrong: the guest's thread body
    // does not expect the call to come back, and goes straight into a loop of
    // bridge calls that never returns.
    // -[UIApplication keyWindow], answered with the guest's own window.
    //
    // It is deprecated, and unlike the twenty-five other deprecated calls this
    // corpus makes, it does not merely still work -- it answers nil. UIKit
    // stopped tracking a key window per application when it started tracking
    // one per scene, and a guest that never joined a scene has none by that
    // reckoning.
    //
    // A guest can turn on it. One that puts its scene manager back on screen
    // with
    //   [[[UIApplication sharedApplication] keyWindow] addSubview:manager]
    // sends a message to nil there: the manager is left with no
    // superview at all. Its own -update then guards the whole frame on
    //   if ([self superview]) [self render]
    // -- and -render is what flushes the sprite batch and presents the
    // renderbuffer -- so the guest went on running its scene at sixty frames a
    // second with a black screen and no GL call in sight.
    //
    // Answered with the window the bridge adopted when the guest made it key,
    // which is the window the guest means. The launcher's own is never handed
    // over: a guest that added its views to that would be drawing into the app
    // list.
    if ((cs.more & CachedSel::kLateCase) &&
        strcmp(sel_name, "keyWindow") == 0 && receiver &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIApplication")) &&
        !guest_windows_.empty()) {
        // See guestKeyWindow: the last one made key that the guest has not
        // let go of.
        void* key = guestKeyWindow();
        cpu.r[0] = handleFor(key);
        cpu.pc() = cpu.lr() & ~1u;
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: -[UIApplication keyWindow] answered with the guest's "
                  @"own window; UIKit's own answer is nil outside a scene");
        }
        return {true, {}};
    }
    // And nil while the guest has made none key, which is what a phone said
    // before the app's own window went up. UIKit's answer here is the
    // launcher's window, which is key in the launcher's scene: Three20's
    // -[TTBaseNavigator window] takes the key window when there is one and
    // makes its own only when there is not, so a guest built on it put its
    // whole navigation controller into the app list's window -- and nothing of
    // it showed, because that window is the launcher's to draw.
    if ((cs.more & CachedSel::kLateCase) &&
        strcmp(sel_name, "keyWindow") == 0 && receiver && embedded_ &&
        guest_windows_.empty() &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIApplication"))) {
        cpu.r[0] = 0;
        cpu.pc() = cpu.lr() & ~1u;
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: -[UIApplication keyWindow] answered nil: the guest has no "
                  @"window yet, and the key one is the launcher's");
        }
        return {true, {}};
    }
    // And -windows, on the same terms: the guest's own, in the order they were
    // made. UIKit's answer is every window of every scene, the launcher's
    // first, so a guest that walks the list for a root controller was handed
    // the launcher's SwiftUI host -- a guest can do it from a thread of its
    // own, and then size that controller's view to its own screen and raise.
    // Answered empty while the guest has made none, which is what it has.
    if ((cs.more & CachedSel::kLateCase) &&
        strcmp(sel_name, "windows") == 0 && receiver && embedded_ &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIApplication"))) {
        NSMutableArray* own = [NSMutableArray arrayWithCapacity:guest_windows_.size()];
        // But not one it has let go of; see takeDownWindowLetGo.
        for (void* w : guest_windows_)
            if (std::find(let_go_windows_.begin(), let_go_windows_.end(), w) ==
                let_go_windows_.end())
                [own addObject:(id)w];
        cpu.r[0] = handleFor((void*)own);
        cpu.pc() = cpu.lr() & ~1u;
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: -[UIApplication windows] answered with the guest's own "
                  @"%zu; UIKit's own lists the launcher's", guest_windows_.size());
        }
        return {true, {}};
    }
    // And a control's -gestureRecognizers, on the same terms: the ones the
    // guest added, in the order the view holds them, and nil while it has
    // added none. That is what a new UIButton answered on iOS 3.2 to 6, where
    // a control had no recognizers but the app's. Today's UIKit puts its own
    // on a button, a UITapGestureRecognizer of one tap among them, and an
    // input layer of the era is written against the old answer: it walks the
    // list for a single-tap recognizer the view already has, adds its target
    // to that one when there is one, and makes its own only when there is
    // not. Handed UIKit's, it added its target to a recognizer that never
    // recognises for it -- menu buttons, none of which answered a press
    // -- while the plain view behind them, which answers nil today as then,
    // got a recognizer of the guest's and worked.
    //
    // Which recognizers are the guest's is said at its own
    // -addGestureRecognizer: to such a view, on the recognizer and naming the
    // view, and unsaid at its -removeGestureRecognizer:; both sends then go on
    // to UIKit as they are. The answer is read off the view's own list each
    // time, so a recognizer UIKit has since let go of is not in it, and it is
    // a new array per send: the device's was the view's own, which a guest
    // could not tell from this short of comparing two answers' addresses.
    // UIKit's own recognizers stay on the view and are not touched.
    //
    // Which views is answersOnlyTheGuestsRecognizers' to say: controls, less
    // the text field. IOS32_GUEST_RECOGNIZERS=0 is the arm of it that answers
    // every send with UIKit's list.
    if ((cs.more & CachedSel::kLateCase) && !stret && receiver && embedded_ &&
        (strcmp(sel_name, "gestureRecognizers") == 0 ||
         strcmp(sel_name, "addGestureRecognizer:") == 0 ||
         strcmp(sel_name, "removeGestureRecognizer:") == 0) &&
        classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIControl"))) {
        static const char kGuestAddedTo = 0;
        const char* names[32];
        size_t named = 0;
        for (Class c = (Class)nativeClassOf(receiver); c && named < 32;
             c = class_getSuperclass(c))
            names[named++] = class_getName(c);
        if (answersOnlyTheGuestsRecognizers(names, named)) {
            if (sel_name[0] != 'g') {
                // The argument, validated as the receiver was and not asked.
                id g = storage.size() > 2 ? (id)reinterpret_cast<void*>(storage[2]) : nil;
                if (g && classDescendsFrom(nativeClassOf(g),
                                           objc_getClass("UIGestureRecognizer"))) {
                    objc_setAssociatedObject(
                        g, &kGuestAddedTo,
                        sel_name[0] == 'a' ? [NSValue valueWithPointer:(void*)receiver] : nil,
                        OBJC_ASSOCIATION_RETAIN);
                }
                // And the send itself is UIKit's to make, below.
            } else {
                NSArray* all = ((NSArray* (*)(id, SEL))objc_msgSend)(
                    (id)receiver, sel_registerName("gestureRecognizers"));
                NSMutableArray* own = nil;
                for (id g in all) {
                    NSValue* to = objc_getAssociatedObject(g, &kGuestAddedTo);
                    if (!to || [to pointerValue] != (void*)receiver) continue;
                    if (!own) own = [NSMutableArray array];
                    [own addObject:g];
                }
                cpu.r[0] = own ? handleFor((void*)[NSArray arrayWithArray:own]) : 0;
                cpu.pc() = cpu.lr() & ~1u;
                static int said = 0;
                if (all.count != own.count && said < 4) {
                    ++said;
                    NSLog(@"ios32: -[%s gestureRecognizers] answered with the %zu the "
                          @"guest added; UIKit's own lists %zu",
                          nativeClassName(receiver), (size_t)own.count, (size_t)all.count);
                }
                return {true, {}};
            }
        }
    }

    if ((cs.more & CachedSel::kLateCase) &&
        strcmp(sel_name, "exit") == 0 && receiver == (id)[NSThread class]) {
        endGuestThreadHere(0);
        // And the call this send is inside ends here too.
        //
        // endGuestThreadHere retires a hosted GuestThread, but a thread that
        // came from +detachNewThreadSelector:toTarget:withObject: is not one:
        // it is a host thread running guest code through a trampoline and
        // current_thread_ is null. For it the whole of the ending is this line
        // -- the guest's method returns to the trampoline that called it, the
        // trampoline unwinds, and NSThread's own body finishes the thread the
        // way it finishes every other one.
        //
        // Without it the send simply returned and the guest ran on past a call
        // it does not expect to come back from: sixty-three million bridge
        // calls from one address, and still counting.
        interpreter.cpu().pc() = kReturnSentinel;
        return {true, {}};
    }
#if TARGET_OS_IPHONE
    // A connection a thread of the guest's puts on the main run loop, to be
    // driven by that same thread running the main run loop -- which is how
    // Flurry's synchronous send is written: -scheduleInRunLoop:mainRunLoop,
    // -start, then `while (![delegate isDone]) [mainRunLoop runMode:...
    // beforeDate:distantFuture]` on its own thread. iOS of the era ran another
    // thread's loop on the caller and the callbacks came there. Today's
    // answers NO at once without running anything -- eight million times a
    // second, measured -- and the callbacks wait for the main thread, which can
    // itself be blocked behind that very loop: a timer of the guest's own waits
    // on Flurry's lock.
    //
    // So a connection scheduled on the main loop from another thread is put on
    // that thread's own loop as well, there and then -- before -start, which is
    // the last moment a schedule still counts: one added after it delivers
    // nothing, measured -- and the thread's run of the main loop is a run of
    // its own. The callbacks arrive on the thread that is waiting for them,
    // which is where they arrived then; a thread that never runs a loop leaves
    // them to the main one, as before. The run is bounded to a quarter of a
    // second, because the main loop may have delivered first and then nothing
    // would ever end a run until distantFuture: the guest's own loop asks its
    // question again, as it would have after any source.
    if ((cs.more & CachedSel::kLateCase) &&
        ![NSThread isMainThread] && storage.size() > 3 &&
        !strcmp(sel_name, "scheduleInRunLoop:forMode:") &&
        (id)reinterpret_cast<void*>(storage[2]) == [NSRunLoop mainRunLoop] &&
        [receiver isKindOfClass:[NSURLConnection class]]) {
        id mode = (id)reinterpret_cast<void*>(storage[3]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [(NSURLConnection*)receiver scheduleInRunLoop:[NSRunLoop currentRunLoop]
                                              forMode:mode ?: NSDefaultRunLoopMode];
#pragma clang diagnostic pop
        static int said = 0;
        if (said++ < 4) {
            NSLog(@"ios32: a thread of the guest's put a connection on the main run "
                  @"loop; it is on this thread's loop as well");
        }
    }
    // An observer of the keyboard's, which is with a centre of its own; see
    // keyboard_notes.mm.
    if ((cs.more & CachedSel::kLateCase) && !stret && keyboard_centre_) {
        if (!strcmp(sel_name, "addObserver:selector:name:object:") ||
            !strcmp(sel_name, "addObserverForName:object:queue:usingBlock:")) {
            if (void* centre = keyboardCentreFor((void*)receiver, sel_name, storage)) {
                receiver = (id)centre;
                storage[0] = reinterpret_cast<uint64_t>(centre);
            }
        } else if (!strcmp(sel_name, "removeObserver:") || !strcmp(sel_name, "removeObserver:name:object:")) {
            HostCall outside(*this);
            leaveTheKeyboardsCentreToo((void*)receiver, sel_name, storage);
        }
    }
    if ((cs.more & CachedSel::kLateCase) &&
        ![NSThread isMainThread] && receiver == [NSRunLoop mainRunLoop] &&
        (!strcmp(sel_name, "runUntilDate:") || !strcmp(sel_name, "runMode:beforeDate:") ||
         !strcmp(sel_name, "acceptInputForMode:beforeDate:"))) {
        id here = [NSRunLoop currentRunLoop];
        receiver = here;
        storage[0] = reinterpret_cast<uint64_t>(here);
        const size_t at = strcmp(sel_name, "runUntilDate:") == 0 ? 2 : 3;
        NSDate* soon = [NSDate dateWithTimeIntervalSinceNow:0.25];
        if (storage.size() > at) {
            id limit = (id)reinterpret_cast<void*>(storage[at]);
            if (![limit isKindOfClass:[NSDate class]] ||
                [(NSDate*)limit compare:soon] == NSOrderedDescending)
                storage[at] = reinterpret_cast<uint64_t>(soon);
        }
    }
#endif
    // A send that runs a run loop on the main thread is the same hazard the
    // CFRunLoop arms note: it is a nested turn, and the launcher's SwiftUI
    // flushes from an observer.
    //
    // Only the four that really turn one. sendBlocksOutsideTheGuest answers
    // yes for a perform, a post and a lock as well -- those lend the turn for
    // other reasons and turn nothing -- and a line that said they did would
    // be a diagnostic making a claim it cannot support.
    if ((cs.more & CachedSel::kLateCase) &&
        (!strcmp(sel_name, "run") || !strcmp(sel_name, "runUntilDate:") ||
         !strcmp(sel_name, "runMode:beforeDate:") ||
         !strcmp(sel_name, "acceptInputForMode:beforeDate:"))) {
        noteNestedMainTurn(sel_name, cpu.r[7]);
        // IOS32_NONESTEDTURN answers the two that return nothing without
        // turning anything, on the main thread only.
        //
        // An experiment, not a setting. The claim under test is that the
        // launcher's SwiftUI is being re-entered through these -- so the way
        // to test it is to take them away and see whether the crash goes with
        // them. Only `run` and `runUntilDate:` because both are void: a
        // -runMode:beforeDate: answered NO tells the guest the loop had
        // nothing to run, and a guest that believes that calls it again
        // straight away.
        static const bool no_turn = getenv("IOS32_NONESTEDTURN") != nullptr;
        if (no_turn && [NSThread isMainThread] &&
            (!strcmp(sel_name, "run") || !strcmp(sel_name, "runUntilDate:"))) {
            cpu.r[0] = 0;
            return {true, {}};
        }
    }
    const bool blocks = sendBlocksOutsideTheGuest(receiver, sel_name, storage);
    SendOutside outside;
    if (blocks || !pthread_main_np()) {
        const void* used[8] = {(const void*)receiver};
        size_t count = 1;
        for (size_t i = 2; i < storage.size() && i < types.size() && count < std::size(used); ++i) {
            if (types[i].is_object && storage[i])
                used[count++] = reinterpret_cast<const void*>(storage[i]);
        }
        outside.uses(used, count);
    }
    const LentTurn lent = blocks ? lendGuestTurn() : LentTurn{};
#if TARGET_OS_IPHONE
    // UIKit turns the window inside this one send. See HeldTurnedViews.
    HeldTurnedViews held_views;
    if ((cs.flags & CachedSel::kSpecialCase) && embedded_ && storage.size() > 2 &&
        !strcmp(sel_name, "setRootViewController:"))
        held_views.arm(receiver, (id)reinterpret_cast<void*>(storage[2]));
#endif
    // Guarded the same way the NSInvocation path is. Foundation raises for
    // things a guest can ask for by accident -- a nil dictionary key is one --
    // and an exception let out here unwinds through the guest's compiled
    // frames, which have no handlers, and takes the whole launcher with it.
    // The session is over either way; the difference is whether the user is
    // returned to a list of apps or to the home screen.
    NSException* raised = nil;
    // Every send that reaches libffi, named on the way in. A framework that
    // faults on an argument this side handed it takes the process with it, so
    // the report says only where inside the framework it died -- and the send
    // that supplied the argument is exactly what is missing from it.
    //
    // IOS32_FFIWATCH's value is a substring filter over "class selector",
    // because logging every send is ten thousand lines a screen and slow
    // enough to reorder what the app does -- the Realm failure this was
    // written for stopped reproducing with the unfiltered form on.
    // `IOS32_FFIWATCH=1` is the filter that matches nothing in particular and
    // so shows everything.
    //
    // Outside the guard below, and not inside it, because the answer is
    // reported after the guard closes: the macOS harness builds this file too,
    // and a declaration on the phone's side of a #if is not a declaration
    // there.
    static const char* ffiwatch = getenv("IOS32_FFIWATCH");
    static const bool ffiwatch_all = ffiwatch && !strcmp(ffiwatch, "1");
    const bool ffiwatch_hit =
        ffiwatch && (ffiwatch_all ||
                     strstr(object_getClassName(receiver), ffiwatch) ||
                     strstr(sel_name, ffiwatch));
    // Read before the send, which may be the receiver's last -release.
    const char* const ffiwatch_class = ffiwatch_hit ? object_getClassName(receiver) : nullptr;
    if (ffiwatch_hit) {
        std::string args;
        for (size_t k = 2; k < storage.size(); ++k) {
            if (!struct_args[k].empty()) {
                args += watchedStruct(fields[k], struct_args[k].data());
                continue;
            }
            char one[32];
            snprintf(one, sizeof one, " %#llx", (unsigned long long)storage[k]);
            args += one;
            // A string argument as its characters as well, which is what a
            // lookup that fails is usually about: the address alone said
            // nothing about which name a localised path was built from. Only
            // for an object this side handed over, which is a live one.
            if (k < types.size() && types[k].is_object && storage[k]) {
                id o = (id)reinterpret_cast<void*>(storage[k]);
                if (existingHandleFor(o)) args += watchedText(o);
            }
            // And a selector by its name.
            if (k < types.size() && types[k].is_selector && storage[k])
                args += std::string(" ") + sel_getName((SEL) reinterpret_cast<void*>(storage[k]));
        }
        // The receiver as well as its class. An app that keeps five players
        // of the same class and polls one of them every frame is described by
        // which one, and by nothing else on the line: where a guest waits on
        // -isPlaying, the whole question is whose.
        // A string that is asked something is known by its characters too.
        NSLog(@"ios32: ffi [%s(%p) %s]%s %s ->%s; from %#x%s",
              object_getClassName(receiver), (void*)receiver, sel_name,
              existingHandleFor(receiver) ? watchedText(receiver).c_str() : "", enc,
              args.c_str(), cpu.lr() & ~1u, guestCallChain(cpu.r[7]).c_str());
    }
#if TARGET_OS_IPHONE
    // A view sent anything from a worker thread goes to the main queue first,
    // rather than after the fact.
    //
    // The retry below catches the case UIKit *raises* on. Not everything
    // raises: -[UIImageView _mainQ_beginLoadingIfApplicable] asserts its queue
    // instead, and dispatch_assert_queue does not throw -- it aborts, taking
    // the launcher with it before anything here is asked. A guest that adds a
    // subview from its network callback's thread ends the session that way.
    //
    // Only where the receiver really is a view: a guest class of its own that
    // happens to spell addSubview: is nobody else's business, and the check is
    // a validated walk rather than a message.
    // See mainThreadOnlyReceiver for which families are on the list and which
    // two deliberately are not. Not from inside a draw callback this thread
    // is running itself: the main thread may be waiting for this one, see
    // t_own_draw_callback.
    if (![NSThread isMainThread] && !insideOwnDrawCallback() && !aRunLoopIsToTakeIt(sel_name) &&
        (mainThreadOnlyReceiver(receiver) ||
         mainThreadOnlyApplicationSend(receiver, sel_name) ||
         mainThreadOnlyNibSend(receiver, sel_name) ||
         mainThreadOnlyStandInSend(receiver, sel_name))) {
        __block NSException* from_main = nil;
        ffi_cif* the_cif = &cif;
        IMP the_imp = imp;
        void* the_ret = ret_buf.data();
        void** the_values = values.data();
        // An object the send answers is kept across the hop and handed to
        // this thread's pool. It was autoreleased into the main queue's, which
        // drains the moment the block is done -- before this thread has so
        // much as read the word. A guest that makes its buttons with
        // +buttonWithType: on its loading thread sent -retain to a button that
        // had already been freed.
        const bool answers_object = ret.is_object;
        noteMainThreadHop(receiver, sel_name);
        runOnMainThread(^{
            // The guest's send, made on the main thread for it: what it makes
            // is the guest's, as it would be on the guest's own thread inside
            // its host call. See GuestMakes.
            const GuestMakes making;
            @try {
                ffi_call(the_cif, FFI_FN(the_imp), the_ret, the_values);
                if (answers_object) {
                    id made = nil;
                    memcpy(&made, the_ret, sizeof made);
                    [made retain];
                }
            } @catch (NSException* e) {
                from_main = [e retain];
            }
        });
        if (answers_object && !from_main) {
            id made = nil;
            memcpy(&made, ret_buf.data(), sizeof made);
            [made autorelease];
        }
        returnFitted();
        raised = from_main;
    } else
#endif
    {
        // Outside the bridge's own section, which is where a framework call
        // belongs: the marshalling above and the unmarshalling below are
        // bridge state and stay inside it, and the call between them touches
        // none of it. See HostCall: a KVO registration deadlocked against a nib
        // load while this send held the section across a wait on a Foundation
        // lock.
        //
        // Around the @try rather than inside it, so the section is taken back
        // on the raising path by an ordinary return from this scope instead of
        // by a destructor run during an unwind.
        //
        // A send that lent its turn has already given the section up with it
        // -- see lendGuestTurn -- so this is a no-op on the lock for those and
        // only records that the thread is inside a host call.
        const bool moded = (cs.more & CachedSel::kLateCase) &&
                           (!strcmp(sel_name, "runMode:beforeDate:") ||
                            !strcmp(sel_name, "acceptInputForMode:beforeDate:"));
        const bool turns_loop =
            moded || ((cs.more & CachedSel::kLateCase) &&
                      (!strcmp(sel_name, "run") || !strcmp(sel_name, "runUntilDate:")));
        if (turns_loop && [receiver isKindOfClass:[NSRunLoop class]] &&
            (id)receiver == [NSRunLoop mainRunLoop]) {
            id mode = moded && storage.size() > 2 ? (id)reinterpret_cast<void*>(storage[2]) : nil;
            drainMainQueueInTurn([mode isKindOfClass:[NSString class]]
                                     ? (const void*)mode
                                     : (const void*)kCFRunLoopDefaultMode);
        }
        const HostCall out(*this);
        const LoopTurn turning(turns_loop);
        const GuestAddsViews adding((void*)receiver, sel_name,
                                    storage.size() > 2 ? reinterpret_cast<void*>(storage[2]) : nullptr);
        const GuestTakesViewDown taking(receiver, sel_name);
        const GuestAsksKVC asking(sel_name);
        const GuestAsksContainer asking_container((void*)receiver, sel);
        const GuestSendsSuper supering(super, (void*)receiver, sel_name, imp);
#if TARGET_OS_IPHONE
        GuestSetsALabel labelling(receiver, sel_name);
        const GuestFramesAWindow framing(receiver, sel_name);
        const GuestMovesARoot moving(*this, receiver, sel_name,
                                     storage.size() > 2 ? (id)reinterpret_cast<void*>(storage[2]) : nil);
#endif
        @try {
            // A run loop on a thread of the guest's own is turned by the
            // bridge, so that the session's end can stop it; see
            // turnGuestRunLoop. Asked only of a send that blocks outside the
            // guest, which every one of those four is. A condition's wait is
            // waited the same way, for the same reason; see
            // waitGuestCondition. And the main context's sleep until a date
            // is slept by the bridge, for the UI sends that wait for the main
            // thread meanwhile; see sleepOnMainServingHops.
            if (!blocks ||
                (!turnGuestRunLoop((__bridge void*)receiver, sel_name, storage,
                                   ret_buf.data()) &&
                 !waitGuestCondition((__bridge void*)receiver, sel_name, storage,
                                     ret_buf.data()) &&
                 !sleepOnMainServingHops(
                     (__bridge void*)receiver, sel_name, nullptr,
                     storage.size() > 2 ? reinterpret_cast<void*>(storage[2]) : nullptr))) {
                ffi_call(&cif, FFI_FN(imp), ret_buf.data(), values.data());
            }
#if TARGET_OS_IPHONE
            labelling.set();
#endif
        } @catch (NSException* e) {
            raised = [e retain];
        }
        returnFitted();
    }
    // Before anything that reads this side's state, because none of it is
    // this context's to read until the turn is back.
    regainGuestTurn(lent);
    // A send that waited outside the guest and has come back to a session
    // that ended meanwhile. Nothing it answered may go anywhere: the guest
    // window is reserved once and every session is given the same addresses,
    // so an out-parameter or a returned structure written back now lands in
    // the next app's memory -- and so does every instruction of this guest's
    // that runs after it. A guest sends -[NSURLConnection
    // sendSynchronousRequest:returningResponse:error:] from a thread of its
    // own; stopped while the request waited out its sixty seconds, it came back
    // three apps later, in the middle of another, and the launcher went down in
    // the interpreter that same millisecond. Refused here, and callGuest
    // abandons the run.
    if (lent.any() && shut_down_) {
        if (raised) [raised release];
        result.error = "the session ended while this send waited outside the guest";
        return result;
    }
    // And one that waited through the end of a goodbye's budget, which the
    // waits above now return at: no more of that goodbye is run, as a slice
    // that ran past the budget runs no more. See waitGuestCondition.
    if (blocks && goodbyeOverran()) {
        goodbye_cut_short_.store(true, std::memory_order_relaxed);
        if (raised) [raised release];
        result.error = "the goodbye ran out of time while this send waited outside the guest";
        return result;
    }

    // And what it answered. The line above is written before the call so that
    // a framework which dies on an argument still names the send that supplied
    // it; a poll in a loop is the other shape, where the send is fine and the
    // answer is the whole of the report.
    if (ffiwatch_hit) {
        uint64_t word = 0;
        memcpy(&word, ret_buf.data(), std::min(sizeof word, ret_buf.size()));
        const bool answers_object = !raised && enc && *withoutQualifiers(enc) == '@';
        const std::string more = answers_object ? watchedText((id)reinterpret_cast<void*>(word))
                                 : raised       ? ""
                                                : watchedStruct(ret_fields, ret_buf.data());
        NSLog(@"ios32: ffi [%s(%p) %s] answered %#llx%s%s",
              ffiwatch_class, (void*)receiver, sel_name,
              (unsigned long long)word, more.c_str(),
              raised ? " (raised)" : "");
    }
    // IOS32_DICTWATCH: every reference-count change of a collection the guest
    // read out of a file, with the host stack that made it. A collection a
    // guest loads is the guest's to keep or drop, and one that dies under an
    // autorelease pool it is still in was released by someone who never held
    // it -- which is a question about the host's side, where RCWATCH cannot
    // look. Watches the receiver's class the first time one is made.
#if TARGET_OS_IPHONE
    {
        static const bool dictwatch = getenv("IOS32_DICTWATCH") != nullptr;
        if (__builtin_expect(dictwatch, 0) && !raised && strstr(sel_name, "ContentsOf")) {
            id made = nil;
            memcpy(&made, ret_buf.data(), std::min(sizeof made, ret_buf.size()));
            if (made && isNativeObject(made) && !object_isClass(made)) watchCollection(made, sel_name);
        }
    }
#endif

    // A UI call from a worker thread, made again where UIKit will take it.
    //
    // An app of 2009 could touch the screen from any thread. It was already
    // wrong then and it worked, so apps did it; UIKit now raises instead, and
    // the raise comes back through here as a failed send that ends whatever
    // the guest was doing. A guest that runs its detection on a worker and
    // hides its progress spinner from there -- one -[UIProgressHUD hide] -- has
    // the whole of that work fail on it.
    //
    // Only after UIKit has refused, and only for that refusal: a send that
    // works off the main thread is left where the guest put it. The turn is
    // lent across the hop because the main thread may be waiting for it, and a
    // dispatch_sync onto a thread that is waiting for something this one holds
    // is a deadlock rather than a hop.
    //
    // Nothing has happened yet when UIKit raises this, so the call is made
    // again rather than resumed -- there is no half-done state to repeat. That is
    // so of UIKit's own methods; one of this side's stand-ins that does more than
    // one thing is carried over before it begins (mainThreadOnlyStandInSend).
    if (raised && ![NSThread isMainThread] && ios32MainThreadRefusal(raised)) {
        // The session's first eight; see resetTrampolineTrace.
        if (g_main_thread_retries.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSLog(@"ios32: [%s %s] came from a worker thread; UIKit will only "
                  @"take it on the main one, so it is made there",
                  class_getName(object_getClass(receiver)), sel_name);
        }
        __block NSException* again = nil;
        ffi_cif* the_cif = &cif;
        void* the_ret = ret_buf.data();
        void** the_values = values.data();
        IMP the_imp = imp;
        // Kept across the hop as the pre-emptive hop keeps it; see there.
        const bool answers_object = ret.is_object;
        runOnMainThread(^{
            @try {
                ffi_call(the_cif, FFI_FN(the_imp), the_ret, the_values);
                if (answers_object) {
                    id made = nil;
                    memcpy(&made, the_ret, sizeof made);
                    [made retain];
                }
            } @catch (NSException* e2) {
                again = [e2 retain];
            }
        });
        if (answers_object && !again) {
            id made = nil;
            memcpy(&made, ret_buf.data(), sizeof made);
            [made autorelease];
        }
        returnFitted();
        [raised release];
        raised = again;
    }

    if (raised && ios32LetsAThreadRunOn(receiver, sel, raised)) {
        [raised autorelease];
        raised = nil;
    }
    if (raised && ios32TakesItsMaskIn(receiver, sel, raised, [&](size_t i, void* into) {
            memcpy(into, values[i], cif.arg_types[i]->size);
        })) {
        [raised autorelease];
        raised = nil;
    }
    if (raised && ios32AnswerRepeatedInit(receiver, sel, raised)) {
        [raised autorelease];
        raised = nil;
        // The receiver, in the return buffer the normal path reads from. No
        // frame here: the selector that carries one has a struct argument and
        // so never comes down this path. -initWithCoder: does, and what its
        // archive says of the view is applied: see
        // ios32ApplyRepeatedCoderInit. The coder is the send's one argument,
        // still in its register.
        if (sel == @selector(initWithCoder:))
            ios32ApplyRepeatedCoderInit(receiver, sel, (id)objectFor(cpu.r[recv_reg + 2]));
        id self_again = receiver;
        memcpy(ret_buf.data(), &self_again,
               std::min(ret_buf.size(), sizeof self_again));
    }
    uint64_t before_the_first = 0;
    if (raised && answeredBeforeTheFirst((void*)receiver, (void*)sel,
                                         [&](size_t i, void* into) {
                                             memcpy(into, values[i], cif.arg_types[i]->size);
                                         },
                                         &before_the_first)) {
        [raised autorelease];
        raised = nil;
        memcpy(ret_buf.data(), &before_the_first, std::min(ret_buf.size(), sizeof before_the_first));
    }
    if (raised) {
        NSException* e = [raised autorelease];
        keepAfterRaise(receiver);
        // A send that was NSInvocation's until sendIsTyped took it reports a
        // raise as that path did, word for word.
        if (typed_send) return hostSendRaised(interpreter, (void*)receiver, (void*)sel, (void*)e);
        // A framework's raise that the guest means to catch.
        //
        // A guest of this era uses @catch as control flow, and a raise out of
        // Foundation is one it wrote a handler for as readily as one of its
        // own. Muneris broadcasts a lifecycle selector to every plugin
        // conforming to MunerisPluginProtocol and lets +[NSInvocation
        // invocationWithMethodSignature:nil] raise for each plugin that does
        // not implement it; -[AbstractMunerisPluginExecutor callPlugin:]
        // catches NSException and calls -retryNext. Five of the guest's frames
        // were on the unwind chain declaring that catch when this turned the
        // raise into an error instead, and the first plugin that did not
        // implement the selector ended the whole launch.
        //
        // Offered, not forced: raiseHostObjCException answers false with
        // nothing to say when no frame of the guest's catches, and then this
        // reports the raise exactly as it always has.
        {
            std::string why;
            if (libc_.raiseHostObjCException(handleFor((void*)e), interpreter, *this,
                                             &why)) {
                ++messages_;
                if (uint32_t at = libc_.takeResume()) cpu.pc() = at;
                result.handled = true;
                return result;
            }
            if (!why.empty()) {
                result.error = why;
                return result;
            }
        }
        // With the argument words and what they resolved to. Foundation's
        // complaint names the parameter that was wrong but not where it came
        // from, and the two ways an object argument arrives nil look identical
        // from the outside: the guest passed zero, or it passed a handle this
        // side no longer knows. Saying which turns a raise into an address to
        // go and look at.
        //
        // And the guest's own return address with them, because the class and
        // the selector are Foundation's line, not the guest's: a nil key put
        // into a dictionary by Scoreloop's error path named __NSDictionaryM
        // and nothing about which of the guest's thousand sends made it.
        char args[160];
        snprintf(args, sizeof args, " (args %#x %#x -> %p %p, from %#x)",
                 cpu.r[2], cpu.r[3], objectFor(cpu.r[2]), objectFor(cpu.r[3]),
                 cpu.lr() & ~1u);
        // A reason is not promised, here any more than on the NSInvocation
        // path: an exception raised with none answers nil, and appending nil's
        // UTF8String is a strlen of address zero. A guest can raise its own
        // with no reason after logging what was wrong, and the launcher ended
        // while this message was being put together. And what was caught may
        // be the guest's own exception class, answering -reason or -name with
        // its own code: they are asked only through the rule, as on the
        // NSInvocation path. See framework_object.h.
        const std::string why = ios32::exceptionForTheLogUTF8(e);
        result.error = std::string("exception from -[") +
                       class_getName(object_getClass(receiver)) + " " +
                       sel_getName(sel) + "]: " + why + args;
        return result;
    }
    ++messages_;
#if TARGET_OS_IPHONE
    held_views.letGo();
#endif
    // The structs above, back in the guest's layout where it can write them.
    for (size_t i = 0; i < struct_out.size(); ++i) {
        if (!struct_out[i] || !memory_.isWritable(struct_out[i])) continue;
        std::vector<Field> fields;
        if (!pointeeStructFields(types[i], fields)) continue;
        nativeStructToGuest(memory_, fields, struct_wide[i].data(), memory_.host(struct_out[i]));
    }
    // The other half of the wide out parameters above.
    for (size_t i = 0; i < out_cells.size(); ++i)
        if (out_cells[i].slot) takeOutCellBack(*this, types[i], out_cells[i]);
    noteRegistration(receiver, sel_name, storage);
    // The guest taking its session back through AVAudioSession, or letting it
    // go, sent the ordinary way -- so a category, an exchange or a subclass's
    // override that calls super answers as it would -- and seen once it has
    // answered YES: -setActive:error:, -setActive:withOptions:error: or iOS
    // 4's -setActive:withFlags:error:. The audio bridge's session is active or
    // not with it, for the rate the guest is told (AudioBridge::
    // guestSessionRate), and a YES to a YES tells the OpenAL engine backend,
    // which starts again with the session, as AudioSessionSetActive does
    // through the C call (see alengine::SessionActivated). The class asked is
    // the send's kept read of the isa, not a second one.
    if ((cs.more & CachedSel::kLateCase) && storage.size() > 2 && ret_buf.size() && ret_buf.data()[0] &&
        (!strcmp(sel_name, "setActive:error:") || !strcmp(sel_name, "setActive:withOptions:error:") ||
         !strcmp(sel_name, "setActive:withFlags:error:")) &&
        classDescendsFrom(receiverNativeClass(), objc_getClass("AVAudioSession"))) {
        const bool active = (storage[2] & 0xff) != 0;
        audio_.guestSessionWentActive(active);
        if (active) alengine::SessionActivated();
    }
    // +[AVAudioSession sharedInstance], answered with the session: from here
    // the C API answers as AudioSessionInitialize had been called, as an
    // iPhone 5 on iOS 9 does for a process that has only asked for it
    // (AudioBridge::sessionMade). Only the guest's send marks it -- the
    // bridge's own asks of the host's session are not the guest's -- and the
    // send is the one door: every other message to the session needs the
    // instance this answers.
    if ((cs.more & CachedSel::kLateCase) && !strcmp(sel_name, "sharedInstance") &&
        ret_buf.size() >= sizeof(void*) && receiver == (id)objc_getClass("AVAudioSession")) {
        void* session = nullptr;
        memcpy(&session, ret_buf.data(), sizeof session);
        if (session) audio_.sessionMade();
    }
    confinePresentedMovie(receiver, sel_name, storage);
    // The turn first: UIKit of the day loaded a navigation controller's page
    // inside it.
    if (cs.flags & CachedSel::kSpecialCase)
        noteAControllerViewInItsWindow(receiver, sel_name, storage);
    // The same bit asked again rather than a block of two: msgSend has one
    // braced special-case gate and check_msgsend_gate holds it to that.
    if (cs.flags & CachedSel::kSpecialCase)
        loadVisibleChildOnArrival(receiver, sel_name, storage);
    // Not a controller inside its own -dealloc. Settling one takes a weak
    // reference to it (see tellControllerWhichWayUp), which libobjc ends the
    // process for, and a guest of this era asks for [self view] in -dealloc to
    // take its view apart. Nothing about a controller on its way out needs
    // fitting to the screen.
    if ((cs.flags & CachedSel::kControllerView) && !isLauncherController(receiver) &&
        !deallocating(receiver)) {
        // On the main thread, as the send itself was. A worker's -view is
        // hopped there by mainThreadOnlyReceiver, and what follows it resizes
        // and re-insets the same view -- so done where the worker stands it
        // was the off-main UIKit change the hop exists to prevent, and
        // -setFrame: raised "Call must be made on main thread" out of
        // CoreAnimation's commit hook.
        //
        // Once at a time per controller. Settling it changes its insets, and
        // UIKit answers that by asking the controller for its -view -- which
        // an override of the era answers with [super view], a send that ends
        // here again, before the first settle is done and before the view's
        // safe area has been measured afresh. Each pass then took back a
        // different number, and a guest's controller went sixty-two levels deep
        // in -view and stopped there.
        void (^settle)(void) = ^{
            static thread_local std::vector<void*> settling;
            if (std::find(settling.begin(), settling.end(), receiver) != settling.end()) return;
            settling.push_back(receiver);
            fitControllerView(receiver);
            keepControllerOutOfTheSafeArea(receiver);
            tellControllerWhichWayUp(receiver);
            settleGuestChrome(receiver);
            settling.pop_back();
        };
        //
        // And outside the bridge's section, as the send itself was. Settling
        // resizes the view, and -[CALayer setPosition:] waits for Foundation's
        // KVO lock -- which a guest thread can be holding inside a host call
        // of its own while it waits for the section to answer a KVO question
        // put to its guest class. A guest's operation did that from
        // -[NSOperation init] while a -viewDidLoad was being settled here: the
        // main thread waited for the lock holding the section, the worker for
        // the section holding the lock, for good. See leaveBridgeForHostCall
        // for the same pair of locks the first time.
        if ([NSThread isMainThread]) {
            HostCall outside(*this);
            settle();
        } else {
            runOnMainThread(settle);
        }
    }
    if (cs.flags & CachedSel::kBarLook) {
        noteABarsWord(receiver, sel_name, cpu.r[2]);
        settleGuestChrome(receiver);
    }
    uint64_t ret_storage = 0;
    memcpy(&ret_storage, ret_buf.data(), sizeof ret_storage);

    if (ret.native == &ffi_type_void) {
        // leave r0 alone
    } else if (!ret_fields.empty()) {
        // The guest passed the address of its own return buffer in r0, laid out
        // its way -- so the native result is narrowed on the way in and r0 is
        // handed back, which is what a _stret call returns.
        uint32_t dst = cpu.r[0];
        uint32_t guest_size = 0;
        for (const Field& f : ret_fields) {
            guest_size = align_to(guest_size, guestAlign(f)) + f.guest_size;
        }
        std::vector<uint8_t> guest(guest_size, 0);
        nativeStructToGuest(memory_, ret_fields, ret_buf.data(), guest.data());
        // Its floats as the device's framework left them: see
        // frameworkStructAnswer.
        frameworkStructAnswer(cpu, ret_fields, guest.data());
        memory_.writeBytes(dst, guest.data(), guest_size);
        cpu.r[0] = dst;
        // What NSInvocation's path says of a struct it hands back, for the
        // sends that used to be its own. Not a super send's, which never
        // went that way and said nothing.
        if (typed_send)
            noteStructReturned(interpreter, (void*)receiver, (void*)sel, guest.data(), guest_size);
    } else if (ret.native == &ffi_type_float) {
        // A denormal the zero of its sign under the caller's FZ, as the
        // device's framework left it: see frameworkAnswer in fp_mode.h. So the
        // double and the CGFloat below.
        float f;
        memcpy(&f, ret_buf.data(), sizeof f);
        f = frameworkAnswer(cpu, f);
        memcpy(&cpu.r[0], &f, sizeof f);
    } else if (ret.native == &ffi_type_double) {
        // The guest's CGFloat is single precision, and it reads the result out
        // of a core register rather than a floating-point one.
        double v;
        memcpy(&v, ret_buf.data(), sizeof v);
        // Eight bytes where the guest's own encoding has a double there, or
        // the lists say the selector answers one; see buildSendShape.
        if (ret.guest_size == 8) {
            v = frameworkAnswer(cpu, v);
            uint64_t bits;
            memcpy(&bits, &v, 8);
            cpu.r[0] = static_cast<uint32_t>(bits);
            cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        } else {
            // Narrowed first: the device's CGFloat was the float.
            float f = frameworkAnswer(cpu, static_cast<float>(v));
            memcpy(&cpu.r[0], &f, sizeof f);
        }
    } else if (ret.is_block) {
        // Only a block this side made for the guest has a guest address; one
        // Foundation built is a host function and arrives as null.
        cpu.r[0] = guestBlockAddress(reinterpret_cast<void*>(ret_storage));
    } else if (ret.is_object) {
        // A directory's names in the order the guest's volume gave them, a
        // path in the guest's bundle under its short link, a file URL's
        // string as the guest's era spelled it.
        if ((cs.flags & CachedSel::kRetoldResult) && ret_storage)
            ret_storage = reinterpret_cast<uint64_t>(retoldResult(
                sel_name, (void*)receiver, withResourcesTheEraFound(
                    sel_name, (void*)receiver, reinterpret_cast<void*>(ret_storage), cpu)));
        // A signature with the guest's widths on it, for the invocations it
        // makes of it.
        if ((cs.more & CachedSel::kLateCase) && ret_storage && !stret &&
            (strcmp(sel_name, "methodSignatureForSelector:") == 0 ||
             strcmp(sel_name, "instanceMethodSignatureForSelector:") == 0)) {
            const std::string asked = guestString(cpu.r[2]);
            const bool of_instances = sel_name[0] == 'i';
            if (!asked.empty() && (!of_instances || object_isClass(receiver)) &&
                classDescendsFrom((const void*)object_getClass((id)ret_storage),
                                  [NSMethodSignature class]))
                ret_storage = reinterpret_cast<uint64_t>(signatureTheGuestReads(
                    reinterpret_cast<void*>(ret_storage),
                    of_instances ? (const void*)receiver : (const void*)object_getClass(receiver),
                    (const void*)sel_registerName(asked.c_str())));
        }
        cpu.r[0] = handleFor(reinterpret_cast<void*>(ret_storage));
        noteScheduledSource(sel_name, reinterpret_cast<void*>(ret_storage));
        noteNetworkWork(sel_name, reinterpret_cast<void*>(ret_storage));
        // A view that has lost its superview, said once per class.
        //
        // A guest can guard its whole frame on it:
        //   if ([self superview]) [self render];
        // -- and -render is the call that flushes the sprite batch and presents
        // the renderbuffer. A nil superview is therefore a black screen with the
        // guest still running its scene at sixty frames a second, which is not
        // a shape anything in the log could name before. Read from the answer
        // already computed; asking again would be a second send with whatever
        // side effects that carries.
        if ((cs.more & CachedSel::kLateCase) &&
            strcmp(sel_name, "superview") == 0 && receiver) {
#if TARGET_OS_IPHONE
            // Not the views UIKit of today puts between; see Ios32ToldSuperview,
            // Ios32HolderOfAPart and Ios32ControlOfAPart.
            if (embedded_ && cpu.r[0] && classDescendsFrom(receiverNativeClass(), [UIView class])) {
                UIView* told = Ios32ToldSuperview((UIView*)receiver);
                if (told || Ios32HolderOfAPart((UIView*)receiver, &told) ||
                    (NSThread.isMainThread && (told = Ios32ControlOfAPart((UIView*)receiver))))
                    cpu.r[0] = told ? handleFor((void*)told) : 0;
            }
#endif
            // Each *change*, not the first nil.
            //
            // Said once per class, this reported the first time a view was out
            // of the hierarchy and never again -- so a view that went out, came
            // back and went out once more looked like a single old event. What
            // matters is when it changes: a guest may answer touches and draw
            // only while its scene manager has a superview, and losing it again
            // on a later scene is exactly the shape that hid here.
            static std::map<std::string, uint32_t> was;
            const char* cls = object_getClassName(receiver);
            auto it = was.find(cls);
            const bool changed = it == was.end() || it->second != cpu.r[0];
            if (changed && was.size() < 32) {
                was[cls] = cpu.r[0];
                NSLog(@"ios32: [%s superview] -> %s", cls,
                      cpu.r[0] ? "in a hierarchy" : "nil (no draw, no touch)");
            }
        }
        // A method that promised an object and produced nil is almost always a
        // marshalling failure rather than the guest's intent.
        if (!cpu.r[0] && trace_out_ < traceLimit()) {
            // And which file, for the selectors that name one: "returned nil"
            // twelve times from one call site says a load failed and not what
            // it was looking for.
            NSString* named = nil;
            if ((cs.more & CachedSel::kLateCase) &&
                (strstr(sel_name, "ContentsOfFile") || strstr(sel_name, "pathForResource") ||
                 strstr(sel_name, "ContentsAtPath"))) {
                // r2 is still the first argument here; checked before it is
                // asked anything, because a word that is not an object is
                // not one to message -- and then asked nothing unless it is a
                // framework's string: it is the guest's argument, and this
                // line is no question of the guest's. See framework_object.h.
                id first = (id)objectFor(cpu.r[2]);
                if (first && messageable(first) && ios32::frameworkStringToWrite(first))
                    named = (NSString*)first;
            }
            // The name as %@ and not as %s of its UTF-8: NSLog reads a %s
            // in the system encoding, and a file named in kanji came out as
            // a run of MacRoman accents nobody could search a bundle for.
            NSLog(@"ios32:    [%s %s] returned nil (raw %#llx)%s%@",
                  class_getName(object_getClass(receiver)), sel_name,
                  (unsigned long long)ret_storage, named ? " for " : "",
                  named ? named : @"");
        }
        // A real object turned into a word that is not one. This is the
        // converse of objectFor's low-page guard and belongs beside it: that
        // one catches the guest offering a word this side cannot use, and this
        // one catches this side offering a word the *guest* cannot use --
        // which is the half that says whose fault it is. Without it, Realm's
        // schema build read 1 out of a className that had answered a perfectly
        // good NSString, and nothing in the log placed the change between the
        // two.
        if (ret_storage && cpu.r[0] && cpu.r[0] < 0x1000) {
            static uint32_t said = 0;
            if (++said <= 20) {
                NSLog(@"ios32: [%s %s] answered %s but the guest is handed "
                      @"%#x, which is no object",
                      class_getName(object_getClass(receiver)), sel_name,
                      messageable(reinterpret_cast<void*>(ret_storage))
                          ? object_getClassName((id)ret_storage)
                          : "something not messageable",
                      cpu.r[0]);
            }
        }
    } else if (ret.is_opaque) {
        cpu.r[0] = handleFor(reinterpret_cast<void*>(ret_storage));
    } else if (ret.is_cstring) {
        // A `char*` return is a host pointer, and truncating it to 32 bits
        // hands the guest an address in its own window that has nothing to do
        // with the string. -[NSString UTF8String] goes through here, so the
        // symptom was every path the guest built coming back empty and every
        // texture load failing on an empty filename.
        //
        // And the whole of it, however long: what a method declares `char*` is
        // a string, and the cap meant for a pointer of unknown kind answered
        // NULL for a long one. A guest that reads a response of a hundred
        // kilobytes with -initWithData:encoding: and -UTF8String takes strlen
        // of the NULL.
        //
        // And in the units of the encoding it was asked in: see
        // returnedCStringUnit.
        const char* p = reinterpret_cast<const char*>(ret_storage);
        const size_t unit =
            storage.size() > 2 ? returnedCStringUnit(sel_name, storage[2]) : 1;
        cpu.r[0] = !p ? 0
                   : unit > 1 ? guestWideCString(p, unit, kLongestReturnedCString)
                              : guestCString(p, kLongestReturnedCString);
    } else if (ret.is_selector) {
        SEL s = reinterpret_cast<SEL>(ret_storage);
        cpu.r[0] = s ? guestSelector(sel_getName(s)) : 0;
    } else if (ret.is_pointer &&
               memory_.holds(reinterpret_cast<const void*>(ret_storage))) {
        // A word of the guest's coming back the way it went in: the '^'
        // argument made it base + word, and -pointerValue of what
        // +valueWithPointer: made of it answers exactly that. The guest is
        // handed the word, which is the address's distance from the base and
        // not its low half -- the two agree only where the base's low half is
        // zero, which a Mac's mmap happens to give and a simulator on another
        // kernel did not: there every such pointer came back 0x46928000 too
        // far on, and a guest that keeps its sounds in a dictionary by
        // +valueWithPointer: read every source's name from the wrong place.
        // As a callback's pointer argument comes back; see trampolineCall.
        cpu.r[0] = memory_.guestAddressOf(reinterpret_cast<const void*>(ret_storage));
    } else if (ret.is_pointer &&
               existingHandleFor(reinterpret_cast<void*>(ret_storage))) {
        // A token coming back the way it went in: the font a CATextLayer was
        // given, the pointer an NSValue was made with. See the '^' argument.
        cpu.r[0] = existingHandleFor(reinterpret_cast<void*>(ret_storage));
    } else if (ret.is_pointer) {
        // Some other pointer into native memory, with nothing in the encoding
        // to say how far it runs. It travels truncated, which works only while
        // the guest passes it back rather than reading through it -- so say so
        // once per selector, because the alternative is discovering it from a
        // fault address several thousand instructions later.
        if (ret_storage && opaque_pointers_.insert(sel_name).second) {
            NSLog(@"ios32: [%s %s] returned a native pointer the guest cannot read",
                  class_getName(object_getClass(receiver)), sel_name);
        }
        cpu.r[0] = static_cast<uint32_t>(ret_storage);
    } else if (ret.guest_size == 8) {
        cpu.r[0] = static_cast<uint32_t>(ret_storage);
        cpu.r[1] = static_cast<uint32_t>(ret_storage >> 32);
    } else if (ret_storage == 0x7FFFFFFFFFFFFFFFull) {
        // NSNotFound. NSIntegerMax does not survive truncation to 32 bits,
        // and the guest compares against ITS NSIntegerMax; see the same
        // mapping in nativeStructToGuest for NSRange.location.
        cpu.r[0] = 0x7FFFFFFFu;
    } else {
        cpu.r[0] = static_cast<uint32_t>(ret_storage);
    }
