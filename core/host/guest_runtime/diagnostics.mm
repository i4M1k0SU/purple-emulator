// Part of core/host/guest_runtime.mm: what a crash and a hang are told: the signal hooks, the view and window dumps, and the diagnostics the environment asks for.
// Signals the emulator does not expect but the frameworks it calls can raise --
// SIGTRAP from a runtime assertion, SIGABRT from a failed check. Without a
// handler these leave nothing behind: no crash report, no last log line, just a
// process that is gone.
// The name of the selector at `at`, copied into `out` (`cap` bytes) for the
// fatal-signal handler's line: what objc_msgSend was asked when it faulted.
// x1 is the selector there, and a selector is a name -- in some image's
// strings, in the shared cache's strings, which belong to no image, or in
// the runtime's own memory for one made by name -- but the word in x1 is not
// to be trusted by a handler that is there because something went wrong.
//
// So it is copied through the kernel, with vm_read_overwrite, which answers
// an address that is not mapped or not readable with an error rather than a
// second fault, and page by page, so a name that ends just before a page
// that cannot be read is still read whole. A Mach message and loads: nothing
// that is not async-signal-safe. The length copied, ending at the first NUL
// or at `cap - 1` bytes, which is the line's limit; zero where `at` is null,
// where a page could not be read before either, or where what was read is
// not a name -- empty, or with a control byte in it.
//
// This asked dyld for the shared cache's extent before, with a function of
// dyld's that is in no public header, and read only inside that or an image;
// a name the runtime made, which is in neither, was never printed.
static size_t copySelectorName(uintptr_t at, char* out, size_t cap) {
    if (!at || !out || cap < 2) return 0;
    const uintptr_t page = static_cast<uintptr_t>(vm_page_size);
    size_t have = 0;
    while (have < cap - 1) {
        const uintptr_t from = at + have;
        size_t want = static_cast<size_t>(page - from % page);
        if (want > cap - 1 - have) want = cap - 1 - have;
        vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(), static_cast<vm_address_t>(from),
                              static_cast<vm_size_t>(want),
                              reinterpret_cast<vm_address_t>(out + have), &got) != KERN_SUCCESS ||
            got == 0)
            return 0;
        for (size_t i = have; i < have + static_cast<size_t>(got); ++i) {
            const unsigned char c = static_cast<unsigned char>(out[i]);
            if (c == 0) return i;
            if (c < 0x20 || c == 0x7f) return 0;
        }
        have += static_cast<size_t>(got);
    }
    out[have] = '\0';
    return have;
}

// What an Objective-C exception nothing caught is said to be, from the
// terminate handler: its class, what it was raised with, and where.
//
// Asked nothing it may answer with code of the guest's, since the guest's
// threads are still running and what was thrown may be the guest's -- a class
// of its own below NSException that answers -reason or -description itself, or
// any object a guest's @throw named. Named with object_getClassName; an
// exception's name, reason and frames asked only where NSException's own
// methods answer them (frameworkMethodsOfKind); anything else thrown written
// with %@ only where it is a framework's object whose -description is the
// framework's (forTheLog). See framework_object.h.
void reportUncaughtObjCException(id ex) {
    if (ios32::objectOfKind(ex, NSException.class)) {
        NSLog(@"ios32: uncaught %s: %@", object_getClassName(ex),
              ios32::exceptionForTheLog(ex));
    } else {
        NSLog(@"ios32: uncaught %s: %@", object_getClassName(ex),
              ios32::forTheLog(ex, NSObject.class));
    }
    // And where it was raised, which the crash stack below does not say. An
    // exception a framework catches and rethrows -- Core Data's performBlock:
    // does, around every block it runs -- ends the process from the rethrow,
    // and the frames that are printed then name the queue that ran the block
    // and nothing inside it. The exception kept the frames of its first raise.
    if (ios32::frameworkMethodsOfKind(ex, NSException.class, {@selector(callStackSymbols)})) {
        NSArray* frames = [(NSException*)ex callStackSymbols];
        if (ios32::frameworkObjectToAsk(frames, NSArray.class,
                                        {@selector(count), @selector(subarrayWithRange:),
                                         @selector(componentsJoinedByString:)})) {
            NSUInteger shown = MIN(frames.count, (NSUInteger)32);
            NSLog(@"ios32: raised at\n%@",
                  [[frames subarrayWithRange:NSMakeRange(0, shown)]
                      componentsJoinedByString:@"\n"]);
        }
    }
}

void hookSignalsOnce() {
    static bool hooked = false;
    if (hooked) return;
    hooked = true;
    struct sigaction sa {};
    sa.sa_sigaction = [](int sig, siginfo_t* si, void* uctx) {
        // Written straight to the redirected stderr with async-signal-safe
        // calls. NSLog takes locks and allocates, which from a signal handler
        // means the message is simply lost -- and the whole point of the
        // handler is that nothing else survives.
        //
        // The pc comes from the signal context rather than backtrace(): the
        // generated guest code is compiled without frame pointers, so walking
        // the stack from inside it returns nothing at all.
        char msg[256];
        auto* uc = static_cast<ucontext_t*>(uctx);
#if defined(__arm64__) || defined(__aarch64__)
        void* pc = uc ? (void*)uc->uc_mcontext->__ss.__pc : nullptr;
#else
        void* pc = uc ? (void*)uc->uc_mcontext->__ss.__rip : nullptr;
#endif
        Dl_info info{};
        const char* name = (pc && dladdr(pc, &info) && info.dli_sname)
                               ? info.dli_sname : "?";
        const char* image = (pc && info.dli_fname) ? info.dli_fname : "?";
        int n = snprintf(msg, sizeof msg,
                         "\nios32: fatal signal %d at %p in %s (%s)\n", sig, pc,
                         name, image);
        write(2, msg, n);
        // The address that faulted and the first four argument registers.
        //
        // Every host crash this emulator has ended in has been a refcount call
        // on something already gone -- objc_msgSend, objc_retain, objc_release
        // -- and all three take the object in x0. The line above says which
        // call it was and never which object, so three crashes in a row named
        // the same function and nothing that could be looked up. Reading the
        // signal context is a load: no allocation, no lock, nothing that a
        // signal handler may not do.
#if defined(__arm64__) || defined(__aarch64__)
        if (uc) {
            const __darwin_arm_thread_state64& ss = uc->uc_mcontext->__ss;
            int rn = snprintf(msg, sizeof msg,
                              "ios32:   touching %p; x0 %llx x1 %llx x2 %llx "
                              "x3 %llx lr %llx\n",
                              si ? si->si_addr : nullptr,
                              (unsigned long long)ss.__x[0],
                              (unsigned long long)ss.__x[1],
                              (unsigned long long)ss.__x[2],
                              (unsigned long long)ss.__x[3],
                              (unsigned long long)ss.__lr);
            write(2, msg, rn);
            // And the rest of the register file. A crash that reads a pointer
            // out of a block something else overwrote names the garbage it
            // read, which says nothing about where it read it from: the block
            // is in one of these -- a callee-saved register of the frame that
            // did the load, as often as not -- and that address is what
            // malloc_history can be asked about while IOS32_HOLD_ON_FATAL
            // keeps the process. Without them a fault that reads such a word
            // has nothing printed that says which block it came out of.
            for (int first = 4; first <= 28; first += 7) {
                int at = snprintf(msg, sizeof msg, "ios32:  ");
                for (int i = first; i < first + 7 && i <= 28; ++i) {
                    at += snprintf(msg + at, sizeof msg - (size_t)at, " x%d %llx", i,
                                   (unsigned long long)ss.__x[i]);
                }
                at += snprintf(msg + at, sizeof msg - (size_t)at, "\n");
                write(2, msg, (size_t)at);
            }
            rn = snprintf(msg, sizeof msg, "ios32:   fp %llx sp %llx\n",
                          (unsigned long long)ss.__fp, (unsigned long long)ss.__sp);
            write(2, msg, (size_t)rn);
            // And, in objc_msgSend, what was being asked: x1 is the selector.
            // A crash that names the call and the dead receiver has still not
            // named the question UIKit had for it. Copied out through the
            // kernel rather than read, so a stray word is not followed into a
            // second fault: see copySelectorName. Today's selectors are in
            // the shared cache's own strings, which belong to no image, so a
            // test against the images alone (dladdr) prints no selector line
            // for any framework's.
            if (name && strstr(name, "objc_msgSend")) {
                char sel[97];
                if (copySelectorName(static_cast<uintptr_t>(ss.__x[1]), sel, sizeof sel)) {
                    int sl = snprintf(msg, sizeof msg, "ios32:   the selector was %s\n", sel);
                    write(2, msg, sl);
                }
            }
            // And whether the receiver -- or the object a release or retain
            // was handed -- is one the last session let go of, with the class
            // it had then. See noteLetGo. And any other register's object,
            // because the object a framework faults on need not be in x0:
            // Swift's cast of a corpse to UIView aborted the launcher
            // after a session, "Could not cast value of type 'Ios32Corpse'",
            // and nothing printed said which of the guest's objects it had
            // been. Each address once, x0 first, and at most eight lines.
            // A lookup in a sorted table and a write: no lock, no allocation.
            {
                const void* named[29];
                int lines = 0;
                for (int i = 0; i <= 28 && lines < 8; ++i) {
                    const void* at = reinterpret_cast<const void*>(ss.__x[i]);
                    bool again = false;
                    for (int j = 0; j < lines; ++j) again = again || named[j] == at;
                    if (again) continue;
                    bool corpse = false;
                    const char* was = ios32::letGoClassOf(at, &corpse);
                    if (!was) continue;
                    named[lines++] = at;
                    int wl = corpse
                                 ? snprintf(msg, sizeof msg,
                                            "ios32:   x%d is a corpse that was a %.96s\n", i, was)
                                 : snprintf(msg, sizeof msg,
                                            "ios32:   x%d was a %.96s the last session's "
                                            "teardown let go of\n",
                                            i, was);
                    write(2, msg, wl);
                }
            }
        }
#endif
        // And, for a fault inside the session's teardown, what it was taking
        // apart -- the one thing the frames below never say. A guest
        // took the launcher down in -[UIView subviews] under
        // detachGuestViewForTeardown with nothing to say which view.
        if (const void* torn = g_teardown_object) {
            const char* cls = g_teardown_class;
            int tn = snprintf(msg, sizeof msg,
                              "ios32:   while taking apart %s %p\n",
                              cls ? cls : "?", torn);
            write(2, msg, tn);
        }
        // The send this thread was making, if it was in one.
        if (const char* sel = ios32::g_send_selector) {
            int sn = snprintf(msg, sizeof msg,
                              "ios32:   in a send of %s to %#x (%p)\n", sel,
                              ios32::g_send_word, ios32::g_send_object);
            write(2, msg, sn);
        }
        // And where the guest was, when the host died under one of its calls:
        // which guest code handed the framework what it faulted on.
        {
            char where[384];
            const size_t wn = ios32::ObjCBridge::signalGuestWhere(where, sizeof where);
            if (wn) write(2, where, wn);
        }
        // ...and the same thing again where the *next* process will look. The
        // failures that arrive here cannot be recovered from -- see
        // Ios32CrashKindFatalSignal -- so this line is the whole of what a
        // person can be told about them, and it has to outlive the process to
        // be told at all. Written with the same three calls the launcher's own
        // teardown could never reach from here.
        if (g_crash_prefix[0] && g_crash_path[0]) {
            char rec[256];
            int rn = snprintf(rec, sizeof rec, "signal %d in %s (%s)\n", sig,
                              name, image);
            int fd = open(g_crash_path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
            if (fd >= 0) {
                write(fd, g_crash_prefix, strlen(g_crash_prefix));
                write(fd, rec, rn);
                close(fd);
            }
        }
        void* frames[64];
        backtrace_symbols_fd(frames, backtrace(frames, 64), 2);
        if (g_hold_on_fatal) {
            char held[96];
            int hn = snprintf(held, sizeof held, "ios32: holding pid %d for %u s\n",
                              (int)getpid(), g_hold_on_fatal);
            write(2, held, hn);
            sleep(g_hold_on_fatal);
        }
        signal(sig, SIG_DFL);
        raise(sig);
    };
    if (const char* v = getenv("IOS32_HOLD_ON_FATAL")) g_hold_on_fatal = (unsigned)atoi(v);
    strlcpy(g_crash_path, crashFilePath().UTF8String, sizeof g_crash_path);
    sa.sa_flags = SA_ONSTACK | SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    // SIGSEGV and SIGBUS with the rest, and they arrive here by an indirection
    // worth naming: installFaultHandler takes them over afterwards, so what it
    // saves as "the disposition from before the emulator" is this handler, and
    // a fault it cannot recover -- one outside the guest window, or inside it
    // with no run armed to receive it -- hands the signal straight back here.
    // That is precisely the fault in a framework on the guest's data, which is
    // the one shape of crash that has taken this process down repeatedly and
    // the one nothing can catch. It cannot be survived, but it can be named.
    for (int sig : {SIGTRAP, SIGABRT, SIGILL, SIGFPE, SIGSEGV, SIGBUS})
        sigaction(sig, &sa, nullptr);

    // A silent exit is the hardest failure to read: no crash report, no last
    // log line, nothing to distinguish it from a hang. These two say which.
    std::atexit([] { NSLog(@"ios32: process exiting normally"); });
    std::set_terminate([] {
        // An NSException raised by UIKit crosses the emulator's C++ frames as
        // a C++ exception, so it never reaches the ObjC uncaught handler and
        // arrives here with nothing said about it. Rethrowing is the only way
        // to ask what it was, and what it was is usually the whole answer.
        if (std::exception_ptr e = std::current_exception()) {
            try {
                std::rethrow_exception(e);
            } catch (id ex) {
                reportUncaughtObjCException(ex);
            } catch (const std::exception& ex) {
                NSLog(@"ios32: uncaught std::exception: %s", ex.what());
            } catch (...) {
                NSLog(@"ios32: uncaught exception of an unknown type");
            }
        } else {
            NSLog(@"ios32: std::terminate with no exception in flight");
        }
        std::abort();
    });
}

// What the guest's windows actually hold, one line per view.
//
// A blank screen is the hardest symptom to reason about from the guest's side:
// the guest went on messaging views that were laid out and added to a window,
// and every one of those calls succeeded. Which of them is on top, whether it
// is opaque, and whether anything underneath could ever have been seen are
// facts only this side knows.
//
// What the walk asks, message by message, since most of what it walks is the
// guest's: a view, a layer, a recogniser, a delegate of a class the bridge made
// at run time. See framework_object.h.
//  - A class is named with object_getClassName, never asked with -class; a
//    kind is found by walking the class chain (ios32::objectOfKind), never
//    asked with -isKindOfClass:; and whether a view has a method is read from
//    the method lists, never asked with -respondsToSelector:. All three are
//    sends a guest's class can answer with its own code -- a proxy answers
//    for what it stands for.
//  - A view's and a layer's own geometry and state -- frame, bounds, layer,
//    hidden, alpha, opaque, transform, subviews, sublayers, the colour behind
//    it, user interaction, margins, safe area, traits, recognisers, a layer's
//    delegate, contents, opacity, speed and presentation copy -- are read as
//    UIKit and Core Animation read them of every view and layer they lay out,
//    draw and hit-test, and as the guest's own code reads them; a guest that
//    overrode one answers the dump what it answers them. That is the rule's
//    own exception (docs/bridge.md, "The Objective-C boundary"), and without
//    it there is no walk.
//  - What only some views have -- an image, a text and its colour, a scroll
//    view's content and delegate, a text view's switches, a recogniser's
//    -isEnabled -- is asked only where the method that answers is still the
//    framework's (ios32::frameworkMethodsOfKind): a view of the guest's below
//    UILabel that overrides nothing still says its text, and a view of its own
//    with a -text of its own is not asked for it -- KVC would have run that
//    method, and an answer that is no string was then asked its -UTF8String.
//  - What those hand back -- a string, an image, a colour -- is written only
//    where it is a framework's (frameworkUTF8, frameworkObjectToAsk), and
//    named by its class otherwise.
//  - A colour's -description is asked only of a framework's colour.
void dumpViewTree(UIView* v, int depth) {
    NSMutableString* pad = [NSMutableString string];
    for (int i = 0; i < depth; ++i) [pad appendString:@"  "];
    CGRect f = v.frame;
    Class const cls = object_getClass(v);
    // A string for the line, said without a send where it is not a
    // framework's.
    auto told = [](id s) -> std::string {
        if (!s) return "nil";
        if (const char* u = ios32::frameworkUTF8(s)) return u;
        return std::string("a ") + object_getClassName(s);
    };
    // A colour for the line: its description where it is a framework's colour
    // whose -description is the framework's, its class otherwise.
    auto colour = [](UIColor* c) -> std::string {
        if (!c) return "nil";
        if (ios32::frameworkObjectToAsk(c, UIColor.class, {@selector(description)})) {
            if (const char* u = ios32::frameworkUTF8(c.description)) return u;
        }
        return std::string("a ") + object_getClassName(c);
    };
    // Whether a property only some views have is asked: 1 where the method
    // that answers is a framework class's, 0 where no class of the view's has
    // the method, -1 where the guest's own class answers it, which is not
    // asked.
    auto property = [&](SEL sel) -> int {
        if (!ios32::listedImplementation(cls, sel)) return 0;
        return ios32::frameworkMethodsOfKind(v, UIView.class, {sel}) ? 1 : -1;
    };
    // What the view would put on the screen if it is reached at all -- an
    // image view holding nothing and a label holding nothing draw the same
    // black as a view that is never composited.
    NSString* content = @"";
    if (const int image = property(@selector(image))) {
        if (image < 0) {
            content = @" image (its own -image, not asked)";
        } else {
            UIImage* img = ((UIImage * (*)(id, SEL)) objc_msgSend)(v, @selector(image));
            content = !img ? @" image nil"
                      : ios32::frameworkMethodsOfKind(img, UIImage.class, {@selector(size)})
                          ? [NSString stringWithFormat:@" image %.0fx%.0f", img.size.width,
                                                       img.size.height]
                          : [NSString stringWithFormat:@" image a %s",
                                                       object_getClassName(img)];
        }
    } else if (const int text = property(@selector(text))) {
        // With the colour it will come out in, resolved against the view's own
        // traits: a label draws nothing when its text is nil and nothing again
        // when its ink is the colour behind it, and from here those two look
        // the same. UILabel's default is UIColor.labelColor, which is two
        // different colours -- a guest's narration read as "never reached"
        // until a dump showed it being drawn in white on cream paper.
        std::string t = "(its own -text, not asked)";
        if (text > 0) t = told(((id (*)(id, SEL))objc_msgSend)(v, @selector(text)));
        std::string ink = "nil";
        const int inked = property(@selector(textColor));
        if (inked < 0) {
            ink = "(its own -textColor, not asked)";
        } else if (inked > 0) {
            UIColor* c = ((UIColor * (*)(id, SEL)) objc_msgSend)(v, @selector(textColor));
            if (c && ios32::frameworkObjectToAsk(
                         c, UIColor.class, {@selector(resolvedColorWithTraitCollection:)}))
                c = [c resolvedColorWithTraitCollection:v.traitCollection];
            ink = colour(c);
        }
        content = [NSString stringWithFormat:@" text %s ink %s", t.c_str(), ink.c_str()];
    }
    // The insets, where a view has any that are not zero. A frame says where a
    // view is and nothing about where UIKit will put what is inside it: a bar
    // whose buttons sit against the edge of the screen has the right frame and
    // no margins, and the two readings are indistinguishable from the frames
    // alone. Printed only when non-zero, because most views have neither and a
    // dump of a whole hierarchy is long enough already.
    NSString* insets = @"";
    const UIEdgeInsets lm = v.layoutMargins;
    const UIEdgeInsets sa = v.safeAreaInsets;
    if (lm.top || lm.left || lm.bottom || lm.right) {
        insets = [insets stringByAppendingFormat:@" margins %.0f/%.0f/%.0f/%.0f",
                                                 lm.top, lm.left, lm.bottom, lm.right];
    }
    if (sa.top || sa.left || sa.bottom || sa.right) {
        insets = [insets stringByAppendingFormat:@" safe %.0f/%.0f/%.0f/%.0f",
                                                 sa.top, sa.left, sa.bottom, sa.right];
    }
    // A layer's own clock. Zero freezes every animation beneath it and a
    // fraction slows them, and neither shows up in a frame: the view is where
    // it should be and simply never moved to get there.
    if (v.layer.speed != 1.0f) {
        insets = [insets stringByAppendingFormat:@" speed %.2f", v.layer.speed];
    }
    // A frame and a bounds that disagree, which means a transform: the frame
    // is where the view lands in its parent and the bounds are the space it
    // lays its own content out in, and every question about what fits inside
    // it -- a scroll view's content, a hit test's rectangle -- is asked in the
    // second. Printed only when they differ, because for most views they do
    // not.
    if (!CGSizeEqualToSize(v.bounds.size, f.size)) {
        insets = [insets stringByAppendingFormat:@" bounds %.0fx%.0f",
                             v.bounds.size.width, v.bounds.size.height];
    }
    // And the transform itself, which the two sizes cannot say: a quarter
    // turn clockwise and one anticlockwise leave the same frame, and which it
    // is decides whether the picture is upright in a window the launcher
    // turns too. Rounded to a thousandth, so a float's pi/2 reads as 0.
    const CGAffineTransform t = v.transform;
    if (!CGAffineTransformIsIdentity(t)) {
        auto r = [](CGFloat x) { return fabs(x) < 5e-4 ? 0.0 : (double)x; };
        insets = [insets stringByAppendingFormat:@" turn [%.3g,%.3g,%.3g,%.3g]", r(t.a), r(t.b),
                                                 r(t.c), r(t.d)];
    }
    // A view that takes no touches, which is the first thing to ask about
    // anything a person says does not respond. It is the frame's silent
    // partner: a control in exactly the right place and deaf.
    if (!v.userInteractionEnabled) insets = [insets stringByAppendingString:@" deaf"];
    // And what is competing for its drags. A recogniser one level up takes the
    // touch before the view under the finger sees a -touchesMoved:, and from
    // the outside that is indistinguishable from a view that ignores it: the
    // sheet presentation controller's exterior pan is the case this project
    // has already been caught by once. Named rather than counted, because
    // which one it is is the whole answer. A recogniser is often the guest's
    // own class, so it is named without a send and asked -isEnabled only
    // where that is still UIGestureRecognizer's.
    if (v.gestureRecognizers.count) {
        NSMutableString* g = [NSMutableString stringWithString:@" gestures"];
        for (UIGestureRecognizer* r in v.gestureRecognizers) {
            const bool asked = ios32::frameworkMethodsOfKind(r, UIGestureRecognizer.class,
                                                             {@selector(isEnabled)});
            [g appendFormat:@" %s%s", object_getClassName(r),
                !asked ? "(its own -isEnabled, not asked)" : r.isEnabled ? "" : "(off)"];
        }
        insets = [insets stringByAppendingString:g];
    }
    // And what a scroll view has to scroll. "It will not scroll" has three
    // answers that look identical from outside -- scrolling switched off, a
    // content size no bigger than the view, and touches that never arrive --
    // and the first two are here. It was written for a
    // UITextView that does not move under a drag while the UITableView on the
    // same app's settings screen does. Its kind by its class chain, and its
    // own properties asked only where UIScrollView's methods still answer
    // them: a guest's scroll view that keeps its own offset is named and not
    // asked.
    if (ios32::objectOfKind(v, UIScrollView.class) &&
        !ios32::frameworkMethodsOfKind(
            v, UIScrollView.class,
            {@selector(isScrollEnabled), @selector(contentSize), @selector(contentOffset),
             @selector(adjustedContentInset)})) {
        insets = [insets stringByAppendingString:@" scroll (its own, not asked)"];
    } else if (ios32::objectOfKind(v, UIScrollView.class)) {
        UIScrollView* sv = (UIScrollView*)v;
        insets = [insets stringByAppendingFormat:
                             @" scroll %s content %.0fx%.0f at %.0f,%.0f",
                             sv.scrollEnabled ? "on" : "OFF",
                             sv.contentSize.width, sv.contentSize.height,
                             sv.contentOffset.x, sv.contentOffset.y];
        // What a scroll view actually measures its content against. A content
        // size larger than the bounds is not enough to scroll if the inset
        // takes the difference back, and this project has been caught by a
        // safe area arriving twice before -- so the number is said rather
        // than assumed to be zero. Only when it is not.
        const UIEdgeInsets ai = sv.adjustedContentInset;
        if (ai.top || ai.left || ai.bottom || ai.right) {
            insets = [insets stringByAppendingFormat:
                                 @" inset %.0f/%.0f/%.0f/%.0f",
                                 ai.top, ai.left, ai.bottom, ai.right];
        }
        // ...and the third answer, which belongs to text views alone: what
        // drives a text view's pan is the text interaction, and a view that is
        // neither editable nor selectable has none.
        // Who it answers to. A scroll view drives its delegate on every step
        // of a drag -- will-begin, did-scroll, did-end -- and when that
        // delegate is the guest those are sends into an interpreter. Whether
        // there is one at all is the first thing to know about a scroll that
        // does not happen. Named without a send: it is usually the guest's.
        // Asked of the scroll view only where -delegate is still UIKit's.
        if (!ios32::frameworkMethodsOfKind(v, UIScrollView.class, {@selector(delegate)})) {
            insets = [insets stringByAppendingString:@" delegate (its own -delegate, not asked)"];
        } else if (sv.delegate) {
            insets = [insets stringByAppendingFormat:@" delegate %s",
                                 object_getClassName((id)sv.delegate)];
        }
        if (ios32::objectOfKind(v, UITextView.class) &&
            !ios32::frameworkMethodsOfKind(v, UITextView.class,
                                           {@selector(isEditable), @selector(isSelectable)})) {
            insets = [insets stringByAppendingString:@" text (its own, not asked)"];
        } else if (ios32::objectOfKind(v, UITextView.class)) {
            UITextView* tv = (UITextView*)v;
            insets = [insets stringByAppendingFormat:@" text %s%s",
                                 tv.editable ? "editable " : "",
                                 tv.selectable ? "selectable" : "UNSELECTABLE"];
        }
    }
    if (!v.layer.presentationLayer)
        insets = [insets stringByAppendingString:@" NEVER COMMITTED"];
    logf("ios32: view %s%s %.0f,%.0f %.0fx%.0f%s%s alpha %.2f bg %s layer %s%s%s",
         pad.UTF8String, object_getClassName(v), f.origin.x, f.origin.y,
         f.size.width, f.size.height, v.hidden ? " HIDDEN" : "",
         v.opaque ? " opaque" : "", v.alpha,
         colour(v.backgroundColor).c_str(),
         object_getClassName(v.layer), content.UTF8String, insets.UTF8String);
    for (CALayer* sub in [[v.layer.sublayers copy] autorelease]) {
        if (sub.delegate == v) continue;
        // A view's own layer comes up below with its view; a layer that is
        // nobody's view is the guest's own drawing, and a guest of this era
        // can build its whole screen out of them -- CALayer subclasses that draw in
        // -drawInContext:. Where each one is and whether it has anything to
        // show is the question a black screen asks, so their own sublayers
        // are walked too, down to the same depth the views are. Whose layer it
        // is by the delegate's class chain: a layer the guest draws for itself
        // has the guest's own object for its delegate.
        if (ios32::objectOfKind(sub.delegate, UIView.class)) continue;
        struct Layers {
            static void dump(CALayer* l, NSString* pad, int depth) {
                const CGRect lf = l.frame;
                // And whether the render server has ever been told about it:
                // a layer that was never committed has no presentation copy,
                // and nothing below it can be on the screen.
                CALayer* shown = l.presentationLayer;
                // One experiment for a layer that never was: mark it and flush,
                // then ask again. Shown afterwards means nothing had committed
                // the change; still not means Core Animation will not take it.
                // Kept, though the flush can run the guest's own -layoutSublayers
                // and -drawInContext:: a flush is the commit the run loop makes
                // at the end of every turn, and what it runs of the guest's is
                // what the guest wrote to be run at a commit -- unlike a
                // question no code of its own would ever be asked.
                bool flushed = false;
                if (!shown) {
                    [l setNeedsLayout];
                    [CATransaction flush];
                    shown = l.presentationLayer;
                    flushed = true;
                }
                logf("ios32: view %s  layer %s %.0f,%.0f %.0fx%.0f%s opacity %.2f "
                     "contents %s%s%s%s",
                     pad.UTF8String, object_getClassName(l), lf.origin.x,
                     lf.origin.y, lf.size.width, lf.size.height,
                     l.hidden ? " HIDDEN" : "", l.opacity,
                     l.contents ? object_getClassName(l.contents) : "nil",
                     l.masksToBounds ? " clips" : "",
                     CATransform3DIsIdentity(l.transform) ? "" : " turned",
                     shown ? [NSString stringWithFormat:@" shown opacity %.2f%s",
                                                        shown.opacity,
                                                        flushed ? " (after a flush)" : ""]
                                 .UTF8String
                           : " NEVER COMMITTED, not even after a flush");
                if (depth > 6) return;
                NSString* deeper = [pad stringByAppendingString:@"  "];
                // Over a copy: the flush above can run the guest's own layout.
                for (CALayer* c in [[l.sublayers copy] autorelease]) {
                    if (ios32::objectOfKind(c.delegate, UIView.class)) continue;
                    dump(c, deeper, depth + 1);
                }
            }
        };
        Layers::dump(sub, pad, 0);
        // A film's layer, found by its class chain, and its player, item and
        // error asked only through AVFoundation's own methods. A layer of the
        // guest's with a -player of its own was once asked it through KVC, and
        // whatever that handed back was asked its rate. An error is said by
        // its domain and code and the description it carries, not by
        // -description, which asks the domain's user-info provider.
        if (ios32::objectOfKind(sub, AVPlayerLayer.class)) {
            AVPlayer* player = ios32::frameworkMethodsOfKind(sub, AVPlayerLayer.class,
                                                             {@selector(player)})
                                   ? ((AVPlayerLayer*)sub).player
                                   : nil;
            if (player && !ios32::frameworkMethodsOfKind(
                              player, AVPlayer.class,
                              {@selector(rate), @selector(status), @selector(currentItem)})) {
                logf("ios32: view %s  player a %s (its own, not asked)", pad.UTF8String,
                     object_getClassName(player));
            } else if (player) {
                AVPlayerItem* item = player.currentItem;
                const bool item_asked = ios32::frameworkMethodsOfKind(
                    item, AVPlayerItem.class, {@selector(status), @selector(error)});
                NSError* e = item_asked ? item.error : nil;
                std::string err = "none";
                if (e && ios32::frameworkMethodsOfKind(
                             e, NSError.class,
                             {@selector(domain), @selector(code), @selector(userInfo)})) {
                    NSDictionary* info = e.userInfo;
                    id said = ios32::frameworkObjectToAsk(info, NSDictionary.class,
                                                          {@selector(objectForKey:)})
                                  ? [info objectForKey:NSLocalizedDescriptionKey]
                                  : nil;
                    err = told(e.domain) + " " + std::to_string((long)e.code) + ": " +
                          (said ? told(said) : std::string("no description"));
                } else if (e) {
                    err = std::string("a ") + object_getClassName(e);
                }
                logf("ios32: view %s  player rate %.2f status %ld item %s status "
                     "%ld error %s",
                     pad.UTF8String, player.rate, (long)player.status,
                     !item ? "nil" : item_asked ? "yes" : object_getClassName(item),
                     !item ? 0L : item_asked ? (long)item.status : -1L, err.c_str());
            }
        }
    }
    for (UIView* c in v.subviews) dumpViewTree(c, depth + 1);
}

void dumpGuestWindows() {
    // Every window on the scene, in the order the scene stacks them, because
    // whether the guest's is covered is a question about its neighbours -- and
    // then the guest's own, which is the interesting case precisely when the
    // scene has stopped listing it.
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow* w in ((UIWindowScene*)scene).windows) {
            CGRect f = w.frame;
            logf("ios32: window on scene %s %.0f,%.0f %.0fx%.0f%s level %.0f "
                 "alpha %.2f key %s root %s",
                 object_getClassName(w), f.origin.x, f.origin.y, f.size.width,
                 f.size.height, w.hidden ? " HIDDEN" : "", (double)w.windowLevel,
                 w.alpha, w.isKeyWindow ? "yes" : "no",
                 object_getClassName(w.rootViewController));
        }
    }
    if (!g_session || !g_session->bridge) return;
    for (void* p : g_session->bridge->guestWindows()) {
        UIWindow* w = (__bridge UIWindow*)p;
        // Listed by identity: -containsObject: asks each window -isEqual:, and
        // the guest's window is a class of its own.
        bool listed = w.windowScene &&
                      [w.windowScene.windows indexOfObjectIdenticalTo:w] != NSNotFound;
        CGRect f = w.frame;
        // The interface style with the rest, because every dynamic colour the
        // guest can reach resolves against it and a guest written before iOS 13
        // never asks for one deliberately.
        logf("ios32: window guest %p %s %.0f,%.0f %.0fx%.0f%s level %.0f "
             "alpha %.2f scene %s listed %s key %s style %s root %s",
             w, object_getClassName(w), f.origin.x, f.origin.y, f.size.width,
             f.size.height, w.hidden ? " HIDDEN" : "", (double)w.windowLevel,
             w.alpha, w.windowScene ? "yes" : "none", listed ? "yes" : "no",
             w.isKeyWindow ? "yes" : "no",
             w.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark
                 ? "dark"
                 : "light",
             object_getClassName(w.rootViewController));
        dumpViewTree(w, 1);
    }
    // Whether anything on this screen is allowed to animate at all. A
    // transition that does not move looks the same however it was stopped, and
    // these are the four switches that stop one without leaving a trace in any
    // frame.
    UIScene* scene = nil;
    for (UIScene* s in UIApplication.sharedApplication.connectedScenes) scene = s;
    // What the guest is told if it asks which way up it is, from both of the
    // places it can ask. A landscape app of this era reads -[UIApplication
    // statusBarOrientation] and rotates its own scene by the answer -- see
    // guestScreen -- and the two need not agree on a system where that call has
    // been deprecated for a decade. `said` is whether the guest made a
    // statement of its own, which is a narrower thing than +guestTurnsItself:
    // a guest may read the bar and never set it, and is turned all the same.
    UIWindowScene* ws =
        [scene isKindOfClass:UIWindowScene.class] ? (UIWindowScene*)scene : nil;
    // Deprecated on purpose: the guest's own call is the deprecated one, and
    // asking the scene instead would report something the guest never sees.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const long bar = (long)UIApplication.sharedApplication.statusBarOrientation;
#pragma clang diagnostic pop
    logf("ios32: orientation now: statusBar %ld, scene %ld, guest said %d, "
         "turned %d",
         bar, (long)(ws ? ws.interfaceOrientation : UIInterfaceOrientationUnknown),
         (int)guestTurnsItsOwnScene(), (int)[Ios32Runtime guestTurnsItself]);
    logf("ios32: animation: enabled %d, app state %ld, reduce motion %d, "
         "scene state %ld",
         (int)UIView.areAnimationsEnabled,
         (long)UIApplication.sharedApplication.applicationState,
         (int)UIAccessibilityIsReduceMotionEnabled(),
         (long)(scene ? scene.activationState : -1));
}

// Diagnostics that are still driven by the environment: they belong to a
// debugging session rather than to a choice the launcher offers.
//
// Takes the bridge, and so runs after it is built rather than before: the frame
// dumper lives on the GL bridge, and for want of that one argument this whole
// function used to be called too early to reach it -- IOS32_FBDUMP was read by
// the standalone host and silently did nothing in the launcher, which is where
// every app is actually started from.
void applyEnvironmentDiagnostics(ObjCBridge& bridge) {
    // IOS32_FBDUMP=N writes the rendered frame itself out, which is the only
    // way to tell an empty scene from one drawn somewhere unexpected.
    // IOS32_FBDUMP_CLEAR counts clears instead of draws, which separates "the
    // clear never landed" from "the draws contributed nothing".
    if (const char* w = getenv("IOS32_FBDUMP")) {
        bool on_clear = getenv("IOS32_FBDUMP_CLEAR") != nullptr;
        bridge.gles().dumpAfter(strtoull(w, nullptr, 0), on_clear);
        logf("ios32: will dump the framebuffer after %s %s to Documents/fb.ppm", w,
             on_clear ? "clears" : "draws");
    }
    // IOS32_ANIMWATCH: every animation added to a layer, who is told when it
    // stops, and -- a second later -- whether it is still there and whether
    // anything above the layer has stopped its clock. A chain of animations
    // whose next step waits on -animationDidStop:finished: looks the same
    // stopped at the first step for any of four reasons, and these are them.
    if (getenv("IOS32_ANIMWATCH")) {
        static bool installed = false;
        if (!installed) {
            installed = true;
            const SEL add = @selector(addAnimation:forKey:);
            Method m = class_getInstanceMethod(CALayer.class, add);
            const IMP original = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(
                ^(CALayer* layer, CAAnimation* anim, NSString* key) {
                    static std::atomic<uint32_t> said{0};
                    const bool tell = said.fetch_add(1) < 60;
                    id delegate = anim.delegate;
                    if (tell) {
                        logf("ios32: animwatch: %s %p + %s %p key %s duration %.2f "
                             "delegate %s answers %d",
                             object_getClassName(layer), layer,
                             object_getClassName(anim), anim,
                             key ? (ios32::frameworkUTF8(key) ?: object_getClassName(key))
                                 : "nil",
                             anim.duration,
                             delegate ? object_getClassName(delegate) : "nil",
                             // Read from the delegate's method lists: the
                             // delegate is usually the guest's, and
                             // -respondsToSelector: is a send it may answer.
                             (int)(delegate &&
                                   ios32::listedImplementation(
                                       object_getClass(delegate),
                                       @selector(animationDidStop:finished:))));
                    }
                    ((void (*)(id, SEL, id, id))original)(layer, add, anim, key);
                    if (!tell || !key) return;
                    NSString* held = [key copy];
                    dispatch_after(
                        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                        dispatch_get_main_queue(), ^{
                            float speed = 1;
                            int depth = 0;
                            for (CALayer* l = layer; l; l = l.superlayer, ++depth)
                                speed *= l.speed;
                            const char* k = ios32::frameworkUTF8(held);
                            logf("ios32: animwatch: %p key %s 1.5 s on: %s, chain "
                                 "speed %.2f over %d layers, in a window %d",
                                 layer, k ? k : object_getClassName(held),
                                 [layer animationForKey:held] ? "still there"
                                                              : "gone",
                                 speed, depth,
                                 (int)(ios32::objectOfKind(layer.delegate, UIView.class) ||
                                       depth > 1));
                            [held release];
                        });
                }));
            logf("ios32: animwatch: watching -[CALayer addAnimation:forKey:]");
        }
    }
    // IOS32_VIEWDUMP=seconds: what is on the screen, once the guest has had
    // that long to build it.
    if (const char* w = getenv("IOS32_VIEWDUMP")) {
        double after = atof(w);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(after * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            dumpGuestWindows();
            // ...and the walk, which is the same question one level down and
            // is otherwise only asked at -applicationDidBecomeActive:. A guest
            // that turns its own screen is refitted *after* that, so the rects
            // printed there are of a window that has since moved: reading a
            // control's place out of them and tapping it misses. This is the
            // settled version, at whatever second the caller names.
            if (g_session && g_session->bridge)
                g_session->bridge->reportWindowsOverTheScreen();
        });
    }
    if (const char* w = getenv("IOS32_WATCH")) {
        unsigned lo = 0, hi = 0, budget = 0;
        if (sscanf(w, "%x:%x:%u", &lo, &hi, &budget) == 3) {
            setInstructionWatch(lo, hi, budget);
            // "from here on": the budget stops the lines, not the forcing --
            // the range stays interpreted for the rest of the run, so numbers
            // measured after the lines end are the interpreter's.
            logf("ios32: watching %#x..%#x for %u instructions; interpreted from "
                 "here on, budget or not", lo, hi, budget);
        }
    }
    if (const char* w = getenv("IOS32_NO_RECOMPILER")) {
        unsigned lo = 0, hi = 0;
        if (sscanf(w, "%x:%x", &lo, &hi) == 2) {
            recompilerDisableRange(lo, hi);
            logf("ios32: %#x..%#x forced to the interpreter", lo, hi);
        }
    }
    {
        uint32_t lo = 0, hi = 0;
        uint64_t budget = 0;
        if (armMemoryWatchFromEnvironment(&lo, &hi, &budget))
            logf("ios32: watching writes to %#x..%#x for %u writes", lo, hi, static_cast<unsigned>(budget));
    }
    // The two ways a guest can end its own session, on demand. What they are
    // for is the path afterwards -- the launcher coming back and saying what
    // happened -- which otherwise cannot be exercised without an app that
    // crashes reliably, and an app that crashes reliably is a bug somebody is
    // in the middle of fixing.
    //
    // IOS32_CRASHTEST=fault:<seconds> takes the top page of the guest's
    // callback stack away, so the next callback pushes its frame into nothing.
    // Not a simulated fault: it is the same signal, arriving at the same
    // handler, with the same address and the same StopReason a wild guest
    // pointer produces, and it is recovered by the same jump.
    //
    // IOS32_CRASHTEST=exception:<seconds> arms the next callback into the
    // guest to raise. That is the second recoverable kind: an ordinary
    // Objective-C exception under a guest callback, which unwinds the
    // emulator's own frames properly and is caught at the boundary the
    // callback came through -- see trampolineEntry.
    //
    // IOS32_CRASHTEST=signal:<seconds> is the third kind, and the kind nothing
    // catches: an exception raised on the main queue with no guest frame under
    // it, which is the shape of the framework faults this process actually
    // dies of. It ends the process on purpose. What is under test there is
    // what the *next* process finds -- see Ios32CrashKindFatalSignal.
    if (const char* w = getenv("IOS32_CRASHTEST")) {
        double after = 0;
        GuestMemory* memory = &bridge.memory();
        ObjCBridge* b = &bridge;
        if (sscanf(w, "fault:%lf", &after) == 1) {
            logf("ios32: crash test: the guest's callback stack goes in %.1fs", after);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(after * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               const size_t page = memory->pageSize();
                               mprotect(memory->host(callSlotTopLive(0)) - page,
                                        page, PROT_NONE);
                               logf("ios32: crash test: it is gone");
                           });
        } else if (sscanf(w, "exception:%lf", &after) == 1) {
            logf("ios32: crash test: the next guest callback raises in %.1fs", after);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(after * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               b->raiseInNextCallback();
                           });
        } else if (sscanf(w, "exit:%lf", &after) == 1) {
            // The fourth kind, and the one that is not a crash: a guest that
            // has decided it cannot go on and said so. A non-zero exit ends
            // the session -- see ObjCBridge::noteGuestExited -- and what is
            // under test here is the answer to it, which is three hand-offs
            // long and crosses a language boundary at the end of it.
            //
            // Watched on purpose because a guest that does it cannot be
            // made to do it to order: one can exit 1 only where there is a
            // real camera to disappoint its camera-tracking engine, which is a
            // phone, in someone's hands, and not a thing to rebuild against.
            logf("ios32: crash test: the guest exits 1 in %.1fs", after);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(after * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               ios32::noteGuestExited(1);
                           });
        } else if (sscanf(w, "signal:%lf", &after) == 1) {
            logf("ios32: crash test: an uncaught exception in %.1fs", after);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(after * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               [NSException raise:@"Ios32CrashTest"
                                           format:@"a crash nothing can catch"];
                           });
        }
    }
}
